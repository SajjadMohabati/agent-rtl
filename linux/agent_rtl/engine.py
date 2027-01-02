from __future__ import annotations

import base64
import configparser
from dataclasses import dataclass
from enum import Enum
import hashlib
import http.client
import json
import os
from pathlib import Path
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import tempfile
import time
from typing import Optional
from urllib.parse import urlparse


class AppKind(str, Enum):
    ANTIGRAVITY = "antigravity"
    CLAUDE = "claude"

    @property
    def display_name(self) -> str:
        return "Antigravity" if self is AppKind.ANTIGRAVITY else "Claude"

    @property
    def port(self) -> int:
        return 9301 if self is AppKind.ANTIGRAVITY else 9302


@dataclass(frozen=True)
class TargetApp:
    kind: AppKind
    id: str
    name: str
    exec_path: Optional[str]
    exec_args: tuple[str, ...] = ()
    icon_name_or_path: Optional[str] = None
    port: int = 9301
    process_hints: tuple[str, ...] = ()

    @property
    def is_installed(self) -> bool:
        return self.exec_path is not None


@dataclass(frozen=True)
class FontOption:
    file: str
    label: str


FONT_OPTIONS: tuple[FontOption, ...] = (
    FontOption("Vazirmatn", "وزیرمتن"),
    FontOption("Sahel", "ساحل"),
    FontOption("Samim", "صمیم"),
    FontOption("Shabnam", "شبنم"),
    FontOption("Gandom", "گندم"),
)


def resource_root() -> Path:
    """Resolve the directory holding fonts/ and AppIcon.png."""
    env_dir = os.environ.get("AGENT_RTL_RESOURCES")
    if env_dir:
        p = Path(env_dir)
        if p.is_dir():
            return p

    here = Path(__file__).resolve().parent
    candidates = [
        here / "resources",
        here.parent / "resources",
        here.parent.parent / "Resources",
        Path.home() / ".local/share/agent-rtl/resources",
        Path("/usr/share/agent-rtl/resources"),
    ]
    for candidate in candidates:
        if (candidate / "fonts").is_dir():
            return candidate
    return here.parent.parent / "Resources"


# MARK: - Desktop Entry & Binary Discovery

_FIELD_CODES = {"%f", "%F", "%u", "%U", "%d", "%D", "%n", "%N", "%i", "%c", "%k", "%v", "%m"}


def _script_target_broken(path: str) -> bool:
    """Detect wrapper shell scripts whose hardcoded APP_PATH does not exist."""
    try:
        with open(path, "rb") as fh:
            head = fh.read(4096)
        if not head.startswith(b"#!"):
            return False
        text = head.decode("utf-8", errors="replace")
        for line in text.splitlines():
            stripped = line.strip()
            if stripped.startswith("APP_PATH="):
                val = stripped.split("=", 1)[1].strip().strip("\"'")
                if val.startswith("/") and not os.path.exists(val):
                    return True
    except OSError:
        return False
    return False


def _is_elf_binary(path: str) -> bool:
    try:
        with open(path, "rb") as fh:
            return fh.read(4) == b"\x7fELF"
    except OSError:
        return False


def _parse_desktop_exec(raw_exec: str) -> tuple[Optional[str], tuple[str, ...]]:
    try:
        tokens = shlex.split(raw_exec)
    except ValueError:
        tokens = raw_exec.split()
    if not tokens:
        return None, ()
    # Skip leading `env VAR=val` wrappers if present
    idx = 0
    if os.path.basename(tokens[0]) == "env":
        idx = 1
        while idx < len(tokens) and ("=" in tokens[idx] or tokens[idx].startswith("-")):
            idx += 1
    if idx >= len(tokens):
        return None, ()
    exe = tokens[idx]
    args = tuple(t for t in tokens[idx + 1 :] if t not in _FIELD_CODES)
    resolved = shutil.which(exe) if not os.path.isabs(exe) else (exe if os.path.isfile(exe) else None)
    if resolved and os.access(resolved, os.X_OK) and not _script_target_broken(resolved):
        return resolved, args
    return None, ()


def _desktop_search_dirs() -> list[Path]:
    return [
        Path.home() / ".local/share/applications",
        Path("/usr/local/share/applications"),
        Path("/usr/share/applications"),
        Path.home() / ".local/share/flatpak/exports/share/applications",
        Path("/var/lib/flatpak/exports/share/applications"),
    ]


def _scan_desktop_entries(patterns: tuple[str, ...]) -> list[tuple[str, tuple[str, ...], Optional[str]]]:
    matches: list[tuple[str, tuple[str, ...], Optional[str]]] = []
    seen_realpaths: set[str] = set()
    for directory in _desktop_search_dirs():
        if not directory.is_dir():
            continue
        for entry in sorted(directory.glob("*.desktop")):
            stem_lower = entry.stem.lower()
            if not any(p in stem_lower for p in patterns):
                continue
            cp = configparser.ConfigParser(interpolation=None)
            try:
                cp.read(entry, encoding="utf-8")
            except Exception:
                continue
            if not cp.has_section("Desktop Entry"):
                continue
            section = cp["Desktop Entry"]
            if section.get("NoDisplay", "").lower() == "true":
                continue
            raw_exec = section.get("Exec", "").strip()
            if not raw_exec:
                continue
            exe, args = _parse_desktop_exec(raw_exec)
            if not exe:
                continue
            real = os.path.realpath(exe)
            if real in seen_realpaths:
                continue
            seen_realpaths.add(real)
            icon = section.get("Icon", "").strip() or None
            matches.append((exe, args, icon))
    # Prefer direct ELF binaries over wrapper scripts when multiple entries match
    matches.sort(key=lambda item: 0 if _is_elf_binary(item[0]) else 1)
    return matches


