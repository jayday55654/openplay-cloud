# OpenPlay Cloud — first stream runbook

Follow this on the GPU box, top to bottom. Every check tells you what you should
see and what to do if you don't; nothing needs to be pasted anywhere.

You need: Docker with the compose plugin and about 20 GB of disk. An NVIDIA GPU
with the normal (not headless) driver and the NVIDIA Container Toolkit is the
fast path, with no desktop/X server on that card. An Intel/AMD GPU is picked up
through `/dev/dri` with no toolkit at all. With no GPU the same runbook still
works, in software rendering on the CPU — `./doctor.sh` prints which of the
three you are on. On an Intel/AMD or virtual GPU, `./gpu_bootstrap.sh` reports
the card type, whether VA-API can encode H.264, and installs the Mesa/Vulkan
packages that are missing.

Set your shell up once:

```bash
cd ~/openplay-cloud      # wherever you copied it
export TOKEN=demo-user-1 # player id; 3-64 chars of letters, digits, . _ -
```

At any point, one line tells you where you stand:

```bash
./status.sh
```

Either `STREAM READY — open <url> …`, or `RUN: <the exact next command>`.
It applies the safe fixes itself — the same `WORKER_SHM`, `PUBLIC_HOST_IP`,
`WORKER_VIDEO_PORT`, `WORKER_GPU_IDS` and `MAX_SESSIONS` repairs as
`./doctor.sh --fix`, plus a restart of a control plane that stopped answering —
then re-checks once and prints that single line.
What it will not do for you is the privileged or heavy part: sudo driver and
Docker installs, building the worker image, and starting (or restarting) a GPU
session. Those come back as `RUN:` lines. Fix output is kept in
`/tmp/openplay-status-fix.log`.
Follow the line, run `./status.sh` again, and repeat. Exit code is 0 when ready.

## First run, in this order

```bash
cp .env.example .env          # compose reads .env; the scripts do this for you
uptime                        # a worker left running from an earlier try shows as load
./gpu_bootstrap.sh --dry-run  # what it detects, before changing anything
./gpu_bootstrap.sh            # install what is missing, write the render env file
```

Build the image for the mode it printed. `nvidia` uses the GLX image; `drm` and
`software` use the EGL one, and the control plane asks for that one by name:

```bash
docker build -f Dockerfile.worker -t openplay/worker:latest .
# only when the mode is drm or software:
docker build -f Dockerfile.worker \
  --build-arg BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 \
  -t openplay/worker-egl:latest .
```

Start the control plane before asking the doctor, or it warns that nothing is
listening on :8000:

```bash
docker compose up -d control-plane
./status.sh                   # applies the safe fixes, then answers READY or RUN:
./doctor.sh                   # the full check, now that the API is up
```

`./capture-first-session.sh` does the build steps above by itself, choosing the
base for the detected mode.

The whole folder can also travel as one file: `./make-setup.sh` writes
`openplay_setup.sh`, which adds whatever is missing and never replaces a file
already on the box (`--check` previews it, `--replace NAME` forces one file).

`./openplay_run.sh` is the easiest way in: it runs the master with `--launch`,
keeps everything it printed, and on failure writes `build-tail.txt` and
`report.txt` for you (`--build-both` builds both images first). On success it
leaves nothing behind.

`./openplay_master.sh` is that whole sequence as one command: the integrity
check, the bootstrap, the build for the detected mode, the doctor, then
`./status.sh`. Add `--launch` to start a session, or `--watch` to poll the
one-line status until the stream is ready (`--interval` sets the gap,
`--timeout` bounds the wait; `--timeout 0` waits forever). It runs those scripts and never
writes a copy of them, so an older draft cannot replace them.

If you paste one of these files instead of copying it, run `./check-scripts.sh`
afterwards. Every script outside `worker/` also tests its own text before doing
anything, so a truncated paste or a mangled `||` stops immediately with
"corrupt copy … nothing was changed" rather than running halfway. The check also
notices a script that was *replaced* by an older copy — one that parses but has
lost its self-check or its `--launch` — and `./openplay_master.sh` stops at that
point instead of building from it.

---

## 1. Copy the folder

```bash
scp -r openplay-cloud you@gpu-box:~/
ssh you@gpu-box
cd ~/openplay-cloud
```

Copy `.git` too if you want `git log` to work; otherwise the check below still
verifies the code version.

**Check the version:**

```bash
grep -c 'proc/driver/nvidia' docker-compose.yml    # want 1
grep -c 'prepare_env' capture-first-session.sh     # want 2
grep -c -- '--fix' doctor.sh                       # want 2
```

If any count is 0, you copied an old folder — recopy before continuing.

---

## 2. Host preflight

```bash
nvidia-smi -L
docker info --format '{{.ServerVersion}}'
docker compose version
nvidia-ctk --version
```

**Expected:** at least one `GPU 0: ...` line, a Docker version, a compose
version, and a toolkit version.

| If you see | Do |
| --- | --- |
| `nvidia-smi: command not found` | Install the normal NVIDIA driver, reboot, run `nvidia-smi`. |
| `Cannot connect to the Docker daemon` | `sudo systemctl start docker`, or `sudo usermod -aG docker $USER` then log out and back in. |
| `docker: 'compose' is not a docker command` | Install `docker-compose-plugin`. |
| `nvidia-ctk: command not found` | Install `nvidia-container-toolkit`, then `sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker`. |

