#if os(iOS)
import Combine
import Darwin
import EmbeddedTailscaleSupport
import Foundation
import Minimuxer
import SwiftUI
import TailscaleKit
import UIKit

@available(iOS 17.0, *)
private struct SideStoreTailscaleLogger: LogSink {
    let fileDescriptor: Int32
    var logFileHandle: Int32? { fileDescriptor }
    func log(_ message: String) {
        let safeMessage = message.replacingOccurrences(
            of: #"(?i)https?://[^\s]+"#,
            with: "<URL redacted>",
            options: .regularExpression
        )
        debugLog("[TailscaleKit] \(safeMessage)")
    }
}

@available(iOS 17.0, *)
@MainActor
final class TailscaleNodeManager: ObservableObject {
    static let shared = TailscaleNodeManager()

    enum State: Equatable {
        case idle
        case starting
        case authenticating
        case connected(ip: String)
        case failed(String)

        var description: String {
            switch self {
            case .idle: "Not connected"
            case .starting: "Starting embedded node"
            case .authenticating: "Waiting for Tailscale authorisation"
            case .connected(let ip): "Connected · \(ip)"
            case .failed(let reason): "Failed · \(reason)"
            }
        }
    }

    @Published private(set) var state: State = .idle

    private var node: TailscaleNode?
    private var upTask: Task<String, Error>?
    private let startupFlight = AsyncSingleFlight<String>()
    private var lifecycleGeneration: UInt64 = 0
    private var stoppingTask: Task<Void, Never>?
    private var stoppingTaskID: UUID?
    private var logPipe: Pipe?
    private var logReaderTask: Task<Void, Never>?
    private var cachedLoopback: TailscaleNode.LoopbackConfig?
    private var authURLPresentationGate = AuthURLPresentationGate()
    private var backgroundLifecycleGeneration: UInt64 = 0
    private var backgroundSuspensionTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundResumeTask: Task<Void, Error>?
    private var foregroundRecoveryTask: Task<Void, Error>?
    private var backgroundManagedWorkCount = 0
    private var suspendedForBackground = false
    private var requiresForegroundTransportValidation = false

    private init() {}

    /// Starts the persistent app-scoped node, opening Tailscale's interactive
    /// browser flow only when the node reports that authorisation is required.
    func authenticate() async throws {
        defer { backgroundWorkDidFinish() }
        if let stoppingTask {
            await stoppingTask.value
        }
        if case .connected = state { return }

        _ = try await startupFlight.run { [weak self] in
            guard let self else { throw TailscaleNodeError.nodeReleased }
            return try await self.performStartup()
        }
    }

    func startIfConfigured() async throws {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        let proxy = try await prepareForTransportSelection()
        activateTransport(using: proxy)
    }

    func applicationDidEnterBackground() {
        if ConnectionConfig.shared.useTailscaleTransport {
            requiresForegroundTransportValidation = true
        }
        scheduleBackgroundSuspension(reason: "application entered background")
    }

    func applicationWillEnterForeground() {
        // Do not rely on the background timer having executed; iOS may have
        // suspended this process before it got a chance to fire.
        if ConnectionConfig.shared.useTailscaleTransport {
            requiresForegroundTransportValidation = true
        }
        let taskToFinish = backgroundSuspensionTask
        backgroundLifecycleGeneration &+= 1
        backgroundSuspensionTask?.cancel()
        backgroundSuspensionTask = nil
        endBackgroundTask()

        Task { @MainActor [weak self] in
            await taskToFinish?.value
            guard let self else { return }
            do {
                try await self.ensureTransportReadyForCurrentState()
            } catch {
                debugLog("[TailscaleNodeManager] foreground transport recovery failed: \(error.localizedDescription)")
            }
        }
    }

    func beginBackgroundManagedWork() {
        backgroundManagedWorkCount += 1
    }

    func endBackgroundManagedWork() {
        backgroundManagedWorkCount = max(0, backgroundManagedWorkCount - 1)
        backgroundWorkDidFinish()
    }

    /// Called after startup or an authorized app operation completes while the
    /// app remains backgrounded. The grace starts again from completion.
    func backgroundWorkDidFinish() {
        guard UIApplication.shared.applicationState == .background,
              !AppManager.shared.isActivelyManagingAnyApp,
              backgroundManagedWorkCount == 0 else { return }
        scheduleBackgroundSuspension(reason: "background app operation finished")
    }

