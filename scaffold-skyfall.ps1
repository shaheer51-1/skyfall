# scaffold-skyfall.ps1
Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$Root = (Get-Location).Path
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-RepoFile {
    param(
        [Parameter(Mandatory = $true)][string]$RelativePath,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $FullPath = Join-Path $Root $RelativePath
    $ParentDir = Split-Path -Parent $FullPath
    if (-not (Test-Path -LiteralPath $ParentDir)) {
        New-Item -ItemType Directory -Path $ParentDir -Force | Out-Null
    }
    $Normalized = ($Content -replace "`r`n", "`n").TrimStart("`n") -replace "`n", "`r`n"
    [System.IO.File]::WriteAllText($FullPath, $Normalized,$Utf8NoBom)
    Write-Host "Wrote $RelativePath"
}

Write-RepoFile "windows-agent/requirements.txt" @'
fastapi>=0.115.0
uvicorn>=0.30.0
pydantic>=2.7.0
httpx>=0.27.0
websockets>=12.0
mss>=9.0.1
pyautogui>=0.9.54
pystray>=0.19.5
Pillow>=10.3.0
'@

Write-RepoFile "windows-agent/SkyfallAgent.spec" @'
# -*- mode: python ; coding: utf-8 -*-

from PyInstaller.utils.hooks import collect_all

block_cipher = None

uvicorn_datas, uvicorn_binaries, uvicorn_hiddenimports = collect_all("uvicorn")
fastapi_datas, fastapi_binaries, fastapi_hiddenimports = collect_all("fastapi")

hiddenimports = sorted(
    set(
        uvicorn_hiddenimports
        + fastapi_hiddenimports
        + [
            "pystray._win32",
            "PIL._tkinter_finder",
            "mss.windows",
            "pyautogui",
            "httpx",
            "server",
            "planner",
            "actuator",
        ]
    )
)

datas = [("app", "app")] + uvicorn_datas + fastapi_datas
binaries = uvicorn_binaries + fastapi_binaries

a = Analysis(
    ["app/tray.py"],
    pathex=["app"],
    binaries=binaries,
    datas=datas,
    hiddenimports=hiddenimports,
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    win_no_prefer_redirects=False,
    win_private_assemblies=False,
    cipher=block_cipher,
    noarchive=False,
)

pyz = PYZ(a.pure, a.zipped_data, cipher=block_cipher)

exe = EXE(
    pyz,
    a.scripts,
    [],
    exclude_binaries=True,
    name="SkyfallAgent",
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    console=False,
    disable_windowed_traceback=False,
)

coll = COLLECT(
    exe,
    a.binaries,
    a.zipfiles,
    a.datas,
    strip=False,
    upx=True,
    upx_exclude=[],
    name="SkyfallAgent",
)
'@

Write-RepoFile "windows-agent/installer/setup.iss" @'
#define MyAppName "Skyfall Agent"
#define MyAppVersion "1.0.0"
#define MyAppPublisher "Skyfall OSS"
#define MyAppExeName "SkyfallAgent.exe"

[Setup]
AppId={{8F5E3B6E-4A9F-4C2E-9D6A-7A1E0C4B2D11}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher={#MyAppPublisher}
DefaultDirName={autopf}\SkyfallAgent
DefaultGroupName={#MyAppName}
OutputDir=..\..\release
OutputBaseFilename=SkyfallAgent-Setup-{#MyAppVersion}
Compression=lzma2/ultra64
SolidCompression=yes
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
CloseApplications=yes
RestartApplications=no
WizardStyle=modern

[Files]
Source: "..\..\windows-agent\dist\SkyfallAgent\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"
Name: "{group}\Uninstall {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\{#MyAppExeName}"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional icons:"

[Run]
Filename: "{app}\{#MyAppExeName}"; Description: "Launch {#MyAppName}"; Flags: nowait postinstall skipifsilent
'@

Write-RepoFile "windows-agent/app/actuator.py" @'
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
'@

Write-RepoFile "windows-agent/app/planner.py" @'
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
'@

Write-RepoFile "windows-agent/app/server.py" @'
from __future__ import annotations

import asyncio
import os
import secrets
import time
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from typing import Any

from fastapi import FastAPI, Header, HTTPException, Query, WebSocket, WebSocketDisconnect
from fastapi.responses import Response
from pydantic import BaseModel

from actuator import Action, capture_screen_png, execute_action
from planner import PlannerConfig, VisionPlannerLoop

PAIR_TTL_SECONDS = 120


@dataclass
class PendingPair:
    code: str
    expires_at: float


@dataclass
class PairingStore:
    pending: PendingPair | None = None
    sessions: dict[str, str] = field(default_factory=dict)
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)

    async def issue_code(self) -> PendingPair:
        async with self.lock:
            code = f"{secrets.randbelow(1_000_000):06d}"
            self.pending = PendingPair(code=code, expires_at=time.time() + PAIR_TTL_SECONDS)
            return self.pending

    async def verify_code(self, code: str, device_name: str) -> str:
        async with self.lock:
            now = time.time()
            if not self.pending or now > self.pending.expires_at:
                raise HTTPException(status_code=401, detail="Pairing code expired")
            if not secrets.compare_digest(self.pending.code, code.strip()):
                raise HTTPException(status_code=401, detail="Invalid pairing code")
            self.pending = None
            token = secrets.token_urlsafe(32)
            self.sessions[token] = device_name.strip() or "Android Remote"
            return token

    def is_valid(self, token: str | None) -> bool:
        return bool(token and token in self.sessions)


class PairVerifyRequest(BaseModel):
    code: str
    device_name: str = "Android Remote"


class ClientMessage(BaseModel):
    type: str
    payload: dict[str, Any] = {}


class Hub:
    def __init__(self) -> None:
        self.clients: set[WebSocket] = set()
        self.pending_risky: Action | None = None
        self.stop_event = asyncio.Event()
        self.confirm_event = asyncio.Event()
        self.awaiting_planner_confirm = False
        self.planner_task: asyncio.Task[str] | None = None

    async def broadcast(self, event: dict[str, Any]) -> None:
        dead: list[WebSocket] = []
        for ws in list(self.clients):
            try:
                await ws.send_json(event)
            except Exception:
                dead.append(ws)
        for ws in dead:
            self.clients.discard(ws)

    async def broadcast_talkback(self, message: str, interrupt: bool = False) -> None:
        await self.broadcast({"type": "talkback", "message": message, "interrupt": interrupt})

    async def request_planner_confirm(self, action: Action, prompt: str) -> bool:
        self.confirm_event.clear()
        self.awaiting_planner_confirm = True
        await self.broadcast_talkback(prompt, interrupt=True)
        await self.broadcast({"type": "needs_confirmation", "action": action.type})
        try:
            await self.confirm_event.wait()
            return not self.stop_event.is_set()
        finally:
            self.awaiting_planner_confirm = False

    async def stop_all(self) -> None:
        self.stop_event.set()
        self.pending_risky = None
        self.confirm_event.set()
        if self.planner_task and not self.planner_task.done():
            self.planner_task.cancel()
            try:
                await self.planner_task
            except asyncio.CancelledError:
                pass
        self.planner_task = None
        await self.broadcast_talkback("Emergency stop engaged.", interrupt=True)


store = PairingStore()
hub = Hub()


@asynccontextmanager
async def lifespan(_: FastAPI):
    yield
    await hub.stop_all()


app = FastAPI(title="Skyfall Windows Control Plane", version="1.0.0", lifespan=lifespan)


def require_bearer(authorization: str | None = Header(default=None)) -> str:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Missing Bearer token")
    token = authorization.removeprefix("Bearer ").strip()
    if not store.is_valid(token):
        raise HTTPException(status_code=403, detail="Invalid session token")
    return token


@app.post("/pair/start")
async def pair_start() -> dict[str, Any]:
    pending = await store.issue_code()
    print(f"[SKYFALL PAIR CODE] {pending.code} (expires in {PAIR_TTL_SECONDS}s)")
    return {"expires_in": PAIR_TTL_SECONDS, "hint": "Check Windows agent tray/console for 6-digit code"}


@app.post("/pair/verify")
async def pair_verify(req: PairVerifyRequest) -> dict[str, str]:
    token = await store.verify_code(req.code, req.device_name)
    await hub.broadcast_talkback(f"Paired with {req.device_name}.", interrupt=True)
    return {"session_token": token}


@app.get("/health")
async def health(authorization: str | None = Header(default=None)) -> dict[str, Any]:
    if authorization:
        require_bearer(authorization)
    planner_running = bool(hub.planner_task and not hub.planner_task.done())
    return {
        "status": "ok",
        "paired_devices": len(store.sessions),
        "connected_sockets": len(hub.clients),
        "planner_running": planner_running,
        "awaiting_confirm": hub.awaiting_planner_confirm or hub.pending_risky is not None,
    }


@app.get("/screen.png")
async def screen_png(authorization: str | None = Header(default=None)):
    require_bearer(authorization)
    png = await asyncio.to_thread(capture_screen_png)
    return Response(content=png, media_type="image/png")


@app.websocket("/ws")
async def ws_endpoint(websocket: WebSocket, token: str = Query(default="")) -> None:
    if not store.is_valid(token):
        await websocket.close(code=4401)
        return

    await websocket.accept()
    hub.clients.add(websocket)
    await websocket.send_json(
        {"type": "talkback", "message": "Connected to Skyfall Windows agent.", "interrupt": False}
    )

    try:
        while True:
            raw = await websocket.receive_json()
            msg = ClientMessage.model_validate(raw)

            if msg.type == "ping":
                await websocket.send_json({"type": "pong"})
                continue

            if msg.type == "stop":
                await hub.stop_all()
                continue

            if msg.type == "confirm":
                if hub.awaiting_planner_confirm:
                    hub.confirm_event.set()
                    await websocket.send_json({"type": "result", "status": "planner_confirmed"})
                    continue
                if not hub.pending_risky:
                    await hub.broadcast_talkback("No risky action waiting for confirmation.", interrupt=False)
                    continue
                action = hub.pending_risky
                action.risky = False
                hub.pending_risky = None
                result = await execute_action(action, lambda m: hub.broadcast_talkback(m, interrupt=False))
                await websocket.send_json({"type": "result", "status": result})
                continue

            if msg.type == "goal":
                goal = str(msg.payload.get("goal", "")).strip()
                if not goal:
                    await websocket.send_json({"type": "result", "status": "empty_goal"})
                    continue
                if hub.planner_task and not hub.planner_task.done():
                    await websocket.send_json({"type": "result", "status": "planner_already_running"})
                    continue

                hub.stop_event.clear()
                cfg = PlannerConfig(dry_run=bool(msg.payload.get("dry_run", False)))
                loop = VisionPlannerLoop(
                    cfg=cfg,
                    announce=hub.broadcast_talkback,
                    request_confirm=hub.request_planner_confirm,
                    stop_event=hub.stop_event,
                )

                async def _runner(target_goal: str) -> str:
                    outcome = await loop.run(target_goal)
                    await hub.broadcast({"type": "result", "status": f"goal:{outcome}"})
                    return outcome

                hub.planner_task = asyncio.create_task(_runner(goal))
                await websocket.send_json({"type": "result", "status": "goal_started"})
                continue

            if msg.type == "action":
                hub.stop_event.clear()
                action = Action(**msg.payload)
                if action.risky:
                    hub.pending_risky = action
                    await hub.broadcast_talkback(
                        f"Confirmation required for {action.type}. Say confirm to proceed.",
                        interrupt=True,
                    )
                    await websocket.send_json({"type": "needs_confirmation", "action": action.type})
                    continue

                result = await execute_action(action, lambda m: hub.broadcast_talkback(m, interrupt=False))
                await websocket.send_json({"type": "result", "status": result})
    except WebSocketDisconnect:
        pass
    finally:
        hub.clients.discard(websocket)


if __name__ == "__main__":
    import uvicorn

    host = os.getenv("SKYFALL_HOST", "0.0.0.0")
    port = int(os.getenv("SKYFALL_PORT", "8765"))
    uvicorn.run(app, host=host, port=port, log_level="info")
'@

Write-RepoFile "windows-agent/app/tray.py" @'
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
'@

Write-RepoFile "windows-agent/tests/smoke_test.py" @'
from __future__ import annotations

import argparse
import asyncio
import json
import sys
import httpx
import websockets


async def run_smoke(base_url: str, code: str | None, device_name: str, goal: str, dry_run: bool) -> int:
    base = base_url.rstrip("/")
    ws_base = base.replace("https://", "wss://").replace("http://", "ws://")

    async with httpx.AsyncClient(timeout=10.0) as client:
        health = await client.get(f"{base}/health")
        health.raise_for_status()
        print("[OK] /health:", health.json())

        if not code:
            start = await client.post(f"{base}/pair/start")
            start.raise_for_status()
            print("[PAIR] Requested new 6-digit code:", start.json())
            code = input("Enter 6-digit code from Windows tray/dialog: ").strip()

        verify = await client.post(
            f"{base}/pair/verify",
            json={"code": code, "device_name": device_name},
        )
        verify.raise_for_status()
        token = verify.json()["session_token"]
        print("[OK] Paired; received session token.")

        screen = await client.get(f"{base}/screen.png", headers={"Authorization": f"Bearer {token}"})
        screen.raise_for_status()
        print(f"[OK] /screen.png returned {len(screen.content)} bytes.")

    ws_url = f"{ws_base}/ws?token={token}"
    async with websockets.connect(ws_url, ping_interval=20) as ws:
        print("[OK] WebSocket connected.")

        async def recv_until(target_types: set[str], timeout_s: float = 8.0) -> list[dict]:
            seen: list[dict] = []
            deadline = asyncio.get_running_loop().time() + timeout_s
            while True:
                remaining = deadline - asyncio.get_running_loop().time()
                if remaining <= 0:
                    break
                raw = await asyncio.wait_for(ws.recv(), timeout=remaining)
                msg = json.loads(raw)
                seen.append(msg)
                print("[EVENT]", msg)
                if msg.get("type") in target_types:
                    break
            return seen

        await recv_until({"talkback"}, timeout_s=3.0)
        await ws.send(json.dumps({"type": "ping", "payload": {}}))
        await recv_until({"pong"}, timeout_s=3.0)

        risky_action = {
            "type": "action",
            "payload": {"type": "click", "x": 10, "y": 10, "risky": True},
        }
        await ws.send(json.dumps(risky_action))
        await recv_until({"needs_confirmation"}, timeout_s=3.0)

        await ws.send(json.dumps({"type": "stop", "payload": {}}))
        await recv_until({"talkback"}, timeout_s=3.0)

        if goal:
            await ws.send(
                json.dumps(
                    {
                        "type": "goal",
                        "payload": {"goal": goal, "dry_run": dry_run},
                    }
                )
            )
            await recv_until({"result"}, timeout_s=15.0)

    print("[PASS] Skyfall smoke test completed.")
    return 0


def main() -> None:
    parser = argparse.ArgumentParser(description="Skyfall Windows agent smoke test")
    parser.add_argument("--url", default="[http://127.0.0.1:8765](http://127.0.0.1:8765)")
    parser.add_argument("--code", default=None)
    parser.add_argument("--device", default="SmokeTest-CLI")
    parser.add_argument("--goal", default="")
    parser.add_argument("--live", action="store_true")
    args = parser.parse_args()

    try:
        rc = asyncio.run(
            run_smoke(
                base_url=args.url,
                code=args.code,
                device_name=args.device,
                goal=args.goal,
                dry_run=not args.live,
            )
        )
    except Exception as exc:
        print(f"[FAIL] {exc}", file=sys.stderr)
        rc = 1
    sys.exit(rc)


if __name__ == "__main__":
    main()
'@

Write-RepoFile "android-remote/app/build.gradle.kts" @'
plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.skyfall.remote"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.skyfall.remote"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "1.0.0"
    }

    buildFeatures {
        compose = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.02.00"))
    implementation("androidx.activity:activity-compose:1.10.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-tooling-preview")

    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.8.1")
    implementation("androidx.security:security-crypto:1.1.0")
}
'@

Write-RepoFile "android-remote/app/src/main/AndroidManifest.xml" @'
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="[http://schemas.android.com/apk/res/android](http://schemas.android.com/apk/res/android)">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.RECORD_AUDIO" />

    <application
        android:allowBackup="false"
        android:label="Skyfall Remote"
        android:supportsRtl="true"
        android:usesCleartextTraffic="true">

        <activity
            android:name=".MainActivity"
            android:exported="true">
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
            </intent-filter>
        </activity>

        <service
            android:name=".SkyfallAccessibilityService"
            android:exported="false"
            android:permission="android.permission.BIND_ACCESSIBILITY_SERVICE">
            <intent-filter>
                <action android:name="android.accessibilityservice.AccessibilityService" />
            </intent-filter>
            <meta-data
                android:name="android.accessibilityservice"
                android:resource="@xml/skyfall_accessibility_service" />
        </service>
    </application>
</manifest>
'@

Write-RepoFile "android-remote/app/src/main/res/xml/skyfall_accessibility_service.xml" @'
<accessibility-service xmlns:android="[http://schemas.android.com/apk/res/android](http://schemas.android.com/apk/res/android)"
    android:accessibilityEventTypes="typeAnnouncement"
    android:accessibilityFeedbackType="feedbackSpoken"
    android:accessibilityFlags="flagReportViewIds"
    android:canRetrieveWindowContent="true"
    android:notificationTimeout="100" />
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/TalkBackBridge.kt" @'
package com.skyfall.remote

import android.content.Context
import android.os.Bundle
import android.speech.tts.TextToSpeech
import java.util.Locale
import java.util.UUID

class TalkBackBridge(context: Context) {
    private var ready = false
    private val tts: TextToSpeech = TextToSpeech(context.applicationContext) { status ->
        ready = status == TextToSpeech.SUCCESS
        if (ready) {
            tts.language = Locale.getDefault()
        }
    }

    fun speak(message: String, interrupt: Boolean = false) {
        if (!ready || message.isBlank()) return
        val mode = if (interrupt) TextToSpeech.QUEUE_FLUSH else TextToSpeech.QUEUE_ADD
        val params = Bundle().apply {
            putFloat(TextToSpeech.Engine.KEY_PARAM_VOLUME, 1.0f)
        }
        tts.speak(message, mode, params, UUID.randomUUID().toString())
    }

    fun announce(message: String, interrupt: Boolean = false) {
        if (message.isBlank()) return
        speak(message, interrupt = interrupt)
        SkyfallAccessibilityService.instance?.announce(message)
    }

    fun stop() {
        if (ready) tts.stop()
    }

    fun shutdown() {
        tts.stop()
        tts.shutdown()
    }
}
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/SkyfallAccessibilityService.kt" @'
package com.skyfall.remote

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

class SkyfallAccessibilityService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) = Unit

    override fun onInterrupt() = Unit

    override fun onDestroy() {
        if (instance === this) instance = null
        super.onDestroy()
    }

    fun announce(message: String) {
        val root: AccessibilityNodeInfo? = rootInActiveWindow
        if (root != null) {
            val event = AccessibilityEvent.obtain(AccessibilityEvent.TYPE_ANNOUNCEMENT).apply {
                text.add(message)
                className = javaClass.name
                packageName = packageName
            }
            sendAccessibilityEvent(event)
            root.recycle()
        }
    }

    companion object {
        @Volatile
        var instance: SkyfallAccessibilityService? = null
            private set
    }
}
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/TokenStore.kt" @'
package com.skyfall.remote

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey

class TokenStore(context: Context) {
    private val prefs: SharedPreferences by lazy {
        val appContext = context.applicationContext
        val masterKey = MasterKey.Builder(appContext)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()

        EncryptedSharedPreferences.create(
            appContext,
            PREFS_NAME,
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_GCM,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    }

    fun saveSession(hostUrl: String, token: String) {
        prefs.edit()
            .putString(KEY_HOST_URL, hostUrl.trim())
            .putString(KEY_SESSION_TOKEN, token.trim())
            .apply()
    }

    fun loadHostUrl(defaultUrl: String = "[http://192.168.1.50:8765](http://192.168.1.50:8765)"): String =
        prefs.getString(KEY_HOST_URL, defaultUrl) ?: defaultUrl

    fun loadToken(): String = prefs.getString(KEY_SESSION_TOKEN, "") ?: ""

    fun clearSession() {
        prefs.edit().remove(KEY_SESSION_TOKEN).apply()
    }

    private companion object {
        const val PREFS_NAME = "skyfall_secure_prefs"
        const val KEY_HOST_URL = "host_url"
        const val KEY_SESSION_TOKEN = "session_token"
    }
}
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/VoiceCommandController.kt" @'
package com.skyfall.remote

import android.content.Context
import android.content.Intent
import android.os.Bundle
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import java.util.Locale

sealed interface VoiceOutcome {
    data class Listening(val active: Boolean) : VoiceOutcome
    data class Transcript(val text: String) : VoiceOutcome
    data class Error(val message: String) : VoiceOutcome
}

class VoiceCommandController(
    private val context: Context,
    private val talkBack: TalkBackBridge,
    private val onOutcome: (VoiceOutcome) -> Unit
) {
    private var recognizer: SpeechRecognizer? = null

    fun isAvailable(): Boolean = SpeechRecognizer.isRecognitionAvailable(context)

    fun startListening(languageTag: String = Locale.getDefault().toLanguageTag()) {
        if (!isAvailable()) {
            onOutcome(VoiceOutcome.Error("Speech recognizer unavailable on this device"))
            return
        }

        talkBack.stop()
        destroyRecognizer()

        val sr = SpeechRecognizer.createSpeechRecognizer(context).apply {
            setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {
                    onOutcome(VoiceOutcome.Listening(true))
                }

                override fun onBeginningOfSpeech() = Unit
                override fun onRmsChanged(rmsdB: Float) = Unit
                override fun onBufferReceived(buffer: ByteArray?) = Unit

                override fun onEndOfSpeech() {
                    onOutcome(VoiceOutcome.Listening(false))
                }

                override fun onError(error: Int) {
                    onOutcome(VoiceOutcome.Listening(false))
                    onOutcome(VoiceOutcome.Error(errorCodeToMessage(error)))
                }

                override fun onResults(results: Bundle?) {
                    onOutcome(VoiceOutcome.Listening(false))
                    val matches = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    val top = matches?.firstOrNull()?.trim().orEmpty()
                    if (top.isNotEmpty()) {
                        onOutcome(VoiceOutcome.Transcript(top))
                    } else {
                        onOutcome(VoiceOutcome.Error("No speech detected"))
                    }
                }

                override fun onPartialResults(partialResults: Bundle?) = Unit
                override fun onEvent(eventType: Int, params: Bundle?) = Unit
            })
        }

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, languageTag)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        }

        recognizer = sr
        sr.startListening(intent)
    }

    fun stopListening() {
        recognizer?.stopListening()
        onOutcome(VoiceOutcome.Listening(false))
    }

    fun destroy() {
        destroyRecognizer()
    }

    private fun destroyRecognizer() {
        recognizer?.destroy()
        recognizer = null
    }

    private fun errorCodeToMessage(code: Int): String = when (code) {
        SpeechRecognizer.ERROR_AUDIO -> "Audio recording error"
        SpeechRecognizer.ERROR_CLIENT -> "Client recognition error"
        SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "Microphone permission required"
        SpeechRecognizer.ERROR_NETWORK -> "Network error during recognition"
        SpeechRecognizer.ERROR_NO_MATCH -> "Didn't catch that"
        SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "Recognizer busy"
        SpeechRecognizer.ERROR_SERVER -> "Speech server error"
        SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "Listening timed out"
        else -> "Recognition error ($code)"
    }
}
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/SkyfallClient.kt" @'
package com.skyfall.remote

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import java.util.concurrent.TimeUnit

