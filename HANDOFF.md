# Handoff

## Status (2026-12-20)
- v1 written: DLNA cast (H.264 MPEG-TS), TV-browser mode (MJPEG), discovery, Hebrew UI.
- CI green; self test checked with ffprobe: 1280x720 H.264 TS decodes, portrait letterbox + cw90 rotation correct, MJPEG + snapshot OK, still-screen repeat works.
- Audio added (2026-12-20): app audio → AAC-LC (AudioConverter) → TS PID 0x101 + /audio.aac for the browser page; silence filled when the phone is quiet. CI checks media with ffmpeg (scripts/check-media.sh).
- Repo made public (owner, 2026-12-20) because private Actions were blocked by a billing problem.
- CI artifacts cannot be downloaded from the Claude container (blob host blocked); to inspect outputs, temporarily base64 them into the log.
- Not tested on a real iPhone/TV yet.

## Open / next
- Check rotation direction for landscape on a real phone (.left/.right mapping in SampleHandler).
- Per-brand TV quirks once the owner reports results.
