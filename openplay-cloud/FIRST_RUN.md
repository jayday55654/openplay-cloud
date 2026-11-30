# First real session — checklist and black-screen triage

Run this once, on the GPU box, before letting anyone else use it. Every command
assumes you are in `openplay-cloud/` on the host.

`./doctor.sh [env-file]` automates this page: one command that checks the host
(GPU, driver libraries, runtime, X conflicts, image, config, pinning, control
plane) and, while a worker is running, diagnoses a black stream inside the live
container. It ends in a pass/warn/fail summary and exits 1 on any FAIL.

Run it before a session and again while a worker is up.

On a box without an NVIDIA GPU the page still applies from section 2 on:
`./doctor.sh` reports `drm` when `/dev/dri/renderD*` exists (Intel, AMD, VirGL
through Mesa and VA-API) and `software` when there is none (EGL image, Xvfb,
LLVMpipe/Lavapipe, x264). Section 1's NVIDIA commands are then simply skipped.

## 0. Install or upgrade the files

One script carries the whole project. Getting a new version is the same command
you used the first time: it fills in what is missing and never replaces a file
that differs from the shipped copy.

```bash
curl -fL -o openplay_setup.sh \
  https://github.com/jayday55654/openplay-cloud/releases/latest/download/openplay_setup.sh
sha256sum openplay_setup.sh      # compare with the hash on the release page
chmod +x openplay_setup.sh
./openplay_setup.sh --dest ~/openplay --check   # says what it would do, writes nothing
```

On an install one version behind, `--check` reports only what it kept:

```
openplay: checking into /home/you/openplay

would add 0, would replace 0, kept 2. Nothing was written.
```

Then the real run:

```
openplay: installing into /home/you/openplay

added 0, replaced 0, unchanged 26, kept your own 2
  kept   doctor.sh (differs from the shipped copy)
  kept   tests/bench/run.sh (differs from the shipped copy)
Take the shipped copies of all of them with:
  openplay_setup.sh --dest /home/you/openplay --replace doctor.sh tests/bench/run.sh
```

`kept` means the file on disk differs from the shipped one: an older version, or
your own edit. Neither is lost, and nothing else is touched. To take the shipped
copies, run the line it just printed:

```
added 0, replaced 2, unchanged 26, kept your own 0
  replaced doctor.sh (now the shipped copy)
  replaced tests/bench/run.sh (now the shipped copy)
```

After that, `--check` reports `kept 0`, which is what up to date looks like. A
name the installer does not ship is refused rather than ignored:

```
openplay_setup.sh: --replace: this installer has no typo.sh (run --check to see the file names)
```

The installer ends by parsing every script it just wrote (`[PASS] doctor.sh` …
`14 file(s) checked, 0 corrupt`) and prints `next: cd … && ./openplay_master.sh
--launch`.

Then read the live-session section, which is printed whether or not a session is
running:

```bash
cd ~/openplay
./doctor.sh | sed -n '/Live session/,$p'
```

```
-- 8. Live session --
       why the stream is black, when a session is running
[PASS] worker container: openplay-0123456789ab
       encoder menu: h264enc,vp9enc,vp8enc,jpeg
       software encoders in the image: {'h264': 'x264', 'vp8': 'libvpx', 'vp9': 'libvpx', 'av1': 'svt-av1'}
```

With no session running that section says `no running worker container`; with
only the control plane up it says the same, instead of diagnosing the control
plane as if it were the session.

## 1. Host pre-flight

```bash
nvidia-smi                                    # driver loads, GPU listed
nvidia-container-cli --version                # or: nvidia-ctk --version
nvidia-ctk runtime configure --runtime=docker # once, then: sudo systemctl restart docker
docker run --rm --gpus 1 --runtime nvidia nvidia/cuda:12.4.1-base-ubuntu22.04 nvidia-smi
```

The last command must print the GPU **inside a container**. If it fails, nothing
else will work.

One X server per GPU:

```bash
pgrep -a Xorg          # a host Xorg on this GPU blocks the worker's X server
systemctl status display-manager 2>/dev/null | head -3
```

If a desktop is running on that GPU, stop it or use a different GPU. The Selkies
docs are explicit: an X server must be the GPU's only display server, otherwise
the worker falls back to a framebuffer server (and the stream stays black).