sealed interface AgentEvent {
    data class ConnectionChanged(val connected: Boolean, val detail: String) : AgentEvent
    data class TalkBack(val message: String, val interrupt: Boolean) : AgentEvent
    data class NeedsConfirmation(val action: String) : AgentEvent
    data class Result(val status: String) : AgentEvent
}

class SkyfallClient(
    private val scope: CoroutineScope,
    private val onEvent: (AgentEvent) -> Unit
) {
    private val http = OkHttpClient.Builder()
        .readTimeout(0, TimeUnit.MILLISECONDS)
        .pingInterval(20, TimeUnit.SECONDS)
        .build()

    private var socket: WebSocket? = null

    suspend fun requestPairCode(baseUrl: String): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val req = Request.Builder()
                .url("${baseUrl.trimEnd('/')}/pair/start")
                .post("{}".toRequestBody("application/json".toMediaType()))
                .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) error("Pair start failed: ${resp.code}")
                val json = JSONObject(resp.body?.string().orEmpty())
                json.optString("hint", "Check Windows console/tray for 6-digit code")
            }
        }
    }

    suspend fun verifyPairCode(
        baseUrl: String,
        code: String,
        deviceName: String
    ): Result<String> = withContext(Dispatchers.IO) {
        runCatching {
            val bodyJson = JSONObject()
                .put("code", code.trim())
                .put("device_name", deviceName.trim().ifEmpty { "Android Remote" })
            val req = Request.Builder()
                .url("${baseUrl.trimEnd('/')}/pair/verify")
                .post(bodyJson.toString().toRequestBody("application/json".toMediaType()))
                .build()
            http.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) error("Pair verify failed: ${resp.code}")
                val json = JSONObject(resp.body?.string().orEmpty())
                json.getString("session_token")
            }
        }
    }

    fun connect(baseUrl: String, token: String) {
        disconnect()
        val wsUrl = baseUrl.trimEnd('/')
            .replace("https://", "wss://")
            .replace("http://", "ws://") + "/ws?token=$token"

        val request = Request.Builder().url(wsUrl).build()
        socket = http.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(true, "Connected"))
                }
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                val json = runCatching { JSONObject(text) }.getOrNull() ?: return
                val event = when (json.optString("type")) {
                    "talkback" -> AgentEvent.TalkBack(
                        message = json.optString("message"),
                        interrupt = json.optBoolean("interrupt", false)
                    )
                    "needs_confirmation" -> AgentEvent.NeedsConfirmation(
                        action = json.optString("action", "risky action")
                    )
                    "result" -> AgentEvent.Result(
                        status = json.optString("status", "done")
                    )
                    else -> return
                }
                scope.launch(Dispatchers.Main) { onEvent(event) }
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(false, "Closed ($code)"))
                }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                scope.launch(Dispatchers.Main) {
                    onEvent(AgentEvent.ConnectionChanged(false, t.message ?: "Socket error"))
                }
            }
        })
    }

    fun sendAction(type: String, x: Int = 0, y: Int = 0, text: String = "", risky: Boolean = false) {
        val payload = JSONObject()
            .put("type", type)
            .put("x", x)
            .put("y", y)
            .put("text", text)
            .put("risky", risky)
        sendJson(JSONObject().put("type", "action").put("payload", payload))
    }

    fun sendGoal(goal: String, dryRun: Boolean = true) {
        val payload = JSONObject()
            .put("goal", goal)
            .put("dry_run", dryRun)
        sendJson(JSONObject().put("type", "goal").put("payload", payload))
    }

    fun sendConfirm() = sendJson(JSONObject().put("type", "confirm"))

    fun sendStop() = sendJson(JSONObject().put("type", "stop"))

    fun disconnect() {
        socket?.close(1000, "User disconnect")
        socket = null
    }

    private fun sendJson(obj: JSONObject) {
        socket?.send(obj.toString())
    }
}
'@