def _find_icon_near_exec(exe_path: str, kind: AppKind) -> Optional[str]:
    base = Path(os.path.realpath(exe_path)).parent
    candidates = [
        base / "resources/app/resources/linux/code.png",
        base / "resources/claude_app_icon.png",
        base / "resources/ion-dist/images/claude_app_icon.png",
    ]
    if kind is AppKind.ANTIGRAVITY:
        candidates.extend(
            [
                Path.home() / ".local/share/icons/antigravity.png",
                Path.home() / ".local/share/icons/hicolor/256x256/apps/antigravity.png",
                Path("/usr/share/icons/hicolor/256x256/apps/antigravity.png"),
            ]
        )
    else:
        candidates.extend(
            [
                Path("/usr/share/icons/hicolor/256x256/apps/claude-desktop.png"),
                Path("/usr/share/icons/hicolor/128x128/apps/claude-desktop.png"),
                Path.home() / ".local/share/icons/hicolor/256x256/apps/claude-desktop.png",
            ]
        )
    for c in candidates:
        if c.is_file():
            return str(c)
    return None


def _discover_antigravity() -> TargetApp:
    desktop_matches = _scan_desktop_entries(("antigravity",))
    # Prefer native binary over wrapper scripts if both exist, or first valid match
    for exe, args, icon in desktop_matches:
        icon_resolved = icon or _find_icon_near_exec(exe, AppKind.ANTIGRAVITY)
        return TargetApp(
            kind=AppKind.ANTIGRAVITY,
            id=AppKind.ANTIGRAVITY.value,
            name=AppKind.ANTIGRAVITY.display_name,
            exec_path=exe,
            exec_args=args,
            icon_name_or_path=icon_resolved,
            port=AppKind.ANTIGRAVITY.port,
            process_hints=("antigravity",),
        )

    fallback_bins = [
        shutil.which("antigravity"),
        shutil.which("antigravity-ide"),
        "/opt/Antigravity/Antigravity-x64/antigravity",
        "/opt/antigravity/antigravity-ide",
        "/usr/share/antigravity/antigravity",
        "/usr/bin/antigravity",
        str(Path.home() / ".local/bin/antigravity"),
    ]
    for path in fallback_bins:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return TargetApp(
                kind=AppKind.ANTIGRAVITY,
                id=AppKind.ANTIGRAVITY.value,
                name=AppKind.ANTIGRAVITY.display_name,
                exec_path=path,
                icon_name_or_path=_find_icon_near_exec(path, AppKind.ANTIGRAVITY),
                port=AppKind.ANTIGRAVITY.port,
                process_hints=("antigravity",),
            )

    return TargetApp(
        kind=AppKind.ANTIGRAVITY,
        id=AppKind.ANTIGRAVITY.value,
        name=AppKind.ANTIGRAVITY.display_name,
        exec_path=None,
        port=AppKind.ANTIGRAVITY.port,
        process_hints=("antigravity",),
    )


def _discover_claude() -> TargetApp:
    desktop_matches = _scan_desktop_entries(("claude",))
    for exe, args, icon in desktop_matches:
        icon_resolved = icon or _find_icon_near_exec(exe, AppKind.CLAUDE)
        return TargetApp(
            kind=AppKind.CLAUDE,
            id=AppKind.CLAUDE.value,
            name=AppKind.CLAUDE.display_name,
            exec_path=exe,
            exec_args=args,
            icon_name_or_path=icon_resolved,
            port=AppKind.CLAUDE.port,
            process_hints=("claude-desktop", "claude"),
        )

    fallback_bins = [
        shutil.which("claude-desktop"),
        "/usr/bin/claude-desktop",
        "/usr/lib/claude-desktop/claude-desktop",
        "/opt/Claude/claude-desktop",
        "/opt/claude-desktop/claude-desktop",
    ]
    for path in fallback_bins:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return TargetApp(
                kind=AppKind.CLAUDE,
                id=AppKind.CLAUDE.value,
                name=AppKind.CLAUDE.display_name,
                exec_path=path,
                icon_name_or_path=_find_icon_near_exec(path, AppKind.CLAUDE),
                port=AppKind.CLAUDE.port,
                process_hints=("claude-desktop", "claude"),
            )

    return TargetApp(
        kind=AppKind.CLAUDE,
        id=AppKind.CLAUDE.value,
        name=AppKind.CLAUDE.display_name,
        exec_path=None,
        port=AppKind.CLAUDE.port,
        process_hints=("claude-desktop", "claude"),
    )


def discover() -> list[TargetApp]:
    return [_discover_antigravity(), _discover_claude()]


# MARK: - Process Inspection & Lifecycle

_NON_MAIN_MARKERS = (
    "--type=",
    "--import=",
    "sidecar_sdk",
    "chrome-native-host",
    "chrome-sandbox",
    "chrome_crashpad_handler",
    "language_server",
    "agent-rtl",
    "agent_rtl",
)


_PID_CACHE: dict[str, list[int]] = {}