Make sure no desktop owns the GPU:

```bash
pgrep -a Xorg
systemctl is-active display-manager
```

If either reports something, stop it before streaming:
`sudo systemctl disable --now gdm3` (or `lightdm`/`sddm`).

---

## 3. Capture the first session

```bash
./capture-first-session.sh
```

This creates `.env`, fills `PUBLIC_HOST_IP` and `WORKER_GPU_IDS`, builds
`openplay/worker:latest` (the first pull takes 5–15 minutes), runs the doctor,
starts the control plane and one test session, then waits 60 seconds and dumps
the launcher and worker logs. It leaves the session running.

**If it exits early**, the exit code names the stage:

| Exit | Meaning | Fix |
| --- | --- | --- |
| 2 | No Docker or compose | Install them, re-run. |
| 3 | Worker image build failed | Read the first error above it (usually disk space or the registry). |
| 4 | Control plane did not start | `docker logs openplay-control-plane` |
| 5 | Health check never answered | `docker logs openplay-control-plane`, check port 8000 is free |
| 6 | No worker container appeared | The doctor's section 6 explains it; try `./doctor.sh --fix` |

---

## 4. Apply the doctor's fixes

Look at the end of the output from the capture (or run `./doctor.sh` yourself).
If it prints a numbered `Do this next:` list:

```bash
./doctor.sh --fix
```

That raises `WORKER_SHM`, fills `PUBLIC_HOST_IP`, picks a video port the X server
actually reports, clamps `MAX_SESSIONS`, and recreates the control plane.

**Check:** run `./doctor.sh` again.

- **Good:** `=== Summary: N passed, ... 0 failed ===` followed by
  `No blocking problems` or `Everything checks out`.
- **Not good:** any `[FAIL]`. Each one now prints the command that fixes it. The
  two that `--fix` cannot do are building the image (exit 3 above) and the
  NVIDIA Container Toolkit (preflight table).

---

## 5. Start a session and confirm the stream

The capture already left one running. To start fresh after `--fix`:

```bash
curl -s -X POST http://127.0.0.1:8000/api/session/stop -H "Authorization: Bearer $TOKEN"
curl -s -X POST http://127.0.0.1:8000/api/session/start \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"profile":"wifi"}'
```

The response contains `stream_url`, `stream_user` and `stream_password`.

Or use the phone web app: open `http://<PUBLIC_HOST_IP>:8000`, enter the token,
tap **Open Now**, then **Open stream** (or copy the address into a browser).

**What success looks like, in order:**

1. The Selkies login appears → sign in as `ubuntu` with the session's password.
2. The KDE desktop draws within a few seconds.
3. Steam Big Picture opens by itself within ~30 seconds (first run may update
   Steam first; give it a minute).
4. The picture moves when you move the mouse, and the doctor agrees:

```bash
./doctor.sh | grep -E 'Steam process|RandR|rendering|Summary'
```

- **Good:** `Steam process is running`, `X display has a connected output`,
  `the desktop is rendering (~N bytes captured)`, `0 failed`.
- **Fallback page instead of Steam:** the stream works, Steam didn't. Read
  `docker exec <worker> tail -20 /tmp/openplay-steam.log`; first-run updates,
  disk space and the Steam runtime are the usual causes. Retry with Stop then
  Open Now.
- **Black screen:** `./doctor.sh --fix` (video port), and make sure no host X
  server is running on that GPU.

---

## 6. Reach it from the phone

- Same Wi-Fi: `http://<PUBLIC_HOST_IP>:8000` must load. If it doesn't, the
  address is wrong — `grep PUBLIC_HOST_IP .env`, or set it to the address the
  phone uses and run `docker compose up -d --force-recreate control-plane`.
- Firewall: allow 8000/tcp **and** the range Docker uses for the worker's stream
  port (usually 32768–60999). On a LAN, restrict both to your subnet:

```bash
sudo ufw allow from 192.168.1.0/24 to any port 8000 proto tcp
sudo ufw allow from 192.168.1.0/24 to any port 32768:60999 proto tcp
```

- Never expose port 8000 to the internet without HTTPS (`docker compose
  --profile https up -d` plus `DOMAIN=` in `.env`): the token is the only login.

---

## 7. Stop and reset

```bash
# stop this player's session
curl -s -X POST http://127.0.0.1:8000/api/session/stop -H "Authorization: Bearer $TOKEN"

# stop the services (keeps Steam logins and games in the named volume)
docker compose down

# wipe one player's Steam data now (usually unnecessary: a home volume is
# removed automatically after VOLUME_RETENTION_HOURS idle, default 7 days)
docker volume rm openplay-home-$TOKEN
```

Start again later with `docker compose up -d control-plane`; no rebuild needed
unless you changed `Dockerfile.worker` or the files under `worker/`.

---

## One-screen checklist

```
[ ] ./status.sh prints STREAM READY
[ ] nvidia-smi -L shows the GPU, docker info works, nvidia-ctk exists
[ ] no Xorg / display-manager on that GPU
[ ] ./capture-first-session.sh finishes and leaves a session running
[ ] ./doctor.sh --fix, then ./doctor.sh → 0 failed
[ ] session card gives a stream URL + password; login ubuntu/<password>
[ ] desktop draws, Steam Big Picture opens, mouse moves the picture
[ ] phone on the same LAN opens http://<PUBLIC_HOST_IP>:8000
```
