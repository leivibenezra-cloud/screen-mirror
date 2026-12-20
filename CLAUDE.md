# Screen Mirror – notes for Claude

Owner: Leivi. Works only from a phone, speaks Hebrew: reply in Hebrew, plain language, no jargon.
Never ask him to run terminal commands. He has a Windows PC only for installing the app (Sideloadly).

## What this is
Free iPhone → TV screen mirroring for TVs without AirPlay.
- `Broadcast/` ReplayKit broadcast upload extension. Captures frames, runs `MirrorPipeline`.
- `Core/` shared code (compiled into app, extension and the macOS self test):
  `FrameCanvas` (scale to fixed 1280x720 + rotate), `Encoders` (VideoToolbox H.264 + JPEG),
  `TSMuxer` (MPEG-TS), `HTTPServer` (Network.framework, port 8080), `Discovery` (SSDP, also
  unicast to every /24 host because iOS blocks multicast without Apple's entitlement),
  `DLNA` (AVTransport SetAVTransportURI/Play) + `SharedSettings` (App Group).
- `App/` SwiftUI app: pick TV, start broadcast (invisible RPSystemBroadcastPickerView).
- Endpoints: `/stream.ts` (DLNA TVs), `/` web page with `/mjpeg` + `/snapshot.jpg` fallback (TV browser).

## Build
No Mac here. `.github/workflows/build.yml` on GitHub macOS: XcodeGen (`project.yml`) → unsigned
build → ad-hoc codesign with entitlements → `ScreenMirror.ipa` published as a prerelease.
The `SelfTest` macOS tool runs the real pipeline with fake frames; its artifact (`selftest`)
holds direct.ts / net.ts / snapshot.jpg to check with ffprobe.
Install on the phone: Sideloadly with a free Apple ID (re-sign every 7 days).

See HANDOFF.md for status.
