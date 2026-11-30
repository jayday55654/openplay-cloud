import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import threading
import time
import uuid
from pathlib import Path
from typing import Dict, List, Optional

import docker
from docker.errors import DockerException, ImageNotFound, NotFound
from docker.types import DeviceRequest
from fastapi import Depends, FastAPI, Header, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from pydantic import BaseModel

BASE_DIR = Path(__file__).resolve().parent

# Settings come from the environment. Loading .env here means every way of
# starting the app honours it — plain `uvicorn main:app`, systemd, a container —
# instead of only the invocations that remember --env-file. Real environment
# variables still win, which is what the container relies on.
try:
    from dotenv import load_dotenv
except ImportError:  # optional: without it only real environment variables count
    load_dotenv = None
if load_dotenv is not None:
    load_dotenv(BASE_DIR / ".env")


# --- Settings ---------------------------------------------------------------
def env_int(name: str, default: int, minimum: int = 0) -> int:
    try:
        return max(minimum, int(os.getenv(name, str(default))))
    except ValueError:
        return default


def in_container() -> bool:
    return Path("/.dockerenv").exists()


def detect_host_ip() -> str:
    """Best-effort LAN address, so a phone can reach the worker without setup."""
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(("1.1.1.1", 80))
            return probe.getsockname()[0]
    except OSError:
        return "127.0.0.1"


# Empty means: detect it. Inside a container that would name the container's own
# address, so the LAN IP has to be supplied there (capture-first-session.sh does).
PUBLIC_HOST_IP = os.getenv("PUBLIC_HOST_IP", "").strip()
if not PUBLIC_HOST_IP:
    PUBLIC_HOST_IP = "127.0.0.1" if in_container() else detect_host_ip()
WORKER_IMAGE = os.getenv("CLOUD_WORKER_IMAGE", "openplay/worker:latest")
WORKER_RUNTIME = os.getenv("WORKER_RUNTIME", "nvidia").strip()
WORKER_GPUS = env_int("WORKER_GPUS", 1)
WORKER_SHM = os.getenv("WORKER_SHM", "2g")
WORKER_VIDEO_PORT = os.getenv("WORKER_VIDEO_PORT", "DFP")
# How a worker reaches a GPU: auto (detect), nvidia (pinned by UUID), drm (Intel,
# AMD or VirGL through /dev/dri) or software (Mesa on the CPU).
WORKER_GPU_MODE = os.getenv("WORKER_GPU_MODE", "auto").strip().lower() or "auto"
# The EGL desktop (Xvfb) worker, used for DRM and software sessions: it is the
# one of the two images that runs without a GPU at all.
WORKER_IMAGE_EGL = os.getenv("CLOUD_WORKER_IMAGE_EGL", "openplay/worker-egl:latest")
# Where the DRM nodes live on the host. A containerised control plane sees them
# only when /dev/dri is mounted into it.
DRM_DEVICE_DIR = Path(os.getenv("DRM_DEVICE_DIR", "/dev/dri"))
# Encoder choice. Players pick one in the app (see ENCODER_MENUS); this
# deployment-wide setting, when set, locks one encoder for every session instead.
WORKER_ENCODER = os.getenv("WORKER_ENCODER", "").strip()

# What a player can pick. Selkies reads SELKIES_ENCODER as an allowed list whose
# first item is the default: the player can still switch among the rest in the
# stream client's own sidebar, and Selkies drops any this host cannot serve.
#
# These are Selkies' codec names, not GStreamer element names. Video is encoded
# by pixelflux, and the base images ship it with libx264, libvpx and SVT-AV1
# bundled, so H.264 is available in every image. That is also why the old habit
# of looking for a GStreamer x264 plugin said the wrong thing about this runtime.
ENCODER_MENUS = {
    "h264": "h264enc,vp9enc,vp8enc,jpeg",
    "vp9": "vp9enc,h264enc,vp8enc,jpeg",
    "vp8": "vp8enc,h264enc,vp9enc,jpeg",
    "jpeg": "jpeg",
    "auto": "",
}
# H.264 on a phone: every iPhone decodes it in hardware, which is what a phone
# with a small battery and a slow radio wants. VP9 is smaller at the same quality,
# so it stays one tap away in the app and in the stream client's sidebar.
MOBILE_ENCODER = "h264"


def encoder_menu(name: str) -> str:
    """The SELKIES_ENCODER value for a player's choice.

    Raises ValueError for anything not in ENCODER_MENUS, so a typo is refused
    with a message instead of reaching a worker that would stream nothing.
    """
    if name not in ENCODER_MENUS:
        raise ValueError(name)
    return ENCODER_MENUS[name]
# Optional Mesa/Vulkan overrides for the drm path; gpu_bootstrap.sh suggests them
# for a VM. Empty means: let Mesa choose, which is right on real hardware.
WORKER_MESA_DRIVER = os.getenv("WORKER_MESA_DRIVER", "").strip()
WORKER_VK_ICD = os.getenv("WORKER_VK_ICD", "").strip()

