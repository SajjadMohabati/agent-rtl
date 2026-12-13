from __future__ import annotations

import argparse
import sys

from . import engine
from .engine import AppKind


def run_check(port: int) -> int:
    kind = next((k for k in AppKind if k.port == port), AppKind.ANTIGRAVITY)
    source = engine.build_source(kind, font="Vazirmatn", size=15, rtl=True)
    targets = engine.targets(port)
    if not targets:
        print(f"FAIL no page target on port {port}")
        return 1

    total = 0
    for t in targets:
        try:
            marked = engine.inject(t.ws, source)
        except Exception as exc:
            print(f"target {t.ws} -> ERROR {exc}")
            marked = -1
        else:
            print(f"target {t.ws} -> {marked} blocks")
        total += max(marked, 0)

    if total > 0:
        print(f"OK marked {total}")
        return 0
    print("FAIL nothing matched")
    return 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="agent-rtl", description="Agent RTL for Linux")
    parser.add_argument("--check", nargs="?", const=9222, type=int, help="Inject once into live DevTools port")
    parser.add_argument("--tray", "--minimized", dest="minimized", action="store_true", help="Start minimized in system tray")
    args = parser.parse_args(argv)

    if args.check is not None:
        return run_check(args.check)

    from .ui import AgentRTLTrayApp, notify_existing_instance

    if notify_existing_instance():
        return 0

    app = AgentRTLTrayApp(start_minimized=args.minimized)
    return app.run()


if __name__ == "__main__":
    raise SystemExit(main())
