# Handoff

## Status (2026-12-20)
- v1 written: DLNA cast (H.264 MPEG-TS), TV-browser mode (MJPEG), discovery, Hebrew UI.
- CI green; self test checked with ffprobe: 1280x720 H.264 TS decodes, portrait letterbox + cw90 rotation correct, MJPEG + snapshot OK, still-screen repeat works.
- Audio added (2026-12-20): app audio → AAC-LC (AudioConverter) → TS PID 0x101 + /audio.aac for the browser page; silence filled when the phone is quiet. CI checks media with ffmpeg (scripts/check-media.sh).
- Repo made public (owner, 2026-12-20) because private Actions were blocked by a billing problem.
- CI artifacts cannot be downloaded from the Claude container (blob host blocked); to inspect outputs, temporarily base64 them into the log.
- Not tested on a real iPhone/TV yet.

- Owner tested on PC browser (2026-12-20, phone on hotspot 172.20.10.1): mirroring works. Landscape was upside down → swapped .left/.right (build-7). Browser sound failed while a video played → cause: format switch 48k silence → 44.1k app audio mid-stream; AAC output now fixed 48 kHz stereo (build-7), browser page skips ahead when sound lags >1 s.

## Open / next
- build-7: landscape confirmed upright by owner. Browser sound still stuttered (<audio> live AAC + heavy MJPEG on hotspot).
- build-8: browser sound = /audio.pcm (48k s16le) played by Web Audio with adaptive cushion (0.12–0.4 s), drop when >0.4 s behind; MJPEG 15 fps q0.5; per-stream send limits (MJPEG dropped first). Tested in Chromium with a bursty mock server (stalls ≤0.5 s: 1 underrun at start, then smooth). /audio.aac kept as fallback.
- Owner to confirm build-8 sound.
- Per-brand TV quirks once the owner reports results.
