<div align="center">

<img src="Resources/hero.png" alt="Hey Codex: ChatGPT Voice, hands free, from anywhere on your Mac" width="820">

# Hey Codex

**Say "Hey Codex." ChatGPT Voice opens. Keep your hands where they are.**

[![Release](https://img.shields.io/github/v/release/minostauros/hey-codex?label=release&style=flat-square)](https://github.com/minostauros/hey-codex/releases/latest)
[![License](https://img.shields.io/badge/license-GPL--3.0-blue?style=flat-square)](LICENSE)

</div>

---

ChatGPT's desktop app opens Voice mode with a keyboard shortcut. Hey Codex sits in your menu bar, listens for a wake phrase, and presses that shortcut for you. That is the entire tool.

Nothing you say is recorded. Nothing leaves your Mac. No account, no signup.

ChatGPT's desktop app has to be installed, but it does not have to be running or in front. If it is closed, Hey Codex opens it in the background for you. Not having to go find the window is the point.

## Personal edition

Fork of [cyburke/hey-codex](https://github.com/cyburke/hey-codex). Download the Apple Silicon build from [Releases](https://github.com/minostauros/hey-codex/releases/latest), unzip it, and move the app to Applications. You can also build it locally using the commands below.

In ChatGPT Settings → Voice, assign **Voice chat hotkey**, for example **Control–Option–Shift–V**. Hey Codex reads it automatically and sends it once per wake. ChatGPT chooses the conversation. The helper does not create a separate empty chat.

Choose **Test Wake Phrase Without Starting Voice** in the menu to count detections. Choose **Finish Wake Phrase Test** to resume voice activation. **Test ChatGPT Voice Shortcut** tests the other half and reports when the floating panel could not be confirmed.

## Setup

Setup checks Microphone and Accessibility and includes an optional Screen Recording permission for finding the waveform button in a forked chat. Grant Accessibility and the app restarts itself to pick it up.

The **ChatGPT Voice Shortcuts** section in Hey Codex Settings shows the start and end shortcuts read from ChatGPT and explains when each is used.

Everything else lives in the menu bar icon: change your phrase, adjust sensitivity, or reopen setup from **Setup & Diagnostics**.

Once setup is done, Hey Codex starts itself when you log in, since it cannot hear you while it is not running. Turn that off from **Start at Login** in the menu, or in System Settings under General, Login Items.

**Keep the display awake while Hey Codex runs** requests a macOS idle-display assertion until you turn the option off or quit the app. It is off by default. This can postpone idle display sleep and screen saver activation where macOS honors the request. Managed screen saver settings and manual lock still apply.

Enable **Open and maximize the Voice chat window** in Hey Codex Settings to open the newly created Voice conversation and maximize its window when one new local chat can be identified. If the chat is saved only when Voice ends, it opens then.

**Keep audio output awake during Voice** also covers manually opened floating Voice panels once panel detection has been verified. **End Voice after silence** is off by default. The silence duration is configurable and defaults to 5 seconds. It needs macOS system audio permission, measures the microphone and ChatGPT audio locally, and checks local ChatGPT history for a completed reply and any active work. If the reply cannot be verified, the call stays open. Hey Codex uses the accessible Stop Voice control or reads the **End Active Voice Chat** shortcut directly from ChatGPT desktop’s keyboard settings. Assign that shortcut in ChatGPT to enable this fallback for calls started inside a chat. A confirmed floating Voice call opened by Hey Codex can also be ended with its Voice toggle.

To inherit a conversation’s context, turn on **Start Voice in a fork of a source chat** and enter a local Codex chat link. Hey Codex opens a new fork on each wake and checks the composer for the waveform button. This needs Screen Recording permission and an unlocked desktop with an active display. If the screen is unavailable or Hey Codex cannot find the Voice button, it uses the ChatGPT Voice hotkey. The source link stays in your local settings. **Keep audio awake while ChatGPT uses the microphone** also covers inline Voice started by hand and ChatGPT dictation when the keep-alive feature is enabled.

To end a Voice session, just tell ChatGPT Voice directly with anything like "Close this voice session" and it will do it. Hey Codex will notice and start listening again on its own. While an active Voice session is open, this tool stops listening, so your wake phrase does nothing.

It uses whichever microphone your Mac is set to, and follows along if you change it in **System Settings → Sound**. Settings has a picker if you'd rather pin one device.

## Your own wake phrase

"Hey Codex" is just the default. Pick **Use My Own Wake Phrase**, type what you want, and say it three times.

One and two syllable ordinary words work best. Invented names and acronyms are hit and miss. Two or three words beats one, since single words go off when you did not mean them. Hey Codex tests your phrase before you record and tells you if it looks unlikely to work.

If your recordings do not clearly contain the whole phrase, Hey Codex arms a shorter part of it instead of failing, and tells you what it settled on.

## Privacy

Wake-word detection runs on your Mac against a bundled offline model. No audio, no transcripts, no wake events leave it. No analytics.

There is one network request in the whole app: once a day it asks GitHub whether a newer release exists. It sends nothing about you, and Settings can switch it off.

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

The bundle lands in `dist/HeyCodex.app`. [CONTRIBUTING.md](CONTRIBUTING.md) has the invariants worth not breaking.

## Something broken?

[Open an issue.](https://github.com/minostauros/hey-codex/issues/new/choose) Please skip recordings and transcripts unless you are happy for them to be public.

## Credit

Hey Codex is a fork of **[littlemelon77/hey-claude](https://github.com/littlemelon77/hey-claude)**. The wake-word listener and the audio capture pipeline are that project's work. Hey Codex rebuilds the activation logic, the setup flow, and the interface around ChatGPT Voice.

Wake-word detection uses [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) by Xiaomi Corporation, Apache-2.0, against a keyword-spotting model from its own model releases. Full third-party attribution is in [NOTICE](NOTICE).

## Licence

**[GPL-3.0](LICENSE)**, inherited from the upstream project. You can use it, read it, modify it, and share it, commercially or not. A modified version you distribute has to stay GPL-3.0 with its source available. There is no warranty.

---

Not affiliated with, endorsed by, or connected to OpenAI. "ChatGPT" and the ChatGPT logo are trademarks of OpenAI, used here only to identify the application this tool works with.