def _pid_matches(
    pid: int,
    uid: int,
    target_real: str,
    target_name: str,
    process_hints: tuple[str, ...],
) -> bool:
    proc_path = f"/proc/{pid}"
    try:
        if os.stat(proc_path).st_uid != uid:
            return False
        with open(f"{proc_path}/cmdline", "rb") as fh:
            raw_cmd = fh.read()
        if not raw_cmd:
            return False
        parts = [p.decode("utf-8", errors="replace") for p in raw_cmd.split(b"\x00") if p]
        if not parts:
            return False
        joined = " ".join(parts)
        if any(marker in joined for marker in _NON_MAIN_MARKERS):
            return False

        cmd0 = parts[0]
        cmd0_base = os.path.basename(cmd0).lower()
        if target_name and cmd0_base == target_name:
            return True

        exe_link = ""
        try:
            exe_link = os.path.realpath(f"{proc_path}/exe")
        except OSError:
            pass

        if target_real and exe_link == target_real:
            return True
        if exe_link and os.path.basename(exe_link).lower() in process_hints:
            return True
        if target_real and os.path.exists(cmd0) and os.path.realpath(cmd0) == target_real:
            return True
    except (OSError, PermissionError):
        return False
    return False


def running_pids(app: TargetApp) -> list[int]:
    """Return PIDs of main Electron processes belonging to `app`."""
    if not app.is_installed:
        return []
    uid = os.getuid()
    target_real = os.path.realpath(app.exec_path) if app.exec_path else ""
    target_name = os.path.basename(target_real).lower() if target_real else ""
    my_pid = os.getpid()

    pids: list[int] = []
    try:
        with os.scandir("/proc") as entries:
            for entry in entries:
                name = entry.name
                if not name.isdigit():
                    continue
                pid = int(name)
                if pid == my_pid:
                    continue
                if _pid_matches(pid, uid, target_real, target_name, app.process_hints):
                    pids.append(pid)
    except OSError:
        pass
    _PID_CACHE[app.id] = pids
    return pids


def is_running(app: TargetApp) -> bool:
    if not app.is_installed:
        return False
    cached = _PID_CACHE.get(app.id)
    if cached:
        uid = os.getuid()
        target_real = os.path.realpath(app.exec_path) if app.exec_path else ""
        target_name = os.path.basename(target_real).lower() if target_real else ""
        alive = [
            pid for pid in cached
            if _pid_matches(pid, uid, target_real, target_name, app.process_hints)
        ]
        if alive:
            _PID_CACHE[app.id] = alive
            return True
    return bool(running_pids(app))


def launch(app: TargetApp) -> Optional[str]:
    """Launch app with remote debugging port. Returns an error note if it immediately refuses."""
    if not app.exec_path:
        return "اپ نصب نیست"
    cmd = [app.exec_path, *app.exec_args, f"--remote-debugging-port={app.port}"]
    env = os.environ.copy()
    env.pop("AGENT_RTL_RESOURCES", None)
    err_file = tempfile.TemporaryFile(mode="w+b")
    try:
        proc = subprocess.Popen(
            cmd,
            env=env,
            cwd=str(Path.home()),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=err_file,
            start_new_session=True,
        )
        try:
            proc.wait(timeout=1.2)
            err_file.seek(0)
            err_text = err_file.read(4096).decode("utf-8", errors="replace").strip()
            if "refusing to start" in err_text.lower() or "debugging" in err_text.lower():
                return "دیباگ توسط برنامه مسدود است"
            if proc.returncode not in (0, None):
                return "اجرا با خطا متوقف شد"
        except subprocess.TimeoutExpired:
            pass
    finally:
        err_file.close()
    return None


def restart(app: TargetApp) -> tuple[bool, Optional[str]]:
    """Gracefully terminate main process(es) so Electron saves state, then relaunch with debug port."""
    if not app.is_installed:
        return False, "اپ نصب نیست"

    pids = running_pids(app)
    if pids:
        for pid in pids:
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass
        # Antigravity waits up to ~5s for language_server before exiting; allow up to 16s.
        for _ in range(80):
            if not is_running(app):
                break
            time.sleep(0.2)
        if is_running(app):
            return False, "برنامه بسته نشد"

    err = launch(app)
    if err:
        return False, err

    for _ in range(50):
        if targets(app.port):
            return True, None
        time.sleep(0.3)
    return False, "پورت دیباگ بالا نیامد"


# MARK: - Chrome DevTools Protocol (Pure Python stdlib)


@dataclass(frozen=True)
class Target:
    ws: str


def targets(port: int) -> list[Target]:
    conn: Optional[http.client.HTTPConnection] = None
    try:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1.5)
        conn.request("GET", "/json/list", headers={"Connection": "close"})
        resp = conn.getresponse()
        if resp.status != 200:
            return []
        data = json.loads(resp.read().decode("utf-8"))
    except Exception:
        return []
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass

    if not isinstance(data, list):
        return []

    allowed_types = {"page", "webview", "iframe"}
    out: list[Target] = []
    for item in data:
        if not isinstance(item, dict):
            continue
        t = item.get("type")
        ws = item.get("webSocketDebuggerUrl")
        page_url = item.get("url")
        if (
            t in allowed_types
            and isinstance(ws, str)
            and ws
            and isinstance(page_url, str)
            and not page_url.startswith("devtools://")
            and page_url != "about:blank"
        ):
            out.append(Target(ws=ws))
    return out