Write-RepoFile "android-remote/app/src/main/java/com/skyfall/remote/MainActivity.kt" @'
package com.skyfall.remote

import android.Manifest
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private lateinit var talkBack: TalkBackBridge

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        talkBack = TalkBackBridge(this)

        setContent {
            MaterialTheme {
                SkyfallRemoteScreen(
                    talkBack = talkBack,
                    onOpenAccessibilitySettings = {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    }
                )
            }
        }
    }

    override fun onDestroy() {
        talkBack.shutdown()
        super.onDestroy()
    }
}

@Composable
private fun SkyfallRemoteScreen(
    talkBack: TalkBackBridge,
    onOpenAccessibilitySettings: () -> Unit
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val tokenStore = remember { TokenStore(context) }

    var hostUrl by remember { mutableStateOf("[http://192.168.1.50:8765](http://192.168.1.50:8765)") }
    var pairCode by remember { mutableStateOf("") }
    var sessionToken by remember { mutableStateOf("") }
    var status by remember { mutableStateOf("Disconnected") }
    var pendingRisky by remember { mutableStateOf<String?>(null) }
    var commandText by remember { mutableStateOf("") }
    var isListening by remember { mutableStateOf(false) }
    val logs = remember { mutableStateListOf<String>() }

    val client = remember {
        SkyfallClient(scope) { event ->
            when (event) {
                is AgentEvent.ConnectionChanged -> {
                    status = event.detail
                    logs.add(0, "Socket: ${event.detail}")
                }
                is AgentEvent.TalkBack -> {
                    logs.add(0, "TB: ${event.message}")
                    talkBack.announce(event.message, interrupt = event.interrupt)
                }
                is AgentEvent.NeedsConfirmation -> {
                    pendingRisky = event.action
                    val msg = "Confirm ${event.action}?"
                    logs.add(0, msg)
                    talkBack.announce(msg, interrupt = true)
                }
                is AgentEvent.Result -> logs.add(0, "Result: ${event.status}")
            }
        }
    }

    val voiceController = remember {
        VoiceCommandController(context, talkBack) { outcome ->
            when (outcome) {
                is VoiceOutcome.Listening -> isListening = outcome.active
                is VoiceOutcome.Error -> {
                    logs.add(0, "Voice: ${outcome.message}")
                    talkBack.announce(outcome.message, interrupt = false)
                }
                is VoiceOutcome.Transcript -> {
                    val clean = outcome.text.trim()
                    logs.add(0, "Heard: \"$clean\"")
                    when (clean.lowercase()) {
                        "stop", "abort", "cancel" -> {
                            pendingRisky = null
                            talkBack.stop()
                            client.sendStop()
                        }
                        "confirm", "yes", "proceed" -> {
                            if (pendingRisky != null) {
                                client.sendConfirm()
                                pendingRisky = null
                            } else {
                                talkBack.announce("Nothing waiting for confirmation.", interrupt = false)
                            }
                        }
                        else -> client.sendGoal(goal = clean, dryRun = true)
                    }
                }
            }
        }
    }

    val micPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission()
    ) { granted ->
        if (granted) voiceController.startListening()
        else logs.add(0, "Voice: Microphone permission denied")
    }

    LaunchedEffect(Unit) {
        val savedHost = tokenStore.loadHostUrl(hostUrl)
        val savedToken = tokenStore.loadToken()
        hostUrl = savedHost
        if (savedToken.isNotBlank()) {
            sessionToken = savedToken
            client.connect(savedHost, savedToken)
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            voiceController.destroy()
            client.disconnect()
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .padding(16.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        Text(
            text = "Status: $status",
            style = MaterialTheme.typography.titleMedium,
            modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
        )

        OutlinedTextField(
            value = hostUrl,
            onValueChange = { hostUrl = it },
            label = { Text("Windows Agent URL") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(onClick = {
                scope.launch {
                    client.requestPairCode(hostUrl)
                        .onSuccess { hint -> logs.add(0, hint) }
                        .onFailure { err -> logs.add(0, "Pair start error: ${err.message}") }
                }
            }) { Text("Request Code") }

            OutlinedButton(onClick = onOpenAccessibilitySettings) {
                Text("TalkBack Service")
            }
        }

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedTextField(
                value = pairCode,
                onValueChange = { pairCode = it },
                label = { Text("6-Digit Code") },
                singleLine = true,
                modifier = Modifier.weight(1f)
            )
            Button(onClick = {
                scope.launch {
                    val name = "${Build.MANUFACTURER} ${Build.MODEL}"
                    client.verifyPairCode(hostUrl, pairCode, name)
                        .onSuccess { token ->
                            sessionToken = token
                            tokenStore.saveSession(hostUrl, token)
                            client.connect(hostUrl, token)
                        }
                        .onFailure { err -> logs.add(0, "Verify failed: ${err.message}") }
                }
            }) { Text("Pair & Connect") }
        }

        if (pendingRisky != null) {
            Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(12.dp),
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text("Confirm ${pendingRisky}?", modifier = Modifier.weight(1f))
                    Button(onClick = {
                        client.sendConfirm()
                        pendingRisky = null
                    }) { Text("Confirm") }
                }
            }
        }

        OutlinedTextField(
            value = commandText,
            onValueChange = { commandText = it },
            label = { Text("Goal or text for Windows") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth()
        )

        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Button(
                enabled = sessionToken.isNotBlank(),
                onClick = {
                    client.sendGoal(goal = commandText, dryRun = true)
                    commandText = ""
                }
            ) { Text("Run Goal") }

            OutlinedButton(
                enabled = sessionToken.isNotBlank(),
                onClick = {
                    if (isListening) voiceController.stopListening()
                    else micPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
                }
            ) { Text(if (isListening) "Listening..." else "Mic") }

            Button(
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
                onClick = {
                    pendingRisky = null
                    talkBack.stop()
                    client.sendStop()
                }
            ) { Text("STOP") }
        }

        HorizontalDivider()

        LazyColumn(modifier = Modifier.fillMaxSize()) {
            items(logs) { line ->
                Text(text = line, style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(vertical = 2.dp))
            }
        }
    }
}
'@

