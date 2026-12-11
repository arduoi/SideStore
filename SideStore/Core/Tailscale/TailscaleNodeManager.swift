#if os(iOS)
import Combine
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
    private var logPipe: Pipe?
    private var cachedLoopback: TailscaleNode.LoopbackConfig?
    private var didPresentAuthURL = false

    private init() {}

    /// Starts the persistent app-scoped node, opening Tailscale's interactive
    /// browser flow only when the node reports that authorisation is required.
    func authenticate() async throws {
        if case .connected = state { return }
        if let upTask {
            let ip = try await upTask.value
            try completeConnection(ip: ip)
            return
        }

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
            cachedLoopback = try await newNode.loopback()
            let task = Task { [weak newNode] () throws -> String in
                guard let node = newNode else { throw TailscaleNodeError.nodeReleased }
                try await node.up()
                guard let ip = try await node.addrs().ip4 else { throw TailscaleNodeError.noAddress }
                return ip
            }
            upTask = task

            let reader = Task { @MainActor [weak self] in
                do {
                    for try await line in pipe.fileHandleForReading.bytes.lines {
                        guard let self else { return }
                        if let url = Self.authURL(from: line), !self.didPresentAuthURL {
                            self.didPresentAuthURL = true
                            self.state = .authenticating
                            let outcome = await TailscaleWebAuth.present(url: url, dismissWhen: task)
                            if outcome != .completed {
                                await self.cancelInteractiveLogin()
                                return
                            }
                        }
                        if Self.reportsRunning(line) { return }
                    }
                } catch {
                    debugLog("[TailscaleNodeManager] Log stream ended: \(error.localizedDescription)")
                }
            }

            let ip = try await task.value
            reader.cancel()
            try completeConnection(ip: ip)
        } catch {
            if case .idle = state { return }
            upTask?.cancel()
            upTask = nil
            try? await node?.close()
            node = nil
            logPipe = nil
            cachedLoopback = nil
            ConnectionConfig.shared.tailscaleProxyConfiguration = nil
            minimuxer.setSocks5Proxy(nil)
            state = .failed(error.localizedDescription)
            throw error
        }
    }

    func startIfConfigured() async throws {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        let selectedBackend = GatewayBackend(rawValue: UserDefaults.standard.minimuxerGatewayBackend) ?? .idevice
        guard selectedBackend == .idevice else {
            throw TailscaleNodeError.unsupportedGatewayBackend
        }
        let activePairingProtocol = PairingFileManager.shared.preferredProtocol
            ?? PairingFileManager.shared.persistedActiveProtocol
        guard activePairingProtocol == .rppairing else {
            throw TailscaleNodeError.unsupportedPairingProtocol
        }
        try await authenticate()
        try installProxyIfSelected()
    }

    func stop() async {
        upTask?.cancel()
        upTask = nil
        try? await node?.close()
        node = nil
        logPipe = nil
        cachedLoopback = nil
        didPresentAuthURL = false
        ConnectionConfig.shared.tailscaleProxyConfiguration = nil
        minimuxer.setSocks5Proxy(nil)
        state = .idle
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

    private func completeConnection(ip: String) throws {
        guard node != nil else { throw TailscaleNodeError.nodeReleased }
        try installProxyIfSelected()
        state = .connected(ip: ip)
        debugLog("[TailscaleNodeManager] Embedded node connected: \(ip)")
    }

    private func installProxyIfSelected() throws {
        guard ConnectionConfig.shared.useTailscaleTransport else { return }
        guard let cachedLoopback else { throw TailscaleNodeError.noAddress }
        let proxy = try Self.makeProxyConfiguration(from: cachedLoopback)
        ConnectionConfig.shared.tailscaleProxyConfiguration = proxy
        minimuxer.setSocks5Proxy(proxy)
    }

    private func cancelInteractiveLogin() async {
        state = .idle
        upTask?.cancel()
        try? await node?.close()
        upTask = nil
        node = nil
        logPipe = nil
        cachedLoopback = nil
        didPresentAuthURL = false
        ConnectionConfig.shared.tailscaleProxyConfiguration = nil
        minimuxer.setSocks5Proxy(nil)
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

    private static func reportsRunning(_ line: String) -> Bool {
        line.contains("Switching ipn state") && line.contains("-> Running")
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
