# Test Checklist — capture reliability overhaul

Spec: `docs/superpowers/specs/2026-09-24-capture-reliability-design.md`. Measurement decisions (what each
number changes, and the default if it is not measured): `docs/superpowers/specs/2026-09-24-capture-reliability-measurements.md`.

**The promise under test:** for each side (your mic = LEFT, the other side = RIGHT), at every moment it is
**captured**, or **healed within seconds**, or **you are told loudly and keep being told**. Never neither.
Every mid-call item ends with the same check: after Stop, the `.m4a` channel has the audio, or an alarm
stayed up, and `metadata.capture.<side>.status` says which.

## Setup (once per session)

1. Build and install the merged tree: `python3 scripts/dev.py` (a release build; it prints
   "RELEASE build installed"). Settings → Audio → Capture Method →
   **Core Audio Tap** (the default for new installs).
2. Evidence folder and a copy of your config:
   `mkdir -p ~/Desktop/parley-x1 && cp ~/Library/Application\ Support/Parley/config.json ~/Desktop/parley-x1/config.before.json`.
   Put each item's evidence in `~/Desktop/parley-x1/<item>/` (for example `D-03/`).
3. Keep a log capture running in its own Terminal window for the whole session:
   `log stream --predicate 'subsystem == "eu.fmasi.parley"' --level debug | tee -a ~/Desktop/parley-x1/stream.log`.
   `log show` does not keep `.info` lines, so this stream is the only record of most log lines quoted below.
4. Paste these helpers into the Terminal you work in:
   ```zsh
   CFG=~/Library/Application\ Support/Parley/config.json
   # the transcript's capture facts
   meta()  { python3 -c 'import json,sys;m=json.load(open(sys.argv[1]))["metadata"];p=m.get("capture_provenance") or {};print(json.dumps({k:m.get(k) for k in ("dual_stream","capture","processing_issue_count","processing_issues","merged_audio","audio_files")},indent=1,ensure_ascii=False));print(json.dumps({k:p.get(k) for k in ("remote_coverage","local_coverage","retries","recovered","quality_anomaly_count","system_audio_unrecovered","reconstructed")},indent=1))' "$1"; }
   # a .diag.jsonl in time order (the file exists only when the session had an anomaly)
   diag()  { python3 -c 'import json,sys;[print(e["timestamp"],e["origin"],e["kind"],json.dumps(e.get("detail",{}))) for e in (json.loads(l) for l in open(sys.argv[1]) if l.strip())]' "$1"; }
   # right channel (the other side) of an .m4a: mean around -91 dB means digital zero
   rch()   { ffmpeg -hide_banner -i "$1" -af "pan=mono|c0=c1,volumedetect" -f null - 2>&1 | grep -E 'mean_volume|max_volume'; }
   # exact-zero runs of 1 s or more: zeros <file> <channel: 0 = left or mono WAV, 1 = right> <start s> <length s>; times are relative to <start>
   zeros() { ffmpeg -hide_banner -ss "$3" -t "$4" -i "$1" -af "pan=mono|c0=c$2,aformat=sample_fmts=flt,silencedetect=noise=-100dB:d=1" -f null - 2>&1 | grep -E 'silence_(start|end)'; }
   dur()   { ffprobe -v error -show_entries format=duration -of csv=p=0 "$1"; }
   # set a config key to a JSON value, or remove it with null. Quit Parley first (menu → Quit): Parley reads config.json only at launch.
   # coreaudiod IO overloads since a time ("2026-10-01 14:00:00"): all of them, those reported for Parley's capture helper, and their causes
   ovl()   { local all out; all=$(log show --start "$1" --predicate 'process == "coreaudiod" AND eventMessage CONTAINS "Audio IO Overload"' 2>/dev/null | grep -c "Audio IO Overload"); out=$(log show --start "$1" --style compact --predicate 'process == "coreaudiod" AND eventMessage CONTAINS "issue_type" AND eventMessage CONTAINS "eu.fmasi.parley.capture-helper"' 2>/dev/null | grep '"issue_type": overload'); echo "coreaudiod overloads: all=$all, reported for the capture helper=$(printf '%s' "$out" | grep -c overload)"; printf '%s\n' "$out" | grep -oE '"cause": [A-Za-z]+' | sort | uniq -c; }
   # the capture callbacks' timing since a time: one "IO cycles (system|mic)" line per track per Stop (#247)
   iocyc() { log show --start "$1" --style compact --predicate 'subsystem == "eu.fmasi.parley" AND eventMessage CONTAINS "IO cycles"' 2>/dev/null | grep "IO cycles"; }
   cfg()   { python3 -c 'import json,sys;p=sys.argv[3];c=json.load(open(p));k,v=sys.argv[1],json.loads(sys.argv[2]);c.pop(k,None) if v is None else c.update({k:v});json.dump(c,open(p,"w"),indent=2);print(k,"=",json.dumps(c.get(k)))' "$1" "$2" "$CFG"; }
   ```
5. For multi-chunk items, `cfg chunk_duration_minutes 10` (the minimum) makes a 2-chunk recording take ~12 min.
   Restore with `cfg chunk_duration_minutes 30`, or copy `config.before.json` back, at the end.
6. "Remote" audio means a real call where the item says so, otherwise a video or `afplay <file>` (use
   `while true; do afplay <file>; done` to loop). For a muted remote, join the meeting from your iPhone as
   the other participant and mute or unmute it there.
7. How to mark: tick an item only when every PASS condition held. On a failure, write `FAIL:` and one
   line under the item, and keep its evidence folder. "shot" means a screenshot (Cmd-Shift-4, Space,
   click the window) saved into the item's folder.

The transcript is `<recordings>/<date>/<id>.json`, the audio `<id>.m4a`, the event log `<id>.diag.jsonl`.
The alarm rows are: "The other side may not be recorded", "Your microphone isn’t being recorded",
"Recording to disk is in trouble", "The capture helper stopped answering", "Crash protection is off",
"Recording resumed after a crash", "Recording STOPPED", "Recording folder unavailable".

## P0 — live safety

- [ ] **D-01 An idle-exit does not disarm crash detection.**
  - Do: launch Parley and don't record for 12 min. Check `pgrep -fl audio-capture-helper-xpc` prints nothing. Start a recording with audio playing. After 30 s, `pkill -9 -f audio-capture-helper-xpc`. Stop after 1 more minute.
  - PASS: around the 10-min mark the log shows "XPC interrupted while idle — helper idle-exit, ignored", and no helper process is started again until you record. After the kill, the menu shows "Recording restarted — waiting for audio…", and the "Recording Resumed" notification comes only after audio frames arrive (never at the instant of the restart); it says "Some audio may have been lost". After Stop, `diag <id>.diag.jsonl` lists `xpcInterruption`, `retry` and a `captureGap` with reason `helper restart`; `meta` shows `capture.gaps` with `{reason: "helper restart", seconds ≈ the restart's few seconds}` (final review R-I1); and `rch` shows audio after the kill.
  - Capture: the log lines, `diag` output, `rch` output.

- [ ] **D-02a LaunchAgent: Quit removes it.**
  - Do: menu → Quit. Run `launchctl print gui/$(id -u)/eu.fmasi.parley >/dev/null; echo $?` and `ls ~/Library/LaunchAgents/eu.fmasi.parley.plist`.
  - PASS: the exit status is non-zero, and the plist does not exist.

- [ ] **D-02b LaunchAgent: a Finder launch hands over to launchd once.**
  - Do: after D-02a, open Parley from Finder. Watch the menu-bar icon. Then run `launchctl print gui/$(id -u)/eu.fmasi.parley | grep -E 'pid =|program ='`, `pgrep -x Parley`.
  - PASS: within ~2 s the icon disappears and reappears exactly once. `pgrep` prints one pid, and it equals the `pid =` value. The log shows "Handed over to launchd's own job — this process exits now", then "Instance guard: launchd job = true" for the survivor. No "Crash protection is off" row.
  - FAIL, and a release blocker: the survivor logs "launchd job = false" (see X3 M-L2).
  - Capture: the log lines, the `launchctl print` output.

- [ ] **D-02c LaunchAgent: a second launch is absorbed.**
  - Do: with Parley running, open it from Finder again.
  - PASS: no icon blink, still one `pgrep -x Parley` pid, the same as before, and no row.

- [ ] **D-02d LaunchAgent: a moved bundle is repaired silently.**
  - Do: `osascript -e 'quit app "Parley"'` (this keeps the LaunchAgent). `mkdir -p ~/Applications && mv /Applications/Parley.app ~/Applications/`, then open `~/Applications/Parley.app`.
  - PASS: one icon blink. `launchctl print gui/$(id -u)/eu.fmasi.parley | grep program` shows the NEW path, and its `pid =` equals `pgrep -x Parley`. No row.
  - Afterwards: menu → Quit, move the app back to `/Applications`, and open it (another single blink).

- [ ] **D-02e LaunchAgent: no hand-over while busy.**
  - Do: this needs a Parley that is NOT launchd's job, which the 30 s hand-over cooldown gives you. Right after D-02b's blink (within 30 s): `osascript -e 'quit app "Parley"'`, open Parley from Finder, and read the log line "LaunchAgent hand-over cooldown — one re-check in N s". Before N s pass, start a recording. Record 2 min, Stop, let the transcript finish, and close the rename panel.
  - PASS: no icon blink during the recording, the transcription, or while the rename panel is open, and no row. Within a few seconds of closing the last panel: one blink, and `launchctl print`'s `pid =` equals `pgrep -x Parley`.

- [ ] **D-02f LaunchAgent: an open menu defers the hand-over, and closing it resumes it.**
  - Do: repeat D-02b to reset the cooldown clock. Within 30 s: `osascript -e 'quit app "Parley"'`, open Parley from Finder, click the menu-bar icon, and keep the dropdown open past the N s from the cooldown log line.
  - PASS: the dropdown stays open (no blink), and the log shows "Crash-protection hand-over deferred by windows: <class>@<level>". After you close the dropdown, you see one blink within ~2 s, and `pid =` matches again.
  - Capture: the log lines.