    private var isTransportStartupActive: Bool {
        guard backgroundManagedWorkCount == 0 else { return true }
        switch state {
        case .starting, .authenticating:
            return true
        default:
            return false
        }
    }

    /// Called by app readiness checks as well as the foreground lifecycle hook.
    /// A single flight prevents Refresh All and the lifecycle callback from
    /// restarting the same node twice.
    func ensureTransportReadyForCurrentState() async throws {
        guard ConnectionConfig.shared.useTailscaleTransport else {
            requiresForegroundTransportValidation = false
            return
        }
        if let foregroundRecoveryTask {
            try await foregroundRecoveryTask.value
            return
        }
        guard requiresForegroundTransportValidation || suspendedForBackground else {
            try await resumeAfterBackgroundSuspension()
            try await startIfConfigured()
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { throw TailscaleNodeError.nodeReleased }
            self.beginBackgroundManagedWork()
            defer { self.endBackgroundManagedWork() }
            try await self.recoverForegroundTransport()
        }
        foregroundRecoveryTask = task
        do {
            try await task.value
            foregroundRecoveryTask = nil
        } catch {
            foregroundRecoveryTask = nil
            throw error
        }
    }

    private enum EmbeddedTransportProbe {
        case healthy
        case definitivelyClosed(String)
        case transientFailure(String)
        case backendNotReady(String)

        var policyResult: EmbeddedTransportProbeResult {
            switch self {
            case .healthy: .healthy
            case .definitivelyClosed: .definitivelyClosed
            case .transientFailure: .transientFailure
            case .backendNotReady: .backendNotReady
            }
        }

        var detail: String? {
            switch self {
            case .healthy: nil
            case .definitivelyClosed(let detail), .transientFailure(let detail), .backendNotReady(let detail): detail
            }
        }
    }

    private static let localTransportProbeTimeout: TimeInterval = 5

    private func recoverForegroundTransport() async throws {
        if suspendedForBackground {
            try await resumeAfterBackgroundSuspension()
        } else {
            try await startIfConfigured()
        }

        let probe = await probeEmbeddedTransport()
        switch probe {
        case .healthy:
            requiresForegroundTransportValidation = false
            debugLog("[TailscaleNodeManager] foreground transport validation passed: authenticated SOCKS5 LocalAPI probe succeeded and Tailscale is online")
            return
        case .transientFailure(let reason):
            throw TailscaleNodeError.foregroundRecoveryFailed(
                "the local SOCKS5 probe timed out or failed transiently; the retained node was left intact (\(reason))"
            )
        case .backendNotReady(let reason):
            throw TailscaleNodeError.foregroundRecoveryFailed(
                "the local SOCKS5/LocalAPI responded, but Tailscale is not online (\(reason))"
            )
        case .definitivelyClosed:
            guard ForegroundTransportRecoveryPolicy.shouldRestartEmbeddedNode(for: probe.policyResult) else {
                throw TailscaleNodeError.foregroundRecoveryFailed("the local SOCKS5 transport is closed but recovery was not authorised")
            }
        }

        let closedReason = probe.detail ?? "the local SOCKS5 listener is closed"
        debugLog("[TailscaleNodeManager] foreground SOCKS5 probe found a definitively closed local transport (\(closedReason)); restarting the embedded node and dependent Minimuxer state")
        try await restartEmbeddedTransportForForeground()

        let restartedProbe = await probeEmbeddedTransport()
        guard case .healthy = restartedProbe else {
            throw TailscaleNodeError.foregroundRecoveryFailed(
                "the local SOCKS5 transport did not recover after one restart (\(restartedProbe.detail ?? "Tailscale backend is not ready"))"
            )
        }

        requiresForegroundTransportValidation = false
        debugLog("[TailscaleNodeManager] foreground recovery succeeded: authenticated SOCKS5 LocalAPI probe passed after restarting the embedded transport")
    }

