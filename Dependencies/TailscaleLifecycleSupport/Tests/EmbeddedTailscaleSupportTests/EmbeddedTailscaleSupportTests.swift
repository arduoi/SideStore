import XCTest
@testable import EmbeddedTailscaleSupport

private actor Counter {
    private var value = 0

    func increment() { value += 1 }
    func read() -> Int { value }
}

private actor StartupSignal {
    private var hasSignalled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func signal() {
        hasSignalled = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        guard !hasSignalled else { return }
        await withCheckedContinuation { startedContinuation in
            continuation = startedContinuation
        }
    }
}

private actor LineRecorder {
    private var values: [String] = []

    func append(_ value: String) { values.append(value) }
    func read() -> [String] { values }
}

private enum ExpectedFailure: Error {
    case startup
}

final class EmbeddedTailscaleSupportTests: XCTestCase {
    func testForegroundRecoveryUsesLiveStatusAndReadiness() {
        XCTAssertFalse(ForegroundTransportRecoveryPolicy.shouldRestart(
            nodeBackendRunningAndOnline: true,
            deviceReady: true
        ))
        XCTAssertTrue(ForegroundTransportRecoveryPolicy.shouldRestart(
            nodeBackendRunningAndOnline: true,
            deviceReady: false
        ), "a cached connected state must not mask a stale device route")
        XCTAssertTrue(ForegroundTransportRecoveryPolicy.shouldRestart(
            nodeBackendRunningAndOnline: false,
            deviceReady: true
        ))
    }

    func testBackgroundTransportSuspensionWaitsForGraceAndActiveWork() {
        XCTAssertEqual(BackgroundTransportSuspensionPolicy.handoffGraceNanoseconds, 20_000_000_000)
        XCTAssertFalse(BackgroundTransportSuspensionPolicy.shouldSuspend(
            isBackground: true,
            isTransportConfigured: true,
            hasActiveOperation: false,
            graceElapsed: false
        ))
        XCTAssertFalse(BackgroundTransportSuspensionPolicy.shouldSuspend(
            isBackground: true,
            isTransportConfigured: true,
            hasActiveOperation: true,
            graceElapsed: true
        ))
        XCTAssertFalse(BackgroundTransportSuspensionPolicy.shouldSuspend(
            isBackground: false,
            isTransportConfigured: true,
            hasActiveOperation: false,
            graceElapsed: true
        ))
        XCTAssertFalse(BackgroundTransportSuspensionPolicy.shouldSuspend(
            isBackground: true,
            isTransportConfigured: false,
            hasActiveOperation: false,
            graceElapsed: true
        ))
        XCTAssertTrue(BackgroundTransportSuspensionPolicy.shouldSuspend(
            isBackground: true,
            isTransportConfigured: true,
            hasActiveOperation: false,
            graceElapsed: true
        ))
    }

    @MainActor
    func testOverlappingStartupRequestsShareOneOperation() async throws {
        let gate = AsyncSingleFlight<String>()
        let counter = Counter()

        let first = Task {
            try await gate.run {
                await counter.increment()
                try await Task.sleep(nanoseconds: 50_000_000)
                return "connected"
            }
        }
        let second = Task {
            try await gate.run {
                await counter.increment()
                return "duplicate"
            }
        }

        let values = try await (first.value, second.value)
        XCTAssertEqual(values.0, values.1)
        let startupCount = await counter.read()
        XCTAssertEqual(startupCount, 1)
    }

    @MainActor
    func testFailedStartupClearsGateForRetry() async throws {
        let gate = AsyncSingleFlight<String>()
        let counter = Counter()

        do {
            _ = try await gate.run {
                await counter.increment()
                throw ExpectedFailure.startup
            }
            XCTFail("Expected startup failure")
        } catch is ExpectedFailure {
            // Expected: the failed flight must be cleared below.
        }

        let retry = try await gate.run {
            await counter.increment()
            return "connected"
        }
        XCTAssertEqual(retry, "connected")
        let attemptCount = await counter.read()
        XCTAssertEqual(attemptCount, 2)
    }

    @MainActor
    func testCancellationWaitsForStartupBeforeAllowingRetry() async throws {
        let gate = AsyncSingleFlight<String>()
        let counter = Counter()
        let started = StartupSignal()
        let first = Task {
            try await gate.run {
                await counter.increment()
                await started.signal()
                try await Task.sleep(nanoseconds: 10_000_000_000)
                return "unexpected success"
            }
        }

        await started.wait()
        gate.cancel()
        await gate.cancelAndWait()
        do {
            _ = try await first.value
            XCTFail("Expected startup cancellation")
        } catch is CancellationError {
            // Expected: cancellation must finish before the flight can be retried.
        }

        let retry = try await gate.run {
            await counter.increment()
            return "connected"
        }
        XCTAssertEqual(retry, "connected")
        let attemptCount = await counter.read()
        XCTAssertEqual(attemptCount, 2)
    }

    func testAuthPromptGateResetsAfterFailure() {
        var gate = AuthURLPresentationGate()
        XCTAssertTrue(gate.allowPresentation())
        XCTAssertFalse(gate.allowPresentation(), "duplicate auth lines must not reopen the sheet")

        gate.reset()
        XCTAssertTrue(gate.allowPresentation(), "a retry must be able to present a new auth URL")
    }

    @MainActor
    func testLogDrainerContinuesAfterRunningLine() async throws {
        let recorder = LineRecorder()
        let lines = AsyncStream<String> { continuation in
            continuation.yield("Switching ipn state NoState -> Running")
            continuation.yield("later Go log message")
            continuation.finish()
        }

        try await AsyncSequenceDrainer.drain(lines) { line in
            await recorder.append(line)
        }

        let drainedLines = await recorder.read()
        XCTAssertEqual(drainedLines, ["Switching ipn state NoState -> Running", "later Go log message"])
    }

    @MainActor
    func testFailedTransportPreparationDoesNotCommitSettings() async {
        var useLocalVPN = true
        var useTailscaleTransport = false
        let original = (useLocalVPN, useTailscaleTransport)

        do {
            try await ConnectionSettingsTransaction.prepareAndCommit(
                prepare: { () async throws -> String in throw ExpectedFailure.startup },
                commit: { _ in
                    useLocalVPN = false
                    useTailscaleTransport = true
                }
            )
            XCTFail("Expected transport preparation failure")
        } catch is ExpectedFailure {
            // Expected: the connection mode must remain untouched.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(useLocalVPN, original.0)
        XCTAssertEqual(useTailscaleTransport, original.1)
    }
}
