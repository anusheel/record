# Imagine Recall

100% on-device voice and screen recorder for **macOS** and **iOS** with live streaming transcription, local Q&A search across your recordings, word-level playback highlighting, and optional on-device Live Insights.

Works in Airplane Mode. No account. No login. No backend or database on our side. Zero tracking. Free forever (AGPL-3.0).

## Download

- **Homebrew (macOS Apple Silicon, recommended):**
  ```bash
  brew install --cask anusheel/tap/imagine-recall
  ```
- **macOS Direct Download (Developer ID Signed & Apple Notarized):** [Download Imagine-Recall-macOS.dmg](https://github.com/anusheel/record/releases/latest/download/Imagine-Recall-macOS.dmg)
  - *Note:* Signed with Apple Developer ID (Hardened Runtime) and notarized by Apple — zero Gatekeeper warnings. Unsandboxed so optional Full Disk Access for local Apple Mail and Apple Notes Live Insights works.
- **Build from source:** See [Build & Run](#build--run) below.

## Privacy & Security Architecture

Imagine Recall is designed so every privacy claim is directly verifiable in this repository:

- **Zero backend / zero telemetry:** There is no server, no analytics SDK, no crash reporter, and no account system anywhere in the codebase.
- **All network activity (exhaustive):**
  1. **One-time open voice model download** on first launch from an immutable Hugging Face commit ([`anusheel/imagine-record-asr`](https://huggingface.co/anusheel/imagine-record-asr)). Every downloaded file is **SHA-256 verified** against the manifest before activation; cached local models are checked by file size.
  2. **Your own Apple iCloud Drive:** When signed into iCloud, recordings default to your private iCloud Drive container (`iCloud.iCloud.ai.imagine.record`) so your Mac and iPhone stay in sync without any third-party server. You can switch to a local-only folder anytime in macOS Settings.
  3. **Optional Mac → iPhone Live Insights sync (off by default):** If you explicitly enable **Sync Insights to iPhone (iCloud Drive)** in macOS Settings, your Mac writes a compact JSON summary (up to 350 recent Mail, Notes, and Calendar items) to `.context/insights_context.json` inside your private iCloud Drive container so your iPhone can surface Live Insights too. When off, Mail and Notes stay strictly on your Mac.
- **100% on-device inference:**
  - Speech-to-text runs locally on Apple Silicon GPU via Metal (`cohere-metal`, pinned to an immutable commit).
  - Ask Q&A and Live Insights run locally via Apple's on-device `FoundationModels`.
- **Plain local files:** Every recording is stored as standard files you own (`recording.m4a`, optional `recording.mov`, `transcript.md`, `transcript.json`).

## Features

- **macOS Menu Bar App:**
  - Record microphone + system/call audio (`⌥R`) or voice + screen (`⌥S`).
  - Floating live transcript Recall Panel (`⌥L`).
  - Native ChatGPT-style Ask & Search workspace (`⌥K`) with chat history, timeframe filters, Calendar date-jump, tap-any-word playback seek, Delete, and Continue Recording.
  - Structured on-device meeting notes & summaries with rich-text copy (`HTML`, `RTF`, and Markdown) for Slack, Apple Notes, Notion, Gmail, and Obsidian.
  - Optional on-device Live Insights across Apple Mail, Apple Notes, Apple Calendar, and Past Recordings (individually toggleable in Settings).
- **iOS Companion App:**
  - Voice Memos-style recorder with live streaming transcript, background audio recording, Continue any past recording, and quick Delete after finishing.
  - Native Ask tab with swipe-right Chat History drawer and on-device Q&A.
  - Swipe-right Live Insights pane with sample animation preview, inline source controls, and optional iOS Calendar, Past Recordings, and Mac-synced context.
  - Word-level karaoke playback highlighting and tap-any-word seek for both audio and screen recordings.

## Build & Run

Requires **Apple Silicon**, **macOS 15+** (macOS 26+ for on-device `FoundationModels`), and **Xcode 16+**.

```bash
# Build and bundle the macOS app locally (unsandboxed, Hardened Runtime if signed)
APP_DEST="$HOME/Applications/Imagine Recall.app" ./scripts/bundle.sh
open "$HOME/Applications/Imagine Recall.app"

# Generate Xcode project for both macOS and iOS targets
xcodegen generate
open Record.xcodeproj
```

## License & Support

Copyright © 2026 Anusheel Bhushan. Licensed under the [GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE).

This project is provided as-is. If something is not working as expected, please submit a pull request on GitHub.
