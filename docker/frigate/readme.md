# Frigate

NVR for the UniFi Protect cameras. Object detection runs on the Intel Arc A310
via OpenVINO; the cameras themselves are pulled from the UDM through go2rtc.

## Deploying

```bash
ssh root@docker-01 'bash -l -c "/root/homelab/docker/deploy.sh frigate"'
```

`deploy.sh` injects `FRIGATE_MQTT_*` and `FRIGATE_STREAM_*` from 1Password in memory via `op run`
(`frigate/.env.tpl`), hashes `config/frigate.yml` into the `homelab.config-sha`
label, and runs `docker compose up -d`. Frigate resolves `"{FRIGATE_*}"`
placeholders natively at startup and has no reload endpoint, so changing
`config/frigate.yml` changes the label and makes Compose recreate the container
automatically — while unchanged deploys leave Frigate running untouched.

No secrets live in `config/frigate.yml`; edit it directly and commit.

## Upgrading

The image tag and the `version:` at the bottom of `config/frigate.yml` **must move in
the same commit**.

Frigate migrates a config it considers older than the running release, and the
config models are `extra="forbid"`, so a schema change that isn't reflected in
`config/frigate.yml` is a hard startup failure. Keeping `version:` current means no
migration runs at all — which is the point, but it has a consequence:

> **Migrations supply defaults. A version-pinned config gets none of them, so
> anything a migration would have set has to be written down explicitly.**

That is not theoretical. `detect.enabled` defaults to `False` and was only ever
set by `migrate_016_0()`. Pinning `version:` to `0.18-0` turned object
detection off on every camera while recording carried on normally — silent,
because `motion.enabled` is independent and continuous recording never stopped.
Hence the explicit `detect: enabled: true`.

Before bumping, read the release notes for removed keys, then verify against
the real image rather than guessing:

```bash
# validate the config against the new version (dummy env vars satisfy EnvString)
docker run --rm --entrypoint python3 \
  -e CONFIG_FILE=/config-src/frigate.yml \
  -e FRIGATE_MQTT_HOST=mqtt.example.local \
  -e FRIGATE_MQTT_USER=test \
  -e FRIGATE_MQTT_PASSWORD=test \
  $(printf -- '-e FRIGATE_STREAM_%s=test ' FRONT_HQ FRONT_LQ FRONTDOOR_HQ FRONTDOOR_LQ GARAGE_HQ GARAGE_LQ PACKAGECAM INDOOR_HQ INDOOR_LQ) \
  -v /root/homelab/docker/frigate/config:/config-src:ro \
  ghcr.io/blakeblackshear/frigate:<tag> -u -m frigate --validate-config
```

Renovate is set to `automerge: false` for this stack. A Frigate `0.x` bump is a
semver *minor*, so the global "never automerge major" rule does not catch it.

## Why the config is mounted as a directory

`compose` binds `./config` (the directory) to `/config-src`, and `CONFIG_FILE`
points Frigate at `/config-src/frigate.yml`. It is deliberately not a single-file
bind of `frigate.yml`.

Docker resolves a single-file bind to an inode once, at container creation, so
an atomic replace (such as `git pull` rewriting a modified file) leaves the
container reading the old, unlinked inode until a full recreate. Frigate also
writes `.runtime_state.json.lock` beside `CONFIG_FILE`, which requires the
directory itself to be writable. A directory bind solves both.

`/config` can't hold the config instead: that's the data dir bind
(`frigate.db`, `model_cache`, jwt secret).

## Detector

`device: GPU`, not `AUTO`. `AUTO` silently falls back to the CPU when the
OpenVINO GPU plugin can't initialise — detection keeps working, so the only
symptom is CPU load. Pinning it makes a broken Level Zero / compute-runtime
stack fail loudly on NixOS rather than silently degrading to CPU.

The model is the SSDLite MobileNet v2 bundled in the image at
`/openvino-model/`. `labelmap_path` is set explicitly; without it the bundled
model's classes are offset by one and people get detected as "bicycle".

0.18 rebuilt this model's OpenVINO conversion specifically because the previous
one produced ops the GPU plugin handled badly, so the GPU pin benefits from it.

## Cameras

Every camera pulls two go2rtc streams, low-res for `detect` and high-res for
`record`, except `packagecam` which only exposes one and uses it for both.

