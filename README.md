# OpenPlay Cloud

Self-hosted cloud gaming for Steam: every player gets their own Big Picture
session, streamed to a phone or laptop browser, with nothing to install on the
device that plays.

The application lives in [`openplay-cloud/`](openplay-cloud/). Its
[README](openplay-cloud/README.md) is the overview and its
[RUNBOOK](openplay-cloud/RUNBOOK.md) is the step-by-step for a fresh machine.

## Quick start

On the machine with the GPU:

```bash
cd openplay-cloud
./openplay_run.sh --build-both     # detect the GPU, build the image, start a session
```

`./status.sh` answers in one line: either the stream URL, or the exact command to
run next. `./doctor.sh` explains anything that is still wrong, and `./report.sh`
prints a short digest to send when something fails.

Three rendering paths, chosen automatically:

| Path | Needs | Worker base |
| --- | --- | --- |
| `nvidia` | an NVIDIA GPU and `nvidia-container-toolkit` | `selkies-glx-desktop` |
| `drm` | `/dev/dri/renderD*` (Intel, AMD, VirGL/Venus) | `selkies-egl-desktop` |
| `software` | nothing beyond a CPU | `selkies-egl-desktop`, LLVMpipe + VP8/VP9 |

## What runs where

| Piece | File | Role |
| --- | --- | --- |
| Control plane | `openplay-cloud/main.py` | sessions, GPU pinning, tokens, TTL, slots |
| Worker image | `openplay-cloud/Dockerfile.worker` | Selkies desktop + Steam, one base per mode |
| Player page | `openplay-cloud/index.html` | the browser client |
| Operators | `doctor.sh`, `status.sh`, `report.sh`, `openplay_run.sh` | check, one-line answer, digest, run-and-capture |

One session per GPU, tracked by UUID: the control plane refuses to place two
workers on the same card. Each player's Steam login, games and saves live in
their own Docker volume, kept between sessions and deleted only after a week
idle with no session and no worker mounting it (`VOLUME_RETENTION_HOURS=0` keeps
them forever).

## The scripts are meant to be copied, not pasted

Pasting a script into a terminal is how a working `gpu_bootstrap.sh` gets
replaced by a truncated or mangled copy. Every script here checks its own text
before doing anything, `./check-scripts.sh` checks the whole folder, and
`./make-setup.sh` packs everything into one self-verifying installer:

```bash
./openplay-cloud/make-setup.sh     # writes files/openplay_setup.sh
```

The installer adds what is missing, keeps every file already present (naming any
that look like older copies), and only overwrites one with `--replace NAME`.

## License

MIT. See [LICENSE](LICENSE) and [`openplay-cloud/LICENSE`](openplay-cloud/LICENSE).

## Status

What is verified in this repository: the control plane's mode ladder, GPU
allocation, session lifetime, per-player volume retention and endpoints, and the
operator scripts and the phone page, by stub harnesses (41 script cases plus 47
session, volume and page checks in `openplay-cloud/tests/`) plus
`./check-scripts.sh`, which also checks that the worker image still builds as
root and hands the image back to the desktop user. On every push and pull
request, [`.github/workflows/checks.yml`](.github/workflows/checks.yml) runs all
of it in a clean checkout, ending with an installer round-trip that boots the
app and asks it for health.
[`.github/workflows/worker-image.yml`](.github/workflows/worker-image.yml)
builds the worker image on a runner from both Selkies bases and checks what came
out: the desktop user's uid, the launcher, autostart and fallback page, the
stream defaults, a Steam binary, Xvfb on the path that needs it, a video encoder,
and the render and Vulkan packages. Those bases carry VP8/VP9 (`libgstvpx`) and
no H.264 encoder, so the app's Video setting offers VP9 (the default), VP8 and
JPEG, each as a fallback menu, and refuses H.264 rather than starting a worker
that would stream nothing. What is **not** verified here:
live streaming and real playback of a session, which need a physical GPU, and
the DRM path, which needs an AMD, Intel or virtual GPU. Treat a first run as
the real test and let `./doctor.sh` and `./status.sh` report what your hardware
does.