## 2. Configuration

`.env` must have:

```ini
PUBLIC_HOST_IP=192.168.1.20     # the LAN IP your phone uses — never 127.0.0.1
CLOUD_WORKER_IMAGE=openplay/worker:latest
CLOUD_WORKER_IMAGE_EGL=openplay/worker-egl:latest  # drm and software sessions
WORKER_GPU_MODE=auto            # nvidia | drm | software
WORKER_RUNTIME=nvidia           # nvidia mode only
WORKER_GPUS=1                   # cards per session; 0 = no NVIDIA pinning
WORKER_SHM=2g
WORKER_VIDEO_PORT=DFP           # consumer cards: an empty DP-* port from xrandr -q
SELKIES_MODE=websockets         # WebSocket transport needs no TURN
WORKER_TLS=false                # true only with real certs + WORKER_CERT_DIR
MAX_SESSIONS=1                  # start at 1 for the first session
```

In `nvidia` mode `MAX_SESSIONS` may not exceed your GPU count (one GLX worker
owns one GPU); `drm` and `software` sessions share one device, so there it is
just a slot count.

Firewall: allow TCP 8000 (control plane) and the worker's published port range,
which Docker assigns randomly from the ephemeral range.

## 3. Build and start

```bash
docker build -f Dockerfile.worker -t openplay/worker:latest .
docker build -f Dockerfile.worker \
  --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 \
  -t openplay/worker-egl:latest .
docker images | grep openplay/worker

uvicorn main:app --host 0.0.0.0 --port 8000
curl -s localhost:8000/api/health | python3 -m json.tool
```

`/api/health` must show `"docker": true`, the expected `worker_image`,
`worker_gpus`, `transport`, and `max_sessions`. If `docker` is false the text in
`docker_error` is the reason.

Optional: `sudo journalctl -u docker -f` in another terminal while you launch, so
runtime/device errors appear as they happen.

## 4. Launch one session from a real phone

1. On the phone (Wi-Fi, same LAN), open `http://<PUBLIC_HOST_IP>:8000`.
2. Enter any token, e.g. `first-test`, pick **Wi-Fi**, tap **Open Now**.
3. Expect: session card with a stream URL, user `ubuntu`, and a generated
   password; status pill shows **Ready**.
4. On the host, confirm the worker exists:

```bash
docker ps --filter name=openplay- --format '{{.Names}}\t{{.Status}}\t{{.Ports}}'
```

The container must say `Up ...` and publish `8080/tcp`. A container that keeps
restarting or has already exited is the first thing to fix; the control plane
launches it with `remove=True`, so re-run the launch after fixing and watch
`journalctl`/`docker events` for the exit reason.

5. Tap **Open stream**. The Selkies client asks for the login. Use `ubuntu` and
   the password from the app.
6. First run inside the worker: Steam starts and may unpack its runtime, update,
   and ask you to sign in. This can take a few minutes on first boot.
7. Sign in, open Big Picture, install or launch a small game.
8. Repeat with **Mobile data** (Wi-Fi off) using the same URL. The WebSocket
   transport only needs the web port, so no TURN is involved.
9. Tap **Stop** and confirm `docker ps` no longer lists the worker.

## 5. If the stream stays black

Split the problem: is the client failing to load, or loading with no video?

### 5a. The client page itself does not appear

| Check | Command / action |
| --- | --- |
| Is the worker running? | `docker ps --filter label=openplay.session` |
| Does the URL answer from the host? | `curl -I http://127.0.0.1:<host_port>/` |
| From the phone's network? | open `http://<PUBLIC_HOST_IP>:<host_port>/` in the phone browser |
| Wrong address? | session card's URL must contain `PUBLIC_HOST_IP`, not `127.0.0.1` |
| Scheme mismatch? | `WORKER_TLS=false` means `http://`; an `https://` URL against an HTTP worker gives `ERR_SSL_PROTOCOL_ERROR` |
| Firewall? | `sudo ufw status`; allow 8000 and the worker port |
| Login loop / 401? | copy the password again with **Copy login**; `ubuntu` is case-sensitive |

### 5b. The client loads but the video area is black

Run these inside the worker (replace the name):

