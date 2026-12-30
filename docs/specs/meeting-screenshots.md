# Meeting screenshots (spec, #209)

Status: draft, 2026-12-26, revised the same day with the owner's first answers (§13). No code yet. Every
decision still open for the owner is marked **OWNER:**; the ones the owner settled say **Decided:**.
Everything else is a recommendation the builder follows unless the owner says otherwise.

## 1. What and why

During a recording the user presses a shortcut (or clicks a menu row) and Parley saves an image of one
window, usually the call app with the shared screen in it. The image sits beside the recording, carries
its place on the transcript's timeline, and shows up at that line in the Meetings window. The point is
visual context for "what was said": the slide, the diagram, the number on the shared spreadsheet.

It is not screen recording. It takes one image per press, only while Parley records, and only of what
the user pointed at.

Rules this has to keep (AGENTS.md):

- **The audio comes first.** Nothing here runs on the capture helper, the audio queue or the XPC path.
  A screenshot that fails never affects the recording, and Parley makes no sound when it takes one (the
  tap would record that sound into the remote track and the mic into the local one).
- **Airgap.** Screenshots leave the Mac by one path only: the logged, stamped MCP read under
  `agent_access` (off by default, §7.1). Never to a summary endpoint, never by any other route.
- **Data.** Screenshots are part of the record. The storage limit never deletes them (§5.3).
- **No silent loss.** A press that saved nothing says so where the user can see it, and the record
  lists it.

## 2. Capture API

### 2.1 What the SDK offers (checked against the headers, Xcode 27.3, MacOSX.sdk)

Parley's deployment target is macOS 15.0.

| API | Availability | Use |
|---|---|---|
| `SCScreenshotManager` (class) | macOS 14.0 | the entry point |
| `SCScreenshotManager.captureImage(contentFilter:configuration:)` → `CGImage` | macOS 14.0 | **the path for v1**: an `SCContentFilter` + `SCStreamConfiguration` |
| `SCScreenshotManager.captureSampleBuffer(contentFilter:configuration:)` | macOS 14.0 | not needed |
| `SCScreenshotManager.captureImage(in: CGRect)` | macOS 15.2 | a rectangle of the screen; not needed |
| `SCScreenshotConfiguration`, `SCScreenshotOutput`, `captureScreenshot(contentFilter:configuration:)`, `captureScreenshot(rect:configuration:)` | macOS 26.0 | HDR/SDR output, `contentType` (HEIC, JPEG, PNG) and `fileURL` (writes the file itself), `ignoreShadows…`, `includeChildWindows` |
| `SCContentFilter(desktopIndependentWindow:)` | macOS 12.3 | one window, whatever covers it |
| `SCContentFilter(display:excludingApplications:exceptingWindows:)` | macOS 12.3 | a whole display minus Parley |
| `SCShareableContent.excludingDesktopWindows(_:onScreenWindowsOnly:)` | macOS 12.3 | the window list (`SCWindow`: `windowID`, `frame`, `windowLayer`, `owningApplication`, `isOnScreen`, `isActive` 13.1) |
| `SCShareableContent.info(for:)` → `contentRect`, `pointPixelScale` | macOS 14.0 | the pixel size to ask for |
| `SCStreamConfiguration.captureResolution`, `ignoreShadowsSingleWindow`, `shouldBeOpaque` | macOS 14.0 | full-resolution, no shadow |
| `SCContentSharingPicker` | macOS 14.0 (`isAvailable` 27.0) | the system window picker (§3.4) |
| `CGWindowListCreateImage` | `SCREEN_CAPTURE_OBSOLETE(10.5, 14.0, 15.0)` | **obsolete on our floor: not an option** |

Recommendation: one code path on `captureImage(contentFilter:configuration:)` (macOS 14+), and encode
the `CGImage` ourselves with ImageIO (`CGImageDestination`, `public.heic`). The macOS 26 API would save
the file for us and give HDR, but it would mean two paths behind `#available` for no gain to the record.
Revisit when the floor reaches 26.

### 2.2 Who captures

The **app** process (`TranscriberApp`), not the capture helper. The helper owns the audio devices and
is held to the real-time rules. A screenshot is a UI action and its TCC grant (Screen Recording)
belongs to the host app anyway (gotcha 70's finding for the tap holds for ScreenCaptureKit too: the
app is the responsible process). The work runs off the main actor: list windows, pick, capture,
encode, write. The main actor only receives the trigger and shows the confirmation.

### 2.3 Which window

The target is decided by a pure function in Core, `ScreenshotTargetPicker`, from a snapshot of the
window list (ids, frames, layers, owners' bundle ids, on screen), the pointer location, the frontmost
app, Parley's own pid, and the bundle ids holding the mic (`CaptureSnapshot.capturingBundleIDs` from
`MeetingSensor` when sensing is on). Three candidates were considered:

1. **The call app's window** (classify owners with `MeetingApps.classify`, take the largest normal
   window of the family that holds the mic). Good for Zoom and Teams. Weak for browsers: Meet in Chrome
   is classified as "Chrome", and the largest Chrome window may be the wrong one. Also wrong when the
   thing worth capturing is a document the user has open beside the call.
2. **The frontmost window.** Simple, but during a call the frontmost app is often Parley's menu, a
   notes app or a browser tab unrelated to the call.