def _xor_mask(data: bytes, mask_key: bytes) -> bytes:
    """C-speed WebSocket XOR masking using pure Python stdlib big-int operations."""
    length = len(data)
    if not length:
        return b""
    repeated = (mask_key * ((length + 3) // 4))[:length]
    return (int.from_bytes(data, "big") ^ int.from_bytes(repeated, "big")).to_bytes(length, "big")


class CDPClient:
    """Minimal synchronous RFC 6455 WebSocket client for single-request Runtime.evaluate."""

    def __init__(self, ws_url: str, timeout: float = 3.0) -> None:
        parsed = urlparse(ws_url)
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path += "?" + parsed.query

        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(timeout)
        try:
            self._sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        except OSError:
            pass
        self._next_id = 1
        self._buf = bytearray()
        self._handshake(host, port, path)

    def _handshake(self, host: str, port: int, path: str) -> None:
        key = base64.b64encode(os.urandom(16)).decode("ascii")
        req = (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            "\r\n"
        )
        self._sock.sendall(req.encode("ascii"))

        while b"\r\n\r\n" not in self._buf:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise ConnectionError("WebSocket handshake closed unexpectedly")
            self._buf.extend(chunk)

        header_end = self._buf.index(b"\r\n\r\n") + 4
        headers_raw = bytes(self._buf[:header_end]).decode("latin-1")
        del self._buf[:header_end]

        status_line = headers_raw.split("\r\n", 1)[0]
        if " 101 " not in status_line:
            raise ConnectionError(f"WebSocket handshake failed: {status_line}")

        expected_accept = base64.b64encode(
            hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
        ).decode("ascii")
        if expected_accept not in headers_raw:
            accept_ok = False
            for line in headers_raw.split("\r\n")[1:]:
                if line.lower().startswith("sec-websocket-accept:") and expected_accept in line:
                    accept_ok = True
                    break
            if not accept_ok:
                raise ConnectionError("Invalid Sec-WebSocket-Accept header")

    def _recv_exact(self, n: int) -> bytes:
        while len(self._buf) < n:
            chunk = self._sock.recv(max(4096, n - len(self._buf)))
            if not chunk:
                raise ConnectionError("WebSocket connection closed")
            self._buf.extend(chunk)
        out = bytes(self._buf[:n])
        del self._buf[:n]
        return out

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        mask_key = os.urandom(4)
        length = len(payload)
        header = bytearray([0x80 | opcode])
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask_key)

        masked = _xor_mask(payload, mask_key)
        self._sock.sendall(bytes(header) + masked)

    def _recv_message(self) -> Optional[str]:
        fragments: list[bytes] = []
        message_opcode: Optional[int] = None

        while True:
            b1, b2 = self._recv_exact(2)
            fin = (b1 & 0x80) != 0
            opcode = b1 & 0x0F
            masked = (b2 & 0x80) != 0
            length = b2 & 0x7F

            if length == 126:
                (length,) = struct.unpack("!H", self._recv_exact(2))
            elif length == 127:
                (length,) = struct.unpack("!Q", self._recv_exact(8))

            mask_key = self._recv_exact(4) if masked else b""
            payload = self._recv_exact(length)
            if masked:
                payload = _xor_mask(payload, mask_key)

            if opcode == 0x8:  # Close
                return None
            if opcode == 0x9:  # Ping -> Pong
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # Pong
                continue

            if opcode != 0x0:
                message_opcode = opcode
            fragments.append(payload)

            if fin:
                full = b"".join(fragments)
                if message_opcode == 0x1:
                    return full.decode("utf-8", errors="replace")
                return ""

    def evaluate(self, expression: str) -> int:
        req_id = self._next_id
        self._next_id += 1
        body = {
            "id": req_id,
            "method": "Runtime.evaluate",
            "params": {"expression": expression, "returnByValue": True},
        }
        payload = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self._send_frame(0x1, payload)

        while True:
            text = self._recv_message()
            if text is None:
                raise ConnectionError("DevTools closed WebSocket")
            if not text:
                continue
            obj = json.loads(text)
            if obj.get("id") != req_id:
                continue
            if "error" in obj and isinstance(obj["error"], dict):
                raise RuntimeError(obj["error"].get("message", "DevTools error"))
            result = obj.get("result") or {}
            inner = result.get("result") or {}
            val = inner.get("value")
            return int(val) if isinstance(val, (int, float)) else 0

    def close(self) -> None:
        try:
            self._send_frame(0x8, b"")
        except Exception:
            pass
        try:
            self._sock.close()
        except Exception:
            pass


def inject(ws_url: str, source: str) -> int:
    client = CDPClient(ws_url, timeout=3.0)
    try:
        return client.evaluate(source)
    finally:
        client.close()


def probe(ws_url: str, cfg_hash: str) -> int:
    """Ultra-lightweight (~70 byte) health probe for an already-injected target."""
    expr = f"(function(){{var a=window.__agentRtl;return a&&a.h==={json.dumps(cfg_hash)}?a.count():-1;}})()"
    client = CDPClient(ws_url, timeout=2.0)
    try:
        return client.evaluate(expr)
    finally:
        client.close()


# MARK: - CSS & Script Generation

_FONT_FACE_CACHE: dict[str, str] = {}


def prune_font_cache(keep_fonts: set[str]) -> None:
    stale = [k for k in _FONT_FACE_CACHE if k not in keep_fonts]
    for k in stale:
        _FONT_FACE_CACHE.pop(k, None)


def config_hash(app: AppKind, font: str, size: float, rtl: bool) -> str:
    return f"{app.value}:{font}:{int(size)}:{1 if rtl else 0}"


def font_face(name: str) -> str:
    if not name:
        return ""
    if name in _FONT_FACE_CACHE:
        return _FONT_FACE_CACHE[name]
    font_path = resource_root() / "fonts" / f"{name}.woff2"
    if not font_path.is_file():
        return ""
    encoded = base64.b64encode(font_path.read_bytes()).decode("ascii")
    face = (
        f'@font-face {{ font-family: "AgentRTL {name}"; font-weight: 100 900; '
        f'font-display: swap; src: url(data:font/woff2;base64,{encoded}) format("woff2"); }}\n\n'
    )
    _FONT_FACE_CACHE[name] = face
    return face


def build_css(app: AppKind, font: str, size: float, rtl: bool) -> str:
    css = font_face(font)

    # Keep code blocks, inline code, and embedded code editors LTR and isolated.
    css += """pre, code, kbd, samp, .monaco-editor, .cm-editor, .xterm {
  direction: ltr !important;
  unicode-bidi: isolate !important;
  text-align: left !important;
}
pre *, .monaco-editor *, .cm-editor *, .xterm * {
  direction: ltr !important;
}

"""

    if rtl:
        css += """[data-agent-rtl="rtl"] {
  direction: rtl !important;
  text-align: right !important;
  unicode-bidi: isolate !important;
}
[data-agent-rtl="ltr"] {
  direction: ltr !important;
  text-align: left !important;
  unicode-bidi: isolate !important;
}
[data-agent-rtl="rtl"] a,
[data-agent-rtl="rtl"] strong,
[data-agent-rtl="rtl"] b {
  unicode-bidi: isolate !important;
}
[data-agent-rtl-chip="ltr"] {
  direction: ltr !important;
  unicode-bidi: isolate !important;
}

/* Editable inputs: use unicode-bidi: normal to avoid Chromium caret bugs */
[contenteditable="true"][data-agent-rtl="rtl"],
[contenteditable="true"] [data-agent-rtl="rtl"],
textarea[data-agent-rtl="rtl"],
input[data-agent-rtl="rtl"] {
  direction: rtl !important;
  text-align: right !important;
  unicode-bidi: normal !important;
}
[contenteditable="true"][data-agent-rtl="ltr"],
[contenteditable="true"] [data-agent-rtl="ltr"],
textarea[data-agent-rtl="ltr"],
input[data-agent-rtl="ltr"] {
  direction: ltr !important;
  text-align: left !important;
  unicode-bidi: normal !important;
}

/* RTL lists & blockquotes */
ul[data-agent-rtl="rtl"], ol[data-agent-rtl="rtl"],
ul:has(> li[data-agent-rtl="rtl"]), ol:has(> li[data-agent-rtl="rtl"]) {
  direction: rtl !important;
  text-align: right !important;
  padding-left: 0 !important;
  padding-right: 1.5em !important;
  padding-inline-start: 1.5em !important;
  padding-inline-end: 0 !important;
}
blockquote[data-agent-rtl="rtl"] {
  border-left: none !important;
  border-right: 3px solid currentColor !important;
  padding-left: 0 !important;
  padding-right: 1em !important;
}

/* Sidebar & navigation items */
nav [data-agent-rtl="rtl"],
aside [data-agent-rtl="rtl"],
[role="navigation"] [data-agent-rtl="rtl"],
[role="tree"] [data-agent-rtl="rtl"],
[role="listbox"] [data-agent-rtl="rtl"],
[class*="sidebar" i] [data-agent-rtl="rtl"],
[class*="Sidebar"] [data-agent-rtl="rtl"] {
  direction: rtl !important;
  text-align: right !important;
}
nav span[data-agent-rtl="rtl"],
aside span[data-agent-rtl="rtl"],
[role="navigation"] span[data-agent-rtl="rtl"],
[class*="sidebar" i] span[data-agent-rtl="rtl"],
[class*="Sidebar"] span[data-agent-rtl="rtl"] {
  display: block !important;
  flex: 1 1 auto !important;
  min-width: 0 !important;
  width: 100% !important;
  text-align: right !important;
}

"""
        if app is AppKind.ANTIGRAVITY:
            css += """a:has(> span[data-agent-rtl="rtl"]),
button:has(> span[data-agent-rtl="rtl"]) {
  text-align: right !important;
}

"""
        else:
            css += """nav a[data-agent-rtl="rtl"],
nav li a:has([data-agent-rtl="rtl"]) {
  text-align: right !important;
}

"""

    if font:
        family = f'"AgentRTL {font}", system-ui, sans-serif'
        css += f"""[data-agent-rtl="rtl"]:not(pre, pre *, code, code *, kbd, samp),
p[data-agent-rtl]:not(pre, pre *, code, code *),
li[data-agent-rtl]:not(pre, pre *, code, code *),
h1[data-agent-rtl], h2[data-agent-rtl], h3[data-agent-rtl],
h4[data-agent-rtl], h5[data-agent-rtl], h6[data-agent-rtl],
blockquote[data-agent-rtl], td[data-agent-rtl], th[data-agent-rtl],
textarea[data-agent-rtl], [contenteditable="true"] [data-agent-rtl] {{
  font-family: {family} !important;
}}
p[data-agent-rtl]:not(nav *, aside *),
li[data-agent-rtl]:not(nav *, aside *),
blockquote[data-agent-rtl],
td[data-agent-rtl],
textarea[data-agent-rtl],
[contenteditable="true"] [data-agent-rtl] {{
  font-size: {int(size)}px !important;
}}

"""

    return css


INJECTOR_SCRIPT = r"""(function (options) {
  if (window.__agentRtl && typeof window.__agentRtl.update === 'function') {
    return window.__agentRtl.update(options);
  }

  var css = options.css;
  var currentHash = options.hash || '';
  var currentRtl = !!options.rtl;

  var PROSE_SEL = 'p,li,h1,h2,h3,h4,h5,h6,blockquote,td,th,dd,dt,figcaption,summary,textarea,input[type="text"],input[type="search"],[contenteditable="true"]';
  var LEAF_SEL = 'span,a,button,div,label';
  var SKIP_ANCESTOR = 'pre,code,kbd,samp,.monaco-editor,.cm-editor,.xterm,svg,script,style,noscript';
  var BLOCK_CHILD_SEL = 'p,div,ul,ol,li,h1,h2,h3,h4,h5,h6,blockquote,pre,table,section,article,nav,aside,header,footer,main,form';

  var SKIP_TAGS = {
    PRE: 1, CODE: 1, KBD: 1, SAMP: 1, SVG: 1, SCRIPT: 1, STYLE: 1, NOSCRIPT: 1
  };

  var RTL_RE = /[\u0590-\u08FF\uFB1D-\uFDFF\uFE70-\uFEFF]/;
  var LTR_RE = /[A-Za-z\u00C0-\u02AF\u0370-\u058F]/;
  var TOKEN_STRIP_RE = /\b(?:https?:\/\/\S+|[A-Za-z0-9_.-]+\/[A-Za-z0-9_./-]+|[A-Za-z0-9_-]+\.[A-Za-z0-9]{1,8}|[a-z]+[A-Z][A-Za-z0-9]*|[A-Z]{2,}[A-Z0-9_=-]*|[A-Za-z0-9]+_[A-Za-z0-9_]+)\b/g;

  var trackedRoots = [];
  var pendingAdded = new Set();
  var pendingText = new Set();
  var flushTimer = 0;

  function trackRoot(root) {
    if (!root) return;
    for (var i = 0; i < trackedRoots.length; i++) {
      if (trackedRoots[i] === root) return;
    }
    trackedRoots.push(root);
  }

  function ensureStyle(root) {
    if (!root) return;
    var container = root.nodeType === 9 ? root.documentElement : root;
    if (!container) return;
    var style = root.getElementById ? root.getElementById('agent-rtl') : container.querySelector('#agent-rtl');
    if (!style) {
      style = (root.ownerDocument || document).createElement('style');
      style.id = 'agent-rtl';
      container.appendChild(style);
    }
    if (style.textContent !== css) style.textContent = css;
  }

  function dirOf(text) {
    if (!text) return null;
    if (!RTL_RE.test(text)) {
      return LTR_RE.test(text) ? 'ltr' : null;
    }
    var prose = text.replace(TOKEN_STRIP_RE, ' ');
    var rtlCount = 0;
    var ltrCount = 0;
    var firstStrong = null;
    for (var i = 0; i < prose.length; i++) {
      var ch = prose[i];
      if (RTL_RE.test(ch)) {
        rtlCount++;
        if (!firstStrong) firstStrong = 'rtl';
      } else if (LTR_RE.test(ch)) {
        ltrCount++;
        if (!firstStrong) firstStrong = 'ltr';
      }
    }
    if (rtlCount === 0) return LTR_RE.test(text) ? 'ltr' : null;
    if (ltrCount === 0) return 'rtl';
    if (firstStrong === 'rtl') return 'rtl';
    return rtlCount >= ltrCount * 0.3 ? 'rtl' : 'ltr';
  }

  function isSkippedChild(child) {
    if (SKIP_TAGS[child.tagName]) return true;
    var cls = child.className;
    if (typeof cls === 'string' && cls.length > 0) {
      if (cls.indexOf('monaco-editor') !== -1 || cls.indexOf('cm-editor') !== -1 || cls.indexOf('xterm') !== -1) {
        return true;
      }
    }
    return false;
  }

  function extractText(el) {
    var tag = el.tagName;
    if (tag === 'TEXTAREA' || tag === 'INPUT') {
      return el.value || '';
    }
    var out = '';
    var isListItem = tag === 'LI';
    function walk(node) {
      var children = node.childNodes;
      for (var i = 0; i < children.length; i++) {
        var child = children[i];
        var nt = child.nodeType;
        if (nt === 3) {
          out += child.textContent;
        } else if (nt === 1) {
          if (isSkippedChild(child)) continue;
          if (isListItem && (child.tagName === 'UL' || child.tagName === 'OL')) continue;
          walk(child);
        }
      }
    }
    walk(el);
    return out;
  }

  function setAttr(el, dir) {
    if (!dir) {
      if (el.hasAttribute('data-agent-rtl')) el.removeAttribute('data-agent-rtl');
      return;
    }
    if (el.getAttribute('data-agent-rtl') !== dir) {
      el.setAttribute('data-agent-rtl', dir);
    }
  }

  function labelProse(el) {
    if (!el || el.nodeType !== 1) return;
    if (el.closest && el.closest(SKIP_ANCESTOR)) return;

    if (el.getAttribute && el.getAttribute('contenteditable') === 'true') {
      var blocks = el.querySelectorAll('p, div, li');
      if (blocks.length > 0) {
        setAttr(el, null);
        for (var b = 0; b < blocks.length; b++) {
          var blk = blocks[b];
          if (!blk.querySelector('p, div, li')) {
            setAttr(blk, dirOf(extractText(blk)));
          }
        }
        return;
      }
    }

    if (el.closest && el.closest('[contenteditable="true"]') && el.getAttribute('contenteditable') !== 'true') {
      if (el.querySelector && el.querySelector('p, div, li')) return;
    }

    var dir = dirOf(extractText(el));
    setAttr(el, dir);
    if (dir === 'rtl' && el.querySelectorAll) {
      var chips = el.querySelectorAll('a, span');
      for (var c = 0; c < chips.length; c++) {
        var ch = chips[c];
        if (ch.tagName === 'SPAN' && !ch.querySelector('svg')) continue;
        var ct = ch.textContent || '';
        if (!RTL_RE.test(ct) && LTR_RE.test(ct)) {
          if (ch.getAttribute('data-agent-rtl-chip') !== 'ltr') {
            ch.setAttribute('data-agent-rtl-chip', 'ltr');
          }
        }
      }
    }
  }

  function labelLeafRTL(el) {
    if (!el || el.nodeType !== 1) return;
    if (el.closest && el.closest(SKIP_ANCESTOR)) return;
    if (el.getAttribute && el.getAttribute('contenteditable') === 'true') return;
    if (el.closest && el.closest(PROSE_SEL)) {
      if (el.hasAttribute('data-agent-rtl')) el.removeAttribute('data-agent-rtl');
      return;
    }
    if (el.querySelector && el.querySelector(BLOCK_CHILD_SEL)) return;

    var txt = extractText(el);
    if (!RTL_RE.test(txt)) {
      if (el.getAttribute('data-agent-rtl') === 'rtl') el.removeAttribute('data-agent-rtl');
      return;
    }
    if (dirOf(txt) === 'rtl') {
      setAttr(el, 'rtl');
    }
  }

  function markRoot(root, scanShadowAll) {
    if (!root) return;
    if (root.nodeType === 9 || root.nodeType === 11) {
      trackRoot(root);
      ensureStyle(root);
    }
    var scope = root.nodeType === 9 ? root.documentElement : root;
    if (!scope || !scope.querySelectorAll) return;

    if (scope.nodeType === 1) {
      if (SKIP_TAGS[scope.tagName]) return;
      if (scope.closest && scope.closest(SKIP_ANCESTOR)) return;
      if (scope.shadowRoot) {
        markRoot(scope.shadowRoot, true);
        observeRoot(scope.shadowRoot);
      }
      if (scope.matches && scope.matches(PROSE_SEL)) {
        labelProse(scope);
      } else if (scope.matches && scope.matches(LEAF_SEL)) {
        labelLeafRTL(scope);
      }
    }

    if (scope.childElementCount > 0 || root.nodeType === 9 || root.nodeType === 11) {
      var prose = scope.querySelectorAll(PROSE_SEL);
      for (var i = 0; i < prose.length; i++) labelProse(prose[i]);

      var leaves = scope.querySelectorAll(LEAF_SEL);
      for (var j = 0; j < leaves.length; j++) labelLeafRTL(leaves[j]);

      if (scanShadowAll) {
        var all = scope.querySelectorAll('*');
        for (var k = 0; k < all.length; k++) {
          if (all[k].shadowRoot) {
            markRoot(all[k].shadowRoot, true);
            observeRoot(all[k].shadowRoot);
          }
        }
      }

      var iframes = scope.querySelectorAll('iframe');
      for (var f = 0; f < iframes.length; f++) {
        try {
          var idoc = iframes[f].contentDocument;
          if (idoc && idoc.documentElement) {
            markRoot(idoc, true);
            observeRoot(idoc);
          }
        } catch (e) {}
      }
    }
  }

  function handleTextChange(node) {
    if (!node) return;
    var el = node.nodeType === 3 ? node.parentElement : node;
    if (!el || el.nodeType !== 1 || !el.isConnected) return;
    if (el.closest && el.closest(SKIP_ANCESTOR)) return;
    var editable = el.closest && el.closest('[contenteditable="true"]');
    if (editable) {
      var block = el.closest('p, div, li');
      if (block && editable.contains(block) && block !== editable && !block.querySelector('p, div, li')) {
        setAttr(block, dirOf(extractText(block)));
      } else {
        labelProse(editable);
      }
      return;
    }
    var target = el.closest && el.closest(PROSE_SEL);
    if (target) {
      labelProse(target);
    } else if (el.matches && el.matches(LEAF_SEL)) {
      labelLeafRTL(el);
    }
  }

  function flushMutations() {
    flushTimer = 0;
    ensureStyle(document);
    observeRoot(document);
    if (pendingAdded.size > 0) {
      pendingAdded.forEach(function (el) {
        if (!el.isConnected) return;
        markRoot(el, true);
        if (el.parentElement && el.parentElement.closest) {
          var parentProse = el.parentElement.closest(PROSE_SEL);
          if (parentProse && parentProse !== el) {
            labelProse(parentProse);
          }
        }
      });
      pendingAdded.clear();
    }
    if (pendingText.size > 0) {
      pendingText.forEach(function (node) {
        handleTextChange(node);
      });
      pendingText.clear();
    }
  }

  function scheduleFlush() {
    if (flushTimer) return;
    flushTimer = setTimeout(flushMutations, 40);
  }

  function observeRoot(root) {
    if (!root) return;
    var target = root.nodeType === 9 ? root.documentElement : root;
    if (!target || target.__agentRtlObserved) return;
    target.__agentRtlObserved = true;
    trackRoot(root);

    var obs = new MutationObserver(function (records) {
      var queued = false;
      for (var i = 0; i < records.length; i++) {
        var rec = records[i];
        if (rec.type === 'characterData') {
          pendingText.add(rec.target);
          queued = true;
        } else {
          if (rec.addedNodes && rec.addedNodes.length) {
            for (var j = 0; j < rec.addedNodes.length; j++) {
              var added = rec.addedNodes[j];
              if (added.nodeType === 1) {
                if (!SKIP_TAGS[added.tagName]) {
                  pendingAdded.add(added);
                  queued = true;
                }
              } else if (added.nodeType === 3) {
                pendingText.add(added);
                queued = true;
              }
            }
          }
          if (rec.removedNodes && rec.removedNodes.length) {
            if (rec.target && rec.target.nodeType === 1) {
              pendingText.add(rec.target);
              queued = true;
            }
          }
        }
      }
      if (queued) scheduleFlush();
    });
    obs.observe(target, { childList: true, subtree: true, characterData: true });

    if (!root.__agentRtlInputHooked) {
      root.__agentRtlInputHooked = true;
      root.addEventListener('input', function (ev) {
        var t = ev.target;
        if (!t || t.nodeType !== 1) return;
        if (t.tagName === 'TEXTAREA' || t.tagName === 'INPUT') {
          labelProse(t);
          return;
        }
        var doc = t.ownerDocument || document;
        var sel = doc.getSelection && doc.getSelection();
        if (sel && sel.anchorNode) {
          handleTextChange(sel.anchorNode);
        } else {
          labelProse(t);
        }
      }, true);
    }
  }

  function countMarked() {
    var total = 0;
    var alive = [];
    for (var i = 0; i < trackedRoots.length; i++) {
      var r = trackedRoots[i];
      try {
        var connected = r.nodeType === 9 ? !!r.documentElement : r.isConnected;
        if (!connected) continue;
        alive.push(r);
        var scope = r.nodeType === 9 ? r.documentElement : r;
        if (scope && scope.querySelectorAll) {
          total += scope.querySelectorAll('[data-agent-rtl]').length;
        }
      } catch (e) {}
    }
    trackedRoots = alive;
    return total;
  }

  function scan() {
    ensureStyle(document);
    observeRoot(document);
    markRoot(document, true);
    return countMarked();
  }

  var navTimers = [];
  function scheduleNavRescan() {
    for (var i = 0; i < navTimers.length; i++) {
      clearTimeout(navTimers[i]);
    }
    navTimers = [];
    var delays = [60, 250, 800, 1800, 3500];
    for (var d = 0; d < delays.length; d++) {
      navTimers.push(setTimeout(function () {
        try {
          ensureStyle(document);
          observeRoot(document);
          markRoot(document, true);
        } catch (e) {}
      }, delays[d]));
    }
  }

  function installNavHooks() {
    if (window.__agentRtlNavHooked) return;
    window.__agentRtlNavHooked = true;
    try {
      if (window.history) {
        var origPush = history.pushState;
        if (typeof origPush === 'function') {
          history.pushState = function () {
            var ret = origPush.apply(this, arguments);
            scheduleNavRescan();
            return ret;
          };
        }
        var origReplace = history.replaceState;
        if (typeof origReplace === 'function') {
          history.replaceState = function () {
            var ret = origReplace.apply(this, arguments);
            scheduleNavRescan();
            return ret;
          };
        }
      }
      window.addEventListener('popstate', scheduleNavRescan, true);
      window.addEventListener('hashchange', scheduleNavRescan, true);
      window.addEventListener('DOMContentLoaded', function () {
        try { scan(); } catch (e) {}
        scheduleNavRescan();
      }, true);
      window.addEventListener('load', function () {
        try { scan(); } catch (e) {}
        scheduleNavRescan();
      }, true);
      document.addEventListener('visibilitychange', function () {
        if (document.visibilityState === 'visible') {
          try {
            ensureStyle(document);
            observeRoot(document);
            markRoot(document, false);
          } catch (e) {}
        }
      }, true);
    } catch (e) {}
  }

  function update(newOptions) {
    var nextHash = newOptions.hash || '';
    var nextRtl = !!newOptions.rtl;
    css = newOptions.css;
    currentHash = nextHash;
    window.__agentRtl.h = nextHash;

    for (var i = 0; i < trackedRoots.length; i++) {
      try {
        ensureStyle(trackedRoots[i]);
      } catch (e) {}
    }

    currentRtl = nextRtl;
    installNavHooks();
    return scan();
  }

  window.__agentRtl = {
    h: currentHash,
    update: update,
    count: countMarked,
    scan: scan
  };

  installNavHooks();
  markRoot(document, true);
  observeRoot(document);
  scheduleNavRescan();
  return countMarked();
})"""


def build_source(app: AppKind, font: str, size: float, rtl: bool) -> str:
    css_text = build_css(app, font, size, rtl)
    options = json.dumps(
        {
            "app": app.value,
            "rtl": rtl,
            "hash": config_hash(app, font, size, rtl),
            "css": css_text,
        },
        ensure_ascii=False,
    )
    return f"({INJECTOR_SCRIPT})({options})"
