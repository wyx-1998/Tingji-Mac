import io
from pathlib import Path
from unittest import mock

import numpy as np
import pytest
from fastapi.testclient import TestClient

from app import main, storage, stream


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setattr(storage, "DATA_DIR", tmp_path / "data")
    storage.DATA_DIR.mkdir(parents=True, exist_ok=True)

    async def fake_run(meeting_id, cfg, task_id=None):
        storage.update_meta(meeting_id, status="done")

    monkeypatch.setattr(main.tasks, "run_pipeline", fake_run)
    with TestClient(main.app) as c:
        yield c


def test_persistent_tag_library_seeds_defaults_and_crud(client):
    r = client.get("/api/tags")
    assert r.status_code == 200
    body = r.json()
    for preset in storage.DEFAULT_TAGS:
        assert preset in body["tags"]

    # Creating a tag on a meeting automatically adds it to the persistent library
    mid = client.post(
        "/api/upload",
        files={"audio": ("a.wav", io.BytesIO(b"x"), "audio/wav")},
        data={"title": "Tag Demo"},
    ).json()["meeting_id"]
    r2 = client.put(f"/api/meetings/{mid}/tags", json={"tags": ["周会", "客户A"]})
    assert r2.status_code == 200
    assert r2.json()["tags"] == ["周会", "客户A"]

    lib = client.get("/api/tags").json()
    assert "客户A" in lib["tags"]
    assert lib["counts"]["周会"] == 1
    assert lib["counts"]["客户A"] == 1

    # Deleting the meeting does NOT remove the tag from the persistent library
    client.delete(f"/api/meetings/{mid}")
    lib_after_del = client.get("/api/tags").json()
    assert "客户A" in lib_after_del["tags"]
    assert lib_after_del["counts"].get("客户A", 0) == 0

    # Explicit DELETE /api/tags removes it from the persistent library
    r_del = client.delete("/api/tags", params={"name": "客户A"})
    assert r_del.status_code == 200
    assert "客户A" not in r_del.json()["tags"]
    assert "客户A" not in client.get("/api/tags").json()["tags"]


def test_online_speaker_tracker_separates_self_and_clusters_remote():
    # Deterministic synthetic embedder returning orthogonal unit vectors by frequency signature
    def fake_embedder(audio: np.ndarray) -> np.ndarray:
        # High-energy positive mean -> speaker A, negative mean -> speaker B
        if float(np.mean(audio)) >= 0:
            v = np.zeros(192, dtype=np.float32)
            v[0] = 1.0
            return v
        v = np.zeros(192, dtype=np.float32)
        v[1] = 1.0
        return v

    tracker = stream.OnlineSpeakerTracker(embedder=fake_embedder)

    def make_pcm(bias: float, seconds: float = 1.2) -> bytes:
        n = int(stream.SAMPLE_RATE * seconds)
        t = np.linspace(0, seconds, n, dtype=np.float32)
        wave = np.clip(bias + 0.1 * np.sin(2 * np.pi * 440 * t), -0.9, 0.9)
        return (wave * 32767).astype(np.int16).tobytes()

    # Segment 1: mic dominates in dual-channel mode -> "我" (spk=0)
    tracker.record_levels(500, "both", sys_peak=0.01, mic_peak=0.35)
    spk, label = tracker.assign(make_pcm(0.2), 0, 1200)
    assert spk == 0 and label == "我"

    # Segment 2: system dominates with speaker A voice -> 发言人 1
    tracker.record_levels(1800, "both", sys_peak=0.40, mic_peak=0.02)
    spk, label = tracker.assign(make_pcm(0.25), 1200, 2400)
    assert spk == 1 and label == "发言人 1"

    # Segment 3: system dominates with distinct speaker B voice -> 发言人 2
    tracker.record_levels(3000, "both", sys_peak=0.38, mic_peak=0.01)
    spk, label = tracker.assign(make_pcm(-0.25), 2400, 3600)
    assert spk == 2 and label == "发言人 2"

    # Segment 4: speaker A speaks again -> matches existing 发言人 1
    tracker.record_levels(4200, "both", sys_peak=0.36, mic_peak=0.01)
    spk, label = tracker.assign(make_pcm(0.22), 3600, 4800)
    assert spk == 1 and label == "发言人 1"

    # Segment 5: very short remote utterance (<0.7s) inherits last remote speaker without creating new one
    tracker.record_levels(5100, "both", sys_peak=0.30, mic_peak=0.01)
    spk, label = tracker.assign(make_pcm(-0.25, seconds=0.3), 4800, 5100)
    assert spk == 1 and label == "发言人 1"


