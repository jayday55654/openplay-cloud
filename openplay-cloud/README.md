# OpenPlay Cloud

Multi-user cloud gaming platform that streams a player's Steam library and Steam
Big Picture / SteamOS mode to any phone or desktop browser over Wi-Fi or mobile
data.

The control plane hands each player their own GPU worker: a Selkies desktop
container running Steam, streamed to the browser by Selkies' own web client. One
server, one web app, one container per player, no client install.

## Architecture

```
phone browser ──► control plane (FastAPI, :8000)  ──► Docker ──► worker per player
      │                                                              │
      └──────────── Selkies web client stream (HTTP/WS :8080) ◄───────┘
```

| Piece | File | Role |
| --- | --- | --- |
| Control plane | `main.py` | Tokens, slot limits, session TTL, launching/stopping Selkies workers, handing back the stream URL and one-time password |
| Player app | `index.html` | Mobile-first UI: start/stop, login credentials, open the stream in a tab or inline |
| Worker | `Dockerfile.worker`, `worker/` | `selkies-glx-desktop` + Steam Big Picture autostart |
| TURN | `docker-compose.yml` | coturn, only needed for the WebRTC transport |
| Settings | `.env.example` | Every knob, with defaults |

## Why Selkies and not Wolf

Wolf streams with the **Moonlight/GameStream** protocol, not WebRTC or WebSockets,
so a browser cannot play a Wolf session without a separate Moonlight client.
Selkies serves its own browser client over a single port, so "Open Now" works on
any phone with no app. Use Wolf or Sunshine if you want Moonlight clients
instead; that is a different product surface.

## Quick start

One file installs the whole project on the box, and upgrades it later the same
way — it fills in what is missing and keeps any file you changed unless you name
it under `--replace`:

```bash
curl -fL -o openplay_setup.sh \
  https://github.com/jayday55654/openplay-cloud/releases/latest/download/openplay_setup.sh
chmod +x openplay_setup.sh && ./openplay_setup.sh --dest ~/openplay
```

