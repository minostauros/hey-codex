<div align="center">

<img src="Resources/hero.png" alt="Hey Codex: ChatGPT Voice, hands free, from anywhere on your Mac" width="820">

# Hey Codex

**Say "Hey Codex." ChatGPT Voice opens. Keep your hands where they are.**

[![Release](https://img.shields.io/github/v/release/minostauros/hey-codex?label=release&style=flat-square)](https://github.com/minostauros/hey-codex/releases/latest)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square)](LICENSE)

</div>

---

Hey Codex is a macOS menu bar app that detects a wake phrase on your Mac and opens Voice in ChatGPT. Install the ChatGPT desktop app first. Hey Codex can open it in the background if it is closed.

## Setup

Download the Apple Silicon build from [GitHub Releases](https://github.com/minostauros/hey-codex/releases/latest), unzip it, and move it to Applications.

1. In ChatGPT Settings → Voice, assign **Voice chat hotkey**, for example **Control–Option–Shift–V**. Hey Codex reads it automatically. You can also assign **End Active Voice Chat** in ChatGPT’s keyboard shortcuts so Hey Codex has a dedicated way to close an active call.
2. Open Hey Codex and allow Microphone and Accessibility. Screen Recording is optional for starting Voice from a forked chat. If macOS asks you to reopen the app after granting Screen Recording, Hey Codex returns to setup.
3. Use **Test ChatGPT Voice Shortcut** to test the shortcut. Hey Codex confirms the launch by checking ChatGPT’s microphone activity and local Voice session history. Use **Test Wake Phrase Without Starting Voice** to count wake detections, then choose **Finish Wake Phrase Test** to resume voice activation.

The **ChatGPT Voice Shortcuts** section in Hey Codex Settings shows the start and end shortcuts read from ChatGPT. Use **Setup & Diagnostics** to revisit permissions. After setup, Hey Codex starts at login. Turn it off from **Start at Login** in the menu or System Settings → General → Login Items.

Hey Codex follows the Mac’s default microphone. Use the microphone picker in Settings to select a specific input.

## Voice options

- **Start Voice in a fork of a source chat** opens a new fork of the local Codex chat you choose and selects the waveform button to inherit the source chat’s context. Button detection needs Screen Recording and an unlocked desktop with an active display. If the button cannot be selected, Hey Codex tries the configured Voice hotkey. macOS can block the hotkey on the lock screen.
- **Open and maximize the Voice chat window** opens the conversation and maximizes the main window when Hey Codex can identify the chat. A conversation saved only after the call ends is opened then.
- **Keep audio output awake during Voice** starts at wake phrase detection. For calls started directly in ChatGPT, it starts once Hey Codex confirms the active Voice session. It stops if launch fails or when the call and any Hey Codex end sound finish.
- **End Voice after silence** is off by default, with a configurable interval of 5 seconds. It uses system audio permission to measure both sides of the call and checks local history for a completed reply and any active work. Hey Codex tries the Stop Voice control first, then the configured **End Active Voice Chat** shortcut if the same session stays open and still meets the end conditions.
- **Voice end sound** plays after Hey Codex requests a close and confirms the session ended. It uses the sound from the installed ChatGPT app when available. Choose **Choose WAV…** to use your own sound or **Use ChatGPT Sound** to restore the default. An existing `Voice End.wav` in the Hey Codex Application Support folder is still used.
- **Keep the display awake while Hey Codex runs** is off by default. It requests a macOS idle-display assertion that can postpone display sleep and the screen saver. Manual lock and managed screen saver policies still apply.

If wake-triggered setup is still in progress after two seconds, Hey Codex plays one Korean voice announcement. It stops the announcement before selecting the Voice button or sending the shortcut.

You can also end a call with ChatGPT’s Voice controls or its end shortcut. Hey Codex resumes wake detection when the call closes.

## Your own wake phrase

On macOS 26 or newer, **Use Apple SpeechTranscriber for Korean wake phrases** enables an on-device Korean recognizer. Enter a Hangul phrase such as **짱구야** in Settings. Hey Codex checks the start of each spoken phrase locally and keeps the English enrollment available when you switch back. The first use may download Apple's Korean speech model.

For an English wake phrase, choose **Use My Own Wake Phrase** from the menu, type the phrase, and say it three times.

One and two syllable ordinary words work best. Invented names and acronyms are hit and miss. Two or three words beats one, since single words go off when you did not mean them. Hey Codex tests your phrase before you record and tells you if it looks unlikely to work.

If your recordings do not clearly contain the whole phrase, Hey Codex arms a shorter part of it instead of failing, and tells you what it settled on.

## Privacy

- **Wake detection** is local. English uses the bundled sherpa-onnx model. Korean uses Apple’s on-device SpeechTranscriber. macOS can download or update Apple’s speech model. Hey Codex processes wake audio and recognition results in memory and does not send them to a server.
- **Enrollment and settings** stay local. English enrollment clips are normally discarded after enrollment. If you explicitly enable the developer diagnostic marker, enrollment clips and a diagnostic log can be saved to disk. The configured wake phrase, selected microphone and source chat ID are stored in local settings.
- **Voice calls** are handled by ChatGPT, including the audio you send during the call. Hey Codex reads local session and reply metadata to detect whether a call is open or an answer is complete. When automatic ending is enabled, it measures local microphone and ChatGPT audio levels. The optional context-fork feature captures the ChatGPT window in memory to locate the Voice button.
- **Diagnostics and updates** have separate purposes. Hey Codex logs status and timing locally and uses per-run aliases such as `mic-1` for input devices. It has no analytics integration. It checks GitHub for releases on request or on a daily schedule when enabled. Turning off automatic checks leaves manual checks available.

## Known limits

- Not notarized: this is free software with no paid Apple Developer account behind it. A zip from the releases page will be blocked until you approve it in System Settings.
- Updates are not automatic. Hey Codex tells you when a release exists and you install it.
- Upgrading can re-prompt for Microphone and Accessibility.
- It is a wake-word tool, so it will occasionally miss you or trip on something that sounds close. Sensitivity is adjustable.

## Build it yourself

Needs macOS 14.4 or later and Swift 6.

```bash
git clone https://github.com/minostauros/hey-codex.git
cd hey-codex
./scripts/fetch-sherpa.sh
./scripts/fetch-models.sh
swift test
./scripts/build-release.sh
```

The bundle lands in `dist/HeyCodex.app`. See [CONTRIBUTING.md](CONTRIBUTING.md) for development and test guidance.

Maintainers can run **Publish Hey Codex** manually from GitHub Actions on `main`. Enter the version from `scripts/Info.plist` as `X.Y.Z`. The workflow uses the repository’s signing secrets, builds and tests the app, and publishes a signed ZIP and SHA-256 checksum to GitHub Releases.

## Something broken?

[Open an issue.](https://github.com/minostauros/hey-codex/issues/new/choose) Please skip recordings and transcripts unless you are happy for them to be public.

## Credit

This edition forks [cyburke/hey-codex](https://github.com/cyburke/hey-codex), which builds on the wake-word listener and audio capture pipeline from [littlemelon77/hey-claude](https://github.com/littlemelon77/hey-claude).

Wake-word detection uses [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) by Xiaomi Corporation, Apache-2.0, against a keyword-spotting model from its own model releases. Full third-party attribution is in [NOTICE](NOTICE).

## Licence

**[GPL-3.0](LICENSE)**, inherited from the upstream project. You can use it, read it, modify it, and share it, commercially or not. A modified version you distribute has to stay GPL-3.0 with its source available. There is no warranty.

---

Not affiliated with, endorsed by, or connected to OpenAI. "ChatGPT" and the ChatGPT logo are trademarks of OpenAI, used here only to identify the application this tool works with.
