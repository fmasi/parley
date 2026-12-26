import Foundation
import TranscriberCore
import os

/// Reaches a summary endpoint once after Settings' Save so macOS 15+'s Local Network prompt, if any, appears there and
/// not after a meeting (`LocalNetworkEndpoint`). Never while Parley records, starts or transcribes: a Save then owes
/// the probe to the next launch (UserDefaults `localNetworkProbeOwed`), never to the return to idle, when the rename
/// dialog and the summary come up. One request with no body (HEAD), no meeting content.
@MainActor
enum LocalNetworkProbe {
    private static let owedKey = "localNetworkProbeOwed"

    private static var owed: String? {
        get { UserDefaults.standard.string(forKey: owedKey) }
        set { UserDefaults.standard.set(newValue, forKey: owedKey) }
    }

    /// After a Settings Save. `endpoint`: the saved endpoint while summaries are on, else nil. Returns whether the
    /// probe was owed to the next launch (the field's caption).
    @discardableResult
    static func afterSave(endpoint: String?, changed: Bool, activity: PermissionActivity) -> Bool {
        switch LocalNetworkEndpoint.onSave(endpoint: endpoint, changed: changed, activity: activity) {
        case .nothing:
            return owed != nil && owed == endpoint
        case .clearOwed:
            owed = nil
        case .reachNow:
            owed = nil
            if let endpoint { reach(endpoint) }
        case .owe(let endpoint):
            owed = endpoint
            Logger.config.info("Summary endpoint saved while Parley is busy: its Local Network check waits for the next launch")
            return true
        }
        return false
    }

    /// At launch, once the launch's own checks ran.
    static func atLaunch(current: String?, activity: PermissionActivity, onboarded: Bool) {
        switch LocalNetworkEndpoint.atLaunch(owed: owed, current: current, activity: activity, onboarded: onboarded) {
        case .nothing: break
        case .clearOwed: owed = nil
        case .reach:
            owed = nil
            if let current { reach(current) }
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
                Logger.config.info("Summary endpoint reached (Local Network check): HTTP \(status, privacy: .public)")
            } catch let error as URLError {
                // The code only (a number: -1009 offline, -1001 timed out…); the error itself can name the host.
                let code = error.code.rawValue
                Logger.config.notice("Summary endpoint not reached (Local Network check): URLError \(code, privacy: .public)")
            } catch {
                Logger.config.notice("Summary endpoint not reached (Local Network check): \(error, privacy: .private)")
            }
        }
    }
}
