# Tutorial shot list

Every image and GIF that [docs/tutorial.md](../../tutorial.md) references, with what it must show. None
of these files exist yet. Each image's spot in the tutorial is marked with a `<!-- CAPTURE: … -->`
comment that repeats the brief.

Capture after the 0.13.0-beta.2 UI is final (#421), so the images don't go stale within days.

## Captured so far (first batch, 0.13.0-beta.2 preview build)

Taken from the owner's own library with his OK, light mode: `menu-idle.png`, `meetings-window.png`,
`meetings-search.png` (a still for now, in place of the GIF), `rename-picker.png`, `settings-general.png`,
`settings-permissions.png`, `settings-voices.png`, `settings-screenshots.png`, `settings-summary.png`,
`settings-agents.png`. Every other meeting's name, every other search hit and every third party's
name is blurred (pixellated, then blurred, so it can't be recovered); only what the owner approved stays
readable. The rest of the
list still needs a live call or the demo library below. Retake a shot with the demo library whenever
it is convenient.

## Rules for every capture

- **A separate macOS user** made for this (except the owner-approved shots above) ("Parley Demo"), never your own account. Its recordings
  folder, calendar, Keychain and Parley data folder hold demo data only.
- **Synthetic data by default.** Every voice is `say`, every person, company and meeting is invented
  (the list below). The one exception is a shot from the owner's own library, taken with his explicit
  OK for that shot: there, every other person's name is blurred beyond recovery (pixellated, then
  blurred), and only what the owner approved stays readable. Check the menu bar, notifications, Finder
  sidebars and window titles too.
- **No other product named or shown**, apart from the meeting app the call runs in and the agent
  client in `agent-answer.png`.
- **Light mode**, default accent colour, a plain desktop picture. Hide desktop icons
  (`defaults write com.apple.finder CreateDesktop false; killall Finder`, undo afterwards).
- **Stills:** PNG, Retina, cropped to the window (⌘⇧4 then Space, or `screencapture -w`), with the
  window shadow. Under ~400 KB each; run them through `pngquant` or similar in a container if needed.
- **GIFs:** 10 s or less, 10–15 fps, at most ~900 px wide, under ~3 MB each. If a GIF can't stay under
  that, export an MP4 instead with a poster frame PNG of the same name, and change the tutorial's
  reference to the poster linked to the MP4.

## The demo library

Build it once in the demo user, then take every capture from it.

### People and companies (invented)

| Person | Role in the demos | `say` voice |
|---|---|---|
| Ana Ortega | You (this side, the mic) | `Samantha` |
| Ben Achterberg | Vantrelle product lead | `Daniel` |
| Chloé Marchand | Vantrelle engineering | `Karen` |
| Rui Takeda | Vantrelle design | `Rishi` |
| Mira Lindqvist | Ossomere finance | `Moira` |
| Tomás Oyelaran | Drummaline sales | `Tom` |

Companies: **Vantrelle Labs**, **Ossomere**, **Kelpford**, **Drummaline Supply**. Emails, where an
invite needs them, use `@example.com`.

Check `say -v '?'` in the demo user for which voices are installed, and keep the same voice per person
in every meeting, so speaker detection and voice memory see one voice per person. Rui (`Rishi`) and
Ben (`Daniel`) are deliberately similar for the Re-detect demo.

### The four meetings

1. **Vantrelle roadmap review** (~12 min). Ana with Ben, Chloé and Rui on the other side. Topics:
   the Q3 roadmap, the launch date ("we move the launch date to the ninth of March"), pricing tiers,
   a renewal. Contains the phrase "launch date" several times and the words "migrate" and
   "migration", for the search demos. Ben and Rui should end up merged into one speaker on the first
   detection if possible (similar voices, short turns), for `redetect.gif`.
2. **Ossomere budget check-in** (~6 min). Ana and Mira. Words: budget, forecast, renewal.
3. **Kelpford hiring sync** (~5 min). Ana alone on the mic plus one remote voice. Has a summary, so
   the Meetings window shows a meeting with and one without.
4. **Drummaline vendor call** (~4 min). Ana and Tomás. Kept as a separate file for
   `transcribe-a-file.gif`; import it last. Make this one a plain mono file named
   `Drummaline vendor call.m4a`, with no six-digit time in front, like an export from a call app: it
   is transcribed as one stream, speakers told apart by voice. (With the six-digit prefix and two
   channels it would be split into two sides like the other three.)

### How to make the audio

Write each meeting as a script, one line per turn, then render each turn with `say`:

```bash
say -v Daniel -o turn-003.aiff "We move the launch date to the ninth of March."
```

Put the turns on two channels: **left = Ana (this side), right = the other side**, with the other
side silent while Ana talks and the reverse. Build the stereo file with `ffmpeg` run in a container
(never installed on the Mac), as AAC in an `.m4a`. Name the file like a Parley archive, a six-digit
time, a hyphen, then the meeting's name, and **Transcribe a File…** splits it back into the mic and
the other side, as a real recording would be. Imports land in the day folder of the day you import
them, so import all four on the capture day.

For the live captures (the meeting prompt, the menu while recording, screenshots, the stop offer),
start a test call in a meeting app in the demo user, alone (its audio test, or a meeting nobody else
joins), so the app holds the mic and the prompt appears. Parley records everything the Mac plays as
the other side, so play the other side's turns with `afplay` on the Mac. For your side, speak, or
play Ana's turns from a second device near the mic. Wear headphones, or the other side's audio
reaches the mic and the transcript gets an echo notice. Show a slide titled "Vantrelle Q3 roadmap"
(a Keynote or Preview window) in the call window for the screenshot demos.

### Calendar

In the demo user's Calendar, an event **Vantrelle roadmap review** at the capture time, with guests
`ben@example.com` (Ben Achterberg), `chloe@example.com` (Chloé Marchand), `rui@example.com`
(Rui Takeda) and Ana as the organiser. Grant Parley Calendar access. That gives the island its
subtitle, the naming panel its suggestion and the rename dialog its **On the invite:** names.

### Agent

For `agent-answer.png` and `meetings-read-by-agent.png`: an agent client signed into a demo account
in the demo user, connected through Settings → Agents, with a fresh conversation that asks only about
the demo meetings. Turn agent access off again afterwards.

## Open questions before capturing

- **`redetect-extra-voice.png` (#13):** which demo audio reliably makes Re-detect show the
  "Possible extra voice" card is not known yet. Try two similar `say` voices with short turns on the
  same side, re-detected at a count one lower than the voices.
- **Summaries:** the tutorial covers only your own endpoint, because the on-device Apple Intelligence
  route is not in 0.13.0-beta.1 or the beta.2 preview (`MeetingSummarizer` skips it;
  `LibraryWindowText.summaryOnDeviceNotYet`). When it ships, add a subsection to the tutorial's
  section 6 and a shot of its Settings choice.
- **Images in the tutorial are commented out** (`<!-- ![…](…) -->`) so the text could go live first.
  Uncomment each one as its file lands.

## Shots

| # | File | Still / GIF | On screen | Demo state needed | Build |
|---|---|---|---|---|---|
| 1 | `install-open-anyway.png` | Still | System Settings → Privacy & Security scrolled to the message about Parley, with **Open Anyway**. | Fresh install in the demo user, Parley opened once and refused. | any |
| 2 | `setup-window.png` | Still | The **Welcome to Parley** window: Microphone and System Audio Recording granted, Calendar granted, Notifications with Grant / Skip, the Recordings card, the model downloaded, Continue enabled. | Fresh install; grant as you go. | beta.2 |
| 3 | `permission-repair.png` | Still | The **Parley needs a permission to record** window listing System Audio Recording with its fix button. | System Audio Recording turned off for Parley in System Settings, then Parley relaunched. Re-grant afterwards. | beta.2 |
| 4 | `island-record.gif` | GIF, ~8 s | The prompt slides in at the top centre: **Record this meeting?**, "Vantrelle roadmap review · Zoom" (the meeting app's name); click **Record**; the island turns to **Recording** with the name, Rename… and Hide, then fades. | Test call starting in a meeting app; the calendar event at the current time. The very first offer ever shows a one-time disclosure subtitle instead of the calendar name: dismiss one offer (**Not now**) before capturing. | beta.2 |
| 5 | `island-stop.png` | Still | **Stop recording?**, "Zoom released the microphone · Vantrelle roadmap review", Stop, the chevron menu open on **Keep recording**. | A recording from #4; leave the call and wait ~30 s. | beta.2 |
| 6 | `settings-meeting-detection.png` | Still | Settings → General → Meeting Detection: the toggle on and one app listed as "Never ask for Discord" (or another app) with **Remove**. | Choose Never ask for… on one app's offer first. | beta.2 |
| 7 | `menu-idle.png` | Still | The menu panel, idle: "Ready to record", **Start Recording**, Microphone, Meetings…, Open Recordings Folder, Rename Speakers…, Transcribe a File…, Settings…, Check for Updates…, About Parley, Quit Parley. | Idle, no alarms. | beta.2 |
| 8 | `name-this-recording.png` | Still | **Name This Recording** with "Vantrelle roadmap review" and **Suggested from your calendar**, the mic picker and the level meter moving. | Calendar event current; speak or play audio so the meter moves. | beta.2 |
| 9 | `menu-recording.png` | Still | The menu while recording: timer, **Stop Recording**, the name row, Microphone, "Take Screenshot ⌃⌥⌘S · 2 taken", "Mark Moment · 1 marked". | A live recording with two screenshots and one mark taken. | beta.2 |
| 10 | `finder-day-folder.png` | Still | Finder list view of the demo day folder: one meeting's `.json`, `.txt`, `.m4a`, `-summary.md` and two `.shot-00N.heic`. | After #9's recording finishes with summaries on. | beta.2 |
| 11 | `rename-dialog.png` | Still | **Rename Speakers** for Vantrelle roadmap review: the name field, three cards with play buttons, two names typed, the third card with **On the invite:** buttons. | The Vantrelle meeting; Calendar access and the invite. | beta.2 |
| 12 | `redetect.gif` | GIF, ~10 s | Other side stepper 1 → 2, **Re-detect**, "Detecting speakers…", the cards reload: the typed name kept on one card, a **Suggested:** button on another. | The Vantrelle meeting with Ben and Rui merged; type "Ben Achterberg" on the merged card first. | beta.2 |
| 13 | `redetect-extra-voice.png` | Still | A **Possible extra voice — N s, mostly in Ben Achterberg** card with its play button, explanation and **Keep as a separate speaker** / **Leave merged**. | A demo meeting where re-detect at the stated count finds a voice too close to call. See the tutorial's TODO(verify): this card may need trial and error with the voices. | beta.2 |
| 14 | `settings-voices.png` | Still | Settings → Transcription → Voices: the toggle on, the suggestions-only sentence, three saved voices (Ana with the **You** badge) with Rename… and Forget, Forget Everyone…, **Learn from Earlier Recordings**. | Voice memory on; name speakers in two demo meetings and save. | beta.2 |
| 15 | `meetings-window.png` | Still | The **Meetings** window (~1200×750): the four meetings under the capture month, Vantrelle selected; header, Play / Rename… / Reveal in Finder, Transcript tab with line times; footer "4 meetings · up to date". | The whole demo library, indexed. | beta.2 |
| 16 | `meetings-search.gif` | GIF, ~8 s | Typing `renewal OR pricing`; the list narrows to two meetings with bold hits; clicking one opens it on the highlighted line. | Demo library. | any |
| 17 | `meetings-play-from-line.gif` | GIF, ~6 s | Clicking a line's time, the header's **Stop** showing while it plays, then Stop clicked. Silent as a GIF; an MP4 can keep the sound. | Demo library, Parley idle. | any |
| 18 | `screenshot-shortcut.gif` | GIF, ~8 s | A call window showing the "Vantrelle Q3 roadmap" slide, the pointer over it, ⌃⌥⌘S pressed (key overlay on), the menu bar icon's camera glyph, then the menu with "Take Screenshot ⌃⌥⌘S · 1 taken". | A live recording; Screen Recording allowed. | beta.2 |
| 19 | `meetings-screenshots.png` | Still | A transcript in the Meetings window with a thumbnail "Screenshot 1 · Zoom · 00:06:40" under its line and "Marked 00:09:15" under another. | The recording from #18 with one shot and one mark. | beta.2 |
| 20 | `settings-screenshots.png` | Still | Settings → Screenshots: the toggle, the two captions, the shortcut field with its line, "Screen Recording: allowed.", the Logi Options+ steps. | Screen Recording allowed. | beta.2 |
| 21 | `settings-summary.png` | Still | Settings → Summary: Summarize After Transcription on, Provider LM Studio, Endpoint URL `http://127.0.0.1:1234`, API Key empty, a local model name. | A local model server in the demo user, or just the filled form. | any |
| 22 | `meetings-summarize.png` | Still | A meeting with no summary in the Meetings window: the **Summarize** button and "Written by your model on this Mac (127.0.0.1)." | Summaries on with the local endpoint; a meeting imported while they were off. | beta.2 |
| 23 | `transcribe-a-file.gif` | GIF, ~8 s | The Drummaline demo file in Finder dragged onto the open menu panel; the header goes to transcribing; cut to the ready notification and the rename dialog. | The Drummaline file not yet imported. | any |
| 24 | `settings-agents.png` | Still | Settings → Agents: the toggle on with its caption, the Claude Desktop and Claude Code snippets with Copy, the Access Log section with a "Last read: …" line and Show Access Log. | Agent access on; one demo agent read done. | any |
| 25 | `agent-answer.png` | Still | The agent client answering "What did we decide about the Vantrelle launch date?" with a quote, the speaker (Chloé Marchand), the meeting and the line time. | The agent connected as above; demo account; nothing but demo meetings. | any |
| 26 | `meetings-read-by-agent.png` | Still | The Meetings window header with "Read by an agent: Claude Desktop, first on" and the capture date | After #25. | any |
| 27 | `osascript-terminal.png` | Still | Terminal, light theme, large font: `get status` → `recording 312 0 0`, `take screenshot` → `taken 1`, `get status` → `recording 318 1 0`. | A live recording; Terminal allowed to control Parley (Automation). | beta.2 |
| 28 | `logi-actions-ring.png` | Still | The Logi Options+ Actions Ring over the call, with the four Parley actions and their labels. | The [plugin](https://github.com/fmasi/parley-logi-plugin) installed; an MX mouse; a live recording with shots and a mark. | beta.2 |

"Build" is the first build that has what the shot shows. Capture everything on the final 0.13.0-beta.2
(or later) build anyway, so the whole set matches.

## Also refresh

The README's and the website's existing images (`docs/assets/menubar.png`, `new-recording.png`,
`meeting-summary.png`, `settings-permissions.png`) date from 0.11. Retake them in the same session and
the same demo user so they match: `menubar.png` as #9 (recording), `new-recording.png` as #8.