- [ ] **D-02g LaunchAgent: a failure is loud.**
  - Do: menu → Quit, `chmod 500 ~/Library/LaunchAgents`, and open Parley. Then `chmod 700 ~/Library/LaunchAgents`, menu → Quit, and open Parley again.
  - PASS: with 500, the row "Crash protection is off" and ONE notification appear at once, not after 2 min. With 700, one blink and no row.
  - Capture: shot of the row.
  - Optional (15 min): on a non-job instance (the D-02e trick), leave Settings open 15 min. PASS: the row reads "Crash protection is waiting for you to close Parley’s windows…". Then press Record with that row still up. PASS: the row re-words to "Crash protection is off for this recording…" (#237), with no second notification.

- [ ] **D-02h Crash protection during a recording (final review A-I2).**
  - Do: make Parley a non-job instance whose hand-over is deferred: launch it from Finder with the Setup/repair window open (or the D-02e cooldown trick), or click Record within a second of launch. Record 5 min with audio, then Stop and let the transcript finish.
  - PASS: when the recording starts, the row "Crash protection is off for this recording — if Parley crashes now it will not relaunch or resume it…" appears with ONE notification, and no further notification for the rest of the call (not every 2 min). After Stop the row clears as transcription begins, not when the transcript is done (#236); once Parley is idle (no panel open) the hand-over runs (one icon blink).
  - Capture: shot of the row, the log line "Crash-protection hand-over deferred…" if any.

- [ ] **D-03 A crash relaunches and resumes within 5 s.**
  - Do: check that Parley is launchd's job (D-02b). Record a call or a looping `afplay`, talk for 1 min, then `date +%T; kill -SEGV $(pgrep -x Parley)`. Keep talking for 1 more minute, then Stop.
  - PASS:
    - the log shows "Instance guard: launchd job = true" ≤ 5 s after the kill (note the delay: M-L2);
    - the helper logs "Capture finalized after client disconnect";
    - the menu timer continues from the ORIGINAL start;
    - a floating alert says "Parley crashed at HH:MM:SS and resumed at HH:MM:SS — N s not recorded";
    - the red row "Recording resumed after a crash" stays until you acknowledge it;
    - after Stop, `meta` shows `capture.gaps` with `{reason: "app relaunch", seconds ≈ N}`;
    - the transcript has your speech from BEFORE the crash as well as after (the resume read the session by its id, R5), and `rch` has audio on both sides of the gap.
  - Note which crash time was used: the orphan chunk WAV's mtime (the helper sealed it on disconnect), or, with no orphan WAV, the recovery file's `lastAliveAt`, which can be up to 60 s early. Write down both N and the real gap.
  - Capture: shot of the alert, the log lines, `meta`.

- [ ] **D-04 Never delivered → heal → alarm (Incident B, on demand).**
  - Do: Quit, `cfg debug_drop_tap_frames true`, and open Parley. The helper now drops every tap buffer before its heartbeat. Loop `afplay`, then Record.
  - PASS (the ladder, from `diag` after Stop): within ~10 s, `neverDelivered` (track system); then up to 4 `tapRecoveryRung` (rung `rebuildAggregate`, `rebuildAggregate`, `rebuildTap`, `rebuildTap`) inside ~15 s; then `tapRecoveryGivenUp`.
  - PASS (the alarm): the floating window, a sound, a notification, and the red row "The other side may not be recorded" appear, while typing in another app keeps working. Click **Later**: the row stays. A second notification comes 2 min after the first. The window returns 3 min after Later. A `tapRecoveryRung` with `rebuildTap` runs every 60 s (the slow retry).
  - PASS (the dead-gate memory): stop `afplay` for ≥ 3 s. `livenessRecovered` with reason `gateClosed` appears, and the row goes away (nothing is expected to play). Start `afplay` again: ONE `tapRecoveryRung rebuildTap`, then `tapRecoveryGivenUp` and the row again within ~4 s, not a fresh 4-rung episode. A notification comes only if ≥ 2 min have passed since the last one (the notify floor).
  - PASS (the record): after Stop, `meta` shows `capture.remote.status == "neverDelivered"`. The completion notice reads "Transcription Complete — the other side was not captured" (it reads the per-side verdict, final review R-I2), never the plain "Transcription Complete". `-summary.md` (with an LLM endpoint) opens with a banner saying "Remote audio: not captured (0 s delivered of N s expected)".
  - Cleanup (required): Quit, `cfg debug_drop_tap_frames null`, and open Parley.
  - Note: the knob can't be removed mid-recording, because config is read only at launch. Healing that clears the row is checked in D-10, D-13 and D-16 instead.
  - Note: the Core test rig now drives the Incident-B chain (the helper's HF-4); this device item stays for the HAL half — the real tap, aggregate and IOProc.
  - Capture: `diag`, `meta`, shots of the window and the row.

- [ ] **D-05 A wedged helper is noticed, and does not freeze the app.**
  - Do: Record with audio playing. `pkill -STOP -f audio-capture-helper-xpc`. While it is stopped, open Settings, change Capture Method, and Save. Then `pkill -CONT -f audio-capture-helper-xpc`. Set Capture Method back, and Stop after 1 min.
  - PASS: within ~25 s (3 missed 5-s polls with a 3-s deadline each), the row "The capture helper stopped answering" appears. The menu and Settings stay responsive, and Save finishes within ~5 s. After CONT, the row clears within ~10 s and the timer keeps running. After Stop, the audio after CONT is in the `.m4a`. The frozen stretch is a gap, never an unexplained end.
  - Capture: shot of the row, the log lines.

- D-06 "Muted remote, no alarm (M-A)" is covered by N-01, N-02 and the measurement matrix below.

- [ ] **D-07 Permission denied mid-recording (the #220 path).**
  - Do: `tccutil reset AudioCapture eu.fmasi.parley`, quit and reopen Parley, and click **Don't Allow** on the system prompt. Play audio, then Record.
  - PASS: within ~15 s, the permission repair window ("Parley isn’t recording everything", its own window) and the red row "The other side may not be recorded" appear. The log shows no `tapRecoveryRung`: this is exact zeros from a denial, not never-delivered, so no ladder runs.
  - Do: while still denied, `pkill -9 -f audio-capture-helper-xpc` and wait 30 s.
  - PASS: the row never disappears. The new helper's first frames of zeros must not clear it.
  - Do: grant it in System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only.
  - PASS: the repair window closes by itself. The row clears only once remote audio plays, at the log line "System tap: real audio is arriving again — remote side restored".
  - PASS (after Stop): `diag` lists `systemAudioPermissionDenied` then `systemAudioPermissionRestored`. `rch` shows audio after the grant. The summary header says "system audio permission was not granted for part of the call".
  - Capture: shots of the window and the row, `diag`, `meta`.

- [ ] **D-08 The notify floor (no spam), except for past events.**
  - Do: record with a mic you can silence digitally. Either use the built-in mic in clamshell mode (external display + keyboard + power; the lid closed gives exact zeros, #193), or a USB mic with a hardware mute. Silence it for 20 s, unsilence it, and silence it again within 2 min of the first notification.
  - PASS: the first silence gives the row "Your microphone isn’t being recorded", a window and ONE notification within ~15 s. Unsilencing clears the row within ~2 s. The second silence brings the row back within ~15 s, but no notification or window until 2 min after the first notification; then exactly one.
  - Do: then `kill -SEGV $(pgrep -x Parley)`.
  - PASS: "Recording resumed after a crash" notifies at once, even seconds after another notification. Acknowledgeable past events are exempt from the floor.

- [ ] **D-09 Alarm panels over a full-screen call, without stealing focus.**
  - Do: put a Zoom, Teams or Meet call in full screen (its own Space), and click into its chat box. Trigger an app alarm: Record, then `pkill -STOP -f audio-capture-helper-xpc` (D-05's row, after ~25 s). Then `pkill -CONT`. Repeat with the repair window (D-07's denial) while the call is full screen.
  - PASS: each panel appears ON the full-screen call's Space, not on another desktop. Characters you type keep landing in the meeting chat while the panel is up. **Later** works with one click.
  - Note (informational): whether Esc dismisses the panel before you click it. A non-activating panel may need a click first.
  - Capture: shot of each panel over the full-screen call.

## Permission (#220 / PR #222 — still current)

- [ ] **P-01 Parley can be prompted on a click, and is listed (changed by the permission sweep).**
  - Do: `tccutil reset AudioCapture eu.fmasi.parley`, then quit and reopen Parley.
  - PASS: at launch NO system prompt appears by itself. The **Permission Needed** window lists System Audio Recording with **Grant**. Click Grant: the system prompt "“Parley.app” would like to record your system audio" appears. Allow: the window closes by itself. System Settings → Privacy & Security → Screen & System Audio Recording → **System Audio Recording Only** lists Parley, switched on.

- [ ] **P-02 Never asked at Record: starts at once without the other side, no prompt (changed by the permission sweep: never a held start).**
  - Do: output on the **built-in speakers**. `tccutil reset AudioCapture eu.fmasi.parley`, relaunch, click **Later** on the launch window, play audio, press Record (menu and, separately, the island's one-click start).
  - PASS: no system prompt appears at the press or at any point after it. The recording starts at once (timer running; the naming panel first on the menu path). The alarm "The other side of the call is not being recorded: System Audio Recording was never granted" is up and stays until Stop; the Permission Needed window opens (no prompt) saying this recording started without that side. `log show … category == "permissions"` has "Capture start: not opening [\"system (systemAudioRecording notDetermined)\"]".
  - PASS after Stop: the completion notice reads "Transcription Complete — the other side was not captured", its body "remote audio not captured: System Audio Recording was never granted". `meta` shows `capture_provenance.not_opened` = system / systemAudioRecording / notDetermined and `remote_coverage.status` `never_delivered`. The `.m4a` is mic-only.
  - Do: Grant from the window during a second such recording (the prompt appears on the click), Allow.
  - PASS: that recording stays without the other side (nothing opens mid-call); the NEXT recording has it.

- [ ] **P-03 Denied at launch: repair, not lockout.**
  - Do: switch Parley **off** under System Audio Recording Only, then quit and reopen it.
  - PASS: the menu is usable (no "Setup required"). A floating **Permission Needed** window lists System Audio Recording with **Open Settings**, which lands on the right pane. Switching Parley on closes the window by itself within ~2 s.

- [ ] **P-04 Recording with the permission off: starts, alarms, persists (changed by the permission sweep).**
  - Do: with the permission off, press Record. Then click **Later**, and cause an unrelated banner (switch the mic).
  - PASS: the recording STARTS (timer running, mic captured) and no tap is created (no prompt can come). The repair window opens saying "Parley isn’t recording everything … this recording started without that side", with the alarm "The other side of the call is not being recorded: System Audio Recording is turned off". The alarm can't be dismissed and survives the unrelated banner. The window reopens by itself after ~3 min.
  - Do: Stop, then start another recording with the permission still off.
  - PASS: the window opens again; `meta` `not_opened` says `denied`.

- [ ] **P-05 Fixed after Later: the next recording (changed by the permission sweep).**
  - Do: in P-04's second recording, with the window dismissed, switch Parley on in System Settings.
  - PASS: the window closes by itself, the alarm stays up and this recording stays without the other side (a side not opened at the start is not opened mid-call). Stop, Record again: the other side is recorded from its start, no alarm. (A permission REVOKED during a recording whose tap was open still heals in that recording: P-06.)

- [ ] **P-06 Revoked mid-call.**
  - Do: Record with remote audio playing. After ~20 s, switch Parley off under System Audio Recording Only. Then also switch the output device (this forces a rebuild).
  - PASS: either the right channel keeps its audio (macOS keeps feeding a running tap), or the repair window and the row appear within ~15 s. After the output switch, the alarm MUST be up.
  - Do: switch it back on.
  - PASS: the window closes by itself. One `.m4a` has audio before the revoke and after the fix, and `diag` shows `systemAudioPermissionDenied` then `systemAudioPermissionRestored`.
  - Do: repeat, but leave it off until Stop (click Later).
  - PASS: the row stays until Stop. `meta` shows `capture.remote.status` not `healthy`, and the summary header says the permission "was not granted for part of the call".

- [ ] **P-07 ScreenCaptureKit is unaffected, and switching to the tap asks at once.**
  - Do: set Capture Method to Screen Recording (legacy, until #221) and Save.
  - PASS: Setup and Settings show the **Screen Recording** row, and a recording works with no System Audio prompt.
  - Do: `tccutil reset AudioCapture eu.fmasi.parley`, switch back to Core Audio Tap, and Save.
  - PASS: the Permission Needed window opens immediately (not at the next meeting) with Grant; the system prompt appears only on the click.

## No surprise prompts (permission sweep, docs/permissions.md) — added 2026-12-26

Run on a **new macOS user account** (System Settings → Users & Groups → Add User), so nothing is granted and
no `tccutil` reset is needed. Install the release build there. Never reset TCC on the owner's own account
for these.

- [ ] **NP-01 Fresh user: every prompt at onboarding, none after.**
  - Do: first launch. Grant Microphone and System Audio Recording from Setup; Skip Calendar; Grant Notifications. Continue (the Documents folder prompt appears here, on Continue, with Setup on screen).
  - PASS: before Setup no prompt appears (no Documents prompt at launch). Continue enables only after both mandatory rows are green, never waiting on an optional one. After Continue: record a 2-minute call, open the naming panel, Settings → Audio (level meter), Rename Speakers…, Re-detect, Meetings window, a summary (if configured): **no system prompt at any point**.
  - Do: relaunch. PASS: no window, no prompt; `log show --predicate 'subsystem == "eu.fmasi.parley" && category == "permissions"' --last 2m` has one "Launch permission check" line naming `calendar` as skipped.
- [ ] **NP-02 Denied, then relaunch.**
  - Do: on the same account, switch Microphone off in System Settings, relaunch.
  - PASS: the repair window lists Microphone with Open Settings at launch; no prompt. Press Record anyway: the recording starts at once with the other side only, the alarm "Your microphone is not being recorded: Microphone is turned off" stays up, and the menu's mic switch says this recording has no microphone. Settings → Audio's level meter says "No access" and no prompt appears. After Stop the notice says "microphone not captured: Microphone is turned off".
- [ ] **NP-03 Microphone never asked, mid-session.**
  - Do: `tccutil reset Microphone eu.fmasi.parley` on the TEST account only, relaunch, click Later. Open Settings → Audio, then press Record (and, separately, the island's one-click start during a call).
  - PASS: the level meter says "No access" (no prompt). The recording starts at once without the mic, no prompt at the press; the Permission Needed window lists Microphone with Grant. Grant → the macOS prompt → Allow: the meter goes live, this recording stays without the mic, the next one has it.
- [ ] **NP-04 Grants wait for idle.**
  - Do: with Calendar never asked, start a recording and open Settings → Permissions.
  - PASS: Calendar's Grant is disabled with "Grant is available when Parley isn't recording or transcribing."; the menu's notifications "Turn On" raises nothing while recording. After Stop and transcription, Grant works.
- [ ] **NP-05 Local network summary endpoint.**
  - Do: set the summary endpoint to another Mac's LM Studio (`http://192.168.x.y:1234`) and Save.
  - PASS: the caption under the field says macOS will ask on Save; the Local Network prompt appears on Save (Allow). The next recording's summary runs with no prompt. With `http://127.0.0.1:1234` no caption and no prompt.
- [ ] **NP-06 Calendar prompt shows Parley's reason.**
  - Do: on the test account, Setup → Calendar → Grant.
  - PASS: the macOS prompt appears with Parley's sentence. This is the device check of gotcha 129's unverified claim that without `NSCalendarsFullAccessUsageDescription` the request was refused with no prompt (record which build was tested); after Allow, a meeting in progress names the naming panel's field.
- [ ] **NP-07 A TCC reset after onboarding: nothing to record, nothing prompted.**
  - Do: on the test account, `tccutil reset All eu.fmasi.parley` (that account only), relaunch, click Later, press Record.
  - PASS: no system prompt. The start fails with "Parley has no permission to record: grant Microphone and the other side’s permission in the permission window"; the Permission Needed window lists both with Grant. No WAV or session file is left in the day folder.
- [ ] **NP-08 ScreenCaptureKit without Screen Recording.**
  - Do: Capture Method → Screen Recording (legacy) and Save, with Screen Recording not granted to Parley; press Record.
  - PASS: no prompt; the recording has the mic only; the alarm and the notice name Screen Recording ("was never granted": its preflight cannot tell denied from never asked).

- [ ] **NP-09 Grant in Setup, then record at once (the stale preflight).**
  - Do: on a fresh test user, launch, Setup → Grant System Audio Recording and Microphone, Continue, and press Record within a minute (the same helper process: do not quit Parley).
  - PASS: both sides are captured; the log has no "not opened"; the notice is clean.
- [ ] **NP-10 Deny, re-grant in System Settings, record.**
  - Do: switch System Audio Recording off for Parley in System Settings, relaunch, then switch it back on there (not via Parley's Grant) and press Record without relaunching.
  - PASS: either both sides are captured, or the remote side is left out with the alarm and "remote audio not captured: System Audio Recording …" in the notice — never a prompt, never a silent remote track. Record which one happened and the build.
- [ ] **NP-11 A side left out survives the recording's events.**
  - Do: with Microphone off, start a recording, then in turn: close and open the lid (sleep and wake), wait past a chunk rotation (`chunk_duration_minutes` set to 1), try the menu's mic switch, and `kill -9` the helper (`pkill -9 audio-capture-helper-xpc`).
  - PASS: no prompt at any point; the mic alarm stays up throughout; the mic switch says this recording has no microphone; after the helper restart the log's start still says "mic NOT opened"; no "reopening mic" / heal line for the mic; the system side keeps recording and the transcript has it. Repeat with System Audio Recording off: no tap is created after the wake or the restart, and no tap-guard line appears.
- [ ] **NP-12 A busy Save of a LAN endpoint.**
  - Do: during a recording, set the summary endpoint to `http://192.168.x.y:1234` and Save; Stop.
  - PASS: the caption says the check waits for the next launch; no Local Network prompt at Stop, in the rename dialog or at the summary run. Quit and relaunch: the prompt (if any) appears at launch while idle.

Helper changes to watch in these runs (`log stream --predicate 'subsystem == "eu.fmasi.parley" && category == "audio"'`): "Capture started — mic NOT opened" or "system source NOT opened", "Capture: <track> not opened — <permission> <status>", and no `MicCaptureSession` / "System tap" / SCStream lines for the side left out, before or after a sleep and wake.

## P1 — tap healing## P1 — tap healing

- [ ] **D-10 Incident B, reproduced for real (M-C).**
  - Do: mic = AirPods (HFP), default output = AirPods, clock anchor = built-in speaker, Safari playing to the AirPods. Record, and wait 15 s past the mic start. In a second Terminal, watch `log stream --process audio-capture-helper-xpc | grep -E 'PauseIO|ResumeIO'`. Try 3 times. Control run: a wired mic.
  - PASS: if callbacks stop (a `PauseIO` with no `ResumeIO`), then `tapRecoveryRung` events come in order and frames are back within 10 s (a system `firstFrames` after the rung), with no alarm left up. If callbacks never stop in 3 tries, write "not reproduced".
  - Record for X3: which `rung` and `token` restored callbacks, how long each rung took, and whether any `recoveryStuck` appeared (a rung that did not return in 5 s means `AudioDeviceStop` blocked).
  - If `recoveryStuck` appears: ALSO Stop, then start a second recording WITHOUT relaunching the helper, and check its remote side is captured — `sweepOrphanedAggregates` on an abandoned stop's aggregate is unverified (final review, helper M6).
  - Capture: `diag`, the PauseIO/ResumeIO lines.

- [ ] **D-11 Aggregate listeners (M-E), during D-10.**
  - PASS: `diag` shows `aggregateIOStopped` with `selector` `goin`, `stpd` or `diff`. Write down which ones fired, and whether each fired before the heartbeat verdict.

- [ ] **D-12 `tap_auto_start` A/B (M-B), on the M1 Air.**
  - Do: for each setting (Quit, `cfg tap_auto_start false` or `cfg tap_auto_start true`, reopen):
    1. Start `sudo powermetrics --samplers cpu_power,tasks -i 10000 -n 60 > ~/Desktop/parley-x1/D-12/<setting>.txt` (10 min).
    2. While it runs, make two recordings:
       - A: 3 min with nothing playing;
       - B: 30 s of playback, then 120 s idle.
    3. Run `pmset -g assertions` before the first recording and after each Stop.
    4. Listen to the speakers for clicks or relay noise.
    5. Repeat B once with the HDMI display (the LG) as the output and the display asleep (`pmset displaysleepnow`).
  - Measure: callbacks per second = `remote_coverage.heartbeat_callbacks ÷` the recording's length in seconds. Expect ~0 in A under `true`, and ~94 under `false`. For B under `true`, it shows whether callbacks continued after the playback stopped. CPU = the average of the 3rd column ("CPU ms/s") for `audio-capture-helper-xpc` and `coreaudiod`.
  - PASS for `false`: continuous callbacks (≥ 90/s in A and B), CPU (helper + coreaudiod) no more than 10 ms/s above `true`, no audible artefact, and no leftover coreaudiod assertion after Stop.
  - Capture: the powermetrics files, the four `meta` outputs, and the assertions before and after.

- [ ] **D-13 A coreaudiod restart (M-D).**
  - Do: test recording only. Loop `afplay`, Record, and after 30 s run `sudo killall coreaudiod`. Stop after 1 min.
  - PASS: `serviceRestarted`, then `tapRecoveryRung rebuildTap`. Remote frames are back ≤ 10 s after the kill (a system `firstFrames`). The mic is back (your voice after the restart is in the left channel). There is no alarm, or an alarm that clears by itself once frames return.
  - Record for X3: whether `srst` reached the helper (`serviceRestarted` present), and the gap until frames returned.

- [ ] **D-14 The insurance rebuild's dead window, during a muted remote (M-G).**
  - Do: this is done inside N-01 and N-02 (a remote muted ≥ 60 s under both `tap_auto_start` settings). The remote must be muted FROM THE START: once it has been heard, no insurance rebuild runs (G-01).
  - PASS: `remote_coverage.rebuilds ≤ 1`. If the log shows "System tap: rebuilding for the System Audio Recording permission (insurance)", the next system `firstFrames` in `diag` comes < 1 s after that rebuild's `tapRecoveryRung`. 1–3 s: note it. > 3 s, or no `firstFrames` at all followed by `neverDelivered` and more rungs: FAIL, and see X3 M-G.

- [ ] **D-15 First-frame latency (M-J).**
  - Do: for each `tap_auto_start` setting, 10 recordings started with audio ALREADY playing. Under `true` the tap waits for audio by design.
  - Measure:
    - start latency = the log time of "System audio (tap): normalized" (the rate prints as <private> in `log stream`; match the prefix, not "48000Hz") minus "Capture started — mic AVCaptureSession + system source …; awaiting frames";
    - rebuild latency = in the `diag` of D-04, D-10, D-13, D-14 and D-16, each `tapRecoveryRung` or `restartInPlace` to the next system `firstFrames`.

    Take the p99 (with 10 samples, the maximum) per setting. X3 sets the 5 s / 3 s thresholds from it.

- [ ] **D-16 An AirPods HFP switch mid-call.**
  - Do: output = AirPods playing a call or video (A2DP), mic = built-in. Record 1 min, then Change Microphone → AirPods (this forces HFP, the Incident-B trigger). Keep playing for 2 min, then Stop.
  - PASS: the remote audio continues, or it heals: a `tapRecoveryRung` then a system `firstFrames` within 10 s. No alarm stays up while audio is flowing. `rch` has audio across the switch (gap ≤ 10 s). The remote pitch is correct by ear (the chipmunk check). Never neither: if audio did not come back, the row "The other side may not be recorded" is up.

- [ ] **D-17 An HDMI display sleep with the LG as the output (M-H).**
  - Do: default output = the LG over HDMI, playing audio. Record 1 min, then `pmset displaysleepnow`, wait 2 min, and wake the display. Record 1 more minute, then Stop.
  - PASS: the right channel has audio after the wake (or it moved to another output and was recorded there). Any stall healed ≤ 10 s after the wake, or an alarm stayed up. There is no silent stretch without an alarm after the display woke.
  - Record for X3: whether the IOProc stalled while the display slept, and whether `goin` or `agrp` fired (the registered listeners are goin, stpd, diff, agrp).

## P2 — honest record

- [ ] **D-20 Coverage on a real call.**
  - Do: a 2-chunk real call.
  - PASS: `meta` shows `capture.remote.status` `healthy`, `expected_seconds ≈ delivered_seconds` on both sides, `processing_issue_count` 0 (informational entries such as `echo_flagged` or `duplicates_flagged` in `processing_issues` are fine), and `dual_stream: true`. The completion notice is "Transcription Complete" (on headphones; with the call on the loudspeakers it can read "Transcription Complete — echo marked", see N-01 under "Echo notice"). There is no alarm at the chunk boundary.

- [ ] **D-20b A listen-only call is not a diarization failure (pre-PR review).**
  - Do: a 2-chunk recording with the other side talking (a call, or a video playing) while you say nothing at all.
  - PASS: the completion notice is "Transcription Complete", never "N chunks had processing problems". `meta` shows `processing_issue_count` 0 and no `diarization_failed` in `processing_issues`. `grep '"diarization"' <id>.json` reads `true`. The remote speakers are labelled as usual.

- [ ] **D-20d A short last chunk with a few words is not a diarization failure (#302).**
  - Do: set `chunk_duration_minutes` to 10 (the minimum). Record a call for about 10 min 30 s, so the second chunk is about 30 s long; in those last 30 s the other side says one short sentence and nothing else.
  - PASS: the completion notice is "Transcription Complete", never "1 chunk had processing problems". `meta` shows `processing_problem_chunks` 0, no `diarization_failed`, and, if the diarizer found too little speech, a `diarization_too_little_speech` entry for the last chunk. `grep '"diarization"' <id>.json` reads `true`. The last chunk's remote line reads `Remote Unknown` (or a real speaker if the diarizer managed one); earlier chunks are labelled as usual.

- [ ] **D-20c A listen-only recording transcribes from the command line (#264).**
  - Do: `Parley transcribe -i <listen-only>.m4a --split --output-dir <a scratch folder>` on the merged archive of a listen-only recording (D-20b's will do).
  - PASS: it ends with "Output saved to: …", never a "no speech detected" error. The transcript has the remote speakers labelled as usual and no local lines.

- [ ] **D-21 A mic-empty chunk (opportunistic).**
  - A chunk whose mic delivered nothing while the remote played. Unplugging a USB mic does NOT produce it: Parley follows the next mic (log "Mic input removed — … following to …"). Run this only if it happens naturally, or with a mic that stops delivering while staying selected.
  - PASS: that chunk archives system-only. The merged `.m4a` keeps the remote on the RIGHT, with the LEFT silent for that stretch. No WAV is left behind unless `preserve_source_wav` is on.

- [ ] **D-22 Re-detect keeps the timeline.**
  - Do: make a 2-chunk recording where chunk 1 has remote audio and chunk 2 has NOTHING playing (quit the browser and players; under `tap_auto_start` `true` the system track stays empty → a mic-only chunk, #183). Note 3 segment start times on the remote channel. Open the rename dialog and re-detect the remote channel.
  - PASS: the speaker turns land at the same timestamps as before (±0.5 s), and `<id>.json.bak` exists next to the transcript.

- [ ] **D-23 The summary is honest.**
  - Do: make a stamped COPY of a transcript whose remote side was never captured (the 09-24 incident's), never the original. Set `SRC` to that transcript's `.json`:
    ```zsh
    SRC=<recordings>/<date>/<id>.json
    mkdir -p ~/Desktop/parley-x1/D-23 && python3 -c 'import json,sys;j=json.load(open(sys.argv[1]));j["metadata"].setdefault("capture",{})["remote"]={"status":"neverDelivered","expected_seconds":2736.0,"delivered_seconds":0.0};json.dump(j,open(sys.argv[2],"w"),ensure_ascii=False,indent=1)' "$SRC" ~/Desktop/parley-x1/D-23/stamped.json
    /Applications/Parley.app/Contents/MacOS/Parley summarize -i ~/Desktop/parley-x1/D-23/stamped.json
    ```
  - PASS: `stamped-summary.md` opens with a banner containing "Remote audio: not captured (0 s delivered of 2736 s expected)", and its Summary section says the other side was not captured. It does not describe the call as a meeting between two parties ("A and B met to discuss…") as if both sides were there.

- [ ] **D-24 The engine preflight.**
  - Do: Settings → Engine → "Apple Speech — not yet usable (#223)" → Save.
  - PASS: "Not saved — this engine cannot transcribe on this Mac: …", and the engine stays FluidAudio after reopening Settings.

- [ ] **D-24a A failed engine is never "Transcription Complete" (#223).**
  - Do: quit Parley, back up `~/Library/Application Support/Parley/config.json`, set its `"engine"` to `"speech_analyzer"` (the setting an install from before 0.9.0 can still carry; Settings refuses it), relaunch, record 30 s of speech, Stop. Then put the backup back and relaunch.
  - PASS: the notice reads "Transcription failed — speech recognition did not work", its body "<id>.json — speech recognition failed on N chunks, so nothing was transcribed; the audio is kept. Check the transcription engine in Settings". `meta` shows `asr_failed` on both tracks of every chunk, and the chunk's WAVs are still beside its `.m4a`.
  - FAIL: "Transcription Complete — no speech was transcribed".

- [ ] **D-24b Save downloads a model that is not there (pre-PR review).**
  - Do: with Parley running and idle, move the speech model aside: `mv ~/Library/Application\ Support/FluidAudio/Models/parakeet-tdt-0.6b-v3 ~/Desktop/parakeet-aside`. Settings → Transcription: under the engine, "Model will download ~500 MB when you save". Save.
  - PASS: "Saved", a progress bar runs under the engine, then "Model downloaded". Then delete `~/Desktop/parakeet-aside`.
  - FAIL: "Not saved — this engine cannot transcribe on this Mac: …", and no download starts.

- [ ] **D-25 The audio merge: passthrough without a gap, re-encode with one (R4).**
  - Do (a): a 2-chunk recording with no sleep. Do (b): D-33's recording (a 2-min sleep gap).
  - PASS (a): `merged_audio.gaps_inserted_seconds` is 0. `dur <id>.m4a` ≈ the sum of the chunk durations (±1 s). There is no audible gap at the chunk boundary. Write down whether the log said "AudioConcatenator: passthrough export succeeded" (`merged_audio.passthrough: true`) or fell back to the re-encode. Passthrough was never exercised in tests (it fails in the test runner), so this is its first real run.
  - PASS (b): the log says "AudioConcatenator: re-encoding with AAC (silence inserted)". `merged_audio.passthrough` is `false`, and `gaps_inserted_seconds` ≈ the sleep (±2 s). `dur` ≈ the chunks plus the gap. For a segment after the gap, seek the `.m4a` to its `start` in the JSON: you hear those words (within ~1 s).
  - FAIL: passthrough was used for a merge with a gap.

- [ ] **D-26 Same-day sessions stay separate across a crash (R5 / C-I3).**
  - Do: record A (2 min) and Stop. Run `md5 <A>.json`. Record B, talk for 1 min, `kill -SEGV $(pgrep -x Parley)`, let it resume, talk 1 min more, and Stop.
  - PASS: B's transcript has only B's speech (before and after the crash), and none of A's segments. A's `.json` has the same md5 as before.

- [ ] **D-27 exFAT and SMB recording folders (R2 round 3).**
  - Do:
    ```zsh
    hdiutil create -size 2g -fs ExFAT -volname ParleyExFAT ~/Desktop/parley-x1/exfat.dmg && hdiutil attach ~/Desktop/parley-x1/exfat.dmg && mkdir -p /Volumes/ParleyExFAT/Recordings
    ```
    Set the recording folder to `/Volumes/ParleyExFAT/Recordings`. Make two 1-min recordings back to back, then a third with a crash-resume (D-03). Repeat on an SMB share if you have one (a NAS, not this Mac).
  - PASS: all three transcripts are written, with no "Recording to disk is in trouble" row and no session-write error in the log. The second recording's transcript does not contain the first's speech.
  - Afterwards: set the folder back, and `hdiutil detach /Volumes/ParleyExFAT`.

## P3 — lifecycle

- [ ] **D-30 App SIGKILL: the helper seals, and does it survive? (M-L1)**
  - Do: Record with audio. In a second Terminal: `pgrep -fl audio-capture-helper-xpc`, then `kill -9 $(pgrep -x Parley); for i in $(seq 10); do date +%T; pgrep -fl audio-capture-helper-xpc; sleep 1; done`.
  - PASS: the helper logs "Capture finalized after client disconnect" within ~3 s of the kill, and the orphan WAV is sealed (`dur` reads a duration from it before the relaunch picks it up). The relaunch resumes as in D-03.
  - Record for X3: how long the OLD helper pid stayed alive after the kill. If it survived, X3 files the helper-grace follow-up.
  - (The plan's throwaway bundle is only needed if the helper survives and you want to see whether an un-finalized helper keeps capturing.)

- D-31 "LaunchAgent after a crash (M-L2)" is covered by D-02b and D-03. Write D-03's relaunch delay into X3 M-L2.

- [ ] **D-32 The restart cap: no crash loop (M-L3).**
  - Do: Record with audio. `pkill -9 -f audio-capture-helper-xpc`. Wait for "Recording Resumed", then kill it again within 60 s. Wait for "Recording Resumed", then kill it a third time.
  - PASS: two restarts, then the recording ends with "Recording Failed" (or "Recording STOPPED"), and a message naming what was written. There is never a 4th restart, and a transcript of the audio before it exists.
  - Control: 3 kills each ≥ 70 s apart (60 s of confirmed frames resets the count). The recording survives all 3.
  - (The gotcha #52 `CRASH_TEST` first-sample crash needs a temporary DEBUG patch. Skip it unless you build one.)

- [ ] **D-33 Sleep 2 min mid-call (M-L4).**
  - Do: Record with audio. Apple menu → Sleep (or close the lid with no external display). Wake after 2 min, play 1 more minute, and Stop.
  - PASS:
    - log: "System going to sleep while recording" and "System sleep (…): liveness paused", then at the wake "System woke while recording (~120 s asleep)" and ONE "Resuming after sleep (…)" line, with the reason `wake` or `implicit wake: a full-wake power-on` (the log prints the reason text, e.g. "Resuming after sleep (implicit wake: a full-wake power-on): …");
    - no line containing "implicit wake" (any case) within 5 s after "System sleep (IOKit): liveness paused";
    - a new chunk starts at the wake, frames resume, and "Resumed" appears only after frames;
    - `capture.gaps` has a `sleep` entry ≈ 120 s;
    - no alarm.
  - Keep this recording for D-25 (b).

- [ ] **D-34 A full disk (M-L5), on a disk image.**
  - Do:
    ```zsh
    hdiutil create -size 2g -fs APFS -volname ParleyFull ~/Desktop/parley-x1/full.dmg && hdiutil attach ~/Desktop/parley-x1/full.dmg && mkdir -p /Volumes/ParleyFull/Recordings
    ```
    Set the recording folder to it, with `chunk_duration_minutes` 10. Record with audio. After 1 min, `mkfile 1400m /Volumes/ParleyFull/fill`. Keep recording past the next rotation, and until writes fail. Then `rm /Volumes/ParleyFull/fill`, record past one more rotation, and Stop.
  - PASS: the row "Recording to disk is in trouble" (`diskLow`) appears at the first rotation after the fill, then `diskWriteFailure` when writes fail. After the `rm`, `diskLow` clears only at a rotation with ≥ 2 chunks free. After Stop, the end message says what is actually on disk (not "preserved"). Recording never stops silently.
  - Afterwards: set the folder back, then `hdiutil detach /Volumes/ParleyFull`.

- [ ] **D-35 A reboot mid-recording.**
  - Do: Record with audio for 1 min, then `sudo reboot`. Log in again.
  - PASS: Parley starts by itself, the salvage runs, and an alert says "Recording STOPPED at HH:MM:SS — your Mac restarted during the recording. Parley recovered … to <id>.json". The recovery file (`~/Library/Application Support/Parley/recording.json`) is gone only after that. The transcript has the minute before the reboot.

- [ ] **D-36 A crash during finalize.**
  - Do: Stop a 5-min recording, and while "Transcribing…" shows, `kill -SEGV $(pgrep -x Parley)`.
  - PASS: on relaunch, the salvage runs and says "Recording STOPPED at …" with what it recovered. It must NOT start recording again (the recovery file was marked `stopping`).

- [ ] **D-37 Quit while recording.**
  - Do: while recording, menu → Quit. Then Cmd-Q with the Settings window focused.
  - PASS: both show "Stop the recording and quit?". **Cancel** keeps recording. **Stop and Quit** stops first: the transcript appears, and Parley quits within ~30 s. After it, the LaunchAgent plist is gone (D-02a).

- [ ] **D-38 Log out while recording.**
  - Do: Record with audio for 1 min. Apple menu → Log Out → confirm. Log in again.
  - PASS: the logout completes without a "Parley … prevented logout" or "Log out has timed out" dialog. After login, Parley starts by itself and salvages. Its alert describes a quit or logout, never "Parley crashed", and names the transcript, which has the minute before the logout. The recording is not resumed.

- [ ] **D-39 Restart (Apple menu) while recording.**
  - Do: as D-38, with Apple menu → Restart.
  - PASS: as D-38. A graceful restart delivers the quit event, unlike `sudo reboot` in D-35.

- [ ] **D-40 Activity Monitor Quit and `osascript` quit while recording.**
  - Do: Record for 1 min, then Activity Monitor → Parley → Quit (not Force Quit). Reopen Parley. Repeat with `osascript -e 'quit app "Parley"'`.
  - PASS: Parley exits within ~5 s without a dialog, and launchd does not relaunch it (a clean exit). When you reopen it, the salvage alert is worded as a quit, and the transcript has the minute. No resume.

- [ ] **D-41 A Sparkle update relaunch while recording.**
  - Do: `bash scripts/sparkle-dryrun.sh`. It builds this tree as OLD and NEW, and CLOBBERS `/Applications/Parley.app`. Follow its printed steps: open OLD, start a recording, then Check for Updates → Install and Relaunch. Afterwards, `bash scripts/sparkle-dryrun.sh --stop` and reinstall with `python3 scripts/dev.py`.
  - PASS: OLD stops within ~5 s. NEW launches, and salvages with a quit-worded alert and a transcript of the minute. No resume. D-02b's hand-over happens once NEW is idle.

- [ ] **D-42 A logout with a hung helper stop.**
  - Do: Record, `pkill -STOP -f audio-capture-helper-xpc`, and log out.
  - PASS: no "Log out has timed out" dialog; Parley lets go within ~5 s even though the helper can't answer. After login, the salvage runs. It may say the last seconds could not be recovered, but it must not say "no recorded audio" when the first minute is on disk.

- [ ] **D-43 A cancelled logout.**
  - Do (a), cancelled BEFORE Parley's quit event: Record, Apple menu → Log Out → **Cancel** in the confirmation dialog.
  - PASS (a): the recording continues (the timer runs, no alert). More than 60 s later, menu → Quit shows the normal "Stop the recording and quit?" confirmation: it is treated as your own Quit, not a logout.
  - Do (b), cancelled AFTER it: open TextEdit with an unsaved document, Record, Log Out → confirm, then **Cancel** in TextEdit's save dialog.
  - PASS (b): Parley has already stopped and quit. It did not keep a half-stopped recording. Reopen it: the salvage alert is worded as a quit, and the transcript has the audio up to the logout.

- [ ] **D-44 An overnight lid-closed recording vs DarkWake.**
  - Do: on the M1 Air if possible (this also gives X3 M-P2). Use power, Power Nap on, the built-in mic, and no external display. Start `log stream …` into a file (Setup 3), Record, and close the lid for the night (under 12 h). In the morning, open the lid, wait 1 min, Stop, and let it finish. Then:
    ```zsh
    pmset -g log | awk '$4=="Sleep" || $4=="DarkWake" || ($4=="Wake" && $5!="Requests")' > ~/Desktop/parley-x1/D-44/pmset.txt
    grep -i -E 'System sleep|Power-on while paused|Resuming after sleep|implicit wake|going to sleep|woke while recording|No wake arrived|AudioConcatenator' ~/Desktop/parley-x1/stream.log > ~/Desktop/parley-x1/D-44/parley.txt
    ```
  - PASS:
    - no line containing "implicit wake" (any case) within 5 s after any "System sleep (IOKit): liveness paused";
    - at each `DarkWake` line in `pmset.txt`, the helper logs nothing, or "Power-on while paused for sleep (DarkWake) — pause kept", never a "Resuming after sleep (…)";
    - "Implicit wake — the bound expired — resuming liveness" happens at most once, and only after a DarkWake longer than 5 min;
    - every "Resuming after sleep (…)" matches a `Wake` line in `pmset.txt` (a real full wake, including "DarkWake to FullWake"). If one of those came overnight with the lid closed, the transcript and the alarm rows show what happened then; note it;
    - the app's "No wake arrived … waking implicitly" does not fire during the night. If it did, the morning wake still records the rest of the night;
    - `capture.gaps` has `sleep` entries covering lid-close → lid-open (±60 s);
    - no alarm or notification during the night or at the wake;
    - the transcript has the evening and morning speech.
  - Record for X3: the time from "AudioConcatenator: re-encoding with AAC (silence inserted)" to "AudioConcatenator: re-encode succeeded", the gap length, and the Mac (M-P2).

- [ ] **D-45a Recording folder gone: the start is refused.**
  - Setup for D-45:
    ```zsh
    hdiutil create -size 2g -fs APFS -volname ParleyX ~/Desktop/parley-x1/px.dmg && hdiutil attach ~/Desktop/parley-x1/px.dmg && mkdir -p /Volumes/ParleyX/Recordings
    ```
    Set the recording folder to `/Volumes/ParleyX/Recordings`.
  - Do: `hdiutil detach /Volumes/ParleyX`, then press Record.
  - PASS: refused at once with "The recording folder isn’t reachable — is its drive connected?" (the folder's abbreviated path follows in parens). The refusal is visible in the menu, even with notifications off. No capture starts.

- [ ] **D-45b A ghost mount point is still "gone".**
  - Do: with the image detached, `sudo mkdir -p /Volumes/ParleyX/Recordings` (a leftover folder, not a volume). Record. Then `sudo rmdir /Volumes/ParleyX/Recordings /Volumes/ParleyX`.
  - PASS: refused as in D-45a. Nothing is written onto the boot disk under `/Volumes`.

- [ ] **D-45c A dangling symlink, and a read-only volume.**
  - Do: `ln -s /Volumes/ParleyX/Recordings ~/ParleyLink`, set the folder to `~/ParleyLink`, and with the image detached, Record. Then `hdiutil attach -readonly ~/Desktop/parley-x1/px.dmg` and Record again. Clean up with `hdiutil detach /Volumes/ParleyX; rm ~/ParleyLink`.
  - PASS: the symlink case is refused naming the folder, as in D-45a. The read-only case is refused with "Parley can’t write to the recording folder — check its permissions".

- [ ] **D-45d Unplugged mid-recording, a crash, then the drive returns.**
  - Do:
    1. Attach the image read-write, with the folder = `/Volumes/ParleyX/Recordings`. Record with audio for 1 min.
    2. `hdiutil detach -force /Volumes/ParleyX`. Wait 20 s.
    3. `kill -SEGV $(pgrep -x Parley)`. After the relaunch, `sudo mkdir -p /Volumes/ParleyX` (ghost) and wait 30 s.
    4. `sudo rmdir /Volumes/ParleyX` and `hdiutil attach ~/Desktop/parley-x1/px.dmg`.
  - PASS:
    - after the detach, the row "Recording to disk is in trouble" appears, and the timer keeps running;
    - after the relaunch, the row "Recording folder unavailable" appears, and the recovery file stays in `~/Library/Application Support/Parley/`. There is no "no recorded audio" message, including with the ghost folder;
    - within ~10 s of the attach (the mount event, not a poll), the salvage runs: an alert names what was recovered, the row clears, and the transcript has the first minute.
  - Repeat with an exFAT image (`-fs ExFAT`), and with an SMB share ejected in Finder if you have one.
  - Optional: two sessions waiting at once (two images, each detached mid-recording then crashed). On re-attach, PASS: ONE row "2 earlier recordings were recovered: …", and the rename panels open one at a time.

- [ ] **D-46 Switching to a mic that is not responding (#194).**
  - Do: in clamshell mode, record on an external mic. Open Change Microphone. The built-in mic reads **Not responding** within ~2 s. Switch to it anyway.
  - PASS: no endless "Switching…". Within ~10 s, either the switch fails with a message and the old mic keeps recording, or it switches and "Your microphone isn’t being recorded" appears within ~15 s. The app stays responsive throughout (never neither).

## No false alarms — the owner's scenarios (spec §9)

Each runs ≥ 5 min (10 min where stated) and PASSES only with **no** alarm row, window or
notification. The "muted" cells are also M-A census cells: fill the matrix row below from the same recording.

- [ ] **N-01 Meet in a browser, headphones, the remote muted 10 min.** Run it twice: `tap_auto_start` `true` and `false`. This is M-G, and the owner's #1 case. PASS: no alarm, `remote_coverage.rebuilds ≤ 1`, and D-14's dead-window condition.
- [ ] **N-02 The Zoom app, headphones, the remote muted 10 min.** As N-01, under both settings.
- [ ] **N-03 A per-app output device (M-F).** Zoom → Speakers while the default output is AirPods, with the remote talking. PASS: no alarm, the right channel has the Zoom audio, and `remote_coverage.expected_seconds` ≈ the call length (the gate opened for Zoom, even though the default device was idle).
- [ ] **N-04 You stay silent 10 min** (muted in the call app, just listening). PASS: no mic alarm.
- [ ] **N-05 Screen sharing 5 min** with one side talking. PASS: no alarm.
- [ ] **N-06 Recording started 5 min before joining** (gotcha #66). PASS: no alarm while waiting. After joining, the remote is captured.
- [ ] **N-07 AirPods connect mid-call** (a route change). PASS: no alarm row. The pitch is checked in the Regression section's rate-integrity items.
- [ ] **N-08 Stop 5 min after hanging up.** PASS: the completion notice is "Transcription Complete", not "Transcription Complete — capture anomalies" (`CaptureQualityNotice.swift`; the frame check counts only expected time).
- [ ] **N-09 Nothing playing for 60 s,** with the permission on. PASS: no repair window, and `capture.remote.status` is `idle` (the summary says nothing was playing, not a fault).
- [ ] **N-10 True alarms still fire.** Close the lid on the built-in mic in clamshell mode (or use a USB mic's hardware mute) during a recording. PASS: the row "Your microphone isn’t being recorded" appears within ~15 s (12 s of exact-zero samples plus presentation). Its message is the static "The microphone has delivered Ns of pure digital silence — it may be hardware-muted (e.g. the lid is closed on the built-in mic)." — it does NOT name the actual mic device, even for the USB-mute case; that clause is only an example.
- [ ] **N-10b The follow skips the lid-closed built-in mic** (#315, device check D-4). Lid closed, external display, a USB webcam mic plugged in. Choose the webcam once for a short recording (so it is remembered), stop. Start a new recording on Bluetooth headphones (AirPods), speak, then take the headphones away (case closed). PASS: within ~1 s the mic is on the webcam (menu label), your voice is in the recording after the switch, no "isn’t being recorded" row; `.diag.jsonl` has `streamStopError {reason: input device removed, to: <webcam id>, lid: closed}` then `restartInPlace {device: <webcam id>}`. Then unplug the webcam too, start on the headphones and take them away: PASS: the row appears AT ONCE (not ~15 s later) and names the lid; open the lid and speak — the row clears on the first real audio.
- [ ] **N-11 Grant System Audio Recording while nothing is playing** (final review, helper HF-1). Start a recording with no call and nothing playing, with the permission denied (`tccutil reset AudioCapture eu.fmasi.parley`, **Don't Allow**); then grant it in System Settings → Privacy & Security → Screen & System Audio Recording → System Audio Recording Only. PASS: no new row and no notification while nothing plays. Join the call: the remote is captured. If the tap is dead, ONE tap rung, then `remoteNotDelivering` within ~10 s of audio starting. (D-07 grants with audio playing and cannot see this.)

## Measurement runs (they feed X3; the decisions are in the measurements file)

**M-A census.** For the census, Quit, `cfg preserve_source_wav true`, and reopen. That keeps the system
WAVs; delete them afterwards, since they are not quota-managed. Per cell:
1. The remote talks for 1 min.
2. Note the menu timer when it mutes (Tm).
3. Wait 5 min, or 10 for N-01 and N-02.
4. It unmutes, counts "one, two, three" at once, and you note the timer (Tu).
5. Talk for 1 min, then Stop.

Fill the columns:
- **gate open while muted?**: yes if `remote_coverage.expected_seconds` ≈ the recording length; no if it is ≈ the length minus the muted time;
- **callbacks/s**: `heartbeat_callbacks ÷ expected_seconds`;
- **exact-zero s while muted**: the sum of the `silence_end − silence_start` lines from `zeros <system WAV> 0 <Tm in s> <muted s>`;
- **first audio after unmute**: the first `silence_end` of `zeros <system WAV> 0 <Tu in s> 20`;
- **after unmute**: any `neverDelivered` or `tapRecoveryRung` in `diag` after Tu;
- **rebuilds**, and **alarm?**.

The system WAV is `<id>.wav` or `<id>-N.wav`, not `_mic.wav`. The per-second `piro` and `outDevs`
columns in the plan need a helper debug line that does not exist; the columns above are the substitute
(see X3 M-A). PASS per cell: no alarm, and `rebuilds ≤ 1`.

- [ ] Meet in Chrome — AirPods, wired headphones
- [ ] Meet in Safari — AirPods, wired headphones
- [ ] Zoom app — AirPods, wired headphones
- [ ] Teams — AirPods, wired headphones
- [ ] FaceTime — AirPods, wired headphones
- [ ] iPhone relay (a cellular call answered on the Mac) — AirPods, wired headphones

| App | Route | tap_auto_start | Gate open while muted? | Callbacks/s | Exact-zero s / muted s | First audio after unmute (s) | neverDelivered or rung after unmute? | Rebuilds | Alarm? |
|---|---|---|---|---|---|---|---|---|---|
| | | | | | | | | | |

- [ ] **M-IO Does recording stall the IO callback, and is the periodic `fsync` why? (#247)**
  - Why: `coreaudiod` reported the capture helper's IO callback at 56.5 ms against an 11.35 ms budget, with ~0.5 ms of CPU in that cycle: it was waiting. The tap's callback runs on the helper's shared audio queue, with the mic, the WAV writes and an `fsync` every 0.5 s per writer. This run measures where the time goes. **Nothing here has been measured on a device yet**: the instrument itself is under test too (see Sanity).
  - Setup: a Bluetooth headset (AirPods) as output AND microphone; a call in a browser (Meet in Safari or Chrome) with a second device as the other side, playing continuous speech; Capture Method = Core Audio Tap. Every run is 10 min on the same call and headset. **Build:** measure the release build, which is what ships: `python3 scripts/dev.py` installs one (since #271) and prints "RELEASE build installed". Never `--debug-build` here: a debug build's callback path is slower and allocates where the release build does not (gotcha #84), so its numbers are not the shipped app's. Use one build for all nine runs and write down which (`captureStart` in a `.diag.jsonl` says: `"build"`).
  - Do: three runs of each condition, interleaved A B C A B C A B C (so a drift in the room or the link does not line up with one condition). Before each run: `T0=$(date '+%Y-%m-%d %H:%M:%S')`.
    - **A, not recording:** Parley open and idle, the call running.
    - **B, recording:** Quit, `cfg debug_skip_wav_sync null`, open Parley, Record 10 min, Stop.
    - **C, recording with the sync skipped:** Quit, `cfg debug_skip_wav_sync true`, open Parley, Record 10 min, Stop. The log must show "DIAGNOSTIC: debug_skip_wav_sync is on".
  - Measure after each run:
    1. `ovl "$T0"`: all overloads, those reported for the capture helper, and their causes (`ClientHALIODurationExceededBudget` is the one from #247).
    2. B and C: `iocyc "$T0"` gives two lines, `IO cycles (system): cycles=… overruns=… (over 11.350 ms) | queue_wait n=… p50=… p99=… max=… | convert … | write … | sync … | check … | total … (ms)` and the same for `(mic)` without `queue_wait`. A stage that never ran is absent. `check` is what the callback does after the write (the monitors and the exact-zero scan; on the system line that is the permission guard's pass), and `total` runs to the callback's very end on both lines.
    3. B and C: `diag <id>.diag.jsonl | grep ioOverrun`, when the file exists (it does once a callback went over 11.35 ms): each line is one callback, with `track`, `total_ms` and its stages.
    4. By ear: every dropout of the call in the headset, with the menu timer's time.
  - Sanity (the instrument, on the first B run, before trusting anything):
    - system `queue_wait` p50 is well under 1 ms and its `n` ≈ `cycles`. If it reads about one buffer (≈ 10 ms) on every cycle, or `queue_wait` is absent from the system line or its `n` is far below `cycles`, the cycle-start timestamp (`inNow`) is not what the code assumes: stop and report it, the totals mean nothing.
    - `sync n` on each track ≈ 2 × the recording's seconds (one `fsync` per 0.5 s); in C there is no `sync` at all on either line.
    - system `cycles` ≈ `remote_coverage.heartbeat_callbacks` from `meta`.
    - `check n` ≈ `cycles` on both lines, and `total` max ≥ every other stage's max on its line.
    - The instrument sees what `coreaudiod` sees: a run where `ovl` reports `ClientHALIODurationExceededBudget` for the capture helper must have system `overruns` ≥ 1 (the threshold is the 11.35 ms budget `coreaudiod` reported in #247 — if `ovl` shows a different budget on this Mac, note it — and the system total runs from the HAL's cycle start to the block's return). An overload of that cause next to `overruns=0` means time is spent where the instrument does not look: stop and report it.
    - `quality_anomaly_count` in `meta` stays 0 on an otherwise clean call even when `diag` lists `ioOverrun` events (they count in `anomaly_count` only), and the completion notice stays "Transcription Complete".
  - Read it:
    - **The `fsync` is the stall** if, in B, the system `ioOverrun` events are mostly `queue_wait_ms`, the mic's `sync` p99 or max is in the same range (≥ 11.35 ms), and in C the system `overruns` and the helper's overloads from `ovl` drop clearly in all three runs.
    - **Recording contributes to the dropouts** if B has more dropouts and more overloads than A in all three pairs. If A drops out as often as B, recording is not the cause.
    - **C ≈ B:** the `fsync` is not it. The `ioOverrun` events say which stage is: `pad_ms` (a rebuild's silence), `write_ms`, `convert_ms`, `check_ms` (the monitors after the write: on the system track the permission guard's pass), or a `queue_wait_ms` with no slow mic stage near it (something else on the queue: a rotation's finalize, the tap-guard tick).
  - Record (nine rows; it feeds #248): run · build · `ovl` all / helper / `ClientHALIODurationExceededBudget` · system `overruns` · system `queue_wait` p50 / p99 / max · system `total` p99 / max · system `check` p99 / max · mic `sync` p50 / p99 / max · mic `total` max · dropouts heard.
  - Cleanup (required): Quit, `cfg debug_skip_wav_sync null`, open Parley.

- [ ] **M-P1 The cost of the output probe on the M1 Air.**
  - Do: nothing playing, no call apps open, `tap_auto_start` at its default. Record. After 1 min, `sudo powermetrics --samplers tasks -i 10000 -n 60 > ~/Desktop/parley-x1/M-P1-overhaul.txt` (10 min), then Stop. If the previous release is available, repeat on it → `M-P1-baseline.txt`.
  - Measure: the average "CPU ms/s" (3rd column) of `audio-capture-helper-xpc` and `Parley`: `grep -E '^(audio-capture|Parley)' <file> | awk '{s[$1]+=$3;n[$1]++} END{for(k in s) printf "%s %.1f ms/s\n",k,s[k]/n[k]}'`. Write the numbers into X3 M-P1.

- [ ] **M-P2 A long-gap merge on the M1 Air.** It comes from D-44 run on the M1 Air: the re-encode time and the gap. X3 extrapolates it to the 12 h bound.

- [ ] **M-P3 Zero idle wakeups.**
  - Do: after a recording and its transcript, leave Parley idle 12 min. Then run `pgrep -fl audio-capture-helper-xpc` and `sudo powermetrics --samplers tasks -i 60000 -n 5 | grep -E '^(Parley|audio-capture)'`.
  - PASS: no helper process (it idle-exited). Parley's interrupt wakeups per second are at X3's M-P3 threshold or below.

---

## Regression (always — do not trim; these are standing gates, not per-feature tests)
- [ ] Start recording → stop → transcription completes
- [ ] Multi-chunk recording merges to a single `.m4a`, plays back with no gaps
- [ ] Dual-stream `.m4a` is stereo (L=mic, R=system); source WAVs deleted after archival
- [ ] Rename dialog works; play button plays correct channel per speaker
- [ ] Summary auto-generates (`-summary.md`) when an LLM endpoint is configured
- [ ] App survives quit + relaunch (LaunchAgent) — `LaunchAgentManager.uninstall()` is reachable from both MenuView and SetupRequiredPanel, so exercise Quit from each
- [ ] **Privacy:** during a recording, `log stream --predicate 'subsystem == "eu.fmasi.parley"'` shows names/paths as `<private>`
- [ ] **#86 (SCK default path):** mid-recording output switch (speakers → AirPods) while System Audio Capture is set to Screen Recording → stream restarts in place, remote audio resumes, no "unrecovered" warning in the menu bar panel.
- [ ] **#103 (Core Audio Tap path):** with Settings › Audio › Capture Method set to Core Audio Tap, record a Zoom/Teams/Meet call → remote audio lands on the system channel; stop → no orphaned aggregate device in Audio MIDI Setup. (The tap is user-selectable in Settings, so it is a standing gate, not a one-off acceptance test. Full #103 / #71 acceptance matrices live in those PRs.)

### Rate integrity (#58 — the chipmunk class)
These are the only guard on behaviour no unit test can reach: the HAL's real response to a device
changing under a live capture. A transcript that reads plausibly is NOT evidence — chipmunked audio
transcribes into fluent, wrong text. Verify by ear and by log.
- [ ] **Bluetooth connects mid-recording (the 2026-08-04 case):** start a Core Audio Tap recording on built-in speakers, then connect AirPods mid-call and keep talking (opening the mic on them is what forces A2DP→HFP). Expect: log shows `clocking capture off … reason: bluetoothVolatileRate`; remote audio at correct pitch for the WHOLE recording; if `rateDrift` appears in `.diag.jsonl` it must be paired with a remediation `restartInPlace` and correct audio afterwards.
- [ ] **Bluetooth already connected at start:** with AirPods as the default output, start a tap recording. Same expectations, plus the "System tap rates" log line must show `aggregate(delivered): 48000Hz` — not 24000.
- [ ] **Multi-Output Device:** create one in Audio MIDI Setup (built-in + AirPods), make it the default output, record. Expect a re-anchor with `reason: virtualVolatileClock`; remote pitch correct.
- [ ] **Clock anchor unplugged:** with a USB audio interface as the anchor (Bluetooth default output, no usable built-in), unplug it mid-recording. Expect `reason: clock anchor device removed` and a rebuild — NOT a system track that silently stops growing.
- [ ] **A2DP→HFP on the SCK path:** repeat the first item with Capture Method = Screen Recording. Stream restarts in place; remote pitch correct throughout.
- [ ] **Mid-recording mic switch (functional, not just UI):** switch mics during a recording; both pre- and post-switch mic audio are present, aligned, and at correct pitch.
- [ ] **Stereo mic (#59):** record with a stereo USB interface or webcam mic. Mic audio must be continuous — not choppy/stuttering, which is the signature of the half-buffer truncation.
- [ ] **Drift healed in seconds (#308):** in a tap recording on built-in speakers, make the output change rate near the end of the call (connect AirPods and open their mic, or switch the output to a 44.1 kHz device) and keep the call going ~10 s more before Stop. Expect in `.diag.jsonl`: `rateDrift` with `onset_within_seconds`, a `restartInPlace` "rate drift remediation", then a system `firstFrames` a few seconds later. The transcript's `metadata.capture.remote` reads `status: "degraded"`, `content_anomaly_count: 1`, and one `rate_drift` entry with `healed: true` and `affected_seconds` ≤ 15 at an `offset_seconds` matching the moment of the switch. The notice reads "Transcription Complete — brief capture glitch" with "remote audio briefly affected". Listen to the remote channel around that offset: at most those seconds sound wrong, the rest at correct pitch.
- [ ] **Pad-ratio backstop fires:** if any recording ends with an `excessivePadding` anomaly in `.diag.jsonl`, the completion notification must read "Transcription Complete — capture anomalies" rather than the plain title.
- [ ] **Pitch spot-check (every audio device test):** play ~30s of the system channel by ear before signing off. Reading the transcript is not a check.

## Speaker count + minority absorption (#65 / #67) — added 2026-09-03

**Absorption (#65) — should need no interaction at all**
- [ ] Record a 1:1 call where only the other side talks for a stretch. Transcript must show ONE
      remote speaker, not one real speaker plus a fragment. Check the log for
      `DiarizationCleanup: absorbed N minority cluster(s)`.
- [ ] Record a genuine 3-way call. All three must survive — absorption must NOT fire.
      (Guard: absorption only runs when one cluster holds ≥50% of the stream.)

**Speaker count control (#67) — rename dialog**
- [ ] Put a phone call on speakerphone and record it. Expect the local channel to come out as ONE
      speaker (this is the 2026-09-02 failure).
- [ ] Open the rename dialog. A "Wrong number of speakers?" section must appear with a stepper per
      channel, pre-filled with the detected count.
- [ ] Set "This side" to 2, press Re-detect. Spinner shows, then the speaker rows rebuild with two
      local speakers.
- [ ] Play a sample for each new speaker — audio must play and match the label.
- [ ] Name them, Save, reopen the transcript: names stick and segments are attributed to both.
- [ ] Re-detect on a multi-chunk (>30 min) recording: channel audio is concatenated across chunks
      and diarized once, so speaker numbering must stay consistent across the whole recording.
- [ ] Re-detect on a recording whose archive is gone (storage quota evicted it): must show a clear
      "No <channel> audio is available" error, not a spinner that never ends.

**Known gap:** a mic-only recording (phone on speakerphone, no system audio) still has no `.m4a`
and its transcript does not reference the mic WAV — #183. Re-detect will fail on those until #183
lands. Verify the error message is the readable one.

## Re-detect: binding count + name safety (#201 / #202) — added 2026-09-15

- [ ] **Re-detect is reachable on an ALREADY-NAMED transcript.** Open the rename dialog on a
      recording whose speakers you have already named (the rows read a name, not "Remote
      Speaker 1"). The "Wrong number of speakers?" section must still be there. It used to vanish
      outright, because the channel list was derived from the label prefix — so re-detect was
      unreachable on exactly the transcripts someone had already invested naming effort in.

Both found on an 82-minute one-local/one-remote call. `RenameDialog` is app-target code and cannot
be type-checked without Xcode on this machine, so **every item here is the only check these changes
get** — run them all.
- [ ] **A stated count of 1 is honoured (#201).** On a channel the diarizer split into two (the
      classic case: one remote person plus a 20-30s fragment), set that channel's stepper to **1**
      and press Re-detect. The rows must rebuild with exactly **one** speaker, the stepper must
      settle on 1, and every line of that channel must still be present in the transcript — the
      merge relabels turns, it never drops them. Log line to confirm:
      `SpeakerCountEnforcer: merged N cluster(s) to honour the stated count of 1`.
- [ ] **Count 2 and 3 still behave.** Re-detect the same channel at 2, then 3. Each must produce at
      most the stated number of speakers, and never more.
- [ ] **Re-detect asks first when the channel has names (#202, #359).** Name at least one speaker on
      a channel and Save. Reopen the rename dialog and press Re-detect on that channel. An alert
      must appear naming that side and its names, and saying a name stays only where the voice
      clearly matches, before any work starts (no spinner first).
- [ ] **Cancel changes nothing.** Dismiss that alert with Cancel: no spinner, no rewrite, the rows
      and names are exactly as they were. Reopen the transcript to confirm it is byte-for-byte
      unchanged in substance — same speakers, same names.
- [ ] **Confirming touches only that channel.** Press Re-detect again and confirm. Afterwards the
      re-detected channel's rows show `Local Speaker N` / `Remote Speaker N` labels, their fields
      holding the names kept (#359, below) or the label, and **the other channel's names are still
      there** — a name typed there and not yet saved included.
- [ ] **The old names are recoverable.** In the transcript JSON, `metadata.speaker_names_previous`
      contains the cleared name(s); the other channel's entries in `metadata.speaker_names` survive.
- [ ] **Re-nameable afterwards.** Type new names into the rebuilt rows, Save, reopen: the names
      stick and the segments are attributed to them.
- [ ] **A second re-detect keeps the history.** Name the new speakers, re-detect again, confirm:
      `speaker_names_previous` now holds the newer names and has not lost the other channel's.
- [ ] **No warning when there is nothing to lose.** On a channel with no names at all, Re-detect
      must run straight away with no alert.

## Re-detect keeps the names already typed (#359) — added 2026-11-12

Use a recording with speech you can play (a public podcast or video on the remote side, never a real
third party) where the other side came out as three speakers for two people. The rule: a new speaker
keeps a name only when most of its lines had the name, most of the name's lines went to it, and no
other new speaker took a quarter or more of them; every other name is a Suggested button.

- [ ] **RN-01 Names follow their voices.** Name all three remote rows (two of them as the same
      person, e.g. "Anna" and "Anna (2)", the third "Bob"), do NOT save, set "Other side" to 2 and
      press Re-detect. PASS: the alert lists the names and says Save writes them to the transcript;
      afterwards the two new rows' fields hold "Anna" and "Bob" on the rows whose samples are Anna's
      and Bob's voices; the Anna card says the name was kept from before; "Anna (2)" is a Suggested
      button on Anna's row; the line under "Other side" says "Names kept: Anna and Bob", lists
      "Anna (2)" as a suggestion and ends "Save to write them to the transcript."
- [ ] **RN-02 A split name is not guessed.** Re-detect a channel where one named person's lines end
      up on two new speakers (raise the count above the number of people). PASS: when the smaller
      part is a quarter or more of that name's lines, neither row keeps it and both show it as a
      Suggested button. Click one: the field takes it.
- [ ] **RN-03 The card note follows the field.** On a kept row, change the name. PASS: the "Kept …"
      note goes; type the kept name back and it returns.
- [ ] **RN-04 The other side is untouched.** Type a name on a "This side" row without saving, then
      re-detect "Other side". PASS: the typed name is still in the field afterwards.
- [ ] **RN-05 An echo voice takes no name.** On a loudspeaker recording with an echo voice on "This
      side", name your row and the echo row (Save once so the echo row is renamed), reopen,
      re-detect "This side" at 1. PASS: your name is kept on your row, the echo row's field shows its
      label (no name, no suggestion), and the echo row's old name is listed as not kept.
- [ ] **RN-06 Closing asks first.** After RN-01, take a Suggested button on one row, edit a kept
      name on another, then press Cancel, then Escape, then the window's close button. PASS: each
      asks "Close without saving the names?", naming what the re-detected side's fields hold now
      (the edited name, the suggestion taken); "Keep Editing" leaves everything as it was. With no
      re-detect in this dialog, or after Save, nothing is asked.
- [ ] **RN-06b Same name on both sides.** On a loudspeaker recording whose echo row on "This side"
      was saved as "Bob", name a remote speaker "Bob" too, then re-detect "Other side". PASS: the
      remote "Bob" is kept like any other name (it is not taken for the echo row).
- [ ] **RN-07 Saved means saved.** Save, reopen: the kept names are in the transcript. Close after a
      re-detect without saving instead: the transcript's names on that channel are gone (in
      `speaker_names_previous`), as before #359.
- [ ] **RN-08 A second re-detect keeps the unclaimed suggestions.** After RN-01, re-detect "Other
      side" again at 2 without clicking "Anna (2)". PASS: the outcome line still lists "Anna (2)" as
      not kept. A re-detect that fails or is cancelled leaves the Suggested buttons where they were.

## Who the invite lists (#408) — added 2026-12-26

Calendar access must be Full Access (System Settings → Privacy & Security → Calendars → Parley). Use a
test event in your own calendar with synthetic guests you control (your own second address, a
colleague who agreed), never a real third party's meeting. The remote audio is a public podcast or
video with two clear voices.

- [ ] **RH-01 The invite offers its count.** Event in progress, 4 guests besides you (all
      accepted or pending), recording named by it. Record ~3 min of the 2-voice podcast, stop. PASS:
      the rename dialog opens at once; "Other side" shows 2 (found) and STAYS 2 when the calendar
      answers; a line "The calendar invite lists 4 other people. Not everyone invited joins." with a
      button "Invite lists 4: use 4" appears. Click it: the stepper shows 4 and the line goes.
      Nothing re-detects on its own.
- [ ] **RH-02 Never fewer than found.** Same, but an event with 1 other guest. PASS: "Other side"
      shows the 2 voices found, no invite line.
- [ ] **RH-02b Across two meetings.** Start recording 2 min before a 30-min event ends and keep it
      going 25 min into the next one (each with other guests). PASS: the second event's guests are
      offered. A recording split evenly over two events (neither its name) offers nothing.
- [ ] **RH-03 Names offered, never filled.** In RH-01, each "Remote Speaker N" card shows "On the
      invite:" with the guests' names (a "Choose a name" menu above three); your own card shows your
      name. The cards do not jump when the names arrive (the row's space is held). PASS: no field changes until you click; a clicked name disappears from the other cards;
      a card you typed a name into shows none.
- [ ] **RH-04 Left out of the count.** Add a declined guest, a room and a guest named "Notetaker
      (test)". PASS: the count and the names leave all three out.
- [ ] **RH-05 A stated count stands.** Re-detect "Other side" at 2, close without saving, reopen the
      recording from Rename Speakers…. PASS: "Other side" starts at the count found, no invite line.
- [ ] **RH-06 No access, no change.** Set Calendars to None (or "Add Events Only"), reopen. PASS: the
      dialog is as before #408; `log show --last 5m --predicate 'subsystem == "eu.fmasi.parley"' | grep
      "Calendar"` shows "Calendar lookup (rename dialog): no calendar access (…)".
- [ ] **RH-07 The log keeps names private.** After RH-01, the same `log show` line reads
      "Calendar roster (rename dialog): … chose “<private>” — 4 other people on the invite (4 named), 0
      left out, own name known"; no guest's name appears anywhere. An imported file asks nothing (no
      such line).
- [ ] **RH-08 A broadcast offers nothing.** An event with 11 or more other guests. PASS: no invite
      line, no "On the invite:" buttons.

## Re-detect keeps the echo voice apart (#243) — added 2026-10-01

Needs the echo cluster detection above (#242). The remote audio is a public podcast or video with
clear speech, never a real third party. `echo_meta` is the helper defined under "Echo cluster
detection".

- [ ] **R-01 A count of 1 does not hand the echo voice to you.**
  - Do: output = the laptop speakers, mic = built-in (or a webcam mic). Play 5 minutes of remote
    speech and talk for about half of it. Stop. Open the rename dialog: "This side" shows two
    speakers (you, and the other side's voice through the speakers). Set "This side" to **1** and
    press Re-detect.
  - PASS: the echo voice is still a speaker of its own, not merged into you. In the JSON
    (`echo_meta`): `speaker_count_local` (stated) and `speakers_found_local` (found, #407) are 1; `echo_clusters` has a `local` entry with `verdict`
    `"echo"` and no `chunk`, and its `label` is not your label; `echo_segments` equals
    `echo_segments_flagged`; `rediarized_channels` is `["local"]`. In the TXT, none of the remote
    lines appears under your label, and the lines of the echo voice that are shown (the ones the
    remote transcript has no match for) are under the echo voice's label.
  - Log line: `Re-diarized local at 1 speakers: 1 label(s) across N segments, 1 echo cluster(s), M segment(s) flagged as echo`.
- [ ] **R-02 Nothing is lost.** Before and after R-01's Re-detect, run
      `python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(len(d["segments"]),sum(len(s["text"]) for s in d["segments"]))' <transcript.json>`
      (the `.json.bak` next to it is the "before"). Both numbers are the same.
- [ ] **R-03 Re-detecting again changes nothing.** Press Re-detect at 1 once more: the same two
      rows, the same `echo_clusters` verdict, the same `echo_segments_flagged`.
- [ ] **R-04 Repair of an already-merged transcript.** If you have a transcript re-detected to 1
      with an older build after a speaker-mode call (every line of the other side under your
      name), open it and press Re-detect at 1 again.
  - PASS: as R-01 — the other side's lines leave your label; the matched ones are marked `echo`.
- [ ] **R-05 Headphones: a count of 1 still merges.** Record with headphones, on a channel the
      diarizer split into two (you plus a short fragment), set 1, Re-detect: exactly one speaker,
      `echo_clusters` entries all `"kept"`, nothing flagged.
- [ ] **R-06 The other side is unaffected.** Re-detect "Other side" on the R-01 transcript: the
      `local` entries of `echo_clusters` and the `echo: true` segments are as they were;
      `rediarized_channels` is `["local", "remote"]`.

## Echo notice: the dialog and the completion notice (#244) — added 2026-10-01

Nothing here can be checked without a screen: the copy is unit-tested, where it appears is not.
Same setup as E-02 / R-01: output = the laptop speakers, mic = built-in (or a webcam mic), the
remote audio a public podcast or video, never a real third party. Play 5 minutes and talk for
about half of it, then Stop. `echo_meta` is the helper under "Echo cluster detection".

- [ ] **N-01 The completion notice says so.**
  - PASS: the notification's title is "Transcription Complete — echo marked" and its body reads
    `<file>.json — it looks like part of the other side's voice came through your microphone, and
    N lines are marked as echo (headphones avoid this)`. N equals `echo_segments_flagged` in
    `echo_meta`. If the recording also has a problem (capture anomalies, a side not captured,
    processing problems), the title names the problem instead and the body carries both.
- [ ] **N-02 The echo voice's card explains itself.**
  - Do: the rename dialog opens after Stop. Find the mic-side row that is not you (usually
    "Local Speaker 2"; its sample is the remote voice).
  - PASS: between the row's label and its Name field there is a grey caption: "Looks like the
    other side's voice through your loudspeakers: N of M lines (P% of its speaking time) match
    Remote Speaker 1 at the same time and are marked as echo. The other K lines stay under this
    label." It wraps over several lines and is not cut off. In `echo_meta`, the `"echo"` entries of
    that label sum to M (`segments`) and N (`matched_segments`), K = M − N, and P is
    `matched_seconds / seconds` in percent. Your own card and the remote cards have no caption.
  - If the echo voice has fewer than 5 unmarked lines it has no row at all; N-03 still applies.
- [ ] **N-03 The count is people.**
  - PASS: under "Wrong number of speakers?", the "This side" stepper reads **1 speaker** although
    two mic-side rows are listed, and under that row a grey caption reads "Set the number of
    people on this side. Re-detect looks for the echo voice on its own and keeps it apart when it
    finds it; its matched lines stay marked as echo." (#265) "Other side" has no such caption and
    shows its own row count.
- [ ] **N-04 After Re-detect.**
  - Do: leave "This side" at 1 and press Re-detect.
  - PASS: the caption under the row is replaced by the outcome, on one or two lines:
    "1 speaker found · 1 echo voice kept separate · N lines marked as echo · R lines relabeled".
    The echo voice's card is still there with its caption (the numbers can differ from N-02: the
    re-detect judged the whole channel at once), and the stepper still reads 1.
- [ ] **N-05 Reopen.** Save without naming the echo voice, reopen the dialog from the menu
      ("Rename Speakers…"): the card caption, the stepper at 1 and the caption under "This side"
      are as in N-02 / N-03 (the outcome line is gone — it describes a run, not the transcript).
- [ ] **N-06 A named echo voice is still recognised.** Type a name on the echo voice's card, Save,
      reopen: its card (now under that name) still has the caption and the stepper still reads 1.
      The caption still says "Remote Speaker 1" even if you named that speaker too: it names the
      labels the check compared.
- [ ] **N-07 Headphones: nothing.** Record 3 minutes on headphones. The completion notice is plain
      "Transcription Complete", no card has a caption, the stepper shows the row count, and there
      is no caption under "This side".

## Echo before absorption, and the count is people (#249 / #265) — added 2026-11-17

Both change how speakers are labelled, so they need a real speaker-bleed call. The voices are public
podcasts or videos, never a real third party: one plays through the Mac (the other side), and a
phone near the laptop plays a second one into the mic as a stand-in for you (or talk yourself).
`echo_meta` is the helper under "Echo cluster detection". One more, next to it: the mic-side lines
NOT marked as echo whose words repeat a concurrent line of the other side (more than half
overlapping in time, more than 70 % of the words shared), with the label they carry:

```zsh
# the other side's words left visible on the mic side, by label
leaks() { python3 - "$1" <<'PY'
import json,re,sys
d=json.load(open(sys.argv[1])); m=d["metadata"]
voices={c["label"] for c in m.get("echo_clusters",[]) if c.get("track","local")=="local" and c["verdict"]=="echo"}
words=lambda t:set(re.findall(r"\w+",t.lower()))
flag=lambda s:s.get("echo") or s.get("filtered") or s.get("duplicate")
remote=[s for s in d["segments"] if s["source"]=="remote" and not flag(s)]
count={}
for s in d["segments"]:
  if s["source"]!="local" or flag(s): continue
  for r in remote:
    ov=min(s["end"],r["end"])-max(s["start"],r["start"]); short=min(s["end"]-s["start"],r["end"]-r["start"])
    a,b=words(s["text"]),words(r["text"])
    if short>0 and ov/short>0.5 and a and len(a&b)/len(a|b)>0.7:
      kind="echo voice" if s["speaker"] in voices else ("unattributed" if s["speaker"].endswith("Unknown") else "PERSON")
      count[(kind,s["speaker"])]=count.get((kind,s["speaker"]),0)+1; break
print(count or "none")
PY
}
```

A "PERSON" entry in `leaks` is the failure these changes guard against: the other side's words
under a label that stands for somebody on this side.

### Live pipeline: a short bleed spell is judged before absorption (#249)

- [ ] **EB-01 A bleed spell under 5 % of a chunk is its own echo cluster.**
  - Do: default `chunk_duration_minutes` (30). Mic = built-in. Output = AirPods or headphones you
    wear. The phone plays the "you" podcast near the laptop for the whole recording. The Mac plays
    the other side's podcast. Around minute 8 switch the output to the laptop speakers for 45–60 s
    of the other side talking, then back to the headphones. Stop at 16 minutes.
  - Measure, from `echo_meta` (chunk 0 entries) and `stream.log`:
    1. the `echo_clusters` entry with `verdict` `"echo"`: its `seconds`, `share` and
       `matched_segments`, and the `seconds` of the local `"kept"` entry. Write down
       `echo seconds / (echo seconds + kept seconds)`: this test is only meaningful when that
       share is under 5 % (if it is above, the spell was too long — the old build kept it apart too);
    2. whether `processing_issues` has a `clusters_absorbed` entry with `track` `local` for chunk 0
       (PASS: none, unless a second, unmatched local fragment was absorbed; then its count only);
    3. whether `stream.log` has `Judging N raw mic cluster(s) for echo before minority absorption`
       for that chunk, and the `DiarizationCleanup: absorbed … , 1 cluster(s) judged echo left as they are` line if any;
    4. `leaks <transcript.json>`.
  - PASS: one `"echo"` entry for the spell; no `PERSON` line in `leaks`; the completion notice
    says "echo marked"; the rename dialog shows the spell as a mic-side row with the echo caption.
  - Not a failure of this change, but write it down: if `echo_meta` has only the `"kept"` entry and
    there is no `Judging` line, the diarizer did not split the spell from the phone voice at all
    (one blended cluster); the per-line rule then flagged what it could (`echo_segments_flagged`).
- [ ] **EB-02 Headphones throughout: as before.** The same recording without the speaker spell.
  - PASS: every local `echo_clusters` entry is `"kept"` with a `share` near 0; `leaks` prints
    `none`; a `clusters_absorbed` issue, if the diarizer split off a fragment, is as it was on the
    previous build for a comparable recording; no `Judging` line, or one followed by no echo verdict.
- [ ] **EB-03 With mic echo cancellation on.** `cfg mic_echo_cancel on`, repeat EB-01.
  - PASS: the chunk has a `mic_echo_cancel` record; the transcript of the cleaned mic usually has no
    echo cluster left (write down `echo_meta` either way); `leaks` prints no `PERSON` line. In the
    rename dialog, the spell's row (if there is one) plays the RAW mic: you hear the other side
    through the laptop speakers in its sample. `cfg mic_echo_cancel off` afterwards.

### Re-detect: the stated count is the people (#265)

Setup as E-02: output = the laptop speakers, mic = built-in, 5 minutes, you (or the phone) talking
for about half of it, in the pauses and over the other side.

- [ ] **EB-04 Re-detect at 1 keeps the echo voice apart.**
  - Do: open the rename dialog; "This side" reads 1. Press Re-detect without changing it. Note
    the dialog's timer when it finishes.
  - Measure: the outcome line; `stream.log`: `Re-diarize: with room for 2 voices the mic channel
    holds 1 echo voice(s)` or `no echo voice with room for 2 voices — diarizing again at the stated 1`;
    `echo_meta` (`speakers_found_local`, the local `"echo"` entry's label); `leaks`; and the
    mic-side lines marked `echo: true` — read them: are they all the other side's words?
  - PASS: "1 speaker found · 1 echo voice kept separate · …"; `speakers_found_local` is 1; the
    echo entry's label is not yours; no `PERSON` line in `leaks`; every `echo: true` mic line is
    the other side's words (none of yours hidden); no visible `Local Unknown` line on this side
    except short ones that repeat the other side at that moment (at a count of 1 the rest fold
    into you).
- [ ] **EB-05 The case #265 was filed for: a channel the diarizer blends at 1.** Run EB-04 on a
      transcript whose mic side showed ONE row after Stop although the speakers were on (the
      pipeline blended the echo into you), or repeat the recording with the phone louder until
      it does. Re-detect "This side" at 1.
  - PASS: the log shows the `with room for 2 voices … 1 echo voice(s)` line, the dialog now shows
    you and an echo voice, and `leaks` has no `PERSON` line. Write down `echo_segments_flagged`
    and the `leaks` output before (from the `.json.bak`) and after.
- [ ] **EB-06 Headphones: a clean channel is re-detected as before, at 1 and at 2.**
  - Do: record 5 minutes with headphones (you and the phone voice both on the mic side if you
    want two people). Re-detect "This side" at 1, note the timer; then at 2.
  - PASS: the log shows `no echo voice with room for N+1 voices — diarizing again at the stated N`
    each time; the rows are what the previous build gave for the same count (one row at 1; at 2
    the diarizer's two); every `echo_clusters` entry `"kept"`. Write down the timer: a clean
    channel costs two diarizer passes now, an echo channel one.
- [ ] **EB-07 The progress bar never goes back.** During EB-06's re-detect at 1 the
      "Detecting speakers…" bar fills to about half, then on to the end; it never jumps back to empty.
- [ ] **EB-08 "Other side" is one pass.** Re-detect "Other side" at its count: `stream.log` has
      neither `with room for` line, and the result is as on the previous build.

## Rename reaches flagged lines (#245) — added 2026-10-01

- [ ] **F-01 Never re-detected: one label per person in the JSON.**
  - Do: on a fresh transcript that has flagged lines (N-01's has `echo: true` ones), name the
    speakers and Save. Do NOT press Re-detect first.
  - PASS: `python3 -c 'import json,sys,collections;d=json.load(open(sys.argv[1]));print(collections.Counter((s["speaker"],bool(s.get("echo") or s.get("filtered") or s.get("duplicate"))) for s in d["segments"]))' <transcript.json>`
    shows no `Local Speaker N` / `Remote Speaker N` label that you named — flagged lines carry the
    name too.
- [ ] **F-02 Re-detected: the flagged lines of that channel do not take the name.**
  - Do: on another such transcript press Re-detect on "This side" first, then name the speakers
    and Save.
  - PASS: the same command shows every flagged line (`True`) of the mic side under
    `Local Unknown` or the echo voice's label, never under your name (#296); its unflagged lines under
    your name; and every line of the other side — flagged or not — under the name you gave it.
- [ ] **F-03 Re-detected: an echo line is the echo voice's or nobody's (#277).**
  - Do: on the F-02 transcript, after the re-detect and before naming anyone, run the same command.
  - PASS: every mic-side line with `echo: true` is under the echo voice's label (the card that
    carries the echo caption) or `Local Unknown`. None is under the label your own visible lines
    carry.
- [ ] **F-04 Re-detected "Other side": its flagged lines are nobody's (#296).**
  - Do: on a transcript whose other side has flagged lines (`duplicate` / `filtered`), press
    Re-detect on "Other side" at 1, then run the same command.
  - PASS: every remote line counted `True` is under `Remote Unknown`; no flagged remote line is
    under `Remote Speaker N`. The mic side's lines are as they were.

## Mic-only recordings (#183) — added 2026-09-03

- [ ] Answer a phone call, put it on speaker, record it. On stop, expect a `.m4a` to appear —
      previously the recording stayed as two WAVs forever.
- [ ] Check the log for `system track is empty — archiving '<name>' as mic-only`.
- [ ] Play the `.m4a`: your voice must be on the LEFT channel, right channel silent. If the voice
      is on the right, the mic has been archived into the remote slot — stop and file it.
- [ ] Open the rename dialog for that recording: the play button must be present and must play.
- [ ] Regression: a normal dual-stream call still archives with L=mic / R=system as before.
- [ ] Regression: a genuine rate mismatch (system 24 kHz vs mic 48 kHz — the 2026-08-04 chipmunk
      shape) must STILL refuse to archive and keep both WAVs.

## Mic switcher mid-recording (#192) — added 2026-09-10

- [ ] Start a recording, then open **Change Microphone**. The dialog must appear and stay responsive
      — previously the whole app froze here permanently and had to be force-quit.
- [ ] The exact 2026-09-10 condition: lid closed, recording on the built-in mic, open the switcher,
      pick another mic (e.g. the iPhone) and switch. UI stays responsive throughout, and the level
      meter shows the NEW mic's level.
- [ ] In the picker, flip quickly between two mics a few times — the meter follows the selection
      and never sticks on a previous one.
- [ ] Cancel the switcher while the meter is running: the dialog closes immediately.
- [ ] Regression: the session-name dialog's level meter (before recording) still moves with your voice.
- [ ] After switching mid-recording, stop: the new mic's audio is in the transcript.
- [ ] Open **Settings → Audio** while recording: the mic list and meter appear, and the recording
      keeps going (Settings uses the same picker — it could freeze the same way).
- [ ] Plug in (or connect) a mic, then open the menu: the Microphone row and the switcher list show
      it within a moment of opening.
- [ ] The switcher and the New Recording dialog open within about a second, every time — never a
      beach ball.
- [ ] Mid-recording, the switcher's meter next to the CURRENT mic reads **In use** (it no longer opens
      the mic being recorded); pick another mic and its meter moves.
- [ ] Cancel wins: press **Start Recording** and immediately **Cancel** (or close the panel) —
      no recording starts. Same in the switcher: **Switch** then immediately **Cancel** — the mic
      does not change. (This guard lives in the app target, which has no unit tests.)
- [ ] Switch to a second mic, then open the switcher again: the mic you switched TO now reads
      **In use**, and the one you left shows a live meter.
- [ ] With the lid closed, pick the built-in mic in the switcher: within ~2 s it reads **Not
      responding** (or stays flat), and you can still pick another mic and switch.
      Known gap: SWITCHING TO the not-responding mic itself can leave the dialog on "Switching…" for
      a long time (the app stays responsive) — the helper waits on the same stuck device and the
      call has no deadline yet (#194). Don't switch to a mic that says Not responding.

## Echo cluster detection (#242) — added 2026-10-01

The remote side's voice through the laptop speakers is judged per mic-side speaker, on time and
words. The remote audio for these items is a public podcast or video with clear speech (`afplay`
or a browser), never a real third party. Helper, next to `meta`:

```zsh
# the echo verdicts and counts of a transcript
echo_meta() { python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));m=d["metadata"];print(json.dumps({"echo_segments_flagged":m.get("echo_segments_flagged"),"echo_segments_removed":m.get("echo_segments_removed"),"echo_clusters":m.get("echo_clusters"),"echo_issues":[i for i in m.get("processing_issues",[]) if i["code"].startswith("echo_")],"segments":len(d["segments"]),"echo_segments":sum(1 for s in d["segments"] if s.get("echo"))},indent=1))' "$1"; }
```

- [ ] **E-01 Speaker mode: the bleed is flagged.**
  - Do: output = the laptop speakers at a normal listening volume, mic = built-in (or a webcam mic).
    Play 3 minutes of remote speech and stay silent. Stop.
  - PASS: `echo_meta` shows one `echo_clusters` entry with `verdict` `"echo"`, `share` ≥ 0.5 and
    `matched_remote` naming the remote speaker; `echo_segments_flagged` equals `matched_segments` of
    that entry and equals `echo_segments` (the count of segments carrying `echo: true`);
    `echo_issues` holds `echo_flagged` and `echo_cluster`. The TXT shows the remote lines once, not
    twice. Write down `share` and `embedding_similarity`.
- [ ] **E-02 Speaker mode with you talking.**
  - Do: the same setup, 5 minutes. Talk for about half of it, in the pauses and over the remote
    speech; say "yes" / "okay" a few times at the same moment the remote does.
  - PASS: your own lines are in the TXT under your label and none of them is flagged (check the
    segments with `echo: true` in the JSON: they are all remote words). If the mic side shows two
    speakers, your cluster's entry reads `"kept"` with a `share` under 0.2 and the other reads
    `"echo"`. Your short "yes" / "okay" are not flagged.
- [ ] **E-03 Headphones: nothing is flagged.**
  - Do: output = headphones or AirPods, 3 minutes of remote speech while you talk now and then.
  - PASS: `echo_segments_flagged` is absent (null), every `echo_clusters` entry reads `"kept"` with a
    `share` near 0, and there is no `echo_cluster` issue.
- [ ] **E-04 The verdicts survive a crash.**
  - Do: `cfg chunk_duration_minutes 10`, speaker mode as in E-01 for 12 minutes; after the first
    chunk rotated, `kill -9` the app; let it relaunch and resume, then Stop.
  - PASS: `echo_clusters` has an entry for the chunk processed before the kill (its `chunk` index)
    and for the later ones, each with its `verdict`, and the labels match the speaker labels of the
    flagged segments in the transcript.
- [ ] **E-05 The log line.** In `stream.log`, each chunk has one `Echo cluster <private>: verdict …`
  line per mic-side speaker, and it shows numbers only (the label is redacted in `log show`). A
  chunk whose mic clusters were judged before minority absorption (#249) also has lines starting
  `Pre-absorption check (not the record): Echo cluster …`, one per RAW cluster: they are not the
  record and are not counted here.
- [ ] **E-06 An old config still loads.** `cfg echo_embedding_threshold 0.99`, relaunch, repeat E-01
  for 1 minute: the result is the same as E-01 (the key is ignored). `cfg echo_embedding_threshold null`.

## Build configuration (#271) — added 2026-10-02

- [ ] **B-01 The everyday install is a release build, and the record says so.**
  - Do: `python3 scripts/dev.py`. Record with audio playing; after 30 s run
    `pkill -9 -f audio-capture-helper-xpc` (a clean recording writes no `.diag.jsonl`; the helper
    restart is the anomaly that makes this one keep its event log). Wait for "Recording Resumed",
    then Stop after 1 more minute.
  - PASS: `dev.py` printed "Building a RELEASE build + installing" and "RELEASE build installed to
    /Applications/Parley.app". `diag <id>.diag.jsonl | grep captureStart` shows `"build": "release"`.

## Stop-path bounds (#226 / #232) — added 2026-10-02

- [ ] **S-01 A normal Stop is unchanged.**
  - Do: `cfg chunk_duration_minutes 10`, record 25 minutes with audio on both sides (3 chunks), on the usual local recording folder. Stop.
  - PASS: "Transcribing…", then the transcript and the rename dialog, as before. No "Transcription Failed" alert, no "isn't answering" row. `stream.log` has no `chunk(s) were still being processed after` line and no `last chunk` line.
- [ ] **S-02 The M1 Air: how long the last chunk takes.**
  - Do: on the MacBook Air M1, default 30-minute chunks, stop a recording 28 minutes into a chunk. Read `Chunk N processing complete — Ns` for the last chunk in `stream.log`.
  - PASS: the Stop completes normally. Record the seconds: the bound is the chunk's own length (here about 28 minutes, never under 5), so the number says how much margin there is, and whether a shorter bound would be safe.
- [ ] **S-03 A recording folder that stops answering (optional: needs a network share).**
  - Do: set `recording_directory` to a folder on an SMB share, record 2 minutes, disconnect the network, Stop.
  - PASS: within about 6 minutes the menu leaves "Transcribing…" with an alert that the recording folder isn't answering and that Parley will finish the recording; Start works again. Reconnect the share: the recording is finished without a relaunch (or at the next launch), and its transcript holds the whole recording once.

## Storage limit across days (#224) — added 2026-10-07

Use a COPY of a recordings folder, never the real library: point Settings → recording folder at a
scratch folder holding a few synthetic recordings in older day folders (copy them with `cp -p`:
"oldest" is the file's modification date, not the day folder's name).

- [ ] Settings shows usage over a limit set low enough (e.g. 1 hour at 64 kbps with ~1.5 h of audio
      across several days). Record a short meeting and Stop.
- [ ] The completion notice has a second line: "Removed the audio of N older recordings to stay
      within the storage limit; transcripts are kept." N matches the number of older recordings
      whose `.m4a` files are gone.
- [ ] The oldest day folders lost their `.m4a` first; the meeting just recorded keeps its audio.
      Every transcript and summary is still there.
- [ ] Each affected transcript's JSON has `metadata.audio_removed` with `at`, `files` (names only)
      and `reason: "storage_limit"`; its segments are unchanged.
- [ ] Settings' usage is now within the limit (or over only by the meeting just recorded).
- [ ] With usage under the limit, Stop gives the usual notice with no storage line.

## Lid-closed banner and the record (#314 / #317) — added 2026-10-09

- [ ] **K-01 No banner over a headset.** Lid closed (clamshell mode), Bluetooth headset selected; Record.
  PASS: no "The lid is closed…" banner. The live log (`log stream … --level debug`) has
  `Mic pre-flight (start): lid closed, transport bluetooth, built-in false, verdict none`.
- [ ] **K-02 A start clears an old banner.** Lid closed, built-in mic selected; Record: the banner shows. Stop
  WITHOUT dismissing it. Select the headset; Record again. PASS: the banner is gone at the start.
- [ ] **K-03 A switch clears it.** Lid closed, built-in mic; Record (banner). Change Microphone → the headset.
  PASS: the banner goes within ~2 s; the log has `Mic pre-flight (micSwitch): … verdict none`. Another banner
  (e.g. "Recording restarted — waiting for audio…") is never cleared by a switch.
- [ ] **K-04 Why a rung ran.** Tap recording on a call whose other side stays silent for the first 20 s
  (nothing heard from it yet: after real audio there is no insurance rebuild, G-01). PASS: the
  `.diag.jsonl` (force an anomaly if none, e.g. unplug a USB mic) has `tapRecoveryRung` with
  `trigger: permissionInsurance` about 12 s after the system `firstFrames`; the unified log keeps
  "rebuilding for the System Audio Recording permission (insurance)" (`log show`, not only `log stream`).

## Judging silence by evidence (#333) — added 2026-10-13

A tap that has delivered real audio was granted access, so its later zeros are silence. Tap recordings on a
real call (WhatsApp, Meet or Zoom), on AirPods: a rebuild is what drops Bluetooth output.

- [ ] **G-01 Muted after they have spoken: no rebuild.** Let the other side talk for ~30 s, then have them
  mute for > 12 s (30 s is better), then talk again. Do it three times in the call. PASS: no
  `tapRecoveryRung` with `trigger: permissionInsurance` in the `.diag.jsonl` (force an anomaly if none, e.g.
  unplug a USB mic), no "rebuilding for the System Audio Recording permission (insurance)" in `log show`,
  no dropout in the AirPods, `remote_coverage.rebuilds` counts no rebuild for it, and no alarm.
- [ ] **G-02 Silent from the start: one insurance rebuild, as before.** Record on a call whose other side
  says nothing for the first 20 s. PASS: one `tapRecoveryRung` with `trigger: permissionInsurance` about 12 s
  after the system `firstFrames` (K-04), and none after the other side has spoken, however long they mute.
- [ ] **G-03 The record tells the two apart.** After G-01 and G-02, in each transcript JSON
  `capture_provenance.remote_coverage` has `exact_zero_unproven_seconds` beside `exact_zero_seconds`: about
  the silence before the other side's first word (G-01: a few seconds; G-02: ~20 s), far below the total.
- [ ] **G-04 A revocation is still caught.** Run P-06 (revoked mid-call) after the other side has spoken.
  PASS: P-06's own conditions, unchanged: the audio keeps coming or the row appears within ~15 s, the alarm
  is up after the output switch, and switching the permission back on restores the audio by itself.
- [ ] **G-05 Hang up, Stop within 2 s: no banner.** On AirPods, let the other side say their last words,
  wait ~10 s in silence, hang up and press Stop within 2 s (the hang-up changes the output rate; Stop arrives
  before the rebuild's first frames). Why 10 s: the window starts up to `onset_within_seconds` (~3 s) before
  the hang-up, and the last word must end more than 1 s plus the first-frame latency before it (the earliest
  `firstFrames` − `captureStart` in the `.diag.jsonl`: usually under a second, up to ~5 s). Check it on the
  record: `offset_seconds` − the last remote segment's `end` is above that margin. PASS: the notice reads
  "Transcription Complete", the summary has no
  "Remote audio" line and no banner, and the transcript's `metadata.capture.remote` still reads
  `status: "degraded"` with one `rate_drift` entry: `healed: false`, `ended_by: "stop"`,
  `after_last_speech: true`, `affected_seconds` of a few seconds. `capture_provenance.quality_anomaly_count`
  is still 1 and the `.diag.jsonl` is kept. If the other side was still talking at the hang-up, the entry
  reads `after_last_speech: false` and the summary says "… recorded at the wrong rate before the recording
  stopped", with the "brief capture glitch" notice: also a pass. If no `rateDrift` fired, repeat.
- [ ] **G-06 Muted for minutes after speaking: no "uncertain" line.** The other side talks for a minute,
  mutes for 5 minutes or more (over 10 % of the call), then talks again; Stop normally. PASS: the summary
  has no "uncertain — … could not confirm the permission" line and no banner, and the notice reads
  "Transcription Complete", not "… — remote audio uncertain"; `exact_zero_seconds` is about the muted time
  and `exact_zero_unproven_seconds` only the few seconds before their first word.

---

## Meeting sensing (#118)

**Nothing in this feature has ever run on hardware.** The on-device spike that was meant to confirm
which Core Audio signals actually fire was never performed, so **section A below _is_ that spike** — it
is the evidence everything else rests on, not a formality. Nine of the thirteen rows in
`MeetingApps.families` carry `TODO(Task 0): verify on device`; the other four (Webex ×2, Discord,
Slack) are inherited from the old shipped set, not confirmed — **treat all thirteen as unverified**.
So "no island appeared" is an expected outcome here rather than a surprise, and the first job is to
find out which of the two possible causes it is (wrong bundle ID, or no wake signal).

**If section A fails wholesale, skip to G and H.** Those two need no call partner, no second machine
and no working bundle IDs — they are the regression checks on code that already worked — so a tester
blocked on the classification table still has something to run while the table is fixed.

**Setup:** notifications OFF in System Settings (the island must not depend on them); Zoom, Teams,
Chrome and Safari signed in and able to join a real call; a calendar event covering "now"; Calendar
access granted; `meeting_sensing` absent from `config.json` (so the default is exercised).

Tail the log throughout:
`/usr/bin/log stream --predicate 'subsystem == "eu.fmasi.parley"' --level debug`

Bundle IDs and capturing-app lists are logged `privacy: .private` on purpose (airgap), so they render
as `<private>` and the *counts* are public. That is correct behaviour — do not "fix" the privacy level
to make this checklist easier, and do not bother with a private-data logging profile. Read the raw IDs
with the throwaway harness in section A instead: it reads the same Core Audio properties the sensor
does, from outside the app.

### A. Does it fire at all, and for whom (the unrun spike)

**First, build the harness.** This is how the "Bundle IDs reported capturing" column gets filled in —
the app itself will not tell you (see the privacy note above). It reads
`kAudioHardwarePropertyProcessObjectList` + `IsRunningInput` + `BundleID`, exactly what `MeetingSensor`
reads, and prints them once a second. **It needs no TCC prompt and no configuration profile** —
verified during design: 38 process objects enumerated, bundle IDs readable, no permission dialog.
Throwaway: build it, run it, delete it.

```bash
mkdir -p /tmp/parley-sense-spike && cd /tmp/parley-sense-spike   # paste main.swift below
swiftc -O main.swift -o spike -framework CoreAudio && ./spike    # Ctrl-C to stop
```

```swift
// THROWAWAY: which processes are capturing mic input, and under what bundle IDs.
import CoreAudio
import Foundation

func ids() -> [AudioObjectID] {
    var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr else { return [] }
    var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.stride)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &list) == noErr else { return [] }
    return list
}
func u32(_ o: AudioObjectID, _ sel: AudioObjectPropertySelector) -> UInt32 {
    var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v: UInt32 = 0; var s = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(o, &a, 0, nil, &s, &v) == noErr ? v : 0
}
func bundleID(_ o: AudioObjectID) -> String {
    var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var cf: Unmanaged<CFString>?; var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(o, &a, 0, nil, &s, &cf) == noErr else { return "?" }
    return (cf?.takeRetainedValue() as String?) ?? "?"
}
setvbuf(stdout, nil, _IOLBF, 0)   // line-buffered, so `./spike | tee run.txt` shows output live
while true {                      // Ctrl-C to stop; join/leave calls while it runs
    let capturing = ids().filter { u32($0, kAudioProcessPropertyIsRunningInput) == 1 }.map(bundleID).sorted()
    print("\(Date().formatted(date: .omitted, time: .standard))  capturing: \(capturing)")
    Thread.sleep(forTimeInterval: 1)
}
```

Verified as inlined here: builds clean with the command above, enumerates the process list and reads
bundle IDs with no permission dialog. (The `setvbuf` line matters — without it stdout is block-buffered
when redirected, so piping to a file and then Ctrl-C'ing shows an empty file and looks like a failure.)

A few process objects report no bundle ID and print as `?` — measured here: 30 of 34 readable, 4 not.
That is normal, not a fault: the sensor sees the same thing as `""` and deliberately never targets it
(`ListenerReconcile.watchTargets`). Only a `?` where you expected your call app is a finding.

**Record the raw string it prints, not the app you think it is.** Chrome appears as
`com.google.Chrome.helper`, and Safari's mic use surfaces as `com.apple.WebKit.GPU` with no Safari
identity of its own. Run it alongside Parley: the harness gives you the IDs, the app's log
(`Meeting sensor scan: N processes, M capturing […]`) gives you the timing and the count.

Then fill this table in before judging anything below it.

| Scenario | Which wake fired (device `IsRunningSomewhere` / `ProcessObjectList` / per-process) | Call start → island (s) | Bundle IDs reported capturing | Wake on leaving? | Mic still held 60 s after leaving? | Mute/unmute wakes? |
|---|---|---|---|---|---|---|
| Zoom native call | | | | | | |
| Teams native call | | | | | | |
| Meet in Chrome | | | | | | |
| Meet in Safari | | | | | | |
| Chrome dictation / voice search | | | | | n/a | n/a |
| FaceTime (must **not** prompt — record its IDs) | | | | | | |
| Zoom already holding the mic, then Chrome joins | | | | | | |

- [ ] **Reconcile the bundle IDs against the table.** Every ID observed above must be matched by a row
      in `TranscriberCore/MeetingApps.families` (exact, or a `prefix + "."` helper). Correct or add rows
      for anything that differs, and delete a `TODO(Task 0)` marker **only** from a row actually
      observed. Note that Webex, Discord and Slack carry no marker yet are equally unverified — they
      were inherited from the old shipped set, not confirmed.
- [ ] **Helper processes.** Browsers and Zoom/Teams route mic capture through helper processes; confirm
      whether the capturing ID is the app's own or a helper (e.g. `com.google.Chrome.helper`,
      `com.apple.WebKit.GPU`), and that the helper resolves to the right family so one call never shows
      as two apps. Two specifics to settle explicitly, both raised in the PR #199 review:
- [ ] **Chrome's helper suffix varies by version.** Web audio renders in
      `com.google.Chrome.helper.renderer`, while capture may be attributed to plain
      `com.google.Chrome.helper` — and which one holds the HAL input has moved between Chrome releases.
      Record the exact string the harness prints, not the family you infer from it. The
      `com.google.Chrome` prefix row covers every `com.google.Chrome.*` helper, so any of those match;
      what would *not* match is a helper bundled under an unrelated identifier, which is the finding to
      watch for.
- [ ] **Is `com.apple.Safari` dead weight?** Safari 17+ holds the microphone in `com.apple.WebKit.GPU`,
      not in the main app, so the `com.apple.Safari` row may never match anything in the field. Join a
      Meet/Zoom call in Safari and check whether `com.apple.Safari` is ever reported capturing. If it
      never is, delete that row rather than leave an unverified entry implying coverage it does not
      provide — and confirm the `com.apple.WebKit.GPU` row alone produces exactly one "Safari" offer.
- [ ] **`com.apple.WebKit.GPU` is a false-positive source broader than the other browser rows.** It is
      the *shared* GPU process for every WKWebView-embedding app, not just Safari — an Electron app, a
      Catalyst app, or any Mac app that opens a WKWebView and joins a WebRTC call can match this row,
      unlike the other browser rows above whose helpers are at least scoped to one browser family. Join
      a call in a WKWebView-embedding app that is **not** Safari (Slack huddles in the desktop app,
      Discord's desktop app, or any Electron app with a call) and record: does `com.apple.WebKit.GPU`
      show as capturing, and does an offer appear labelled **"Safari"**? If so, that is a confirmed
      false positive — the row may need narrowing (e.g. matched only alongside other Safari-specific
      signals) or the display name may need to stop claiming "Safari" specifically.
      **The remedy, so the answer is actionable and not just recorded:** if a non-Safari WKWebView app
      triggers the row, add a *separate* `com.apple.WebKit.GPU` row mapping to `nil` (classified as
      "not a meeting app", i.e. suppressed) ahead of the Safari row, rather than leaving it mapped to
      `safari`; and if the Safari test above shows Safari's own audio never goes through the GPU
      process, simply delete the row instead.
- [ ] **Per-process listeners fire on RELEASE.** While recording, leave the call and watch for a wake.
      The stop offer no longer depends on the answer: the fallback **is implemented** — a 10 s one-shot
      re-read (`MeetingSensor.releaseRecheck`), armed at the end of each scan only while a watch is armed
      (so only during a recording with a meeting app in it), replacing rather than accumulating timers,
      never armed when idle. What this test decides is whether that fallback can be **deleted**: note
      whether a wake arrives on release with no timer due, and how quickly. The tell in the log is a
      `Meeting sensor scan:` line arriving well inside the 10 s cadence, right after you leave the call.
- [ ] **Listener churn does not leak.** Across a long recording with app churn (quit and relaunch
      Chrome/Zoom repeatedly), Parley's RSS and its process-listener count return to roughly where they
      started, and the log shows no storm of
      `Meeting sensor: remove listener on process … → <non-zero status>`.
- [ ] **Watch armed while the app's helpers were idle.** Start recording from an offer at a moment when
      the app's helper processes are *not* capturing, then end the call: the stop offer must still
      arrive after ~30 s. (This is the case that used to swallow the stop prompt; `setWatched` now runs
      a full scan when the watch set becomes non-empty. A stop offer that never comes falsifies it.)

### B. The start offer

- [ ] **Zoom native call → island within ~1 s**, expanded, top-centre. Title **"Record this meeting?"**,
      subtitle **"Zoom is using the microphone"**. On the very first offer this machine has ever shown,
      the subtitle is the disclosure instead: *"Parley noticed Zoom using the mic — it only checks which
      app, on this Mac, and never listens."* Menu-bar icon changes to `mic.badge.plus`; opening the menu
      shows the banner **"Zoom call in progress"** with a Record button.
- [ ] **Teams native, Meet in Chrome, Meet in Safari** → same, each naming the right app.
- [ ] **The disclosure appears exactly once, ever.** Second offer (even after a relaunch) shows the
      ordinary subtitle. Deleting the `meeting_sensing_disclosure_shown` user default brings it back.
- [ ] **Record from the island** → recording starts immediately with **no naming panel**. The session is
      named from the calendar event when one covers now, else **"Zoom call"**. Island disappears, icon
      goes to recording, banner clears.
- [ ] **Calendar name on the FIRST offer of a session** (the cold-EventKit case the 10 s warm-up exists
      for): with an event covering now, the island's subtitle becomes "<Event title> · Zoom" within a
      few seconds and the recording is named after the event — not "Zoom call". This is the whole point
      of warming the calendar at offer time; if the first recording of every session is still "Zoom
      call", the warm-up is not working.
- [ ] **A title found for one meeting never names the next.** End that call, start a different one with
      no calendar event covering it: the offer must not inherit the previous title.
- [ ] **"Name it first…"** (chevron menu) → the naming panel opens, prefilled; recording starts on Start.
- [ ] **"Not now"** → island goes; no re-prompt for this call. Leave and rejoin → prompts again, and
      within 5 minutes of the last expanded offer it appears **compact** rather than expanded.
- [ ] **"Turn off meeting detection…"** → opens Settings (and activates Parley, which is correct for
      this one item only).
- [ ] **Island untouched 20 s → collapses to the compact pill** (red dot, *not* pulsing, + app name);
      click the pill → expands again, and the 20 s countdown restarts.
- [ ] **Hovering holds it open.** Leave the pointer on the pill past 20 s: it stays expanded and
      collapses ~20 s after the pointer leaves. (Depends on `onHover` tracking while Parley is inactive
      — if hover does nothing, the island collapses under the cursor.)
- [ ] **A start offer replaced by a stop offer restarts the countdown** — the new offer must not inherit
      the old one's remaining seconds and vanish a second after appearing.
- [ ] **Browser dictation / Chrome voice search** → at most one prompt, and "Not now" suppresses it.
      (There is deliberately no browser-vs-native distinction in the engine: a browser raises the same
      offer as Zoom. If dictation prompting proves annoying, that is a finding, not a bug.)
- [ ] **The offer moves to the other app rather than vanishing.** With Zoom and Chrome both on the mic
      and a Zoom offer showing, end the Zoom call while Chrome keeps holding the mic: the offer must
      switch to Chrome (title/subtitle/compact label all naming Chrome), not disappear. Nothing else in
      this checklist exercises the takeover branch (`MeetingSenseEngine.swift:184-191`).
- [ ] **FaceTime call → no prompt at all**, and no menu-bar badge.
- [ ] **Parley's own mic use never prompts** — start a recording manually, open the mic picker: no
      offer, ever.

### C. The stop offer

- [ ] **Leave the call while recording → stop island after ~30 s.** Title **"Stop recording?"**,
      subtitle **"Zoom released the microphone · <session name>"**. Stop → the recording ends and
      transcribes normally.
- [ ] **"Keep recording"** → island goes and does not return until the app re-acquires *and* releases
      the mic again.
- [ ] **"Keep recording" does not poison the next meeting.** After keeping, stop the recording manually,
      then start a new call in the same app: a start offer must appear.
- [ ] **Mute for 60 s mid-call → no stop offer.** **Switch mic mid-call → no stop offer.** Both keep the
      app on the mic; a stop offer here would be a false positive.
- [ ] **Re-joining inside the 30 s window cancels the stop offer** rather than firing it late.
- [ ] **A stale stop offer is inert.** Let the stop offer appear, stop the recording from the menu
      instead, then click Stop on the island: nothing happens, and the log says
      `Stop offer answered while not recording — ignoring`.
- [ ] **Record chosen while transcribing** → banner **"Will start when the previous recording finishes
      processing"** (grey/secondary, no button, clock icon — *not* red). When the phase goes idle it
      starts **only if the call is still on**; end the call before then → nothing starts, banner clears
      and the log says `Queued start dropped`.
- [ ] Note while checking the above: during transcription the menu-bar icon is the hourglass, not the
      meeting icon. That is intended — the queued start's only menu-bar surface is the banner.

### D. The island as a window (focus, privacy, placement, accessibility)

These are the highest-risk items: the island is a floating panel over other apps' calls.

- [ ] **Full-screen Zoom** → island draws over it, and **Zoom keeps focus**: typing in Zoom's chat must
      keep working while the island is up.
- [ ] **The chevron menu must not steal focus** (the single highest-risk path). Open the chevron menu
      while Zoom is full-screen and focused: `NSMenu` tracking runs a modal event loop and commonly
      activates its owning app. If Parley comes forward, or Zoom loses focus, **that breaks the feature's
      core promise** — the ruled fallback is an in-panel popover instead of a `Menu`. Also confirm
      clicking **Record** itself does not activate Parley.
- [ ] **Screen share in Zoom → the other side must NOT see the island** (`sharingType = .none`,
      `MeetingIslandController.swift:104`, unverified on macOS 15+). Have the far side confirm, or record
      the share and look. If it *is* visible, file it — the named fallback is compact-only during shares.
- [ ] **Click-through in the transparent margin.** The panel is 488×88 with the visible pill inset
      (24 pt sides/bottom, 8 pt top). Clicking the invisible margin must hit the app underneath, not
      swallow the click.
- [ ] **Second monitor.** With the menu bar on the external display and Parley inactive, the island must
      appear on the display you are calling on. `NSScreen.main` is documented as "the screen with the key
      window" and Parley owns none — if it lands on the built-in display, the fix is to pick the screen
      containing `NSEvent.mouseLocation` in `reposition()`.
- [ ] **Notched vs non-notched.** On a notched MacBook display and on an external one: the pill sits just
      below the menu bar, horizontally centred, not overlapping menu-bar items, and its shadow is not
      clipped at the panel edge.
- [ ] **Pill placement inside the panel.** Expanded and compact share a top edge — the island shrinks in
      place rather than drifting downwards. (This lost its unit test deliberately; it is only checkable
      by eye.)
- [ ] **Reduce Motion on** → no fade in/out and no spring; the island simply appears and changes.
- [ ] **VoiceOver on** → the offer is announced when it appears; swapping a start offer for a stop offer
      announces again; a subtitle changing to the calendar title does **not** re-announce. The compact
      pill reads as a button.
- [ ] **The island survives a Space switch.** With it up, switch to another Space: it is still visible,
      still top-centre and still above the apps there; switch back and it is unchanged and still above
      the call app. Parley must not have activated (the call app keeps focus throughout, and Parley's
      menu-bar panel stays closed). Falsified by: the island left behind on the first Space, sliding out
      of position, or dropping behind another window.
- [ ] **No stray Return starts a recording.** With the island up, press Return with focus in another app
      and in Parley's own windows: nothing starts.

### E. Turning it off (this path has never executed — nothing wrote `meeting_sensing` before Task 10)

Idle:
- [ ] **Default on, first launch** — with no `meeting_sensing` key in config.json, launch. Expect
      `Meeting sensing mode: prompt` then `Meeting sensor started — N input device listener(s)` (N ≥ 1).
- [ ] **The off switch is above the fold.** Settings → General: the "Meeting Detection" section, its
      toggle and its full caption are visible **without scrolling**. The 480 pt tab height was ESTIMATED
      by counting rows, never measured — if it scrolls or clips, raise it.
- [ ] **The caption renders as one clean sentence.** The app list is built at runtime by a formatter
      from `MeetingApps.supportedDisplayNames` — check for stray commas, a missing "and", or truncation
      at the section width.
- [ ] **The caption is true.** It claims: checks which app only, on this Mac, never listens; offers to
      stop when the call ends; looks up the meeting's name with Calendar access. Confirm each against
      what you have just observed, especially that the named apps actually trigger (section A).
- [ ] **Toggle off + Save** → log shows `Meeting sensing mode: off` then `Meeting sensor stopped`, and
      `"meeting_sensing":"off"` appears in config.json.
- [ ] **It really stopped** — start a call: no island, no menu-bar badge, no in-menu banner, and **no
      further `Meeting sensor scan:` lines at all**. Leave the call up a minute: zero periodic wakeups.
- [ ] **Off withdraws a live offer** — turn it back on, Save, start a call so the island is showing, then
      toggle off + Save while it is on screen: island disappears at once, icon reverts, banner clears.
- [ ] **Back on re-arms** — toggle on + Save → `Meeting sensing mode: prompt` +
      `Meeting sensor started`; a call offers again.
- [ ] **Off survives relaunch** — quit and relaunch with it off: `Meeting sensing mode: off` and **no**
      `Meeting sensor started` line.

Mid-recording (the path with per-process listeners armed — what the teardown exists for):
- [ ] **Off during a recording started from an offer** → `Meeting sensing mode: off` +
      `Meeting sensor stopped`, and the **recording continues undisturbed**: timer counting, chunk
      rotation still logging, mic level unaffected.
- [ ] **No stop offer after the mode went off** — with that recording still running, end the call and
      wait past 30 s: no stop offer, ever. Stop manually; transcript is normal.
- [ ] **Off withdraws a live stop offer** — with sensing on: record, end the call, let the stop offer
      appear, then toggle off + Save. The island withdraws immediately and **the recording keeps
      running** (turning the feature off must never stop a recording).
- [ ] **Back on mid-recording** → `Meeting sensor started`; ending the call must still produce a stop
      offer after the debounce. **Both** watch mirrors are cleared when the mode goes off: the sensor's by
      the presenter (`setWatched([])` before `stop()`, so a restart cannot re-arm from stale bundle IDs —
      `MeetingPromptPresenter.swift:154-159`) and the engine's own `watchedBundleIDs` by its `mode == .off`
      tail (`MeetingSenseEngine.swift:124-135`). That second clear is what makes this work: when sensing
      comes back, the first scan's IDs are no longer a subset of the mirror, so a fresh `.watch` is emitted
      and the per-process listeners re-arm. Emission is gated on `watchedBundleIDs`, *not* on the call app
      rejoining `s.watched` — with the mirror left standing (the bug fixed here, now pinned by
      `MeetingSenseEngineStopTests.modeOffThenOnMidRecordingRearmsWatch`) no `.watch` was emitted for the
      rest of the recording and the stop offer never came. A missing stop offer falsifies it.
- [ ] **No listener leak across off/on cycles** — after several cycles the
      `Meeting sensor started — N input device listener(s)` count returns to the same N, with no
      `listener add failed` errors.

### F. Cost

- [ ] **Idle wake-ups.** Activity Monitor → Parley → "Idle Wake Ups" over 10 minutes, sensing on vs off:
      indistinguishable. No `Meeting sensor scan:` lines while nothing starts or stops audio.
- [ ] **Scan cost WITH A WATCH ARMED** — this is the measurement that matters and the one the ~5 ms
      budget does *not* cover. With no watch, the scan short-circuits on `IsRunningInput`; **with a watch
      armed it reads a bundle ID from every process on the machine, and that is the path that runs for
      the entire duration of a recording** — and now runs at least every ~10 s while a watch is armed (the
      release fallback), so measure the aggregate cost over a recording, not just one scan. Record the
      `scan` signpost interval
      (`subsystem == "eu.fmasi.parley"`, `category == "meeting-sensor"`) in both states, plus the
      first-scan cost (~50 ms one-time HAL client init is expected).
- [ ] **Measure on an M1 Air** if one is available. If not, record the M5 Pro figures and mark the M1
      number explicitly as *extrapolated (×3)*, not measured.
- [ ] **The app never freezes.** If a HAL call wedges there is deliberately no watchdog (gotcha #68
      containment): the menu bar, recording and the mic switcher must all stay responsive, and sensing
      simply goes quiet.

### G. The Task 6 hoist — regressions in code that already worked

**Runnable on its own** — no call, no call partner, no working bundle IDs. If section A fails, run this
section and H while the classification table is being fixed.

Recording ownership moved out of `MenuView` into `RecordingCoordinator` + `RecordingLauncher` on this
branch. None of this is new behaviour; all of it could have broken.

- [ ] **Manual Record from the menu** → naming panel (calendar title prefilled) → records → Stop →
      transcribes → **rename dialog appears** → **auto-summary runs**. The rename/summary closures moved
      with the coordinator, so this whole chain is the check.
- [ ] **Mic label follows a mid-recording switch** — the menu's Microphone row shows the new device after
      switching, and after an idle-time switch.
- [ ] **The mic pick persists across panel opens** — pick a non-default mic, close and reopen the menu
      panel: the label still shows it. (This is the behaviour the hoist exists to fix.)
- [ ] **Settings → Audio → change mic → Save → open the menu:** the mic row shows the newly saved device
      **without relaunching**. Known residual: if you pick a mic in the menu's switcher and *then* save a
      different one in Settings, the in-session pick keeps winning until relaunch — accepted.
- [ ] **CLI builds no UI** — `Parley transcribe -i …` from the terminal still runs with no windows, no
      menu bar item, no crash.
- [ ] **XPC-crash recovery still re-attaches** — kill the helper mid-recording (`pkill -9
      audio-capture-helper-xpc`): the recording recovers as before. The coordinator's lifetime changed,
      so a lifetime regression would hide here.
- [ ] **Start Recording then immediately Cancel** → no recording starts (the pre-existing cancel-wins
      guard, now behind a different owner).
- [ ] **Record from the island while Settings › Audio (mic picker + meter) is open on the same mic** →
      the recording starts and the app does not freeze (gotcha #68 corollary 2). If it hangs, `quickStart`
      must call `InputLevelMonitor.stopAndRelease` on open meters first, exactly as the naming panel does.

### H. Launch and recovery sequencing

- [ ] **Relaunch mid-recording, mid-call** (force-quit, relaunch, Flow A re-attach) → **no start offer**
      (the call is already being recorded); leaving the call still produces the stop offer after 30 s.
- [ ] **Force-quit mid-recording so Flow B recovery runs on relaunch** → while that recovery is still
      transcribing, the menu-bar panel shows the **normal menu**, not "Setup required", and the start
      offer only arrives once recovery completes.
- [ ] **First launch with the Setup window open** → sensing does not begin until Continue is pressed; the
      Setup hero shows the meeting-sensing disclosure line.

---

## Mic echo cancellation (#342)

Off by default and without a Settings toggle: edit the config. Needs a speakerphone-style setup (desktop
speakers, not headphones) so the mic hears the far side.

- [ ] **I-01 Turn it on.** Quit Parley, set `"mic_echo_cancel": "on"` in
  `~/Library/Application Support/Parley/config.json`, relaunch. Keep the log stream from Setup running.
- [ ] **I-02 Speakerphone call.** Record a real call (or a long video call) with the far side on the desktop
  speakers and you speaking normally; Stop. PASS: the transcript has `metadata.mic_echo_cancel` with
  `chunks` ≥ 1, `chunks_failed: 0`, `engine` and `model_sha256` set; `processing_issues` has no
  `echo_cancel_failed`; visibly fewer `echo` lines than the same setup with it off (compare
  `metadata.echo_segments_flagged`); and nothing you said is missing (read your side against what you remember).
- [ ] **I-03 Known-text test.** One person reads a page aloud while a video plays through the speakers; a
  second person speaks a different known text from across the room. PASS: the reader's page is complete in
  the transcript, the second person's text is complete, and the video's speech does not appear as the
  reader's words.
- [ ] **I-04 The log.** `log stream --predicate 'subsystem == "eu.fmasi.parley"'` shows
  `mic echo cancelled (… s of audio in … s …)` once per chunk.
- [ ] **I-05 Time per chunk on a MacBook Air M1.** Note the seconds from the I-04 line against the audio
  seconds. PASS: well under real time (the chunk must finish long before the next one is due); record the
  figure in the PR.
- [ ] **I-06 Off means off.** Set `"mic_echo_cancel": "off"` (or remove the key), record 1 minute: no
  `metadata.mic_echo_cancel` in the transcript and no `mic echo cancelled` line.
- [ ] **I-07 CLI.** `Parley transcribe -i <app recording>.m4a --split --echo-cancel` writes a transcript
  with `metadata.mic_echo_cancel`.
- [ ] **I-08 The delay is estimated over the whole chunk (#361).** On the I-02 call, start the far side
  talking within the first seconds (a greeting, as a real call opens). PASS: each chunk's I-04 line reads
  `delay N samples` with N under 8000 (typically 200-700 on speakers) and `… dB removed` above 10 (a working
  chunk measures 25-45); the session's `chunks_ineffective` is 0; `session.json`'s per-chunk
  `mic_echo_cancel` has `delay_samples` and `erle_db`.
- [ ] **I-09 Headphones are not a failure.** Record a call with headphones on and the setting on. PASS: no
  `echo_cancel_ineffective` in `processing_issues`, the completion notice does not say "echo not removed".
- [ ] **I-10 Repair an affected recording.** Open the rename dialog on a recording made before #361 whose
  first chunk kept its echo (an echo voice on your side), and Re-detect "This side" at its people count. PASS: the remote lines leave the local side (the echo voice is gone or
  much smaller), and your own lines are all still there.

## Pipeline memory (gotcha 98)

- [ ] **P-01 Peak memory per chunk.** Record (or re-transcribe with the CLI) a call of an hour or more and
  watch Parley's memory (Activity Monitor, or `ps -o rss= -p <pid>` every second). PASS: the peak while a
  30-minute chunk is processed stays near 1 GB (it was about 1.6 GB before the VAD read change), and the
  transcript's words and timings match the previous build's on the same audio.
- [ ] **P-02 MacBook Air M1.** The same on the Air: note the peak and the seconds per chunk in the PR.
- [ ] **P-03 Diarizer on the Neural Engine.** Set `"diarization_compute_units": "neural_engine"` in config.json and repeat P-01 (and P-02 on the Air). PASS: the same speakers as with `"all"`; note the peak and the seconds per chunk for both, so the default can be chosen per Mac.

## Streamed re-detect decode and VAD (gotcha 119) — added 2026-12-19

Re-detect used to decode a whole archive at 48 kHz (a merged 2-hour call: 3.7 GB peak, 4.17 GB with mic echo
cancellation); it now streams it into the channel's buffer. Measured on the M5 Pro on a synthetic 2-hour archive,
release build: 3.72 GB to 0.49 GB without echo cancellation (3.6 s either way), 4.18 GB to 0.50 GB with it (183 s
before, 181-190 s after), the scratch files on disk 1.38 GB to 2.30 GB with it (the canceller's 16 kHz copies). Watch memory with Activity Monitor's Memory column
(or `footprint $(pgrep -x Parley)` every few seconds) and time the Re-detect from the click to the rows reloading.

- [ ] **SD-01 2-hour recording, "This side", echo cancellation off.** Pick a recording of about 2 hours (merged
  archive, the default), open it in the rename dialog and Re-detect "This side" at its people count. PASS: Parley's
  memory peaks near 0.5 GB above where it started (it was about 3.7 GB more), the re-detect finishes, and the
  speakers are those the previous build gave at that count (same rows, same lines under each). Note the peak and
  the seconds.
- [ ] **SD-02 The same with echo cancellation on.** With `"mic_echo_cancel": "on"` in config.json, on a 2-hour
  recording made with it on, Re-detect "This side". PASS: the peak stays near 0.5 GB above the start (it was
  about 4.2 GB), free disk dips by about 2.3 GB at most while it runs and comes back after (scratch WAVs in the
  temporary folder), the result matches the previous build's, no "mic echo cancellation failed" line in the log
  and no orange line under the row. Note the peak and the seconds.
- [ ] **SD-03 MacBook Air M1.** SD-01 and SD-02 on the Air (8 or 16 GB): no swap growth (`sysctl vm.swapusage`
  before and after), and note the peak and the seconds for both in the PR.
- [ ] **SD-05 Cancel mid-re-detect.** On the SD-02 recording, Re-detect "This side" and click the row's Cancel about
  20 s in (during "Reading audio…"). PASS: it stops within a couple of seconds (it used to run on for minutes), the
  rows are as they were, and `ls $TMPDIR | grep -E 'parley-|_split_'` lists nothing the re-detect left.
- [ ] **SD-06 Too little disk.** On a volume with under 2.5 GB free (a small disk image as `TMPDIR` is enough for
  the CLI; for the app, fill the disk with a large file), Re-detect "This side" on the SD-02 recording. PASS: it
  refuses at once with "Re-detect needs about 2.5 GB of free disk space for its working files, and only … is
  free", nothing is relabeled, and it runs once the space is back.
- [ ] **SD-04 VAD unchanged.** Re-transcribe the same 1-hour call with the CLI on this build and the previous
  one. PASS: the transcripts' lines, their speakers and their `filtered` flags are identical, and the peak while
  a 30-minute chunk is processed is about 0.2 GB lower than P-01's.

## Model update check and re-download (#349)
- [ ] Settings → Transcription, toggle "Check for Model Updates Online" on, **Check Now**. Expected on this Mac (manifest at aed0274): "Up to date (aed0274). Hugging Face has added Encoder_v2.mlmodelc, which this version of Parley doesn’t use. Nothing to do." (MS-08) No "Setup", no Re-download button.
- [ ] Rename `~/Library/Application Support/Parley/model-manifests/FluidInference_parakeet-tdt-0.6b-v3-coreml.json` aside, reopen Settings, Check Now: "No record yet of which model version…" and a **Re-download Model** button.
- [ ] Click it: the row says the model re-downloads (~N MB) on Save; Cancel puts the button back. Click again, Save: the Engine row shows progress, then "Model downloaded". A new manifest exists (commit 7dd20fe) and Check Now says "Up to date (7dd20fe)."
- [ ] During the download, `ls ~/Library/Application\ Support/FluidAudio/Models/` shows a `.parley-redownload-…` folder beside `parakeet-tdt-0.6b-v3`; it is gone afterwards, and a recording transcribes normally.
- [ ] Failure path: start a re-download, turn Wi-Fi off. Expected: "Re-download failed — the current model is unchanged…", the staging folder is removed (now or at the next re-download), and a recording still transcribes. (Don't put an old manifest back over a new one.)
- [ ] Integrity path: append a newline to `parakeet-tdt-0.6b-v3/parakeet_vocab.json` (still valid JSON), relaunch. The notification and Settings say "Re-download the model in Settings → Transcription"; the Re-download Model button shows even with the update check off, and fixes it.
- [ ] While recording: the Re-download Model button is disabled with "Available once the recording is stopped and transcribed." A re-download chosen before the recording started does not run on a Save during it; it runs on a Save after.
- [ ] Choose Re-download Model, switch the engine away and back: the request is gone (no download on Save).

## Models never download at transcription time; FluidAudio logs stay off stderr (#351, #343)
- [ ] Corrupt the ASR model with the app quit: `printf x >> ~/Library/Application\ Support/FluidAudio/Models/parakeet-tdt-0.6b-v3/Decoder.mlmodelc/coremldata.bin`. Launch, record 30 s, stop. Expected: the transcription fails with a processing problem; `ls -la` shows the folder's files still dated before the test (nothing deleted, nothing downloaded); `log show --last 5m --predicate 'subsystem == "com.fluidinference" AND category == "DownloadUtils"'` has a warning-level line (its text reads `<private>`: FluidAudio's messages are redacted, which is what #343 relies on) and no download. Settings → Transcription → Re-download Model (or Setup) restores it.
- [ ] Turn Wi-Fi off and repeat with the model intact: transcription works (offline mode never needs the network once the models are here).
- [ ] Diarizer marker: quit, `echo 0000 > ~/Library/Application\ Support/FluidAudio/Models/speaker-diarization/.fluidaudio-revision`, launch. Expected: Setup asks to download the models (not a failing transcription); Continue fetches it and the marker is `df2625ac…` again.
- [ ] Run the app from a terminal (`/Applications/Parley.app/Contents/MacOS/Parley`), record and transcribe 30 s of speech: no FluidAudio lines and no recognised words on stderr.
- [ ] CLI: `Parley download-models` still downloads into an empty test home; `Parley transcribe <file>` with a model missing fails with "not downloaded", never fetches it.
- [ ] While a recording is being transcribed, switch Settings → Transcription to an engine whose model is missing (or hide `speaker-diarization` aside) and Save: no download starts; the row reads "…when you save, once the recording is stopped and transcribed". Save again once idle: it downloads.

## Open any past recording in the rename dialog (#29) — added 2026-11-16

Synthetic recordings only (a podcast or `say` through the speakers), at least three across two days
(rename a day folder's date by hand if needed, e.g. `2026-11-15`).

- [ ] **OP-01 The list.** Menu → Rename Speakers…: a "Rename Speakers" panel lists the recordings,
      newest first (today's on top, latest selected), each with its name ("Unnamed recording" for
      one without) and "Today at 09:30"-style time. No summary, `.diag`, `session.json`, `.json.bak`
      or `.diag.coverage.json` row, even with a recording unfinished in the folder.
- [ ] **OP-02 Open an old one.** Double-click a recording from an earlier day: the rename dialog
      opens on it. Play a sample, rename a speaker, Save: the JSON of THAT recording has the name;
      no summary is regenerated for it, and the newest recording's transcript is untouched.
- [ ] **OP-03 Re-detect and rename it.** Reopen it, Re-detect "Other side" at another count (the
      names typed before follow their voices, #359), then type a new recording name and Save: its
      files carry the new name (S-02), and Menu → Rename Speakers… lists it under that name.
- [ ] **OP-04 The latest is unchanged.** After OP-02/03, record 30 s and Stop: the dialog opens on
      the NEW recording and its auto-summary runs as before. Menu → Rename Speakers… has it on top.
- [ ] **OP-05 Audio removed.** On a copy of a recording, move its `.m4a` files out of the folder and add
      `"audio_removed": {"files": ["<the .m4a names>"], "reason": "storage_limit"}` to its metadata.
      Open it: one grey line says the storage limit removed its audio; no play buttons; Re-detect is
      greyed out (hover says why); renaming speakers and the recording still Saves. Without the
      mark, the line says the audio isn't where the transcript says. Put the files back.
- [ ] **OP-06 Still in flight.** Stop a recording with a slow summary endpoint configured, close the
      dialog (the auto-summary starts), open the same recording from the picker: an alert "This
      recording can't be opened yet"; once the summary is written it opens.
- [ ] **OP-07 Choose File….** In the picker, Choose File… opens at the recordings folder, `.json` only;
      a transcript chosen there opens in the dialog.
- [ ] **OP-08 A folder that does not answer.** Point Settings → recordings folder at an SMB share,
      then unplug the network: Rename Speakers… shows the panel at once, "Reading the recordings
      folder…", then within ~10 s "The recordings folder didn't answer"; the menu never freezes; Choose
      File… still works. A folder that does not exist: "Parley couldn't open the recordings folder".
- [ ] **OP-09 Empty.** A recordings folder with no recordings: "No recordings in the recordings folder
      yet."; Choose File… still works. With a day folder made unreadable (`chmod 000` on a copy's day
      folder): the picker says "Parley couldn't read 1 day folder…", never "No recordings yet".
- [ ] **OP-10 Left open while recording.** Open the picker, leave it, start a recording from the menu:
      Open greys out with "Parley is recording or finishing a recording…"; double-click does nothing.
      Stop: while it transcribes, still greyed; once idle, Open works.
- [ ] **OP-11 A pick while the dialog is up.** With a rename dialog open on recording A, pick A again:
      the open dialog comes to the front, no second one. Pick B: an alert says it opens once the open
      window is closed; close A and B's dialog opens. If B's auto-summary started meanwhile, B is
      refused then ("still being finished").
- [ ] **OP-12 Cancel leaves the text files alone.** Note the `.txt`/`.srt` modification time of an old
      recording, open it, Cancel: unchanged. Open it, Re-detect, Cancel: they are rewritten.

## Rename the recording from the rename dialog (#357), and the Unknown row (#360) — added 2026-11-11

Synthetic recordings only (a podcast or `say` through the speakers): the names below are examples, use
your own lowercase test names. `ls -la` the day folder before and after each step.

- [ ] **S-01 The field.** Record 30 s without a name, Stop. The rename dialog shows "Recording name"
      above the speakers: the timestamp (`HHMMSS-`) in grey, then an empty Name field. Type a name:
      a grey line "Saving renames the recording's audio, transcript and summary files." appears;
      clear it again and the line goes.
- [ ] **S-02 Save renames everything.** Type `rename test`, name one speaker, Save. In the folder:
      `HHMMSS-rename test.json`, `.srt`/`.txt`, `-0.m4a` (every chunk), `.diag.jsonl` and
      `.json.bak` if they were there, `.HHMMSS-rename test.finalized`; no file of the old name left.
      Once the auto-summary is written it is `HHMMSS-rename test-summary.md` and its last line reads
      ``*Source transcript: `HHMMSS-rename test.json`*``. In the JSON, `metadata.audio_files` and
      `audio_paths` name the new files; the marker's `session_id` / `transcript` name the new id.
      The speaker name is applied.
- [ ] **S-03 It still plays and re-detects.** Menu → Rename Speakers… lists the renamed recording
      first, selected, under its new name (#29); Return opens it; its play buttons play; Re-detect
      on either side works.
- [ ] **S-04 Rename again, and back.** Rename it to `other test`, then to an empty name: the files
      end as `HHMMSS.json` etc., the summary's source line follows each time.
- [ ] **S-05 Case only.** Rename `rename test` to `Rename Test`: the files change case, nothing else
      is in the folder twice.
- [ ] **S-06 A taken name.** Make a copy of the transcript named `HHMMSS-taken.json`, try to rename
      to `taken`: an alert "A recording named "HHMMSS-taken" is already in this folder…", the dialog
      stays open, no file changed. Delete the copy.
- [ ] **S-07 While it is being finished.** Stop a recording and, as soon as the dialog appears, type a
      name and Save at once: either it renames, or the alert says the recording is still being
      finished and the dialog stays open; Save a few seconds later renames it.
- [ ] **S-08 While its summary runs.** With a slow summary endpoint configured, Save the dialog
      (the auto-summary starts), reopen Rename Speakers… and open the same recording: the picker
      refuses ("This recording can't be opened yet … still being finished", #29); once the summary
      is written it opens and renames, summary included.
- [ ] **S-09 A transcript that is not a recording's** (`Parley transcribe some.wav` → `some.json`,
      opened with Choose File… in the picker): no "Recording name" section.
- [ ] **S-10 rename-gui.** `Parley rename-gui <transcript>`: no "Recording name" section (the CLI
      cannot know whether the app is still summarizing it).
- [ ] **S-11 Quit during a rename.** On a slow folder (a share), Save a new name and Quit at once:
      the Quit waits for the rename; the folder holds the session under one name only.
- [ ] **U-01 Unknown is not a person (#360).** Open a transcript with a "Remote Unknown" (or
      "Local Unknown") row and two speaker rows on that side: the "Other side" stepper pre-fills **2**,
      not 3.

## The recording's name on the island and in the menu, editable while it records (#358) — added 2026-11-16

Synthetic calls only (a podcast or `say` through the speakers, a test meeting with yourself), with
lowercase test event titles. Keep `log stream --predicate 'subsystem == "eu.fmasi.parley"' --level debug`
running; each calendar lookup also leaves one line in `log show` (it is `.notice`):
`log show --last 1h --style compact --predicate 'subsystem == "eu.fmasi.parley" AND eventMessage CONTAINS "Calendar lookup"'`.
The title shows as `<private>` there; the counts and the path ("island offer", "after a one-click
start", "naming panel") are in the clear.

- [ ] **SN-01 Start from the island on a calendar event.** Make a calendar event `name test` from 2 min
      ago to 30 min from now. Join a test call (Zoom / Teams / Meet), wait for the island, click
      Record. The island turns into "Recording", subtitle `name test · from your calendar`, a
      "Rename…" button (grey, not red) and a chevron with "Hide". About 20 s later (longer while the
      pointer rests on it) it fades out completely: no dot, no pill for the rest of the call. The menu
      shows a pencil row `name test` / "Recording name" for the whole recording. The log line says
      `chose 1 of 1 events in progress`.
- [ ] **SN-02 Edit it mid-call, finished files carry the edited name.** Within the island's 20 s, its
      Rename… opens a small "Recording Name" panel that takes the keyboard; type `edited test`, Save. The
      island (if still up) and the menu now say `edited test · applied when it finishes`; the island still
      fades at its usual time. Later in the call, rename again from the menu's pencil row: the island does
      not come back. `ls` the day folder: the chunk files still
      carry `name test`. Stop. The completion notification names `HHMMSS-edited test.json`; the rename
      dialog's "Recording name" field shows `edited test`; in the folder every file (`.json`,
      `-0.m4a`/merged `.m4a`, `.srt`/`.txt`, `.HHMMSS-edited test.finalized`, `.diag.jsonl` if any) is
      `HHMMSS-edited test…`, none `name test`. Save the dialog without touching the name: nothing is
      renamed a second time; the summary is `HHMMSS-edited test-summary.md`.
- [ ] **SN-03 From the menu.** A recording started from the menu's naming panel: the pencil row shows
      its name; Rename… from there works the same (SN-02's checks). The island does not appear.
- [ ] **SN-04 No calendar event.** No event around now: Record from the island names it `Zoom call`
      (or the app); the island shows `Zoom call`; the log has two lookups, "island offer" and "after a
      one-click start", each `no event in the window` or `none current: …`.
- [ ] **SN-05 The event arrives late.** Click Record the instant the island appears, before its subtitle
      shows the event. The recording starts as `Zoom call`; within seconds the island (if still up) says
      `name test · from your calendar`, the menu's pencil row says `name test`, and the finished files are
      `HHMMSS-name test…`. A title that lands after the island has faded updates the menu row only: the
      island does not come back. Also: join the
      test call 15 min before an event starts (outside the 10 min lookahead), wait until it has
      started, then click Record: named after the event (the lookup after the start finds it).
- [ ] **SN-06 The user's name wins.** As SN-05, but Rename… to `mine test` before the late title lands:
      the files end as `mine test`.
- [ ] **SN-07 Overlapping events.** Two events containing now (`long block` from 1 h ago to 2 h ahead,
      `short meeting` from 5 min ago): the name is `short meeting` (the one that started last); the log
      says `chose 1 of 2 events in progress (the one that started last)`.
- [ ] **SN-08 An overrun.** An event that ended 5 min ago, nothing else: named `Zoom call`; the log says
      `none current: … 1 ended (the latest 5 min ago) …` — the expected miss for a call that overran.
- [ ] **SN-09 No calendar access.** System Settings → Privacy → Calendars → Parley off. Record from the
      island: named `Zoom call`; the log says `no calendar access (denied)`. Turn it back on.
- [ ] **SN-10 Stop offer.** During an island recording, rename it, then leave the call: the stop offer
      appears as before #358 and names the edited name; "Keep recording" (or rejoining) takes it down and
      nothing comes back in its place. Within the island's first 20 s the stop offer replaces it for good.
- [ ] **SN-11 Hide.** Within the 20 s, chevron → Hide: the island goes at once and does not come back
      after a stop offer is withdrawn; the menu row stays. Turning meeting detection off in Settings while
      recording also takes it down.
- [ ] **SN-12 The panel closes with the recording.** Open Rename… and leave it open; Stop from the menu:
      the panel closes, the rename dialog opens with the recording's (unchanged) name.
- [ ] **SN-13 A name that cannot be applied.** Rename to `taken`, and before Stop make a file
      `HHMMSS-taken.json` (the recording's timestamp) in the day folder. Stop: the files keep the start's
      name, nothing is half-renamed, and the rename dialog's field already shows `taken` (Save would
      then raise the "already in this folder" alert). Delete the copy.
- [ ] **SN-14 A crash keeps the start's name.** Rename mid-recording, then `kill -9` Parley. After the
      relaunch the recording resumes or is salvaged under the start's name; the menu's pencil row (if it
      resumed) shows the start's name. The rename dialog after the salvage can rename it.
- [ ] **SN-15 Focus.** While the island shows the recording (its first 20 s), keep typing in the call app's chat: the
      island never takes the keyboard; only the Rename… panel does, and only once clicked.
- [ ] **SN-16 Screen sharing.** The calendar title is on the island only during the first ~20 s after a
      one-click start. Share your whole screen in a test call (Zoom, Teams, Meet; and a ScreenCaptureKit
      recorder such as QuickTime's screen recording) from before you click Record: does the island appear in
      the share or the recording in those 20 s (`sharingType = .none`, unverified on macOS 15+)? Record
      which apps show it. After it fades, nothing of it may appear. If any app shows it, Hide is the
      workaround to note in the PR.

## Echo lines: numbers and repetitions (#363 / #365) — added 2026-11-17

Synthetic speech only: a public podcast or video, or `say` played through the speakers, and your own
voice; never a real third party. `echo_meta` is the helper of "Echo cluster detection (#242)" above.

- [ ] **EL-01 Numbers written two ways are still echo.** `cfg mic_echo_cancel off`, output = the laptop
      speakers. Play a clip that says numbers (e.g. `say "The price is one ninety five per seat. In twenty
      twenty six we had one eighty three. We budgeted seven thousand five hundred."` into the call app's
      far end, or a podcast with prices and years) for 2 minutes while you stay silent. Stop.
  - PASS: wherever the mic side has a line with the numbers spelled out and the remote side has digits
    at the same moment, the mic line carries `echo: true` in the JSON and is not in the TXT.
- [ ] **EL-02 A different number is not echo.** Same setup; over a remote "one ninety five", say a
      sentence of your own that ends in another number ("it was one eighty five"). PASS: your line is in
      the TXT under your label.
- [ ] **EL-03 Headphones: a phrase you repeat stays yours.** `cfg mic_echo_cancel on`, output = headphones
      or AirPods. In a test call, have the far end say short phrases ("Not possible to wait.", "OK then.")
      and repeat each right after, once word for word and once with a word added ("No, not possible to
      wait.", "OK then, thanks."). 3 minutes. Stop.
  - PASS: every repetition is in the TXT under your label; no `echo: true` in the JSON. In
    `metadata.acoustic_coupling.per_chunk` (and `metadata.mic_echo_cancel.per_chunk`), each chunk has
    `start`, `seconds` and a `far_end_lift_db` under 15 (write it down). EL-07 repeats this with
    cancellation off. `stream.log` shows `held back: N no coupling` on the chunk's `Echo cluster`
    line for the word-for-word repetitions.
- [ ] **EL-04 Loudspeakers: the echo copy is still flagged.** As EL-03 but output = the laptop speakers
      and you stay silent. PASS: the far end's lines that came back through the mic carry `echo: true`;
      `per_chunk`'s `far_end_lift_db` is 15 or more (write it down).
- [ ] **EL-05 Re-detect keeps the rules.** On the EL-03 recording, open Rename Speakers… and re-detect "This
      side" at 1. PASS: the repetitions are still in the TXT under your name; `echo_segments_flagged` is
      absent or unchanged.
- [ ] **EL-06 Another language is untouched.** With a French or German podcast through the speakers (mic
      echo cancel off), 2 minutes: the echo lines are flagged as before (compare with E-01's numbers), and a
      line of your own in that language over it is not.

## Far-end lift on every chunk (#374) and who is late (#252) — added 2026-11-24

Synthetic speech only, as above. `lift` prints each chunk's measure and the echo verdicts' timing:

```bash
lift() { python3 -c 'import json,sys;m=json.load(open(sys.argv[1]))["metadata"];print(json.dumps({"acoustic_coupling":m.get("acoustic_coupling"),"mic_echo_cancel":(m.get("mic_echo_cancel") or {}).get("per_chunk"),"clusters":[{k:c.get(k) for k in ("chunk","label","verdict","share","median_lag_seconds","lag_pairs","reason")} for c in m.get("echo_clusters",[])]},indent=1))' "$1"; }
```

- [ ] **EL-07 Headphones, echo cancellation OFF: a phrase you repeat stays yours (#374).** `cfg
      mic_echo_cancel off`, output = headphones or AirPods, then EL-03's script (the far end says short
      phrases, you repeat each right after; 3 minutes).
  - PASS: every repetition is in the TXT under your label; no `echo: true`. `lift` shows
    `acoustic_coupling.per_chunk` with one entry per chunk, `far_end_lift_db` under 15, and
    `mic_echo_cancel` null. `stream.log` has `far end … above the mic's floor over the chunk; N windows: N
    uncoupled, … unmeasured (levels only, … s of audio in … s)` per chunk and `held back: N no coupling` on the chunk's `Echo cluster` line.
  - MEASURE: write down each chunk's `far_end_lift_db` and the `in … s` time of a 30-minute chunk if
    you record one (synthetic: about 2 s in a debug build; expect less in the release build).
- [ ] **EL-07b Speakers, then headphones, in one chunk (#374 review).** `cfg mic_echo_cancel off`, output =
      the laptop speakers for the first 3 minutes (you silent, the far end talking), then switch to
      headphones and do EL-03's script for 4 minutes. One chunk.
  - PASS: the far end's lines of the first 3 minutes that came back through the mic carry `echo: true`
    and none of them is in the TXT under your label; your repetitions after the switch are in the TXT
    under your label. `lift`: the chunk's `windows` read 15 dB or more over the first minutes and under
    15 after (write down the window at the switch).
- [ ] **EL-08 Loudspeakers, cancellation OFF: echo still flagged (#374).** As EL-07 with output = the laptop
      speakers and you silent. PASS: the far end's lines on the mic carry `echo: true`; `far_end_lift_db`
      is 15 or more (write it down).
- [ ] **EL-09 The unmeasured band (#374) — MEASURE, no pass/fail.** Output = the laptop speakers at their
      lowest audible volume, a fan or a running tap near the Mac, cancellation off, 3 minutes of the far
      end talking with you silent. Write down `far_end_lift_db` and whether its echo lines were flagged.
      A value between 7 and 15 dB is the band #365's 15 dB line was never measured on: report it on #374
      with the echo lines it left unflagged.
- [ ] **EL-10 An old transcript still re-detects as before (#374).** Re-detect "This side" on a recording
      made before this build with cancellation off (no `acoustic_coupling` key). PASS: it completes, and
      what it flags matches the same re-detect on the previous build (unmeasured: rule (a) holds nothing
      back).
- [ ] **WL-01 The mirror case: the far end returns your voice (#252).** A second Mac or phone joins the call
      on its loudspeaker with its mic open and its echo cancellation off (in Zoom: Settings → Audio →
      "Original sound for musicians" on, echo cancellation off; or a speakerphone without AEC). On this
      Mac, headphones, `cfg mic_echo_cancel off`. Talk for 3 minutes in full sentences while the far end
      stays silent; your voice comes back on the remote channel.
  - PASS: your lines are in the TXT under your label, none `echo: true`. `lift`: your cluster's entry has
    `verdict` `"kept"`, a negative `median_lag_seconds` and `reason` `"local_leads"`.
  - MEASURE (the decision #252 waits for): write down `median_lag_seconds` and `lag_pairs`, and the round
    trip you expected. The margin (`echo_local_lead_margin_seconds`, 0.1 s) was picked without a mirror
    recording; if `median_lag_seconds` is closer to −0.1 than −0.15, report it on #252.
- [ ] **WL-02 Bleed in the other direction is unchanged (#252).** Repeat E-01 (speaker mode, the far end
      talking, you silent). PASS: the bleed cluster is `"echo"` as before, `reason` absent, and
      `median_lag_seconds` positive (write it down: #242 measured +0.08 s).
- [ ] **WL-03 Re-detect keeps the mirror case (#252).** On the WL-01 recording, re-detect "This side" at 1.
      PASS: your lines are still in the TXT under your name; no local `"echo"` entry in `echo_clusters`.
- [ ] **EL-11 The card follows the other side's names and re-detect (#270).** On a speaker-mode recording
      with an echo voice (E-01), rename the remote speaker ("Alice") and Save, then reopen Rename Speakers….
      PASS: the echo voice's card says it matches "Alice", not "Remote Speaker 1". Now re-detect "The other
      side" (any count): the card names the label that now carries Alice's voice, or says "the other
      side" when the count split her; it never names a remote speaker who is someone else. In the JSON,
      `echo_clusters[].matched_remote` holds only labels that exist in the segments.
      Then name the remote speaker "Sam" and Save; correct that row to "Tom" and name another remote
      speaker "Sam" in one Save. PASS: the card never says the echo matched "Tom" when it matched the
      new "Sam"; with the history ambiguous it says "the other side".

## Re-detect reuses the speaker analysis (#341) — added 2026-11-24

On this Mac. Use a recording of 45 minutes or more
with speech on "This side" (a public podcast on the remote side, never a real third party). Keep
Activity Monitor's Memory column on Parley open, and `log stream --predicate 'subsystem ==
"eu.fmasi.parley"' --level info | grep -i "speaker analysis\|Re-detect"` in a terminal.

- [ ] **RA-01 The first Re-detect shows its progress.** Open Rename Speakers…, set "This side" to 2,
      press Re-detect. PASS: the row reads "Splitting audio…" with a bar, then "Detecting
      speakers…" with a bar that fills smoothly (no stalls, the dialog stays responsive: scroll it,
      type in a name field), then "Regrouping voices…", then the rows rebuild. The log has one
      "speaker analysis prepared" and one "speaker analysis kept for the dialog". Note the time the
      timer showed.
- [ ] **RA-02 The second Re-detect only regroups.** Set "This side" to 3, press Re-detect. PASS: no
      "Splitting audio…" or "Detecting speakers…", only "Regrouping voices…"; it finishes in a few
      seconds (note the time against RA-01's); the log says "reusing the dialog's speaker analysis".
      Then "Other side" back to its earlier count twice in a row: the second gives the same rows as
      the first (same rows, same samples). Not "This side" for this: a re-detect there can flag lines
      `echo`, and the flag is one-way, so going back to 2 after 3 is not the transcript RA-01 started from.
- [ ] **RA-03 The other channel replaces it.** Re-detect "Other side" at its count. PASS: it splits
      and detects again (a full pass), and the log has "speaker analysis released" BEFORE that
      pass's "prepared". Parley's memory never shows two analyses' worth (about 0.36 GB per hour of
      audio) above what RA-01 left.
- [ ] **RA-04 Closing releases it.** Close the dialog (Cancel or the close button). PASS: the log
      says "speaker analysis released"; Parley's memory drops back by about the analysis' size.
      Reopen the dialog and re-detect: a full pass again (nothing outlives the dialog).
- [ ] **RA-06 A recording start releases it.** Re-detect "This side" once, leave the dialog open, start
      a recording from the menu. PASS: the log says "speaker analysis released (a recording
      started)" and Parley's memory drops by about the analysis' size; stop the recording, then a
      Re-detect in the still-open dialog runs a full pass and works.
- [ ] **RA-05 Cancel mid-analysis.** Start a Re-detect, press the row's Cancel during "Detecting
      speakers…", then close the dialog. PASS: nothing rewritten, and the log ends with the
      analysis released (or never kept), not "kept for the dialog" after the close.

## Never ask for an app (meeting sensing) — added 2026-12-16

Needs meeting sensing on (default), and a call app that triggers the island (Zoom, Teams, Meet in
Chrome…). Watch `config.json` (`cat "$HOME/Library/Application Support/Parley/config.json" | grep -A3 ignored`).

- [ ] **IA-01 Never ask from the island.** Start a call so the start offer shows. Open the chevron menu: it
      lists "Name it first…", "Not now", "Never ask for <App>" (this call's app) and "Turn off meeting
      detection…". Choose "Never ask for <App>". PASS: the island and the in-menu banner go at once, the
      menu-bar icon reverts, and `meeting_sensing_ignored_apps` in config.json holds that app's id.
- [ ] **IA-02 It stays quiet.** Leave the call and start a new one in the same app. PASS: no offer, no
      banner, no icon change. Relaunch Parley and repeat: still none.
- [ ] **IA-03 Other apps still offer.** Start a call in a different app from the list (for example Chrome
      after ignoring Zoom). PASS: it offers as usual, and its menu says "Never ask for <that app>".
- [ ] **IA-04 Stop offer survives.** With the app ignored, start a call in it and press Record from the
      menu-bar panel yourself. End the call and wait 30 s. PASS: the "Stop recording?" island appears for
      that app (ignoring never silences the stop offer). Press Keep recording or Stop.
- [ ] **IA-05 Listed in Settings.** Settings > General > Meeting Detection lists "Never ask for <App>" with
      a Remove button and the caption saying Parley never offers to record for it. With nothing ignored it
      reads "None. Choose "Never ask for…"…". Check the section fits without clipping.
- [ ] **IA-06 Remove restores, at once.** In a call in the ignored app, open Settings and press Remove (no
      Save needed). PASS: the start offer appears right away, the row is gone, config.json has `[]`. End
      the call, start another: it offers as usual.
- [ ] **IA-07 Save does not undo it.** Open Settings, then ignore an app from the island (or Remove one in
      Settings), change another setting and press Save. PASS: the ignored list in config.json is what
      the island/Remove last made it, not what Settings showed when it opened.
- [ ] **IA-08 Hand-edited list.** Quit, set `"meeting_sensing_ignored_apps": ["com.example.retired", 3]` in
      config.json, relaunch. PASS: nothing is ignored, Settings lists no app, the app launches normally,
      and after a Save the unknown id is still in the file.

## FluidAudio 0.18.7 (gotcha 108) — added 2026-12-16

- [ ] **FA-01 No download after the update.** Install over a 0.18.3 build with models cached. PASS: no
      Setup window at launch, `ls -la ~/Library/Application\ Support/FluidAudio/Models/*/` dates
      unchanged after a recording, and the diarizer's `.fluidaudio-revision` still reads `df2625ac…`.
- [ ] **FA-02 A real call, both sides.** Record a 10+ minute call (a chunk duration short enough for
      two or more chunks) with two or more remote speakers. PASS: compare the words at each chunk's
      start and end against the audio (`.m4a`) — none dropped or doubled at a chunk boundary — and
      the remote speakers are separated as usual. Note the "FluidAudio complete: … in Ns" line per
      chunk: ASR alone took about half again as long with the new resampler (measured under load on
      an M5 Pro); clearly more is a finding, above all on the M1 Air.
- [ ] **FA-03 Re-detect.** On that recording, Re-detect "Other side" at its count, then one more.
      PASS: both re-detects finish (no "prepared with different settings" error) and the second is
      the fast clustering-only pass.

## Transcribe an existing file (import) — added 2026-12-16

Use synthetic media only: `say -o /tmp/import-test.aiff "This is a test of importing a file into Parley."`, and a
screen recording without sound (`screencapture -v -V 3 /tmp/no-sound.mov`, no mic) for the refusal.

1. Idle → menu → **Transcribe a File…** → choose `/tmp/import-test.aiff`. The header shows "Reading the file…",
   "Transcribing…", then the completion notice and the rename dialog open. The day folder of TODAY holds
   `HHMMSS-import-test.json` (+ `.txt`/`.srt`) and `HHMMSS-import-test.m4a`, no `.wav`; `/tmp/import-test.aiff` is unchanged.
   `metadata.import.source_name` is `import-test.aiff`, `mode` `single_stream`. Auto-summary runs if configured.
2. Import a video with sound (convert the aiff: `avconvert --preset PresetAppleM4V720pHD -s /tmp/import-test.aiff -o /tmp/import-test.m4v`
   is fine, or any `.mov` with speech): same result.
3. Import `/tmp/no-sound.mov`: notification "Couldn’t Transcribe the File … has no audio track", the menu's error row says so,
   nothing is added to the day folder.
4. Import a copy of a Parley archive (`HHMMSS-name.m4a` from the recordings folder, copied to `/tmp`): `mode` `parley_archive`,
   lines tagged local and remote, the archive is stereo.
5. While recording, and while a transcription runs: the row is greyed with "Not while recording" / "Wait until the current
   transcription finishes".
6. Drag `/tmp/import-test.aiff` onto the open menu panel: it is imported as in 1 (skip if the panel closes on drag).
7. Import the same file again: a separate recording at its own time (`HHMMSS-import-test` with the new time); the first is
   untouched. A second drop while the first import runs is refused ("Wait until the current transcription finishes"). (Two
   imports in one second, `HHMMSS-import-test 2`, cannot be produced by hand: `ImportPlanTests.aTakenNameGetsANumber`.)
8. A video with two audio tracks (a screen recording with the mic on a separate track, or a `.mov` from QuickTime with two
   sources): both voices are in the transcript; `metadata.import.source_audio_tracks` is 2.
9. Start a long import (an hour or more of audio), then **Start Recording** while the header says "Preparing the audio…":
   the recording starts, a notification says the file was not transcribed, nothing `-<name>` is left in the day folder.
   Again during "Transcribing…": the recording starts, "Still Transcribing the File", and the import's completion notice
   arrives later without a rename dialog, its body ending "…so no summary was made and no rename dialog opened."; its
   transcript is in the day folder.
10. Open the naming dialog (Start Recording), then try **Transcribe a File…** or a drop: refused, "Not while a recording is
    being named".
11. During an import, **Quit**: "Stop transcribing the file and quit?" — Cancel keeps Parley and the import; Stop and Quit
    quits. Relaunch: no `HHMMSS-<name>.wav` left in the day folder, `~/Library/Application Support/Parley/import.json` gone.
    With a recording running beside a background import, **Quit** → Cancel: both keep going.
12. Import a file longer than 3 hours (`say` a short phrase, then `sox` or `afconvert` it looped past 3 h, or any long
    synthetic file): refused at once, "… is 3.x hours long; Parley transcribes files of up to 3 hours", nothing written.

## Ask your AI about your meetings: the MCP server (#152, PR 3) — added 2026-12-16

Synthetic recordings only. The server reads the app's library index, which Parley builds at launch and keeps
current while idle; before any index exists (Parley never ran on this Mac) every tool answers "Parley has no
meeting index yet".
Claude Code is the client here (`claude mcp add`); Claude Desktop, "no privacy prompt in the agent's name" and
the stamp in the transcript are the next section (device tests (b) and (c)).

- [ ] **MCP-01 Off by default.** Fresh Settings → Agents: the toggle "Let AI agents on this Mac read your
      meetings" is off, "Off. No agent can search or read your meetings through Parley." No snippet.
- [ ] **MCP-02 Turning it on asks first.** Toggle on: "Let agents read your meetings?" with the cloud, access
      log and "transmitted" sentences. Cancel: still off. Toggle again, Turn On: the snippets appear (the
      bundle's real path) and "Save to apply…" in orange until Save. Copy each: the clipboard holds exactly the
      text shown. From a `dist/` or translocated copy the section says "Move Parley to Applications first".
- [ ] **MCP-03 Connect Claude Code.** Paste the Claude Code snippet in Terminal (`claude mcp add --scope user
      parley -- /Applications/Parley.app/Contents/MacOS/Parley mcp`), then `claude mcp list`: parley is
      connected. In Claude Code, `/mcp` lists the seven tools, all read-only.
- [ ] **MCP-04 List, search, read.** Ask Claude Code to list your meetings, search a phrase you said, read a
      transcript page and a summary. PASS: ids look like `2026-12-16/140211-…`; quotes carry a line number, a time
      and a speaker; transcript text arrives between `<<MEETING-TEXT id=…>>` lines; a meeting with hidden lines
      says how many.
- [ ] **MCP-05 The toggle off refuses.** Settings → Agents, toggle off, Save. Without restarting the server, ask
      again: the tool answers "Agent access is off in Parley…Settings → Agents…", and nothing new is appended to
      the access log. Turn it back on and Save: the next request works.
- [ ] **MCP-06 The disclosure log.** `tail -n 5 ~/Library/Application\ Support/Parley/agent-access.jsonl`: one
      line per tool call of MCP-04, written before the answer, with `client` ("Claude Code"), `protocol`, `tool`,
      `kind` (metadata / excerpt / summary / transcript), meeting ids, line and hit counts, and NEVER the query or
      any text (grep the log for a word you searched: no match). `ls -l` shows `-rw-------`.
- [ ] **MCP-07 A log that can't be written returns nothing.** `chmod 400` the log file, ask for a transcript:
      the answer is "Parley could not record this read in its access log, so it returned nothing…", with no
      meeting text. `chmod 600` it back.
- [ ] **MCP-08 The server leaves the app alone.** With Parley running (and recording, once), start a session in
      Claude Code and call a tool. PASS: the menu-bar app is unaffected (no second icon, no window, no relaunch,
      the recording continues), `ls ~/Library/Application\ Support/Parley/instance.lock` unchanged, and
      `launchctl print gui/$UID/eu.fmasi.parley` still names the app's pid. Quit Parley: the server keeps
      answering (from the index); quit Claude Code: the `Parley mcp` process exits.
- [ ] **MCP-09 The entry point still starts everything else.** Launch from Finder; kill the app (`kill -9`) and
      watch the LaunchAgent relaunch it; `Parley transcribe`, `rename`, `summarize`, `download-models` still run.
- [ ] **MCP-10 Clean up.** `claude mcp remove parley --scope user`; toggle access off and Save.

---

## Agent access in the record (#152, PR 6): device tests (b) and (c) — added 2026-12-17

**For the owner, on a real Mac, with the installed build.** Synthetic recordings only (two `say` recordings are
enough; call them A and B). Agent access on (MCP-02), the index built (MW-01), Parley idle. Keep
`log stream --predicate 'subsystem == "eu.fmasi.parley" AND category == "library"'` running, and set:

```bash
DATA=~/Library/Application\ Support/Parley
disc() { python3 -c 'import json,sys;print(json.dumps(json.load(open(sys.argv[1]))["metadata"].get("disclosure"),indent=1))' "$1"; }
```

**(b) Two agents connect, search and read; the transcript gains the stamp**

- [ ] **AR-01 Before any read.** `disc <A.json>`: `transcript_transmitted` is `false` and there is no
      `agent_access`. The Meetings window's detail of A shows no "Read by an agent" line. Settings → Agents says
      "No agent has read your meetings yet." (with a fresh access log).
- [ ] **AR-02 Claude Desktop connects with no privacy prompt.** Add the Claude Desktop snippet (Settings → Agents),
      restart Claude Desktop, ask it to list your meetings and to search a phrase said in A. PASS: it answers
      with the quote, the speaker and the time; **macOS shows no privacy prompt at all** — none naming Claude,
      none naming Parley (no Documents, Desktop, removable-volume or microphone prompt); System Settings →
      Privacy & Security → Files and Folders has no new entry for Claude.
- [ ] **AR-03 The search stamps A.** Within a few seconds of AR-02's search, with Parley idle: `disc <A.json>`
      shows `"transcript_transmitted": true`, `"transcript_transmitted_to": ["agent (Claude Desktop)"]` (the
      name Claude Desktop reports) and `"agent_access": {"first_at": "<the time of the search, UTC>",
      "clients": [...], "kinds": ["excerpt"]}`. Every other key of the transcript is as it was (`diff` against
      a copy taken in AR-01 shows the `disclosure` block only). B, which was only listed, is unchanged: a
      listing is logged, never stamped. The log stream has "Agent access stamp: N log lines read, 1 transcripts
      stamped, 0 still owed": counts only, no name, no path.
- [ ] **AR-04 Claude Code reads the transcript.** Connect Claude Code (MCP-03) and ask it to read A's transcript
      and its summary. PASS: `disc <A.json>` now lists both agents in `clients` and in
      `transcript_transmitted_to`, `kinds` holds `excerpt`, `transcript` (and `summary` when A has one), and
      `first_at` is still AR-03's time. Ask for the transcript three more times: `stat -f %m <A.json>` does not
      change (rewritten once per new client or kind, not once per read).
- [ ] **AR-05 Where it shows.** Meetings window → A: the header says "Read by an agent: Claude Desktop, Claude
      Code, first on <date>." B has no such line. Settings → Agents: "Last read: Claude Code, today HH:MM ·
      1 meeting"; Show Access Log reveals `agent-access.jsonl`. The Agents tab shows the toggle, both snippets,
      the last-read line and its caption with nothing clipped and no scroll bar (the tab's height was
      estimated, not measured). `ls -l "$DATA"/agent-access*`: both files `-rw-------`.
- [ ] **AR-05b What is not marked yet is said.** Have an agent read a recording, then move that recording's day
      folder out of the recordings folder before Parley is idle (or point Settings at another folder). Open
      Settings → Agents. PASS: an orange line under the caption, "1 meeting an agent read is not marked in its
      transcript yet…", nothing clipped. Move the folder back, start and stop a short recording (a return to
      idle), reopen Settings: the line is gone and `disc` shows the stamp.
- [ ] **AR-06 A summary never un-says it.** With a local summary endpoint configured, run Summarize on A (or
      `Parley summarize -i <A.json>`). PASS: `disc` still has `transcript_transmitted: true`, both agents and
      `agent_access`, and now `summary_generated: true` with the local endpoint.
- [ ] **AR-06b A re-detect never un-says it.** Open A in the rename dialog (Rename Speakers…), press Re-detect on
      a channel of a long recording and, WHILE it runs, ask an agent that has not read A yet (or a third client)
      for A's transcript. When the re-detect ends: PASS: `disc <A.json>` has the new client in
      `agent_access.clients` and in `transcript_transmitted_to` (stamped during or right after the re-detect, never
      lost), with the earlier ones.
- [ ] **AR-06c A read during a summary is stamped when the summary ends.** With a slow local summary model, run
      Summarize on A and, while the summary runs, ask an agent that has not read A yet for A's transcript. PASS: within
      seconds of the summary's notification, `disc <A.json>` has the read, with no recording started or stopped
      in between.
- [ ] **AR-07 A read while Parley records is stamped afterwards.** Start a recording, ask an agent to read B's
      transcript while it records. PASS: the agent gets it (the log has the line), `disc <B.json>` is unchanged
      while Parley records and transcribes, the recording's `IO cycles` lines show no new overruns; within
      seconds of Parley returning to idle, B has the stamp.
- [ ] **AR-08 A read while Parley is not running is stamped at the next launch.** Quit Parley. Ask an agent to
      read a third recording C. PASS: answered from the index; `disc <C.json>` unchanged. Launch Parley: C has
      the stamp once the launch settles.
- [ ] **AR-09 A transcript written again says it again.** Quit Parley, restore A's AR-01 copy over `A.json`
      (`cp`), launch Parley. PASS: `disc <A.json>` has both agents and AR-03's `first_at` again.
- [ ] **AR-10 A renamed recording.** Have an agent read B, quit Parley before it stamps (or read while it
      records), rename B in the rename dialog ("Recording name"), let Parley return to idle. PASS: the renamed
      transcript has the stamp; no other recording of that day gained one.
- [ ] **AR-11 The stamp's memory is a cache.** Quit Parley, delete `"$DATA"/agent-access-stamps.json`, launch.
      PASS: no transcript changes (`stat -f %m` of A, B, C as before), and the file is back.

**(c) Toggle off: the next call is refused**

- [ ] **AR-12 Off refuses at once.** Settings → Agents, toggle off, Save. Without restarting either agent, ask
      each for a transcript. PASS: both answer "Agent access is off in Parley…Settings → Agents…" with no
      meeting text; `wc -l "$DATA"/agent-access.jsonl` is unchanged (a refused call is not a read); no
      transcript's `disclosure` changes; the stamps already written stay.
- [ ] **AR-13 On again.** Toggle on, confirm, Save: the next request works, is logged, and stamps as in AR-03.
- [ ] **AR-14 An index that is behind says so.** With the recordings folder on an external drive: unplug it, ask
      an agent to search a word nobody said. PASS: the agent reports that Parley could not reach the recordings
      folder and that the list may be incomplete, not "no meetings match". Plug it back in: the next answer has
      no such note.
- [ ] **AR-14b Files Parley could not read are not "not read yet".** Put `notes.json` (any content) and a broken
      `HHMMSS-x.json` ("not json") into a day folder, wait for the index (the Meetings window lists both under
      its problems, MW-11), and ask an agent to search a word nobody said. PASS: the agent says two files in
      the recordings folder could not be read as meetings and are not searchable, and does not say they are
      still being read or suggest trying again later; in the raw answer `index.unread_recordings` is 0 and
      `index.not_searchable_files` is 2. Remove both files: the next answer has no note.
- [ ] **AR-15 Clean up.** Remove the two agents' entries (`claude mcp remove parley --scope user`, the Claude
      Desktop JSON), toggle access off, Save.

---

## The Meetings window (#152, PR 4) — added 2026-12-16

Menu → **Meetings…** (above Open Recordings Folder). Keep `log stream --predicate 'subsystem == "eu.fmasi.parley" AND category == "library"'` running.
The window never changes a recording: after every step below, `ls -la` of the day folders shows the same files, sizes and dates (except where Rename… is used on purpose).

- [ ] **MW-01 First open builds the index.** (Since PR 5 the index is built at launch: move `library-index.sqlite` aside, relaunch
      Parley and open Meetings at once.) With no `library-index.sqlite` yet, open Meetings. PASS: the
      window opens at once, says "Building the meeting library — N of M recordings read" with the count rising about once
      a second, then lists the meetings by month, newest first; the footer ends "Search is up to date".
- [ ] **MW-02 Rows and paging.** With more than 100 recordings, scroll to the bottom. PASS: the next rows load; each row shows
      the name, the date and length, and the people ("Ana, Marc +2" or "3 speakers").
- [ ] **MW-03 Search as you type.** Type a word from a meeting, one letter at a time. PASS: results after a short pause, up
      to three lines per meeting with the word in bold, the summary excerpt when there is one; a word nobody said says
      "No meetings match "…"."; clearing the field brings the list back.
- [ ] **MW-04 Open on a hit.** Click a hit's line. PASS: the meeting opens on the Transcript tab, scrolled to that line,
      highlighted, the word in bold. Repeat with a hit near the END of a long (1 h+) meeting: it scrolls there too (the
      turn holding the line is at the top), not to the start.
- [ ] **MW-05 The detail.** Select a meeting with a summary. PASS: the Summary tab first; the header has the date, length,
      people, the quality line; a meeting with hidden (echo) lines says how many are hidden.
- [ ] **MW-06 Play from a line.** Click a line's time. PASS: playback starts at that line (not the chunk's start), carries
      on into the next chunk of a long recording; Stop stops it. A recording whose audio the storage limit removed says
      so and offers no Play; an old two-file (WAV pair) recording says playing from a line isn't supported for its
      format. Rename… stops playback. Delete a chunk's `.m4a` while it plays: playback stops and says it couldn't play.
- [ ] **MW-07 Recording pauses it.** With the window open and playing, start a recording. PASS: playback stops at once —
      the moment Start is clicked, before the timer appears; the new recording's first seconds (its `.m4a`, right
      channel) hold none of the old meeting's audio;
      the list stays, a "Recording now · mm:ss" row ticks at the top, the footer says updating is paused; Play is disabled
      with its reason. Stop: while transcribing it says so; back to idle, the new meeting appears without reopening.
- [ ] **MW-08 Rename… and back.** Rename… opens the rename dialog on that meeting; change its name, Save, return to the
      window. PASS: the list shows the new name and the same meeting stays selected.
- [ ] **MW-09 A changed file.** With a meeting selected, edit its transcript JSON by hand (a copy of a synthetic one), then
      click the window. PASS: the detail shows the file as it is now and says it changed since Parley last read it; the
      notice goes after the index re-reads it (a second or two).
- [ ] **MW-10 Folder unreachable.** Point the recordings folder at an external drive, open Meetings, eject the drive, click
      Try Again. PASS: "Recordings folder not answering — last read at …" (or "Recordings folder not found" with
      Open Settings…), the last list stays; never "No meetings". Reconnect, Try Again: the banner goes.
- [ ] **MW-11 Skipped and unreadable files.** Put `notes.json` (any content) and a broken `HHMMSS-x.json` into a day folder;
      open Meetings. PASS: "1 file skipped" and "1 recording could not be read", Show… lists both with their reason,
      Reveal in Finder selects each file.
- [ ] **MW-11b Not read, nothing reading.** Make a day folder unreadable (`chmod 000`) after the index listed it, add a
      recording, open Meetings with no other meeting listed. PASS: "N recordings haven't been read yet." with Try Again —
      never "Reading … 0 of N" once no pass runs. Restore the permission, Try Again: it reads.
- [ ] **MW-12 Reveal in Finder.** On a meeting: Finder opens with its `.json` selected.
- [ ] **MW-13 Cost on a MacBook Air M1.** Leave the window open on an idle Mac for 10 minutes (index current). PASS: Activity
      Monitor shows Parley's idle wake-ups unchanged from the window closed (no timer runs once the index is current);
      record the figure in the PR. Opening the window on a 1,000-meeting library lists within a second.

## Keeping the library current (#152, PR 5) — added 2026-12-17

The index is built at launch and follows every change without the window. Keep
`log stream --predicate 'subsystem == "eu.fmasi.parley" AND category == "library"' --level info` running: a pass logs
"Library reconcile: N read, …", the folder watcher "Library watcher: watching …" / "Library watcher: stopped".
The three owner device tests of the spec (§6: (a), (d), (f)) come first.

- [ ] **LC-a Recording with the library busy (spec (a)).** Move `library-index.sqlite` aside, relaunch, open Meetings while
      the first build runs, then record 35 minutes with the window open. PASS: "Library watcher: stopped" at the moment
      Start is clicked, before the timer appears; no "Library reconcile" and no "Library watcher: watching" line until the
      recording's transcript is written; the footer says updating is paused; the recording's `IO cycles` stop-summary lines
      show no new overruns and its `.diag.jsonl` (if any) no `ioOverrun` event. Back to idle: ONE reconcile, the watcher
      watching again, the new meeting listed without reopening the window.
- [ ] **LC-d Every launch path (spec (d)).** (1) Launch from Finder: within a few seconds of the menu-bar icon, without
      opening Meetings, a "Library reconcile" line (move the index aside first to see it build). (2) `kill -9` Parley while
      idle: the LaunchAgent relaunches it and the index is reconciled again (one line). (3) A Sparkle update relaunch
      (or `open` a newer build): same. (4) Each CLI subcommand (`transcribe`, `rename`, `summarize`, `download-models`,
      `rename-gui` on a synthetic transcript) runs as before, logs no "Library" line from the CLI process, and leaves
      `library-index.sqlite`'s modification time unchanged. (5) A launch that re-attaches a running recording (kill -9
      during a recording): no reconcile until that recording is transcribed.
- [ ] **LC-f Unplug the recordings drive (spec (f)).** Recordings folder on an external drive, index current. Eject it.
      PASS: Meetings keeps every row and says the folder is not reachable (never "No meetings"); a wake from sleep while
      it is out logs one reconcile ending unreachable and removes nothing. Plug it back in: the mount alone (no click)
      runs a reconcile, the banner goes, and "Library watcher: watching …" is logged again; then rename a transcript in
      Finder on that drive: the list follows within about 3 seconds.
- [ ] **LC-01 Changes made outside Parley.** Window open, Parley idle: in Finder, rename `HHMMSS-x.json` to `HHMMSS-y.json`
      (its `.m4a` too), then copy a synthetic transcript into a day folder, then delete it. PASS: each shows in the list
      within about 3 seconds, one pass per batch, logged with the day folder only (no full pass).
- [ ] **LC-02 Every in-app writer.** Window closed. Rename a speaker (rename dialog Save), Re-detect, rename a session from
      the dialog, let an auto-summary finish, Stop a recording with a name typed during it. PASS: after each, a
      "Library reconcile" line within a second or two (one day folder), and opening Meetings shows the change at once.
- [ ] **LC-03 Another recordings folder.** Settings → change the recordings folder, Save. PASS: one reconcile of the new
      folder, the watcher moves to it ("watching" with the new path), and Meetings lists the new folder's meetings.
- [ ] **LC-04 Skipped files are counted.** Put `notes.json` in a day folder, Parley idle. PASS: within about 3 seconds the
      footer says "N meetings · 1 not searchable" (never "up to date"), the banner names the skipped file; while
      recording the paused footer does not count it as a recording "to read".
- [ ] **LC-06 A day that did not answer stays said.** Meetings open. `chmod 000` one day folder, click Try Again: "not
      answering". Rename a speaker in a meeting of ANOTHER day. PASS: the log shows a full pass (not one day folder) ending
      unreachable, the banner stays — never "up to date" while that folder is unread. Restore the permission, rename again:
      the banner goes without a click, the footer says up to date.
- [ ] **LC-05 Idle cost on a MacBook Air M1.** Parley idle, Meetings closed, index current, 10 minutes. PASS: Activity
      Monitor's idle wake-ups for Parley are unchanged from before this PR (the FSEvents stream is silent when nothing
      changes; no timer).

## Speaker memory: voice-print extraction and calibration (#68, PR B) — added 2026-12-16

Since 2026-12-17 the recording pipeline makes the prints (spec §4.9); the recogniser and the dialog are
later PRs, so nothing is named or shown yet. What to check by hand:

- [ ] **SM-B1 Off: nothing changed for a recording.** With no `speaker_memory` key in config.json (or
      `"off"`): record a short call, Stop, open the rename dialog, Re-detect one channel. PASS: as before.
      The log has no "Speaker prints:" line, no `voices/` folder appears under
      `~/Library/Application Support/Parley`, and the transcript has no `speaker_recognition` key.
      (Every diarization pass goes through `SpeakerModelGate`; with no embedding in flight it must not
      slow or block one.)
- [ ] **SM-B4 On: a recording's prints are kept, unnamed.** Set `"speaker_memory": "on"` in config.json,
      relaunch. Record a call of a few minutes with both sides speaking, Stop. PASS: the log has
      "Speaker prints: N row(s) of this recording kept unnamed" (N = the speakers with 10 s of clean
      speech); `voices/voiceprints.bin` exists, mode 0600, and is not readable text; the transcript's
      `metadata.speaker_recognition` holds `ref` and nothing else; while it recorded, `session.json`
      had no key it did not have before. Each chunk logs "Chunk N speaker prints: R row(s), S span(s)
      in X ms": note X (expected under a second per 30-minute chunk), and that Stop to "Complete"
      takes no longer than with it off.
- [ ] **SM-B5 On, with `mic_echo_cancel` on, on speakers.** The same call played through the Mac's
      speakers. PASS: as SM-B4, and each chunk's echo-cancellation line comes before its
      "Chunk N speaker prints:" line (the mic row's print is made from the cleaned copy).
- [ ] **SM-B6 On: a re-detect replaces that channel's prints.** After SM-B4, Re-detect "This side" at
      another count. PASS: it finishes as before, with no second "FluidAudio diarization starting"
      beyond the re-detect's own, and no "did not complete" line from "Voice prints".
- [ ] **SM-B7 Unnamed prints go after their days, at launch, also when off.** After SM-B4 note the
      size of `voices/voiceprints.bin`. Set `"speaker_memory_pending_days": 1` and
      `"speaker_memory": "off"`, quit, and launch again a day later. PASS: within a few seconds of the
      launch the file is smaller (the old recording's rows are gone) with no recording made; the launch
      is not slower, and no "did not complete" line from "Voice prints". On a Mac (or user account)
      that never turned speaker memory on: `ls ~/Library/Application\ Support/Parley/voices` says
      "No such file or directory" before and after a launch, and no Keychain prompt appears.
- [ ] **SM-B8 Off: a re-detect marks the channel, and opens no store.** After SM-B4 set
      `"speaker_memory": "off"`, relaunch, open that recording and Re-detect "This side". PASS: the
      transcript's `metadata.speaker_recognition` now has `"stale_tracks": ["local"]`, the modification
      date of `voices/voiceprints.bin` did not change, and the re-detect is as fast as before. Turn
      speaker memory on again and Re-detect "This side" once more. PASS: `stale_tracks` is gone.
- [ ] **SM-B2 The calibration repeats.** `bash scripts/fetch-speaker-calibration-fixtures.sh`, then
      `PARLEY_SPEAKER_CALIBRATION=fixtures/speaker-calibration bash scripts/swift-test.sh SpeakerMemoryCalibration`.
      PASS: `fixtures/speaker-calibration/results/scores.md` gives the constants of
      docs/benchmarks/2026-12-speaker-memory-calibration.md (auto 0.68, suggest 0.48). Run it again
      whenever `Repo.diarizer.revision`, the embedding model files or `SpeakerPrintExtractor.recipeVersion`
      change: each voids every stored print and every threshold.
- [ ] **SM-B3 M1 Air (owed).** The cost part alone, on the Air, both ways:
      `PARLEY_SPEAKER_CALIBRATION_PARTS=cost` and again with `PARLEY_SPEAKER_COST_UNITS=neural_engine`.
      Record the times and the peak next to the M5 Pro's in the report (0.85 s on a loaded diarizer;
      1.5 s and a 692 MB peak on the GPU from nothing loaded, 1.7 s and 114 MB on the Neural Engine).

## Speaker memory: the rename dialog and Settings → Voices (#68, C1 + C2) — added 2026-12-26

Nothing is recognised yet (`SpeakerMemoryPolicy.calibration` is nil): every check below expects
**suggestions only** ("Sounds like:"), never a pre-filled name or "Recognised by voice". Made-up names in
notes; the numbers asked for go in the PR description, never a name.

- [ ] **SM-C1 Off: nothing new.** No `speaker_memory` key, and the opt-in already answered Not Now
      (`defaults read eu.fmasi.parley speaker_memory_consent_asked` is 1). Open the rename dialog of a
      recording, Save names. PASS: no "Checking the voices…" line, no Sounds like / This is me, the
      transcript's `speaker_recognition` is as before (none, or `ref` only), and `voices/voiceprints.bin`'s
      modification date (if it exists) did not change.
- [ ] **SM-C2 The opt-in is asked once.** Fresh account, or `defaults delete eu.fmasi.parley
      speaker_memory_consent_asked`, `speaker_memory` off. Save a real name in the dialog. PASS: "Remember
      these voices?" with the spec's text and the "For now Parley only suggests…" line; Return chooses
      Not Now; nothing is saved to the store; the next Save does not ask again. Repeat the reset and choose
      Remember Voices: config.json has `"speaker_memory": "on"`, Settings → Voices lists the people just
      named within a few seconds (read from the archive), and the transcript's `speaker_recognition` has a
      `ref`.
- [ ] **SM-C3 Suggestions in the next call.** With speaker memory on, two people and yourself named in
      one real call (tick This is me on your mic row). In the next call with them, open the dialog. PASS:
      "Checking the voices Parley knows…" shows briefly and the dialog is usable meanwhile; each known
      person's row shows "Sounds like: <name>"; no field is filled by itself; your mic row is not offered a
      remote person heard on the remote channel. Report per row (from `speaker_recognition.speakers`
      after Save): decision, score, runner-up when there is one, outcome.
- [ ] **SM-C4 Correcting.** On a suggested row, type another name and Save. PASS: that row's
      `outcome` is `corrected`; in a third call the suggested person is still offered, never pre-filled.
- [ ] **SM-C5 Echo voice.** A call played through speakers with an echo voice found (#244). PASS: its
      card shows the echo notice and "Not remembered: this looks like the other side's voice."; no This
      is me on it; naming it does not add a person in Settings.
- [ ] **SM-C6 After a re-detect.** Re-detect "This side" with names typed (the #359 checklist passes as
      before: kept names, Suggested:, the unsaved-names prompt). PASS: the re-detected rows are checked
      again (the line shows again), the other side's suggestions stay, and the log has no
      "FluidAudio diarization starting" or "speaker analysis prepared" line beyond the re-detect's own when
      the dialog opens, after the re-detect, or at Save. Note the process footprint with the dialog's
      speaker analysis held, before and after the check.
- [ ] **SM-C7 Settings → Voices.** PASS: the people (You first), recordings and last heard; Rename… to a
      new name renames; to an existing name asks "Merge … into …?" first; Forget removes the person at
      once (no Save needed) and the transcripts keep their names; Forget Everyone… asks, then
      `voices/voiceprints.bin` is gone and the list is empty.
- [ ] **SM-C7b Rename onto a saved name: two alerts in a row.** In Settings → Voices, Rename… one
      person to another saved person's name and press Rename. PASS: the rename sheet closes and the
      "Merge … into …?" alert appears (not swallowed by the first one closing); Cancel leaves both
      people; doing it again and confirming leaves one person with both recordings. Repeat with a name
      saved from the rename dialog while Settings was open: the merge is still asked.
- [ ] **SM-C7c Unattributed lines.** In a recording with a "Remote Unknown" row, name it (say "Bob")
      and Save, with speaker memory on. PASS: no "Bob" appears in Settings → Voices; Learn from Earlier
      Recordings does not add him either; a "Local Unknown" row never offers This is me.
- [ ] **SM-C7d A re-detect, then Save at once.** Re-detect "This side" and, as soon as the rows come
      back, try Save. PASS: Save stays disabled while "Checking the voices…" shows, then works; the
      saved row's person (if any) gets no print from the old grouping.
- [ ] **SM-C7e An older Settings copy never turns it off.** Speaker memory off: open Settings on the General tab
      and close it. Turn speaker memory on from the rename dialog (Remember Voices). Open Settings again, stay off the
      Transcription tab, change any setting and Save. PASS: `speaker_memory` is still `on` in config.json, and the
      Transcription tab's toggle shows on. Then turn the toggle off and Save: `off`.
- [ ] **SM-C8 The back-fill.** Speaker memory on and saved, Parley idle: Learn from Earlier Recordings.
      PASS: "Learning from earlier recordings… N of M", then counts; Stop stops it within a recording; a
      recording started meanwhile stops it ("Stopped: Parley is recording…") and Start goes on where it
      was. Note its time and the memory peak on the M1 Air.
      With the Rename Speakers window open: PASS: it does not start ("Close the Rename Speakers window
      first…"). Forget a person while it runs: PASS: it stops first, and the person does not come back.
      A Save whose rows could not be read (Save while a recording runs, from a past recording): PASS:
      one notification "Some voices not saved yet", and Settings shows no new recording for them.
- [ ] **SM-C9 A store that cannot be opened.** Delete the Keychain item `eu.fmasi.parley.voiceprints`
      (Keychain Access) with the file there. PASS: the dialog says "Known voices weren't checked: saved
      voices could not be opened…", Settings says "Saved voices could not be opened. Forget everyone to
      start again.", the file is untouched until Forget Everyone…, after which it starts again empty.
- [ ] **SM-C10 Learning fails, the names stay.** With the store unreadable (SM-C9), name a row and
      Save. PASS: the names are in the transcript, one notification "Voices not saved".

## Safety gates: re-detect, temp scratch, synced folder (perf/safety-gates) — added 2026-12-19

Re-detect and an import decode GBs of audio and must never compete with a live capture on an 8 GB Mac; a killed
run must not leave its decoded audio behind; a recordings folder that iCloud or another service syncs uploads the
meetings off the Mac. Gotchas 116 and 117. The "synced folder" items need a Mac with iCloud Drive's
"Desktop & Documents Folders" on (System Settings → Apple Account → iCloud → Drive), or a Dropbox / Google Drive
folder under `~/Library/CloudStorage`.

- [ ] **SG-01 Re-detect is disabled while recording.** With a finished recording (a few minutes is enough),
      open Rename Speakers for it from the menu, leave the dialog open, and start a recording from the menu.
      PASS: within a second the dialog's Re-detect buttons are greyed out, a line above them says
      "Not while recording — a re-detect needs a lot of memory and could disturb the recording.", the tooltip
      says the same, and the recording starts and runs normally. Stop the recording: after the finish the
      line says "Wait until the recording has been transcribed." and goes away once the menu says Ready.
- [ ] **SG-02 A running Re-detect is stopped by a recording.** Open a long recording (30 min or more) and press
      Re-detect on a channel. While it shows "Splitting audio…" or "Detecting speakers…", start a recording.
      PASS: the recording starts at once (no delay compared with SG-01), the Re-detect spinner stops, the
      dialog says "Re-detect was stopped because a recording started. Run it again once the recording is done.",
      the transcript is unchanged (modification date of the `.json`), and the log has "Re-detect stopped: a
      recording started". After the recording, Re-detect works again.
- [ ] **SG-03 An import is refused while recording.** Start a recording. PASS: "Transcribe a File…" in the
      menu is greyed out with "Not while recording", and dropping a file on the menu panel does nothing.
      Then (the rule that stays, #389): start "Transcribe a File…" on a long file from idle and press Record
      while it prepares its audio. PASS: the recording starts at once and Parley says the file was not
      transcribed and can be imported again.
- [ ] **SG-04 A synced folder warns in Setup.** On a Mac where the default `~/Documents/Recordings` is synced:
      reset onboarding (`defaults delete eu.fmasi.parley onboardingCompleted`, quit, relaunch) so Setup shows.
      PASS: under Recording Folder a box says "The recordings folder is synced to iCloud" with "Choose
      Another Folder…" and "Keep This Folder"; choosing a folder in your home folder (not Desktop or
      Documents) makes the box go away; no recording was moved.
- [ ] **SG-05 A synced folder warns in Settings and the menu, and Keep is remembered.** Set the folder back to
      one under Documents in Settings → General → Recordings. PASS: the same box appears there at once. Save,
      open the menu: the box is at the top of the menu. Press "Keep This Folder" in the menu: it goes away,
      `accepted_synced_recordings_folder` in config.json holds that path, and it does not come back at the
      next launch. Choose a different synced folder: it warns again.
- [ ] **SG-06 A synced folder warns at launch.** With the folder under Documents and nothing kept
      (`cfg accepted_synced_recordings_folder '""'` after quitting), launch Parley. PASS: a notification
      "The recordings folder is synced to iCloud" arrives once, and the menu has the box. Repeat with a folder
      under `~/Library/CloudStorage/<provider>/`: the title says "synced by a cloud service". A folder outside
      all of these (for example `~/Recordings`) shows nothing in any of the places.
- [ ] **SG-07 The temp sweep after a killed import.** Quit Parley. In `$TMPDIR` (`echo $TMPDIR`) make three
      stand-ins older than the next launch: `head -c 50000000 /dev/zero > $TMPDIR/fluidaudio-streaming-$(uuidgen).raw`,
      `head -c 20000000 /dev/zero > $TMPDIR/test_split_mic.wav`, and one that must stay: `head -c 1000 /dev/zero > $TMPDIR/keepme.wav`
      (also `touch -t 202601010000` them so they are surely older). Better, for the real thing: start "Transcribe a
      File…" on a 2-hour file and `kill -9` Parley during "Transcribing…", then look in `$TMPDIR` for a
      `fluidaudio-streaming-*.raw`. Launch Parley. PASS: the two scratch files (and the real `.raw` if you killed
      an import) are gone within a few seconds, `keepme.wav` is still there, the log has "Temp sweep: removed N
      decoded-audio scratch item(s)", and nothing in the recordings folder changed (the import's own work files
      are removed by the import sweep, "An import left unfinished by the last run").
- [ ] **SG-08 The sweep waits for a run that makes scratch.** Start `/Applications/Parley.app/Contents/MacOS/Parley transcribe <a long file>`
      in Terminal, then launch the app. PASS: the log has "Temp sweep: another run is using scratch" and no
      "Temp sweep: removed" line, and the CLI's `fluidaudio-streaming-*.raw` is still in `$TMPDIR`. Run it
      again after the CLI ends: the sweep runs. The same holds for a dev build or `just ci` running its
      tests while you relaunch the app with `python3 scripts/dev.py` (a long-lived `Parley mcp` does not hold
      it: with only that running the sweep still runs).
- [ ] **SG-09 A recording that starts at the very end of a Re-detect.** Hard to hit by hand; if the dialog
      shows "Re-detect was stopped because a recording started", the transcript's `.json` modification date
      must be unchanged. If the Re-detect finished first, the dialog shows its normal result and no "stopped" line.

## Models at rest: the idle footprint — added 2026-12-19

On this Mac, then on the M1 Air (the target). A release build (`python3 scripts/dev.py`). Use a 30-minute
recording with speech on both sides (a public podcast or YouTube talk on the remote side, never a real third
party). Keep `log stream --predicate 'subsystem == "eu.fmasi.parley"' --level info | grep -E "released|waits for|Memory pressure|Library reconcile"`
running, and read Parley's footprint with `footprint -p $(pgrep -x Parley) | head -3` (the "phys_footprint" line;
Activity Monitor's Memory column is the same number). Note each number in the PR.

- [ ] **MR-01 After a recording, GPU (the default).** `diarization_compute_units` absent or `"gpu"`. Note the
      footprint before Record (idle, freshly launched). Record 30 min, Stop, wait for the transcript. PASS: the log
      has "FluidAudio model released (the pipeline is idle)", "VAD model released" and "Diarization models released"
      right after the last chunk; the footprint 1 min, 10 min and 61 min after the transcript is written is within
      about 150 MB of the idle number, and the same at 10 and 61 min (before this change it stayed up by the models
      for 60 min, the diarizer's for good). The transcript reads as it does on main (same speakers, no
      `asr_failed` / `diarization_failed`).
- [ ] **MR-02 The same on the Neural Engine.** `cfg diarization_compute_units '"neural_engine"'`, relaunch, repeat
      MR-01. PASS as MR-01. Note the three numbers beside MR-01's.
- [ ] **MR-03 Between chunks.** During MR-01, at about minute 18 (after the first chunk's transcription, before the
      second's rotation), note the footprint. PASS: "released (the pipeline is idle)" lines after the first chunk,
      the footprint back near the idle number until the next rotation, and the second chunk transcribes normally
      (its reload took under a second in the log's timestamps).
- [ ] **MR-04 Rename dialog.** Open Rename Speakers… on the MR-01 recording, Re-detect "Other side" at its count.
      PASS: after the rows reload the log says "Diarization models released (the re-detect ended)"; a second Re-detect
      works; closing the dialog logs "(the rename dialog closed)" (or nothing more when the models were already
      released) and the footprint goes back to the idle number plus at most the kept speaker analysis until then.
- [ ] **MR-05 The recording dot.** While recording, open the menu bar panel and the Meetings window. PASS: the red dot
      fades down and back up about once a second in both (soft, not a blink), and fades back to full when the
      recording stops. With the panel closed during a recording, `top -pid $(pgrep -x Parley) -stats cpu -l 5` shows
      Parley's CPU no higher than before the change (note both).
- [ ] **MR-06 Memory pressure.** With the rename dialog open after a Re-detect (models held), run
      `sudo memory_pressure -S -l warn` in a terminal. PASS: the log says "Memory pressure: releasing the loaded
      speech models" and the models are released; the dialog's next Re-detect works.
- [ ] **MR-07 The library on the return to idle.** With the Meetings window closed, Record 1 min, Stop.
      PASS: the log stream above shows ONE "Library reconcile: … read" line after the transcript is written, not
      two back to back (before this change); the new recording is in the Meetings window when you open it.

## Thermal and Low Power Mode, and the profiling tools (perf/thermal-and-profiling) — added 2026-12-19

Install with `python3 scripts/dev.py` (a release build). Keep a log stream open:
`/usr/bin/log stream --predicate 'subsystem == "eu.fmasi.parley"' --level info | grep -E "Processing conditions|Chunk|Library"`.
Synthetic speech only (`say`, or the AMI file played through the speakers). Low Power Mode: System Settings → Battery
(or `sudo pmset -a lowpowermode 1`, and `0` to undo).

- [ ] **TP-01 Low Power Mode, two chunks at once.** Turn Low Power Mode on. The log says "Processing conditions:
      thermal …, Low Power Mode on". Set `"chunk_duration_minutes": 10` in config.json, relaunch, record with speech
      throughout and Stop about 15 s after the log says "Chunk 0 processing started" (just past 10 min). PASS: while the first chunk is still processing at the Stop, the menu shows "Low Power
      Mode: transcribing one part of the recording at a time." until the second chunk starts; the log's "Chunk 1
      processing started" comes after "Chunk 0 processing complete"; the transcript has both chunks' words, no
      `asr_failed`; the line is gone afterwards. Note the Stop-to-transcript time.
- [ ] **TP-02 The same with Low Power Mode off.** Repeat TP-01 with it off. PASS: the two chunks' "processing
      started" lines overlap as before, no menu line. Note the Stop-to-transcript time beside TP-01's.
- [ ] **TP-03 Low Power Mode and the Meetings list.** With Low Power Mode on, record 1 min and Stop. PASS: the
      Meetings window shows the new recording (the index ran, in the background), no "waits" line in the menu.
- [ ] **TP-04 A heavy re-detect in Low Power Mode.** On a recording of an hour or more, Re-detect "This side" at 2 with
      Low Power Mode on, then off. PASS: both finish with the same speakers; note both times. Low Power Mode may take
      longer; the dialog never stalls.
- [ ] **TP-05 Heat, if it happens.** During TP-01 on the MacBook Air, or any long recording on it, watch for
      "Processing conditions: thermal serious" (or critical). If it shows: the menu's line names the heat while a
      chunk waits ("The Mac is hot: …"); a recording stopped while hot still appears in the Meetings window at once;
      the menu may say "the Meetings list’s full check waits until it cools down (10 minutes at most)" and the
      Meetings window shows the thermometer banner, both gone after "thermal nominal/fair" or 10 minutes. Note whether
      it happened at all and the longest stretch it lasted.
- [ ] **TP-06 Footprint sampler on the M1 Air.** `python3 scripts/footprint-sampler.py -i 2 --thermal -o
      ~/Desktop/tp06.csv` during: 5 min idle after a fresh launch, a 30-min recording and its processing, a Re-detect.
      PASS: the CSV has a row every ~2 s, the helper's columns are empty while idle, and the summary prints idle /
      peak / lifetime peak for both. Note idle, peak during processing, re-detect peak, and `sysctl vm.swapusage`
      before and after (docs/profiling.md §6).
- [ ] **TP-07 Signposts.** `xcrun xctrace record --template 'Time Profiler' --instrument 'os_signpost' --attach Parley
      --time-limit 600s --output ~/Desktop/tp07.trace`, then record 2 min and Stop. PASS: Instruments' os_signpost
      lane under `eu.fmasi.parley` / `performance` shows `chunk`, `transcribe`, `diarize`, `vad`, `archive`,
      `finalize` (and `library-pass`); their arguments are numbers only, no names or text.
- [ ] **TP-08 Neural Engine vs GPU on the Air.** docs/profiling.md §6's `diarization_compute_units` recipe, three
      runs each. Note median time and peak footprint per value, and whether the speakers agree.

## Summarize / Regenerate in the Meetings window; one space in names — added 2026-12-19

A release build (`python3 scripts/dev.py`). Use recordings of public audio or `say`, never a real third party.
Keep `log stream --predicate 'subsystem == "eu.fmasi.parley"' --level info | grep -iE "summary|library"` running.

- [ ] **MS-01 Summarize, local endpoint.** Summary set to your LM Studio endpoint (`http://localhost:1234…`, read
      `~/.lmstudio/SHARED-USE.md` first). Meetings → a meeting with no summary → Summary tab. PASS: "No summary for this
      meeting." with **Summarize** under it and "Written by your model on this Mac (localhost:1234)."; click: a spinner
      and "Summarizing…", then the summary shows in the tab; the list's row and a search for a word of the summary find
      it; the transcript's `metadata.disclosure` says `summary_generated: true`, `summary_endpoint: "local (localhost:1234)"`,
      `transcript_transmitted: false`.
- [ ] **MS-02 Remote endpoint is named before anything is sent.** Point Summary at a remote OpenAI-compatible endpoint (a
      test key). PASS: under Summarize, "Sends this meeting’s transcript to <host>, your summary endpoint." (host only: no
      path, no key); clicking asks first, "Send this transcript to <host>?" — Cancel sends nothing (the transcript's
      `metadata.disclosure` unchanged); Send and Summarize runs; after it, `transcript_transmitted_to` lists
      `remote (<host>)`, and a second Summarize/Regenerate of THAT meeting to the same host no longer asks as a first send.
- [ ] **MS-03 Regenerate keeps the old summary.** On a meeting with a summary, **Regenerate Summary…**. PASS: a dialog
      "Regenerate this summary?" saying the current summary is kept beside the transcript (and the host, when remote);
      Cancel changes nothing; Regenerate writes a new summary, and the day folder holds
      `<id>-summary.previous-<date>.md` with the old text, byte for byte. Regenerate again: a second backup, the first
      untouched. The Meetings list shows no extra meeting and no "skipped" file.
- [ ] **MS-04 The backup moves with a rename.** Rename… that meeting (new name). PASS: the backup is renamed with the
      session (`<new id>-summary.previous-….md`), nothing left under the old name.
- [ ] **MS-05 Off with a reason.** Settings → Summary off; then Apple Intelligence chosen; then no endpoint. PASS: the
      button is disabled each time with one line naming Settings → Summary, and **Open Settings…** beside it opens Settings.
- [ ] **MS-06 Failure is said.** Stop LM Studio (or set a wrong port), Summarize. PASS: "Summary failed: Couldn’t reach the
      summary endpoint — is your model server running?" under the button; the old summary (if any) is unchanged, no
      backup was made; the button works again once the server is back.
- [ ] **MS-07 Only while idle, one at a time.** Start a Summarize on a long meeting, then select another meeting. PASS:
      its button is disabled, "Another meeting’s summary is being written."; close and reopen the Meetings window while
      it runs: still "Summarizing…" / still refused elsewhere. Start a recording: every Summarize button is disabled with
      "Summarizing waits until Parley has finished recording or transcribing." (the running one still finishes). Quit
      during a run: Parley quits at once (it does not wait, as for the auto-summary); after relaunch the transcript's
      disclosure says it was sent (remote) and the old summary is intact (no backup, or a backup and the old summary
      byte-identical).
- [ ] **MS-11 A recording's own summary comes first.** Record 30 s, Stop; while its rename panel is up (or waiting
      behind another), open Meetings on that recording. PASS: Summarize is disabled, "This recording is still being
      finished or summarized. Try again in a moment."; also while a Re-detect runs in that panel; once the panel closes
      and its auto-summary has run, Regenerate Summary… is offered.
- [ ] **MS-08 Model Updates wording.** Settings → Transcription → Model Updates, Check Now. PASS: "Up to date (…). Hugging
      Face has added Encoder_v2.mlmodelc, which this version of Parley doesn’t use. Nothing to do." No Re-download button.
- [ ] **MS-09 One space in new names.** A calendar event titled "Ana / Ben sync" (or type that name in the naming dialog),
      record 20 s, Stop. PASS: the files are `HHMMSS-Ana Ben sync.*` (one space). Rename it to "x  y" in the rename dialog:
      `HHMMSS-x y`. An OLD recording whose name has two spaces: the Meetings list, its detail and Rename Speakers…'s
      picker show one space; opening its rename dialog and saving without touching the name renames nothing (`ls`).
- [ ] **MS-10 Import.** Transcribe a File… on `ana / ben  sync.m4a` (a `say` clip; `/` typed as `:` in Finder). PASS:
      the recording is `HHMMSS-ana ben sync`.


## Dependency bump: Sparkle 2.10.1 → 2.11.0 (deps/bump-2026-12) — added 2026-12-19

FluidAudio (0.18.7) and SettingsAccess (2.1.0) were already at their latest release; only Sparkle moved
(Package.swift's floors were raised to what is resolved). Sparkle 2.11's changes that reach Parley: the
installer finds the app to replace by its `CFBundleName` and bundle identifier, no longer by the file name on
disk (its #2953), and an update check started from a status item now activates the app (its #2950).

- [ ] **DB-01 Real update flow (owner).** With 0.13.0-beta.1 installed in /Applications, publish a test build of
      this branch through the real appcast flow (`release.sh`, a throwaway pre-release or `scripts/sparkle-dryrun.sh`)
      and use Check for Updates… in the menu. PASS: the update window comes to the front (not behind other
      windows), the download verifies and installs, Parley relaunches as the new version
      (`defaults read /Applications/Parley.app/Contents/Info.plist ATGitDescription`), and Microphone, System
      Audio Recording and Calendar are still granted (no prompt, no repair window).
- [ ] **DB-02 Renamed app.** Rename the installed app to `Parley copy.app` (or move it to ~/Applications), then
      repeat DB-01. PASS: the update replaces that copy in place, under its name, and it relaunches; nothing new
      appears in /Applications.
- [ ] **DB-03 No update while recording.** Start a recording, then Check for Updates… with a newer build on the
      feed. PASS: as before the bump: the update prompts and never installs or relaunches by itself while the
      recording runs; the recording's transcript is complete after Stop.
- [ ] **DB-04 Tampered archive.** During `scripts/sparkle-dryrun.sh`, before clicking Install, append one byte
      to the newer zip it serves on localhost (`printf x >> <the zip>`). PASS: Sparkle refuses the update (signature error) and the installed
      app is untouched.

## Re-detect at a stated count finds fewer (#407) — added 2026-12-21

On this Mac, release build. `log stream --predicate 'subsystem == "eu.fmasi.parley"' --level info |
grep -i "Re-diariz\|Diarizer clustering"` in a terminal. RD-01 is the owner's own call (it stays on
this Mac); RD-02–RD-04 use a public podcast or `say` voices on the remote side, never a real third party.

- [ ] **RD-01 The call that found 2 of 4 (owner).** Open the 62-minute call from the picker, set "Other
      side" to **4**, press Re-detect. Measure: the outcome line and the line under it; the log's
      `Diarizer clustering: … numSpeakers=4 forcedByUser=exactly 4` and either `Re-diarize: 2 of the
      stated 4 people found — regrouped at exactly 4 voices, N hold as people (M merged back)` or
      `Re-diarize: 2 of the stated 4 people found — regrouping at exactly 4 voices gave N that hold, its
      echo voices … the clustering's answer stands`; in the JSON `speaker_count_remote` and
      `speakers_found_remote`. Listen to a sample of
      every remote row. PASS: either more than 2 speakers, each row's samples one person (the one who
      spoke a few minutes has a row of their own, or is still inside another's row), or 2 with the orange line "Found 2
      distinct voices on this channel, not 4: the others may have spoken too little, or shared a
      microphone."; `speaker_count_remote` is 4 and `speakers_found_remote` the rows shown. FAIL: a
      row whose samples are one person split in two, or a smaller number with no line under it.
      Note the time "Regrouping voices…" took.
- [ ] **RD-02 Two people stated as four.** A recording whose "Other side" has two clearly different
      voices (a two-host podcast). Re-detect it at 4. PASS: 2 rows, the orange shortfall line, no
      third row of fragments; `speakers_found_remote` is 2.
- [ ] **RD-03 The line comes back.** Close the dialog (Cancel or Save), reopen the recording from
      Rename Speakers…. PASS: the same line under "Other side" before any re-detect, now in the
      secondary (grey) colour, not orange, and the stepper reads the count found (2), not 4.
- [ ] **RD-04 This side, with the echo voice.** A speaker-mode recording (laptop speakers, you
      talking about half the time). Re-detect "This side" at **2** although only you spoke. PASS:
      "1 speaker found · 1 echo voice kept separate · …", the orange line "Found 1 distinct voice on
      this channel, not 2: the other may have spoken too little, or shared a microphone.", the echo
      voice still its own row; none of your lines under the echo voice, and none of the other side's
      under yours (play a sample of each row). The log's regrouping line, if any, ends "the
      clustering's answer stands". Note its "handed N s of a person's lines": what moved out of a
      person's voice into the echo voice, your lines or the echo's own that the check did not match
      (docs/parameters.md: the measurement cannot see the second kind).
- [ ] **RD-05 This side, only the echo.** A speaker-mode recording in which you stay silent for the
      whole of it (play a podcast through the speakers). Re-detect "This side" at **1**. PASS: no
      speaker row of yours, the echo voice its own row, "Found no voice on this channel but the other
      side's echo, not 1: …"; `speakers_found_local` is 0. FAIL: a "Local Speaker" row holding lines
      of the podcast.

## The tap's input, pauses and idle padding (fix/tap-stream-and-drift) — added 2026-12-19

A release build (`python3 scripts/dev.py`), Capture Method = Core Audio Tap, the Setup helpers loaded and the log
stream running. "Your phrase" is something you say ONLY into the microphone, never played through the speakers
(for example "purple elephant forty two"). The remote side is a public clip: `afplay <a podcast or talk file>`.

TS-01 and TS-02 need ONE device that is both an output and a microphone on one connection: a USB headset, a
conference speakerphone, a USB-C dock or display with an audio jack, or an audio interface. Check with
`system_profiler SPAudioDataType`: the same device lists both "Input Channels" and "Output Channels" (AirPods do
too, but they are Bluetooth and take the older path, TS-03). The owner may not have one: if none is at hand,
write "not run: no device" in the PR, never a tick. That is an acceptable result for TS-01 and TS-02: the fix
does not depend on the stream order it guards against, and the unit tests cover its decisions.

TS-03, TS-04, TS-05 and TS-06 are REQUIRED before relying on this change: it changes what raises `rateDrift`,
`excessivePadding` and the new `tapIOPause` on every tap recording, and only a device shows the HAL's real pauses.

- [ ] **TS-01 A headset or speakerphone as the output never puts its microphone on the other side.** Make the
      device the default output (System Settings › Sound › Output). Record, play the clip for 30 s while you say
      your phrase into the device's microphone twice, Stop. PASS: the log has `clocking capture off … reason:
      outputHasInputs`; no `tapStreamLayout` in `diag <id>.diag.jsonl` (or no `.diag.jsonl` at all); `meta`
      shows `system_format` ending in `/2ch`; listening to the RIGHT channel (`ffplay -af "pan=mono|c0=c1"
      <id>.m4a`) you hear the clip and never your phrase; your phrase is on the left (mic) channel. Worth doing
      once on a main build first: if your phrase IS on the right channel there, the finding is confirmed
      (say so in the PR); if not, the order is tap first on this device, and the fix is insurance.
      If the start fails instead with "The other side can't be recorded while the sound plays through a device
      that also has a microphone…", note the device: no output without a microphone was found (unexpected on a
      Mac with built-in speakers; keep the log).
- [ ] **TS-02 Switching to that device mid-recording.** Start on the built-in speakers with the clip playing,
      switch the output to the TS-01 device after 30 s, say your phrase, keep 30 s more, Stop. PASS: a
      `restartInPlace` "output device changed" in the `.diag.jsonl`, the `outputHasInputs` log line, no
      `tapStreamLayout`, the clip continues on the right channel after the switch and your phrase is never on it.
- [ ] **TS-03 No change for the ordinary outputs.** Record 1 min on the built-in speakers, then 1 min with AirPods
      as the output (a separate recording each). PASS: built-in: no "clocking capture off" line, `system_format`
      `48000Hz/2ch`; AirPods: `reason: bluetoothVolatileRate` (not `outputHasInputs`); neither has
      `tapStreamLayout`, `tapIOPause`, `rateDrift` or `excessivePadding`; both have `io_pause_count` and
      `io_pause_seconds` in `metadata.capture.remote` (a number, 0 or more); the remote at correct pitch by ear.
- [ ] **TS-04 Hanging up is not a rate drift (#308 / #333).** A real call over AirPods (join from your iPhone as
      the other participant), hang up from the Mac, keep recording 15 s, Stop. PASS: no `rateDrift` in the
      `.diag.jsonl` (before this change one came at the hang-up, around 42–44 kHz) and no `rate_drift` entry in
      `metadata.capture.remote`; `io_pause_count` is 1 or more there (the hang-up's pause, counted). A `tapIOPause`
      at the hang-up is not expected (the pause is short, or the output idle): if one appears, note its `seconds`
      and `idle_ticks`. If a `rateDrift` still appears, keep the log lines around it ("RATE DRIFT: declared …
      Output device now reports …Hz") and the `.diag.jsonl`: a changed output rate there means a real rate
      change, which would leave gotcha 123's explanation of the hang-up wrong.
- [ ] **TS-05 Nothing playing for a while is not padding.** (a) Record, wait 90 s with nothing playing (longer
      than the padder's 60 s cap), then play the clip 2 min, Stop. (b) Record, play the clip 30 s, nothing for
      2 min, the clip 2 min more, Stop. PASS for both: no `excessivePadding` and no `tapIOPause` in the
      `.diag.jsonl` and the notice is not "capture anomalies" (before this change both read "capture anomalies"). In (b) a `padCapExceeded` for the 2-minute gap is
      expected and unchanged (gotcha 125); the clip after the gap is in time with the mic (clap once near the
      speakers after the gap: the clap on both channels lines up).
- [ ] **TS-06 Real drifts are still caught.** Repeat "Drift healed in seconds (#308)" and "Bluetooth connects
      mid-recording" under Rate integrity above: their PASS conditions are unchanged.
- [ ] **RD-06 The voices refused are offered (owner).** Re-detect the 62-minute call's "Other side" at
      **4** again (RD-01). PASS: under the orange line, one card per voice refused for likeness
      ("Possible extra voice — N s, mostly in <name>"), each with Play and two buttons; the log's
      `Re-diarize: N voice(s) refused for likeness offered to keep apart`; in the JSON
      `redetect_candidates_remote` with `lines`, `seconds`, `folds_into`, `likeness` and no list of
      vector numbers. Play every sample: note per card whether it is one person, and whom.
- [ ] **RD-07 Keep as a separate speaker.** Type a name on the row the first card is "mostly in", then
      press **Keep as a separate speaker** on that card. PASS: a new row ("Remote Speaker N") with an
      empty name field, the name you typed still in its field, the card gone, the shortfall line one
      person closer (gone at 4); play the new row's samples: the card's voice. Save, reopen: the new
      row, its name if you gave one; `speakers_found_remote` one higher, the candidate gone from
      `redetect_candidates_remote`. FAIL: any line of another person under the new row.
- [ ] **RD-08 Leave merged, then re-detect.** On another card press **Leave merged**. PASS: the card
      goes, nothing else changes; reopen: it does not come back. Then Re-detect "Other side" at 2.
      PASS: no card, `redetect_candidates_remote` absent from the JSON.
- [ ] **RD-09 This side, never out of the echo.** RD-04's speaker-mode recording, Re-detect "This side"
      at 2. PASS: no card names lines of the other side's voice (play each card's samples); a card,
      if any, holds only your or another local person's voice.
## Meeting screenshots (#209) — added 2026-12-26

Spec: docs/specs/meeting-screenshots.md. Nothing here has run on hardware yet; the M0 spike items are
the first rows. Put each measurement in the PR. Never in a real meeting without the others' consent
(screenshots capture what other people share and show).

### M0 checks (the spike, on a real Mac)

- [ ] **SS-M0-1 Carbon hotkey rules.** On macOS 15, 26 and 27: ⌃⌥⌘S registers; ⌥S and ⌥⇧S are refused
      by the system (Settings says so; nothing registers). PASS: the shortcut fires only while recording.
- [ ] **SS-M0-2 SCScreenshotManager with the grant.** Screen Recording allowed: a press saves an image;
      note any periodic macOS "allow continued access" prompt (when, how often) and whether the
      purple screen-recording indicator appears.
- [ ] **SS-M0-2b The periodic "bypass the private window picker" dialog (owed before default-on ships).**
      macOS 15+ asks again, on its own schedule, whether an app may keep capturing the screen without the system
      picker. Each press lists `SCShareableContent` and calls `SCScreenshotManager`, so the dialog can appear in the
      middle of a call. On macOS 15, 26 and 27 each: grant Screen Recording, take a shot a day (and several in one
      call) over at least a week, and note when the dialog first appears, how often after, whether it comes up at a
      press, and whether a press while it shows saves an image or is refused. FAIL for default-on: the dialog appears
      during a call at a press. Record the cadence per OS in the PR.
- [ ] **SS-M0-3 SCContentSharingPicker without the grant.** Does the picker work without Screen
      Recording, does `SCScreenshotManager` accept its filter, does the periodic prompt stay away?
      (Feeds the owner's §3.4 decision; no code relies on it.)
- [ ] **SS-M0-4 Sizes and time.** On the M1 Air (8 and 16 GB): capture + encode time and peak memory per
      shot at 2560 / 0.55, and the file size, for a full-screen Zoom share and a Chrome Meet window.
- [ ] **SS-M0-5 Readability.** A shared slide with 12 pt text, saved at 2560 / 0.55: is the text readable
      when opened (and by Preview's Live Text)? If not, note the smallest long edge that is.
- [ ] **SS-M0-6 `sharingType = .none`.** Zoom screen share of the whole display while the island shows:
      is the island seen by the viewer (for the record only; nothing relies on it).
- [ ] **SS-M0-7 A grant mid-run.** Allow Screen Recording while Parley runs (idle): does the next
      recording's press work without a relaunch? If not, note it (Settings' Grant… must then say so).
- [ ] **SS-M0-8 Options+ posts the key.** With the MX Master 4 button mapped (SS-MX below), a press fires
      Parley's hotkey and the call app does not see ⌃⌥⌘S.

### Capture

- [ ] **SS-01 Zoom, pointer on the call.** Recording, Zoom with a shared screen, pointer on the Zoom
      window, ⌃⌥⌘S. PASS: the menu-bar glyph changes for ~1 s, no sound, no window; the menu says
      "Take Screenshot ⌃⌥⌘S · 1 taken"; `<id>.shot-001.heic` beside the recording shows the Zoom window
      only, no cursor, no notification banners.
- [ ] **SS-02 Pointer elsewhere.** Pointer on the desktop / menu bar / Parley's panel: the shot is the
      meeting app's window (rule `meeting_app`); with no meeting app, the display under the pointer
      without Parley's windows (rule `display`, "whole display" in the Meetings window).
- [ ] **SS-03 Teams, Meet in Chrome, Meet in Safari, a full-screen Space.** One shot each; each is the
      call window.
- [ ] **SS-04 Two displays.** Retina + external 1×, the call on the external: the image is the window at
      the external's scale, capped at 2560 on its long side.
- [ ] **SS-05 No grant.** Screen Recording off. A press: no image, the dot badge on the icon until the
      menu is opened, the menu row "1 not taken: Screen Recording is off", the recording untouched (audio
      continuous, no alarm); after the call and the rename dialog, ONE offer "Allow Screen Recording for
      screenshots?" (Allow / Not now), never again on later recordings.
- [ ] **SS-06 Revoked mid-recording.** Revoke Screen Recording in System Settings during a recording
      (do not Quit & Reopen): the next press is refused as SS-05; the recording keeps going.
- [ ] **SS-07 No prompt during a recording.** In every phase but idle, no path shows a Screen Recording
      prompt (Settings' Grant… is replaced by "You can allow it once Parley is not recording").
- [ ] **SS-08 Shortcut taken by another app.** Map ⌃⌥⌘S in another app first: Settings and the menu
      say the shortcut is taken; nothing else breaks.
- [ ] **SS-09 A burst.** Ten presses in ten seconds during a call: ten images (one per second at most),
      no `ioOverrun` in the session's record, audio clean.
- [ ] **SS-10 Mark Moment.** The menu's Mark Moment twice: the transcript's `metadata.marks` has two,
      and the Meetings window shows "Marked 00:MM:SS" at their lines.

### The record

- [ ] **SS-11 Completion notice.** After the call: "3 screenshots" and, when any failed, "1 screenshot
      not taken (Screen Recording was off)".
- [ ] **SS-12 The Meetings window.** Thumbnails at their lines, a click opens the image, Reveal in Finder
      shows it; a deleted image says "Screenshot missing"; an image replaced by another file says
      "changed since it was taken"; a refused press says why at its line.
- [ ] **SS-13 Crash.** `kill -9` Parley after three shots, relaunch: the salvaged transcript lists three,
      placed; the journal is gone once the transcript exists.
- [ ] **SS-14 Rename.** Rename the recording while it records (pending name) and after: the images and
      `metadata.screenshots.items[].file` follow; no `.shots.jsonl` left.
- [ ] **SS-15 Storage limit.** A pass of the storage limit never deletes a `.heic`.

### Agents (agent_access on)

- [ ] **SS-16 `get_screenshots` in Claude Desktop.** Ask for a meeting's screenshots: the images arrive;
      `agent-access.jsonl` has a `screenshot` line with `images` before the answer; the transcript's
      `metadata.disclosure.screenshots_transmitted` is true; the Meetings window says "Read by an
      agent: Claude Desktop (transcript, screenshots), …". With `agent_access` off: nothing, no image.
- [ ] **SS-17 An agent finds them on its own.** `scripts/mcp-agent-check.sh haiku` (a made-up meeting, never
      yours) says "screenshots read: 2 of 2". Then, in a new Claude Desktop chat, only "Summarise my last
      meeting" on a meeting with screenshots and a marked moment: the answer uses both.

### Logitech MX Master 4 (Options+, v1: the shortcut only)

- [ ] **SS-MX-1 Map a button.** Options+ → the MX Master 4 → a button not used in calls (the haptic
      panel's press or a thumb button, not back/forward) → Keyboard shortcut → ⌃⌥⌘S, under "All
      applications". PASS: a press during a recording takes a shot, and the call app does not react.
- [ ] **SS-MX-2 Actions Ring.** The same shortcut in an Actions Ring slot: a shot.
- [ ] **SS-MX-3 Settings' steps.** Settings → Screenshots' four steps match the current Options+ wording;
      note any difference.

### Apple Events (the Logi plugin's contract, §3.7)

- [ ] **SS-AE-1 osascript.** While recording: `osascript -e 'tell application "Parley" to take screenshot'`
      answers `taken N`; `mark moment` → `marked N`; `get status` → `recording S SHOTS MARKS`; idle:
      `take screenshot` → `refused not_recording`. The log line names the sender's bundle id
      (`com.apple.Terminal` for osascript in Terminal; `unknown` never fails a command).
- [ ] **SS-AE-2 Start and stop.** Idle: `start recording` → `started` (named from the calendar, or
      "<App> call", or "Recording"), `metadata.start_trigger: "apple_event"`;
      `start recording naming ask` → `naming` and the naming panel opens; within 3 s of a start or stop,
      `refused too_soon`; `stop recording` → `stopped`.
- [ ] **SS-AE-3 Automation prompt.** The first command from the Logi plugin raises macOS's Automation
      prompt naming **"Logi Plugin Service"** (once); denying it leaves Parley unchanged and the plugin
      gets `-1743`.
- [ ] **SS-AE-4 Nothing of the meeting.** No command's answer holds a name, title, path, time of day or
      text: only the fixed words and integers.
