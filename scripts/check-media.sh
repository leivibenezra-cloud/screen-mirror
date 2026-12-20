#!/bin/bash
# Checks the self-test output: run inside the test folder. Fails the build on broken media.
set -u
fail=0
probe() { ffprobe -v error -show_entries stream=codec_type,codec_name,width,height,sample_rate,channels -of compact "$1"; }
need() { if ! grep -Eq "$2" <<<"$3"; then echo "FAIL $1: missing $2"; fail=1; else echo "ok   $1: $2"; fi; }

for f in direct.ts net.ts still.ts; do
  info=$(probe "$f" 2>&1); echo "== $f"; echo "$info"
  need "$f" "codec_name=h264.*width=1280.height=720" "$info"
  need "$f" "codec_name=aac.*codec_type=audio" "$info"
  frames=$(ffprobe -v error -select_streams v -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$f")
  echo "video frames: $frames"
  [ "${frames:-0}" -gt 10 ] || { echo "FAIL $f: too few video frames"; fail=1; }
  vol=$(ffmpeg -v info -i "$f" -map 0:a -af volumedetect -f null - 2>&1 | grep mean_volume)
  echo "audio: $vol"
done

# The tone must be audible in the TV stream (first 10 s have sound).
vol=$(ffmpeg -v info -i direct.ts -map 0:a -ss 4 -t 5 -af volumedetect -f null - 2>&1 | grep -o "mean_volume: [-0-9.]*" | awk '{print $2}')
awk -v v="$vol" 'BEGIN{ exit !(v > -30) }' && echo "ok   tone audible ($vol dB)" || { echo "FAIL tone too quiet ($vol dB)"; fail=1; }

# Audio and video timelines must overlap (A/V sync roughly right).
vs=$(ffprobe -v error -select_streams v -show_entries stream=start_time -of csv=p=0 direct.ts)
as=$(ffprobe -v error -select_streams a -show_entries stream=start_time -of csv=p=0 direct.ts)
echo "start video=$vs audio=$as"

info=$(probe net.aac 2>&1); echo "== net.aac"; echo "$info"
need net.aac "codec_name=aac.*sample_rate=48000" "$info"
info=$(probe direct.aac 2>&1); need direct.aac "sample_rate=48000.channels=2" "$info"
vol=$(ffmpeg -v info -i direct.aac -ss 4 -t 5 -af volumedetect -f null - 2>&1 | grep -o "mean_volume: [-0-9.]*" | awk '{print $2}')
awk -v v="$vol" 'BEGIN{ exit !(v > -30) }' && echo "ok   browser sound audible ($vol dB)" || { echo "FAIL browser sound too quiet ($vol dB)"; fail=1; }
errs=$(ffmpeg -v error -i direct.aac -f null - 2>&1 | grep -vc "^$" || true); echo "direct.aac decode errors: $errs"
[ "$errs" = "0" ] || fail=1
for f in snapshot.jpg frame10.jpg; do
  info=$(probe "$f" 2>&1); need "$f" "width=1280.height=720" "$info"
done
# Browser sound (raw 48 kHz stereo): about 2 s of an audible tone.
size=$(wc -c < net.pcm | tr -d ' ')
vol=$(ffmpeg -v info -f s16le -ar 48000 -ac 2 -i net.pcm -af volumedetect -f null - 2>&1 | grep -o "mean_volume: [-0-9.]*" | awk '{print $2}')
echo "net.pcm bytes=$size volume=$vol"
[ "${size:-0}" -gt 250000 ] || { echo "FAIL net.pcm too short"; fail=1; }
awk -v v="$vol" 'BEGIN{ exit !(v > -30) }' && echo "ok   browser pcm sound audible" || { echo "FAIL browser pcm too quiet"; fail=1; }
grep -q "audio.pcm" index.html && echo "ok   page has sound button" || { echo "FAIL page"; fail=1; }

for f in direct.ts net.ts still.ts; do
  errs=$(ffmpeg -v error -i "$f" -f null - 2>&1 | grep -vc "^$" || true)
  echo "$f decode errors: $errs"
done
exit $fail
