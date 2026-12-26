import Foundation
import Observation
import TranscriberCore
import os

/// Reaches a summary endpoint once after Settings' Save so macOS 15+'s Local Network prompt, if any, appears there and
/// not after a meeting (`LocalNetworkEndpoint`). Never while Parley records, starts or transcribes: a Save then is
/// remembered and reached at the next return to idle. One request with no body (HEAD), no meeting content.
@MainActor
enum LocalNetworkProbe {
    private static var pending: String?
    private static var watching = false

    /// Decides, and reaches the endpoint now or once Parley is idle. Returns the decision (the field's caption).
    @discardableResult
    static func afterSave(endpoint: String, appState: AppState, coordinator: RecordingCoordinator?) -> LocalNetworkEndpoint.Probe {
        let decision = LocalNetworkEndpoint.probe(endpoint: endpoint, activity: activity(appState, coordinator))
        switch decision {
        case .none:
            pending = nil
        case .now:
            pending = nil
            reach(endpoint)
        case .whenIdle:
            pending = endpoint
            Logger.config.info("Summary endpoint saved while Parley is busy: reached once it is idle")
            watch(appState, coordinator)
        }
        return decision
    }

    private static func activity(_ appState: AppState, _ coordinator: RecordingCoordinator?) -> PermissionActivity {
        PermissionActivity.of(isIdle: appState.isIdle, startInFlight: coordinator?.isStartInFlight ?? false)
    }

    /// Follows the phase and a start in flight (no timer) until Parley is idle, then reaches what is pending.
    private static func watch(_ appState: AppState, _ coordinator: RecordingCoordinator?) {
        guard !watching else { return }
        watching = true
        observe(appState, coordinator)
    }

    private static func observe(_ appState: AppState, _ coordinator: RecordingCoordinator?) {
        let idleNow = withObservationTracking {
            activity(appState, coordinator) == .idle
        } onChange: {
            Task { @MainActor in observe(appState, coordinator) }
        }
        guard idleNow else { return }
        watching = false
        if let endpoint = pending {
            pending = nil
            reach(endpoint)
        }
    }

    private static func reach(_ endpoint: String) {
        let text = endpoint.contains("://") ? endpoint : "http://" + endpoint
        guard let url = URL(string: text) else { return }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "HEAD"
        Task.detached(priority: .utility) {
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                Logger.config.info("Summary endpoint reached on Save (Local Network check): HTTP \(status, privacy: .public)")
            } catch let error as URLError {
                // The code only (a number: -1009 offline, -1001 timed out…); the error itself can name the host.
                let code = error.code.rawValue
                Logger.config.notice("Summary endpoint not reached on Save (Local Network check): URLError \(code, privacy: .public)")
            } catch {
                Logger.config.notice("Summary endpoint not reached on Save (Local Network check): \(error, privacy: .private)")
            }
        }
    }
}
