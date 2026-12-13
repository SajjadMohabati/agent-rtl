from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import json
import os
from pathlib import Path
import sys
import tempfile
import threading
import time
from typing import Callable, Optional

from PyQt6.QtCore import (
    QEasingCurve,
    QObject,
    QPoint,
    QPropertyAnimation,
    QRectF,
    QSize,
    Qt,
    QTimer,
    pyqtProperty,
    pyqtSignal,
)
from PyQt6.QtGui import (
    QAction,
    QColor,
    QFont,
    QFontDatabase,
    QIcon,
    QPainter,
    QPainterPath,
    QPen,
    QPixmap,
)
from PyQt6.QtNetwork import QLocalServer, QLocalSocket
from PyQt6.QtWidgets import (
    QApplication,
    QComboBox,
    QDialog,
    QFrame,
    QGraphicsDropShadowEffect,
    QHBoxLayout,
    QLabel,
    QMenu,
    QPushButton,
    QSlider,
    QSystemTrayIcon,
    QVBoxLayout,
    QWidget,
)

from . import __version__
from . import engine
from .engine import AppKind, FONT_OPTIONS, TargetApp
from . import updater
from .updater import ReleaseInfo, UpdateState


# MARK: - Theme Palette

@dataclass(frozen=True)
class Theme:
    dark: bool
    window_bg: str
    window_border: str
    card_bg: str
    card_border: str
    card_hover: str
    divider: str
    text_primary: str
    text_secondary: str
    text_tertiary: str
    # Real QColor values for QPainter (never CSS rgba strings!)
    q_text_primary: QColor
    q_text_secondary: QColor
    q_switch_on_bg: QColor
    q_switch_off_bg: QColor
    q_switch_knob_on: QColor
    q_switch_knob_off: QColor
    q_green: QColor
    q_green_bg: QColor
    q_orange: QColor
    q_circle_bg: QColor
    circle_btn_bg: str
    green: str
    green_bg: str
    orange: str
    orange_bg: str
    blue: str
    blue_bg: str
    blue_border: str
    badge_bg: str
    slider_groove: str
    slider_fill: str
    slider_handle: str


def current_theme(app: Optional[QApplication] = None) -> Theme:
    qapp = app or QApplication.instance()
    dark = True
    if qapp is not None:
        hints = qapp.styleHints()
        if hasattr(hints, "colorScheme"):
            scheme = hints.colorScheme()
            if scheme == Qt.ColorScheme.Light:
                dark = False
            elif scheme == Qt.ColorScheme.Dark:
                dark = True
            else:
                dark = qapp.palette().window().color().lightness() < 128
        else:
            dark = qapp.palette().window().color().lightness() < 128

    if dark:
        return Theme(
            dark=True,
            window_bg="#1C1C1F",
            window_border="rgba(255, 255, 255, 0.12)",
            card_bg="rgba(255, 255, 255, 0.048)",
            card_border="rgba(255, 255, 255, 0.085)",
            card_hover="rgba(255, 255, 255, 0.095)",
            divider="rgba(255, 255, 255, 0.08)",
            text_primary="#F4F4F6",
            text_secondary="rgba(244, 244, 246, 0.66)",
            text_tertiary="rgba(244, 244, 246, 0.40)",
            q_text_primary=QColor(244, 244, 246),
            q_text_secondary=QColor(244, 244, 246, 175),
            q_switch_on_bg=QColor(236, 236, 242, 235),
            q_switch_off_bg=QColor(255, 255, 255, 44),
            q_switch_knob_on=QColor(26, 26, 30),
            q_switch_knob_off=QColor(255, 255, 255, 165),
            q_green=QColor(48, 209, 88),
            q_green_bg=QColor(48, 209, 88, 42),
            q_orange=QColor(255, 159, 10),
            q_circle_bg=QColor(255, 255, 255, 22),
            circle_btn_bg="rgba(255, 255, 255, 0.085)",
            green="#30D158",
            green_bg="rgba(48, 209, 88, 0.16)",
            orange="#FF9F0A",
            orange_bg="rgba(255, 159, 10, 0.16)",
            blue="#0A84FF",
            blue_bg="rgba(10, 132, 255, 0.12)",
            blue_border="rgba(10, 132, 255, 0.28)",
            badge_bg="rgba(255, 255, 255, 0.09)",
            slider_groove="rgba(255, 255, 255, 0.15)",
            slider_fill="#EAEAEF",
            slider_handle="#FFFFFF",
        )
    return Theme(
        dark=False,
        window_bg="#F6F6F9",
        window_border="rgba(0, 0, 0, 0.12)",
        card_bg="rgba(0, 0, 0, 0.038)",
        card_border="rgba(0, 0, 0, 0.08)",
        card_hover="rgba(0, 0, 0, 0.068)",
        divider="rgba(0, 0, 0, 0.08)",
        text_primary="#1C1C1E",
        text_secondary="rgba(28, 28, 30, 0.64)",
        text_tertiary="rgba(28, 28, 30, 0.42)",
        q_text_primary=QColor(28, 28, 30),
        q_text_secondary=QColor(28, 28, 30, 165),
        q_switch_on_bg=QColor(28, 28, 30, 230),
        q_switch_off_bg=QColor(0, 0, 0, 38),
        q_switch_knob_on=QColor(255, 255, 255),
        q_switch_knob_off=QColor(28, 28, 30, 145),
        q_green=QColor(36, 138, 61),
        q_green_bg=QColor(36, 138, 61, 36),
        q_orange=QColor(201, 52, 0),
        q_circle_bg=QColor(0, 0, 0, 18),
        circle_btn_bg="rgba(0, 0, 0, 0.065)",
        green="#248A3D",
        green_bg="rgba(36, 138, 61, 0.14)",
        orange="#C93400",
        orange_bg="rgba(201, 52, 0, 0.14)",
        blue="#0066CC",
        blue_bg="rgba(0, 102, 204, 0.10)",
        blue_border="rgba(0, 102, 204, 0.24)",
        badge_bg="rgba(0, 0, 0, 0.07)",
        slider_groove="rgba(0, 0, 0, 0.14)",
        slider_fill="#1C1C1E",
        slider_handle="#FFFFFF",
    )


# MARK: - Vector Icons (Tray & Crisp Anti-Aliased Symbols)

def create_tray_icon(light_foreground: bool = True) -> QIcon:
    """Draw the crisp 3-bar + leftward RTL arrow icon matching macOS MenuBarIcon."""
    icon = QIcon()
    fg = QColor("#FFFFFF") if light_foreground else QColor("#1C1C1E")
    for size in (22, 32, 48, 64):
        pm = QPixmap(size, size)
        pm.fill(Qt.GlobalColor.transparent)
        p = QPainter(pm)
        p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        scale = size / 18.0
        p.scale(scale, scale)

        right_x = 15.2
        bar_h = 1.4
        radius = bar_h / 2.0

        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(fg)

        for qt_y, width in ((3.8, 12.2), (6.8, 8.8), (9.8, 5.6)):
            p.drawRoundedRect(QRectF(right_x - width, qt_y, width, bar_h), radius, radius)

        arrow_y = 14.2
        start_x = right_x - 0.7
        end_x = 3.2
        head = 2.1

        pen = QPen(fg, 1.4, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap, Qt.PenJoinStyle.RoundJoin)
        p.setPen(pen)
        p.setBrush(Qt.BrushStyle.NoBrush)

        path = QPainterPath()
        path.moveTo(start_x, arrow_y)
        path.lineTo(end_x, arrow_y)
        p.drawPath(path)

        head_path = QPainterPath()
        head_path.moveTo(end_x + head, arrow_y - head)
        head_path.lineTo(end_x, arrow_y)
        head_path.lineTo(end_x + head, arrow_y + head)
        p.drawPath(head_path)

        p.end()
        icon.addPixmap(pm)
    return icon


_VECTOR_PIXMAP_CACHE: dict[tuple[str, int, int], QPixmap] = {}
_APP_ICON_CACHE: dict[tuple[str, Optional[str], int, bool], QPixmap] = {}


