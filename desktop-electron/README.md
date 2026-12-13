# wisprM Electron

This app runs on Apple Silicon macOS. It transcribes with a bundled copy of multilingual OpenAI Whisper Small in FP16 GGML format. It uses Python and FFmpeg from the existing desktop runtime for audio decoding.

## Run locally

Use Git LFS, Node.js 22.12 or later, Python 3.12 or 3.13, CMake, and Xcode command-line tools. If you already set up the desktop runtime, skip the `make` command. From the repository root, run:

```sh
make -C desktop setup-runtime
git lfs install --local
git lfs pull
cd desktop-electron
npm ci
npm run setup:whisper
npm start
```

The model lives in [models/ggml-small.bin](models/ggml-small.bin) and is versioned with Git LFS. It was converted from OpenAI’s official multilingual Small checkpoint using whisper.cpp 1.9.6. The `setup:whisper` command verifies the checked-out model and builds the inference executable in `.whisper-build/assets`. Transcription runs offline. Electron never requests model weights from Hugging Face.

## Build a macOS app

After preparing the assets, run `npm run package:mac` from `desktop-electron` and open `dist/wisprM Electron-darwin-arm64/wisprM Electron.app`. The bundle contains whisper.cpp and about 466 MiB of weights. It is ad-hoc signed for local use and still uses the installed Python and FFmpeg audio decoder.

## Use

- Click **Start dictation** and allow microphone access when macOS prompts. Click **Finish dictation** to transcribe, or wait for the three-minute recording limit.
- While recording, the floating **Listening** indicator shows the input level and elapsed time. Click its square to finish or its × to discard the recording.
- **Control–Option–Space** starts and finishes recording while the app is running. If the Swift app has registered that shortcut first, use the recording button or quit the Swift app and relaunch Electron.
- **Import audio…** opens an existing audio file up to 100 MiB and ten minutes of decoded audio. The app reads the original in place.
- Completed text is copied automatically. Edit it in the transcript area, use **Show original** to see the original text, and click **Copy** to copy the displayed version.

If macOS previously denied microphone access, grant it to the development app in **System Settings → Privacy & Security → Microphone** and relaunch.

## Migration coverage

The Electron app uses the native app’s workspace layout. **Models** shows whether the bundled Whisper files are available. **Settings** offers automatic language detection, English, and Spanish, plus opt-in session history for up to 30 transcripts. The Electron app still needs model selection, Parakeet, the native formatting and polishing pipeline, Accessibility insertion, persisted history and iCloud sync, and menu-bar controls for parity with the Swift build.

Run `npm run check` for JavaScript syntax validation.
