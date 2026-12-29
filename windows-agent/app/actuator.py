from __future__ import annotations

from dataclasses import dataclass
from typing import Awaitable, Callable

import mss
import pyautogui

pyautogui.FAILSAFE = True
pyautogui.PAUSE = 0.05


@dataclass
class Action:
    type: str
    x: int = 0
    y: int = 0
    text: str = ""
    keys: list[str] | None = None
    amount: int = 0
    risky: bool = False


def capture_screen_png() -> bytes:
    with mss.mss() as sct:
        monitor = sct.monitors[1]
        raw = sct.grab(monitor)
        return mss.tools.to_png(raw.rgb, raw.size)


async def execute_action(
    action: Action,
    send_talkback: Callable[[str], Awaitable[None]],
) -> str:
    if action.risky:
        await send_talkback(f"Confirmation required for {action.type}. Say confirm to proceed.")
        return "pending_confirmation"

    if action.type == "click":
        pyautogui.click(action.x, action.y)
        msg = f"Clicked {action.x}, {action.y}"
    elif action.type == "type":
        pyautogui.write(action.text, interval=0.02)
        msg = "Typed requested text"
    elif action.type == "hotkey" and action.keys:
        pyautogui.hotkey(*action.keys)
        msg = f"Pressed {'+'.join(action.keys)}"
    elif action.type == "scroll":
        pyautogui.scroll(action.amount)
        msg = f"Scrolled {action.amount}"
    else:
        msg = f"Ignored unknown action: {action.type}"

    await send_talkback(msg)
    return msg