    /// Checks the actual authenticated local SOCKS5 listener by requesting
    /// Tailscale's LocalAPI through it. This deliberately does not touch the
    /// Remote Pairing endpoint or its port.
    private func probeEmbeddedTransport() async -> EmbeddedTransportProbe {
        guard let node else {
            return .definitivelyClosed("no embedded node is retained")
        }

        do {
            let (sessionConfiguration, loopback) = try await URLSessionConfiguration.tailscaleSession(node)
            guard let host = loopback.ip, let port = loopback.port else {
                return .definitivelyClosed("TailscaleKit returned an invalid loopback endpoint")
            }

            sessionConfiguration.timeoutIntervalForRequest = Self.localTransportProbeTimeout
            sessionConfiguration.timeoutIntervalForResource = Self.localTransportProbeTimeout

            var components = URLComponents()
            components.scheme = "http"
            components.host = host
            components.port = port
            components.path = "/localapi/v0/status"
            guard let url = components.url else {
                return .definitivelyClosed("TailscaleKit returned an invalid LocalAPI URL")
            }

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = Self.localTransportProbeTimeout
            let credentials = Data("tsnet:\(loopback.localAPIKey)".utf8).base64EncodedString()
            request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
            request.setValue("localapi", forHTTPHeaderField: "Sec-Tailscale")

            let session = URLSession(configuration: sessionConfiguration)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return .transientFailure("LocalAPI returned a non-HTTP response")
            }
            guard response.statusCode == 200 else {
                if response.statusCode == 401 || response.statusCode == 407 {
                    return .definitivelyClosed("the local SOCKS5/LocalAPI credentials were rejected (HTTP \(response.statusCode))")
                }
                return .backendNotReady("LocalAPI returned HTTP \(response.statusCode)")
            }

            let status = try JSONDecoder().decode(IpnState.Status.self, from: data)
            guard status.BackendState == "Running", status.SelfStatus?.Online == true else {
                return .backendNotReady(
                    "BackendState=\(status.BackendState), online=\(String(describing: status.SelfStatus?.Online))"
                )
            }
            return .healthy
        } catch {
            if Self.isDefinitivelyClosedLocalTransportError(error) {
                return .definitivelyClosed(error.localizedDescription)
            }
            return .transientFailure(error.localizedDescription)
        }
    }

    private static func isDefinitivelyClosedLocalTransportError(_ error: Error) -> Bool {
        var currentError: NSError? = error as NSError
        for _ in 0..<5 {
            guard let current = currentError else { return false }
            if let urlError = current as? URLError, urlError.code == .cannotConnectToHost {
                return true
            }
            if current.domain == NSPOSIXErrorDomain, current.code == Int(ECONNREFUSED) {
                return true
            }
            if current.localizedDescription.localizedCaseInsensitiveContains("adapter closed") {
                return true
            }
            currentError = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private func restartEmbeddedTransportForForeground() async throws {
        do {
            try await minimuxerStop()
        } catch {
            debugLog("[TailscaleNodeManager] Minimuxer foreground reset reported: \(error.localizedDescription)")
        }
        await stopNode()
        suspendedForBackground = false
        guard let pairingFile = PairingFileManager.shared.fetchPairingFile() else {
            throw TailscaleNodeError.pairingFileUnavailable
        }
        try await AppBootManager.shared.startMinimuxer(pairingFile: pairingFile)
    }

    /// Restart a transport which was deliberately suspended during background
    /// idle. This is also used by an explicitly authorized refresh that resumes
    /// while the app is still backgrounded.
    func resumeAfterBackgroundSuspension() async throws {
        if let suspensionTask = backgroundSuspensionTask {
            let generation = backgroundLifecycleGeneration
            suspensionTask.cancel()
            await suspensionTask.value
            if backgroundLifecycleGeneration == generation {
                backgroundSuspensionTask = nil
            }
        }
        guard suspendedForBackground else { return }
        guard ConnectionConfig.shared.useTailscaleTransport else {
            suspendedForBackground = false
            return
        }
        if let backgroundResumeTask {
            try await backgroundResumeTask.value
            return
        }
        guard let pairingFile = PairingFileManager.shared.fetchPairingFile() else {
            throw TailscaleNodeError.pairingFileUnavailable
        }

        let task = Task { @MainActor in
            try await AppBootManager.shared.startMinimuxer(pairingFile: pairingFile)
        }
        backgroundResumeTask = task
        do {
            try await task.value
            suspendedForBackground = false
            backgroundResumeTask = nil
            debugLog("[TailscaleNodeManager] embedded transport resumed after background suspension")
        } catch {
            backgroundResumeTask = nil
            throw error
        }
    }

    private func scheduleBackgroundSuspension(reason: String) {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }

        backgroundLifecycleGeneration &+= 1
        let generation = backgroundLifecycleGeneration
        backgroundSuspensionTask?.cancel()
        endBackgroundTask()

        backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "EmbeddedTailscaleHandoffGrace"
        ) { [weak self] in
            Task { @MainActor [weak self] in
                self?.backgroundTaskExpired(generation: generation)
            }
        }
        debugLog("[TailscaleNodeManager] background idle grace started after \(reason) (20s)")

        backgroundSuspensionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: BackgroundTransportSuspensionPolicy.handoffGraceNanoseconds)
            } catch {
                self.finishBackgroundSuspension(generation: generation)
                return
            }

            guard generation == self.backgroundLifecycleGeneration else { return }
            let hasActiveOperation = AppManager.shared.isActivelyManagingAnyApp || self.isTransportStartupActive
            guard BackgroundTransportSuspensionPolicy.shouldSuspend(
                isBackground: UIApplication.shared.applicationState == .background,
                isTransportConfigured: ConnectionConfig.shared.useTailscaleTransport,
                hasActiveOperation: hasActiveOperation,
                graceElapsed: true
            ) else {
                if hasActiveOperation {
                    debugLog("[TailscaleNodeManager] idle suspension deferred until active app/transport work finishes")
                }
                self.finishBackgroundSuspension(generation: generation)
                return
            }

            self.suspendedForBackground = true
            await self.suspendEmbeddedTransportForBackground()
            debugLog("[TailscaleNodeManager] embedded node, SOCKS5 listener, path observer, and retained gateway suspended while idle")
            self.finishBackgroundSuspension(generation: generation)
        }
    }

    private func backgroundTaskExpired(generation: UInt64) {
        guard generation == backgroundLifecycleGeneration else { return }
        debugLog("[TailscaleNodeManager] background handoff grace expired")
        let expiredTaskID = backgroundTaskID
        backgroundTaskID = .invalid
        if expiredTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(expiredTaskID)
        }
        backgroundLifecycleGeneration &+= 1
        let expiredGeneration = backgroundLifecycleGeneration
        backgroundSuspensionTask?.cancel()
        backgroundSuspensionTask = Task { @MainActor [weak self] in
            guard let self,
                  UIApplication.shared.applicationState == .background,
                  ConnectionConfig.shared.useTailscaleTransport,
                  !AppManager.shared.isActivelyManagingAnyApp,
                  !self.isTransportStartupActive else {
                return
            }
            self.suspendedForBackground = true
            await self.suspendEmbeddedTransportForBackground()
            self.finishBackgroundSuspension(generation: expiredGeneration)
        }
    }

    private func suspendEmbeddedTransportForBackground() async {
        do {
            try await minimuxerStop()
        } catch {
            debugLog("[TailscaleNodeManager] Minimuxer background stop reported: \(error.localizedDescription)")
        }
        await stopNode()
    }

    private func finishBackgroundSuspension(generation: UInt64) {
        guard generation == backgroundLifecycleGeneration else { return }
        backgroundSuspensionTask = nil
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        let taskID = backgroundTaskID
        backgroundTaskID = .invalid
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }

    /// Starts and validates the node without changing persisted connection
    /// settings. Settings UI uses this before committing a mode change.
    func prepareForTransportSelection() async throws -> Socks5ProxyConfiguration {
        try validateTransportSelection()
        try await authenticate()
        guard let cachedLoopback else { throw TailscaleNodeError.noAddress }
        return try Self.makeProxyConfiguration(from: cachedLoopback)
    }

    func activateTransport(using proxy: Socks5ProxyConfiguration) {
        ConnectionConfig.shared.tailscaleProxyConfiguration = proxy
        minimuxer.setSocks5Proxy(proxy)
    }

    private func validateTransportSelection() throws {
        let selectedBackend = GatewayBackend(rawValue: UserDefaults.standard.minimuxerGatewayBackend) ?? .idevice
        guard selectedBackend == .idevice else {
            throw TailscaleNodeError.unsupportedGatewayBackend
        }
        let activePairingProtocol = PairingFileManager.shared.preferredProtocol
            ?? PairingFileManager.shared.persistedActiveProtocol
        guard activePairingProtocol == .rppairing else {
            throw TailscaleNodeError.unsupportedPairingProtocol
        }
    }

    private func performStartup() async throws -> String {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        state = .starting

        do {
            var directory = Self.stateDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directory.path
            )
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? directory.setResourceValues(resourceValues)

            let pipe = Pipe()
            let config = Configuration(
                hostName: "sidestore",
                path: directory.path,
                authKey: "", // Empty enables Tailscale's browser-based authorisation.
                controlURL: kDefaultControlURL,
                ephemeral: false // Preserve the node identity across refreshes and launches.
            )
            let logger = SideStoreTailscaleLogger(fileDescriptor: pipe.fileHandleForWriting.fileDescriptor)
            let newNode = try TailscaleNode(config: config, logger: logger)
            node = newNode
            logPipe = pipe

            // Cache this before up(): older libtailscale builds held the actor during
            // interactive login, making later loopback() calls wait behind the login.
            let loopback = try await newNode.loopback()
            try requireCurrentStartup(generation)
            cachedLoopback = loopback

            let task = Task { [weak newNode] () throws -> String in
                guard let node = newNode else { throw TailscaleNodeError.nodeReleased }
                try await node.up()
                guard let ip = try await node.addrs().ip4 else { throw TailscaleNodeError.noAddress }
                return ip
            }
            upTask = task
            startLogReader(pipe: pipe, upTask: task, generation: generation)

            let ip = try await task.value
            try requireCurrentStartup(generation)
            try installProxyIfSelected()
            state = .connected(ip: ip)
            debugLog("[TailscaleNodeManager] Embedded node connected: \(ip)")
            return ip
        } catch {
            guard generation == lifecycleGeneration else { throw error }
            await teardownNode()
            guard generation == lifecycleGeneration else { throw error }
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    private func requireCurrentStartup(_ generation: UInt64) throws {
        guard generation == lifecycleGeneration, !Task.isCancelled else {
            throw CancellationError()
        }
    }

    private func startLogReader(
        pipe: Pipe,
        upTask: Task<String, Error>,
        generation: UInt64
    ) {
        logReaderTask = Task { @MainActor [weak self] in
            do {
                try await AsyncSequenceDrainer.drain(pipe.fileHandleForReading.bytes.lines) { [weak self] line in
                    guard let self, self.lifecycleGeneration == generation else { return }
                    guard let url = Self.authURL(from: line), self.authURLPresentationGate.allowPresentation() else { return }
                    self.state = .authenticating
                    let outcome = await TailscaleWebAuth.present(url: url, dismissWhen: upTask)
                    guard self.lifecycleGeneration == generation else { return }
                    if outcome != .completed {
                        await self.cancelInteractiveLogin(generation: generation)
                    }
                }
            } catch {
                guard let self, self.lifecycleGeneration == generation else { return }
                debugLog("[TailscaleNodeManager] Log stream ended: \(error.localizedDescription)")
            }
        }
    }

    func stop() async {
        // Explicit teardown waits for a foreground recovery already in flight;
        // the recovery path itself uses stopNode() to avoid waiting on itself.
        if let foregroundRecoveryTask {
            _ = await foregroundRecoveryTask.result
        }
        await stopNode()
    }

    private func stopNode() async {
        if let stoppingTask {
            await stoppingTask.value
            return
        }

        lifecycleGeneration &+= 1
        startupFlight.cancel()
        ConnectionConfig.shared.tailscaleProxyConfiguration = nil
        minimuxer.setSocks5Proxy(nil)
        let stopID = UUID()
        stoppingTaskID = stopID
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.teardownNode()
            await self.startupFlight.cancelAndWait()
            self.state = .idle
        }
        stoppingTask = task
        await task.value
        if stoppingTaskID == stopID {
            stoppingTask = nil
            stoppingTaskID = nil
        }
    }

    private func teardownNode() async {
        ConnectionConfig.shared.tailscaleProxyConfiguration = nil
        minimuxer.setSocks5Proxy(nil)
        let nodeToClose = node
        let taskToCancel = upTask
        let readerToCancel = logReaderTask
        let pipeToClose = logPipe

        node = nil
        upTask = nil
        logReaderTask = nil
        logPipe = nil
        cachedLoopback = nil
        authURLPresentationGate.reset()

        taskToCancel?.cancel()
        try? await nodeToClose?.close()
        readerToCancel?.cancel()
        if let pipeToClose {
            try? pipeToClose.fileHandleForWriting.close()
            try? pipeToClose.fileHandleForReading.close()
        }
    }

    /// Explicit sign-out removes the persistent node identity as well as closing it.
    func signOutAndReset() async {
        await stop()
        try? FileManager.default.removeItem(at: Self.stateDirectory())
    }

    private static func stateDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SideStore/tsnet-state", isDirectory: true)
    }

    private func installProxyIfSelected() throws {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        guard let cachedLoopback else { throw TailscaleNodeError.noAddress }
        let proxy = try Self.makeProxyConfiguration(from: cachedLoopback)
        activateTransport(using: proxy)
    }

    private func cancelInteractiveLogin(generation: UInt64) async {
        guard lifecycleGeneration == generation else { return }
        await stopNode()
    }

    private static func makeProxyConfiguration(
        from loopback: TailscaleNode.LoopbackConfig
    ) throws -> Socks5ProxyConfiguration {
        guard let separator = loopback.address.lastIndex(of: ":"),
              let port = UInt16(loopback.address[loopback.address.index(after: separator)...]),
              port > 0 else {
            throw TailscaleNodeError.invalidLoopbackAddress
        }
        let host = String(loopback.address[..<separator]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard host == "127.0.0.1" || host == "::1" else {
            throw TailscaleNodeError.nonLoopbackProxy
        }
        return Socks5ProxyConfiguration(
            address: host,
            port: port,
            username: "tsnet", // TailscaleKit's fixed SOCKS5 username; the password below is runtime-generated.
            password: loopback.proxyCredential
        )
    }

    private static func authURL(from line: String) -> URL? {
        guard let range = line.range(of: "AuthURL is ") else { return nil }
        let rawURL = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL),
              url.scheme == "https",
              url.host?.lowercased() == "login.tailscale.com" else {
            return nil
        }
        return url
    }
}