# Initial desktop mode for each worker, and the cap on its stream frame rate.
STREAM_WIDTH = env_int("STREAM_WIDTH", 1920, minimum=2)
STREAM_HEIGHT = env_int("STREAM_HEIGHT", 1080, minimum=2)
STREAM_FPS = env_int("STREAM_FPS", 60, minimum=1)
# Empty means: leave DISPLAY alone and let the image pick its own display.
DISPLAY_NUM = os.getenv("DISPLAY_NUM", "").strip()
# The driver's procfs: readable by a containerised control plane without nvidia-smi.
PROC_GPU_DIR = Path(os.getenv("GPU_PROC_DIR", "/proc/driver/nvidia/gpus"))
WORKER_TLS = os.getenv("WORKER_TLS", "false").lower() in {"1", "true", "yes", "on"}
# Folder on the host holding cert.pem and key.pem for HTTPS workers (WORKER_TLS=true)
WORKER_CERT_DIR = os.getenv("WORKER_CERT_DIR", "").strip()
# GPUs the control plane may pin sessions to. Empty means: ask nvidia-smi for UUIDs.
WORKER_GPU_IDS = [g.strip() for g in os.getenv("WORKER_GPU_IDS", "").split(",") if g.strip()]
NVIDIA_SMI_BIN = os.getenv("NVIDIA_SMI_BIN", "nvidia-smi")
GPU_CACHE_SECONDS = float(os.getenv("GPU_CACHE_SECONDS", "10"))
SELKIES_MODE = os.getenv("SELKIES_MODE", "websockets").strip() or "websockets"
STREAM_FRAME_ANCESTORS = os.getenv("STREAM_FRAME_ANCESTORS", "*").strip() or "*"
SHARED_GAME_CACHE = os.getenv("SHARED_GAME_CACHE", "").strip()
MAX_CONCURRENT_SESSIONS = env_int("MAX_SESSIONS", 8, minimum=1)
SESSION_TTL_SECONDS = env_int("SESSION_TTL_SECONDS", 3600, minimum=60)
# Each player's Steam login, installed games and saves live in one named volume
# per player, which outlives their worker. Nothing ever removed them, so a box
# collected one per player forever. They are now deleted after this many hours
# without a session (0 turns pruning off), and never while anything could still
# be using them: a live session, a start in flight, or any container that mounts
# them. Deleting them mid-use would lose a player's login and games.
HOME_VOLUME_PREFIX = "openplay-home-"
VOLUME_RETENTION_HOURS = env_int("VOLUME_RETENTION_HOURS", 168, minimum=0)
# Idle volumes are looked for on this cadence (the sweeper runs every 30 s).
VOLUME_GC_INTERVAL_SECONDS = env_int("VOLUME_GC_INTERVAL_SECONDS", 1800, minimum=60)
# Last-use times, so retention survives a restart. A missing file only means
# every existing volume starts a fresh grace period.
VOLUME_USAGE_FILE = Path(
    os.getenv("VOLUME_USAGE_FILE", str(BASE_DIR / "openplay-volume-usage.json"))
)
TURN_URL = os.getenv("TURN_URL", "").strip()
TURN_USER = os.getenv("TURN_USER", "").strip()
TURN_PASS = os.getenv("TURN_PASS", "").strip()

# Tokens double as user ids, so they must be usable in Docker volume names.
USER_TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{2,63}$")
STEAM_URI_PREFIX = "steam://"
STREAM_USER = "ubuntu"

app = FastAPI(title="OpenPlay Cloud", version="1.1.0")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

SESSIONS: Dict[str, dict] = {}
# GPUs claimed by a start request whose container is not created yet, with the
# time of the claim. Without the timestamp an exception between reserving and
# launching marks a card busy for the life of the process.
RESERVED_GPUS: Dict[str, float] = {}
RESERVATION_TTL_SECONDS = env_int("RESERVATION_TTL_SECONDS", 180, minimum=30)
# How often the sweeper looks for expired sessions and dead workers.
SWEEP_INTERVAL_SECONDS = env_int("SWEEP_INTERVAL_SECONDS", 30, minimum=5)
_lock = threading.RLock()
# Players whose start is in flight: without this, two taps on "Open Now" create
# two workers and the second session overwrites the first, orphaning a container
# that still holds its GPU.
_STARTING: set[str] = set()
_sweeper_stop = threading.Event()
_sweeper_thread: Optional[threading.Thread] = None
_client: Optional[docker.DockerClient] = None
_client_error: Optional[str] = None
_gpu_cache: tuple[float, list[str]] = (0.0, [])
VOLUME_LAST_USED: Dict[str, float] = {}
# False once the last-use file cannot be written: without trustworthy times,
# pruning stays off rather than guessing which player is idle.
_volume_usage_ok = True
_last_volume_gc = 0.0


class StartSessionRequest(BaseModel):
    profile: str = "cellular"
    launch_target: str = "steam://open/bigpicture"
    # The player's video choice; see ENCODER_MENUS. Validated in start_session
    # rather than here, so an unknown name comes back as a readable 400.
    encoder: str = MOBILE_ENCODER


class SessionInfo(BaseModel):
    session_id: str
    status: str
    profile: str
    encoder: str
    launch_target: str
    bitrate_kbps: int
    stream_url: str
    stream_user: str
    stream_password: str
    transport: str
    gpu_id: Optional[str] = None
    gpu_mode: Optional[str] = None
    ice_servers: List[dict]
    expires_at: int


# --- Docker -----------------------------------------------------------------
def get_docker() -> Optional[docker.DockerClient]:
    """Connect to the Docker daemon once. Returns None if it isn't reachable."""
    global _client, _client_error
    if _client is not None:
        return _client
    try:
        client = docker.from_env()
        client.ping()
        _client = client
        _client_error = None
        return client
    except DockerException as exc:
        _client_error = (str(exc).splitlines() or [exc.__class__.__name__])[0]
        return None


def first_line(exc: Exception) -> str:
    return (str(exc).splitlines() or [exc.__class__.__name__])[0]


def container_name_for(session_id: str) -> str:
    return f"openplay-{session_id[:12]}"


