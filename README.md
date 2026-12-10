# Jotter

A Mac menu-bar app for meetings and dictation. It records your meetings, transcribes them on your Mac, writes notes with decisions, goals and actions, and files them in a folder of your choice. Holding one key dictates into any app.

## Install

Needs a Mac with Apple silicon and macOS 26 or later. In Terminal:

```
curl -fsSL https://raw.githubusercontent.com/jamiejefferson/jotter/main/install.sh | bash
```

Jotter appears as an icon in the menu bar. It checks for new versions every few hours: a Mac notification and a card in the panel say when one is ready, and "Update now" installs it and reopens Jotter. It waits if a meeting is recording or its notes are being written.

## First run

1. **Permissions.** The first dictation asks for Accessibility (to hear the key and paste for you) and the microphone. The first meeting asks for Screen & System Audio Recording, which Jotter uses for call audio only.
2. **Settings** (from the menu-bar panel):
   - **You:** your name and the names people call you, so actions given to you are marked as yours.
   - **Notes folder:** where notes are filed. The default is `~/Documents/Jotter`. An Obsidian vault works well.
   - **Connection:** paste an OpenRouter key from [openrouter.ai/keys](https://openrouter.ai/keys). Meeting notes and dictation tidying use it, billed to your OpenRouter account. Recording, transcripts and basic tidying work without one.

## Use

- **Dictate:** hold right ⌘, speak, let go. The words are pasted where you were typing. Hold Shift too to say a correction, such as "change Thursday to Friday" or "scratch that".
- **Meeting:** double-tap right ⌘ to start and stop (or ⌃⌥⌘J). One small floating strip shows the time, the views, Pause and Stop. Drag it anywhere, as you would a window, and it stays there. The three controls on its left close it, minimise it to the strip and expand it.
- **Views during a call:** the strip reads Brief, Notes, Transcript and Jotter. Click a word to open that view under the strip and click it again to fold it. Resting the pointer on a word shows the view until the pointer leaves.
  - **Brief:** a short briefing for today, the questions to raise drafted from the pre-read, then the open questions and the actions to chase from the project's earlier notes. Tick one off and it is ticked in the note it came from. Add a question for this call, or delete one so it does not come back.
  - **Notes:** "Write notes so far" writes notes from everything said up to now while the recording carries on.
  - **Transcript:** the words of the call a few seconds after they are said, labelled You and Call.
  - **Jotter:** every 5 minutes Jotter reads the call so far and adds up to three remarks: a question worth asking, an idea, or something left unsettled. Each is one line that opens for more, and the newest shows under the strip for 8 seconds. The ask field answers questions about the meeting from the transcript, and the answers are added to the note. Start a question with "look up" to search the web.
- **Right ⌘ keys:** while Jotter is on screen, hold right ⌘ and press 1 to 4 for a view, J to ask, N for notes so far, B to fold, P to pause, full stop to stop, or R to record when Jotter asks. The app in front does not receive those keys. Hold right ⌘ for a moment to see them. Turn them off in Settings › During a call.
- **Voice note:** ⌃⌥⌘N records your mic only.
- **Before a call:** Jotter asks "Jot notes for this meeting?" three minutes before a calendar meeting that has other people or a call link, or when Teams, Zoom, FaceTime or a browser call has used the microphone for 15 seconds. It shows who is invited, what the invite says and the project matched from it, which you can change by choosing a folder. Drop notes, a document or an email on it, or paste or type some context, and Jotter drafts questions to raise in the meeting; it reads Word, PDF, PowerPoint, Excel, RTF, HTML and text. Those questions appear in the Brief, Jotter prompts you with the ones the call has not covered, and the notes use the pre-read for names and background. "Record now" starts; "Start at 14:00" shrinks to a strip and records by itself at that time. "Not this time" can also stop Jotter asking about that meeting series, about calls with no invite, or for the rest of the day; Settings lists what you refused. If you're recording and the call app lets go of the microphone for 45 seconds, a notification offers to stop and write the notes. Turn the question off in Settings › General.
- **After a call:** the strip shows progress and then "Notes ready" with Open, Copy notes and Share actions. Open shows the notes and transcript with the ask field beside them.
- **Tasks:** actions in a note are plain bullets. "Add to tasks" on an action turns it into a tick box, for task tools that read tick boxes from your notes.
- **Meetings window:** every meeting with its notes and transcript, with copy, share and "Ask about this meeting". "Filed in" moves a note to another project, or to any folder you choose.
- The key can be changed in Settings (right ⌘, right ⌥, right ⌃ or Fn).

Notes go to `<notes folder>/Projects/<project>/Meetings/`, to any other folder you choose for a meeting, or to `<notes folder>/Meetings/Needs filing/` when the place is unclear, with the transcript beside them. Each note keeps a "My notes" section that survives rewrites.

## Privacy

- Audio and transcripts stay on your Mac. A pre-read is kept with its recording as `preread.md`, and is sent to the model with the briefing, Jotter's reads during the call and the notes. Transcription uses Apple's on-device speech engine.
- Transcripts are sent to a model through OpenRouter to write notes, to let Jotter join in during a call, and to answer what you ask. Dictated text is sent to tidy it (Tidy setting only). Jotter asks OpenRouter to use only providers that neither store nor train on what is sent.
- A web look-up sends a short search query to a web search provider. Jotter writes the query without names of people, clients or projects. It searches only when you ask it to, unless you switch on "Look things up without being asked".
- The open sheet is left out of your screen share unless you switch on "Show the open sheet when sharing your screen".
- Recordings are in `~/Library/Application Support/Jotter/Recordings/`. Your OpenRouter key is in `~/Library/Application Support/Jotter/Keys/`, readable only by your Mac user.
- `keys.log` in the same folder records what the dictation key did (pressed, released, listening, or why a press was ignored) so a missed press can be traced. It never records which other keys you type.
- Feedback sends only what you type, with Jotter's and macOS's version numbers, and your name if you tick the box.

## Feedback

Use **Feedback** in the menu-bar panel. It goes to the people building Jotter.

## Build from source

```
./build.sh                 # builds and installs ~/Applications/Jotter.app
./release.sh               # builds dist.nosync/Jotter.zip and publishes a GitHub release
```

The build signs with the "IDEalize Local Signing" certificate when it is present, so macOS keeps permissions across updates; otherwise it signs ad hoc. Never rebuild while a recording is running: a `.caf` file in the Recordings folder means one is.

### How audio is stored

Each track is written as it arrives to a 32-bit float `.caf`, which survives a crash or power loss. On stop it is compressed to AAC `.m4a`, and the `.caf` is deleted once the `.m4a` is checked to be the full length. A `.caf` left by a crash is compressed on the next launch.

### Development checks

```
B=~/Applications/Jotter.app/Contents/MacOS/Jotter
$B --selftest-mic 5 /tmp/jt-mic      # records the built-in mic for 5 s
$B --selftest-call 5 /tmp/jt-call    # records system audio for 5 s
$B --selftest-recover                # compresses unfinished recordings
$B --selftest-dictate <audio file>   # streams a file through dictation and times it
$B --selftest-tidy "<text>"          # Light and Tidy versions of some text
$B --selftest-correct "<text>" "<instruction>"
$B --selftest-notes <recording>      # writes and files notes for a recording
$B --transcribe <recording>          # transcribes a recording on the Mac
$B --live-check <recording>          # streams a saved meeting through the live transcript and compares the words
$B --join-check <recording> [minutes] ["question"]   # one read of the call so far, then one answer
$B --lookup-check "<search query>"   # one web look-up with its sources
$B --task-check <copy of a recording>   # adds and removes one action from tasks
$B --preview-brief <project> <card|waiting|bar|whisper|keys|result|panel> <seconds>   # shows one state of the strip (JOTTER_PREREAD=<file> adds a pre-read)
$B --preread-check <file>…           # the text a pre-read takes from each file
$B --render-check <folder>           # renders the wordmark and controls to PNGs
$B --mic-users [pid]                 # apps using the microphone now, or the app that owns a process
$B --show-meetings | --show-settings | --show-feedback
```

### Code

| File | Role |
|---|---|
| `Capture.swift` | Built-in mic and call audio through Core Audio (a process tap for call audio). |
| `TrackWriter.swift` | Mono mixdown, crash-safe writing, compression. |
| `Recorder.swift` | Start, stop, pause, levels, shortcuts, saving and recovery. |
| `Transcribe.swift` | On-device transcription of both tracks into one timeline. |
| `MeetingNotes.swift` | Notes prompt, model call, filing and new projects. |
| `Dictation.swift` | Hold-to-dictate, tidying, spoken corrections, name fixes. |
| `Updater.swift` | Checks GitHub releases, notifies, and installs updates in place. |
| `CallWatcher.swift` | Notices a calendar meeting about to start or a call app using the microphone and offers to start or stop a recording; owns Jotter's notifications. |
| `PromptCard.swift` | The question before a meeting, refused meetings, the folder chooser and today's calendar. |
| `Deck.swift` | The one floating surface: strip, question, views and the after-call result. |
| `Live.swift` | The live transcript during a call. |
| `Companion.swift` | Jotter's reads of the call, the ask field, look-ups and notes so far. |
| `Keys.swift` | The right ⌘ keys. |
| `PreRead.swift` | The pre-read: reads dropped files, messages and pasted text, and the box that shows them. |
| `Brief.swift` | The call brief: reads a project's earlier notes, writes ticks back, matches invites to projects, writes the briefing. |
| `ModelAccess.swift` | OpenRouter (or Equip, which was KeyBus) connection and key files. |
| `Profile.swift` | Per-person settings: name, notes folder, calendar. |
| `WorkCalendar.swift` | Optional match to a calendar invite through the Composio CLI. |
| `JotterApp.swift`, `MeetingsWindow.swift`, `SettingsWindow.swift`, `ConnectionView.swift`, `Theme.swift` | The rest of the interface. |
| `SelfTest.swift` | Command-line checks. |

## Licence

MIT. See `LICENSE`.