[FIRST_RUN.md §0](FIRST_RUN.md#0-install-or-upgrade-the-files) shows what each
stage prints, including the upgrade and `--replace` step.

### 1. Control plane (runs anywhere)

```bash
cd openplay-cloud
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env
uvicorn main:app --host 0.0.0.0 --port 8000
```

`GET /api/health` tells you whether Docker, the worker image and the transport
are usable. The control plane refuses to start a session when something is
missing and says which piece.

### 2. Host: NVIDIA, another GPU, or none

Docker plus the compose plugin is all that is strictly required. On top of that
the control plane picks the best acceleration it can find, per session
(`WORKER_GPU_MODE=auto`):

| Detected | Mode | What runs |
| --- | --- | --- |
| NVIDIA GPU + driver | `nvidia` | GLX image, X server owns one card, sessions pinned by UUID |
| `/dev/dri/renderD*` | `drm` | EGL image, Mesa (Intel, AMD, VirGL), one shared GPU |
| neither | `software` | EGL image, Xvfb + LLVMpipe/Lavapipe on the CPU, H.264 by libx264 |

- **NVIDIA** is the fast path: the **NVIDIA Container Toolkit 1.20.1+**, the
  `nvidia` runtime, the normal (not headless) driver, and no desktop/X server on
  the card the workers use. One X server owns one GPU, so one GLX worker per
  card: set `MAX_SESSIONS` to your GPU count.
- **Mesa** needs no toolkit. Give Docker the render node (`--device /dev/dri`;
  `docker-compose.yml` already mounts it into the control plane for detection)
  and DRM sessions use it. Several sessions may share the card; `MAX_SESSIONS`
  is the limit. `./gpu_bootstrap.sh` checks the host for you: it tells a native
  card from a virtio GPU (VirGL/Venus in a VM), reports whether VA-API can
  encode H.264, installs what is missing and says which `WORKER_GPU_MODE` this
  box will use. It changes nothing else. `--dry-run` reports without installing
  or writing, and `--launch` starts a session through the control plane once the
  host is ready.
- **Software** needs nothing at all. It streams Steam's interface fine on a
  modern CPU; games are slow, because every frame is drawn and encoded on the
  CPU. This is the honest answer on a laptop or a VM with no GPU.
- `WORKER_GPU_MODE=nvidia|drm|software` forces one mode; `auto` is the default.

### 3. Worker images

One Dockerfile, two bases, because the GPU-less path only exists on the EGL
image (the GLX image ships no Xvfb and cannot run without a GPU):

```bash
# NVIDIA path
docker build -f Dockerfile.worker -t openplay/worker:latest .

# Mesa and software paths (--build-arg picks the EGL base)
docker build -f Dockerfile.worker \
  --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 \
  -t openplay/worker-egl:latest .
```

Both bases already contain KDE Plasma, Selkies' web client and **Steam**. The
Dockerfile adds the system-wide Big Picture autostart, plus 32-bit Mesa/Vulkan
and the software rasterizers (`mesa-vulkan-drivers:i386`, `libgl1-mesa-dri`,
`libvulkan1:i386`, `vulkan-tools`), so Steam's 32-bit client and DXVK work on the
CPU path as well as on a GPU.

That install never fails the build. Where a base cannot offer a package, the
image is still produced, the build log prints `WARNING: not available on this
base: …`, and the list is kept in
`/usr/local/share/openplay/render-packages.txt`; `./doctor.sh` reports the same
names later, so a partial image is never a mystery.

`capture-first-session.sh` detects the mode and builds only the image it needs.

### 4. Point players at it

`PUBLIC_HOST_IP` is the address phones can reach. Left empty it is detected on
the host; when the control plane runs in Docker set it explicitly, or let
`capture-first-session.sh` fill it in. Open `http://<that-ip>:8000`, enter a
token, and tap Open Now. You get a stream URL plus a generated password for the
worker's login.

## What the control plane sets on each worker

| Variable | Value |
| --- | --- |
| `PASSWD` | random per-session password, returned to the player |
| `SELKIES_PUBLIC` | `true` (bind all interfaces; default is loopback only) |
| `SELKIES_MODE` | `websockets` (or `webrtc`) |
| `SELKIES_ENABLE_HTTPS` | follows `WORKER_TLS` |
| `SELKIES_FRAME_ANCESTORS` | `STREAM_FRAME_ANCESTORS`, so the app may embed it |
| `SELKIES_ENABLE_DUAL_MODE` | `false` on websockets (no switch to a transport with no TURN), `true` on webrtc |
| `SELKIES_FRAMERATE` | 60 on Wi-Fi, 30 on mobile data, never above `STREAM_FPS` |
| `DISPLAY_SIZEW`/`SIZEH`/`REFRESH` | `STREAM_WIDTH` × `STREAM_HEIGHT` at `STREAM_FPS`, the initial mode |
| `SELKIES_VIDEO_BITRATE` | 35000 kbps on Wi-Fi, 12000 on mobile data |
| `DISPLAY` | only when `DISPLAY_NUM` is set; otherwise the image picks its display |
| `SELKIES_CONGESTION_CONTROL` | `true`, adapts bitrate to the phone's link |
| `LAUNCH_URI` | the `steam://` target chosen in the app |
| `VIDEO_PORT` | `nvidia` mode only: `DFP` (datacenter) or an empty `DP-*` (consumer) |
| `LIBGL_ALWAYS_SOFTWARE` / `MESA_LOADER_DRIVER_OVERRIDE` | `software` mode only: `1` / `llvmpipe` |
| `SELKIES_ENCODER` | the player's **Video** choice as an allowed list whose first item is the default (`h264` → `h264enc,vp9enc,vp8enc,jpeg`); `WORKER_ENCODER`, when set, locks one encoder for every session; `auto` leaves the image's own menu |

Players choose the video codec in the app's **Video** setting: `h264` (the
default, because phones decode it in hardware), `vp9` (sharper at the same
bitrate), `vp8` (lighter to encode) or `jpeg` (last resort). The choice becomes
Selkies' allowed list, with the chosen codec first as the default and the rest
still selectable in the stream client's own sidebar; Selkies drops anything the
host cannot serve. H.264 is always available: the base images ship pixelflux with
libx264, libvpx and SVT-AV1 bundled, so nothing extra has to be installed. Set
`WORKER_ENCODER` only to lock one encoder for a whole deployment.

`STREAM_WIDTH`, `STREAM_HEIGHT` and `STREAM_FPS` set the worker's initial desktop
mode; the player can resize after connecting, and the frame rate never exceeds
`STREAM_FPS`. Odd dimensions are refused by H.264 encoders, so keep both even.

