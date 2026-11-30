"""Session lifetime checks: expiry, dead workers, reservations, restarts.

Runs against a fake Docker client, so it needs no daemon and no GPU:

    .venv/bin/python tests/leak-check.py
"""
import os, sys, time, threading
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
import main

# Runtime state (last use per home volume) must not land in the repo.
import pathlib, tempfile
main.VOLUME_USAGE_FILE = pathlib.Path(tempfile.mkdtemp()) / "volume-usage.json"

ok = 0
bad = 0


def check(name, cond):
    global ok, bad
    print(("PASS " if cond else "FAIL ") + name)
    if cond:
        ok += 1
    else:
        bad += 1


class FakeContainer:
    def __init__(self, name, labels=None, running=True, host_port="49153", mounts=None):
        self.name = name
        self.labels = labels or {}
        self.status = "running" if running else "exited"
        self.stopped = False
        self.attrs = {
            "NetworkSettings": {"Ports": {"8080/tcp": [{"HostPort": host_port}]}},
            "Mounts": list(mounts or []),
        }

    def reload(self):
        pass

    def stop(self, timeout=None):
        self.stopped = True
        self.status = "exited"


class FakeContainers:
    def __init__(self, items=None):
        self.items = list(items or [])

    def get(self, name):
        for c in self.items:
            if c.name == name:
                return c
        raise main.NotFound(name)

    def list(self, filters=None, all=False):
        return list(self.items)


class FakeClient:
    def __init__(self, items=None):
        self.containers = FakeContainers(items)


def fresh_session(sid, gpu="GPU-1", ttl=3600):
    return {
        "session_id": sid, "status": "ready", "profile": "wifi",
        "encoder": "vp9",
        "launch_target": "steam://open/bigpicture", "bitrate_kbps": 35000,
        "stream_url": "http://127.0.0.1:49153/", "stream_user": "ubuntu",
        "stream_password": "pw", "transport": "websockets", "gpu_id": gpu,
        "gpu_mode": "nvidia", "ice_servers": [], "expires_at": int(time.time()) + ttl,
    }


def reset(items=None):
    main.SESSIONS.clear()
    main.RESERVED_GPUS.clear()
    main._client = FakeClient(items)
    main._client_error = None


# 1. an expired session is stopped and its GPU freed, with no request needed
c = FakeContainer("openplay-aaaaaaaaaaaa")
reset([c])
main.SESSIONS["alice"] = fresh_session("aaaaaaaaaaaa-0000", ttl=-1)
main._sweeper_loop.__globals__  # noqa
main.SWEEP_INTERVAL_SECONDS = 1
stop = main._sweeper_stop
stop.clear()
t = threading.Thread(target=main._sweeper_loop, daemon=True)
t.start()
time.sleep(1.6)
stop.set()
t.join(2)
check("expiry happens on a timer, not on a request", main.SESSIONS == {})
check("the expired container was stopped", c.stopped)
check("the GPU is free again", main.gpus_in_use() == set())

# 2. a worker that died releases its slot and GPU
reset([])  # no containers at all: the worker is gone
main.SESSIONS["bob"] = fresh_session("bbbbbbbbbbbb-0000")
main.sweep_expired()
check("a dead worker drops the session", "bob" not in main.SESSIONS)
check("a dead worker frees its GPU", main.gpus_in_use() == set())
check("a dead worker frees its slot", len(main.SESSIONS) == 0)

# 3. a reservation that never became a session expires
reset([])
main.RESERVED_GPUS["GPU-9"] = time.time() - (main.RESERVATION_TTL_SECONDS + 5)
check("a stuck reservation stops holding the card", main.gpus_in_use() == set())
main.RESERVED_GPUS["GPU-8"] = time.time()
check("a fresh reservation still holds it", main.gpus_in_use() == {"GPU-8"})

# 4. workers from a previous process are taken back, not orphaned
live = FakeContainer("openplay-cccccccccccc", host_port="49160")
expired = FakeContainer("openplay-dddddddddddd")
unauth = FakeContainer("openplay-eeeeeeeeeeee", labels={"openplay.session": "eee"})
live.labels = main.session_labels(
    user_id="carol", session_id="cccccccccccc-0000", expires_at=int(time.time()) + 600,
    gpu_mode="nvidia", gpu_id="GPU-2", profile="wifi",
    launch_target="steam://open/bigpicture", password="secret-pw",
)
expired.labels = main.session_labels(
    user_id="dave", session_id="dddddddddddd-0000", expires_at=int(time.time()) - 60,
    gpu_mode="software", gpu_id=None, profile="cellular",
    launch_target="steam://open/bigpicture", password="x",
)
reset([live, expired, unauth])
adopted = main.adopt_running_workers()
check("one running, valid worker is adopted", adopted == 1)
check("the adopted session knows its player", "carol" in main.SESSIONS)
check("the adopted URL uses the real host port",
      main.SESSIONS["carol"]["stream_url"].endswith(":49160/"))