```bash
# The worker, not the control plane: the control plane sorts first by name, so
# select by the label every worker carries.
C=$(docker ps --filter label=openplay.session --format '{{.Names}}' | head -1)
[ -n "$C" ] || C=$(docker ps --format '{{.Names}}' | grep -E '^openplay-[0-9a-f]{12}$' | head -1)

docker exec "$C" nvidia-smi                     # GPU visible to the session?
docker exec "$C" pgrep -af steam                # did Steam start?
docker exec "$C" xrandr -q                      # is there an output with a mode?
docker logs --tail 80 "$C"                      # startup + Selkies messages
docker exec "$C" cat /tmp/runtime-ubuntu/Xorg.log
```

Work through these causes in order — each one is a documented failure mode of
this stack:

1. **`nvidia-smi` fails or shows no GPU.** The GPU was not passed through. Check
   `WORKER_RUNTIME=nvidia`, `WORKER_GPUS=1`, and that the toolkit test in step 1
   worked.
2. **`nvidia-smi` works but the desktop is black, `xrandr -q` shows no connected
   output.** `VIDEO_PORT` is wrong for your card. Datacenter (Tesla) GPUs use
   `DFP`; consumer cards need an empty `DP-*` port — list them with `xrandr -q`
   inside the session. Without an output there is nothing to capture.
3. **`xrandr` says it cannot open the display, or the log shows a framebuffer
   fallback.** The worker's X server failed on the GPU, usually because a host
   Xorg/desktop already owns it, or because `NVIDIA_DRIVER_CAPABILITIES` is
   missing `graphics`/`display` (we set `all`; check you did not override it).
4. **`nvidia-headless` driver installed.** It lacks the graphics libraries and
   produces a black stream. Install the normal driver package.
5. **Steam is not running** (`pgrep -af steam` empty). The autostart entry needs
   the Plasma session: if you set `START_PLASMA=false`, autostart never fires.
   Launch it manually to confirm the rest of the stack:
   `docker exec -e DISPLAY=:0 "$C" steam -gamepadui steam://open/bigpicture`.
   A missing `LAUNCH_URI` or a typo in it has the same effect.
   If the stream shows the OpenPlay fallback page instead of a desktop, Steam
   failed on every attempt: read `docker exec "$C" tail -20 /tmp/openplay-steam.log`
   (first-run updates, disk space and the Steam runtime are the usual causes).
6. **Encoder failure.** Stop the session and restart it with another Video
   setting (H.264 → VP9 → JPEG). If JPEG works and the others do not, the video
   encoder is the problem, not the GPU driver: the image encodes with the
   libraries bundled in pixelflux, on the CPU unless the GPU provides NVENC.
7. **Desktop crashes right after connecting.** Check `docker logs` for browser or
   Plasma OOM messages: `shm_size` must stay at `2g` (`WORKER_SHM`).
8. **Video arrives but is frozen.** Lower the frame rate or resolution in the
   Selkies client, and confirm congestion control is on
   (`SELKIES_CONGESTION_CONTROL=true`, set by the control plane).
9. **Still black in an iframe only.** The page is HTTPS and the worker HTTP
   (mixed content) — use **Open stream** in a tab, or set `WORKER_TLS=true` with
   `WORKER_CERT_DIR`.

### 5c. Prove pixels exist inside the worker

If the desktop is drawing but the stream is black, capture it on the host:

```bash
docker exec -e DISPLAY=:0 "$C" xwd -root -silent > /tmp/root.xwd    # if xwd exists
```

A non-trivial file means the session is rendering and the problem is in the
capture/encode path (items 2, 6, 7). An empty or tiny capture means the desktop
itself is blank (items 1, 3, 4, 5).

## 7. What each doctor.sh line means