# --- GPU pinning ------------------------------------------------------------
def gpus_from_proc() -> list[dict]:
    """GPU ids and names from the driver's procfs.

    A containerised control plane has no nvidia-smi, but /proc/driver/nvidia can
    be bind-mounted read-only, which is enough to pin sessions by UUID.
    """
    found: list[dict] = []
    try:
        entries = sorted(PROC_GPU_DIR.iterdir())
    except OSError:
        return found
    for entry in entries:
        try:
            text = (entry / "information").read_text()
        except OSError:
            continue
        gpu_uuid = ""
        model = ""
        for line in text.splitlines():
            key, _, value = line.partition(":")
            key = key.strip()
            if key == "GPU UUID":
                gpu_uuid = value.strip()
            elif key == "Model":
                model = value.strip()
        if gpu_uuid:
            found.append({"id": gpu_uuid, "name": model})
    return found


def gpu_source() -> str:
    if WORKER_GPU_IDS:
        return "WORKER_GPU_IDS"
    if shutil.which(NVIDIA_SMI_BIN):
        return "nvidia-smi"
    if gpus_from_proc():
        return "procfs"
    return "none"


def drm_devices() -> list[str]:
    """DRM nodes that give Mesa hardware acceleration (Intel, AMD, VirGL).

    Render nodes are what VA-API and Vulkan use, so they win over card nodes.
    """
    try:
        names = [entry.name for entry in DRM_DEVICE_DIR.iterdir()]
    except OSError:
        return []
    renders = sorted(str(DRM_DEVICE_DIR / name) for name in names if name.startswith("renderD"))
    if renders:
        return renders
    return sorted(str(DRM_DEVICE_DIR / name) for name in names if re.fullmatch(r"card\d+", name))


def drm_group_ids() -> list[str]:
    """Groups that own the DRM nodes: the session user must be able to open them."""
    gids: list[str] = []
    for node in drm_devices():
        try:
            gid = str(os.stat(node).st_gid)
        except OSError:
            continue
        if gid not in gids:
            gids.append(gid)
    return gids


def resolve_gpu_mode() -> str:
    """Acceleration a new session gets: nvidia (pinned), drm, or software."""
    if WORKER_GPU_MODE in {"nvidia", "drm", "software"}:
        return WORKER_GPU_MODE
    if WORKER_GPUS > 0 and enumerate_gpus():
        return "nvidia"
    if drm_devices():
        return "drm"
    return "software"


def worker_image_for(gpu_mode: str) -> str:
    """The GLX image owns a GPU; the EGL image shares one or runs on the CPU."""
    return WORKER_IMAGE if gpu_mode == "nvidia" else WORKER_IMAGE_EGL


def build_command_for(gpu_mode: str) -> str:
    if gpu_mode == "nvidia":
        return f"docker build -f Dockerfile.worker -t {WORKER_IMAGE} ."
    return (
        "docker build -f Dockerfile.worker --build-arg "
        f"BASE_IMAGE=ghcr.io/selkies-project/selkies-egl-desktop:26.04 -t {WORKER_IMAGE_EGL} ."
    )