check("the adopted session keeps its GPU", main.SESSIONS["carol"]["gpu_id"] == "GPU-2")
check("the expired worker is stopped", expired.stopped)
check("the unlabelled worker is stopped", unauth.stopped)
check("a fresh adopted session is left running", not live.stopped)

# 5. the adopted session is reclaimed once its worker dies
live.status = "exited"
main.sweep_expired()
check("an adopted session is cleaned up when its worker stops", main.SESSIONS == {})

# 6. docker unreachable: the worker is probably still running, so never forget it
main.SESSIONS.clear()
main.RESERVED_GPUS.clear()
main.SESSIONS["erin"] = fresh_session("ffffffffffff-0000", ttl=-1)  # already expired
# The machine running these tests may well have a Docker daemon (a CI runner
# does), so "Docker is unreachable" has to be forced rather than assumed.
_saved_from_env = main.docker.from_env


def _no_daemon(*args, **kwargs):
    raise main.DockerException("cannot connect to the Docker daemon")


main.docker.from_env = _no_daemon
main._client = None
main._client_error = "no socket"

check("without docker, a session is not declared dead",
      main.container_alive(main.SESSIONS["erin"]) is True)
main.sweep_expired()
check("an expired session that could not be stopped is kept", "erin" in main.SESSIONS)
check("...and its GPU stays counted as busy", main.gpus_in_use() == {"GPU-1"})

try:
    main.stop_session(user_id="erin")
    raised = None
except main.HTTPException as exc:
    raised = exc
check("an explicit stop reports that it could not stop", getattr(raised, "status_code", None) == 503)
check("the session survives a failed stop", "erin" in main.SESSIONS)
main.docker.from_env = _saved_from_env


# 7. two taps on "Open Now" must not launch two workers
class LaunchContainers(FakeContainers):
    def __init__(self, client):
        super().__init__([])
        self.client = client

    def run(self, **kw):
        self.client.run_calls += 1
        self.client.envs.append(kw.get("environment") or {})
        time.sleep(self.client.delay)
        c = FakeContainer(kw["name"], labels=kw.get("labels"), host_port=self.client.port)
        self.items.append(c)
        return c


class LaunchClient(FakeClient):
    def __init__(self, delay=0.3, port="49200"):
        self.images = type("Images", (), {"get": lambda self, name: object()})()
        self.delay = delay
        self.port = port
        self.run_calls = 0
        self.envs = []
        self.containers = LaunchContainers(self)


