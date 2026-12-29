import os, secrets, socket, subprocess, threading, tkinter as tk
from tkinter import scrolledtext
from typing import Literal
import uvicorn
from fastapi import FastAPI, Header, HTTPException
from pydantic import BaseModel

PORT = 8765
FREEFALL_BIN = os.environ.get("FREEFALL_BIN", "freefall")
PAIR_TOKEN = os.environ.get("FREEFALL_BRIDGE_TOKEN") or secrets.token_hex(4).upper()
CommandName = Literal["open_app", "click", "type_text", "scroll", "stop", "status", "confirm"]

class VoiceCommand(BaseModel):
    command: CommandName
    target: str | None = None
    transcript: str

def get_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except OSError:
        return "127.0.0.1"

class FreefallDesktopApp:
    def __init__(self, root: tk.Tk) -> None:
        self.root = root
        self.root.title("Freefall Windows Companion")
        self.root.geometry("560x420")
        self.server = None
        self.api = FastAPI(title="Freefall Windows Voice Bridge")
        self._routes()
        self._ui()

    def _routes(self) -> None:
        @self.api.get("/v1/health")
        def health(): return {"status": "ok"}

        @self.api.post("/v1/command")
        def dispatch(payload: VoiceCommand, authorization: str | None = Header(default=None)):
            if authorization != f"Bearer {PAIR_TOKEN}":
                self.log(f"[REJECTED 401] {payload.transcript}")
                raise HTTPException(status_code=401, detail="Invalid pairing token")
            self.log(f"[CMD] {payload.command} | {payload.transcript}")
            if payload.command == "stop":
                self._bg([FREEFALL_BIN, "stop"])
                return {"accepted": True, "action": "stop"}
            if payload.command == "status":
                try:
                    p = subprocess.run([FREEFALL_BIN, "status"], capture_output=True, text=True, timeout=5, check=False)
                    out = p.stdout.strip() or p.stderr.strip() or "idle"
                except FileNotFoundError:
                    out = "freefall CLI not found on PATH"
                self.log(f"[STATUS] {out}")
                return {"accepted": True, "output": out}
            self._bg([FREEFALL_BIN, "run", "--text", payload.transcript])
            return {"accepted": True, "action": payload.command}

    def _bg(self, args):
        def run():
            try: subprocess.Popen(args, shell=False)
            except FileNotFoundError: self.log(f"[ERROR] '{FREEFALL_BIN}' not found on PATH.")
        threading.Thread(target=run, daemon=True).start()

    def _ui(self) -> None:
        ip = get_lan_ip()
        tk.Label(self.root, text=f"Server URL: http://{ip}:{PORT}", font=("Segoe UI", 11, "bold")).pack(pady=(12, 2))
        tk.Label(self.root, text=f"Pairing Token: {PAIR_TOKEN}", font=("Consolas", 12, "bold"), fg="#0066cc").pack(pady=(0, 8))
        f = tk.Frame(self.root); f.pack(pady=4)
        self.start_btn = tk.Button(f, text="Start Server", width=15, command=self.start_server); self.start_btn.pack(side=tk.LEFT, padx=6)
        self.stop_btn = tk.Button(f, text="Stop Server", width=15, state=tk.DISABLED, command=self.stop_server); self.stop_btn.pack(side=tk.LEFT, padx=6)
        self.log_box = scrolledtext.ScrolledText(self.root, height=16, state=tk.DISABLED, font=("Consolas", 9))
        self.log_box.pack(fill=tk.BOTH, expand=True, padx=12, pady=10)
        self.log("Ready. Click 'Start Server'.")

    def log(self, msg: str) -> None:
        def append():
            self.log_box.configure(state=tk.NORMAL)
            self.log_box.insert(tk.END, msg + "\n")
            self.log_box.see(tk.END)
            self.log_box.configure(state=tk.DISABLED)
        self.root.after(0, append)

    def start_server(self) -> None:
        cfg = uvicorn.Config(self.api, host="0.0.0.0", port=PORT, log_level="warning")
        self.server = uvicorn.Server(cfg)
        threading.Thread(target=self.server.run, daemon=True).start()
        self.start_btn.configure(state=tk.DISABLED); self.stop_btn.configure(state=tk.NORMAL)
        self.log(f"[STARTED] Listening on http://{get_lan_ip()}:{PORT}")

    def stop_server(self) -> None:
        if self.server: self.server.should_exit = True
        self.start_btn.configure(state=tk.NORMAL); self.stop_btn.configure(state=tk.DISABLED)
        self.log("[STOPPED]")

if __name__ == "__main__":
    root = tk.Tk()
    FreefallDesktopApp(root)
    root.mainloop()