def draw_vector_pixmap(kind: str, size: int, color: QColor) -> QPixmap:
    """Draw crisp SF-style vector symbols at high DPI without ugly system emoji."""
    cache_key = (kind, size, color.rgba())
    cached = _VECTOR_PIXMAP_CACHE.get(cache_key)
    if cached is not None:
        return cached

    dpr = 2
    px = size * dpr
    pm = QPixmap(px, px)
    pm.fill(Qt.GlobalColor.transparent)
    p = QPainter(pm)
    p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
    p.scale(px / 16.0, px / 16.0)

    pen = QPen(color, 1.45, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap, Qt.PenJoinStyle.RoundJoin)
    p.setPen(pen)
    p.setBrush(Qt.BrushStyle.NoBrush)

    if kind == "bolt":
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(color)
        poly = QPainterPath()
        poly.moveTo(9.2, 1.8)
        poly.lineTo(3.8, 9.0)
        poly.lineTo(7.8, 9.0)
        poly.lineTo(6.8, 14.2)
        poly.lineTo(12.2, 7.0)
        poly.lineTo(8.2, 7.0)
        poly.closeSubpath()
        p.drawPath(poly)
    elif kind == "rtl":
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(color)
        p.drawRoundedRect(QRectF(4.0, 3.2, 9.5, 1.5), 0.75, 0.75)
        p.drawRoundedRect(QRectF(6.5, 6.4, 7.0, 1.5), 0.75, 0.75)
        p.drawRoundedRect(QRectF(8.5, 9.6, 5.0, 1.5), 0.75, 0.75)
        p.setPen(pen)
        p.setBrush(Qt.BrushStyle.NoBrush)
        p.drawLine(QPoint(13, 13), QPoint(3, 13))
        p.drawLine(QPoint(5, 11), QPoint(3, 13))
        p.drawLine(QPoint(5, 15), QPoint(3, 13))
    elif kind == "play":
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(color)
        tri = QPainterPath()
        tri.moveTo(5.2, 3.6)
        tri.lineTo(12.2, 8.0)
        tri.lineTo(5.2, 12.4)
        tri.closeSubpath()
        p.drawPath(tri)
    elif kind == "refresh":
        arc = QPainterPath()
        arc.arcMoveTo(3.0, 3.0, 10.0, 10.0, 35)
        arc.arcTo(3.0, 3.0, 10.0, 10.0, 35, 290)
        p.drawPath(arc)
        # Arrow head near top right
        p.drawLine(QPoint(11, 3), QPoint(13, 5))
        p.drawLine(QPoint(13, 5), QPoint(10, 6))
    elif kind == "sliders":
        for y, knob_x in ((4.2, 6.0), (8.0, 10.5), (11.8, 5.5)):
            p.drawLine(QRectF(2.5, y, 0, 0).topLeft().toPoint(), QRectF(13.5, y, 0, 0).topLeft().toPoint())
            p.setBrush(color)
            p.drawEllipse(QRectF(knob_x - 1.5, y - 1.5, 3.0, 3.0))
            p.setBrush(Qt.BrushStyle.NoBrush)
    elif kind == "power":
        arc = QPainterPath()
        arc.arcMoveTo(3.2, 3.8, 9.6, 9.6, 130)
        arc.arcTo(3.2, 3.8, 9.6, 9.6, 130, 280)
        p.drawPath(arc)
        p.drawLine(QPoint(8, 2), QPoint(8, 7))
    elif kind == "close":
        p.drawLine(QPoint(4, 4), QPoint(12, 12))
        p.drawLine(QPoint(12, 4), QPoint(4, 12))
    elif kind == "chevron_down":
        path = QPainterPath()
        path.moveTo(3.8, 6.0)
        path.lineTo(8.0, 10.2)
        path.lineTo(12.2, 6.0)
        p.drawPath(path)

    p.end()
    pm.setDevicePixelRatio(dpr)
    if len(_VECTOR_PIXMAP_CACHE) < 128:
        _VECTOR_PIXMAP_CACHE[cache_key] = pm
    return pm


def _chevron_icon_path(theme: Theme) -> str:
    """Write a tiny chevron PNG in temp dir for QComboBox::down-arrow QSS."""
    tag = "dark" if theme.dark else "light"
    out = Path(tempfile.gettempdir()) / f"agent-rtl-chevron-{tag}.png"
    if not out.is_file():
        pm = draw_vector_pixmap("chevron_down", 12, theme.q_text_secondary)
        pm.save(str(out))
    return str(out)


