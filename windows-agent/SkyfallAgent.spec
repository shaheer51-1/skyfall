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