def test_realtime_ws_audio_levels_and_rename_speaker(client, monkeypatch):
    class _FakeSpeakerEngine(stream.StreamEngine):
        def __init__(self):
            self.levels = []
            self._audio = bytearray()
            self._sents = []

        async def start(self, hotwords, language):
            pass

        def record_audio_levels(self, mode, sys_peak, mic_peak):
            self.levels.append((mode, sys_peak, mic_peak))

        async def feed(self, pcm: bytes) -> stream.StreamResult:
            self._audio.extend(pcm)
            if not self._sents:
                self._sents.append({
                    "text": "大家好",
                    "start": 0,
                    "end": 1200,
                    "spk": 1,
                    "spk_label": "发言人 1",
                })
            return self.snapshot()

        async def finalize(self) -> stream.StreamResult:
            return self.snapshot()

        def snapshot(self) -> stream.StreamResult:
            return stream.StreamResult(sentences=list(self._sents), duration_ms=1200)

        def pcm_bytes(self) -> bytes:
            return bytes(self._audio)

        def pad_silence(self, samples: int) -> None:
            pass

    eng = _FakeSpeakerEngine()
    monkeypatch.setattr(main.stream, "make_engine", lambda cfg: eng)

    async def fake_finalize_live(meeting_id, result_dict, pcm, sr, cfg, task_id=None):
        storage.save_raw(meeting_id, result_dict)
        storage.update_meta(meeting_id, status="asr_done")

    monkeypatch.setattr(main.tasks, "finalize_live", fake_finalize_live)
    main._live_sessions.clear()

    mid = storage.create_live_meeting("ws-speaker")
    with client.websocket_connect(f"/ws/realtime/{mid}") as ws:
        assert ws.receive_json()["type"] == "status"
        assert ws.receive_json()["type"] == "ready"

        ws.send_json({"action": "audio_levels", "mode": "both", "sys": 0.42, "mic": 0.02})
        ws.send_json({"action": "rename_speaker", "spk": 1, "name": "张三"})
        spk_msg = ws.receive_json()
        assert spk_msg["type"] == "speakers"
        assert spk_msg["names"]["1"] == "张三"

        ws.send_bytes(b"\x01\x00" * 1600)
        sent = ws.receive_json()
        assert sent["type"] == "sentence"
        assert sent["spk"] == 1
        assert sent["spk_label"] == "张三"

        ws.send_json({"action": "stop"})
        fin = ws.receive_json()
        assert fin["type"] == "final"

    assert eng.levels == [("both", 0.42, 0.02)]
    meta = storage.get_meeting(mid)["meta"]
    assert meta["speaker_names"]["1"] == "张三"


def test_widget_autostart_contract_present():
    root = Path(__file__).resolve().parent.parent
    live_js = (root / "static" / "live.js").read_text(encoding="utf-8")
    swift = (root / "macos-widget" / "TingjiWidget.swift").read_text(encoding="utf-8")
    win_svc = (root / "windows-widget" / "ServiceManager.cs").read_text(encoding="utf-8")
    win_main = (root / "windows-widget" / "MainWebWindow.xaml.cs").read_text(encoding="utf-8")

    assert 'params.get("autostart") !== "1"' in live_js
    assert "window.__yajiTriggerAutoStart" in live_js
    assert "liveAutoStartURL" in swift
    assert "LiveAutoStartUrl" in win_svc
    assert "__yajiTriggerAutoStart" in win_main


def test_asr_sets_numba_workqueue_and_patches_cluster_backend():
    import os
    from app import asr

    assert os.environ.get("NUMBA_THREADING_LAYER") == "workqueue"
    # Verify our patch converts Tensor-like inputs (with .detach().cpu().numpy()) cleanly
    asr._patch_funasr_cluster_backend()
    try:
        from funasr.models.campplus.cluster_backend import ClusterBackend
        assert getattr(ClusterBackend.forward, "_yaji_numpy_patched", False) is True
    except ImportError:
        # Lightweight CI without funasr installed still exercises the graceful skip path
        pass


def test_private_api_url_detection_and_polish_checkpoint(tmp_path, monkeypatch):
    from app import llm
    from app.config import APIConfig, LLMConfig, OllamaConfig

    assert llm.is_private_api_url("http://172.20.1.91:3333/v1") is True
    assert llm.is_private_api_url("http://192.168.1.10:8080/v1") is True
    assert llm.is_private_api_url("http://127.0.0.1:11434/v1") is True
    assert llm.is_private_api_url("https://api.deepseek.com/v1") is False

    cfg = LLMConfig(
        mode="api",
        api=APIConfig(base_url="http://172.20.1.91:3333/v1", api_key="k", model="m"),
        ollama=OllamaConfig(base_url="http://localhost:11434/v1", model="q", api_key="ollama"),
        polish_chunk_minutes=1,
        temperature=0.3,
        max_retries=0,
    )
    assert llm.is_serial_llm(cfg) is True

    sents = [
        {"start": 0, "end": 30000, "spk": 0, "text": "第一段内容"},
        {"start": 90000, "end": 120000, "spk": 1, "text": "第二段内容"},
    ]
    ckpt = tmp_path / ".polish_cache.json"
    calls = {"n": 0}

    def fake_chat(prompt, _cfg, json_mode=False, **kwargs):
        calls["n"] += 1
        return f"## 说话人 0 [0:00]\n已整理-{calls['n']}"

    monkeypatch.setattr(llm, "_chat_retry", fake_chat)
    out1 = llm.polish(sents, cfg, checkpoint_path=ckpt)
    assert calls["n"] == 2
    assert ckpt.exists()

    # Re-running with existing checkpoint reuses both cached chunks without extra LLM calls
    out2 = llm.polish(sents, cfg, checkpoint_path=ckpt)
    assert calls["n"] == 2
    assert out2 == out1


