# Permissions

The owner's rule: **no surprise prompts.** Every permission Parley can need is set up at onboarding (first
launch): the mandatory ones are required before Continue, the optional ones are offered with a Skip. Every
launch checks them all, so the app knows its state. A macOS prompt never appears in the middle of a flow: a
call, a recording's start, a re-detect, a summary, an export, an agent's read. And a recording never waits for
a permission: it starts at once with what it is allowed to record.

The rules live in `TranscriberCore/PermissionPolicy.swift` and are tested in `PermissionPolicyTests`:

- `PermissionPlan.onboardingRows`: what Setup shows, by tier: the source's required capture permissions as
  mandatory, Calendar and Notifications as optional.
- `PermissionPromptPolicy.mayRequest`: every request in the app goes through `PermissionManager.request(_:origin:)`,
  which asks this first. No prompt without a click (`origin: .automatic` never). While Parley records, starts a
  recording or transcribes, only the repair window may ask, and only for a permission that recording needs.
- `CaptureStreamPlan.decide` (`TranscriberCore/CaptureStreamPlan.swift`, `CaptureStreamPlanTests`): which
  streams a start opens. A stream whose permission is not granted, never asked or denied, is NOT opened,
  because opening it is what makes macOS prompt (the mic's `AVCaptureDeviceInput`, the tap's TCC check,
  ScreenCaptureKit's content query). The plan goes to the helper in `CaptureOptions.streams` (required on the
  wire). The side left out raises its sticky alarm (`micNotDelivering` / `remotePermissionDenied`) for the whole
  recording, the repair window opens after the start with Grant (no prompt until the click), and the record
  says it: `capture_provenance.not_opened` (track, permission, status), that side's status `never_delivered`,
  and the completion notice and quality line ("remote audio not captured: System Audio Recording was never
  granted"). A start whose plan opens nothing is refused with what to grant. A grant THIS process received
  (`PermissionManager.grantedHere`) wins over a later check that still reads "never asked": the helper's and
  the app's preflights can be cached per process (gotcha 70), and a first recording right after Setup's Grant
  must not leave the granted side out. A denial read later is real and wins.
- `CaptureStreamSession` (same file): what the helper does per track for the session: a side left out is never
  opened, healed or reopened, its liveness verdicts and write checks are dropped (also after a wake re-arms the
  monitors, and across rotations), a mic switch is refused, a start that opens nothing is refused. The helper
  only asks it (`AudioCaptureService`).
- A start nobody configured (the helper got no `configureCapture`, or could not read it): the helper decides
  from its OWN read-only status (`CaptureStreamPlan.helperDefault`: `AVCaptureDevice.authorizationStatus`, its
  System Audio Recording preflight, `CGPreflightScreenCaptureAccess`), never "open both". The app tries the
  configure twice for a plan that leaves a side out and refuses the start if neither is acknowledged
  (`mayStartUnacknowledged`); a plan that opens both may go on. A helper older than `streams` would ignore the
  plan, which is why the decode is strict and the app and helper ship in one bundle.
- `PermissionPlan.launchReport`: the launch check's findings. Mandatory gaps open the repair window
  (`CaptureReadiness.launchDecision`), optional ones are logged and shown in Settings, never in a window.

## The table

| Permission | Why | Tier | When asked | If denied |
|---|---|---|---|---|
| Microphone (`kTCCServiceMicrophone`) | Your side of the call | Mandatory | Setup → Grant; the repair window's Grant. Never by a level meter (`InputLevelMonitor` opens no device without the grant) and never by a recording's start (`CaptureStreamPlan`: not granted, not opened) | The recording starts with the other side only; the mic's alarm and the repair window; the notice says why. A mic switch during it is refused |
| System Audio Recording (`kTCCServiceAudioCapture`, private SPI, gotcha 70) | The other side, with the Core Audio tap (default) | Mandatory with `system_audio_source: core_audio_tap` | Setup → Grant. The repair window's Grant (also during a recording, for the next one) | No tap is created; the recording has the mic only, with the alarm. Revoked DURING a recording whose tap is open: the tap's exact-zero evidence re-checks and the tap is rebuilt once granted, in that recording (`TapPermissionGuard`, #220) |
| Screen Recording (`kTCCServiceScreenCapture`) | The other side, with ScreenCaptureKit (legacy, #221) | Mandatory with `system_audio_source: sck` | Setup → Grant (opens System Settings; `CGRequestScreenCaptureAccess` prompts once only). Never while Parley records, from any window: its grant brings macOS's "Quit & Reopen", which would stop the recording | No SCStream is created: `CGPreflightScreenCaptureAccess` cannot tell denied from never asked, so anything but granted leaves the other side out, with the alarm and the repair window |
| Calendar (EventKit full access) | Names the recording after the current meeting | Optional | Setup row with Skip; Settings while idle | No name from the calendar; every lookup reads the status first and opens no store without full access (gotcha 102) |
| Notifications | Completion, failure and alarm notices | Optional | Setup row with Skip; Settings or the menu's "Turn On" while idle | The menu says alerts are off (#150); posting never prompts |
| Files & Folders: Documents (`~/Documents/Recordings`, the default) | Where recordings are written | Mandatory (it is where Parley writes) | Setup → Continue creates, lists and writes a probe file in the chosen folder. Nothing at launch touches the folder before onboarding (`mayTouchRecordingsFolderAtLaunch`) | Setup says so with Open Settings; Continue retries |
| Files & Folders: removable or network volume | A recordings folder on another drive | Only if chosen | Choosing the folder in an open panel is the consent; Setup's Continue probes it | Unreachable-folder paths (recovery waits, the library says "not answering") |
| Local Network (macOS 15+) | A summary endpoint on the LAN (not loopback) | Only if configured | Settings → Save reaches every endpoint that is not loopback once (a HEAD, no meeting content; a name's address is known only once it resolves: `nas.lan`, `*.home.arpa`, a public name with a private address), so the prompt appears there; only while Parley is idle — a Save while it records owes the check to the next launch (`LocalNetworkEndpoint.onSave` / `atLaunch`: while idle, after onboarding, only for the endpoint still configured; never at the return to idle, when the rename dialog and summary come up), and the field says so. A later Save that leaves nothing to reach clears it. The outcome is logged | The summary fails and says so (#134) |
| Background items (LaunchAgent, Login Items) | Relaunch after a crash; launch at login | Not a prompt | The LaunchAgent is installed at launch (first launch = onboarding), which macOS announces with a "Background Items Added" notification. Launch at login is a Settings toggle (`SMAppService`) | Crash protection row says it is off |
| Keychain (summary API key, voice-print key) | Secrets never in config.json | Not a prompt with a release build | Release builds are signed with a stable identity (gotcha 57), so the item's ACL keeps matching. An ad-hoc build can be asked "wants to use your confidential information" when it first reads a key: at a summary, or at a recording's finish with speaker memory on | The summary or speaker memory reports its Keychain failure |
| Automation / Apple Events, Accessibility, Input Monitoring, Camera, Speech Recognition, Contacts, Photos, Location | — | Never used | Nothing in the app or helper calls them (the screenshot shortcut is a Carbon hotkey, which needs none) | — |

The MCP server (`Parley mcp`) reads only the library index in `~/Library/Application Support/Parley`, which
no TCC item covers, so an agent's read raises nothing (and would be attributed to the agent's app anyway).

## A Grant during a recording

A side left out at the start stays out of that recording: a Grant during it opens nothing mid-call (the plan is
the recording's, `RecordingCoordinator.recordingStreamPlan`; a restart after a helper crash keeps it), and the
next recording has it. The tap's rebuild after a grant (`TapPermissionGuard`) applies only to a tap that was
open, i.e. a permission revoked during the recording: there the grant heals the same recording (#220). A
relaunch after a crash decides again: it can only open more, and only what is granted.

## Known limits

- macOS 15+ periodically re-confirms Screen Recording for apps using ScreenCaptureKit. That system alert can
  appear at a ScreenCaptureKit recording's start and Parley cannot prevent it: one more reason the tap is the
  default and SCK is being retired (#221).
- The repair window reads the recording's plan live (`recordingStreamPlan`, cleared when the recording ends), so
  a window already open when a recording starts says the side left out stays out of it.
- An unreachable helper fails open to `.authorized` for System Audio Recording (`SystemPermissionChecker`):
  the plan then opens the tap, which can prompt if the permission was in fact never asked for. Failing closed
  would leave the other side out of recordings whenever the helper is slow to answer.
- `CGPreflightScreenCaptureAccess` can stay false for the rest of the process after a grant made in System
  Settings rather than through Parley's own request; a ScreenCaptureKit side granted that way may be left out
  until Parley relaunches. A grant through Parley's Grant is covered by `grantedHere`.
