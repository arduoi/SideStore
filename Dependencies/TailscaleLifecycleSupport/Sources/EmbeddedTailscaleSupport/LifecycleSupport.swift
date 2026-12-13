import Foundation

/// Coalesces concurrent startup requests and clears the flight after either
/// success or failure so a later caller can retry.
@MainActor
public final class AsyncSingleFlight<Value: Sendable> {
    private struct Flight {
        let id: UUID
        let task: Task<Value, Error>
    }

    private var inFlight: Flight?

    public init() {}

    public func run(
        _ operation: @escaping @MainActor @Sendable () async throws -> Value
    ) async throws -> Value {
        if let inFlight {
            return try await inFlight.task.value
        }

        let id = UUID()
        let task = Task { @MainActor in try await operation() }
        inFlight = Flight(id: id, task: task)
        do {
            let value = try await task.value
            clearFlight(id: id)
            return value
        } catch {
            clearFlight(id: id)
            throw error
        }
    }

    public func cancel() {
        inFlight?.task.cancel()
    }

    /// Cancels startup without making the gate available to a second operation
    /// until the current operation has actually returned.
    public func cancelAndWait() async {
        guard let flight = inFlight else { return }
        flight.task.cancel()
        _ = await flight.task.result
        clearFlight(id: flight.id)
    }

    private func clearFlight(id: UUID) {
        guard inFlight?.id == id else { return }
        inFlight = nil
    }
}

/// One-shot gate for suppressing duplicate interactive authentication prompts
/// during a single startup attempt. Reset it on failure or teardown.
public struct AuthURLPresentationGate: Sendable {
    private var hasPresented = false

    public init() {}

    public mutating func allowPresentation() -> Bool {
        guard !hasPresented else { return false }
        hasPresented = true
        return true
    }

    public mutating func reset() {
        hasPresented = false
    }
}

/// Drains the full async sequence. A consumer may react to a "Running" line,
/// but that must not terminate the reader while the producer still owns a pipe.
public enum AsyncSequenceDrainer {
    public static func drain<S: AsyncSequence>(
        _ sequence: S,
        consume: @escaping @MainActor @Sendable (S.Element) async -> Void
    ) async throws where S.Element: Sendable {
        for try await element in sequence {
            await consume(element)
        }
    }
}

/// Keeps the embedded transport available briefly for an iOS Settings handoff,
/// but permits teardown once that grace expires and no app operation is active.
public enum BackgroundTransportSuspensionPolicy {
    public static let handoffGraceNanoseconds: UInt64 = 20_000_000_000

    public static func shouldSuspend(
        isBackground: Bool,
        isTransportConfigured: Bool,
        hasActiveOperation: Bool,
        graceElapsed: Bool
    ) -> Bool {
        isBackground && isTransportConfigured && !hasActiveOperation && graceElapsed
    }
}

/// A foreground probe must exercise the local authenticated SOCKS5/LocalAPI
/// route independently of the remote device's pairing port.
public enum EmbeddedTransportProbeResult: Equatable, Sendable {
    case healthy
    case definitivelyClosed
    case transientFailure
    case backendNotReady
}

/// Only a definitive local transport failure justifies destroying and
/// recreating the embedded node. Device-port failures and timeouts are not.
public enum ForegroundTransportRecoveryPolicy {
    public static func shouldRestartEmbeddedNode(for probe: EmbeddedTransportProbeResult) -> Bool {
        probe == .definitivelyClosed
    }
}

/// Runs a fallible preparation step before applying settings. The commit closure
/// is never called when preparation fails, preserving the previous configuration.
@MainActor
public enum ConnectionSettingsTransaction {
    public static func prepareAndCommit<Prepared>(
        prepare: @MainActor () async throws -> Prepared,
        commit: @MainActor (Prepared) -> Void
    ) async throws {
        let prepared = try await prepare()
        commit(prepared)
    }
}