private enum TailscaleNodeError: LocalizedError {
    case nodeReleased
    case noAddress
    case invalidLoopbackAddress
    case nonLoopbackProxy
    case unsupportedGatewayBackend
    case unsupportedPairingProtocol
    case pairingFileUnavailable
    case foregroundRecoveryFailed(String)

    var errorDescription: String? {
        switch self {
        case .nodeReleased: "Embedded Tailscale stopped before the node could finish starting."
        case .noAddress: "The embedded Tailscale node came up without an IPv4 address."
        case .invalidLoopbackAddress: "TailscaleKit returned an invalid SOCKS5 endpoint."
        case .nonLoopbackProxy: "TailscaleKit returned a non-loopback SOCKS5 endpoint; refusing to send proxy credentials."
        case .unsupportedGatewayBackend: "Embedded Tailscale requires the idevice gateway; other gateway modes remain available without Tailscale."
        case .unsupportedPairingProtocol: "Embedded Tailscale currently requires a Remote Pairing pairing file. Select Remote Pairing in pairing settings."
        case .pairingFileUnavailable: "The Remote Pairing file is unavailable; the embedded transport could not resume."
        case .foregroundRecoveryFailed(let reason): "Foreground recovery could not restore the embedded Tailscale transport: \(reason)"
        }
    }
}

@available(iOS 17.0, *)
struct EmbeddedTailscaleControls: View {
    @ObservedObject private var manager = TailscaleNodeManager.shared

    var body: some View {
        HStack {
            Text("Embedded node")
            Spacer()
            Text(manager.state.description)
                .foregroundColor(.secondary)
        }
        SwiftUI.Button("Authenticate embedded Tailscale node") {
            Task {
                do { try await manager.authenticate() }
                catch { debugLog("[ConnectionConfig] Tailscale authorisation failed: \(error.localizedDescription)") }
            }
        }
    }
}

@available(iOS 17.0, *)
struct EmbeddedTailscaleHealthRow: View {
    @ObservedObject private var manager = TailscaleNodeManager.shared
    var body: some View {
        ConfigRow(label: "Embedded Tailscale", value: manager.state.description)
    }
}
#endif