Plus `shm_size=2g` (the desktop crashes on Docker's 64 MB default). Steam data
lives in the `openplay-home-<token>` volume, one per player. A volume outlives its
worker and is deleted only once it has been idle for `VOLUME_RETENTION_HOURS`
(default 168, i.e. a week) with no live session, no start in flight and no
container — running or stopped — mounting it. So an active player never loses
their login, games or saves, while the box does not collect one volume per
visitor forever. `VOLUME_RETENTION_HOURS=0` keeps them all.

**GPU pinning (`nvidia` mode).** Each start reserves one GPU from the host's list
(`WORKER_GPU_IDS`, else `nvidia-smi --query-gpu=uuid`, else the driver's
`/proc/driver/nvidia/gpus`, which a containerised control plane can read because
compose mounts it read-only) and passes that exact UUID as a device request, so
two sessions cannot land on the same card. The
reservation is released on stop, on expiry, on shutdown, and if container
creation fails. When every GPU is busy the API answers 503 instead of
over-subscribing. `/api/health` lists each GPU with a `busy` flag and a
`free_gpus` count.

`drm` and `software` sessions carry no pinned GPU: they share one device, and
`MAX_SESSIONS` is what keeps them within what the box can do. `/api/health`
reports `gpu_mode`, `drm_devices` and both worker image names.

## Runbook

[RUNBOOK.md](RUNBOOK.md) is the end-to-end, self-service version: copy the
folder, run the capture, apply `./doctor.sh --fix`, then confirm the stream —
with a decision table at every step and nothing to paste anywhere.

## First real session on the GPU box

One command builds the worker image, proves Steam/Firefox/Chrome are inside it,
runs `doctor.sh`, starts a test session and dumps the launcher and container
logs into `first-session-<timestamp>.log`:

```bash
./capture-first-session.sh
```

`./openplay_master.sh` does the same in one go — integrity check, bootstrap,
mode-aware build, doctor, one-line status (`--launch` starts a session,
`--watch` polls until it is ready). When something fails, `./report.sh` prints a
compact digest of the whole box, which is easier to send than a full log.

For the shortest possible check, `./status.sh` prints one line: either
`STREAM READY` with the stream URL, or the exact command to run next.
It applies the safe `.env` fixes itself (the same repairs as the doctor's
`--fix`) and re-checks once before answering, so a `RUN:` line is only ever a
step it will not take for you: sudo installs, the image build, a new session.

If the doctor reports fixable settings, `./doctor.sh --fix` writes them into
`.env` (`WORKER_SHM`, `PUBLIC_HOST_IP`, a real `WORKER_VIDEO_PORT`, a stale
`MAX_SESSIONS`) and recreates the control plane, so nothing has to be edited by
hand.

The session is left running; stop it with the printed `curl` command. Paste the
log file back for triage.

To read a capture without scrolling 400 lines, summarise it:

```bash
./inspect-session-log.sh            # newest first-session-*.log here
./inspect-session-log.sh /path/dir  # or another folder
```

It prints the FAIL/WARN lines, the image's Steam/Chrome/Firefox check, the
launcher log, the worker logs and the likely cause.

## Steam autostart and fallback

The worker's launcher (`worker/openplay-steam`, started from
`/etc/xdg/autostart/openplay-steam.desktop`) waits for the X display and the
session bus instead of sleeping blind, then starts `steam -gamepadui`. If Steam
dies during startup it retries, and if it never comes up the worker opens a
fullscreen fallback page (`worker/session-error.html`) in Chrome or Firefox, so
the player sees an explanation instead of an empty desktop.

Everything the launcher does is logged to `/tmp/openplay-steam.log` inside the
worker and to `docker logs <worker>`. Tunables: `STEAM_ATTEMPTS` (3),
`STEAM_STARTUP_GRACE` seconds (25), `STEAM_RETRY_DELAY` (5), `STEAM_AUTOSTART=0`
to skip Steam entirely, and `OPENPLAY_FALLBACK_PAGE` to point at your own page.

## GPU dashboard

The app has a **GPU dashboard** card (and `GET /api/dashboard`) showing:

- capacity: GPU count, free GPUs, sessions in use vs `MAX_SESSIONS`, transport;
- one tile per GPU: name, UUID, utilisation bar, VRAM used/total, temperature,
  and `free` / `busy`;
- live sessions with a masked player token, profile, time left and the pinned GPU.

Occupancy is exact (it comes from the session table); utilisation, VRAM and
temperature need `nvidia-smi` on the control plane host and are omitted when it
is unavailable. Player tokens are masked, but any token holder can read the
dashboard, so treat a token as operator-level for now.

## HTTPS

The control plane can be served over TLS by Caddy, in the same compose file:

```bash
# .env: DOMAIN=play.example.com   (must resolve to this box)
docker compose --profile https up -d
```

