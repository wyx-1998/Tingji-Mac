import os
import subprocess
from pathlib import Path
from unittest import mock

import pytest

from app import audio, main, storage


def test_replace_with_retry_recovers_from_transient_permission_error(tmp_path):
    src = tmp_path / "src.tmp"
    dst = tmp_path / "dst.json"
    src.write_text('{"ok": true}', encoding="utf-8")
    dst.write_text('{"old": true}', encoding="utf-8")

    real_replace = Path.replace
    calls = {"n": 0}

    def flaky_replace(self, target):
        calls["n"] += 1
        if calls["n"] < 3:
            raise PermissionError("simulated Windows Defender file lock")
        return real_replace(self, target)

    with mock.patch.object(Path, "replace", flaky_replace):
        storage._replace_with_retry(src, dst, retries=5, delay=0.001)

    assert calls["n"] == 3
    assert dst.read_text(encoding="utf-8") == '{"ok": true}'


def test_resolve_tool_falls_back_to_bundled_bin(tmp_path):
    fake_root = tmp_path
    bin_dir = fake_root / "bin"
    bin_dir.mkdir()
    ext = ".exe" if os.name == "nt" else ""
    fake_ffmpeg = bin_dir / f"ffmpeg{ext}"
    fake_ffmpeg.write_bytes(b"fake")

    with mock.patch("shutil.which", return_value=None), \
         mock.patch.object(audio, "_PROJECT_ROOT", fake_root):
        found = audio._resolve_tool("ffmpeg")
    assert found == str(fake_ffmpeg)


def test_subprocess_kwargs_hides_console_on_windows():
    with mock.patch.object(audio.os, "name", "nt"):
        kw = audio._subprocess_kwargs()
    assert "creationflags" in kw
    assert kw["creationflags"] == getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)


def test_who_uses_port_windows_netstat_parser():
    sample = (
        "\nActive Connections\n\n"
        "  Proto  Local Address          Foreign Address        State           PID\n"
        "  TCP    0.0.0.0:8000           0.0.0.0:0              LISTENING       12345\n"
        "  TCP    127.0.0.1:8000         0.0.0.0:0              ESTABLISHED     99999\n"
        "  TCP    0.0.0.0:8001           0.0.0.0:0              LISTENING       54321\n"
    )
    fake_res = mock.MagicMock(stdout=sample)
    with mock.patch.object(main.os, "name", "nt"), \
         mock.patch("subprocess.run", return_value=fake_res) as run_mock:
        res = main._who_uses_port(8000)
    assert run_mock.called
    assert res == "TCP 0.0.0.0:8000 LISTENING PID=12345"


def test_frontend_bridge_supports_webview2_and_win_caption():
    root = Path(__file__).resolve().parent.parent
    common_js = (root / "static" / "common.js").read_text(encoding="utf-8")
    live_js = (root / "static" / "live.js").read_text(encoding="utf-8")
    style_css = (root / "static" / "style.css").read_text(encoding="utf-8")

    assert "window.chrome.webview.postMessage" in common_js
    assert "window.yajiBridge" in common_js
    assert "injectWinCaptionControls" in common_js
    assert "yajiBridge.postAudio" in live_js
    assert "body.tingji-native.yaji-win .top-chrome" in style_css
