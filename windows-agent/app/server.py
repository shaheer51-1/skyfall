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