| Output | Meaning | Fix |
| --- | --- | --- |
| `[FAIL] nvidia-smi not found` | No NVIDIA driver here, or this is not the GPU box. | Install the normal driver, run on the GPU host. |
| `[FAIL] nvidia-smi ran, but no GPU responded` | Kernel module missing, GPU not passed through, or a VM without PCI passthrough. | `lsmod | grep nvidia`, check passthrough. |
| `[FAIL] Docker is not installed or the daemon is not running` | Daemon down or your user lacks permission. | `systemctl start docker`, add yourself to the `docker` group. |
| `[FAIL] NVIDIA runtime not found in Docker` | Toolkit not configured, or Docker not restarted after configuring it. | `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. |
| `[WARN] Display :99 is already in use` | Only when you set `DISPLAY_NUM`: another X server holds that number. | Stop it, or pick a free number (or leave `DISPLAY_NUM` empty). |
| `[WARN] Stale lock/socket found for :99` | Only when you set `DISPLAY_NUM`: a crashed X server left `/tmp/.X99-lock`. | Remove the stale lock file, or leave `DISPLAY_NUM` empty. |
| `[FAIL] Worker image ... is missing` | The Selkies worker was never built. | `docker build -f Dockerfile.worker -t openplay/worker:latest .` |
| `[WARN] PUBLIC_HOST_IP=127.0.0.1` | The URL handed to phones points at the box itself. | Set the LAN or public IP. |
| `[WARN] WORKER_SHM ... below the documented 2g` | The desktop's shared memory is too small; browsers crash and the stream stays black. | `WORKER_SHM=2g`. |
| `[FAIL] No GPU UUIDs available` | The control plane cannot enumerate GPUs, so it cannot pin sessions. | Fix `nvidia-smi`, or set `WORKER_GPU_IDS` (needed when the control plane runs in a container). |
| `[FAIL] the control plane sees 0 free GPUs and no sessions` | The running API cannot see the host's GPUs, so every start answers 503. | Add `WORKER_GPU_IDS=<uuid,uuid>` to `.env` (the line is printed) and restart it; compose also mounts `/proc/driver/nvidia`, which is enough without `nvidia-smi`. |
| `[WARN] MAX_SESSIONS ... but only N pinnable GPU(s)` | You promise more sessions than cards. | Lower `MAX_SESSIONS`, or use `selkies-egl-desktop` to share a GPU. |
| `[WARN] A host X server is running` | A desktop may own a GPU the worker needs exclusively. | Stop the desktop on that GPU. |
| `[FAIL] asks for a GPU without pinning a device id` | A worker can land on any card — the exact bug pinning fixes (old container, or `WORKER_GPU_IDS` mismatch). | Stop the worker, restart the control plane, relaunch. |
| `[FAIL] GPU ... is claimed by more than one running worker` | Two sessions share a card. | Stop both sessions, confirm the control plane is the updated version, relaunch. |
| `[WARN] has no GPU device request at all` | `WORKER_GPUS=0`, or the container predates the GPU code. | Set `WORKER_GPUS=1`. |
| `[WARN] No control plane on ...:8000` | The API is not running yet. | `uvicorn main:app --host 0.0.0.0 --port 8000`. |
| `[FAIL] Control plane is running but cannot reach Docker` | Its Docker socket is missing (typical in a container). | Mount `/var/run/docker.sock`, or run the API on the host. |
| `[WARN] SELKIES_MODE=webrtc without TURN_URL` | WebRTC players behind carrier NAT cannot connect. | Use `websockets`, or run coturn and set `TURN_URL`. |

Exit code is 1 if anything FAILed, 0 otherwise, so you can gate a deploy on it.

## 6. Known first-run friction

- The first start on an NVIDIA GPU fetches the matching driver installer for the
  X server modules and 32-bit libraries; expect a slow first minute.
- Steam's first launch unpacks the runtime and updates; Big Picture may sit on a
  spinner for several minutes.
- Per-session passwords are random. If the tab is reloaded, the password is still
  on the session card; re-open the app and press Open Now to see it again (the
  existing session is reused).
- A worker is deleted when stopped (`remove=True`), so its container logs vanish.
  For debugging, launch the same image by hand and keep it:

```bash
docker run --rm --gpus 1 --runtime nvidia --shm-size=2g \
  -e PASSWD=testpass -e SELKIES_PUBLIC=true -e SELKIES_MODE=websockets \
  -e SELKIES_ENABLE_HTTPS=false -e LAUNCH_URI=steam://open/bigpicture \
  -e VIDEO_PORT=DFP -e NVIDIA_DRIVER_CAPABILITIES=all \
  -p 8080:8080 openplay/worker:latest
```

Then open `http://<host>:8080/` and log in as `ubuntu` / `testpass`.
