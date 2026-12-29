from __future__ import annotations

import asyncio
import ctypes
import os
import threading
from typing import Any

import pystray
import uvicorn
from PIL import Image, ImageDraw

from server import PAIR_TTL_SECONDS, app, store

_server_loop: asyncio.AbstractEventLoop | None = None
_loop_ready = threading.Event()


def _make_icon() -> Image.Image:
    img = Image.new("RGB", (64, 64), color=(24, 28, 36))
    draw = ImageDraw.Draw(img)
    draw.ellipse((14, 14, 50, 50), fill=(56, 189, 248))
    return img


def _show_pair_dialog(code: str, ttl_seconds: int) -> None:
    def _popup() -> None:
        title = "Skyfall Agent - Pairing Code"
        body = (
            f"Enter this 6-digit code in the Android APK:\n\n"
            f"    {code}\n\n"
            f"Expires in {ttl_seconds} seconds."
        )
        ctypes.windll.user32.MessageBoxW(0, body, title, 0x00040040)

    threading.Thread(target=_popup, daemon=True).start()


def _run_server() -> None:
    config = uvicorn.Config(
        app,
        host=os.getenv("SKYFALL_HOST", "0.0.0.0"),
        port=int(os.getenv("SKYFALL_PORT", "8765")),
        log_level="warning",
    )
    server = uvicorn.Server(config)

    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)

    global _server_loop
    _server_loop = loop
    _loop_ready.set()

    try:
        loop.run_until_complete(server.serve())
    finally:
        loop.close()


def _issue_pair_code_on_server_loop() -> Any:
    if not _loop_ready.wait(timeout=5.0) or _server_loop is None:
        raise RuntimeError("Server event loop is not ready yet.")
    future = asyncio.run_coroutine_threadsafe(store.issue_code(), _server_loop)
    return future.result(timeout=5.0)


def main() -> None:
    server_thread = threading.Thread(target=_run_server, daemon=True)
    server_thread.start()

    def on_pair(icon: pystray.Icon, _item: Any) -> None:
        try:
            pending = _issue_pair_code_on_server_loop()
        except Exception as exc:
            _show_pair_dialog(f"ERR: {exc}", 0)
            return

        msg = f"Code {pending.code} (expires in {PAIR_TTL_SECONDS}s)"
        print(f"[SKYFALL PAIR CODE] {msg}")
        try:
            icon.notify(msg, "Skyfall Pairing Code")
        except Exception:
            pass
        _show_pair_dialog(pending.code, PAIR_TTL_SECONDS)

    def on_quit(icon: pystray.Icon, _item: Any) -> None:
        icon.stop()
        os._exit(0)

    icon = pystray.Icon(
        "SkyfallAgent",
        _make_icon(),
        "Skyfall Windows Agent",
        menu=pystray.Menu(
            pystray.MenuItem("Generate 6-Digit Pair Code", on_pair),
            pystray.MenuItem("Quit", on_quit),
        ),
    )
    icon.run()


if __name__ == "__main__":
    main()