import SwiftUI
import TranscriberCore

/// Display metadata for a recording permission, shared by Setup, Settings, and the repair window.
extension CapturePermission {
    var tile: IconTile {
        switch self {
        case .microphone: return IconTile(systemImage: "mic.fill", color: .red)
        case .screenRecording: return IconTile(systemImage: "rectangle.inset.filled.and.person.filled", color: .blue)
        case .systemAudioRecording: return IconTile(systemImage: "speaker.wave.2.fill", color: .blue)
        }
    }

    var detail: String {
        switch self {
        case .microphone: return "Record your voice during meetings"
        case .screenRecording: return "Capture system audio from meeting apps"
        case .systemAudioRecording: return "Capture the other side of calls and meetings"
        }
    }

    var pane: PrivacyPane {
        switch self {
        case .microphone: return .microphone
        case .screenRecording: return .screenRecording
        case .systemAudioRecording: return .systemAudioRecording
        }
    }
}

/// Display metadata for every permission purpose (Setup and Settings rows).
extension PermissionKind {
    var tile: IconTile {
        switch self {
        case .microphone: return CapturePermission.microphone.tile
        case .systemAudioRecording: return CapturePermission.systemAudioRecording.tile
        case .screenRecording: return CapturePermission.screenRecording.tile
        case .calendar: return IconTile(systemImage: "calendar", color: .orange)
        case .notifications: return IconTile(systemImage: "bell.badge.fill", color: .purple)
        }
    }

    var pane: PrivacyPane {
        switch item {
        case .microphone: return .microphone
        case .systemAudioRecording: return .systemAudioRecording
        case .screenRecording: return .screenRecording
        case .calendar: return .calendar
        case .notifications: return .notifications
        }
    }
}

/// The optional rows skipped at onboarding, remembered across launches (spec §3.3: a skipped row is not asked again).
@MainActor
enum PermissionSkips {
    private static let key = "permissionsSkipped"

    static func load(into manager: PermissionManager) {
        manager.skipped = PermissionPlan.skipped(fromStored: UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func skip(_ kind: PermissionKind, in manager: PermissionManager) {
        manager.skipped.insert(kind)
        UserDefaults.standard.set(manager.skipped.map(\.rawValue).sorted(), forKey: key)
    }
}

/// The "Grant" action for a permission. Asking is only useful while macOS can still show its prompt, so
/// when it can't the user is taken to the Settings pane where the fix actually is, rather than left with a
/// button that does nothing. Every prompt goes through `PermissionManager.request(_:origin:)`, which refuses
/// one Parley's state does not allow (no surprise prompts); refused, nothing is opened either.
@MainActor
func grantPermission(_ kind: PermissionKind, using manager: PermissionManager, origin: PermissionRequestOrigin) async {
    guard await manager.mayRequest(kind, origin: origin) else { return }
    // CGRequestScreenCaptureAccess never prompts again after a first refusal.
    if kind.item == .screenRecording { PrivacyPane.screenRecording.open() }
    await manager.request(kind, origin: origin)
    if kind == .microphone { NotificationCenter.default.post(name: .parleyMicrophoneAccessMayHaveChanged, object: nil) }
    // A System Audio request that ended without an answer (no prompt, still "never asked") can't be
    // fixed by asking again. `.denied` needs no help: the row already offers "Open Settings".
    if kind == .systemAudioRecording, manager.status(for: kind) == .notDetermined {
        PrivacyPane.systemAudioRecording.open()
    }
}

@MainActor
func grantPermission(_ permission: CapturePermission, using manager: PermissionManager, origin: PermissionRequestOrigin) async {
    await grantPermission(permission.kind, using: manager, origin: origin)
}

/// The repair window (#220, #174): names exactly which recording permission is missing and fixes it
/// in one click. Refreshes every 2 s while open, which is the only time anything polls, and reports
/// back as soon as everything it lists is granted.
struct PermissionRepairView: View {
    let permissionManager: PermissionManager
    let appState: AppState
    /// The permissions this window was opened for. Rows stay listed (turning green) once fixed.
    let permissions: [CapturePermission]
    /// Opened because of a recording (starting or running): word it that way even in the moment
    /// before the phase flips to `.recording`.
    let assumeRecording: Bool
    /// The permissions whose side this recording's start left out (`CaptureStreamPlan`): that side stays out of this
    /// recording, a Grant is for the next one. Read only while recording.
    /// Read live (the coordinator is observable): a window opened before the start, or kept open across it, follows.
    var leftOutThisRecording: () -> Set<CapturePermission> = { [] }
    let onResolved: () -> Void
    let onDismiss: () -> Void

    /// Read live, so a window opened before a recording started says the right thing once it has.
    private var isRecording: Bool { assumeRecording || appState.isRecording }

    static let preferredSize = NSSize(width: 460, height: 300)

    private var unresolved: [CapturePermission] {
        permissions.filter { !permissionManager.status(of: $0).isGranted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text(isRecording ? "Parley isn’t recording everything" : "Parley needs a permission to record")
                        .font(.headline)
                    Text(explanation)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            VStack(spacing: 10) {
                ForEach(permissions, id: \.self) { permission in
                    PermissionRow(
                        tile: permission.tile,
                        name: permission.displayName,
                        detail: grantWaitsForIdle(permission)
                            ? "Grant it after this recording: macOS restarts Parley to apply Screen Recording."
                            : permission.detail,
                        status: permissionManager.status(of: permission),
                        pane: permission.pane,
                        onGrant: { Task { await grantPermission(permission, using: permissionManager, origin: .repairWindow) } }
                    )
                }
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text("This window closes by itself once the permission is granted.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Later") { onDismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: Self.preferredSize.width)
        .task {
            // Poll only while this window is open: the user is fixing the permission in System
            // Settings right now, and Parley has no notification for the change.
            while !Task.isCancelled {
                await permissionManager.refresh(permissions)
                // This window may have been replaced while the refresh was in flight: a cancelled
                // task must not close its successor.
                if Task.isCancelled { return }
                if unresolved.isEmpty {
                    onResolved()
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// A Grant the policy refuses now (Screen Recording while Parley records: its Quit & Reopen would stop the call).
    private func grantWaitsForIdle(_ permission: CapturePermission) -> Bool {
        let activity = PermissionActivity.of(isIdle: appState.isIdle,
                                             startInFlight: TranscriberApp.busyCoordinator?.isStartInFlight ?? false)
        return !permissionManager.status(of: permission).isGranted
            && !permissionManager.mayRequest(permission.kind, origin: .repairWindow, activity: activity)
    }

    private var explanation: String {
        let shown = unresolved.isEmpty ? permissions : unresolved
        let off = CaptureReadiness.offPhrase(for: shown)
        if isRecording, !leftOutThisRecording().isDisjoint(with: unresolved.isEmpty ? permissions : unresolved) {
            // Never opened at the start (opening it would have prompted): it cannot join this call now.
            return "\(off), so this recording started without that side and goes on without it. Grant it now and your next recording captures everything."
        }
        if isRecording {
            return unresolved.contains(.systemAudioRecording) || unresolved.contains(.screenRecording)
                ? "\(off), so the other side of the call is not being captured. Your recording continues; grant it and remote audio resumes in this same recording."
                : "\(off), so part of this meeting is not being captured. Your recording continues; grant it to fix it."
        }
        return "\(off). Parley needs it to record meetings. Grant it now so your next recording captures everything."
    }
}
