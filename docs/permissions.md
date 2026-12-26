# Permissions

The owner's rule: **no surprise prompts.** Every permission Parley can need is set up at onboarding (first
launch): the mandatory ones are required before Continue, the optional ones are offered with a Skip. Every
launch checks them all, so the app knows its state. A macOS prompt never appears in the middle of a flow: a
call, a recording's start, a re-detect, a summary, an export, an agent's read.

The rules live in `TranscriberCore/PermissionPolicy.swift` and are tested in `PermissionPolicyTests`:

- `PermissionPlan.onboardingRows`: what Setup shows, by tier. One TCC item appears once, in its strictest
  tier (Screen Recording is mandatory on ScreenCaptureKit, optional for screenshots).
- `PermissionPromptPolicy.mayRequest`: every request in the app goes through `PermissionManager.request(_:origin:)`,
  which asks this first. No prompt without a click (`origin: .automatic` never). While Parley records, starts a
  recording or transcribes, only the repair window may ask, and only for a permission that recording needs.
- `CaptureReadiness.startGate`: a recording whose capture would prompt (a required permission never asked for)
  is held. The repair window lists it with Grant, and the recording starts once it is granted. A denied
  permission raises no prompt, so it holds nothing: the recording starts and the repair window says what is off.
- `PermissionPlan.launchReport`: the launch check's findings. Mandatory gaps open the repair window
  (`CaptureReadiness.launchDecision`), optional ones are logged and shown in Settings, never in a window.

## The table

| Permission | Why | Tier | When asked | If denied |
|---|---|---|---|---|
| Microphone (`kTCCServiceMicrophone`) | Your side of the call | Mandatory | Setup → Grant. Never by a level meter (`InputLevelMonitor` opens no device without the grant) and never by a recording's start (`startGate`) | The repair window at launch and at record start; the helper refuses the mic (`MicCaptureError.unauthorized`) |
| System Audio Recording (`kTCCServiceAudioCapture`, private SPI, gotcha 70) | The other side, with the Core Audio tap (default) | Mandatory with `system_audio_source: core_audio_tap` | Setup → Grant. The repair window's Grant (also during a recording, to fix it) | Repair window; the tap's exact-zero evidence re-checks mid-call (#220) |
| Screen Recording (`kTCCServiceScreenCapture`) | The other side, with ScreenCaptureKit (legacy, #221) | Mandatory with `system_audio_source: sck` | Setup → Grant (opens System Settings; `CGRequestScreenCaptureAccess` prompts once only) | Repair window. `CGPreflightScreenCaptureAccess` cannot tell denied from never asked, so a refused SCK user is held at each start until it is granted |
| Screen Recording, for screenshots | One image of the call window per press (docs/specs/meeting-screenshots.md) | Optional | Setup row with Skip, once `ScreenshotPermission.featureShipped` is on; Settings → Permissions while idle. Never while recording | The screenshot is refused and recorded as such (spec §3.3); `PermissionManager.noteCaptureDeclined` corrects a cached preflight |
| Calendar (EventKit full access) | Names the recording after the current meeting | Optional | Setup row with Skip; Settings while idle | No name from the calendar; every lookup reads the status first and opens no store without full access (gotcha 102) |
| Notifications | Completion, failure and alarm notices | Optional | Setup row with Skip; Settings or the menu's "Turn On" while idle | The menu says alerts are off (#150); posting never prompts |
| Files & Folders: Documents (`~/Documents/Recordings`, the default) | Where recordings are written | Mandatory (it is where Parley writes) | Setup → Continue creates, lists and writes a probe file in the chosen folder. Nothing at launch touches the folder before onboarding (`mayTouchRecordingsFolderAtLaunch`) | Setup says so with Open Settings; Continue retries |
| Files & Folders: removable or network volume | A recordings folder on another drive | Only if chosen | Choosing the folder in an open panel is the consent; Setup's Continue probes it | Unreachable-folder paths (recovery waits, the library says "not answering") |
| Local Network (macOS 15+) | A summary endpoint on the LAN (not loopback) | Only if configured | Settings → Save reaches the endpoint once (no body, no meeting content), so the prompt appears there; the field says so beforehand | The summary fails and says so (#134) |
| Background items (LaunchAgent, Login Items) | Relaunch after a crash; launch at login | Not a prompt | The LaunchAgent is installed at launch (first launch = onboarding), which macOS announces with a "Background Items Added" notification. Launch at login is a Settings toggle (`SMAppService`) | Crash protection row says it is off |
| Keychain (summary API key, voice-print key) | Secrets never in config.json | Not a prompt with a release build | Release builds are signed with a stable identity (gotcha 57), so the item's ACL keeps matching. An ad-hoc build can be asked "wants to use your confidential information" when it first reads a key: at a summary, or at a recording's finish with speaker memory on | The summary or speaker memory reports its Keychain failure |
| Automation / Apple Events, Accessibility, Input Monitoring, Camera, Speech Recognition, Contacts, Photos, Location | — | Never used | Nothing in the app or helper calls them (the screenshot shortcut is a Carbon hotkey, which needs none) | — |

The MCP server (`Parley mcp`) reads only the library index in `~/Library/Application Support/Parley`, which
no TCC item covers, so an agent's read raises nothing (and would be attributed to the agent's app anyway).

## Known limits

- macOS 15+ periodically re-confirms Screen Recording for apps using ScreenCaptureKit. That system alert can
  appear at a ScreenCaptureKit recording's start and Parley cannot prevent it: one more reason the tap is the
  default and SCK is being retired (#221).
- A relaunch that resumes a recording after a crash starts capture without the start gate. A permission reset
  between the crash and the relaunch (rare: `tccutil`, a re-signed build) can then prompt at the resume.
- Holding a start (`startGate`) costs the first seconds of a meeting when a mandatory permission was reset
  after onboarding and the launch's repair window was dismissed. The alternative was the system prompt at the
  start.