| camera | detect | record |
|---|---|---|
| `frigate_front` | 640×360 @ 3 fps | 2688×1512 |
| `frigate_frontdoor` | 480×360 @ 3 fps | 1600×1200 |
| `frigate_garage` | 640×360 @ 3 fps | 2688×1512 |
| `frigate_indoor` | 640×360 @ 3 fps | full size |
| `frigate_packagecam` | 800×600 @ 3 fps (scaled from 1600×1200) | 1600×1200 |

`packagecam` has its own `motion` settings because it is pitch black at night.
Frigate's default `improve_contrast` stretches each frame to full range, so on a
black frame it amplified sensor noise into motion on every frame, and Frigate
used about twice its usual CPU from 00:00 to 07:00. With contrast stretching off,
the default `threshold: 30` is too coarse: at 20, a replay of recorded footage
already missed a person in daylight. At 12 it caught all 56 person events tested,
with no motion in the dark.

Stream URLs use `rtspx://`, which is go2rtc's UniFi Protect scheme. It is the
equivalent of the `rtsps://…?enableSrtp` URL that the Protect UI hands out —
drop the scheme's `s`, drop the query string. Both forms work, but keep the
whole file on `rtspx://` so they stay comparable.

`preset-vaapi` is used instead of `preset-intel-qsv-h264` because VA-API talks
directly to `iHD_drv_video.so` without QSV's extra translation layer (~43% less
FFmpeg CPU on the Arc A310) and works for both H.264 and H.265.

`preset-record-generic-audio-copy` stream-copies both video and Protect's native
AAC-LC audio (`-c copy`) instead of resampling/re-encoding to 44.1 kHz AAC
(`preset-record-ubiquiti`), cutting recording FFmpeg CPU by ~70%. `frontdoor`
and `packagecam` send 48 kHz AAC-LC; `front` and `garage` send 16 kHz AAC-LC.
If 16 kHz recordings fail to play back with audio in a browser, override
`ffmpeg.output_args.record: preset-record-ubiquiti` on `frigate_front` and
`frigate_garage` (or switch them to `preset-record-generic` to drop audio).

`OPENCV_FOR_THREADS_NUM=1` in `docker-compose.yaml` keeps each camera's OpenCV
motion/crop pipeline single-threaded. Without it, OpenCV spawns one pthread per
host vCPU (8) per camera and burns >2× as much CPU in futex overhead on small
detect frames.

Detection is limited to `person` and `car` (`objects.track`), and both raise
alerts (`review.alerts.labels`). Other labels the bundled model supports —
`dog`, `cat`, `bicycle`, `motorcycle`, `bus`, `bird` — can be added to either
list. `face`, `license_plate` and `package` are *not* tracked objects in 0.16+;
they are enrichments with their own config sections.

### Live view

Each camera lists its go2rtc streams under `live.streams`, best first. That is
needed because the stream names (`frigate_front_hq`) differ from the camera name
(`frigate_front`). Without it, Frigate silently shows a blurry player made from
the detect stream. `frigate_packagecam` has one stream with its own name, so it
needs nothing.

### Offline cameras

Frigate keeps retrying a camera that is offline and picks it up again by itself.
Until then it logs an error on every try. Give a camera that may be offline when
Frigate starts an explicit `detect` size, as `frigate_indoor` has, because its
stream cannot be measured.

For a camera that will be offline for a while, set `enabled: false` on it to stop
the errors. `frigate_indoor` is off this way; remove that line once the camera is
back online.

### Stream links

The last part of a stream URL is a code, and anyone on the network who has it can
watch that camera without logging in. The codes live in 1Password
(`docker/frigate`, `FRIGATE_STREAM_*`), never in this repo; CI refuses a stream
URL with a code in it.

To replace one, for example after a leak: in Protect, open the camera's settings,
switch that quality's RTSPS stream off and on, and put the new code (the part
after the last `/`, without `?enableSrtp`) in 1Password. Then restart Frigate
with `docker/deploy.sh frigate`. The old link stops working at once, so the
camera is missing from Frigate until the restart.

## Storage

Recordings go to TrueNAS over NFS (`/mnt/ssd-pool/frigate`), 3 days continuous
plus 30 days of motion-only for alerts and detections.

`shm_size` is 200 MB. In 0.18, Frigate reserves 50 MB for `/dev/shm/logs` and
nginx cache plus `(w × h × 1.5 + 270480)` bytes per frame per camera (and two
dynamic 720p slots), warning below 20 frames (166 MB minimum here) and sizing
for ~25 frames at 200 MB. Downscaling `packagecam` from 1600×1200 to 800×600
cut its detect footprint by 4×. Check `docker exec frigate df -h /dev/shm`
after adding a camera.
