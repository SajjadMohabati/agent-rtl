from __future__ import annotations

from dataclasses import dataclass
from enum import Enum
import json
import os
import shutil
import subprocess
import urllib.error
import urllib.request
from typing import Optional

from . import __version__


REPO = "SajjadMohabati/agent-rtl"


@dataclass(frozen=True)
class ReleaseInfo:
    version: str
    download_url: str
    release_page_url: str
    notes: str = ""


class UpdateState(str, Enum):
    IDLE = "idle"
    CHECKING = "checking"
    UP_TO_DATE = "upToDate"
    AVAILABLE = "available"
    FAILED = "failed"


def is_newer(remote: str, local: str) -> bool:
    def parse(v: str) -> list[int]:
        out: list[int] = []
        for part in v.lstrip("vV ").split("."):
            digits = "".join(ch for ch in part if ch.isdigit())
            out.append(int(digits) if digits else 0)
        return out

    r = parse(remote)
    l = parse(local)
    length = max(len(r), len(l))
    for i in range(length):
        rv = r[i] if i < len(r) else 0
        lv = l[i] if i < len(l) else 0
        if rv != lv:
            return rv > lv
    return False


def _perform(request: urllib.request.Request) -> tuple[bytes, int, str]:
    try:
        with urllib.request.urlopen(request, timeout=15.0) as resp:
            return resp.read(), getattr(resp, "status", 200), resp.geturl()
    except urllib.error.HTTPError as err:
        return b"", err.code, err.geturl() or request.full_url
    except Exception:
        # Retry bypassing system proxy settings if direct connection works
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        try:
            with opener.open(request, timeout=15.0) as resp:
                return resp.read(), getattr(resp, "status", 200), resp.geturl()
        except urllib.error.HTTPError as err:
            return b"", err.code, err.geturl() or request.full_url


def fetch_latest_release_from_web(current_version: str = __version__) -> Optional[ReleaseInfo]:
    url = f"https://github.com/{REPO}/releases/latest"
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": f"AgentRTL/{current_version}",
            "Cache-Control": "no-cache",
        },
    )
    _, status, final_url = _perform(req)
    if status == 404:
        return None
    if not (200 <= status <= 299):
        raise RuntimeError(f"HTTP {status}")
    marker = "/releases/tag/"
    if marker not in final_url:
        return None
    tag = final_url.split(marker, 1)[1].strip("/")
    clean_version = tag.lstrip("vV /")
    if not clean_version:
        return None
    return ReleaseInfo(
        version=clean_version,
        download_url=final_url,
        release_page_url=final_url,
        notes="",
    )


def fetch_latest_release(current_version: str = __version__) -> Optional[ReleaseInfo]:
    url = f"https://api.github.com/repos/{REPO}/releases/latest"
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": f"AgentRTL/{current_version}",
            "Cache-Control": "no-cache",
        },
    )
    data, status, _ = _perform(req)
    if status == 404:
        return None
    if status in (403, 429):
        return fetch_latest_release_from_web(current_version)
    if not (200 <= status <= 299):
        raise RuntimeError(f"HTTP {status}")

    payload = json.loads(data.decode("utf-8"))
    tag = payload.get("tag_name")
    html_url = payload.get("html_url")
    if not isinstance(tag, str) or not isinstance(html_url, str):
        return None

    clean_version = tag.lstrip("vV ")
    download_url = html_url
    assets = payload.get("assets")
    if isinstance(assets, list):
        if os.environ.get("APPIMAGE"):
            preferred_exts = (".appimage", ".deb", ".rpm", ".tar.gz")
        elif shutil.which("rpm") and not shutil.which("dpkg"):
            preferred_exts = (".rpm", ".appimage", ".deb", ".tar.gz")
        else:
            preferred_exts = (".deb", ".appimage", ".rpm", ".tar.gz")
        for ext in preferred_exts:
            found = next(
                (
                    a.get("browser_download_url")
                    for a in assets
                    if isinstance(a, dict)
                    and isinstance(a.get("name"), str)
                    and a["name"].lower().endswith(ext)
                    and isinstance(a.get("browser_download_url"), str)
                ),
                None,
            )
            if found:
                download_url = found
                break

    notes = (payload.get("body") or "").strip()
    return ReleaseInfo(
        version=clean_version,
        download_url=download_url,
        release_page_url=html_url,
        notes=notes,
    )


def open_url(url: str) -> None:
    subprocess.Popen(
        ["xdg-open", url],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    )