Write-RepoFile ".github/workflows/release.yml" @'
name: Skyfall v1.0 Release

on:
  push:
    tags:
      - "v*"
  workflow_dispatch:

permissions:
  contents: write

jobs:
  windows-release:
    runs-on: windows-latest
    steps:
      - uses: actions/checkout@v4

      - name: Set up Python 3.12
        uses: actions/setup-python@v5
        with:
          python-version: "3.12"
          cache: "pip"

      - name: Install dependencies & PyInstaller
        shell: pwsh
        run: |
          python -m pip install --upgrade pip
          pip install -r windows-agent/requirements.txt "pyinstaller>=6.22.0,<7.0.0"

      - name: Build frozen SkyfallAgent
        working-directory: windows-agent
        shell: pwsh
        run: |
          pyinstaller --noconfirm --clean SkyfallAgent.spec

      - name: Install Inno Setup
        shell: pwsh
        run: |
          if (-not (Get-Command iscc.exe -ErrorAction SilentlyContinue)) {
            choco install innosetup --no-progress -y
          }

      - name: Compile installer EXE
        shell: pwsh
        run: |
          $iscc = "C:\Program Files (x86)\Inno Setup 6\ISCC.exe"
          if (-not (Test-Path $iscc)) { $iscc = "iscc.exe" }
          & $iscc windows-agent/installer/setup.iss

      - name: Upload Windows installer artifact
        uses: actions/upload-artifact@v4
        with:
          name: windows-installer
          path: release/SkyfallAgent-Setup-*.exe

  android-release:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Set up JDK 17
        uses: actions/setup-java@v4
        with:
          distribution: "temurin"
          java-version: "17"

      - name: Set up Android SDK
        uses: android-actions/setup-android@v4

      - name: Decode optional signing keystore
        if: ${{ secrets.ANDROID_KEYSTORE_BASE64 != '' }}
        env:
          ANDROID_KEYSTORE_BASE64: ${{ secrets.ANDROID_KEYSTORE_BASE64 }}
        run: |
          echo "$ANDROID_KEYSTORE_BASE64" | base64 -d > android-remote/release.keystore

      - name: Build Android APK
        working-directory: android-remote
        env:
          KEYSTORE_PASSWORD: ${{ secrets.KEYSTORE_PASSWORD }}
          KEY_ALIAS: ${{ secrets.KEY_ALIAS }}
          KEY_PASSWORD: ${{ secrets.KEY_PASSWORD }}
        run: |
          chmod +x gradlew
          if [ -f release.keystore ]; then
            ./gradlew --no-daemon assembleRelease
          else
            ./gradlew --no-daemon assembleDebug
          fi

      - name: Upload Android APK artifact
        uses: actions/upload-artifact@v4
        with:
          name: android-apk
          path: android-remote/app/build/outputs/apk/**/*.apk

  publish:
    if: startsWith(github.ref, 'refs/tags/v')
    needs: [windows-release, android-release]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/download-artifact@v4
        with:
          path: dist-artifacts

      - name: Generate SHA-256 checksums
        run: |
          mkdir -p release-assets
          find dist-artifacts -type f \( -name "*.exe" -o -name "*.apk" \) -exec cp {} release-assets/ \;
          (cd release-assets && sha256sum * > SHA256SUMS.txt)

      - name: Create GitHub Release
        env:
          GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          TAG_NAME: ${{ github.ref_name }}
        run: |
          gh release create "$TAG_NAME" release-assets/* \
            --title "Skyfall $TAG_NAME" \
            --generate-notes
'@

Write-Host "Scaffold complete under $Root"