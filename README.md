<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.png">
    <img src="docs/assets/logo-light.png" alt="Legato" width="300">
  </picture>
</p>

<p align="center">Hold a key, talk, and the words land where your cursor is.<br>Voice dictation for the Mac that runs on your own machine.</p>

<p align="center"><img src="docs/assets/hero.png" alt="The Legato pill while listening, while transcribing, and after a failure" width="720"></p>

Legato is a small menu bar app. Hold `fn` in any app, say what you want to write, and let go. A second later the text is typed for you. The speech model runs locally on Apple Silicon, so nothing you say leaves the computer, there is no account, and there is no word limit.

In a score, *legato* tells the player to tie the notes together with no gap between them. That is the idea here: talking should flow into text without you thinking about the tool.

## Install

You need a Mac with Apple Silicon and macOS 14 or newer.

The quickest way is the zip on the [Releases page](https://github.com/Thiago-Pedroso/legato/releases). It is not notarized by Apple, so the first time macOS refuses to open it: go to System Settings, Privacy & Security, and click Open Anyway. Releases are signed with the same certificate every time, so the Microphone and Accessibility permissions carry over to the next version; only coming from 0.2.2 or older does macOS ask for them once more. If Accessibility then shows Legato switched on but the key does nothing, click Renew in Legato's checklist: it clears the stale grant so you can switch it on again.

Legato does not update itself. Once a day it asks GitHub whether a newer release is out, and if so the menu offers to download it.

To build it yourself you need the Xcode Command Line Tools (`xcode-select --install`). Xcode itself is not required.

```bash
git clone https://github.com/Thiago-Pedroso/legato.git
cd legato
make signing   # once, see the note below
make install   # builds Legato.app and copies it to /Applications
open /Applications/Legato.app
```

The first build takes a few minutes because it compiles the speech library.

`make signing` creates a self-signed identity in a keychain of its own. macOS remembers the Microphone and Accessibility permissions by signature, and without a stable one you would have to grant them again after every rebuild. You can skip it if you only build once.

## First run

Legato opens its settings window with a short checklist:

1. **Microphone**, to hear you.
2. **Accessibility**, to notice the dictation key and to type the text into other apps.
3. **Speech model**, a 630 MB download that starts on its own the first time Legato opens, while you grant the permissions, and picks up where it stopped if the connection drops. The first load also takes a minute or two while macOS prepares the model for your Mac. After that it loads in a fraction of a second.

At the bottom of the window there is a field to try a dictation right there.

If you use `fn` as the dictation key, macOS may also react to it by opening the emoji picker or switching keyboards. Legato tells you when that is the case. The fix is in System Settings, Keyboard: set "Press 🌐 key to" to "Do Nothing".

## Using it

| You do | Legato does |
|---|---|
| Hold `fn`, talk, release | Records while the key is down, then types the text |
| Tap `fn` twice | Keeps recording hands-free until you tap once more |
| Press `Esc` while recording | Throws the recording away |
| Click the pill after a failure | Tries the same audio again |

A small black pill appears above the Dock while Legato is busy. Bars that move with your voice mean it is listening. An arc that keeps drawing itself means it is transcribing, and if that takes more than a few seconds it shows a counter so you know it has not frozen. When it has nothing to say it stays out of the way.

Your audio is saved to disk before transcription starts. If anything goes wrong, the recording is still in the History tab and you can run it again, so a long dictation is never lost to a hiccup.

## Settings

**Dictation key.** `fn`, or the right Option, Command or Control key if your keyboard has no `fn`.

**Microphone.** The system default, or a specific one, so AirPods connecting in the middle of a call do not change where Legato listens. When the default is a Bluetooth headset, Legato records from the Mac's own microphone instead: a headset's microphone switches it to its call profile, which drops your music to phone quality and loses the first moments of speech while it switches. With the lid closed it uses the headset, and you can turn this off. Legato can also mute the Mac's speakers while it records, so the song playing does not end up in your dictation; it unmutes them when you finish, and leaves alone speakers you had muted yourself.

**Where transcription runs.** On this Mac, with Parakeet Ultra (the default) or the smaller Parakeet v3. Or through any service that speaks the OpenAI transcription API, such as Groq, OpenAI or a server of your own. With an API your audio is sent to that service; the key is stored in your keychain.

**Vocabulary.** Names and terms you want spelled your way, like `Claude Code` or the name of your company. With the local model, a second, smaller model (100 MB, downloaded the first time you add a term) listens to each dictation again for those terms. It only overrules the transcript where it heard something that is not an ordinary word or a known name, so "pensou" stays "pensou" even with `Pensy` on the list, and "o Artur" stays "o Artur" even with `OAuth`. Spelling that comes close to a term is corrected too. There are also literal replacements: say "my email", get your address.

In a test with a synthetic Portuguese voice reading 20 sentences at two speeds, with 19 of the author's terms, the transcript alone spelled 1 of 42 occurrences right. Spelling correction brought that to 19, and the second listen to 29. Of 40 recordings without any term, a few full of English like "abre um pull request no GitHub", none were changed.

**Suggestions from your projects.** Typing a vocabulary by hand is a chore nobody does. If you use Claude Code, run `make claude-command` once and then `/legato-vocabulary ~/Projects/my-project` in any session. It reads the prose in those folders (READMEs, notes, commit messages), picks out the names and jargon, and then tests each one: your Mac speaks the term with a synthetic voice and the speech model transcribes it. Terms the model already gets right are dropped. The rest wait in the Vocabulary tab, each showing how it was misheard, until you accept or dismiss them. Nothing is added on its own. The same steps work from a terminal with `Legato vocab candidates`, `probe` and `suggest`.

**Learning from your fixes.** When Legato gets a name wrong and you retype it, that is the best hint there is. For a minute after each dictation Legato rereads the text field it typed into, and if you turn one of its words into a name or term ("contabu" into "Contabo"), the term shows up among the suggestions. Rewording in ordinary language is ignored. Apps that do not expose their text, which includes many terminals, are skipped. You can turn this off.

**Cleanup.** An optional pass through a language model that removes filler words and fixes punctuation. It runs on Apple's on-device model when Apple Intelligence is on (macOS 26), so the text stays on your Mac, or through a chat API of your choice. It is off by default because it adds a short wait, and if the model is slow or unavailable the plain transcript goes through. You can keep it to the apps where it pays off, say the terminal where you talk to a coding agent, and leave your messages as you said them.

**History.** Every dictation with its audio. Copy it, listen to it, transcribe it again or delete it. Recordings live in `~/Library/Application Support/Legato`. If Legato feels slow or misses words only some of the time, Copy Diagnostics puts the timings of the last dictations on the clipboard (which microphone, how long it took to send sound, whether the model had to load), without anything you said, ready to paste into an issue.

## How fast is it

On an M5 MacBook, eight seconds of speech are transcribed in about 0.06 seconds once the model is in memory. Loading it from disk takes around 0.3 seconds.

Keeping that true is most of the engineering. People let go of the key on their last syllable, so when you are still mid-word Legato keeps listening until the sound drops, half a second at most, even when you let go in the short pause before your last word; when you stop talking before letting go, it waits a tenth of a second at most. In a room where other people are talking, their voices can keep it listening for that half second. Legato loads the model in the background right after it opens. After 15 minutes without dictating (you can change this) the model leaves memory. When you next press the key the microphone opens at once and the model loads while you are still talking, so the wait overlaps your speech instead of following it.

Parakeet handles 25 European languages. It was tested here mostly with Brazilian Portuguese full of English technical terms ("abre um pull request no GitHub"), which it gets right.

## Compare models on your own voice

The app binary can transcribe a file from the terminal. Record yourself, then:

```bash
/Applications/Legato.app/Contents/MacOS/Legato --transcribe me.wav
/Applications/Legato.app/Contents/MacOS/Legato --transcribe me.wav --model v3
```

Each run loads the model on its own, which takes a fraction of a second once Core ML has compiled it. For scripts that call it often, turn on **Share the model with the command line** under Settings, Transcription. With Legato open, `--transcribe` then hands the file to the app and uses the model already in memory, with the same vocabulary and corrections as a dictation. It goes through a Unix socket in `~/Library/Application Support/Legato` that only your user account can open; nothing listens on the network. When the app is closed, the setting is off, or `--model` asks for a model other than the one selected, `--transcribe` loads the model itself as before. Its output does not change either way; stderr says which path it took.

## Privacy

With the local model, audio and text stay on your Mac. Legato has no analytics and makes no network requests besides downloading the model once from Hugging Face and asking GitHub once a day for the latest version number, which carries nothing about you and can be turned off in General. If you turn on an API or the cleanup pass, the audio or text goes to the address you typed, and nowhere else. Learning from your fixes reads the field you dictated into for a minute, on your Mac, and keeps only the suggested term. The vocabulary scan is run by Claude Code, so the terms it reads from your folders go through your Claude account; skip it if those folders are confidential.

## What is not there yet

Legato is young. Very short utterances are its weak spot: a lone word like "teste" gives the model too little to tell which language it is hearing, and it sometimes answers in the wrong one. When a clip under two seconds comes back unsure and as a phrase in another language, Legato does not type it; the pill says it didn't catch that, and the History tab keeps what the model wrote. Whisper large-v3 turbo and Canary 1B, both forced to Portuguese, did no better on the same clips, so a second model is not the answer. Full sentences do not have this problem. The scan tests terms with synthetic voices, which do not pronounce things the way you do. The download is not notarized, which makes the first launch a little clumsier than building from source, and updates are downloaded by hand. Editing selected text by voice is on the list.

## Development

```bash
make test   # unit tests for the key handling, text processing and history
make run    # build and open build/Legato.app
```

The code is a Swift package with two targets. `LegatoCore` holds the logic that can be tested without a Mac's microphone or screen. `Legato` is the app.

`make dist` zips the app for someone else. Pushing a tag such as `v0.2.0` makes GitHub Actions run the tests and publish that zip as a release; with a Developer ID certificate and an App Store Connect key in the repository secrets (listed at the top of `.github/workflows/release.yml`) the app is also signed and notarized, so it opens on any Mac without a warning.

## Credits

Speech recognition is [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA, in the [Parakeet Ultra](https://huggingface.co/moondream/parakeet-ultra) version by Moondream, both under CC BY 4.0. It runs through [FluidAudio](https://github.com/FluidInference/FluidAudio), which is Apache 2.0. The vocabulary listener is the Parakeet CTC 110M model, through the same library. Legato owes its shape to the apps that made this kind of dictation feel normal: Wispr Flow, Superwhisper, Handy and VoiceInk.

## License

MIT. See [LICENSE](LICENSE).
