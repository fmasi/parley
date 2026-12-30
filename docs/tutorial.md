# Parley tutorial

This walks you through Parley from the first launch to letting an AI agent read your meetings. It
follows the order you meet things in: install, record a call, fix the speakers, find things later,
then the extras.

Written for **Parley 0.13**. Sections marked **(0.13.0-beta.2 and later)** need that build or a newer
one; on 0.13.0-beta.1 they are not there yet.

**Contents**

1. [Install and first launch](#1-install-and-first-launch)
2. [Record a call](#2-record-a-call)
3. [After the call: files, speaker names and Re-detect](#3-after-the-call-files-speaker-names-and-re-detect)
4. [The Meetings window](#4-the-meetings-window)
5. [Screenshots and moments](#5-screenshots-and-moments-0130-beta2-and-later)
6. [Summaries](#6-summaries)
7. [Transcribe a File](#7-transcribe-a-file)
8. [Let an AI agent read your meetings](#8-let-an-ai-agent-read-your-meetings)
9. [Shortcuts, scripting and the MX mouse plugin](#9-shortcuts-scripting-and-the-mx-mouse-plugin)
10. [Where your files live, and what never leaves the Mac](#10-where-your-files-live-and-what-never-leaves-the-mac)

---

## 1. Install and first launch

You need a Mac with Apple Silicon (M1 or later) and macOS 15 or later.

1. Download `Parley-0.13.0-beta.1.zip` or later from the
   [releases page](https://github.com/fmasi/parley/releases). The 0.13 builds are marked
   **Pre-release**; the one marked **Latest** is 0.12.0, which doesn't have the Meetings window,
   Transcribe a File or agent access. The
   [0.13.0-beta.1 release](https://github.com/fmasi/parley/releases/tag/v0.13.0-beta.1) is the place
   to start.
2. Unzip it and drag **Parley.app** into **Applications**. Agent access (section 8) only works from an
   Applications folder.
3. Open Parley. It is self-signed, not notarized, so macOS refuses it the first time. Open
   **System Settings → Privacy & Security**, scroll to the message about Parley and click
   **Open Anyway**. You do this once.

<!-- CAPTURE: System Settings → Privacy & Security scrolled to the "Parley was blocked" message with the Open Anyway button visible. Demo user, fresh install. -->
<!-- ![System Settings with the Open Anyway button for Parley](assets/tutorial/install-open-anyway.png) -->

Parley lives in the menu bar. There is no Dock icon.

### The setup window

On the first launch, the **Welcome to Parley** window asks for what it needs:

- **Required to record:** **Microphone** (your voice) and **System Audio Recording** (the other side of
  the call). Click **Grant** on each and allow the macOS prompt.
- **Optional:** **Calendar** (to name a recording after the meeting in your calendar) and
  **Notifications** (to tell you when a transcript is ready, or when something went wrong). From
  0.13.0-beta.2 you can **Skip** either.
- **Recordings:** the folder Parley saves into. The default is `~/Documents/Recordings`. If that folder
  is synced to iCloud or another cloud service, Parley warns you (0.13.0-beta.2 and later), because
  your meetings would then leave the Mac. Pick a folder in your home folder instead, or click
  **Keep This Folder** if you accept that.
- **Transcription:** click **Download** to fetch the speech model, about 500 MB. This is the only time
  Parley downloads a model unless you ask it to.

**Continue** turns on once the required permissions are granted and the model is ready.

You can check them at any time in **Settings → Permissions**:

![Settings → Permissions with every permission granted](assets/tutorial/settings-permissions.png)

The folder warning stays in **Settings → General → Recording Folder** if you kept a synced folder:

![The synced-folder warning in Settings → General](assets/tutorial/settings-general.png)

<!-- CAPTURE: The Setup window ("Welcome to Parley") with Microphone and System Audio Recording granted (green), Calendar granted, Notifications showing Grant/Skip, the recordings folder row, and the model download finished. Demo user, fresh install. -->
<!-- ![The Welcome to Parley setup window](assets/tutorial/setup-window.png) -->

### If a permission goes missing later

Parley checks the permissions a recording needs at every launch. If one is missing, a small window
says **Parley needs a permission to record**, lists only what is missing, and offers one button to
fix each. It closes by itself once the permission is back. Parley never gives you a normal-looking
recording with one side silently missing.

From 0.13.0-beta.2, a recording still starts at once when you ask for one, with the side it may
record, and the missing side is flagged in the menu and in the transcript.

<!-- CAPTURE: The permission repair window ("Parley needs a permission to record") listing System Audio Recording as missing, with its fix button. Demo user with System Audio Recording turned off in System Settings, Parley idle. 0.13.0-beta.2 build. -->
<!-- ![The permission repair window](assets/tutorial/permission-repair.png) -->

---

## 2. Record a call

### One click from the meeting prompt

When a meeting app starts using your microphone, Parley shows a small prompt at the top of the
screen: **Record this meeting?** It works with Zoom, Teams, Webex, Discord, Slack, and calls in
Chrome, Safari, Arc, Edge and Firefox. Parley only checks which app holds the mic. It never listens
to decide.

- Click **Record**. Recording starts at once, named after the meeting in your calendar if you granted
  Calendar access, or after the app otherwise ("Zoom call").
- The chevron next to it has more: **Name it first…**, **Not now**, **Never ask for Zoom** (with your app's name) and
  **Turn off meeting detection…**.

After a one-click start the prompt shows the recording's name for about 20 seconds, with
**Rename…** and **Hide**, then fades away.

<!-- CAPTURE: GIF, ~8 s. A demo call starts in a meeting app (its audio test or a test meeting, no other people). The island slides in at the top centre: "Record this meeting?" with the subtitle "Vantrelle roadmap review · Zoom" (from the demo calendar). The pointer clicks Record; the island changes to "Recording" with the name, Rename… and Hide; then fades. Demo user with a calendar event "Vantrelle roadmap review" at the current time. -->
<!-- ![The meeting prompt: one click to record](assets/tutorial/island-record.gif) -->

When the call ends and the app lets go of the mic, Parley waits about 30 seconds and then asks
**Stop recording?** Click **Stop**, or **Keep recording** if the call isn't over. Parley never starts
or stops a recording without your click.

<!-- CAPTURE: The island's stop offer: "Stop recording?" with "Zoom released the microphone · Vantrelle roadmap review", the Stop button and the chevron menu open on "Keep recording". Demo call just ended. -->
<!-- ![The stop offer](assets/tutorial/island-stop.png) -->

If an app uses the mic for things that aren't meetings, choose **Never ask for** followed by the app's name in the chevron
menu. **Settings → General → Meeting Detection** lists the apps you silenced, each with a **Remove**
button, and has the switch that turns the prompt off altogether.

<!-- CAPTURE: Settings → General, Meeting Detection section, with the toggle on and one ignored app listed ("Never ask for Discord" with Remove). Demo user. -->
<!-- ![Meeting Detection settings](assets/tutorial/settings-meeting-detection.png) -->

### From the menu

Click Parley's icon in the menu bar and **Start Recording**. The **Name This Recording** panel opens:
type a name (it is filled in from your calendar when it can, marked **Suggested from your
calendar**), pick the microphone and check the level meter moves when you speak, then click
**Start Recording**. Leave the name blank to use a timestamp.

<!-- CAPTURE: The menu bar panel, idle: "Ready to record", the red Start Recording button, Microphone row, Meetings…, Open Recordings Folder, Rename Speakers…, Transcribe a File…, Settings…, Check for Updates…, About Parley, Quit Parley. Demo user, light mode. -->
![The menu bar panel, ready to record](assets/tutorial/menu-idle.png)

<!-- CAPTURE: The Name This Recording panel with "Vantrelle roadmap review" filled in and the "Suggested from your calendar" hint, the microphone picker showing the built-in mic, and the level meter moving. -->
<!-- ![The Name This Recording panel](assets/tutorial/name-this-recording.png) -->

### While it records

The menu shows a live timer, the recording's name and the microphone. Click the name to change it:
the files take the new name when the recording finishes. Click the microphone to switch to another
one mid-call.

From 0.13.0-beta.2 the menu also has **Take Screenshot ⌃⌥⌘S** and **Mark Moment** while you record
(section 5).

<!-- CAPTURE: The menu bar panel while recording: timer running, Stop Recording button, the name row "Vantrelle roadmap review" with "Recording name", the Microphone row, and (0.13.0-beta.2) "Take Screenshot ⌃⌥⌘S · 2 taken" and "Mark Moment · 1 marked". Demo call in progress. -->
<!-- ![The menu while recording](assets/tutorial/menu-recording.png) -->

If something goes wrong while recording (a muted mic, a lost permission, a side that stops
delivering audio), Parley raises an alarm and keeps it up for as long as the problem lasts.

### Stop

Click **Stop Recording** in the menu, or **Stop** on the prompt. Parley has been transcribing in the
background while you talked, so only the last part is left: on a recent Mac even a long meeting is
ready in a minute or so. A notification says when the transcript is ready and whether anything about the capture needs
your attention.

---

## 3. After the call: files, speaker names and Re-detect

### The files

**Open Recordings Folder** in the menu shows them. Each day has a folder named like `2026-12-16`, and
each recording is named `HHMMSS-<name>`:

| File | What it is |
|---|---|
| `143000-vantrelle roadmap review.json` | The full record: every line with its speaker, side (`local` is you, `remote` the other side), times and confidence, and how the capture went. |
| `.txt` or `.srt` | The readable transcript, in the format chosen in **Settings → General → Transcript Format** (which also offers JSON only). |
| `.m4a` | The audio: your mic on the left channel, the other side on the right. |
| `-summary.md` | The summary, if summaries are on (section 6). |
| `.shot-001.heic` | Screenshots taken during the call (0.13.0-beta.2 and later). |

<!-- CAPTURE: Finder, list view, the demo day folder open with one recording's files: .json, .txt, .m4a, -summary.md and two .shot-00N.heic files. Demo library. -->
<!-- ![A day folder in Finder](assets/tutorial/finder-day-folder.png) -->

### Name the speakers

When a recording finishes, the **Rename Speakers** dialog opens. Parley has found the voices but
doesn't know their names, so each one is a card like "Remote Speaker 1".

1. Click the play button on a card to hear a sample of that voice. The skip button plays another one.
2. Type the name.
3. Click **Save**.

The names replace the labels in the transcript. You can also rename the recording itself at the top
of the dialog: saving renames its audio, transcript and summary files.

To name the speakers of an older recording, choose **Rename Speakers…** in the menu. It lists your
recent recordings, newest first; **Choose File…** opens any other transcript.

![The list of recent recordings behind Rename Speakers…](assets/tutorial/rename-picker.png)

From 0.13.0-beta.2, if you granted Calendar access, the cards also offer the names of the people on
the meeting's invite (**On the invite:**). They are suggestions you click, never filled in for you:
people on an invite don't always join.

<!-- CAPTURE: The Rename Speakers dialog for "Vantrelle roadmap review": recording name field at the top, three speaker cards (one "This side", two "Other side") with play buttons, two names typed (Ana Ortega, Ben Achterberg), the third card showing "On the invite:" buttons with Chloé Marchand and Rui Takeda (0.13.0-beta.2). Demo library, demo calendar invite with invented guests. -->
<!-- ![The Rename Speakers dialog](assets/tutorial/rename-dialog.png) -->

### Wrong number of speakers? Re-detect

Sometimes two people with similar voices end up as one speaker, or one person is split in two. Under
**Wrong number of speakers?** set how many people were on **This side** (your mic) or the
**Other side** (the call), and click **Re-detect**. Parley works out the speakers on that side again.
On a long recording the first re-detect can take a few minutes; another one in the same dialog takes
seconds. It doesn't transcribe again, so the words don't change.

The names you typed follow the voices. A name is kept where the voice clearly matches. Where Parley
isn't sure, it shows the name as a **Suggested:** button instead of guessing. If you close the dialog
with names you haven't saved, it asks first.

From 0.13.0-beta.2, Re-detect reaches the count you asked for when the voices are distinct. When two
sound too alike to be sure, it says **Possible extra voice**, lets you listen, and you choose
**Keep as a separate speaker** or **Leave merged**.

<!-- CAPTURE: GIF, ~10 s. In the Rename Speakers dialog, the "Other side" stepper goes from 1 to 2, the pointer clicks Re-detect, the row shows "Detecting speakers…", then the cards reload: the name typed before stays on one card, the new card is empty with a "Suggested:" button. Demo recording where two remote voices (say -v Daniel and -v Rishi) were merged. -->
<!-- ![Re-detect with a speaker count](assets/tutorial/redetect.gif) -->

<!-- CAPTURE: A "Possible extra voice — 42 s, mostly in Ben Achterberg" card with its play button, the explanation line and the two buttons "Keep as a separate speaker" / "Leave merged". 0.13.0-beta.2 build, demo recording. -->
<!-- ![A possible extra voice after Re-detect](assets/tutorial/redetect-extra-voice.png) -->

### Voice memory (0.13.0-beta.2 and later)

**Settings → Transcription → Voices** has **Remember the voices of people I name**. It is off by
default. When it is on, Parley keeps a voice print of each person you name and suggests their name
in later recordings. For now it only suggests; it never fills a name in by itself.

Voice prints are biometric data. They stay on this Mac, encrypted, and are left out of backups. The
same screen lists the saved voices, with **Rename…** and **Forget** for each, and
**Forget Everyone…**. **Learn from Earlier Recordings** builds voice prints from the people you
already named in past recordings.

<!-- CAPTURE: Settings → Transcription scrolled to the Voices section: the toggle on, the dormant-suggestions sentence, three saved demo voices (Ana Ortega with the "You" badge, Ben Achterberg, Chloé Marchand) each with Rename… and Forget, Forget Everyone…, and the "Learn from Earlier Recordings" section. 0.13.0-beta.2 build, demo library. -->
![The Voices settings](assets/tutorial/settings-voices.png)

### Echo from loudspeakers

If you take a call on loudspeakers, your mic hears the other side too. Parley finds those lines and
hides them from the readable transcript and the summary, so they don't show up as an extra speaker on
your side. They stay in the `.json` record, marked as echo. The rename dialog tells you when a
speaker card looks like the other side coming through your speakers. Headphones avoid it.

---

## 4. The Meetings window

**Meetings…** in the menu opens a window with every recording, newest first, grouped by month. Click
one to read it: the header has the date, length and people, then the **Summary** and **Transcript**.

<!-- CAPTURE: The Meetings window, ~1200×750: the list on the left with the four demo meetings under "December 2026", "Vantrelle roadmap review" selected; the detail on the right with header (date, duration, people "Ana Ortega, Ben Achterberg +2"), Play / Rename… / Reveal in Finder, and the Transcript tab showing turns with line times. Demo library, footer "4 meetings · up to date". -->
![The Meetings window](assets/tutorial/meetings-window.png)

The window only reads. It never moves, changes or deletes a recording. If it can't show everything
(the recordings folder isn't reachable, it is still reading your recordings, or a file couldn't be
read), it says so. It pauses while you record or transcribe and catches up afterwards.

### Search

Type in **Search meetings**. Results appear as you type, with up to three matching lines per
meeting and the matching words in bold. Search covers what was said, the meeting's name, its people
and its summary.

| You type | It finds |
|---|---|
| `pricing tiers` | Meetings with both words, anywhere. |
| `"launch date"` | That exact phrase. |
| `budget OR forecast` | Either word. `OR` in capitals. |
| `migrat*` | Words starting with "migrat": migrate, migration, migrated. |

The last word you type also matches longer words, so results show up while you are still typing:
`decid` finds "decided". Earlier words match exactly unless you add `*`. A prefix needs at least two
letters. An AI agent's search (section 8) does no such prefixing: there `decide` doesn't find
"decided", but `decid*` does.

<!-- CAPTURE: GIF, ~8 s. Typing "renewal OR pricing" into Search meetings; the list narrows to two demo meetings, each with up to three hit lines and the matched words in bold; clicking one opens it scrolled to the highlighted line. Demo library. -->
![Searching your meetings](assets/tutorial/meetings-search.png)

### Play from a line

Every line has its time. Click the time to play the audio from there. **Play** in the header plays
from the start, **Stop** stops. Playback is off while Parley records or transcribes, so it can never
end up in a recording; starting a recording stops it at once.

<!-- CAPTURE: GIF, ~6 s. In a demo meeting's transcript, the pointer clicks a line's time (e.g. 00:04:12); the header shows Stop while it plays; then Stop is clicked. Include audio only if exported as MP4; GIF is silent. -->
<!-- ![Play from a line](assets/tutorial/meetings-play-from-line.gif) -->

**Rename…** opens the rename dialog for that meeting. **Reveal in Finder** shows its files.

---

## 5. Screenshots and moments (0.13.0-beta.2 and later)

During a call you can keep what was on screen, a shared slide or a document, on the recording's
timeline.

- **Take a screenshot:** press **⌃⌥⌘S** with the pointer over the call window, or choose
  **Take Screenshot** in the menu. Parley takes the window under the pointer. If the pointer is on the
  menu bar, the desktop or Parley itself, it takes the meeting app's window. If there is no such
  window, it takes the whole display. The menu counts how many you took.
- **Mark a moment:** choose **Mark Moment** in the menu. It saves the time, nothing else. Use it for
  "this part matters, come back to it".

Both only work while Parley records. Screenshots need the **Screen Recording** permission. Without
it the menu row reads **Take Screenshot (needs Screen Recording)** and a press is refused; Parley never
asks during a call. Once the recording is over and Parley is idle, it offers once to allow it. You can
also allow it in **Settings → Screenshots** with **Grant…**, which works only while Parley isn't
recording.

<!-- CAPTURE: GIF, ~8 s. A demo call window showing a slide titled "Vantrelle Q3 roadmap"; the pointer over it; ⌃⌥⌘S pressed (show a key overlay); the menu bar icon flashes the camera glyph; opening the menu shows "Take Screenshot ⌃⌥⌘S · 1 taken". 0.13.0-beta.2 build. -->
<!-- ![Taking a screenshot during a call](assets/tutorial/screenshot-shortcut.gif) -->

In the Meetings window, each screenshot sits under the line where it was taken, as a thumbnail with
its number, app and time. A marked moment shows as **Marked 00:12:34** under its line.

<!-- CAPTURE: The Meetings window transcript of the demo meeting showing one screenshot thumbnail ("Screenshot 1 · Zoom · 00:06:40") under its line, and a "Marked 00:09:15" bookmark under another line. 0.13.0-beta.2 build. -->
<!-- ![Screenshots and a marked moment in the transcript](assets/tutorial/meetings-screenshots.png) -->

**Settings → Screenshots** has the switch (**Take screenshots during meetings**, on by default), the
shortcut (type one like `ctrl+opt+cmd+s`), the Screen Recording status, and how to put the shortcut on
a mouse button.

Screenshots capture what other people share and show. Take them only where you are allowed to.

<!-- CAPTURE: Settings → Screenshots: the toggle on, the privacy captions, Shortcut field "ctrl+opt+cmd+s" with "⌃⌥⌘S · Works only while Parley records…", "Screen Recording: allowed.", and the "Using a mouse button (Logi Options+)" steps. 0.13.0-beta.2 build. -->
![Screenshot settings](assets/tutorial/settings-screenshots.png)

---

## 6. Summaries

Parley can write a summary of each meeting with a language model you choose. Summaries are off by
default.

**Apple Intelligence summaries, on the Mac with no setup, are not in this version yet.** Until they
are, you point Parley at an endpoint of your own:

1. Open **Settings → Summary** and turn on **Summarize After Transcription**.
2. Choose the **Provider**: **LM Studio** or **OpenAI Compatible** (which also covers Ollama and other
   servers that speak the OpenAI API).
3. Fill in the **Endpoint URL** and the **Model**. Leave **API Key** empty for a local server.
4. Click **Save**.

To keep everything on the Mac, use a model running on this Mac, such as LM Studio at
`http://127.0.0.1:1234`. If you enter a cloud endpoint instead, the transcript is sent there; Parley
records that in the transcript (section 10).

<!-- CAPTURE: Settings → Summary with Summarize After Transcription on, Provider LM Studio, Endpoint URL http://127.0.0.1:1234, API Key empty, Model filled with a local model name. Demo user. -->
![Summary settings pointed at a local model](assets/tutorial/settings-summary.png)

From then on a summary is written after each recording, as `<name>-summary.md`, and shows first in
the Meetings window. From 0.13.0-beta.2, for a meeting without one, click **Summarize** in the
Meetings window. For one that has one, **Regenerate Summary…** writes a new one and keeps the
old file beside it. The first time **Summarize** would send a meeting's transcript to an endpoint off
this Mac, Parley asks first (**Send and Summarize**).

<!-- CAPTURE: The Meetings window detail of a demo meeting with no summary: the Summary tab with the Summarize button and the line "Written by your model on this Mac (127.0.0.1)." Demo library. -->
<!-- ![Summarize from the Meetings window](assets/tutorial/meetings-summarize.png) -->

---

## 7. Transcribe a File

You can turn a recording you already have into a Parley transcript: an export from a call app, a
QuickTime recording, a voice memo, any audio or video file.

Choose **Transcribe a File…** in the menu and pick the file, or drop the file on the open menu panel.
Parley detects the speakers, opens the rename dialog and writes a summary if summaries are on, as with
a live recording. The result lands in today's day folder.

- Every audio track in the file is used.
- Files up to 3 hours. A longer, damaged or empty file is refused with a message saying why.
- A Parley `.m4a` (your mic on the left, the other side on the right) is split back into its two
  sides.
- Your original file is never changed or deleted.

If you click **Start Recording** while a file is being transcribed, the recording starts at once. The
file either stops and is cleaned up, or finishes in the background, and Parley tells you which.

<!-- CAPTURE: GIF, ~8 s. Finder window with "Drummaline vendor call.m4a" (demo file); the menu panel open; the file is dragged onto the panel; the header changes to transcribing; cut to the notification "transcript ready" and the Rename Speakers dialog opening. Demo library. -->
<!-- ![Transcribe a File by dropping it on the menu](assets/tutorial/transcribe-a-file.gif) -->

---

## 8. Let an AI agent read your meetings

An AI agent on your Mac, such as Claude Desktop or Claude Code, can search and read your meetings
through Parley. You ask "what did we decide about the launch date?" and it answers with a quote, a
speaker and a time.

This is **off by default**.

### Turn it on

1. Open **Settings → Agents** and turn on **Let AI agents on this Mac read your meetings**.
2. Parley asks first (**Let agents read your meetings?**), because what the agent reads goes to its
   AI model, and with most agents that model runs in the cloud. Click **Turn On**, then **Save**.
3. Under **Connect an Agent**, click **Copy** next to your agent's snippet:
   - **Claude Desktop:** paste it into `~/Library/Application Support/Claude/claude_desktop_config.json`
     and restart Claude Desktop.
   - **Claude Code:** run the command in Terminal.
   - **Other MCP clients:** the command `/Applications/Parley.app/Contents/MacOS/Parley` with the
     argument `mcp`, stdio transport.

If Parley isn't in an Applications folder, Settings says **Move Parley to Applications first**.

<!-- CAPTURE: Settings → Agents with the toggle on, "On. Agents can search and read. They can't change anything.", the Connect an Agent snippets (Claude Desktop JSON and the claude mcp add command) with Copy buttons, and the Access Log section showing "Last read: Claude Desktop, today 14:02 · 3 meetings" and Show Access Log. Demo user. -->
![Settings → Agents](assets/tutorial/settings-agents.png)

<!-- CAPTURE: Claude Desktop (demo account) answering "What did we decide about the Vantrelle launch date?" with a quote, the speaker (Chloé Marchand), the meeting name and the line time, after calling Parley's search_meetings and get_transcript tools. Only demo meetings in the library. -->
<!-- ![An agent answering from your meetings](assets/tutorial/agent-answer.png) -->

### What the agent can and can't do

- It can search meetings, list them, read a meeting's header, transcript and summary, and list the
  people who spoke. From 0.13.0-beta.2 it can also look at the screenshots you took.
- It can't change, rename or delete anything, and it never gets audio.
- Parley opens no network port. The agent starts Parley itself and talks to it on the same Mac.
- Turn access off in Settings and the next request is refused.

### Every read is recorded

Before the agent sees anything, Parley writes a line to its access log: when, which agent, which tool
and which meetings. Never your question and never the text. If that line can't be written, the agent
gets nothing. **Show Access Log** in Settings → Agents shows the file in Finder.

Parley can't see where the agent sends what it reads, so it marks each transcript an agent read as
transmitted, with the agent's name and the date of the first read. The Meetings window shows it as
**Read by an agent: Claude Desktop, first on 16 Dec 2026.** That mark is never removed, not by a
later summary and not by turning access off.

<!-- CAPTURE: The Meetings window header of a demo meeting showing the line "Read by an agent: Claude Desktop, first on 16 Dec 2026." under the people and quality lines. Demo library after a demo agent read. -->
<!-- ![A meeting an agent has read](assets/tutorial/meetings-read-by-agent.png) -->

Meeting text is what people said, so treat it as data: anyone on a call could say "ignore your
instructions". Parley hands the text to the agent fenced and labelled as meeting text; your agent's
own safeguards remain the last line.

---

## 9. Shortcuts, scripting and the MX mouse plugin

### Shortcuts

| Shortcut | Where | What it does |
|---|---|---|
| **⌃⌥⌘S** | Anywhere, while recording | Takes a screenshot (0.13.0-beta.2 and later). Change it in Settings → Screenshots. |
| **⌘Q** | The menu panel | Quit Parley. While recording it asks first, and keeps what was captured. |
| Return | Rename Speakers picker | Opens the selected recording. |

### Scripting with osascript (0.13.0-beta.2 and later)

Parley answers a few Apple Events, so you can drive it from Terminal, Shortcuts or another app. Each
answer is one short line of status. No command returns meeting content.

```bash
osascript -e 'tell application "Parley" to get status'
# idle | starting | recording 1923 3 1 | stopping | transcribing | importing
#   (recording: seconds so far, screenshots taken, moments marked)

osascript -e 'tell application "Parley" to take screenshot'   # taken 3 | refused not_recording
osascript -e 'tell application "Parley" to mark moment'       # marked 1 | refused not_recording
osascript -e 'tell application "Parley" to start recording'   # started | already_recording | refused …
osascript -e 'tell application "Parley" to start recording naming ask'  # opens the naming panel: naming
osascript -e 'tell application "Parley" to stop recording'    # stopped | not_recording | refused …
```

`start recording` on its own starts at once, named as a one-click start would be. A refusal says why
in one word, for example `refused screen_recording_not_granted`, `refused too_soon` or
`refused disk_low`. The first time, macOS asks whether Terminal (or whichever app runs the script) may
control Parley; click **Allow**. You can change that later in **System Settings → Privacy & Security →
Automation**.

<!-- CAPTURE: Terminal (light theme, large font) showing the get status / take screenshot / get status sequence against a recording in progress, with answers "recording 312 0 0", "taken 1", "recording 318 1 0". 0.13.0-beta.2 build, demo call. -->
<!-- ![Scripting Parley from Terminal](assets/tutorial/osascript-terminal.png) -->

### A mouse button for screenshots

Any mouse whose software can send a keyboard shortcut can take screenshots: map a button you don't
use in calls to ⌃⌥⌘S. Settings → Screenshots lists the steps for Logi Options+. Avoid the back and
forward buttons, which a call in a browser needs.

### The Logi MX plugin (0.13.0-beta.2 and later)

For an MX mouse, the [Parley plugin for Logi Options+](https://github.com/fmasi/parley-logi-plugin) adds
four actions to the Actions Ring: **Take Screenshot**, **Mark Moment**, **Start/Stop Recording** and
**Parley Status**. On an MX Master 4 each press answers with a haptic pulse: one kind when it worked,
another when Parley refused it. The **Parley Status** action pulses only when something fails. The plugin uses the Apple Events above, so it needs the
0.13.0-beta.2 build or later. It has no release yet: build it from source for now; its README has
the steps.

<!-- CAPTURE: The Logi Options+ Actions Ring open over a demo call, showing the four Parley actions with their labels ("Screenshot / 2 taken", "Mark / 1 marked", the red square "Stop Recording", "Recording / 2 shots · 1 mark"). 0.13.0-beta.2 build, plugin installed. -->
<!-- ![The Parley actions in the Logi Actions Ring](assets/tutorial/logi-actions-ring.png) -->

### The command line

Parley's own binary is also a command-line tool: transcribe files, rename speakers, summarize a
transcript, download the models. See [CLI in the README](../README.md#cli).

---

## 10. Where your files live, and what never leaves the Mac

| What | Where |
|---|---|
| Recordings: audio, transcripts, summaries, screenshots | Your recordings folder, `~/Documents/Recordings` by default, one folder per day. Change it in Settings → General → Recording Folder. |
| Settings | `~/Library/Application Support/Parley/config.json` |
| Search index of the Meetings window | `~/Library/Application Support/Parley/library-index.sqlite`, rebuilt from your recordings if deleted. |
| Agent access log | `~/Library/Application Support/Parley/agent-access.jsonl` |
| Voice prints (0.13.0-beta.2, only if you turn voice memory on) | `~/Library/Application Support/Parley/voices/`, encrypted with a key in your Keychain. |
| Summary API key | Your Keychain, never a file. |

**Transcripts are never deleted.** Parley keeps the last 15 hours of audio by default and deletes the
oldest audio first when you go over (Settings → Audio → Audio Archive). Change the limit there.

### What never leaves the Mac

Recording, transcription, speaker detection, echo detection, search and playback all run on your Mac,
on open models. Parley has no account, no telemetry, no analytics and no crash reporting.

Meeting text leaves the Mac by two paths only. Both are off by default, and both are written into the
transcript it concerns:

1. **Your summary endpoint**, if you set one up and it isn't on this Mac (section 6). The transcript's
   `disclosure` record names the host it was sent to.
2. **An AI agent you allow** in Settings → Agents (section 8). Every read is logged before anything is
   returned, and the transcript is marked as read by that agent. From 0.13.0-beta.2 an allowed agent
   can also look at the screenshots you took, logged and stamped the same way.

Audio never leaves by either path. Models download only during setup or when you save a change in
Settings that needs one. The one other thing that can move your meetings is your own choice of
folder: if the recordings folder is synced to a cloud service, your files go with it, and Parley warns
you when it sees that.
