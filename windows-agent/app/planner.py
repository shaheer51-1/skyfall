from __future__ import annotations

import base64
import json
import os
import re
from dataclasses import dataclass
from typing import Any, Awaitable, Callable

import httpx
import mss

from actuator import Action, capture_screen_png, execute_action

RISKY_PATTERNS = re.compile(
    r"\b("
    r"delete|remove|erase|format|wipe|uninstall|purge|drop\s+table|"
    r"send|submit|publish|post|pay|checkout|purchase|transfer|wire|"
    r"shutdown|restart|log\s*off|sign\s*out|revoke|terminate|kill|"
    r"overwrite|replace\s+all|permanently"
    r")\b",
    re.IGNORECASE,
)

SYSTEM_PROMPT = """You are Skyfall, a Windows UI automation planner.
Given a user goal, recent step history, and a screenshot, return ONLY one JSON object:
{
  "done": false,
  "narration": "short spoken status for TalkBack",
  "action": {
    "type": "click" | "type" | "hotkey" | "scroll" | "wait",
    "x": 0,
    "y": 0,
    "text": "",
    "keys": [],
    "amount": 0,
    "risky": false
  }
}
Rules:
- Never wrap JSON in markdown fences.
- Set "risky": true for deleting files, sending messages/emails, payments, purchases, account/permission changes, or system power actions.
- Set "done": true when the goal is complete.
"""


@dataclass
class PlannerConfig:
    ollama_url: str = os.getenv("SKYFALL_OLLAMA_URL", "http://127.0.0.1:11434")
    ollama_model: str = os.getenv("SKYFALL_OLLAMA_MODEL", "qwen2.5vl:7b")
    gemini_api_key: str = os.getenv("GEMINI_API_KEY", "")
    gemini_model: str = os.getenv("SKYFALL_GEMINI_MODEL", "gemini-2.5-flash")
    max_steps: int = 12
    dry_run: bool = False
    timeout_s: float = 45.0


def _screen_dimensions() -> tuple[int, int]:
    with mss.mss() as sct:
        mon = sct.monitors[1]
        return int(mon["width"]), int(mon["height"])


def _extract_json(raw_text: str) -> dict[str, Any]:
    cleaned = raw_text.strip()
    if cleaned.startswith("```"):
        cleaned = re.sub(r"^```(?:json)?\s*|\s*```$", "", cleaned, flags=re.DOTALL)
    start = cleaned.find("{")
    end = cleaned.rfind("}")
    if start == -1 or end == -1:
        raise ValueError(f"Planner returned non-JSON output: {raw_text[:200]}")
    return json.loads(cleaned[start : end + 1])


def is_destructive_step(goal: str, narration: str, action: Action) -> bool:
    haystack = " ".join(
        [goal, narration, action.text or "", " ".join(action.keys or [])]
    )
    if RISKY_PATTERNS.search(haystack):
        return True
    if action.type == "hotkey" and action.keys:
        normalized = {k.lower() for k in action.keys}
        if {"alt", "f4"}.issubset(normalized) or {"ctrl", "alt", "del"}.issubset(normalized):
            return True
    return False


async def _call_ollama(png_bytes: bytes, prompt: str, cfg: PlannerConfig) -> str:
    payload = {
        "model": cfg.ollama_model,
        "stream": False,
        "format": "json",
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": prompt,
                "images": [base64.b64encode(png_bytes).decode("ascii")],
            },
        ],
    }
    async with httpx.AsyncClient(timeout=cfg.timeout_s) as client:
        resp = await client.post(f"{cfg.ollama_url.rstrip('/')}/api/chat", json=payload)
        resp.raise_for_status()
        data = resp.json()
        return data.get("message", {}).get("content", "")


