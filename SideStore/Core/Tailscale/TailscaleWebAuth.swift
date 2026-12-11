#if os(iOS)
// Adapted from indiagrams/tunnelless; MIT license text is in THIRD_PARTY_NOTICES.md.
import AuthenticationServices
import Foundation
import UIKit

/// Presents Tailscale's interactive authorisation in an in-app sheet. Tailscale
/// does not redirect to an app callback URL, so node startup dismisses the sheet.
@MainActor
enum TailscaleWebAuth {
    enum Outcome: Equatable {
        case completed
        case cancelled
        case failedToPresent
    }

    static func present(url: URL, dismissWhen upTask: Task<String, Error>?) async -> Outcome {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        guard let scene else { return .failedToPresent }

        let presenter = ScenePresenter(scene: scene)
        return await withCheckedContinuation { continuation in
            let state = LoginState(continuation: continuation, presenter: presenter)
            let session = makeSession(url: url, state: state)
            state.session = session
            session.presentationContextProvider = presenter
            session.prefersEphemeralWebBrowserSession = false
            guard session.start() else {
                state.finish(.failedToPresent)
                return
            }
            guard let upTask else { return }
            state.watcher = Task { @MainActor in
                try? await upTask.value
                guard !Task.isCancelled else { return }
                state.autoDismissed = true
                session.cancel()
                await Task.yield()
                state.finish(.completed)
            }
        }
    }

    // Keep the ObjC completion handler nonisolated. ASWebAuthenticationSession
    // may invoke it off-main; the state transition is explicitly hopped to MainActor.
    private nonisolated static func makeSession(
        url: URL,
        state: LoginState
    ) -> ASWebAuthenticationSession {
        ASWebAuthenticationSession(url: url, callbackURLScheme: nil) { _, error in
            let wasCancelled =
                (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
            Task { @MainActor in
                state.finish(state.autoDismissed ? .completed : (wasCancelled ? .cancelled : .completed))
            }
        }
    }

    @MainActor
    private final class LoginState {
        private var continuation: CheckedContinuation<Outcome, Never>?
        var session: ASWebAuthenticationSession?
        var watcher: Task<Void, Never>?
        var autoDismissed = false
        // The session keeps this provider weakly; retain it for the sheet lifetime.
        let presenter: ScenePresenter

        init(continuation: CheckedContinuation<Outcome, Never>, presenter: ScenePresenter) {
            self.continuation = continuation
            self.presenter = presenter
        }

        func finish(_ outcome: Outcome) {
            guard let continuation else { return }
            self.continuation = nil
            watcher?.cancel()
            continuation.resume(returning: outcome)
        }
    }

    private final class ScenePresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
        let scene: UIWindowScene
        init(scene: UIWindowScene) { self.scene = scene }
        func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
            scene.windows.first ?? ASPresentationAnchor()
        }
    }
}
#endif