def load_app_icon_pixmap(app: TargetApp, size: int, theme: Theme) -> QPixmap:
    cache_key = (app.id, app.icon_name_or_path, size, theme.dark)
    cached = _APP_ICON_CACHE.get(cache_key)
    if cached is not None:
        return cached

    result: Optional[QPixmap] = None
    if app.icon_name_or_path:
        p = Path(app.icon_name_or_path)
        if p.is_file():
            pm = QPixmap(str(p))
            if not pm.isNull():
                result = _rounded_pixmap(pm, size, max(5, size // 4))
        if result is None:
            qicon = QIcon.fromTheme(app.icon_name_or_path)
            if not qicon.isNull():
                pm = qicon.pixmap(QSize(size, size))
                if not pm.isNull():
                    result = _rounded_pixmap(pm, size, max(5, size // 4))

    if result is None:
        pm = QPixmap(size, size)
        pm.fill(Qt.GlobalColor.transparent)
        painter = QPainter(pm)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(theme.q_circle_bg)
        radius = max(5, size // 4)
        painter.drawRoundedRect(QRectF(0, 0, size, size), radius, radius)
        painter.setPen(theme.q_text_secondary)
        font = QFont()
        font.setPixelSize(int(size * 0.48))
        font.setBold(True)
        painter.setFont(font)
        letter = "A" if app.kind is AppKind.ANTIGRAVITY else "C"
        painter.drawText(QRectF(0, 0, size, size), Qt.AlignmentFlag.AlignCenter, letter)
        painter.end()
        result = pm

    _APP_ICON_CACHE[cache_key] = result
    return result


def _rounded_pixmap(src: QPixmap, size: int, radius: int) -> QPixmap:
    scaled = src.scaled(
        size,
        size,
        Qt.AspectRatioMode.KeepAspectRatioByExpanding,
        Qt.TransformationMode.SmoothTransformation,
    )
    out = QPixmap(size, size)
    out.fill(Qt.GlobalColor.transparent)
    p = QPainter(out)
    p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
    path = QPainterPath()
    path.addRoundedRect(QRectF(0, 0, size, size), radius, radius)
    p.setClipPath(path)
    x = (size - scaled.width()) / 2.0
    y = (size - scaled.height()) / 2.0
    p.drawPixmap(int(x), int(y), scaled)
    p.end()
    return out


def load_agent_rtl_icon(size: int) -> Optional[QPixmap]:
    icon_path = engine.resource_root() / "AppIcon.png"
    if not icon_path.is_file():
        return None
    pm = QPixmap(str(icon_path))
    if pm.isNull():
        return None
    return _rounded_pixmap(pm, size, max(6, size // 4))


# MARK: - Persistent Store & Thread-Safe Signals

@dataclass
class AppSettings:
    font_file: str = "Vazirmatn"
    font_size: int = 15


def _config_path() -> Path:
    base = Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home() / ".config"))
    return base / "agent-rtl" / "settings.json"


class Store(QObject):
    changed = pyqtSignal()
    updater_changed = pyqtSignal()

    # Internal thread-safe marshalling signals
    _tick_done = pyqtSignal(dict)
    _apply_all_done = pyqtSignal()
    _apply_app_done = pyqtSignal(str)
    _app_status_sig = pyqtSignal(str, str, bool)
    _update_done = pyqtSignal(object, object)

    _PROBE_INTERVAL_SEC = 15.0
    _HEALTHY_POLL_MS = 5000
    _WAITING_POLL_MS = 4000
    _SILENT_UPDATE_COOLDOWN_SEC = 6 * 3600

    def __init__(self, parent: Optional[QObject] = None) -> None:
        super().__init__(parent)
        self.apps: list[TargetApp] = []
        self.enabled: set[str] = set()
        self.app_settings: dict[str, AppSettings] = {
            kind.value: AppSettings() for kind in AppKind
        }
        self.rtl: bool = True
        self.status: dict[str, str] = {}
        self.error_notes: dict[str, str] = {}
        self.busy: bool = False
        self.busy_app_ids: set[str] = set()

        self.update_state: UpdateState = UpdateState.IDLE
        self.available_release: Optional[ReleaseInfo] = None
        self.dismissed_version: Optional[str] = None

        self._sources: dict[AppKind, tuple[str, str]] = {}
        self._lock = threading.Lock()
        self._tick_running = False
        self._pending_tick = False
        self._pending_force_probe = False
        self._checking_update = False
        self._last_silent_update_check = 0.0

        # Per-target injection state (guarded by _lock, owned by worker thread)
        self._applied_hash_by_target: dict[str, str] = {}
        self._count_by_target: dict[str, int] = {}
        self._last_probe_by_target: dict[str, float] = {}
        self._app_id_by_target: dict[str, str] = {}

        # Reusable small thread pool (eliminates per-tick OS thread creation churn)
        self._executor = ThreadPoolExecutor(max_workers=2, thread_name_prefix="agent-rtl")

        self._tick_done.connect(self._finish_tick, Qt.ConnectionType.QueuedConnection)
        self._apply_all_done.connect(self._finish_apply_all, Qt.ConnectionType.QueuedConnection)
        self._apply_app_done.connect(self._finish_apply_app, Qt.ConnectionType.QueuedConnection)
        self._app_status_sig.connect(self._apply_status_on_main, Qt.ConnectionType.QueuedConnection)
        self._update_done.connect(self._finish_update_check, Qt.ConnectionType.QueuedConnection)

        self._load_settings()
        self.refresh_apps(emit=False)

        self._timer = QTimer(self)
        self._timer.setInterval(self._HEALTHY_POLL_MS)
        self._timer.timeout.connect(lambda: self.trigger_tick(force_probe=False))

        self._settings_debounce = QTimer(self)
        self._settings_debounce.setSingleShot(True)
        self._settings_debounce.setInterval(150)
        self._settings_debounce.timeout.connect(self._apply_debounced_settings)

    def start(self) -> None:
        self._update_polling_schedule()
        if self.active_enabled_apps:
            self.trigger_tick(force_probe=False)
        self.check_updates(silent=True)

    def shutdown(self) -> None:
        self._timer.stop()
        self._settings_debounce.stop()
        self._executor.shutdown(wait=False, cancel_futures=True)

    # -- Persistence --

    def _load_settings(self) -> None:
        cfg_file = _config_path()
        if not cfg_file.is_file():
            return
        try:
            raw = json.loads(cfg_file.read_text(encoding="utf-8"))
        except Exception:
            return
        if isinstance(raw.get("rtl"), bool):
            self.rtl = raw["rtl"]
        if isinstance(raw.get("enabled"), list):
            self.enabled = {str(x) for x in raw["enabled"]}
        app_cfg = raw.get("appSettings")
        if isinstance(app_cfg, dict):
            for kind in AppKind:
                entry = app_cfg.get(kind.value)
                if isinstance(entry, dict):
                    font_file = str(entry.get("fontFile", "Vazirmatn"))
                    font_size = int(entry.get("fontSize", 15))
                    font_size = max(11, min(24, font_size))
                    self.app_settings[kind.value] = AppSettings(font_file=font_file, font_size=font_size)

    def _save_settings(self) -> None:
        cfg_file = _config_path()
        try:
            cfg_file.parent.mkdir(parents=True, exist_ok=True)
            payload = {
                "rtl": self.rtl,
                "enabled": sorted(self.enabled),
                "appSettings": {
                    k: {"fontFile": v.font_file, "fontSize": v.font_size}
                    for k, v in self.app_settings.items()
                },
            }
            cfg_file.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        except Exception:
            pass

    def _invalidate_sources(self) -> None:
        with self._lock:
            self._sources.clear()
        active_fonts = {
            self.settings_for(a).font_file
            for a in self.active_enabled_apps
            if self.settings_for(a).font_file
        }
        engine.prune_font_cache(active_fonts)

    def _compiled_source(self, app: TargetApp, cfg: AppSettings, rtl: bool) -> tuple[str, str]:
        cfg_hash = engine.config_hash(app.kind, cfg.font_file, cfg.font_size, rtl)
        with self._lock:
            cached = self._sources.get(app.kind)
            if cached is not None and cached[0] == cfg_hash:
                return cached
        src = engine.build_source(app.kind, cfg.font_file, cfg.font_size, rtl)
        entry = (cfg_hash, src)
        with self._lock:
            self._sources[app.kind] = entry
        return entry

    def _clear_target_state(self, app_id: str) -> None:
        with self._lock:
            keys = [ws for ws, owner in self._app_id_by_target.items() if owner == app_id]
            for ws in keys:
                self._applied_hash_by_target.pop(ws, None)
                self._count_by_target.pop(ws, None)
                self._last_probe_by_target.pop(ws, None)
                self._app_id_by_target.pop(ws, None)

    def _apply_debounced_settings(self) -> None:
        self._save_settings()
        self._invalidate_sources()
        self.trigger_tick(force_probe=False)

    def _update_polling_schedule(self) -> None:
        enabled_apps = self.active_enabled_apps
        if not enabled_apps:
            if self._timer.isActive():
                self._timer.stop()
            return
        all_healthy = all(
            (self.status.get(a.id) or "").startswith("فعال")
            for a in enabled_apps
        )
        desired = self._HEALTHY_POLL_MS if all_healthy else self._WAITING_POLL_MS
        if self._timer.interval() != desired:
            self._timer.setInterval(desired)
        if not self._timer.isActive():
            self._timer.start()

    # -- Accessors & Mutators --

    def settings_for(self, app: TargetApp) -> AppSettings:
        return self.app_settings.get(app.id, AppSettings())

    def set_font(self, app: TargetApp, font_file: str) -> None:
        cfg = self.settings_for(app)
        if cfg.font_file == font_file:
            return
        self.app_settings[app.id] = AppSettings(font_file=font_file, font_size=cfg.font_size)
        self._save_settings()
        self._invalidate_sources()
        self.changed.emit()
        self.trigger_tick(force_probe=False)

    def set_font_size(self, app: TargetApp, size: int) -> None:
        size = max(11, min(24, int(size)))
        cfg = self.settings_for(app)
        if cfg.font_size == size:
            return
        self.app_settings[app.id] = AppSettings(font_file=cfg.font_file, font_size=size)
        self.changed.emit()
        self._settings_debounce.start()

    def toggle_rtl(self) -> None:
        self.rtl = not self.rtl
        self._save_settings()
        self._invalidate_sources()
        self.changed.emit()
        self.trigger_tick(force_probe=False)

    def set_enabled(self, app: TargetApp, on: bool) -> None:
        if not app.is_installed:
            return
        if on:
            self.enabled.add(app.id)
            self.error_notes.pop(app.id, None)
            self._save_settings()
            self._update_polling_schedule()
            self.changed.emit()
            self.trigger_tick(force_probe=False)
        else:
            self.enabled.discard(app.id)
            self.status.pop(app.id, None)
            self.error_notes.pop(app.id, None)
            self._clear_target_state(app.id)
            self._invalidate_sources()
            self._save_settings()
            self._update_polling_schedule()
            self.changed.emit()

    @property
    def active_enabled_apps(self) -> list[TargetApp]:
        return [a for a in self.apps if a.is_installed and a.id in self.enabled]

    @property
    def active_app_count(self) -> int:
        return sum(
            1
            for a in self.active_enabled_apps
            if (self.status.get(a.id) or "").startswith("فعال")
        )

    @property
    def is_any_busy(self) -> bool:
        return self.busy or bool(self.busy_app_ids)

    def is_busy(self, app: TargetApp) -> bool:
        return self.busy or app.id in self.busy_app_ids

    def refresh_apps(self, emit: bool = True) -> None:
        self.apps = engine.discover()
        valid_ids = {a.id for a in self.apps if a.is_installed}
        self.enabled = self.enabled.intersection(valid_ids)
        if emit:
            self.changed.emit()

    # -- Tick / Smart State-Tracked Injection --

    def trigger_tick(self, force_probe: bool = False) -> None:
        if self._tick_running:
            self._pending_tick = True
            if force_probe:
                self._pending_force_probe = True
            return
        apps_snapshot = list(self.active_enabled_apps)
        if not apps_snapshot:
            self._update_polling_schedule()
            return
        busy_snapshot = set(self.busy_app_ids)
        errors_snapshot = dict(self.error_notes)
        settings_snapshot = {
            a.id: AppSettings(self.settings_for(a).font_file, self.settings_for(a).font_size)
            for a in apps_snapshot
        }
        rtl_snapshot = self.rtl

        self._tick_running = True

        def worker() -> None:
            updates: dict[str, str] = {}
            now = time.monotonic()
            try:
                for app in apps_snapshot:
                    if app.id in busy_snapshot:
                        continue
                    tgts = engine.targets(app.port)
                    live_ws = {t.ws for t in tgts}

                    # Prune closed targets for this app
                    with self._lock:
                        stale = [
                            ws for ws, owner in self._app_id_by_target.items()
                            if owner == app.id and ws not in live_ws
                        ]
                        for ws in stale:
                            self._applied_hash_by_target.pop(ws, None)
                            self._count_by_target.pop(ws, None)
                            self._last_probe_by_target.pop(ws, None)
                            self._app_id_by_target.pop(ws, None)

                    if tgts:
                        cfg = settings_snapshot[app.id]
                        cfg_hash, source = self._compiled_source(app, cfg, rtl_snapshot)
                        marked = 0
                        for t in tgts:
                            with self._lock:
                                self._app_id_by_target[t.ws] = app.id
                                applied_hash = self._applied_hash_by_target.get(t.ws)
                                last_probe = self._last_probe_by_target.get(t.ws, 0.0)
                                cached_count = self._count_by_target.get(t.ws, 0)

                            if applied_hash != cfg_hash:
                                try:
                                    count = max(engine.inject(t.ws, source), 0)
                                    with self._lock:
                                        self._applied_hash_by_target[t.ws] = cfg_hash
                                        self._count_by_target[t.ws] = count
                                        self._last_probe_by_target[t.ws] = now
                                    marked += count
                                except Exception:
                                    pass
                            elif force_probe or (now - last_probe) >= self._PROBE_INTERVAL_SEC:
                                try:
                                    probe_res = engine.probe(t.ws, cfg_hash)
                                    if probe_res < 0:
                                        count = max(engine.inject(t.ws, source), 0)
                                    else:
                                        count = probe_res
                                    with self._lock:
                                        self._applied_hash_by_target[t.ws] = cfg_hash
                                        self._count_by_target[t.ws] = count
                                        self._last_probe_by_target[t.ws] = now
                                    marked += count
                                except Exception:
                                    with self._lock:
                                        self._applied_hash_by_target.pop(t.ws, None)
                                        self._count_by_target.pop(t.ws, None)
                            else:
                                marked += cached_count

                        updates[app.id] = f"فعال · {marked} بلوک" if marked > 0 else "در انتظار محتوا"
                        continue

                    self._clear_target_state(app.id)
                    if not engine.is_running(app):
                        updates[app.id] = errors_snapshot.get(app.id) or "بسته"
                    else:
                        updates[app.id] = "نیاز به ری‌استارت"
            finally:
                self._tick_done.emit(updates)

        self._executor.submit(worker)

    def _finish_tick(self, updates: dict[str, str]) -> None:
        self._tick_running = False
        changed = False
        for app_id, msg in updates.items():
            if app_id in self.enabled and app_id not in self.busy_app_ids:
                if msg.startswith("فعال") or msg == "در انتظار محتوا" or msg == "نیاز به ری‌استارت":
                    self.error_notes.pop(app_id, None)
                if self.status.get(app_id) != msg:
                    self.status[app_id] = msg
                    changed = True
        self._update_polling_schedule()
        if changed:
            self.changed.emit()
        if self._pending_tick:
            next_force = self._pending_force_probe
            self._pending_tick = False
            self._pending_force_probe = False
            self.trigger_tick(force_probe=next_force)

    # -- Apply & Launch --

    def apply_all(self) -> None:
        if self.busy:
            return
        apps_snapshot = list(self.active_enabled_apps)
        if not apps_snapshot:
            return
        self.busy = True
        self.changed.emit()

        def worker() -> None:
            try:
                for app in apps_snapshot:
                    self._apply_single_sync(app)
            finally:
                self._apply_all_done.emit()

        self._executor.submit(worker)

    def _finish_apply_all(self) -> None:
        self.busy = False
        self.changed.emit()
        self.trigger_tick(force_probe=False)

    def apply_app(self, app: TargetApp) -> None:
        if not app.is_installed or self.is_busy(app):
            return
        self.enabled.add(app.id)
        self.error_notes.pop(app.id, None)
        self.busy_app_ids.add(app.id)
        self._save_settings()
        self.changed.emit()

        def worker() -> None:
            try:
                self._apply_single_sync(app)
            finally:
                self._apply_app_done.emit(app.id)

        self._executor.submit(worker)

    def _finish_apply_app(self, app_id: str) -> None:
        self.busy_app_ids.discard(app_id)
        self.changed.emit()
        self.trigger_tick(force_probe=False)

    def _apply_status_on_main(self, app_id: str, text: str, is_error: bool) -> None:
        if is_error:
            self.error_notes[app_id] = text
        else:
            self.error_notes.pop(app_id, None)
        self.status[app_id] = text
        self.changed.emit()

    def _apply_single_sync(self, app: TargetApp) -> None:
        self._clear_target_state(app.id)
        self._app_status_sig.emit(app.id, "در حال آماده‌سازی…", False)
        if engine.is_running(app):
            if not engine.targets(app.port):
                self._app_status_sig.emit(app.id, "در حال ری‌استارت…", False)
                ok, err = engine.restart(app)
                if not ok:
                    self._app_status_sig.emit(app.id, err or "پورت دیباگ بالا نیامد", True)
        else:
            self._app_status_sig.emit(app.id, "در حال اجرا…", False)
            err = engine.launch(app)
            if err:
                self._app_status_sig.emit(app.id, err, True)
                return
            for _ in range(50):
                time.sleep(0.3)
                if engine.targets(app.port):
                    return
            self._app_status_sig.emit(app.id, "پورت دیباگ بالا نیامد", True)

    # -- Updater --

    def check_updates(self, silent: bool = False) -> None:
        if self._checking_update:
            return
        now = time.monotonic()
        if silent and self._last_silent_update_check > 0.0 and (now - self._last_silent_update_check) < self._SILENT_UPDATE_COOLDOWN_SEC:
            return
        self._checking_update = True
        if silent:
            self._last_silent_update_check = now
        else:
            self.update_state = UpdateState.CHECKING
            self.updater_changed.emit()

        def worker() -> None:
            new_state: Optional[UpdateState] = None
            rel_out: Optional[ReleaseInfo] = None
            try:
                rel = updater.fetch_latest_release(__version__)
                if rel is None:
                    if not silent:
                        new_state = UpdateState.UP_TO_DATE
                elif updater.is_newer(rel.version, __version__):
                    if not silent or self.dismissed_version != rel.version:
                        rel_out = rel
                        new_state = UpdateState.AVAILABLE
                elif not silent:
                    new_state = UpdateState.UP_TO_DATE
            except Exception:
                if not silent:
                    new_state = UpdateState.FAILED
            finally:
                self._update_done.emit(new_state, rel_out)

        self._executor.submit(worker)

    def _finish_update_check(self, new_state: object, release: object) -> None:
        self._checking_update = False
        if isinstance(release, ReleaseInfo):
            self.dismissed_version = None
            self.available_release = release
        if isinstance(new_state, UpdateState):
            self.update_state = new_state
        self.updater_changed.emit()

    def dismiss_update(self) -> None:
        if self.available_release:
            self.dismissed_version = self.available_release.version
        self.available_release = None
        self.update_state = UpdateState.IDLE
        self.updater_changed.emit()

    def open_download(self) -> None:
        if self.available_release:
            updater.open_url(self.available_release.download_url)


# MARK: - Minimal Design System Widgets

class MinimalSwitch(QWidget):
    toggled = pyqtSignal(bool)

    def __init__(self, checked: bool = False, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self._checked = checked
        self._pos = 1.0 if checked else 0.0
        self._theme = current_theme()
        self.setFixedSize(32, 18)
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self._anim = QPropertyAnimation(self, b"knobPos", self)
        self._anim.setDuration(160)
        self._anim.setEasingCurve(QEasingCurve.Type.OutCubic)

    @pyqtProperty(float)
    def knobPos(self) -> float:
        return self._pos

    @knobPos.setter
    def knobPos(self, val: float) -> None:
        self._pos = val
        self.update()

    def set_theme(self, theme: Theme) -> None:
        self._theme = theme
        self.update()

    def setChecked(self, checked: bool, animate: bool = True) -> None:
        if self._checked == checked:
            return
        self._checked = checked
        target = 1.0 if checked else 0.0
        if animate and self.isVisible():
            self._anim.stop()
            self._anim.setStartValue(self._pos)
            self._anim.setEndValue(target)
            self._anim.start()
        else:
            self._pos = target
            self.update()

    def mousePressEvent(self, event) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self.isEnabled():
            self.setChecked(not self._checked, animate=True)
            self.toggled.emit(self._checked)
            event.accept()

    def paintEvent(self, event) -> None:
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        w, h = self.width(), self.height()

        bg = QColor(self._theme.q_switch_on_bg if self._checked else self._theme.q_switch_off_bg)
        if not self.isEnabled():
            bg.setAlphaF(bg.alphaF() * 0.45)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(bg)
        p.drawRoundedRect(QRectF(0, 0, w, h), h / 2.0, h / 2.0)

        knob_d = h - 4
        is_rtl = self.layoutDirection() == Qt.LayoutDirection.RightToLeft
        if is_rtl:
            x = (w - 2 - knob_d) * (1.0 - self._pos) + 2 * self._pos
        else:
            x = 2 + (w - 4 - knob_d) * self._pos

        knob_color = QColor(self._theme.q_switch_knob_on if self._checked else self._theme.q_switch_knob_off)
        p.setBrush(knob_color)
        p.drawEllipse(QRectF(x, 2, knob_d, knob_d))
        p.end()


class ClickableCard(QFrame):
    clicked = pyqtSignal()

    def __init__(self, object_name: str, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self.setObjectName(object_name)
        self._enabled_flag = True
        self.setCursor(Qt.CursorShape.PointingHandCursor)

    def set_card_enabled(self, enabled: bool) -> None:
        self._enabled_flag = enabled
        self.setEnabled(enabled)
        self.setCursor(Qt.CursorShape.PointingHandCursor if enabled else Qt.CursorShape.ArrowCursor)

    def mousePressEvent(self, event) -> None:
        if event.button() == Qt.MouseButton.LeftButton and self._enabled_flag:
            self.clicked.emit()
            event.accept()


class CircleGlyphButton(QPushButton):
    def __init__(self, glyph: str, size: int = 24, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self._glyph = glyph
        self._bg = QColor(255, 255, 255, 20)
        self._fg = QColor(244, 244, 246, 175)
        self._hovered = False
        self.setFixedSize(size, size)
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setFlat(True)
        self.setStyleSheet("background: transparent; border: none;")

    def set_glyph(self, glyph: str, bg: QColor, fg: QColor) -> None:
        self._glyph = glyph
        self._bg = bg
        self._fg = fg
        self.update()

    def enterEvent(self, event) -> None:
        self._hovered = True
        self.update()
        super().enterEvent(event)

    def leaveEvent(self, event) -> None:
        self._hovered = False
        self.update()
        super().leaveEvent(event)

    def paintEvent(self, event) -> None:
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing, True)
        bg = QColor(self._bg)
        if self._hovered and self.isEnabled():
            bg.setAlpha(min(255, bg.alpha() + 26))
        if not self.isEnabled():
            bg.setAlphaF(bg.alphaF() * 0.45)
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(bg)
        p.drawEllipse(QRectF(0, 0, self.width(), self.height()))

        fg = QColor(self._fg)
        if not self.isEnabled():
            fg.setAlphaF(fg.alphaF() * 0.45)

        if self._glyph == "busy":
            p.setPen(QPen(fg, 1.5, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
            p.setBrush(Qt.BrushStyle.NoBrush)
            p.drawArc(QRectF(6, 6, self.width() - 12, self.height() - 12), 0, 250 * 16)
        else:
            icon_sz = max(10, self.width() - 12)
            pm = draw_vector_pixmap(self._glyph, icon_sz, fg)
            x = (self.width() - icon_sz) // 2
            y = (self.height() - icon_sz) // 2
            p.drawPixmap(x, y, pm)
        p.end()


# MARK: - App Row Widget

class AppRowWidget(QWidget):
    def __init__(
        self,
        app: TargetApp,
        store: Store,
        theme: Theme,
        parent: Optional[QWidget] = None,
    ) -> None:
        super().__init__(parent)
        self.target_app = app
        self.store = store
        self.theme = theme

        layout = QHBoxLayout(self)
        layout.setContentsMargins(12, 10, 12, 10)
        layout.setSpacing(10)

        self.icon_label = QLabel()
        self.icon_label.setFixedSize(26, 26)
        self.icon_label.setStyleSheet("background: transparent; border: none;")
        layout.addWidget(self.icon_label)

        text_col = QVBoxLayout()
        text_col.setContentsMargins(0, 0, 0, 0)
        text_col.setSpacing(2)

        title_row = QHBoxLayout()
        title_row.setContentsMargins(0, 0, 0, 0)
        title_row.setSpacing(6)

        self.name_label = QLabel(app.name)
        name_font = QFont(self.font())
        name_font.setPixelSize(13)
        name_font.setWeight(QFont.Weight.DemiBold)
        self.name_label.setFont(name_font)
        title_row.addWidget(self.name_label)

        self.dot_label = QLabel()
        self.dot_label.setFixedSize(6, 6)
        title_row.addWidget(self.dot_label)
        title_row.addStretch(1)
        text_col.addLayout(title_row)

        self.subtitle_label = QLabel()
        sub_font = QFont(self.font())
        sub_font.setPixelSize(11)
        self.subtitle_label.setFont(sub_font)
        text_col.addWidget(self.subtitle_label)

        layout.addLayout(text_col, 1)

        if app.is_installed:
            self.action_btn = CircleGlyphButton("play", size=24)
            self.action_btn.clicked.connect(lambda: self.store.apply_app(self.target_app))
            layout.addWidget(self.action_btn)

            self.switch = MinimalSwitch(app.id in store.enabled)
            self.switch.toggled.connect(lambda on: self.store.set_enabled(self.target_app, on))
            layout.addWidget(self.switch)
            self.not_installed_label = None
        else:
            self.action_btn = None
            self.switch = None
            self.not_installed_label = QLabel("نصب نیست")
            ni_font = QFont(self.font())
            ni_font.setPixelSize(10)
            self.not_installed_label.setFont(ni_font)
            layout.addWidget(self.not_installed_label)

        self.refresh(theme)

    def refresh(self, theme: Theme) -> None:
        self.theme = theme
        app = self.target_app
        is_enabled = app.is_installed and app.id in self.store.enabled
        app_status = self.store.status.get(app.id)
        needs_restart = app_status == "نیاز به ری‌استارت"
        is_active = bool(app_status and app_status.startswith("فعال"))
        is_error = bool(app.id in self.store.error_notes)

        self.icon_label.setPixmap(load_app_icon_pixmap(app, 26, theme))
        self.name_label.setStyleSheet(
            f"color: {theme.text_primary if app.is_installed else theme.text_secondary}; background: transparent; border: none;"
        )

        if is_enabled and (is_active or needs_restart or is_error):
            dot_color = theme.green if is_active else theme.orange
            self.dot_label.setStyleSheet(f"background: {dot_color}; border: none; border-radius: 3px;")
            self.dot_label.show()
        else:
            self.dot_label.hide()

        if not app.is_installed:
            sub_text = "روی این دستگاه نصب نیست"
            sub_color = theme.text_tertiary
        else:
            sub_text = app_status or "غیرفعال"
            sub_color = theme.orange if (needs_restart or is_error) else theme.text_secondary
        self.subtitle_label.setText(sub_text)
        self.subtitle_label.setStyleSheet(f"color: {sub_color}; background: transparent; border: none;")

        if self.action_btn is not None and self.switch is not None:
            busy = self.store.is_busy(app)
            self.action_btn.setEnabled(not busy)
            glyph = "busy" if (app.id in self.store.busy_app_ids) else ("refresh" if needs_restart else "play")
            bg = QColor(255, 159, 10, 36) if needs_restart else theme.q_circle_bg
            fg = theme.q_orange if needs_restart else theme.q_text_secondary
            self.action_btn.set_glyph(glyph, bg, fg)
            self.action_btn.setToolTip(
                f"ری‌استارت و اعمال {app.name}" if needs_restart else f"اعمال و اجرای {app.name}"
            )
            self.switch.set_theme(theme)
            self.switch.setChecked(is_enabled, animate=True)
        elif self.not_installed_label is not None:
            self.not_installed_label.setStyleSheet(
                f"color: {theme.text_tertiary}; background: transparent; border: none;"
            )


# MARK: - Settings Modal Window

class SettingsDialog(QDialog):
    def __init__(self, store: Store, parent: Optional[QWidget] = None) -> None:
        super().__init__(parent)
        self.store = store
        self.setWindowTitle("تنظیمات Agent RTL")
        self.setLayoutDirection(Qt.LayoutDirection.RightToLeft)
        self.setFixedWidth(416)
        self.setModal(False)

        self._font_combos: dict[str, QComboBox] = {}
        self._size_sliders: dict[str, QSlider] = {}
        self._size_labels: dict[str, QLabel] = {}

        self._build_ui()
        self.store.changed.connect(self._refresh)
        self.store.updater_changed.connect(self._refresh_updater)
        self._refresh()
        self._refresh_updater()

    def _build_ui(self) -> None:
        t = current_theme()
        chevron_path = _chevron_icon_path(t)
        self.setStyleSheet(
            f"""
            QDialog {{
                background: {t.window_bg};
                color: {t.text_primary};
            }}
            QLabel {{
                background: transparent;
                border: none;
                color: {t.text_primary};
            }}
            QFrame#settingsCard {{
                background: {t.card_bg};
                border: 1px solid {t.card_border};
                border-radius: 11px;
            }}
            QFrame#divider {{
                background: {t.divider};
                border: none;
            }}
            QComboBox {{
                background: {t.circle_btn_bg};
                color: {t.text_primary};
                border: 1px solid {t.card_border};
                border-radius: 8px;
                padding: 5px 10px;
                font-size: 12px;
            }}
            QComboBox:hover {{
                background: {t.card_hover};
            }}
            QComboBox::drop-down {{
                border: none;
                width: 22px;
            }}
            QComboBox::down-arrow {{
                image: url({chevron_path});
                width: 11px;
                height: 11px;
            }}
            QComboBox QAbstractItemView {{
                background: {t.window_bg};
                color: {t.text_primary};
                selection-background-color: {t.blue};
                selection-color: #FFFFFF;
                border: 1px solid {t.card_border};
                border-radius: 8px;
                padding: 4px;
                outline: none;
            }}
            QSlider::groove:horizontal {{
                height: 4px;
                background: {t.slider_groove};
                border-radius: 2px;
            }}
            QSlider::sub-page:horizontal {{
                height: 4px;
                background: {t.slider_fill};
                border-radius: 2px;
            }}
            QSlider::handle:horizontal {{
                background: {t.slider_handle};
                border: 1px solid {t.card_border};
                width: 14px;
                height: 14px;
                margin: -5px 0;
                border-radius: 7px;
            }}
            QSlider::handle:horizontal:disabled {{
                background: {t.text_tertiary};
            }}
            """
        )

        root = QVBoxLayout(self)
        root.setContentsMargins(16, 16, 16, 16)
        root.setSpacing(14)

        # Header
        header = QHBoxLayout()
        header.setSpacing(10)
        icon_pm = load_agent_rtl_icon(38)
        if icon_pm is not None:
            icon_lbl = QLabel()
            icon_lbl.setFixedSize(38, 38)
            icon_lbl.setPixmap(icon_pm)
            header.addWidget(icon_lbl)

        title_col = QVBoxLayout()
        title_col.setSpacing(2)
        title_top = QHBoxLayout()
        title_top.setSpacing(7)
        title_lbl = QLabel("تنظیمات Agent RTL")
        tf = QFont(self.font())
        tf.setPixelSize(15)
        tf.setWeight(QFont.Weight.Bold)
        title_lbl.setFont(tf)
        title_top.addWidget(title_lbl)

        ver_lbl = QLabel(f"\u200Ev{__version__}\u200E")
        ver_lbl.setStyleSheet(
            f"background: {t.badge_bg}; color: {t.text_secondary}; border: none; border-radius: 8px; padding: 2px 7px; font-size: 10px;"
        )
        title_top.addWidget(ver_lbl)
        title_top.addStretch(1)
        title_col.addLayout(title_top)

        sub_lbl = QLabel("فونت اختصاصی، اندازه متن و به‌روزرسانی")
        sub_lbl.setStyleSheet(f"color: {t.text_secondary}; font-size: 11px;")
        title_col.addWidget(sub_lbl)
        header.addLayout(title_col, 1)
        root.addLayout(header)

        # Font & Size section
        sec1_lbl = QLabel("فونت و اندازه متن")
        sec1_lbl.setStyleSheet(f"color: {t.text_secondary}; font-size: 11px; font-weight: 600; padding: 0 4px;")
        root.addWidget(sec1_lbl)

        font_card = QFrame()
        font_card.setObjectName("settingsCard")
        font_card_layout = QVBoxLayout(font_card)
        font_card_layout.setContentsMargins(0, 0, 0, 0)
        font_card_layout.setSpacing(0)

        for idx, app in enumerate(self.store.apps):
            row_w = QWidget()
            row_w.setStyleSheet("background: transparent;")
            row_v = QVBoxLayout(row_w)
            row_v.setContentsMargins(12, 11, 12, 11)
            row_v.setSpacing(9)

            top_h = QHBoxLayout()
            top_h.setSpacing(8)
            ic = QLabel()
            ic.setFixedSize(22, 22)
            ic.setPixmap(load_app_icon_pixmap(app, 22, t))
            top_h.addWidget(ic)

            nm = QLabel(app.name)
            nm.setStyleSheet(
                f"font-size: 13px; font-weight: 600; color: {t.text_primary if app.is_installed else t.text_secondary};"
            )
            top_h.addWidget(nm)

            badge = QLabel("نصب‌شده" if app.is_installed else "نصب نشده")
            badge.setStyleSheet(
                f"background: {t.green_bg if app.is_installed else t.badge_bg}; "
                f"color: {t.green if app.is_installed else t.text_secondary}; "
                "border: none; border-radius: 7px; padding: 2px 7px; font-size: 10px; font-weight: 600;"
            )
            top_h.addWidget(badge)
            top_h.addStretch(1)
            row_v.addLayout(top_h)

            ctrl_h = QHBoxLayout()
            ctrl_h.setSpacing(12)

            combo = QComboBox()
            combo.setFixedWidth(126)
            combo.addItem("بدون تغییر", "")
            for opt in FONT_OPTIONS:
                combo.addItem(opt.label, opt.file)
            combo.setEnabled(app.is_installed)
            combo.currentIndexChanged.connect(
                lambda _i, a=app, cb=combo: self.store.set_font(a, str(cb.currentData() or ""))
            )
            self._font_combos[app.id] = combo
            ctrl_h.addWidget(combo)

            slider = QSlider(Qt.Orientation.Horizontal)
            slider.setLayoutDirection(Qt.LayoutDirection.LeftToRight)
            slider.setRange(11, 24)
            slider.setSingleStep(1)
            slider.setEnabled(app.is_installed)
            slider.valueChanged.connect(lambda val, a=app: self.store.set_font_size(a, val))
            self._size_sliders[app.id] = slider
            ctrl_h.addWidget(slider, 1)

            sz_lbl = QLabel("15px")
            sz_lbl.setFixedWidth(36)
            sz_lbl.setAlignment(Qt.AlignmentFlag.AlignLeft | Qt.AlignmentFlag.AlignVCenter)
            sz_lbl.setStyleSheet(f"color: {t.text_secondary}; font-size: 11px;")
            self._size_labels[app.id] = sz_lbl
            ctrl_h.addWidget(sz_lbl)

            row_v.addLayout(ctrl_h)
            font_card_layout.addWidget(row_w)

            if idx < len(self.store.apps) - 1:
                div = QFrame()
                div.setObjectName("divider")
                div.setFixedHeight(1)
                font_card_layout.addWidget(div)

        root.addWidget(font_card)

        # Updates & About section
        sec2_lbl = QLabel("به‌روزرسانی و درباره")
        sec2_lbl.setStyleSheet(f"color: {t.text_secondary}; font-size: 11px; font-weight: 600; padding: 0 4px;")
        root.addWidget(sec2_lbl)

        upd_card = QFrame()
        upd_card.setObjectName("settingsCard")
        upd_layout = QVBoxLayout(upd_card)
        upd_layout.setContentsMargins(0, 0, 0, 0)
        upd_layout.setSpacing(0)

        upd_row = QWidget()
        upd_row.setStyleSheet("background: transparent;")
        uh = QHBoxLayout(upd_row)
        uh.setContentsMargins(12, 11, 12, 11)
        uh.setSpacing(8)

        u_col = QVBoxLayout()
        u_col.setSpacing(2)
        u_title = QLabel("نسخه برنامه")
        u_title.setStyleSheet(f"font-size: 12.5px; font-weight: 600; color: {t.text_primary};")
        u_col.addWidget(u_title)
        self.update_status_label = QLabel()
        self.update_status_label.setStyleSheet(f"font-size: 11px; color: {t.text_secondary};")
        u_col.addWidget(self.update_status_label)
        uh.addLayout(u_col, 1)

        self.update_btn = QPushButton("بررسی آپدیت")
        self.update_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.update_btn.clicked.connect(self._on_update_btn)
        uh.addWidget(self.update_btn)
        upd_layout.addWidget(upd_row)

        div2 = QFrame()
        div2.setObjectName("divider")
        div2.setFixedHeight(1)
        upd_layout.addWidget(div2)

        about_row = QWidget()
        about_row.setStyleSheet("background: transparent;")
        ah = QHBoxLayout(about_row)
        ah.setContentsMargins(12, 10, 12, 10)
        ah.setSpacing(5)

        made_lbl = QLabel("ساخته شده توسط")
        made_lbl.setStyleSheet(f"font-size: 11px; color: {t.text_secondary};")
        ah.addWidget(made_lbl)

        author_link = QLabel(
            f'<a href="https://github.com/SajjadMohabati" style="color:{t.blue}; text-decoration:none; font-weight:600;">SajjadMohabati</a>'
        )
        author_link.setOpenExternalLinks(True)
        author_link.setStyleSheet("font-size: 11px;")
        ah.addWidget(author_link)

        ah.addStretch(1)

        gh_link = QLabel(
            f'<a href="https://github.com/{updater.REPO}" style="color:{t.text_secondary}; text-decoration:none;">GitHub</a>'
        )
        gh_link.setOpenExternalLinks(True)
        gh_link.setStyleSheet("font-size: 11px;")
        ah.addWidget(gh_link)
        upd_layout.addWidget(about_row)

        root.addWidget(upd_card)

        # Bottom row
        bottom = QHBoxLayout()
        hint_lbl = QLabel("تغییر فونت و اندازه به‌صورت آنی اعمال می‌شود")
        hint_lbl.setStyleSheet(f"color: {t.text_tertiary}; font-size: 10.5px;")
        bottom.addWidget(hint_lbl)
        bottom.addStretch(1)

        close_btn = QPushButton("بستن")
        close_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        close_btn.setStyleSheet(
            f"""
            QPushButton {{
                background: {t.circle_btn_bg};
                color: {t.text_primary};
                border: 1px solid {t.card_border};
                border-radius: 8px;
                padding: 5px 14px;
                font-size: 12px;
                font-weight: 500;
            }}
            QPushButton:hover {{ background: {t.card_hover}; }}
            """
        )
        close_btn.clicked.connect(self.hide)
        bottom.addWidget(close_btn)
        root.addLayout(bottom)

    def _refresh(self, force: bool = False) -> None:
        if not force and not self.isVisible():
            return
        t = current_theme()
        for app in self.store.apps:
            cfg = self.store.settings_for(app)
            combo = self._font_combos.get(app.id)
            if combo is not None:
                combo.blockSignals(True)
                idx = combo.findData(cfg.font_file)
                combo.setCurrentIndex(idx if idx >= 0 else 0)
                combo.blockSignals(False)

            slider = self._size_sliders.get(app.id)
            if slider is not None:
                slider.blockSignals(True)
                slider.setValue(cfg.font_size)
                slider.setEnabled(app.is_installed and bool(cfg.font_file))
                slider.blockSignals(False)

            lbl = self._size_labels.get(app.id)
            if lbl is not None:
                lbl.setText(f"{cfg.font_size}px")
                lbl.setStyleSheet(
                    f"color: {t.text_tertiary if not cfg.font_file else t.text_secondary}; font-size: 11px;"
                )

    def _refresh_updater(self) -> None:
        t = current_theme()
        st = self.store.update_state
        rel = self.store.available_release
        if st is UpdateState.AVAILABLE and rel is not None:
            self.update_status_label.setText(f"نسخه جدید v{rel.version} آماده دانلود است")
            self.update_status_label.setStyleSheet(f"font-size: 11px; color: {t.blue};")
            self.update_btn.setText(f"دانلود v{rel.version}")
            self.update_btn.setEnabled(True)
            self.update_btn.setStyleSheet(
                f"QPushButton {{ background: {t.blue}; color: #FFFFFF; border: none; border-radius: 8px; padding: 5px 12px; font-size: 11.5px; font-weight: 600; }}"
            )
            return

        if st is UpdateState.CHECKING:
            msg, col = "در حال بررسی آپدیت…", t.text_secondary
        elif st is UpdateState.UP_TO_DATE:
            msg, col = f"آخرین نسخه نصب است (v{__version__})", t.green
        elif st is UpdateState.FAILED:
            msg, col = "خطا در بررسی آپدیت", t.orange
        else:
            msg, col = f"نسخه فعلی v{__version__}", t.text_secondary

        self.update_status_label.setText(msg)
        self.update_status_label.setStyleSheet(f"font-size: 11px; color: {col};")
        self.update_btn.setText("بررسی آپدیت")
        self.update_btn.setEnabled(st is not UpdateState.CHECKING)
        self.update_btn.setStyleSheet(
            f"""
            QPushButton {{
                background: {t.circle_btn_bg};
                color: {t.text_primary};
                border: 1px solid {t.card_border};
                border-radius: 8px;
                padding: 5px 12px;
                font-size: 11.5px;
            }}
            QPushButton:hover {{ background: {t.card_hover}; }}
            QPushButton:disabled {{ color: {t.text_tertiary}; }}
            """
        )

    def _on_update_btn(self) -> None:
        if self.store.update_state is UpdateState.AVAILABLE and self.store.available_release is not None:
            self.store.open_download()
        else:
            self.store.check_updates(silent=False)

    def showEvent(self, event) -> None:
        super().showEvent(event)
        self._refresh(force=True)
        self._refresh_updater()


# MARK: - Popover Main Panel

class PopoverWindow(QWidget):
    def __init__(self, store: Store, on_quit: Callable[[], None]) -> None:
        super().__init__(None)
        self.store = store
        self.on_quit = on_quit
        self._settings_dialog: Optional[SettingsDialog] = None
        self._drag_offset: Optional[QPoint] = None
        self._app_rows: list[AppRowWidget] = []
        self._dirty: bool = True
        self._applied_theme_dark: Optional[bool] = None

        self.setWindowTitle("Agent RTL")
        self.setLayoutDirection(Qt.LayoutDirection.RightToLeft)
        self.setWindowFlags(
            Qt.WindowType.FramelessWindowHint
            | Qt.WindowType.WindowStaysOnTopHint
            | Qt.WindowType.Tool
        )
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground, True)
        self.setFixedWidth(342)

        self._build_ui()
        self.store.changed.connect(self._on_store_changed)
        self.store.updater_changed.connect(self._refresh_update_banner)
        self._refresh(force=True)
        self._refresh_update_banner()

    def _build_ui(self) -> None:
        outer = QVBoxLayout(self)
        outer.setContentsMargins(12, 12, 12, 14)

        self.container = QFrame()
        self.container.setObjectName("popoverContainer")
        shadow = QGraphicsDropShadowEffect(self.container)
        shadow.setBlurRadius(24)
        shadow.setOffset(0, 6)
        shadow.setColor(QColor(0, 0, 0, 125))
        self.container.setGraphicsEffect(shadow)
        outer.addWidget(self.container)

        layout = QVBoxLayout(self.container)
        layout.setContentsMargins(12, 12, 12, 10)
        layout.setSpacing(9)

        # Header
        header = QHBoxLayout()
        header.setContentsMargins(3, 0, 3, 1)
        header.setSpacing(6)

        self.title_lbl = QLabel("Agent RTL")
        tf = QFont(self.font())
        tf.setPixelSize(15)
        tf.setWeight(QFont.Weight.Bold)
        self.title_lbl.setFont(tf)
        header.addWidget(self.title_lbl)

        header.addStretch(1)

        self.header_dot = QLabel()
        self.header_dot.setFixedSize(7, 7)
        header.addWidget(self.header_dot)

        self.header_status_lbl = QLabel("آماده")
        sf = QFont(self.font())
        sf.setPixelSize(11)
        sf.setWeight(QFont.Weight.Medium)
        self.header_status_lbl.setFont(sf)
        header.addWidget(self.header_status_lbl)

        self.refresh_btn = QPushButton()
        self.refresh_btn.setFixedSize(22, 22)
        self.refresh_btn.setIconSize(QSize(13, 13))
        self.refresh_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.refresh_btn.setToolTip("بررسی مجدد اپ‌های نصب‌شده")
        self.refresh_btn.clicked.connect(lambda: self.store.refresh_apps())
        header.addWidget(self.refresh_btn)

        self.hide_btn = QPushButton()
        self.hide_btn.setFixedSize(22, 22)
        self.hide_btn.setIconSize(QSize(11, 11))
        self.hide_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.hide_btn.setToolTip("مخفی کردن پنجره (اجرا در نوار سیستم)")
        self.hide_btn.clicked.connect(self.hide)
        header.addWidget(self.hide_btn)

        layout.addLayout(header)

        # Update Banner
        self.update_banner = QFrame()
        self.update_banner.setObjectName("updateBanner")
        self.update_banner.hide()
        ub_layout = QHBoxLayout(self.update_banner)
        ub_layout.setContentsMargins(10, 7, 10, 7)
        ub_layout.setSpacing(7)

        self.ub_dot = QLabel()
        self.ub_dot.setFixedSize(6, 6)
        ub_layout.addWidget(self.ub_dot)

        self.ub_text = QLabel()
        ub_layout.addWidget(self.ub_text, 1)

        self.ub_dl_btn = QPushButton("دانلود")
        self.ub_dl_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.ub_dl_btn.clicked.connect(self.store.open_download)
        ub_layout.addWidget(self.ub_dl_btn)

        self.ub_close_btn = QPushButton()
        self.ub_close_btn.setFixedSize(18, 18)
        self.ub_close_btn.setIconSize(QSize(10, 10))
        self.ub_close_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.ub_close_btn.clicked.connect(self.store.dismiss_update)
        ub_layout.addWidget(self.ub_close_btn)
        layout.addWidget(self.update_banner)

        # Apps List Card
        self.apps_card = QFrame()
        self.apps_card.setObjectName("appsCard")
        self.apps_card_layout = QVBoxLayout(self.apps_card)
        self.apps_card_layout.setContentsMargins(0, 0, 0, 0)
        self.apps_card_layout.setSpacing(0)
        self._rebuild_app_rows()
        layout.addWidget(self.apps_card)

        # Two-Tile Quick Action Row
        tiles = QHBoxLayout()
        tiles.setSpacing(8)

        self.apply_tile = ClickableCard("actionTile")
        self.apply_tile.clicked.connect(self.store.apply_all)
        t1 = QHBoxLayout(self.apply_tile)
        t1.setContentsMargins(10, 9, 10, 9)
        t1.setSpacing(8)

        self.apply_icon_lbl = QLabel()
        self.apply_icon_lbl.setFixedSize(26, 26)
        self.apply_icon_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        t1.addWidget(self.apply_icon_lbl)

        t1_col = QVBoxLayout()
        t1_col.setSpacing(1)
        self.apply_title_lbl = QLabel("اعمال و اجرا")
        t1_col.addWidget(self.apply_title_lbl)
        self.apply_sub_lbl = QLabel("همه اپ‌های فعال")
        t1_col.addWidget(self.apply_sub_lbl)
        t1.addLayout(t1_col, 1)
        tiles.addWidget(self.apply_tile, 1)

        self.rtl_tile = ClickableCard("actionTile")
        self.rtl_tile.clicked.connect(self.store.toggle_rtl)
        t2 = QHBoxLayout(self.rtl_tile)
        t2.setContentsMargins(10, 9, 10, 9)
        t2.setSpacing(8)

        self.rtl_icon_lbl = QLabel()
        self.rtl_icon_lbl.setFixedSize(26, 26)
        self.rtl_icon_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        t2.addWidget(self.rtl_icon_lbl)

        t2_col = QVBoxLayout()
        t2_col.setSpacing(1)
        self.rtl_title_lbl = QLabel("راست‌چین")
        t2_col.addWidget(self.rtl_title_lbl)
        self.rtl_sub_lbl = QLabel("فعال")
        t2_col.addWidget(self.rtl_sub_lbl)
        t2.addLayout(t2_col, 1)
        tiles.addWidget(self.rtl_tile, 1)

        layout.addLayout(tiles)

        # Footer Divider
        self.footer_div = QFrame()
        self.footer_div.setObjectName("divider")
        self.footer_div.setFixedHeight(1)
        layout.addWidget(self.footer_div)

        # Footer buttons
        footer = QHBoxLayout()
        footer.setContentsMargins(2, 0, 2, 0)
        self.settings_btn = QPushButton(" تنظیمات")
        self.settings_btn.setIconSize(QSize(13, 13))
        self.settings_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.settings_btn.clicked.connect(self.open_settings)
        footer.addWidget(self.settings_btn)

        footer.addStretch(1)

        self.quit_btn = QPushButton(" خروج")
        self.quit_btn.setIconSize(QSize(13, 13))
        self.quit_btn.setCursor(Qt.CursorShape.PointingHandCursor)
        self.quit_btn.clicked.connect(self.on_quit)
        footer.addWidget(self.quit_btn)
        layout.addLayout(footer)

        self.credit_lbl = QLabel(f"\u200Ev{__version__}\u200E · ساخته شده توسط \u200ESajjadMohabati\u200E")
        self.credit_lbl.setAlignment(Qt.AlignmentFlag.AlignCenter)
        layout.addWidget(self.credit_lbl)

    def _rebuild_app_rows(self) -> None:
        while self.apps_card_layout.count():
            item = self.apps_card_layout.takeAt(0)
            w = item.widget()
            if w is not None:
                w.deleteLater()
        self._app_rows.clear()
        theme = current_theme()
        for idx, app in enumerate(self.store.apps):
            row = AppRowWidget(app, self.store, theme)
            self._app_rows.append(row)
            self.apps_card_layout.addWidget(row)
            if idx < len(self.store.apps) - 1:
                div = QFrame()
                div.setObjectName("divider")
                div.setFixedHeight(1)
                self.apps_card_layout.addWidget(div)

    def _on_store_changed(self) -> None:
        if not self.isVisible():
            self._dirty = True
            return
        self._refresh(force=False)

    def _refresh(self, force: bool = False) -> None:
        if not force and not self.isVisible():
            self._dirty = True
            return
        self._dirty = False
        t = current_theme()
        theme_changed = self._applied_theme_dark != t.dark
        self._applied_theme_dark = t.dark

        if [r.target_app for r in self._app_rows] != self.store.apps:
            self._rebuild_app_rows()

        if theme_changed:
            self.container.setStyleSheet(
                f"""
                QFrame#popoverContainer {{
                    background: {t.window_bg};
                    border: 1px solid {t.window_border};
                    border-radius: 14px;
                }}
                QFrame#appsCard {{
                    background: {t.card_bg};
                    border: 1px solid {t.card_border};
                    border-radius: 11px;
                }}
                QFrame#divider {{
                    background: {t.divider};
                    border: none;
                }}
                QLabel {{
                    background: transparent;
                    border: none;
                }}
                """
            )
            self.title_lbl.setStyleSheet(f"color: {t.text_primary};")
            self.header_status_lbl.setStyleSheet(f"color: {t.text_secondary};")

            small_icon_btn_css = f"""
                QPushButton {{
                    background: transparent;
                    border: none;
                    border-radius: 6px;
                    padding: 0;
                }}
                QPushButton:hover {{
                    background: {t.card_hover};
                }}
            """
            self.refresh_btn.setStyleSheet(small_icon_btn_css)
            self.refresh_btn.setIcon(QIcon(draw_vector_pixmap("refresh", 13, t.q_text_secondary)))
            self.hide_btn.setStyleSheet(small_icon_btn_css)
            self.hide_btn.setIcon(QIcon(draw_vector_pixmap("close", 11, t.q_text_secondary)))

            self.rtl_tile.setStyleSheet(
                f"""
                QFrame#actionTile {{
                    background: {t.card_bg};
                    border: 1px solid {t.card_border};
                    border-radius: 10px;
                }}
                QFrame#actionTile:hover {{ background: {t.card_hover}; }}
                """
            )
            self.rtl_title_lbl.setStyleSheet(
                f"color: {t.text_primary}; font-size: 12px; font-weight: 600;"
            )

            footer_btn_css = f"""
                QPushButton {{
                    background: transparent;
                    color: {t.text_secondary};
                    border: none;
                    border-radius: 6px;
                    padding: 4px 7px;
                    font-size: 11.5px;
                    font-weight: 500;
                }}
                QPushButton:hover {{
                    background: {t.card_hover};
                    color: {t.text_primary};
                }}
            """
            self.settings_btn.setStyleSheet(footer_btn_css)
            self.settings_btn.setIcon(QIcon(draw_vector_pixmap("sliders", 13, t.q_text_secondary)))
            self.quit_btn.setStyleSheet(footer_btn_css)
            self.quit_btn.setIcon(QIcon(draw_vector_pixmap("power", 13, t.q_text_secondary)))
            self.credit_lbl.setStyleSheet(f"color: {t.text_tertiary}; font-size: 9.5px;")

        active_cnt = self.store.active_app_count
        self.header_dot.setStyleSheet(
            f"background: {t.green if active_cnt > 0 else t.text_tertiary}; border: none; border-radius: 3px;"
        )
        self.header_status_lbl.setText(f"{active_cnt} فعال" if active_cnt > 0 else "آماده")

        for row in self._app_rows:
            row.refresh(t)

        # Apply tile
        apply_disabled = self.store.is_any_busy or not self.store.active_enabled_apps
        self.apply_tile.set_card_enabled(not apply_disabled)
        self.apply_tile.setStyleSheet(
            f"""
            QFrame#actionTile {{
                background: {t.card_bg};
                border: 1px solid {t.card_border};
                border-radius: 10px;
            }}
            QFrame#actionTile:hover {{
                background: {t.card_hover if not apply_disabled else t.card_bg};
            }}
            """
        )
        self.apply_icon_lbl.setStyleSheet(
            f"background: {t.circle_btn_bg}; border: none; border-radius: 13px;"
        )
        bolt_color = QColor(t.q_text_primary)
        if apply_disabled:
            bolt_color.setAlpha(110)
        self.apply_icon_lbl.setPixmap(draw_vector_pixmap("bolt", 13, bolt_color))
        self.apply_title_lbl.setText("در حال اجرا…" if self.store.busy else "اعمال و اجرا")
        self.apply_title_lbl.setStyleSheet(
            f"color: {t.text_tertiary if apply_disabled else t.text_primary}; font-size: 12px; font-weight: 600;"
        )
        self.apply_sub_lbl.setStyleSheet(
            f"color: {t.text_tertiary if apply_disabled else t.text_secondary}; font-size: 10px;"
        )

        # RTL toggle tile dynamic state
        self.rtl_icon_lbl.setStyleSheet(
            f"background: {t.green_bg if self.store.rtl else t.circle_btn_bg}; border: none; border-radius: 13px;"
        )
        self.rtl_icon_lbl.setPixmap(
            draw_vector_pixmap("rtl", 13, t.q_green if self.store.rtl else t.q_text_secondary)
        )
        self.rtl_sub_lbl.setText("فعال" if self.store.rtl else "خاموش")
        self.rtl_sub_lbl.setStyleSheet(
            f"color: {t.green if self.store.rtl else t.text_secondary}; font-size: 10px;"
        )
        self.adjustSize()

    def _refresh_update_banner(self) -> None:
        t = current_theme()
        rel = self.store.available_release
        if self.store.update_state is UpdateState.AVAILABLE and rel is not None:
            self.update_banner.setStyleSheet(
                f"QFrame#updateBanner {{ background: {t.blue_bg}; border: 1px solid {t.blue_border}; border-radius: 9px; }}"
            )
            self.ub_dot.setStyleSheet(f"background: {t.blue}; border: none; border-radius: 3px;")
            self.ub_text.setText(f"نسخه v{rel.version} منتشر شد")
            self.ub_text.setStyleSheet(f"color: {t.text_primary}; font-size: 11px; font-weight: 500;")
            self.ub_dl_btn.setStyleSheet(
                f"QPushButton {{ background: {t.blue}; color: #FFFFFF; border: none; border-radius: 6px; padding: 2px 9px; font-size: 10.5px; font-weight: 600; }}"
            )
            self.ub_close_btn.setStyleSheet("QPushButton { background: transparent; border: none; padding: 0; }")
            self.ub_close_btn.setIcon(QIcon(draw_vector_pixmap("close", 10, t.q_text_secondary)))
            self.update_banner.show()
        else:
            self.update_banner.hide()
        self.adjustSize()

    def open_settings(self) -> None:
        if self._settings_dialog is None:
            self._settings_dialog = SettingsDialog(self.store)
        self._settings_dialog.show()
        self._settings_dialog.raise_()
        self._settings_dialog.activateWindow()

    def show_near_tray_or_corner(self, tray: Optional[QSystemTrayIcon] = None) -> None:
        self.store.refresh_apps(emit=False)
        self._refresh(force=True)
        self.store.trigger_tick(force_probe=True)
        self.adjustSize()
        screen = QApplication.primaryScreen()
        if screen is not None:
            avail = screen.availableGeometry()
            pos = QPoint(avail.right() - self.width() - 16, avail.top() + 12)
            if tray is not None:
                geo = tray.geometry()
                if geo.isValid() and not geo.isNull():
                    x = max(avail.left() + 8, min(geo.center().x() - self.width() // 2, avail.right() - self.width() - 8))
                    y = geo.bottom() + 6 if geo.top() < avail.center().y() else geo.top() - self.height() - 6
                    pos = QPoint(x, max(avail.top() + 8, min(y, avail.bottom() - self.height() - 8)))
            self.move(pos)
        self.show()
        self.raise_()
        self.activateWindow()

    def keyPressEvent(self, event) -> None:
        if event.key() == Qt.Key.Key_Escape:
            self.hide()
            event.accept()
            return
        super().keyPressEvent(event)

    def mousePressEvent(self, event) -> None:
        if event.button() == Qt.MouseButton.LeftButton:
            self._drag_offset = event.globalPosition().toPoint() - self.frameGeometry().topLeft()
            event.accept()

    def mouseMoveEvent(self, event) -> None:
        if self._drag_offset is not None and (event.buttons() & Qt.MouseButton.LeftButton):
            self.move(event.globalPosition().toPoint() - self._drag_offset)
            event.accept()

    def mouseReleaseEvent(self, event) -> None:
        self._drag_offset = None
        super().mouseReleaseEvent(event)


# MARK: - Tray Controller & Single Instance Application

_SOCKET_NAME = f"agent-rtl-{os.getuid()}"


class AgentRTLTrayApp:
    def __init__(self, start_minimized: bool = False) -> None:
        self.qapp = QApplication(sys.argv)
        self.qapp.setApplicationName("Agent RTL")
        self.qapp.setQuitOnLastWindowClosed(False)
        self._load_ui_font()

        icon = load_agent_rtl_icon(128)
        if icon is not None:
            self.qapp.setWindowIcon(QIcon(icon))

        self.store = Store()
        self.popover = PopoverWindow(self.store, on_quit=self.quit)

        self.tray = QSystemTrayIcon(create_tray_icon(light_foreground=True), self.qapp)
        self.tray.setToolTip("Agent RTL")
        self.tray_menu = QMenu()
        self.tray_menu.setLayoutDirection(Qt.LayoutDirection.RightToLeft)
        self._build_tray_menu()
        self.tray.setContextMenu(self.tray_menu)
        self.tray.activated.connect(self._on_tray_activated)
        self.tray.show()

        self.store.changed.connect(self._sync_tray_menu)
        self.store.start()

        self._server = QLocalServer(self.qapp)
        QLocalServer.removeServer(_SOCKET_NAME)
        if self._server.listen(_SOCKET_NAME):
            self._server.newConnection.connect(self._on_second_instance)

        if not start_minimized:
            QTimer.singleShot(50, lambda: self.popover.show_near_tray_or_corner(self.tray))

    def _load_ui_font(self) -> None:
        vazir = engine.resource_root() / "fonts" / "Vazirmatn.woff2"
        if vazir.is_file():
            fid = QFontDatabase.addApplicationFont(str(vazir))
            if fid >= 0:
                families = QFontDatabase.applicationFontFamilies(fid)
                if families:
                    font = QFont(families[0])
                    font.setPointSize(10)
                    self.qapp.setFont(font)
                    return
        font = QFont("Noto Kufi Arabic")
        font.setPointSize(10)
        self.qapp.setFont(font)

    def _build_tray_menu(self) -> None:
        self.act_show = QAction("نمایش / مخفی‌سازی پنجره", self.tray_menu)
        self.act_show.triggered.connect(self.toggle_popover)
        self.tray_menu.addAction(self.act_show)

        self.act_apply_all = QAction("اعمال و اجرای اپ‌های فعال", self.tray_menu)
        self.act_apply_all.triggered.connect(self.store.apply_all)
        self.tray_menu.addAction(self.act_apply_all)

        self.act_rtl = QAction("راست‌چین هوشمند", self.tray_menu)
        self.act_rtl.setCheckable(True)
        self.act_rtl.triggered.connect(self.store.toggle_rtl)
        self.tray_menu.addAction(self.act_rtl)

        self.tray_menu.addSeparator()

        self.act_settings = QAction("تنظیمات…", self.tray_menu)
        self.act_settings.triggered.connect(self.popover.open_settings)
        self.tray_menu.addAction(self.act_settings)

        self.act_quit = QAction("خروج", self.tray_menu)
        self.act_quit.triggered.connect(self.quit)
        self.tray_menu.addAction(self.act_quit)

        self._sync_tray_menu()

    def _sync_tray_menu(self) -> None:
        self.act_rtl.setChecked(self.store.rtl)
        self.act_apply_all.setEnabled(not self.store.is_any_busy and bool(self.store.active_enabled_apps))
        active_cnt = self.store.active_app_count
        self.tray.setToolTip(f"Agent RTL — {active_cnt} فعال" if active_cnt else "Agent RTL")

    def _on_tray_activated(self, reason: QSystemTrayIcon.ActivationReason) -> None:
        if reason in (
            QSystemTrayIcon.ActivationReason.Trigger,
            QSystemTrayIcon.ActivationReason.DoubleClick,
        ):
            self.toggle_popover()

    def toggle_popover(self) -> None:
        if self.popover.isVisible():
            self.popover.hide()
        else:
            self.popover.show_near_tray_or_corner(self.tray)

    def _on_second_instance(self) -> None:
        conn = self._server.nextPendingConnection()
        if conn is not None:
            conn.close()
        self.popover.show_near_tray_or_corner(self.tray)

    def quit(self) -> None:
        self.store.shutdown()
        self.tray.hide()
        self._server.close()
        QLocalServer.removeServer(_SOCKET_NAME)
        self.qapp.quit()

    def run(self) -> int:
        return self.qapp.exec()


def notify_existing_instance() -> bool:
    sock = QLocalSocket()
    sock.connectToServer(_SOCKET_NAME)
    if sock.waitForConnected(250):
        sock.disconnectFromServer()
        return True
    return False
