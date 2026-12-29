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