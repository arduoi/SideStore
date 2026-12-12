#if os(iOS)
import Combine
import EmbeddedTailscaleSupport
import Foundation
import Minimuxer
import SwiftUI
import TailscaleKit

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

    private init() {}

    /// Starts the persistent app-scoped node, opening Tailscale's interactive
    /// browser flow only when the node reports that authorisation is required.
    func authenticate() async throws {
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
        await stop()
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

    var errorDescription: String? {
        switch self {
        case .nodeReleased: "Embedded Tailscale stopped before the node could finish starting."
        case .noAddress: "The embedded Tailscale node came up without an IPv4 address."
        case .invalidLoopbackAddress: "TailscaleKit returned an invalid SOCKS5 endpoint."
        case .nonLoopbackProxy: "TailscaleKit returned a non-loopback SOCKS5 endpoint; refusing to send proxy credentials."
        case .unsupportedGatewayBackend: "Embedded Tailscale requires the idevice gateway; other gateway modes remain available without Tailscale."
        case .unsupportedPairingProtocol: "Embedded Tailscale currently requires a Remote Pairing pairing file. Select Remote Pairing in pairing settings."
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
