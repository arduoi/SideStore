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

private actor TailscaleLifecycleGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().resume()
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
    private var foregroundRecoveryTask: Task<Bool, Error>?
    private var foregroundRecoveryID: UUID?
    private var requiresForegroundTransportValidation = false
    private let lifecycleGate = TailscaleLifecycleGate()

    private init() {}

    private func withLifecycleGate<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        await lifecycleGate.acquire()
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await lifecycleGate.release()
            return result
        } catch {
            await lifecycleGate.release()
            throw error
        }
    }

    private func withLifecycleGate<T>(_ operation: () async -> T) async -> T {
        await lifecycleGate.acquire()
        let result = await operation()
        await lifecycleGate.release()
        return result
    }

    /// Starts or confirms the persistent app-scoped node. A retained Swift object
    /// is not considered proof of health; an already-connected node is checked
    /// through statusJSON(), which does not depend on the cached SOCKS listener.
    func authenticate() async throws {
        if let foregroundRecoveryTask {
            _ = try await foregroundRecoveryTask.value
        }
        try await withLifecycleGate {
            try await authenticateUnlocked()
        }
    }

    private func authenticateUnlocked() async throws {
        try Task.checkCancellation()
        if let stoppingTask {
            await stoppingTask.value
        }
        if case .connected = state, let node {
            switch await probeBackendStatus(node) {
            case .online:
                return
            case .notReady(let detail), .unavailable(let detail):
                throw TailscaleNodeError.backendNotReady(detail)
            }
        }

        try Task.checkCancellation()
        _ = try await startupFlight.run { [weak self] in
            guard let self else { throw TailscaleNodeError.nodeReleased }
            return try await self.performStartup()
        }
    }

    func startIfConfigured() async throws {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        if let foregroundRecoveryTask {
            _ = try await foregroundRecoveryTask.value
        }
        try await withLifecycleGate {
            try await startIfConfiguredUnlocked()
        }
    }

    private func startIfConfiguredUnlocked() async throws {
        try Task.checkCancellation()
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        let proxy = try await prepareForTransportSelectionUnlocked()
        activateTransport(using: proxy)
    }

    func applicationDidEnterBackground() {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        // Keep the userspace node and retained tunnel intact. iOS may suspend
        // their maintenance, but tearing them down would discard viable sessions.
        requiresForegroundTransportValidation = true
    }

    func networkPathDidChange() {
        guard !Task.isCancelled,
              ConnectionConfig.shared.useTailscaleTransport else { return }
        requiresForegroundTransportValidation = true
    }

    func applicationWillEnterForeground() {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        requiresForegroundTransportValidation = true

        Task { @MainActor in
            switch await isMinimuxerReady() {
            case .success(let ready):
                debugLog("[TailscaleNodeManager] foreground readiness completed: \(ready)")
            case .failure(let error):
                debugLog("[TailscaleNodeManager] foreground readiness failed: \(error.localizedDescription)")
            }
        }
    }

    /// Called by app readiness checks as well as the foreground lifecycle hook.
    /// A single flight prevents concurrent refresh and scene callbacks from
    /// restarting the same node twice. The return value permits Minimuxer to
    /// reuse a tunnel that was independently validated on the existing adapter.
    func ensureTransportReadyForCurrentState() async throws -> Bool {
        guard ConnectionConfig.shared.useTailscaleTransport else {
            requiresForegroundTransportValidation = false
            return false
        }
        if let foregroundRecoveryTask {
            return try await foregroundRecoveryTask.value
        }
        guard requiresForegroundTransportValidation else {
            try await withLifecycleGate {
                try await startIfConfiguredUnlocked()
            }
            return false
        }

        let recoveryID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { throw TailscaleNodeError.nodeReleased }
            return try await self.withLifecycleGate {
                try await self.recoverForegroundTransport()
            }
        }
        foregroundRecoveryID = recoveryID
        foregroundRecoveryTask = task
        do {
            let retainedTunnelWasValidated = try await task.value
            if foregroundRecoveryID == recoveryID {
                foregroundRecoveryTask = nil
                foregroundRecoveryID = nil
            }
            return retainedTunnelWasValidated
        } catch {
            if foregroundRecoveryID == recoveryID {
                foregroundRecoveryTask = nil
                foregroundRecoveryID = nil
            }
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

    private enum EmbeddedBackendStatus {
        case online
        case notReady(String)
        case unavailable(String)
    }

    private static let localTransportProbeTimeout: TimeInterval = 5

    private func probeEmbeddedTransport() async -> EmbeddedTransportProbe {
        guard let node else {
            return .definitivelyClosed("no embedded node is retained")
        }

        // Read tsnet's in-memory status independently from loopback(). The
        // status endpoint served through SOCKS can fail precisely when iOS has
        // reclaimed the cached loopback listener.
        let backendStatus = await probeBackendStatus(node)
        let localProbe = await probeLocalSOCKSTransport(node)
        switch localProbe {
        case .healthy:
            switch backendStatus {
            case .online:
                return .healthy
            case .notReady(let reason):
                return .backendNotReady(reason)
            case .unavailable(let reason):
                return .backendNotReady("statusJSON() could not confirm backend health: \(reason)")
            }
        case .definitivelyClosed, .transientFailure, .backendNotReady:
            return localProbe
        }
    }

    private func probeBackendStatus(_ node: TailscaleNode) async -> EmbeddedBackendStatus {
        do {
            let data = try await node.statusJSON()
            let status = try JSONDecoder().decode(IpnState.Status.self, from: data)
            guard status.BackendState == "Running", status.SelfStatus?.Online == true else {
                return .notReady(
                    "BackendState=\(status.BackendState), online=\(String(describing: status.SelfStatus?.Online))"
                )
            }
            return .online
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    /// Exercises the authenticated local SOCKS5 listener without using the
    /// cached endpoint to infer whether tsnet's in-memory backend is alive.
    private func probeLocalSOCKSTransport(_ node: TailscaleNode) async -> EmbeddedTransportProbe {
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
            let (_, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return .transientFailure("LocalAPI returned a non-HTTP response")
            }
            guard response.statusCode == 200 else {
                if response.statusCode == 401 || response.statusCode == 407 {
                    return .definitivelyClosed("local SOCKS5/LocalAPI credentials rejected (HTTP \(response.statusCode))")
                }
                return .backendNotReady("LocalAPI returned HTTP \(response.statusCode)")
            }
            return .healthy
        } catch {
            if Self.isDefinitivelyClosedLocalTransportError(error) {
                return .definitivelyClosed(error.localizedDescription)
            }
            return .transientFailure(error.localizedDescription)
        }
    }

    private func recoverForegroundTransport() async throws -> Bool {
        guard !Task.isCancelled else { throw CancellationError() }
        switch state {
        case .starting, .authenticating:
            try await authenticateUnlocked()
        default:
            break
        }
        guard !Task.isCancelled else { throw CancellationError() }

        if node == nil {
            let proxy = try await prepareForTransportSelectionUnlocked()
            guard !Task.isCancelled else { throw CancellationError() }
            activateTransport(using: proxy)
        } else {
            try installProxyIfSelected()
        }
        guard !Task.isCancelled else { throw CancellationError() }

        let probe = await probeEmbeddedTransport()
        guard !Task.isCancelled else { throw CancellationError() }
        switch probe {
        case .healthy:
            requiresForegroundTransportValidation = false
            debugLog("[TailscaleNodeManager] foreground validation passed: statusJSON and authenticated local SOCKS5/LocalAPI checks both succeeded")
            return false
        case .transientFailure(let reason):
            throw TailscaleNodeError.foregroundRecoveryFailed(
                "the local transport probe failed transiently; the retained node and sessions were left intact (\(reason))"
            )
        case .backendNotReady(let reason):
            let retainedTunnelResult = await minimuxer.core.probeRetainedRPPairingTunnel()
            guard !Task.isCancelled else { throw CancellationError() }
            switch retainedTunnelResult {
            case .alive:
                // The backend status and device session are independent signals.
                // Retain a live RSD-verified CDTunnel, but keep validation pending
                // because the node backend itself has not recovered.
                debugLog("[TailscaleNodeManager] backend status is not ready, but the retained Remote Pairing CDTunnel passed a fresh RSD probe; preserving it")
                return true
            case .transientFailure:
                throw TailscaleNodeError.foregroundRecoveryFailed(
                    "the Tailscale backend is not ready and the retained Remote Pairing probe was inconclusive; the node and session were preserved (\(reason))"
                )
            case .stale:
                throw TailscaleNodeError.backendNotReady(
                    "the Tailscale backend is not ready and the retained Remote Pairing adapter is stale (\(reason))"
                )
            case .notAvailable:
                throw TailscaleNodeError.backendNotReady(reason)
            }
        case .definitivelyClosed(let closedReason):
            let retainedTunnelResult = await minimuxer.core.probeRetainedRPPairingTunnel()
            guard !Task.isCancelled else { throw CancellationError() }
            switch retainedTunnelResult {
            case .alive:
                // The SOCKS loopback may be stale while the independent Remote
                // Pairing adapter still carries a working device session.
                // Preserve both node and adapter; Minimuxer consumes this exact
                // validation rather than issuing a duplicate RSD request.
                debugLog("[TailscaleNodeManager] local SOCKS listener is closed, but the retained Remote Pairing CDTunnel passed a fresh RSD probe; preserving it")
                return true
            case .transientFailure:
                throw TailscaleNodeError.foregroundRecoveryFailed(
                    "the local SOCKS listener is closed, but the retained Remote Pairing probe was inconclusive; the node and session were preserved"
                )
            case .notAvailable:
                debugLog("[TailscaleNodeManager] local SOCKS listener is closed and no matching retained Remote Pairing tunnel is available")
            case .stale:
                debugLog("[TailscaleNodeManager] local SOCKS listener is closed and the retained Remote Pairing adapter was confirmed stale")
            }

            guard ForegroundTransportRecoveryPolicy.shouldRestartEmbeddedNode(
                for: probe.policyResult,
                retainedTunnelIsHealthy: false
            ) else {
                throw TailscaleNodeError.foregroundRecoveryFailed(
                    "the local SOCKS transport is closed but recovery was not authorised (\(closedReason))"
                )
            }
            debugLog("[TailscaleNodeManager] restarting the embedded node and dependent Minimuxer state after definitive local failure: \(closedReason)")
        }

        guard !Task.isCancelled else { throw CancellationError() }
        try await restartEmbeddedTransportForForeground()

        let restartedProbe = await probeEmbeddedTransport()
        guard case .healthy = restartedProbe else {
            throw TailscaleNodeError.foregroundRecoveryFailed(
                "the local SOCKS transport did not recover after one restart (\(restartedProbe.detail ?? "Tailscale backend is not ready"))"
            )
        }

        requiresForegroundTransportValidation = false
        debugLog("[TailscaleNodeManager] foreground recovery succeeded after one serialized embedded-transport restart")
        return false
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
        guard let pairingFile = PairingFileManager.shared.fetchPairingFile() else {
            throw TailscaleNodeError.pairingFileUnavailable
        }
        do {
            try await minimuxerStop()
        } catch {
            debugLog("[TailscaleNodeManager] Minimuxer foreground reset reported: \(error.localizedDescription)")
        }
        await stopNode()

        let proxy = try await prepareForTransportSelectionUnlocked()
        activateTransport(using: proxy)
        try await AppBootManager.shared.startMinimuxerForForegroundRecovery(pairingFile: pairingFile)
    }

    /// Starts and validates the node without changing persisted connection
    /// settings. Settings UI uses this before committing a mode change.
    func prepareForTransportSelection() async throws -> Socks5ProxyConfiguration {
        if let foregroundRecoveryTask {
            _ = try await foregroundRecoveryTask.value
        }
        return try await withLifecycleGate {
            try await prepareForTransportSelectionUnlocked()
        }
    }

    private func prepareForTransportSelectionUnlocked() async throws -> Socks5ProxyConfiguration {
        try Task.checkCancellation()
        try validateTransportSelection()
        try await authenticateUnlocked()
        try Task.checkCancellation()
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
        // Explicit teardown cancels any in-flight startup and foreground
        // recovery before entering the serialized lifecycle gate.
        startupFlight.cancel()
        upTask?.cancel()
        let recoveryTask = foregroundRecoveryTask
        recoveryTask?.cancel()
        _ = await recoveryTask?.result
        await withLifecycleGate {
            await stopNode()
        }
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
        let recoveryTask = foregroundRecoveryTask
        recoveryTask?.cancel()
        startupFlight.cancel()
        upTask?.cancel()
        _ = await recoveryTask?.result
        await withLifecycleGate {
            guard lifecycleGeneration == generation else { return }
            await stopNode()
        }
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
    case backendNotReady(String)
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
        case .backendNotReady(let detail): "The embedded Tailscale backend is not ready: \(detail)"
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