3. **The window under the pointer.** Explainable in one sentence ("Parley takes the window your pointer
   is on") and correct on a second display without any heuristics. It needs the pointer to be on the
   target, which is natural with a mouse-button trigger and usually true with a keyboard shortcut.

**Recommended rule, in order:**

1. The topmost normal window (layer 0, on screen, not Parley's, not the menu bar or Dock) under the
   pointer.
2. If the pointer is on Parley's own UI, the desktop, the menu bar or the Dock (the menu row trigger
   always lands here): the largest on-screen normal window of the meeting app holding the mic; if
   nothing holds it or sensing is off, of any `MeetingApps` family.
3. Otherwise: the whole display under the pointer, excluding Parley's windows.

The record says which rule chose the target (`target.rule`: `pointer`, `meeting_app`, `display`).

**Decided:** pointer first, then the call app's window. A second shortcut for "the whole display" can
come later if wanted.

Window capture (`desktopIndependentWindow`) has a privacy benefit over display capture: notification
banners, other apps and Parley's own panels are separate windows and are not in the image (§8).

### 2.4 Multi-display and scale

- `NSEvent.mouseLocation` is in Cocoa coordinates (origin bottom-left of the primary display);
  `SCWindow.frame` and `SCDisplay.frame` are in Quartz global coordinates (origin top-left of the
  primary display). The conversion is pure (`ScreenGeometry.quartzPoint(cocoa:primaryHeight:)`) and
  tested with displays left, right, above and below the primary, and with negative origins.
- Ask for pixels, not points: `width/height = contentRect × pointPixelScale` from
  `SCShareableContent.info(for:)`, `captureResolution = .best`. A window that spans two displays of
  different scales is captured at the scale `info(for:)` reports.
- Cap the long edge at **2560 px** (downscaled with ImageIO when larger; §5.2 says why text stays
  readable). **Decided:** compress hard, quality does not need to be high; 2560 is the spec's number.
- Full-screen Spaces: a full-screen Zoom window on its own Space is on screen while that Space is
  shown. A window on another Space is not under the pointer and not "on screen"; rule 2 skips it.
  Device test.
- Cursor: hidden (`showsCursor = false`). It covers content and says nothing.

## 3. Trigger

### 3.1 Options and what each costs in TCC

| Trigger | API | Permission it adds | Notes |
|---|---|---|---|
| Global keyboard shortcut | Carbon `RegisterEventHotKey` (HIToolbox; available since 10.0, not deprecated in the SDK) | **none** | Consumes the key combination (the front app does not see it). Since macOS 15, combinations whose only modifiers are ⌥ or ⌥⇧ are refused (a keylogging guard): require ⌘ or ⌃. Verify on 15, 26 and 27 in M0. |
| Global keyboard monitor | `NSEvent.addGlobalMonitorForEvents(.keyDown)` | **Accessibility** (header: "Key-related events may only be monitored if accessibility is enabled or if your application is trusted for accessibility access") | Observes only, cannot consume: the keystroke also reaches the call app. No advantage over Carbon. Rejected. |
| Event tap | `CGEvent.tapCreate` | listen-only: **Input Monitoring** (`CGPreflightListenEventAccess`); active (to consume): **Accessibility** | Sees every key and click system-wide. A large grant for a meeting recorder to ask for. Rejected for v1. |
| Menu row "Take Screenshot" | `MenuView` | none | Always available while recording, no setup. The pointer is on Parley's panel, so the target comes from rule 2. |
| Meeting island | `MeetingIslandView` | none | The recording island withdraws for good ~20 s after a one-click start (#358, owner decision), so it is not a surface that is there when the slide appears. Not a trigger. |
| Extra mouse button | `NSEvent.addGlobalMonitorForEvents(.otherMouseDown)` | none for mouse events (the header restricts key events only; verify in M0) | Cannot consume: buttons 4 and 5 also go to the app under the pointer, and in a browser they mean Back/Forward. A Meet call in Chrome would navigate away from the call. **Unsafe; rejected.** |
| Extra mouse button, consumed | active event tap on `otherMouseDown` | **Accessibility** | Safe for the call, costs the grant above. Later milestone at most (§11, M5). |

Mouse buttons without a grant: the user maps the button to Parley's keyboard shortcut in their mouse's
own software (Logi Options+, SteerMouse, BetterTouchTool, the vendor's app). Parley sees a keyboard
shortcut, consumed by Carbon, and the button never reaches the browser. Settings says this in one line.

### 3.2 Recommendation

**Carbon `RegisterEventHotKey` plus the menu row. The only permission the feature adds is Screen
Recording (for the image itself); the trigger adds none.** Mouse buttons through the mouse's own
software.

- The shortcut is registered when a recording starts and unregistered when it stops (and while an
  import runs, never). Outside a recording the combination belongs to whoever else wants it, and an
  idle Parley holds nothing (zero idle cost, feedback "always-running footprint").
- Registered with `kEventHotKeyExclusive`. A registration that fails (`eventHotKeyExistsErr`, another
  app holds it exclusively) is said once at the recording's start in the menu ("Screenshot shortcut ⌃⌥⌘S
  is taken by another app"); the menu row still works.
- The shortcut is set in Settings with a recorder field. `ScreenshotShortcut` (Core, pure) validates it:
  at least ⌘ or ⌃, not a system screenshot combination (⌘⇧3/4/5/6), not ⌘Q/⌘W/⌘Tab/⌘Space.
- A press is debounced (one shot per 1 s; a held key repeats `kEventHotKeyPressed` only once, but a stuck
  key or a mouse macro must not fill the disk) and capped per recording (§5.4).

**Decided: the default combination is ⌃⌥⌘S**, shown in the menu row so it is discoverable (M0 checks it
is free in Zoom, Teams, Meet and macOS).

**Decided: the feature is on by default** (`screenshots` = `on`): the shortcut and the menu row are live
during every recording from the first one. Its one permission is asked for at onboarding, never mid-flow
(§3.3).

### 3.3 Screen Recording, the one grant: asked at onboarding, never mid-flow

**Owner rule: no surprise permissions.** Every permission is asked for at onboarding and checked at every
launch, never in the middle of a flow. A separate builder is sweeping the app's permissions to that rule;
screenshots fit into it as follows.

- **Onboarding (Setup).** Screen Recording appears as an **optional** row, below the mandatory ones:
  "Screenshots during meetings (optional). Lets your screenshot shortcut save the call window. Skip if
  you don't need it." with Allow and Skip. Allow calls `CGRequestScreenCaptureAccess` there, at Setup,
  where a System Settings round trip and a relaunch cost nothing. Skip is remembered. Continue is never
  gated on it (only the mandatory rows gate Continue).
- **Every launch.** The launch check reads it with the others. Missing and optional: no window, no
  repair panel; the screenshot menu row says "Take Screenshot (needs Screen Recording)" and Settings →
  Screenshots shows a Grant… button (idle only).
- **Never during a recording.** Parley does not call `CGRequestScreenCaptureAccess` while recording,
  starting or transcribing: the system prompt can sit over a shared screen, and System Settings ends in a
  "Quit & Reopen" offer that would stop the recording (an outside quit stops within 5 s,
  `TerminationPolicy`).
- **It is never a requirement for recording.** The same TCC grant is mandatory for the legacy
  ScreenCaptureKit audio path (#221) and optional for screenshots. `CaptureReadiness.required(for:
  .coreAudioTap)` must never contain it, and the repair window never lists it for a tap user. A test pins
  both.
- **A press without the grant** (skipped at onboarding, or revoked since): refused, nothing captured,
  recorded as refused (`screen_recording_not_granted`) and told as §3.5 tells every refusal. **Fallback
  for users who skipped:** the first recording in which they press the shortcut ends with one offer,
  once ever, when Parley is idle again (after the rename dialog): "You pressed the screenshot shortcut,
  but Screen Recording is off. Allow it now?" (Allow / Not now). That is the only ask outside onboarding,
  and it is never during a recording.
- **Source of truth.** The capture's own error (`SCStreamError.userDeclined`), not
  `CGPreflightScreenCaptureAccess` alone, which may cache its answer per process the way
  `TCCAccessPreflight` does (gotcha 70; M0 checks). A grant given at Setup that needs a relaunch is
  relaunched there, before any recording.

**What the permission sweep must provide** (the other builder's deliverable, which this feature uses):

1. A permission entry for Screen Recording **with a purpose and a tier**: mandatory for
   `system_audio_source: sck`, **optional** for screenshots (`screenshots` on). One TCC item, two
   purposes; onboarding shows it once, in the tier of the strictest purpose that applies.
2. An optional tier in onboarding: rows that never gate Continue, with a remembered Skip
   (`permission_skipped: ["screen_recording"]` or equivalent), so a skipped optional row is not asked
   again at launch.
3. A launch check that reports optional rows without opening any window (a status the menu and Settings
   read), and mandatory rows as today (the repair window).
4. A `PermissionManager` query the screenshot controller can read at a press without prompting, and a
   way to feed it the capture's own `userDeclined` error, so a stale cached answer is corrected.
5. A guarantee, tested: nothing in the sweep requests any permission while
   `AppState.phase != .idle` or a start is in flight.

`ScreenshotPermissionFallback` (Core, pure) holds the only screenshot-specific decision left: whether to
show the one after-call offer (skipped at onboarding, pressed during this recording, never offered
before, Parley idle). Tested over every phase.

### 3.4 The alternative without a persistent grant (M0 spike)

`SCContentSharingPicker` lets the user pick a window in the system's own picker. Apps using the picker
may not need the Screen Recording grant at all, and are not shown the periodic bypass prompt. If M0
confirms both, and confirms that `SCScreenshotManager` accepts the picker's filter, there is a second
mode: at the first press of a recording Parley opens the picker, the user picks the call window once, and
every later press captures that window with no TCC entry. It loses the pointer rule (the window is fixed
for the recording). **OWNER:** after M0, grant mode (recommended for v1, simpler, follows the pointer),
picker mode, or both.

### 3.5 Confirmation: discreet

**Owner rule: Parley is discreet.** Nothing a screen share could show the other participants, and never a
sound (the tap would record it into the remote track, the mic into the local one). So no on-screen panel,
no toast, no notification during the recording.

**`sharingType = .none` is not a way out, and Parley does not rely on it.** The SDK's `NSWindow.h` still
says "Window contents may not be read by another process" for `NSWindowSharingNone`, but
`ScreenCaptureKit`'s headers say nothing about honouring it, and developers report that ScreenCaptureKit
captures such windows on macOS 15.4+ and 26 (Apple's DTS answered that there are no public APIs to prevent
screen capture; Apple frames the flag as acting "at the CGWindow level"). Zoom, Teams and Meet share
screens with ScreenCaptureKit on current macOS, so a panel marked `.none` would still be seen. The
island's own code already notes this is unverified. M0 checks it on 15, 26 and 27 for the record only.
Sources: [Apple forums 792152](https://developer.apple.com/forums/thread/792152),
[859592](https://developer.apple.com/forums/thread/859592),
[760234](https://developer.apple.com/forums/thread/760234),
[808016](https://developer.apple.com/forums/thread/808016).

What the user gets instead, all of it small:

- **The menu-bar icon** (already in the recording state) changes for ~1 s: the recording glyph with a
  small filled frame for "taken". A refused press puts a small dot badge on the icon that **stays** until
  the menu is opened. On a shared whole display the menu bar is visible, but a 1-second glyph change or a
  dot means nothing to a viewer.
- **The menu**: the row reads "Take Screenshot ⌃⌥⌘S · 3 taken"; after a refusal a row under it says
  "1 not taken: Screen Recording is off" (or the disk, or the cap), with its action (Settings →
  Screenshots; Grant… only once idle).
- **The mouse, through the plugin (M7)**: `happy_alert` on taken, `angry_alert` on refused, through the
  MX Master 4's haptics. Felt, not seen or heard.
- **The record**: every refusal is in `metadata.screenshots.refused` with its time and reason, and the
  Meetings window shows it at its line ("Screenshot not taken: Screen Recording was off").
- **After the call**: the completion notification (already sent when the transcript is ready, after the
  recording) adds "3 screenshots" and, when any failed, "1 screenshot not taken (Screen Recording off)".

So a refused press is never silent: it is on the icon until looked at, in the menu, felt on the mouse
with the plugin, in the record, and in the notice after the call. **Decided** (owner: discreet).

### 3.6 Logitech MX Master 4 (the owner's mouse)

What the device and its software offer, from Logitech's pages, the Logi Actions SDK docs and reviews
(sources at the end of this section; Logitech's own claims are marketing copy, and everything here gets
checked on the owner's mouse in M0):

- **Buttons → keyboard shortcut, per app.** Logi Options+ assigns a button to a keyboard shortcut, globally
  or per application ("app-specific settings"). Options+ posts the keystroke itself, under its own
  grants; Parley needs nothing. The mouse has a dedicated thumb button that opens the Actions Ring, and
  the haptic sense panel under the thumb.
- **Actions Ring.** An on-screen ring of eight action slots opened from that button. Its contents can
  change with the front app (Logitech names Zoom, Photoshop, Excel among the apps with ready sets). It
  takes plugin actions as well as shortcuts. Per the SDK docs it needs an MX device to turn on and then
  works with any mouse.
- **Haptics.** Options+ can pulse as the pointer moves between ring slots. Plugins can make the mouse
  pulse too: the plugin declares `HasHapticMapping`, defines events and raises them
  (`PluginEvents.RaiseEvent`); each event maps to a named waveform per device (`sharp_collision`,
  `happy_alert`, `angry_alert`, `wave`, `square`…). The MX Master 4 is, today, the only device that plays
  haptic events. It does not run plugin actions itself; those run from the Actions Ring (or a Creative
  Console / Loupedeck). Engadget notes Options+ must be running for haptics.
- **Logi Actions SDK.** Plugins are written in **C#** (.NET 8, the `LogiPluginTool` .NET tool, the full
  feature set, Windows and macOS from one source) or in **Node.js** (alpha; its docs say Windows only
  with macOS to come, while Loupedeck's 6.3 release notes announce macOS support: check before relying on
  it). A plugin runs inside the Logi Plugin Service, is packaged as `.lplug4` and is distributed through
  the **Logi Marketplace** after Logitech's manual review. The SDK lists four ways a plugin reaches an
  app: simulated keyboard input, HTTP to web services, direct communication with the app's process, or
  the app's own SDK. Plugins can have multi-state actions and change their button images.
- **Marketplace rules that matter to Parley.** No hidden or undisclosed functionality, no elevated
  permissions beyond what the plugin declares, disclosed and consented data collection with a privacy
  policy, no plugin name starting with "Logi" or "Logitech", and **no GPL-2 or GPL-3 licensed code (MIT
  and Apache-2.0 are allowed)**. Parley is AGPL-3.0, so a Parley plugin is a separate codebase under MIT
  or Apache-2.0, sharing no Parley source.

**v1 (no Parley code beyond the shortcut):** map a button to ⌃⌥⌘S in Options+. Settings → Screenshots
shows these steps (M0 confirms the wording against the current Options+):

1. Open Logi Options+, choose the MX Master 4.
2. Pick a button you don't use in calls (the haptic sense panel's press or a thumb button; **not** the
   back/forward buttons in a browser profile, which a call in Chrome needs to leave alone).
3. Choose "Keyboard shortcut", press ⌃⌥⌘S. Leave it under "All applications", so it works whichever app is
   in front; or add it to the Zoom / Chrome / Teams profiles only.
4. Optionally put the same shortcut in a slot of the Actions Ring.

Parley's Carbon hotkey receives the keystroke Options+ posts like a typed one (M0 verifies), and consumes
it, so the call app never sees it. No haptic answer in v1: the pulse would have to come from a plugin.

**M7, started now (Decided): a Parley Logi plugin.** Actions: **Take Screenshot**, **Mark Moment**,
**Start Recording**, **Stop Recording** (a press on the mouse is a deliberate user action, so it fits the
rule that a recording only starts or stops on one). A haptic answer per press: `happy_alert` when it
worked, `angry_alert` when it was refused. A multi-state icon for "recording" / "not recording". It speaks
to Parley through the Apple Events contract of §3.7.

What Parley would have to expose for it, and the choice:

| Way | Local only | Who can use it | Verdict |
|---|---|---|---|
| Keyboard shortcut only | yes | anyone who can post keys | Works today; no result comes back, so no honest haptic. |
| URL scheme (`parley://screenshot`) | yes | **any** app or web page (a browser asks once, then opens it) | Rejected: a web page could start or stop a recording or take shots. |
| Unix socket / Mach service | yes | any local process, unless Parley checks the peer's signature | Rejected: a listener, plus peer validation Parley would own; against the spirit of "no listener". |
| **Apple Events** (a scripting dictionary, `.sdef`) | yes | only apps the user allowed in **Privacy & Security → Automation** (macOS asks once per sending app) | **Recommended.** Each command answers with a status the plugin turns into a pulse. |

The Apple Events surface (exact contract in §3.7) **carries commands and status only, never meeting content**: no transcript text, no
names, no images, no file paths. Otherwise it would be a third path out, which AGENTS.md forbids. The
plugin (running in the Logi Plugin Service, which would be the sending app in the Automation prompt)
sends the event; it holds no data of Parley's. Recording state is asked for when the plugin needs it
(after a press), never pushed and never polled on a timer.

Security and App Store: a scripting dictionary is ordinary in sandboxed apps (the target needs no
entitlement; the sender does, which is Logitech's concern). No new App Store blocker. The commands are
safe to receive from an allowed app: screenshots only while recording, refused otherwise, debounced and
capped as a key press is. A plugin on Logitech's marketplace is a second product to maintain and review;
**OWNER:** publish it on the Logi Marketplace, or keep it for personal use (a `.lplug4` can be installed
locally). It is built either way.

Sources:
[Logitech, MX Master 4 product page](https://www.logitech.com/en-my/shop/p/mx-master-4.910-007565) ·
[Logitech, haptic feedback in Options+](https://www.logitech.com/en-us/software/haptics) ·
[Logitech, Options+](https://www.logitech.com/en-us/software/options) ·
[Actions SDK: getting started](https://logitech.github.io/actions-sdk-docs/getting-started) ·
[Actions SDK: plugin basics](https://logitech.github.io/actions-sdk-docs/plugin-basics) ·
[Actions SDK: C# introduction](https://logitech.github.io/actions-sdk-docs/csharp/plugin-development/introduction) ·
[Actions SDK: Node.js introduction](https://logitech.github.io/actions-sdk-docs/nodejs/introduction/) ·
[Actions SDK: haptics, getting started](https://logitech.github.io/actions-sdk-docs/csharp/haptics/haptics-getting-started) ·
[Actions SDK: supported devices](https://logitech.github.io/actions-sdk-docs/supported-devices) ·
[Actions SDK: plugin approval guidelines](https://logitech.github.io/actions-sdk-docs/plugin-approval-guidelines) ·
[Loupedeck 6.3 release notes (Node.js on macOS)](https://loupedeck.com/us/?p=6192) ·
[Engadget, MX Master 4](https://www.engadget.com/computing/accessories/the-logitech-mx-master-4-is-here-with-haptic-feedback-less-rubber-and-the-same-shape-070129314.html) ·
[Macworld review](https://www.macworld.com/article/2928916/logitech-mx-master-4-mouse-review.html) ·
[Tom's Hardware](https://www.tomshardware.com/peripherals/gaming-mice/logitech-launches-mx-master-4-flagship-productivity-mouse-the-best-mouse-weve-tested-adds-haptic-feedback-circular-action-ring-shortcuts) ·
[BGR review](https://bgr.com/2041897/logitech-mx-master-4-review)

### 3.7 The Apple Events contract (M7; builders start from this)

Parley becomes a scripting target: `NSAppleScriptEnabled` = YES and `OSAScriptingDefinition` =
`Parley.sdef` in `packaging/Info.plist`; Cocoa scripting (`NSScriptCommand` subclasses). The target needs
no entitlement. Anything that sends these events (the Logi plugin, `osascript`, Shortcuts) is the
**sender**; it needs the user's **Automation** consent for Parley, which macOS asks for once per sending
app (Privacy & Security → Automation) and which the user can revoke there. Parley adds no allow-list of
its own: the consent is macOS's, visible and revocable. A sender under hardened runtime needs
`com.apple.security.automation.apple-events` and an `NSAppleEventsUsageDescription`: Logitech's side.

**The dictionary** (one suite, nothing else; the standard suite is not included):

```xml
<dictionary title="Parley Terminology">
  <suite name="Parley Suite" code="PRLY" description="Control a Parley recording. Returns status only.">
    <enumeration name="naming" code="PRnm">
      <enumerator name="quick" code="PRnq" description="Start at once; named like a one-click start."/>
      <enumerator name="ask" code="PRna" description="Open the naming panel first."/>
    </enumeration>
    <command name="take screenshot" code="PRLYshot">
      <result type="text" description="taken N | refused REASON"/>
    </command>
    <command name="mark moment" code="PRLYmark">
      <result type="text" description="marked N | refused REASON"/>
    </command>
    <command name="start recording" code="PRLYstrt">
      <parameter name="naming" code="PRnm" type="naming" optional="yes"
                 description="quick (default) or ask."/>
      <result type="text" description="started | naming | already_recording | refused REASON"/>
    </command>
    <command name="stop recording" code="PRLYstop">
      <result type="text" description="stopped | not_recording | refused REASON"/>
    </command>
    <command name="get status" code="PRLYstat">
      <result type="text" description="idle | starting | recording S SHOTS MARKS | stopping | transcribing | importing"/>
    </command>
  </suite>
</dictionary>
```

**Results are text, one line, from fixed words** (`ParleyScriptResult`, Core, pure; a golden file pins the
grammar): a status word, then integers only. No name, no title, no path, no transcript text, no time of
day. `S` is the recording's elapsed whole seconds; `SHOTS` and `MARKS` its counts. Reasons, a closed set:
`not_recording`, `starting`, `stopping`, `transcribing`, `screen_recording_not_granted`, `disk_low`,
`at_cap`, `too_soon` (inside the 1 s debounce), `feature_off`, `folder_not_answering`, `capture_failed`,
`permission_missing` (a mandatory recording permission is missing, so a start is refused as the menu's
would be), `naming_open` (the naming panel is already up), `not_idle`. A refusal is a normal result, not
an error, so the sender can pulse `angry_alert` on it.

**Errors** are only for what is not a refusal: `-1708` (unknown command, from the system), `-1728` / `-10000`
from Cocoa scripting for a malformed event, `-1712` (the sender's timeout), and from the sender's side
`-1743` (`errAEEventNotPermitted`, the user denied Automation; Parley never sees it). Parley returns no
custom error numbers.

**Each command, and the rules it obeys** (all run on the main actor through the same entry points as the
menu and the shortcut; none blocks the main thread: a command that waits uses `suspendExecution` /
`resumeExecution`, bounded at 10 s, then answers what it knows):

- `take screenshot`: exactly the shortcut's press (§3.2–§5.4): only while recording, debounced, capped,
  refused without the grant. `trigger: "apple_event"` in the record. Answers after the image is written
  (`taken N`) or refused.
- `mark moment`: while recording only. Writes one line to the session's journal (`<id>.shots.jsonl`, §6):
  `{"v":1,"kind":"mark","n":2,"chunk":1,"chunk_offset_seconds":…,"trigger":"apple_event"}`, folded at
  finalize into `metadata.marks: [{"n": 2, "offset_seconds": 1923.4, "trigger": "apple_event"}]`, placed by
  §4's rule and shown in the Meetings window as a marker at its line ("Marked 00:32:03"). No content, no
  label, no image: a time. The menu gets a "Mark Moment" row too; no default shortcut (**OWNER:** a second
  default shortcut for it, e.g. ⌃⌥⌘M, or none). MCP: `get_meeting` lists marks (time, line), a metadata
  read.
- `start recording`: **a press is the user's action**, so it may start a recording, exactly as the Record
  button would and never otherwise. `naming: quick` (default) is `RecordingLauncher`'s one-click quick
  start: no panel, the mic remembered, the name from the calendar or "<App> call" with the late calendar
  title (#358), renamable from the menu's pencil row. `naming: ask` opens the naming panel and answers
  `naming` at once (the panel's own Start then starts). The pre-flight is the same as the menu's (mandatory
  permissions, disk, the lid-closed check), and a refusal answers with its reason. An import in progress is
  handled as a Record press handles it (a meeting comes first). Already recording: `already_recording`,
  nothing changes. Answers `started` once the capture has started (its first frames are not awaited),
  bounded at 10 s.
- `stop recording`: the Stop menu item exactly (no confirmation, as now). `stopped` once the stop is
  accepted; transcription continues as after any stop. Refused while starting (`starting`) or while a stop
  is already running (`stopping`).
- `get status`: no side effect. Never pushes, and the plugin asks only after a press or when its icon is
  shown, never on a timer (the plugin's spec says so).

**Debounce and abuse.** Each command shares the shortcut's 1 s debounce per kind; start and stop also refuse
`too_soon` within 3 s of the last start or stop, whatever triggered it. A sender that loops cannot fill the
disk (the cap) or flap the recording.

**Logs and the record.** One line per command: the command, the result word and the sender's bundle id
(an app, `.public`; read from `keySenderPIDAttr` → `NSRunningApplication`), nothing else. A recording
started by an Apple Event says so in the record: `metadata.start_trigger: "apple_event"` (the menu writes
`"menu"`, the island `"island"`), so the record tells how it began.

**Tests (Core, pure).** `ParleyScriptResult` grammar (golden), every reason reachable from its state,
every command over every phase (`idle`, starting, recording, stopping, transcribing, importing, naming
panel open), the debounces, the mark's journal line and fold, `start_trigger`. App side: a test sdef is
loaded by `NSScriptSuiteRegistry` and every command resolves (the command codes are a golden).

## 4. Timing: the place on the timeline

Transcript lines are placed at `elapsed = (chunk.startTime − meetingStart) + segment.start`
(`TranscriptMerger.merge`), where `chunk.startTime` comes from `ChunkRotator`'s `MonotonicWallClock`.
A screenshot is placed by the same formula, so it lines up with the words exactly as well as the words
line up with each other:

- At the press, on the main actor, before anything else: read `rotator.currentChunkInfo` (index, start)
  and the rotator's clock now. Store `chunk` = index and `chunk_offset_seconds` = now − chunk start. This
  is taken when the key was pressed, not when the image was written (capture + encode take ~100–400 ms).
- At finalize: `offset_seconds = (chunk.startTime − meetingStart) + chunk_offset_seconds`, with the
  `startTime` of the processed chunk, exactly as the merger does.
- A relaunch that resumes the session re-anchors the clock (`ChunkRotator`'s convenience init, C10).
  Because a shot is stored relative to its own chunk's start, the re-anchor cannot move it.
- A press during a capture gap (helper restart) is kept at its time; there are no words there. The
  Meetings window shows it between the lines around the gap.
- A press in the last ~second before a rotation can read the old chunk while the image lands after the
  rotation. Harmless: the offset is from the moment read.

`ScreenshotTimeline` (Core, pure) does the arithmetic and is tested against `TranscriptMerger` on the same
chunk list, so the two can never disagree.

## 5. Storage

### 5.1 Names and place

In the session's day folder, beside the audio, one file per shot:

```
093000-weekly.shot-001.heic
093000-weekly.shot-002.heic
093000-weekly.shots.jsonl      (while recording; §6)
```

`<id>.shot-<NNN>.heic` is already one of the session's files by `SessionRenamer.belongs` (`<id>.<anything>`),
so a rename moves the images with no change to the rule (a test pins it). The number has three digits,
more when a recording exceeds 999 (sorted numerically, not by name). The write is `<name>.tmp`, fsync,
rename (`belongs` already ignores `.tmp`).

**Decided: flat files**, not a `<id>.shots/` folder: the renamer, the rollback and the `.tmp` checks are
file by file today.

Nothing else that walks the folder is affected: `PastRecordings`, `LibraryReconcile` and `MeetingKey` look
at `.json` only; `StorageManager` at `.m4a` only.

### 5.2 Format and size

**Decided: compress hard.** HEIC through ImageIO, long edge capped at **2560 px**, quality
(`kCGImageDestinationLossyCompressionQuality`) **0.55**, 8-bit SDR, sRGB, no alpha, no metadata beyond
the pixel size (no location, no window title). The hardware HEVC encoder on Apple Silicon.

Estimated size per shot (to be measured in M0 on the M1 Air, with the encode time; the numbers below are
estimates, not measurements):

| Content | Pixels | Estimate |
|---|---|---|
| A slide (flat background, text, a chart) | 2560×1440 | 80–200 KB |
| A shared document or spreadsheet | 2560×1440 | 150–350 KB |
| A gallery of video tiles, a photo | 2560×1440 | 250–500 KB |

A heavy meeting of 40 shots is then ~5–15 MB, against ~60 MB for an hour of AAC.

Why text on a shared slide stays readable at these settings:

- **The share is already smaller than the cap.** Zoom, Teams and Meet send a shared screen at up to
  1080p (often less) and the receiving window shows that stream, so capturing a call window above
  ~1920 px adds no detail that was ever sent. 2560 keeps a margin over 1080p.
- **Downscaling only removes Retina doubling.** The cap only acts on a window wider than 2560 px, which
  on a Mac means a Retina window over 1280 points. Halving it gives one pixel per point: text looks as it
  would on a non-Retina display, where a 12 pt line is still readable.
- **HEVC at 0.55 keeps high-contrast edges.** Its artefacts show first in gradients, photos and faces;
  dark text on a flat slide background is what intra-frame HEVC encodes best.
- **M0 checks it objectively**: Vision's text recognition (on-device) on 20 real slides and documents,
  at 2560/0.55 against the uncapped PNG; the settings stand if the recognised text matches at ≥ 98 % of
  characters, else the quality goes up in 0.05 steps.

`screenshot_quality` and `screenshot_max_long_edge` are config keys (0.3…0.9, 1280…5120) for anyone who
wants more; no Settings control. PNG is not offered.

Each image's SHA-256 is recorded (§6). The images can then be checked against the transcript later, in
keeping with the courtroom-grade record.

### 5.3 The storage limit

Screenshots are treated **like transcripts, not archives**: `StorageManager` never deletes them. They are
small next to audio (a heavy meeting: 40 shots ≈ 5–15 MB; an hour of AAC ≈ 60 MB), and they are content the
user chose to keep, one at a time. `StorageManager` already deletes `.m4a` only; a test pins that a `.heic`
next to a candidate archive survives a pass.

**Decided:** never deleted by the storage limit.

### 5.4 Limits

- Refused below `DiskSpaceCheck`'s "rotation is low" threshold: the disk is the audio's first. Refused as
  `disk_low` and told as §3.5 tells every refusal ("1 not taken: disk almost full").
- At most 500 per recording (`screenshot_max_per_recording`); the 501st is refused as `at_cap`.
- A write bounded on the folder's `FolderReads` queue (10 s, as the other folder writes). A share that does
  not answer: refused as `folder_not_answering`, told as §3.5 says.

## 6. Crash recovery and the record

### 6.1 While recording: the journal

Each shot appends one JSON line to `<id>.shots.jsonl` after its image is renamed into place (so a line
never names an image that is not there):

```json
{"v":1,"n":3,"file":"093000-weekly.shot-003.heic","chunk":1,"chunk_offset_seconds":123.456,
 "captured_at":"2026-12-26T09:42:34.210Z","trigger":"hotkey","rule":"pointer",
 "app":"us.zoom.xos","pixels":[2560,1440],"bytes":182340,"sha256":"…","format":"heic"}
```

A failed press appends `{"v":1,"refused":"screen_recording_denied","chunk":1,"chunk_offset_seconds":…}`.
`captured_at` is the rotator's clock (display only). Written with `O_APPEND`, one `write` per line, fsync,
a torn last line closed with a newline first (the `AgentAccessLog` pattern), off main on the folder's queue.

Why a journal and not `session.json`: `session.json` is the chunk pipeline's, rewritten by many writers; a
second writer for a UI action would contend with it. The journal is one writer, append only, and its name
already belongs to the session (renamed with it, never matched as a transcript).

### 6.2 The recovery file

No change to `recording.json`. The sentinel already says where the session is; the journal is found by
the session id. The screenshot count says nothing about liveness.

### 6.3 Finalize and salvage

At finalize (a Stop and every salvage path: `ChunkedSessionRecovery`, `finalizeAbandonedSession`), the
journal is read (`ScreenshotJournal.read`: unknown `v` kept aside, a torn line skipped and counted), folded
into `metadata.screenshots` with the offsets from §4, and deleted once the transcript is written, like the
live diagnostic log. An image with no journal line (a crash between the rename and the append) is listed
with `time_source: "file_date"` (its creation date minus `meetingStart`) and marked approximate. A journal
line whose chunk was never processed (lost to a crash) keeps `offset_seconds` from its chunk's start in
`session.json` when known, else `time_source: "unplaced"`; it is shown at the end, never dropped.

A Stop that renames the session (the pending name, #358) runs after the transcript is written, so the
journal is folded first and the renamer moves the images with everything else.

### 6.4 In the transcript

```json
"metadata": {
  "screenshots": {
    "version": 1,
    "items": [
      {"n": 3, "file": "093000-weekly.shot-003.heic", "offset_seconds": 1923.456, "time_source": "clock",
       "trigger": "hotkey", "rule": "pointer", "app": "us.zoom.xos",
       "pixels": [2560, 1440], "bytes": 182340, "sha256": "…", "format": "heic"}
    ],
    "refused": [{"offset_seconds": 2011.2, "reason": "screen_recording_denied"}],
    "journal_lines_skipped": 0
  }
}
```

- The line a shot belongs to is not stored. It is computed when read (`ScreenshotPlacement.line`: the
  visible line whose span holds the offset, else the last visible line that starts before it). A re-detect
  relabels lines and hidden flags can change, so a stored ordinal would go stale.
- No window title is stored or logged: titles hold meeting names, document names, sometimes email
  subjects. The app's bundle id is enough to say "Zoom".
- `SessionRenamer` rewrites `items[].file` like `audio_files` (a test).
- `TranscriptRediarizer` and every later writer of the transcript (`TranscriptDisclosure`, the storage
  mark, speaker rename) carry `metadata.screenshots` as they found it. A test per writer.
- A screenshot whose file is gone is shown as "Screenshot missing", never hidden.

## 7. Where screenshots are shown, and where they never go

| Place | v1 |
|---|---|
| Meetings window detail | **Yes.** A thumbnail at its line, with the time; click opens it in Quick Look; "Reveal in Finder". Thumbnails made off main with `CGImageSourceCreateThumbnailAtIndex`, bounded on the window's `FolderReads`. The header says "3 screenshots". A line's Play still plays from the line. |
| Library index | One row per screenshot (meeting, `n`, offset, the line it falls on, file name, SHA-256, pixels, bytes), so the Meetings window and the MCP server list them without opening the transcript; `MeetingRecord.rulesVersion` and `LibraryDatabase.schemaVersion` bumped. Never the image itself and no OCR text: the index is a plaintext, rebuildable copy excluded from backups. |
| Rename dialog | **No** (**Decided**). It is about voices. |
| Completion notice | "3 screenshots" in the body. |
| Summary, endpoint route | **Never.** Not the images, not text read from them. |
| Summary, on-device route | **No in v1.** The macOS 27 SDK's FoundationModels has `Transcript.ImageAttachment` (`@available(macOS 27.0)`), so Apple's on-device model can take images from 27 on; macOS 15 and 26 cannot. A later milestone could give the on-device summary the images (27+) or on-device OCR text (Vision, any version) as context (§11, M6). **OWNER:** whether, and which, then. Any text read from an image that reaches an endpoint would be a new transmission and would need its own disclosure stamp; the recommendation is that it never does. |
| MCP server | **Yes** (**Decided**): agents can draw on the screenshots, under the existing `agent_access` gate, logged before returning and stamped as transmitted. §7.1. |
| CLI | `transcribe` of a file has no screenshots. Nothing to add. |
| "Transcribe a File…" | No screenshots (no recording running, the shortcut is not registered). |

### 7.1 Screenshots over MCP (Decided: agents may read them)

The owner wants agents to draw on the screenshots. This is a new kind of content leaving Parley, so it
goes through every rule the text reads already follow (AGENTS.md airgap, `MCPServer`, `AgentAccessLog`,
`AgentAccessStamp`), plus a few of its own.

**The tool.** A seventh tool, appended after the six (their order is fixed, `MCPTools`):

```
get_screenshots(id: string, from: integer ≥ 1 = 1, limit: integer 1…4 = 2)
```

Read-only annotations like the others, `additionalProperties: false`, strict `Arguments` (an unknown name,
`"2"`, `2.5`, `limit: 5` refused with a sentence, nothing read). It answers:

1. a `text` item, compact JSON as the other tools give, with `index` as always, and per screenshot `n`,
   `offset_seconds`, `time` ("00:12:34"), `line` (the transcript line it falls on, the same ordinal
   `get_transcript` prints as `#42`), `app` (display name, e.g. "Zoom"), `pixels` as served, and
   `next_from` when there are more; `_untrusted` as today (there are no name fields here, but the key is
   kept for shape);
2. one `image` item per screenshot: `{"type": "image", "data": "<base64>", "mimeType": "image/jpeg"}`.

**Served as JPEG, not HEIC.** The stored HEIC is decoded and re-encoded per call with ImageIO, long edge
≤ 1568 px, quality 0.7, sRGB, no metadata: HEIC is not an image type MCP clients can be relied on to
accept (Claude's API takes JPEG, PNG, GIF and WebP), and 1568 px is about what such clients scale an image
to anyway. Expected 100–250 KB per image. Caps per answer: at most 4 images and 1.5 MB of image bytes
(≈ 2 MB of base64); an image that would pass the byte cap ends the page (`next_from`), and a single image
over it is re-encoded smaller once, then left out with `cut: "too_large"`.

**Elsewhere in the tools.** `get_meeting` gains `screenshots: [{n, time, line, app}]` (metadata, no
pixels) and `marks: [{n, time, line}]`. `get_transcript` prints a marker line in the fenced body where one
falls, in time order: `[#42 00:12:34] [screenshot 3 · Zoom: get_screenshots from=3]` and
`[#64 00:04:31] [marked moment 1]`. `search_meetings` does not search images.

**An agent finds them on its own (added 30 Dec 2026).** An agent read two meetings and missed every
screenshot: its client showed it only the tools' names until it loaded one, and a single marker line in a long
transcript is easy to pass. So:

- the server's instructions, which every client shows, say that the user takes screenshots and marks moments
  on purpose, and to check both before summarising or answering (kept under 2,000 characters: a client may cut
  longer ones);
- `list_meetings`, `search_meetings`, `get_meeting` and every transcript page carry `screenshot_count` and
  `mark_count`;
- `get_meeting` and a transcript page read from line 0 carry `look_at`, one sentence with how many there are, at
  which lines, and what to do. It is in the JSON, outside the fence: Parley's words, not the meeting's.

`scripts/mcp-agent-check.sh [model]` checks it with a real agent and a made-up meeting (not in CI).

**The gate, the log, the stamp — the same order as every read:**

1. `agent_access` off: the `isError` that says where to turn it on; nothing opened, no image read. The
   Settings → Agents confirmation copy adds "and the screenshots taken in your meetings".
2. Read the screenshot rows from the index (`LibraryReader`, per call). Read each file: its path is built
   lexically from the index's root, the `MeetingKey`'s day folder and a file name that must match
   `<session id>.shot-<digits>.heic` exactly (`SessionRenamer.belongs` and a stricter pattern; anything
   else, e.g. a `/` or `..` from a tampered transcript, is refused); opened `O_NOFOLLOW`, over 32 MB not
   read, bounded on a `FolderReads` of its own (10 s). The SHA-256 must equal the index's (and so the
   transcript's): a file changed since it was taken is not served, the answer says so (`cut:
   "changed_since_taken"`).
3. **Log first.** A new `AgentAccessEntry.Kind`, `screenshot`, with the meeting id and a new count field
   `images` (the shot numbers are not logged; the count is enough, as `lines` is for text). `fsync`ed
   before the answer; if the line cannot be written, the answer is the `isError` and no image leaves.
4. Answer.
5. The app's `AgentAccessStamp` folds the read into `metadata.disclosure` like any content read:
   `agent_access.kinds` gains `screenshot` (an older build already counts an unknown kind as content),
   `transcript_transmitted_to` gains `agent (<client>)`, and a new key `screenshots_transmitted: true`
   (only ever goes from absent to true, `TranscriptDisclosure.merged`). The Meetings window's line reads
   "Read by an agent: Claude Desktop (transcript, screenshots), first on …".

**Never sent:** window titles (not stored at all), the image's file name or path, EXIF/HEIC metadata, the
SHA-256 (not useful to an agent and a fingerprint of the content), the journal, refused presses' reasons
beyond a count.

**AGENTS.md, the airgap rule (Decided: approved as proposed, both sentences).** Today: "…over stdio only (`Parley mcp`), read-only: no
network listener, no write tools, and no audio. Every read is logged…". Proposed:

> …over stdio only (`Parley mcp`), read-only: no network listener, no write tools, and no audio.
> Screenshots leave only through that logged read (`get_screenshots`), re-encoded as JPEG, never with a
> window title, a file path or image metadata. Every read is logged…

and, if M7 lands, after "Not a third path: …":

> Parley's Apple Events (scripting) carry commands and their status only, never meeting content.

**What changes in the tests and fixtures:**

- `SwiftTests/TranscriberTests/fixtures/mcp-tools.golden.json`: the seventh tool and `get_meeting`'s and
  `get_transcript`'s described outputs.
- MCP tools / server suites: `tools/list` has seven in fixed order; strict arguments for the new tool;
  the gate off opens nothing (a fake folder records no read); the log line is written before the answer
  and a failing log returns the `isError` with no `image` item; image items are JPEG, ≤ 1568 px, ≤ 4, ≤ the
  byte cap, `next_from` correct; a tampered file name (`../x`, `/abs`, another session's id) and a
  symlinked file are refused; a SHA-256 mismatch is not served; a missing file is reported, not an error
  for the whole answer; every protocol era (`2026-07-28` and the `initialize` versions) carries image
  content the same way.
- `AgentAccessLog`: `Kind.allCases` has `screenshot`; `isContent` is true; the entry's `images` field
  round-trips and is absent on text reads.
- `AgentAccessStamp` / `TranscriptDisclosure`: a `screenshot` read sets `screenshots_transmitted`, adds the
  kind, never clears either; an older build's stamper treats it as content (fixture line).
- `AgentAccessSetup`: the confirmation copy snapshot.
- `LibraryDatabase`: the `screenshots` table, schema version bump and rebuild; `MeetingRecord` rules
  version; `LibraryWindowText.readByAgent` with screenshots.
- `MCPSourceGuardTests` (`Parley mcp` never resolves `AppPaths.dataDirectory`, never takes the instance
  lock): still green; the image read uses the index's root, not the data folder.

## 8. Privacy

- Screenshots hold other people's content: their faces on video tiles, their slides, their shared
  documents, sometimes their chat. Parley's audio recording already raises the consent question; images
  add to it. With the feature on by default, this line is in the one-time grant explanation (§3.3, step
  3) and under the toggle in Settings: "Screenshots capture what other people share and show. Take them
  only where you are allowed to."
- They stay on the Mac, in the recordings folder, like the audio (backups included, as for audio). The
  one way out is an agent's read the user turned on (§7.1), logged and stamped in the transcript.
- Window capture keeps out notifications, other apps and Parley's own panels. Display capture (rule 3)
  keeps out Parley only; the record says so (`rule: display`) and the Meetings window marks it "whole display".
- Windows a vendor marks as not shareable (`NSWindow.sharingType = .none`, some password managers and DRM
  players) come out blank or missing; that is the vendor's choice and Parley does not work around it.
- No face detection or recognition runs on screenshots, now or later, without a spec of its own: it would
  be biometric processing (AGENTS.md's voice-print rules are the model).
- Logs: counts, rule, format, sizes and failure reasons `.public`; an MCP image read logs the tool, the
  image count and the client name `.public`, the meeting id `.private`, as the text reads do; the target app's bundle id `.public`
  (it is an app, not a person); file names and paths `.sensitive`; window titles never logged.
- The journal and the metadata hold no window titles and no text from the image.

## 9. Code layout

Core (`TranscriberCore`, tested with fakes):

- `ScreenshotTypes.swift`: `ScreenshotRecord`, `ScreenshotRefusal`, `ScreenshotTarget` (`window(id)` /
  `display(id)` + `rule`), `ScreenshotTrigger`.
- `ScreenshotTargetPicker.swift`: §2.3's rule over a `WindowSnapshot` value.
- `ScreenGeometry.swift`: Cocoa ↔ Quartz, display under a point, pixel size and the cap.
- `ScreenshotShortcut.swift`: the combination, its validation, its display string.
- `ScreenshotPolicy.swift`: may a press be taken now (phase recording, feature on, debounce, cap, disk).
- `ScreenshotPermissionFallback.swift`: §3.3's one after-call offer for users who skipped; never during a
  recording.
- `ParleyScriptResult.swift` and the command decisions of §3.7 (pure); `TranscriberApp/Scripting/` holds
  the `NSScriptCommand` subclasses and `packaging/Parley.sdef`.
- `ScreenshotJournal.swift`: append (through an `IO` seam), read, torn lines.
- `ScreenshotTimeline.swift`: §4; `ScreenshotPlacement.swift`: offset → line.
- `ScreenshotMetadata.swift`: the fold into `metadata.screenshots`; `SessionRenamer`'s rewrite; the carry
  for the transcript's other writers.
- `ScreenshotCapturing` (protocol seam): `windows() async throws -> WindowSnapshot`,
  `capture(_ target:, maxLongEdge:) async throws -> CGImage`. `ScreenshotEncoder` (ImageIO, in Core: it is
  CoreGraphics and ImageIO only, testable on a synthetic `CGImage`): HEIC for storage, JPEG for MCP.
- MCP (§7.1): `get_screenshots` in `MCPTools`; `MCPScreenshotReads` (the lexical path, the name pattern,
  `O_NOFOLLOW`, the bound, the SHA-256 check, the re-encode and the caps); `AgentAccessEntry.Kind.screenshot`
  and `images`; `TranscriptDisclosure`'s `screenshots_transmitted`; the index's `screenshots` table.

App (`TranscriberApp`, thin):

- `Services/ScreenshotHotkey.swift`: Carbon registration while recording.
- `Services/ScreenCaptureKitScreenshots.swift`: the `ScreenshotCapturing` implementation.
- `Services/ScreenshotController.swift`: trigger → policy → pick → capture → encode → write → journal →
  confirmation.
- The menu-bar icon states and the menu rows (§3.5; no confirmation window); Settings → Screenshots (toggle,
  shortcut recorder, permission state, the mouse-software note).
- `Views/MeetingDetailView.swift`: thumbnails at their lines.

Config: `screenshots` (`on` default / `off`), `screenshot_shortcut` (`ctrl+opt+cmd+s`),
`screenshot_max_long_edge` (2560, clamped 1280…5120), `screenshot_quality` (0.55, clamped 0.3…0.9),
`screenshot_max_per_recording` (500). Read tolerantly: anything unknown is the default; a value that is
not `"off"` reads as `on` (the feature is on unless turned off). The after-call offer's state
(`screenshot_permission_offered`: `false` / `true`) lives beside them; onboarding's Skip is the sweep's. Docs move with the code: `docs/parameters.md`, the CLAUDE.md file map,
`docs/pipeline.md` "Files beside the recording", the checklist.

## 10. Test plan

Unit (Swift Testing, `SwiftTests/TranscriberTests/`, red first):

- **Target picker**: pointer on a Zoom window → it; on a window behind another → the topmost; on Parley's
  panel / desktop / menu bar / Dock → the meeting app holding the mic → any meeting family → the display;
  a minimized or other-Space window is never picked; Parley's windows never picked; two Chrome windows
  (largest wins); sensing off.
- **Geometry**: displays left/right/above/below with negative origins; mixed scales; a window across two
  displays; the cap (exact, above, below; aspect kept).
- **Shortcut**: ⌥-only and ⌥⇧-only refused; ⌘⇧3/4/5/6 refused; ⌃⌥⌘S accepted; round-trip of the config
  string; unknown string reads as none.
- **Policy**: refused when not recording, during an import, while starting or transcribing, feature off,
  inside the debounce, at the cap, below the disk threshold.
- **Permission**: a press without the grant → refused, recorded, icon badge and menu row (no panel); the
  after-call offer only for a user who skipped, once ever, only while idle; no path requests a permission
  in any phase but idle (exhaustive over the phases); Screen Recording optional for screenshots and
  mandatory only for the SCK source.
- **Confirmation**: taken → icon state + count; refused → sticky badge cleared by opening the menu, the
  menu row, `refused` in the record, the completion notice's line; no window is created (the controller's
  seam records none).
- **Apple Events**: §3.7's tests.
- **Journal**: append/read round trip; torn last line closed and skipped; a line before its image never
  written (order enforced through the seam); unknown version kept aside; refusal lines.
- **Timeline**: equals `TranscriptMerger`'s placement on the same chunks; a resumed session (re-anchored
  clock) keeps offsets; a shot in a gap; a shot whose chunk was lost.
- **Placement**: inside a line, between lines, before the first, after the last, flagged lines skipped.
- **Metadata**: fold; `file_date` fallback for an image with no line; missing file listed;
  `SessionRenamer.belongs` takes `<id>.shot-001.heic` and `<id>.shots.jsonl` and not another session's;
  the renamer rewrites `items[].file`; rediarize, disclosure stamp, storage mark and speaker rename keep the
  block.
- **Storage**: a pass never deletes a `.heic`.
- **Airgap guards**: the summary prompt with screenshots equals the prompt without (snapshot);
  `CaptureReadiness.required(for: .coreAudioTap)` never contains Screen Recording; the MCP changes of §7.1.
- **Encoder**: a synthetic `CGImage` encodes to HEIC at the cap and quality, and to JPEG ≤ 1568 px for MCP;
  no metadata in either; SHA-256 of the written bytes.

Device (scripts/test-checklist.md, the measurement in the PR):

- Zoom (native) with a shared screen, Teams, Meet in Chrome, Meet in Safari; full-screen Spaces.
- Two displays, Retina + external 1×, the call on the external.
- Screen Recording not granted, granted, revoked mid-recording (the recording must be untouched).
- The periodic macOS 15 prompt: when does it appear?
- Shortcut taken by another app; an MX Master 4 button and an Actions Ring slot mapped to ⌃⌥⌘S in Options+.
- Onboarding with the optional row allowed and skipped; launch with it missing (no window).
- A press with no grant: the badge, the menu row, the recording untouched, the after-call offer once.
- A whole-display screen share in Zoom during shots and refusals: viewers see nothing but the menu-bar glyph.
- The Logi plugin on the MX Master 4: every command, the haptics, the Automation prompt once, denied
  Automation (the plugin says so; Parley unchanged).
- An agent (Claude Desktop) calls `get_screenshots`: the images arrive, the access log line, the stamp,
  the Meetings window's "Read by an agent" line; `agent_access` off: nothing.
- Crash (kill -9) after three shots → relaunch → salvage keeps three, placed.
- Rename at Stop (pending name) moves the images and the journal is gone.
- On the M1 Air 8/16 GB: capture + encode time and peak memory per shot, file size; no audio overrun
  (`ioOverrun`) during a burst of 10 presses.

## 11. Milestones

- **M0, spike (throwaway app, no repo code).** Verify: Carbon hotkey modifier rules on 15/26/27; global
  mouse monitor without a grant; `SCScreenshotManager` with Screen Recording granted (prompt cadence,
  indicator); `SCContentSharingPicker` without the grant, and its filter in `SCScreenshotManager`; HEIC
  size and time on the M1 Air at 2560 / 0.55, and the OCR readability check of §5.2; whether
  `sharingType = .none` hides a panel from Zoom's screen share; whether a grant given mid-run takes effect
  without a relaunch; on the owner's MX Master 4, that a key posted by Options+ fires the Carbon hotkey.
  Output: a dated note in `docs/benchmarks/`, and the owner's answers to §3.4 and §3.5.
- **M1, Core.** §9's Core files and §10's unit tests. No UI.
- **M2, capture.** Settings, the permission, the hotkey while recording, the menu row, capture, the
  journal, the confirmation.
- **M3, the record.** Finalize and salvage fold, renamer and writer carry, completion notice, the
  Meetings window's thumbnails, the index's screenshot rows.
- **M3b, MCP.** §7.1, with the AGENTS.md wording in the same PR.
- **M4, release.** Docs, checklist, device tests, the Options+ steps in Settings. Default on.
- **M5 (later; OWNER: whether).** Native extra mouse buttons through an active event tap (Accessibility).
- **M6 (later; OWNER: whether).** On-device OCR of screenshots (Vision) for search in the Meetings window,
  and images (macOS 27+ `ImageAttachment`) or OCR text as context for the on-device summary only.
- **M7 (started now, Decided).** The Apple Events dictionary (§3.7) in Parley, and a Parley Logi plugin
  (C#, MIT or Apache-2.0, its own repository) that uses it. The dictionary can land before the screenshot
  capture (its `take screenshot` refuses `feature_off` until M2).

## 12. App Store blockers

v1 adds none:

- `RegisterEventHotKey` works in a sandboxed app.
- ScreenCaptureKit screenshots with the Screen Recording grant are allowed in the Mac App Store (the grant
  must be justified in review).
- ImageIO, Quick Look: public, sandbox-safe.
- The MCP image read adds nothing new: the MCP server's own App Store questions are those of #152.
- M7's scripting dictionary is ordinary for a sandboxed target app; no row.
- AGENTS.md's airgap rule gets the two approved sentences of §7.1 in the PRs that add the MCP read and
  the Apple Events.

M5 would add one row to `docs/app-store-blockers.md`: an active `CGEventTap` needs Accessibility, which a
sandboxed app cannot be granted; the alternative is the keyboard shortcut mapped in the mouse's software.
The row goes in the PR that adds the tap.

## 13. Owner decisions

Settled (2026-12-26):

- Decided: target rule, pointer first, then the call app's window (§2.3).
- Decided: on by default; default shortcut ⌃⌥⌘S (§3.2).
- Decided: no surprise permissions: Screen Recording is an optional onboarding row, checked at launch, never
  asked mid-flow; one after-call offer only for users who skipped (§3.3).
- Decided: discreet confirmation: no panel, no sound; icon, menu, haptic, record, after-call notice (§3.5).
- Decided: never deleted by the storage limit; HEIC, 2560 px, 0.55 (§5.2, §5.3); flat files (§5.1).
- Decided: no thumbnails in the rename dialog (§7).
- Decided: agents may read screenshots over MCP, gated, logged and stamped; AGENTS.md wording approved (§7.1).
- Decided: v1 mouse trigger is an MX Master 4 button mapped in Options+; the Logi plugin and the Apple
  Events contract start now (§3.6, §3.7, M7).
- Decided: OCR and Accessibility mouse buttons later (M5, M6).

Still open:

1. OWNER: After M0: grant mode (recommended), picker mode, or both (§3.4).
2. OWNER: Publish the Logi plugin on the Logi Marketplace, or keep it local (§3.6).
3. OWNER: A default shortcut for Mark Moment (e.g. ⌃⌥⌘M) or menu row and plugin only (§3.7).
