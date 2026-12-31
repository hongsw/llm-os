# llmos-qemu with a sound server of its own, for scripts/sound-test.py: QEMU's
# virtual sound card gets a microphone and a speaker that run at the speed of
# real ones, without any of the host's. $SOUND_TEST/mic.raw (16 bit stereo at
# 48 kHz) is what the microphone hears, $SOUND_TEST/speaker.raw what was played.
FROM llmos-qemu
RUN apt-get update && apt-get install -y --no-install-recommends pulseaudio pulseaudio-utils libasound2-plugins \
    && rm -rf /var/lib/apt/lists/*
COPY <<'EOF' /etc/asound.conf
pcm.mic { type pulse device mic.monitor }
pcm.speaker { type pulse device speaker }
EOF
COPY <<'EOF' /with-sound
#!/bin/sh
export HOME=/tmp XDG_RUNTIME_DIR=/tmp/run PULSE_SERVER=unix:/tmp/pulse
mkdir -p -m 700 $XDG_RUNTIME_DIR
f="format=s16le rate=48000 channels=2"
pulseaudio -n --daemonize=no --exit-idle-time=-1 --disallow-exit --log-target=stderr --log-level=error \
  -L "module-null-sink sink_name=mic $f" -L "module-null-sink sink_name=speaker $f" \
  -L "module-native-protocol-unix socket=/tmp/pulse auth-anonymous=1" 2>/dev/null &
until pactl info >/dev/null 2>&1; do sleep 0.05; done
raw="--raw --format=s16le --rate=48000 --channels=2"
[ ! -e "$SOUND_TEST/mic.raw" ] || while :; do cat "$SOUND_TEST/mic.raw"; done | pacat --playback --device=mic $raw &
[ ! -e "$SOUND_TEST/speaker.raw" ] || pacat --record --device=speaker.monitor --latency-msec=2 $raw >> "$SOUND_TEST/speaker.raw" &
exec "$@"
EOF
RUN chmod 755 /with-sound
ENTRYPOINT ["/with-sound"]