async def _call_gemini_free(png_bytes: bytes, prompt: str, cfg: PlannerConfig) -> str:
    url = (
        f"[https://generativelanguage.googleapis.com/v1beta/models/](https://generativelanguage.googleapis.com/v1beta/models/)"
        f"{cfg.gemini_model}:generateContent?key={cfg.gemini_api_key}"
    )
    payload = {
        "systemInstruction": {"parts": [{"text": SYSTEM_PROMPT}]},
        "contents": [
            {
                "parts": [
                    {"text": prompt},
                    {
                        "inline_data": {
                            "mime_type": "image/png",
                            "data": base64.b64encode(png_bytes).decode("ascii"),
                        }
                    },
                ]
            }
        ],
        "generationConfig": {"responseMimeType": "application/json"},
    }
    async with httpx.AsyncClient(timeout=cfg.timeout_s) as client:
        resp = await client.post(url, json=payload)
        resp.raise_for_status()
        data = resp.json()
        candidates = data.get("candidates", [])
        if not candidates:
            return ""
        parts = candidates[0].get("content", {}).get("parts", [])
        return "".join(p.get("text", "") for p in parts)


async def plan_next_step(
    goal: str,
    history: list[str],
    png_bytes: bytes,
    width: int,
    height: int,
    cfg: PlannerConfig,
) -> tuple[bool, str, Action | None]:
    recent = "\n".join(f"- {item}" for item in history[-6:]) or "- none"
    prompt = (
        f"Goal: {goal}\n"
        f"Screen size: {width}x{height}\n"
        f"Recent steps:\n{recent}\n"
        "Choose the single next UI action."
    )

    try:
        raw = await _call_ollama(png_bytes, prompt, cfg)
    except Exception:
        if not cfg.gemini_api_key:
            raise
        raw = await _call_gemini_free(png_bytes, prompt, cfg)

    parsed = _extract_json(raw)
    done = bool(parsed.get("done", False))
    narration = str(parsed.get("narration", "")).strip()

    raw_action = parsed.get("action") or {}
    if done or not raw_action:
        return True, narration or "Goal complete.", None

    action_type = str(raw_action.get("type", "wait")).lower()
    if action_type == "wait":
        return False, narration or "Waiting for screen to update.", None

    x = max(0, min(width - 1, int(raw_action.get("x", 0))))
    y = max(0, min(height - 1, int(raw_action.get("y", 0))))
    keys_raw = raw_action.get("keys")
    keys = [str(k) for k in keys_raw] if isinstance(keys_raw, list) else None

    action = Action(
        type=action_type,
        x=x,
        y=y,
        text=str(raw_action.get("text", "")),
        keys=keys,
        amount=int(raw_action.get("amount", 0)),
        risky=bool(raw_action.get("risky", False)),
    )
    if is_destructive_step(goal, narration, action):
        action.risky = True

    return False, narration or f"Next action: {action.type}", action


class VisionPlannerLoop:
    def __init__(
        self,
        cfg: PlannerConfig,
        announce: Callable[[str, bool], Awaitable[None]],
        request_confirm: Callable[[Action, str], Awaitable[bool]],
        stop_event,
    ) -> None:
        self.cfg = cfg
        self.announce = announce
        self.request_confirm = request_confirm
        self.stop_event = stop_event

    async def run(self, goal: str) -> str:
        width, height = _screen_dimensions()
        history: list[str] = []

        await self.announce(f"Starting goal: {goal}", interrupt=True)

        for step in range(1, self.cfg.max_steps + 1):
            if self.stop_event.is_set():
                await self.announce("Planner stopped.", interrupt=True)
                return "stopped"

            png_bytes = await capture_screen_png_async()
            done, narration, action = await plan_next_step(goal, history, png_bytes, width, height, self.cfg)

            if done or action is None:
                msg = narration or "Goal completed."
                await self.announce(msg, interrupt=False)
                return "completed"

            if action.risky:
                prompt = f"Step {step}: {narration}. Destructive action detected. Confirm on Android to proceed."
                approved = await self.request_confirm(action, prompt)
                if not approved:
                    await self.announce("Action cancelled.", interrupt=True)
                    return "cancelled"
                action.risky = False

            if self.cfg.dry_run:
                summary = f"Dry run step {step}: {action.type} ({action.x}, {action.y})"
                history.append(summary)
                await self.announce(summary, interrupt=False)
                continue

            await self.announce(f"Step {step}: {narration}", interrupt=False)
            result = await execute_action(action, lambda m: self.announce(m, interrupt=False))
            history.append(f"{action.type}: {result}")

        await self.announce("Reached max planner steps without finishing.", interrupt=False)
        return "max_steps"


async def capture_screen_png_async() -> bytes:
    import asyncio
    return await asyncio.to_thread(capture_screen_png)