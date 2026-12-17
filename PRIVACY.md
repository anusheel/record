# Privacy Policy — Imagine Recall

**Effective Date:** December 12, 2026

Imagine Recall is designed from the ground up for **100% on-device data sovereignty**. We do not operate any backend servers, analytics, telemetry, crash reporting, or user accounts.

## 1. Data We Collect
**None.** Imagine Recall does not collect, transmit, sell, or share any personal data, audio recordings, screen recordings, transcripts, notes, or usage analytics with us or any third party.

## 2. On-Device Processing
- **Audio & Screen Recording:** All recordings are captured and saved locally on your device.
- **Transcription:** Speech-to-text runs 100% locally on Apple Silicon using an open-source on-device model. The only network request the app makes is a one-time download of the public speech model weights from Hugging Face (`huggingface.co`), verified by SHA-256 checksum.
- **Search, Titles & Live Insights:** Ask, smart titles, and Live Insights run locally on-device using Apple's on-device Foundation Models.

## 3. Optional iCloud Sync
If you enable iCloud Drive on your Apple devices, your recordings and transcripts sync exclusively through your own private Apple iCloud Drive container (`iCloud.iCloud.ai.imagine.record`). We have zero access to your iCloud data.

## 4. Permissions
- **Microphone:** Used strictly to record audio when you start a recording.
- **Screen & System Audio Recording (macOS):** Used strictly to record your screen and meeting audio when you start a screen recording.
- **Calendar (optional):** Read-only, on-device access used only if you enable Live Insights to surface relevant meeting context while recording.

## 5. Open Source & Contact
Imagine Recall is open source: https://github.com/anusheel/record  
For privacy questions or support, contact **anusheel@imagine.ai** or open an issue on GitHub.