- With a real hostname, Caddy obtains and renews a trusted Let's Encrypt
  certificate. Players then open `https://play.example.com` instead of
  `http://<ip>:8000`.
- With `DOMAIN=localhost` (default) Caddy uses its internal CA. The phone warns
  once; install Caddy's root certificate (`/data/caddy/pki/authorities/local/root.crt`
  inside the `caddy_data` volume) to silence it.
- Redirects from HTTP to HTTPS are automatic, and the control plane keeps its
  `:8000` port for LAN use.

For **video** over HTTPS you also need TLS on the workers: set `WORKER_TLS=true`
and point `WORKER_CERT_DIR` at a host folder holding `cert.pem` and `key.pem`.
Browsers block an HTTP worker inside an HTTPS page, so inline embedding needs
this ("Open stream" in a new tab still works either way, after accepting the
certificate warning).

## Transport choice

- **websockets** (default): media travels over the web port like any HTTPS
  traffic, so it works on mobile data behind carrier NAT/CGNAT with no TURN.
  Slightly higher latency than WebRTC.
- **webrtc**: lower latency, peer-to-peer, but needs TURN when either side is
  behind NAT. Set `SELKIES_MODE=webrtc`, `TURN_URL`, `TURN_USER`, `TURN_PASS`
  and run `docker compose up -d coturn`. The control plane translates those into
  `SELKIES_TURN_*` for the worker.

Players can also switch transport inside the Selkies client (dual mode is on by
default), which is why TURN is still worth configuring.

## Phone compatibility

Already handled:

- 16px inputs, so iOS Safari does not zoom the form.
- Safe-area padding for notched phones, no pinch-zoom lockout.
- Touch targets of at least 44px and `touch-action: manipulation`.
- Token remembered per device (localStorage).
- Clear mixed-content warning when an HTTPS page is pointed at an HTTP worker.
- One port to open: `SELKIES_ADDR`/`SELKIES_PUBLIC` binding is handled for you.

To go further:

1. **Serve the control plane over HTTPS** (Caddy, nginx or Cloudflare Tunnel).
   Then set `WORKER_TLS=true` and `WORKER_CERT_DIR` to a host folder containing
   `cert.pem` and `key.pem`; it is mounted read-only at `/certs` and passed to
   Selkies, so the stream is HTTPS too and inline embedding works everywhere.
2. **Prefer "Open stream" on iOS.** Safari reaps background tabs aggressively; a
   full tab with the stream is more stable than an iframe.
3. **Landscape and fullscreen**: Selkies' client has its own fullscreen control;
   our iframe grants `fullscreen` and `gamepad`.
4. **Keep mobile-data default at 30 fps** and let congestion control drop the
   bitrate; raise it in the Selkies client only on Wi-Fi.
5. **Short sessions**: `SESSION_TTL_SECONDS` reclaims idle GPU time; tell players
   to press Stop when done.
6. **Bluetooth controllers** pair with the phone and appear through the browser
   Gamepad API, which Selkies forwards. Test per device; iOS Safari support
   varies by version.

## Security notes

- Tokens are identifiers, not accounts: anyone with a token plays as that
  player. Put real auth (OAuth/JWT) in front before exposing this publicly.
- Each worker generates a per-session login password; it is shown in the app and
  never logged server-side.
- The control plane mounts the Docker socket, which is root-equivalent on the
  host.
- `STREAM_FRAME_ANCESTORS=*` lets any page frame a worker; narrow it to your
  app's origin in production.
- No billing, quotas or GPU scheduling beyond a slot count.

## Diagnosing a host or a black stream

```bash
./doctor.sh            # one command: host, pinning, control plane, live stream
./doctor.sh /path/.env # explicit settings file
```

It checks the GPU, driver libraries, Docker runtime, X server conflicts, worker
image, GPU passthrough, configuration, control plane, and GPU pinning (failing
if two workers claim one card). While a worker is running it also inspects the
live container — Steam, RandR outputs, framebuffer fallback, Xorg errors, and
whether the desktop has pixels — which is what turns "black screen" into a
specific cause.

Run it on the GPU host before a session and again while a worker is running (it
then inspects the live container: GPU visibility, Steam, RandR outputs,
framebuffer fallback, Xorg errors, and whether the desktop has pixels). Exit code
is 1 when something failed. `FIRST_RUN.md` has the same checks with the manual
commands behind each one.

## Verification status

The control plane, auth, limits and UI are tested locally. A real streaming
session needs a GPU host with the NVIDIA runtime and the worker image; it cannot
be verified in a container without a GPU.
