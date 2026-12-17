import json
import os
import platform
import shutil
import subprocess
from pathlib import Path

_PROJECT_ROOT = Path(__file__).resolve().parent.parent


def _resolve_tool(name: str) -> str | None:
    """Resolve ffmpeg/ffprobe from PATH first, then bundled bin/ folders."""
    if shutil.which(name):
        return name
    ext = ".exe" if os.name == "nt" else ""
    for rel in ("bin", "windows-widget/bin"):
        cand = _PROJECT_ROOT / rel / f"{name}{ext}"
        if cand.is_file():
            return str(cand)
    return None


def _subprocess_kwargs() -> dict:
    if os.name == "nt":
        return {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)}
    return {}


def ensure_ffmpeg() -> None:
    if not _resolve_tool("ffmpeg") or not _resolve_tool("ffprobe"):
        system = platform.system()
        hint = {
            "Darwin": "brew install ffmpeg",
            "Linux": "sudo apt install ffmpeg  # or: sudo dnf install ffmpeg",
            "Windows": "winget install Gyan.FFmpeg  # or put ffmpeg.exe & ffprobe.exe in ./bin/",
        }.get(system, "install ffmpeg via your package manager")
        raise RuntimeError(f"ffmpeg/ffprobe not found. {hint}")


def convert_to_wav(src: str, dst: str) -> None:
    ensure_ffmpeg()
    ffmpeg_bin = _resolve_tool("ffmpeg") or "ffmpeg"
    cmd = [
        ffmpeg_bin, "-y", "-i", src,
        "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
        dst,
    ]
    subprocess.run(cmd, check=True, capture_output=True, **_subprocess_kwargs())


def get_duration_ms(path: str) -> int:
    ensure_ffmpeg()
    ffprobe_bin = _resolve_tool("ffprobe") or "ffprobe"
    cmd = [
        ffprobe_bin, "-v", "quiet", "-print_format", "json",
        "-show_streams", path,
    ]
    out = subprocess.run(cmd, check=True, capture_output=True, text=True, **_subprocess_kwargs()).stdout
    info = json.loads(out)
    duration_s = float(info["streams"][0]["duration"])
    return int(duration_s * 1000)