def run_start(user, client, **kw):
    main.SESSIONS.clear()
    main.RESERVED_GPUS.clear()
    main._STARTING.clear()
    main._client = client
    main._client_error = None
    main.resolve_gpu_mode = lambda: "software"
    req = main.StartSessionRequest(
        profile="wifi", launch_target="steam://open/bigpicture", **kw
    )
    out = {}

    def go():
        try:
            out["value"] = main.start_session(req, user)
        except main.HTTPException as exc:
            out["error"] = exc

    barrier = threading.Barrier(2)
    def race():
        barrier.wait()
        go()

    threads = [threading.Thread(target=race) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(5)
    return out


client = LaunchClient()
res = run_start("double", client)
check("a second tap is refused, not duplicated", getattr(res.get("error"), "status_code", None) == 409)
check("only one worker was created", client.run_calls == 1)
check("only one session is tracked", len(main.SESSIONS) == 1)
check("the slot is released after a failed start", main._STARTING == set())

# 7b. the video choice a player makes is what the worker is told, comes back on
# the session, and a name that is not offered is refused before any worker starts
client = LaunchClient(delay=0.0)
run_start("vp8player", client, encoder="vp8")
check("a chosen encoder reaches the worker's environment",
      bool(client.envs)
      and client.envs[0].get("SELKIES_ENCODER") == "vp8enc,h264enc,vp9enc,jpeg")
check("...and the session reports the choice back",
      main.SESSIONS.get("vp8player", {}).get("encoder") == "vp8")
check("...and it is recorded on the worker for an adopted session",
      client.containers.items[0].labels.get("openplay.encoder") == "vp8")
client = LaunchClient(delay=0.0)
run_start("h264player", client, encoder="h264")
check("H.264 is a real choice, and the default a phone gets",
      bool(client.envs)
      and client.envs[0].get("SELKIES_ENCODER", "").startswith("h264enc")
      and main.StartSessionRequest().encoder == "h264")
typo_client = LaunchClient(delay=0.0)
refused = run_start("typoplayer", typo_client, encoder="h246")
check("a misspelt encoder is refused, and no worker is started for it",
      getattr(refused.get("error"), "status_code", None) == 400
      and typo_client.run_calls == 0)

# 8. a worker that published no port is stopped, not handed out
client = LaunchClient(delay=0.0, port="")
try:
    res = run_start("noport", client)
    err = res.get("error")
except Exception as exc:  # pragma: no cover
    err = exc
check("a worker without a port is refused", getattr(err, "status_code", None) == 503)
check("...and it is stopped again", client.containers.items and client.containers.items[0].stopped)
check("...and nothing is tracked", main.SESSIONS == {})


# 9. stopping while a start is in flight must not orphan the worker
main.SESSIONS.clear()
main._STARTING.clear()
main.SESSIONS.pop("mid", None)
main._client = FakeClient([])
main._STARTING.add("mid")
try:
    main.stop_session(user_id="mid")
    err = None
except main.HTTPException as exc:
    err = exc
check("stopping mid-start is refused, not ignored", getattr(err, "status_code", None) == 409)
main._STARTING.clear()

# 10. per-player home volumes: idle ones are reclaimed, in-use ones are not
class FakeVolume:
    def __init__(self, name, removable=True):
        self.name = name
        self.removable = removable
        self.removed = False
        self.attrs = {}

    def remove(self):
        if not self.removable:
            raise main.DockerException("volume is in use")
        self.removed = True


class FakeVolumes:
    def __init__(self, items=None):
        self.items = list(items or [])

    def list(self):
        return list(self.items)


class VolumeClient(FakeClient):
    def __init__(self, containers=None, volumes=None):
        super().__init__(containers or [])
        self.volumes = FakeVolumes(volumes)


def volume_round(volumes, containers=None, usage=None, sessions=None, starting=None,
                 retention=168, now=None, docker=True):
    main.SESSIONS.clear()
    main.RESERVED_GPUS.clear()
    main._STARTING.clear()
    for user in sessions or []:
        main.SESSIONS[user] = fresh_session("112233445566-0000", gpu=None)
    main._STARTING.update(starting or [])
    main._client = VolumeClient(containers, volumes) if docker else None
    main._client_error = None if docker else "no socket"
    main.VOLUME_RETENTION_HOURS = retention
    main.VOLUME_LAST_USED.clear()
    main.VOLUME_LAST_USED.update(usage or {})
    if docker:
        removed = main.prune_idle_volumes(now=now)
    else:
        # Force a daemon-less run even on a machine that has Docker.
        saved = main.docker.from_env
        main.docker.from_env = _no_daemon
        try:
            removed = main.prune_idle_volumes(now=now)
        finally:
            main.docker.from_env = saved
    main._STARTING.clear()
    return removed


now = time.time()
idle = FakeVolume("openplay-home-idle")
recent = FakeVolume("openplay-home-recent")
removed = volume_round([idle, recent], usage={
    "openplay-home-idle": now - 200 * 3600,
    "openplay-home-recent": now - 2 * 3600,
}, now=now)
check("a volume idle past retention is reclaimed", idle.removed)
check("a recently used volume is kept", not recent.removed)
check("only the idle one is counted", removed == 1)

live = FakeVolume("openplay-home-live")
playing = FakeVolume("openplay-home-playing")
removed = volume_round([live, playing], usage={
    "openplay-home-live": now - 500 * 3600,
    "openplay-home-playing": now - 500 * 3600,
}, sessions=["live"], starting=["playing"], now=now)
check("a streaming player keeps their data however old it looks",
      not live.removed and not playing.removed and removed == 0)

stopped = FakeContainer(
    "openplay-999999999999", running=False,
    mounts=[{"Type": "volume", "Name": "openplay-home-stopped"}],
)
kept = FakeVolume("openplay-home-stopped")
volume_round([kept], [stopped], usage={"openplay-home-stopped": now - 500 * 3600}, now=now)
check("a volume a worker still mounts is kept, even stopped", not kept.removed)

foreign = FakeVolume("postgres-data")
volume_round([foreign], usage={"postgres-data": now - 500 * 3600}, now=now)
check("volumes this app did not create are never touched", not foreign.removed)

newcomer = FakeVolume("openplay-home-newcomer")
volume_round([newcomer], now=now)
check("a volume seen for the first time gets a grace period",
      not newcomer.removed and "openplay-home-newcomer" in main.VOLUME_LAST_USED)

busy_now = FakeVolume("openplay-home-busy", removable=False)
safe = volume_round([busy_now], usage={"openplay-home-busy": now - 500 * 3600}, now=now)
check("a volume Docker refuses to remove is left alone",
      not busy_now.removed and safe == 0)

never = FakeVolume("openplay-home-never")
volume_round([never], usage={"openplay-home-never": now - 500 * 3600},
             retention=0, now=now)
check("retention 0 turns pruning off", not never.removed)

nodocker = FakeVolume("openplay-home-nodocker")
offline = volume_round([nodocker], usage={"openplay-home-nodocker": now - 500 * 3600},
                       now=now, docker=False)
check("without Docker no volume is deleted", not nodocker.removed and offline == 0)
main.VOLUME_RETENTION_HOURS = 168

# 11. what the control plane hands Selkies must match the settings it reads
req = main.StartSessionRequest(profile="wifi", launch_target="steam://open/bigpicture")
saved_mode = main.SELKIES_MODE
main.SELKIES_MODE = "websockets"
ws = main.worker_environment("alice", req, "pw", "software")
check("websockets sessions do not offer a WebRTC switch",
      ws["SELKIES_ENABLE_DUAL_MODE"] == "false")
main.SELKIES_MODE = "webrtc"
wr = main.worker_environment("alice", req, "pw", "software")
check("webrtc sessions keep the switch", wr["SELKIES_ENABLE_DUAL_MODE"] == "true")
main.SELKIES_MODE = saved_mode
check("the CPU path gets an allowed list, not one locked encoder",
      ws["SELKIES_ENCODER"] == "h264enc,vp9enc,vp8enc,jpeg")
vp8_req = main.StartSessionRequest(profile="wifi", encoder="vp8")
check("a player can ask for VP8 instead",
      main.worker_environment("alice", vp8_req, "pw", "software")["SELKIES_ENCODER"]
      == "vp8enc,h264enc,vp9enc,jpeg")
vp9_req = main.StartSessionRequest(profile="wifi", encoder="vp9")
check("...or for VP9, with H.264 still offered next to it",
      main.worker_environment("alice", vp9_req, "pw", "software")["SELKIES_ENCODER"]
      == "vp9enc,h264enc,vp8enc,jpeg")
auto_req = main.StartSessionRequest(profile="wifi", encoder="auto")
check("'automatic' leaves Selkies' own menu alone",
      "SELKIES_ENCODER" not in main.worker_environment("alice", auto_req, "pw", "software"))
check("the session password is the one basic auth uses",
      ws["PASSWD"] == "pw" and ws["SELKIES_BASIC_AUTH_USER"] == "ubuntu")
check("the app is allowed to embed the stream",
      ws["SELKIES_FRAME_ANCESTORS"] == main.STREAM_FRAME_ANCESTORS)
check("the server is told to listen on every interface", ws["SELKIES_PUBLIC"] == "true")
saved_encoder = main.WORKER_ENCODER
main.WORKER_ENCODER = "vp9enc"
check("an explicitly chosen encoder still wins",
      main.worker_environment("alice", req, "pw", "software")["SELKIES_ENCODER"] == "vp9enc")
main.WORKER_ENCODER = saved_encoder

# 12. the phone page's script must at least parse: a syntax error there is a
# blank page for the player, and no other check would notice it.
import re, shutil, subprocess
html = open(os.path.join(ROOT, "index.html")).read()
script = re.search(r"<script>(.*?)</script>", html, re.S)
node = shutil.which("node") or shutil.which("nodejs")
if node and script:
    js = pathlib.Path(tempfile.mkdtemp()) / "app.js"
    js.write_text(script.group(1))
    rc = subprocess.run([node, "--check", str(js)], capture_output=True).returncode
    check("the mobile page's script parses", rc == 0)
else:
    print("SKIP the mobile page's script parses (no node on this machine)")

print("\n%d passed, %d failed" % (ok, bad))
sys.exit(1 if bad else 0)