def enumerate_gpus() -> list[str]:
    """GPU ids Docker can pin to: WORKER_GPU_IDS, nvidia-smi, then procfs."""
    global _gpu_cache
    if WORKER_GPU_IDS:
        return list(WORKER_GPU_IDS)

    cached_at, cached = _gpu_cache
    if cached and (time.time() - cached_at) < GPU_CACHE_SECONDS:
        return list(cached)

    gpus: list[str] = []
    try:
        result = subprocess.run(
            [NVIDIA_SMI_BIN, "--query-gpu=uuid", "--format=csv,noheader"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        gpus = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    except (OSError, subprocess.SubprocessError):
        gpus = []

    if not gpus:
        gpus = [gpu["id"] for gpu in gpus_from_proc()]

    _gpu_cache = (time.time(), gpus)
    return list(gpus)


def to_int(value: str) -> Optional[int]:
    try:
        return int(float(value))
    except (TypeError, ValueError):
        return None


def gpu_snapshot() -> list[dict]:
    """Per-GPU stats from nvidia-smi, falling back to bare ids."""
    gpus = enumerate_gpus()
    stats: dict[str, dict] = {}
    if gpus and not WORKER_GPU_IDS:
        try:
            result = subprocess.run(
                [
                    NVIDIA_SMI_BIN,
                    "--query-gpu=uuid,name,memory.total,memory.used,utilization.gpu,temperature.gpu",
                    "--format=csv,noheader,nounits",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            for line in result.stdout.splitlines():
                parts = [p.strip() for p in line.split(",")]
                if len(parts) >= 6 and parts[0]:
                    stats[parts[0]] = {
                        "name": parts[1],
                        "memory_total_mb": to_int(parts[2]),
                        "memory_used_mb": to_int(parts[3]),
                        "utilization_percent": to_int(parts[4]),
                        "temperature_c": to_int(parts[5]),
                    }
        except (OSError, subprocess.SubprocessError):
            pass
    proc_names = {gpu["id"]: gpu.get("name", "") for gpu in gpus_from_proc()}
    return [
        {"id": gpu, "name": proc_names.get(gpu) or "GPU", **stats.get(gpu, {})}
        for gpu in gpus
    ]


def mask_token(token: str) -> str:
    return token[:3] + "…" if len(token) > 6 else token[:1] + "…"


def drop_stale_reservations(now: Optional[float] = None) -> None:
    """Forget reservations from starts that never finished."""
    moment = time.time() if now is None else now
    with _lock:
        for gpu, reserved_at in list(RESERVED_GPUS.items()):
            if moment - reserved_at > RESERVATION_TTL_SECONDS:
                RESERVED_GPUS.pop(gpu, None)


def gpus_in_use() -> set[str]:
    """GPUs held by a live session or by a start that is still in flight."""
    drop_stale_reservations()
    with _lock:
        return {s["gpu_id"] for s in SESSIONS.values() if s.get("gpu_id")} | set(RESERVED_GPUS)


def allocate_gpu() -> Optional[str]:
    """Reserve one free GPU for a new session, or None when all are busy."""
    drop_stale_reservations()
    with _lock:
        used = {s["gpu_id"] for s in SESSIONS.values() if s.get("gpu_id")} | set(RESERVED_GPUS)
        for gpu in enumerate_gpus():
            if gpu not in used:
                RESERVED_GPUS[gpu] = time.time()
                return gpu
    return None


def release_gpu(gpu_id: Optional[str]) -> None:
    if not gpu_id:
        return
    with _lock:
        RESERVED_GPUS.pop(gpu_id, None)


def stop_container(session: dict) -> bool:
    """Stop a worker. True when it is stopped or already gone, False when Docker
    could not be reached: the container may still be running, so a caller must
    not forget the session and free its GPU on a guess."""
    client = get_docker()
    if client is None:
        return False
    try:
        client.containers.get(container_name_for(session["session_id"])).stop(timeout=8)
        return True
    except NotFound:
        return True
    except DockerException:
        return False


def container_alive(session: dict) -> bool:
    """Is this session's worker still running?

    A worker that crashed keeps its session, slot and GPU until the TTL unless
    something checks, which is how a card stays "busy" for an hour.
    """
    client = get_docker()
    if client is None:
        # Docker unreachable: do not throw away sessions on a guess.
        return True
    try:
        container = client.containers.get(container_name_for(session["session_id"]))
        container.reload()
        return getattr(container, "status", "") == "running"
    except NotFound:
        return False
    except DockerException:
        return True


def worker_host_port(container) -> str:
    """Host port the worker published, or "" when Docker does not report one.

    The port is assigned by Docker at start, so guessing 8080 always produces a
    URL that goes nowhere. Callers must treat "" as a failed start.
    """
    for _ in range(3):
        try:
            container.reload()
            ports = (container.attrs.get("NetworkSettings") or {}).get("Ports") or {}
            bindings = ports.get("8080/tcp") or []
            if bindings and bindings[0].get("HostPort"):
                return bindings[0]["HostPort"]
        except DockerException:
            pass
        time.sleep(0.2)
    return ""


# --- Per-player home volumes ------------------------------------------------
def home_volume_for(user_id: str) -> str:
    return f"{HOME_VOLUME_PREFIX}{user_id}"


def load_volume_usage() -> None:
    """Read last-use times. A missing or corrupt file changes nothing else."""
    try:
        raw = json.loads(VOLUME_USAGE_FILE.read_text())
    except (OSError, ValueError):
        raw = {}
    fresh: Dict[str, float] = {}
    if isinstance(raw, dict):
        for name, stamp in raw.items():
            name = str(name)
            if not name.startswith(HOME_VOLUME_PREFIX):
                continue
            if isinstance(stamp, (int, float)) and not isinstance(stamp, bool):
                fresh[name] = float(stamp)
    with _lock:
        VOLUME_LAST_USED.clear()
        VOLUME_LAST_USED.update(fresh)


def save_volume_usage() -> bool:
    """Write last-use times atomically. False when the file cannot be written."""
    global _volume_usage_ok
    with _lock:
        payload = dict(VOLUME_LAST_USED)
    tmp = VOLUME_USAGE_FILE.with_name(VOLUME_USAGE_FILE.name + ".tmp")
    try:
        VOLUME_USAGE_FILE.parent.mkdir(parents=True, exist_ok=True)
        tmp.write_text(json.dumps(payload, sort_keys=True))
        os.replace(tmp, VOLUME_USAGE_FILE)
    except OSError:
        try:
            tmp.unlink()
        except OSError:
            pass
        _volume_usage_ok = False
        return False
    _volume_usage_ok = True
    return True


def touch_home_volume(user_id: str, when: Optional[float] = None) -> None:
    """Record that this player's data was used now: retention counts from here."""
    if not USER_TOKEN_RE.match(user_id):
        return
    with _lock:
        VOLUME_LAST_USED[home_volume_for(user_id)] = time.time() if when is None else when
    save_volume_usage()


def prune_idle_volumes(now: Optional[float] = None) -> int:
    """Delete per-player home volumes nobody has used for a long time.

    Only `openplay-home-*` volumes are considered, a player with a live session
    or a start in flight is skipped however old their volume looks, and a volume
    any container still mounts (running or stopped) is skipped. Docker itself
    refuses to remove a volume that is in use, which is the final backstop
    against deleting data out from under an active player.
    """
    if VOLUME_RETENTION_HOURS <= 0 or not _volume_usage_ok:
        return 0
    client = get_docker()
    if client is None:
        return 0
    try:
        volume_list = client.volumes.list()
    except DockerException:
        return 0

    ours: Dict[str, object] = {}
    for volume in volume_list:
        name = getattr(volume, "name", "") or ""
        if name.startswith(HOME_VOLUME_PREFIX) and len(name) > len(HOME_VOLUME_PREFIX):
            ours[name] = volume

    # Records for volumes that no longer exist would otherwise grow forever.
    with _lock:
        stale = [name for name in VOLUME_LAST_USED if name not in ours]
        for name in stale:
            VOLUME_LAST_USED.pop(name, None)
    if stale:
        save_volume_usage()

    if not ours:
        return 0

    mounted: set[str] = set()
    try:
        for container in client.containers.list(all=True):
            for mount in (getattr(container, "attrs", None) or {}).get("Mounts") or []:
                if mount.get("Type") == "volume" and mount.get("Name"):
                    mounted.add(mount["Name"])
    except DockerException:
        # Cannot prove any volume is unused, so delete nothing this round.
        return 0

    moment = time.time() if now is None else now
    cutoff = moment - VOLUME_RETENTION_HOURS * 3600
    removed = 0
    seeded = False

    for name, volume in sorted(ours.items()):
        if name in mounted:
            continue
        user_id = name[len(HOME_VOLUME_PREFIX):]
        with _lock:
            if user_id in SESSIONS or user_id in _STARTING:
                continue
            last_used = VOLUME_LAST_USED.get(name)
            if last_used is None:
                # First sight of a volume from an older install: start its
                # grace now instead of guessing when it was last used.
                VOLUME_LAST_USED[name] = moment
                seeded = True
                continue
        if last_used > cutoff:
            continue
        try:
            volume.remove()
        except NotFound:
            pass
        except DockerException:
            # In use after all, or another race: leave it for the next round.
            continue
        else:
            removed += 1
        with _lock:
            VOLUME_LAST_USED.pop(name, None)
        save_volume_usage()

    if seeded:
        save_volume_usage()
    return removed


# --- Sessions ---------------------------------------------------------------
def session_labels(
    *,
    user_id: str,
    session_id: str,
    expires_at: int,
    gpu_mode: str,
    gpu_id: Optional[str],
    profile: str,
    launch_target: str,
    password: str,
    encoder: str = MOBILE_ENCODER,
) -> dict:
    """Everything a restarted control plane needs to take this worker back.

    The password already lives in the container's environment, which anyone who
    can inspect the container can read, so a label adds no exposure.
    """
    return {
        "openplay.session": session_id,
        "openplay.user": user_id,
        "openplay.expires_at": str(expires_at),
        "openplay.mode": gpu_mode,
        "openplay.gpu": gpu_id or "",
        "openplay.profile": profile,
        "openplay.encoder": encoder,
        "openplay.launch": launch_target,
        "openplay.password": password,
    }


def adopt_running_workers() -> int:
    """Take back workers left running by a previous control plane process.

    A restart used to orphan them: the containers kept their GPU and port while
    nothing tracked, expired or stopped them. Anything unlabelled, incomplete or
    already expired is stopped instead of adopted.
    """
    client = get_docker()
    if client is None:
        return 0
    try:
        containers = client.containers.list(filters={"label": "openplay.session"})
    except DockerException:
        return 0

    now = int(time.time())
    adopted = 0
    for container in containers:
        labels = getattr(container, "labels", None) or {}
        session_id = (labels.get("openplay.session") or "").strip()
        user_id = (labels.get("openplay.user") or "").strip()
        try:
            expires_at = int(labels.get("openplay.expires_at") or 0)
        except (TypeError, ValueError):
            expires_at = 0

        usable = bool(session_id) and bool(USER_TOKEN_RE.match(user_id)) and expires_at > now
        if not usable:
            try:
                container.stop(timeout=8)
            except DockerException:
                pass
            continue

        host_port = worker_host_port(container)
        if not host_port:
            try:
                container.stop(timeout=8)
            except DockerException:
                pass
            continue

        profile = (labels.get("openplay.profile") or "wifi").strip()
        info = {
            "session_id": session_id,
            "status": "ready",
            "profile": profile,
            "encoder": (labels.get("openplay.encoder") or MOBILE_ENCODER),
            "launch_target": (labels.get("openplay.launch") or STEAM_URI_PREFIX + "open/bigpicture"),
            "bitrate_kbps": profile_to_bitrate(profile),
            "stream_url": (
                f"{'https' if WORKER_TLS else 'http'}://{PUBLIC_HOST_IP}:{host_port}/"
            ),
            "stream_user": STREAM_USER,
            "stream_password": labels.get("openplay.password") or "",
            "transport": SELKIES_MODE,
            "gpu_id": labels.get("openplay.gpu") or None,
            "gpu_mode": labels.get("openplay.mode") or resolve_gpu_mode(),
            "ice_servers": ice_servers() if SELKIES_MODE == "webrtc" else [],
            "expires_at": expires_at,
        }
        with _lock:
            if user_id in SESSIONS:
                # Two workers for one player: keep the tracked one.
                try:
                    container.stop(timeout=8)
                except DockerException:
                    pass
                continue
            SESSIONS[user_id] = info
        adopted += 1
    return adopted


def _sweeper_loop() -> None:
    global _last_volume_gc
    while not _sweeper_stop.wait(SWEEP_INTERVAL_SECONDS):
        try:
            sweep_expired()
        except Exception:  # a sweep must not kill the thread
            continue
        if time.time() - _last_volume_gc < VOLUME_GC_INTERVAL_SECONDS:
            continue
        _last_volume_gc = time.time()
        try:
            prune_idle_volumes()
        except Exception:  # pruning is best effort, never fatal
            pass


def profile_to_bitrate(profile: str) -> int:
    return 35000 if profile == "wifi" else 12000


def ice_servers() -> List[dict]:
    """Only used when the worker runs the WebRTC transport."""
    servers: List[dict] = [{"urls": "stun:stun.l.google.com:19302"}]
    if TURN_URL:
        entry: dict = {"urls": TURN_URL}
        if TURN_USER:
            entry["username"] = TURN_USER
        if TURN_PASS:
            entry["credential"] = TURN_PASS
        servers.append(entry)
    return servers


def turn_host_port(url: str) -> tuple[str, str]:
    """Split turn:host:port into the host and port Selkies expects."""
    rest = url.split(":", 1)[1] if ":" in url else url
    rest = rest.split("?", 1)[0].strip("/")
    if ":" in rest:
        host, port = rest.rsplit(":", 1)
        return host, port
    return rest, "3478"


def worker_environment(
    user_id: str, req: StartSessionRequest, password: str, gpu_mode: str = "nvidia"
) -> dict:
    env = {
        "USER_ID": user_id,
        "LAUNCH_URI": req.launch_target,
        "PASSWD": password,
        "TZ": os.getenv("TZ", "UTC"),
        # Selkies
        "SELKIES_PUBLIC": "true",
        "SELKIES_MODE": SELKIES_MODE,
        "SELKIES_ENABLE_HTTPS": "true" if WORKER_TLS else "false",
        "SELKIES_ENABLE_BASIC_AUTH": "true",
        "SELKIES_BASIC_AUTH_USER": STREAM_USER,
        "SELKIES_FRAME_ANCESTORS": STREAM_FRAME_ANCESTORS,
        # Selkies offers a WebRTC/WebSocket switch in its UI by default. Only
        # give it one when this deployment actually runs WebRTC: on the default
        # transport the switch would drop a player onto a transport with no TURN
        # to carry it through carrier NAT. It also makes the entrypoint skip the
        # internal coTURN it would otherwise start for every websockets session.
        "SELKIES_ENABLE_DUAL_MODE": "true" if SELKIES_MODE == "webrtc" else "false",
        "SELKIES_CONGESTION_CONTROL": "true",
        # Wi-Fi starts at 60 fps, mobile data at 30, never above STREAM_FPS.
        "SELKIES_FRAMERATE": str(min(STREAM_FPS, 60 if req.profile == "wifi" else 30)),
        "SELKIES_VIDEO_BITRATE": str(profile_to_bitrate(req.profile)),
        # Initial desktop mode, which the client may resize afterwards.
        "DISPLAY_SIZEW": str(STREAM_WIDTH),
        "DISPLAY_SIZEH": str(STREAM_HEIGHT),
        "DISPLAY_REFRESH": str(STREAM_FPS),
    }
    if gpu_mode == "nvidia":
        # The GLX image's own X server picks the card by display output.
        env["VIDEO_PORT"] = WORKER_VIDEO_PORT
        env["NVIDIA_DRIVER_CAPABILITIES"] = "all"
    elif gpu_mode == "software":
        # No GPU at all: Mesa's CPU rasterizers. The launcher adds Lavapipe's
        # Vulkan ICD when the image has one, so a missing path cannot break Vulkan.
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        env["MESA_LOADER_DRIVER_OVERRIDE"] = "llvmpipe"
    if gpu_mode == "drm" and WORKER_MESA_DRIVER:
        # Forcing a Mesa driver is only for a VM whose autodetection fails.
        env["MESA_LOADER_DRIVER_OVERRIDE"] = WORKER_MESA_DRIVER
    if gpu_mode != "nvidia" and WORKER_VK_ICD:
        env["VK_ICD_FILENAMES"] = WORKER_VK_ICD
    # The player's choice, as an allowed list whose first item is the default.
    # An operator lock wins over it; so does "auto", which leaves the image's own
    # menu alone.
    if WORKER_ENCODER:
        env["SELKIES_ENCODER"] = WORKER_ENCODER
    else:
        menu = encoder_menu(req.encoder)
        if menu:
            env["SELKIES_ENCODER"] = menu
    if DISPLAY_NUM:
        # Only override the image's own display when explicitly asked to.
        env["DISPLAY"] = f":{DISPLAY_NUM}"
    if WORKER_TLS and WORKER_CERT_DIR:
        env["SELKIES_HTTPS_CERT"] = "/certs/cert.pem"
        env["SELKIES_HTTPS_KEY"] = "/certs/key.pem"
    if SELKIES_MODE == "webrtc" and TURN_URL:
        turn_host, turn_port = turn_host_port(TURN_URL)
        env["SELKIES_TURN_HOST"] = turn_host
        env["SELKIES_TURN_PORT"] = turn_port
        if TURN_USER:
            env["SELKIES_TURN_USERNAME"] = TURN_USER
        if TURN_PASS:
            env["SELKIES_TURN_PASSWORD"] = TURN_PASS
    return env


def sweep_expired() -> None:
    """Drop sessions that expired, and sessions whose worker is gone.

    Runs on a timer as well as on each route: a phone that closes the app never
    calls anything again, so expiry cannot depend on a request arriving.
    """
    now = int(time.time())
    with _lock:
        expired = [(uid, s) for uid, s in SESSIONS.items() if s["expires_at"] <= now]
        candidates = list(SESSIONS.items())

    for uid, session in expired:
        if not stop_container(session):
            # Docker is unreachable, so the worker is probably still running.
            # Keep tracking it: freeing its GPU here would let the next start
            # put a second session on the same card.
            continue
        with _lock:
            if SESSIONS.get(uid) is session:
                SESSIONS.pop(uid, None)
        release_gpu(session.get("gpu_id"))
        touch_home_volume(uid)

    drop_stale_reservations()
    for uid, session in candidates:
        if container_alive(session):
            continue
        with _lock:
            if SESSIONS.get(uid) is not session:
                continue
            SESSIONS.pop(uid, None)
        release_gpu(session.get("gpu_id"))
        touch_home_volume(uid)


def get_current_user(authorization: str = Header(default="")) -> str:
    if not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Missing Bearer token in the Authorization header")
    token = authorization.removeprefix("Bearer ").strip()
    if not token:
        raise HTTPException(status_code=401, detail="Invalid token")
    if not USER_TOKEN_RE.match(token):
        raise HTTPException(
            status_code=401,
            detail="Token must be 3-64 characters: letters, numbers, dot, dash or underscore",
        )
    return token


# --- Routes -----------------------------------------------------------------
@app.get("/")
def serve_mobile_app():
    return FileResponse(BASE_DIR / "index.html")


@app.get("/api/health")
def health():
    client = get_docker()
    gpus = enumerate_gpus()
    busy = gpus_in_use()
    return {
        "ok": True,
        "docker": client is not None,
        "docker_error": _client_error,
        "worker_image": WORKER_IMAGE,
        "worker_image_egl": WORKER_IMAGE_EGL,
        "worker_runtime": WORKER_RUNTIME or None,
        "worker_gpus": WORKER_GPUS,
        "gpu_mode": resolve_gpu_mode(),
        "drm_devices": drm_devices(),
        "worker_tls": WORKER_TLS,
        "stream": {
            "width": STREAM_WIDTH,
            "height": STREAM_HEIGHT,
            "fps": STREAM_FPS,
            "display": f":{DISPLAY_NUM}" if DISPLAY_NUM else "image default",
            "public_host_ip": PUBLIC_HOST_IP,
            "gpu_source": gpu_source(),
        },
        "worker_gpu_ids": WORKER_GPU_IDS or None,
        "gpus": [{"id": gpu, "busy": gpu in busy} for gpu in gpus],
        "free_gpus": sum(1 for gpu in gpus if gpu not in busy),
        "transport": SELKIES_MODE,
        "max_sessions": MAX_CONCURRENT_SESSIONS,
        "active_sessions": len(SESSIONS),
        "session_ttl_seconds": SESSION_TTL_SECONDS,
        "home_volume_retention_hours": VOLUME_RETENTION_HOURS,
        "turn_configured": bool(TURN_URL),
    }


@app.get("/api/dashboard")
def get_dashboard(user_id: str = Depends(get_current_user)):
    """Capacity, per-GPU stats and live sessions for the GPU dashboard."""
    sweep_expired()
    busy = gpus_in_use()
    now = int(time.time())

    with _lock:
        sessions = [
            {
                "user": mask_token(uid),
                "session_id": session["session_id"],
                "gpu_id": session.get("gpu_id"),
                "profile": session["profile"],
                "transport": session["transport"],
                "expires_in": max(0, session["expires_at"] - now),
            }
            for uid, session in SESSIONS.items()
        ]
        reserved = set(RESERVED_GPUS)

    gpus = gpu_snapshot()
    for gpu in gpus:
        gpu["busy"] = gpu["id"] in busy
        gpu["reserved"] = gpu["id"] in reserved

    return {
        "capacity": {
            "gpu_count": len(gpus),
            "free_gpus": sum(1 for gpu in gpus if not gpu["busy"]),
            "active_sessions": len(sessions),
            "max_sessions": MAX_CONCURRENT_SESSIONS,
            "transport": SELKIES_MODE,
            "gpu_mode": resolve_gpu_mode(),
            "session_ttl_seconds": SESSION_TTL_SECONDS,
        },
        "gpus": gpus,
        "sessions": sessions,
    }


@app.get("/api/session")
def get_session(user_id: str = Depends(get_current_user)):
    sweep_expired()
    session = SESSIONS.get(user_id)
    if not session:
        return {"active": False}
    return {"active": True, **session}


@app.post("/api/session/start", response_model=SessionInfo)
def start_session(req: StartSessionRequest, user_id: str = Depends(get_current_user)):
    """Claim the player's slot, then build the worker.

    The claim happens before anything slow: two taps on "Open Now" used to create
    two workers, and the second session replaced the first in SESSIONS, leaving a
    container nothing would ever stop.
    """
    sweep_expired()

    if not req.launch_target.startswith(STEAM_URI_PREFIX):
        raise HTTPException(status_code=400, detail="launch_target must be a steam:// URI")

    try:
        encoder_menu(req.encoder)
    except ValueError:
        raise HTTPException(
            status_code=400,
            detail=f"encoder must be one of {', '.join(ENCODER_MENUS)}",
        )

    with _lock:
        existing = SESSIONS.get(user_id)
        if existing:
            return existing
        if user_id in _STARTING:
            raise HTTPException(
                status_code=409,
                detail="A session is already starting for this token. Give it a second, then check again.",
            )
        if len(SESSIONS) >= MAX_CONCURRENT_SESSIONS:
            raise HTTPException(
                status_code=503,
                detail=f"All {MAX_CONCURRENT_SESSIONS} OpenPlay Cloud slots are busy. Try again shortly.",
            )
        _STARTING.add(user_id)

    try:
        return _launch_session(req, user_id)
    finally:
        with _lock:
            _STARTING.discard(user_id)


def _launch_session(req: StartSessionRequest, user_id: str) -> dict:
    """Create the worker for a start that already owns a slot."""
    client = get_docker()
    if client is None:
        raise HTTPException(
            status_code=503,
            detail=(
                "Docker is not reachable in this environment"
                + (f" ({_client_error})" if _client_error else "")
                + ". OpenPlay needs Docker to launch a streaming worker (the NVIDIA runtime too,"
                + " on the nvidia path)."
            ),
        )

    gpu_mode = resolve_gpu_mode()
    worker_image = worker_image_for(gpu_mode)
    try:
        client.images.get(worker_image)
    except ImageNotFound:
        raise HTTPException(
            status_code=503,
            detail=(
                f"Worker image '{worker_image}' is not installed for {gpu_mode} acceleration. "
                f"Build it with: {build_command_for(gpu_mode)}"
            ),
        )
    except DockerException as exc:
        raise HTTPException(status_code=503, detail=f"Docker error while looking for the worker image: {first_line(exc)}")

    gpu_id: Optional[str] = None
    if gpu_mode == "nvidia" and WORKER_GPUS > 0:
        gpus = enumerate_gpus()
        if not gpus:
            raise HTTPException(
                status_code=503,
                detail=(
                    "No GPUs found to pin this session to: nvidia-smi listed none on the control plane. "
                    "Set WORKER_GPU_IDS=GPU-uuid,..., make nvidia-smi available to the control plane, "
                    "or set WORKER_GPU_MODE=auto to fall back to /dev/dri or software."
                ),
            )
        gpu_id = allocate_gpu()
        if gpu_id is None:
            raise HTTPException(
                status_code=503,
                detail=f"All {len(gpus)} GPUs are already streaming to other players. Stop one or wait for it to expire.",
            )

    session_id = str(uuid.uuid4())
    bitrate_kbps = profile_to_bitrate(req.profile)
    stream_password = secrets.token_urlsafe(12)
    expires_at = int(time.time()) + SESSION_TTL_SECONDS

    # Steam lives in the home directory; the volume keeps logins and games.
    volumes = {
        home_volume_for(user_id): {"bind": "/home/ubuntu", "mode": "rw"},
    }
    # The volume is in use from now on, so its retention clock restarts.
    touch_home_volume(user_id)
    if SHARED_GAME_CACHE and os.path.isdir(SHARED_GAME_CACHE):
        volumes[SHARED_GAME_CACHE] = {"bind": "/mnt/games", "mode": "ro"}
    if WORKER_TLS and WORKER_CERT_DIR:
        volumes[WORKER_CERT_DIR] = {"bind": "/certs", "mode": "ro"}

    environment = worker_environment(user_id, req, stream_password, gpu_mode)
    if gpu_id:
        # Belt and braces: some older NVIDIA runtimes only honour this variable.
        environment["NVIDIA_VISIBLE_DEVICES"] = gpu_id

    run_kwargs = dict(
        image=worker_image,
        name=container_name_for(session_id),
        detach=True,
        remove=True,
        environment=environment,
        volumes=volumes,
        ports={"8080/tcp": None},
        shm_size=WORKER_SHM,
        labels=session_labels(
            user_id=user_id,
            session_id=session_id,
            expires_at=expires_at,
            gpu_mode=gpu_mode,
            gpu_id=gpu_id,
            profile=req.profile,
            launch_target=req.launch_target,
            password=stream_password,
            encoder=req.encoder,
        ),
    )
    if gpu_mode == "nvidia":
        if WORKER_RUNTIME:
            run_kwargs["runtime"] = WORKER_RUNTIME
        if gpu_id:
            # Pin to this exact card, so two sessions never share one GPU.
            run_kwargs["device_requests"] = [DeviceRequest(device_ids=[gpu_id], capabilities=[["gpu"]])]
    elif gpu_mode == "drm":
        # Mesa reaches an Intel/AMD/VirGL GPU through its DRM nodes; the session
        # user needs the groups that own them.
        nodes = drm_devices()
        if nodes:
            run_kwargs["devices"] = [f"{node}:{node}:rwm" for node in nodes]
        gids = drm_group_ids()
        if gids:
            run_kwargs["group_add"] = gids

    try:
        container = client.containers.run(**run_kwargs)
    except Exception as exc:
        release_gpu(gpu_id)
        raise HTTPException(status_code=503, detail=f"Could not start the streaming worker: {first_line(exc)}")

    host_port = worker_host_port(container)
    if not host_port:
        # The worker exists but nothing can reach it: stop it rather than hand
        # back a URL that goes nowhere, and free the card it is holding.
        stop_container({"session_id": session_id})
        release_gpu(gpu_id)
        raise HTTPException(
            status_code=503,
            detail="The worker started but published no stream port, so it was stopped. Check docker logs for the worker.",
        )

    scheme = "https" if WORKER_TLS else "http"
    info = {
        "session_id": session_id,
        "status": "ready",
        "profile": req.profile,
        "encoder": req.encoder,
        "launch_target": req.launch_target,
        "bitrate_kbps": bitrate_kbps,
        "stream_url": f"{scheme}://{PUBLIC_HOST_IP}:{host_port}/",
        "stream_user": STREAM_USER,
        "stream_password": stream_password,
        "transport": SELKIES_MODE,
        "gpu_id": gpu_id,
        "gpu_mode": gpu_mode,
        "ice_servers": ice_servers() if SELKIES_MODE == "webrtc" else [],
        "expires_at": expires_at,
    }
    with _lock:
        SESSIONS[user_id] = info
        if gpu_id:
            RESERVED_GPUS.pop(gpu_id, None)
    return info


@app.post("/api/session/stop")
def stop_session(user_id: str = Depends(get_current_user)):
    with _lock:
        session = SESSIONS.get(user_id)
        starting = user_id in _STARTING
    if not session:
        if starting:
            # Stopping mid-start would leave the worker that is being created
            # tracked by nobody, which is exactly the leak the slot guards.
            raise HTTPException(
                status_code=409,
                detail="A session is still starting for this token; stop it again once it appears.",
            )
        return {"status": "idle"}

    if not stop_container(session):
        raise HTTPException(
            status_code=503,
            detail=(
                "Docker is not reachable, so this worker could not be stopped. "
                "It is still tracked and will be stopped once Docker answers."
            ),
        )
    with _lock:
        if SESSIONS.get(user_id) is session:
            SESSIONS.pop(user_id, None)
    release_gpu(session.get("gpu_id"))
    # Their data was in use until now, so it stays for the full retention.
    touch_home_volume(user_id)
    return {"status": "stopped", "session_id": session["session_id"]}


@app.on_event("startup")
def start_sweeper() -> None:
    """Reclaim what the last process left behind, then expire on a timer."""
    global _sweeper_thread
    load_volume_usage()
    adopt_running_workers()
    try:
        prune_idle_volumes()
    except Exception:  # a slow or odd Docker daemon must not block startup
        pass
    _sweeper_stop.clear()
    _sweeper_thread = threading.Thread(target=_sweeper_loop, name="openplay-sweeper", daemon=True)
    _sweeper_thread.start()


@app.on_event("shutdown")
def stop_all_sessions():
    _sweeper_stop.set()
    if _sweeper_thread is not None:
        _sweeper_thread.join(timeout=5)
    with _lock:
        sessions = list(SESSIONS.values())
        SESSIONS.clear()
    for session in sessions:
        stop_container(session)


if __name__ == "__main__":
    import uvicorn

    uvicorn.run(app, host="0.0.0.0", port=8000)
