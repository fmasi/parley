import AppKit
import TranscriberCore

/// Forwards the Mac's sleep and wake to the coordinator (§8.10). Logout, shutdown and restart all arrive as
/// `willPowerOffNotification`: that only notes the kind of termination coming — the recording is stopped when
/// the quit itself arrives (`AppTerminationDelegate`, L10 review 53), so a cancelled logout keeps recording.
/// Fast user switching (`sessionDidResignActiveNotification`) is deliberately not observed: the recording
/// continues.
/// A volume mount and a wake also retry the sessions a relaunch could not finish (an unplugged drive,
/// L follow-up 35), and tell the library index the recordings folder may have changed (#152: a drive plugged back in, a
/// share that answers again): event-driven, never a timer.
@MainActor
final class SystemEventObserver {
    private var observers: [NSObjectProtocol] = []

    /// `libraryMayHaveChanged`: a wake (false) or a volume mount (true); the library index reconciles everything.
    init(coordinator: RecordingCoordinator, libraryMayHaveChanged: @escaping @MainActor (_ volumeMounted: Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        // `.main`: every handler runs on the main thread, where the coordinator lives.
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak coordinator] _ in
            MainActor.assumeIsolated { coordinator?.systemWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak coordinator] _ in
            MainActor.assumeIsolated {
                libraryMayHaveChanged(false)
                guard let coordinator else { return }
                coordinator.systemDidWake()
                Task { await coordinator.retryPendingSessions() }
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak coordinator] _ in
            MainActor.assumeIsolated {
                libraryMayHaveChanged(true)
                guard let coordinator else { return }
                Task { await coordinator.retryPendingSessions() }
            }
        })
        observers.append(center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak coordinator] _ in
            // Synchronous, never in a Task (L review 85): the process can end right after this handler returns.
            MainActor.assumeIsolated {
                AppTerminationDelegate.powerOffSeenAt = Date()
                coordinator?.markPowerOffDuringFinalize()   // time-boxed: a cancelled logout withdraws it (L review 174)
            }
        })
    }
}
