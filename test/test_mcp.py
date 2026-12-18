import json
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

from app import mcp_server, mcp_service, storage
from app.config import MCPConfig


@pytest.fixture()
def sample_meeting(tmp_path):
    storage.set_data_dir(str(tmp_path / "data"))
    mid = storage.create_live_meeting("Q4 产品评审会")
    storage.update_meta(
        mid,
        status="done",
        duration_ms=120000,
        spk_count=2,
        tags=["产品", "Q4"],
        speaker_names={"0": "张三", "1": "李四"},
        meeting_context="讨论 Q4 灰度发布节奏",
    )
    storage.save_raw(mid, {
        "text": "今天评审灰度发布方案。我同意下周二上线。",
        "sentences": [
            {"text": "今天评审灰度发布方案。", "start": 0, "end": 5000, "spk": 0},
            {"text": "我同意下周二上线。", "start": 6000, "end": 12000, "spk": 1},
            {"text": "李四负责回归测试。", "start": 13000, "end": 20000, "spk": 0},
        ],
        "spk_count": 2,
    })
    storage.save_processed(mid, "## 说话人 0 [0:00]\n今天评审灰度发布方案。\n\n## 说话人 1 [0:06]\n我同意下周二上线。")
    storage.save_summary_json(mid, {
        "summary": "说话人 0 和说话人 1 确认了 Q4 灰度发布时间。",
        "key_points": [{"text": "灰度发布定在下周二", "ts": [6.0]}],
        "decisions": [{"text": "下周二正式灰度上线", "ts": [6.0]}],
        "action_items": [{"text": "说话人 1 负责回归测试", "ts": [13.0]}],
        "open_questions": [{"text": "回滚阈值待确认"}],
    })
    storage.save_summary(mid, "## 概述\n\n说话人 0 和说话人 1 确认了 Q4 灰度发布时间。")
    storage.save_topics(mid, {
        "segments": [{"topic": "灰度发布节奏", "start": 0, "end": 20, "phase": "结论"}],
        "manual": False,
    })
    storage.save_notes(mid, [
        {"id": "n1", "anchor": {"type": "sentence", "idx": 1}, "text": "私密备忘：注意盯紧压测结果", "created_at": "2026-12-16T10:00:00", "updated_at": "2026-12-16T10:00:00"},
    ])
    return mid


def test_list_and_search_meetings(sample_meeting):
    res = mcp_service.list_meetings(keyword="评审", tag="产品")
    assert res["total"] == 1
    m = res["meetings"][0]
    assert m["id"] == sample_meeting
    assert m["speakers"] == ["张三", "李四"]
    assert m["has_summary"] is True and m["notes_count"] == 1

    hits = mcp_service.search_meetings(query="回归测试", scope="transcript", speaker="张三")
    assert hits["total_matches"] == 1
    assert hits["results"][0]["speaker"] == "张三"
    assert hits["results"][0]["sentence_idx"] == 2

    # 私密笔记绝不能被跨会议搜索搜出
    leak = mcp_service.search_meetings(query="私密备忘", scope="all")
    assert leak["total_matches"] == 0


def test_overview_participants_and_notes_privacy(sample_meeting):
    # 默认 expose_notes=False 时不暴露个人笔记
    ov = mcp_service.get_meeting_overview(
        meeting_id=sample_meeting, include_notes=True, policy=MCPConfig(expose_notes=False)
    )
    assert ov["notes"] is None
    assert "notes_blocked_reason" in ov
    assert ov["participants"][0]["name"] == "张三"
    assert ov["participants"][0]["sentence_count"] == 2
    assert "张三" in ov["summary"]["structured"]["summary"]
    assert "李四" in ov["summary"]["structured"]["action_items"][0]["text"]

    # 开启 expose_notes=True 后可读取锚定笔记
    ov2 = mcp_service.get_meeting_overview(
        meeting_id=sample_meeting, include_notes=True, policy=MCPConfig(expose_notes=True)
    )
    assert len(ov2["notes"]) == 1
    assert ov2["notes"][0]["anchor_ts"] == "0:06"

    with pytest.raises(mcp_service.MCPServiceError):
        mcp_service.get_meeting_notes(meeting_id=sample_meeting, policy=MCPConfig(expose_notes=False))


def test_transcript_filter_pagination_and_action_items(sample_meeting):
    page = mcp_service.get_meeting_transcript(
        meeting_id=sample_meeting, view="raw", speaker="李四", start_sec=5, end_sec=15, limit=10
    )
    assert page["total"] == 1
    assert page["sentences"][0]["speaker"] == "李四"
    assert page["has_more"] is False

    proc = mcp_service.get_meeting_transcript(meeting_id=sample_meeting, view="processed")
    assert "张三" in proc["content"] and "李四" in proc["content"]

    agg = mcp_service.get_meeting_action_items(tag="Q4")
    assert agg["meetings_count"] == 1
    assert agg["items"][0]["decisions"][0]["text"] == "下周二正式灰度上线"


def test_light_write_tools_and_write_guard(sample_meeting):
    # 关闭 allow_write 时全部拒绝
    ro = MCPConfig(expose_notes=False, allow_write=False)
    with pytest.raises(mcp_service.MCPServiceError):
        mcp_service.update_meeting_tags(meeting_id=sample_meeting, tags=["重点"], policy=ro)
    with pytest.raises(mcp_service.MCPServiceError):
        mcp_service.rename_meeting_speaker(meeting_id=sample_meeting, spk_id=0, name="王五", policy=ro)
    with pytest.raises(mcp_service.MCPServiceError):
        mcp_service.add_meeting_note(meeting_id=sample_meeting, text="测试", policy=ro)

    # 开启 allow_write 时正常落盘
    rw = MCPConfig(expose_notes=True, allow_write=True)
    t_res = mcp_service.update_meeting_tags(meeting_id=sample_meeting, tags=["重点"], mode="add", policy=rw)
    assert "重点" in t_res["tags"] and "产品" in t_res["tags"]

    s_res = mcp_service.rename_meeting_speaker(meeting_id=sample_meeting, spk_id=1, name="赵六", policy=rw)
    assert s_res["name"] == "赵六"

    n_res = mcp_service.add_meeting_note(meeting_id=sample_meeting, text="AI 追加跟进项", sentence_idx=0, policy=rw)
    assert n_res["ok"] is True
    assert n_res["note"]["anchor"] == {"type": "sentence", "idx": 0}
    assert len(storage.load_notes(sample_meeting)) == 2


def test_mcp_stdio_subprocess_end_to_end(tmp_path):
    """端到端起真实 python -m app.mcp_server 子进程，验证 JSON-RPC 2.0 握手、工具与资源。"""
    data_dir = tmp_path / "data"
    storage.set_data_dir(str(data_dir))
    mid = storage.create_live_meeting("端到端测试会议")
    storage.update_meta(mid, status="done", duration_ms=10000, spk_count=1, speaker_names={"0": "小伢"})
    storage.save_raw(mid, {
        "text": "这是一条测试字幕。",
        "sentences": [{"text": "这是一条测试字幕。", "start": 0, "end": 2000, "spk": 0}],
        "spk_count": 1,
    })
    storage.save_summary_json(mid, {
        "summary": "验证 MCP stdio 进程通信正常。",
        "decisions": [{"text": "采用零依赖本地 stdio MCP"}],
        "action_items": [],
        "open_questions": [],
    })

    cfg_path = tmp_path / "config.yaml"
    cfg_path.write_text(yaml.safe_dump({
        "asr": {"cache_dir": "./models", "hub": "ms", "batch_size_s": 300, "batch_size_threshold_s": 60, "hotword": ""},
        "llm": {
            "mode": "ollama",
            "api": {"base_url": "", "api_key": "", "model": ""},
            "ollama": {"base_url": "http://localhost:11434/v1", "model": "qwen2.5:7b", "api_key": "ollama"},
            "polish_chunk_minutes": 6, "temperature": 0.3, "max_retries": 1,
        },
        "server": {"host": "127.0.0.1", "port": 8000},
        "storage": {"data_dir": str(data_dir)},
        "mcp": {"expose_notes": False, "allow_write": True},
    }), encoding="utf-8")

    reqs = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "pytest", "version": "1.0"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_meetings", "arguments": {}}},
        {"jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": {"uri": f"yaji://meetings/{mid}/summary"}},
    ]
    proc = subprocess.run(
        [sys.executable, "-m", "app.mcp_server", "--config", str(cfg_path)],
        input="\n".join(json.dumps(r) for r in reqs) + "\n",
        capture_output=True,
        text=True,
        cwd=str(Path(__file__).resolve().parent.parent),
        timeout=15,
    )
    assert proc.returncode == 0, proc.stderr
    lines = [json.loads(l) for l in proc.stdout.splitlines() if l.strip()]
    assert [r["id"] for r in lines] == [1, 2, 3, 4]
    assert lines[0]["result"]["serverInfo"]["name"] == "yaji-meeting"
    assert len(lines[1]["result"]["tools"]) == 9
    listed = json.loads(lines[2]["result"]["content"][0]["text"])
    assert listed["total"] == 1 and listed["meetings"][0]["id"] == mid
    summary_md = lines[3]["result"]["contents"][0]["text"]
    assert "采用零依赖本地 stdio MCP" in summary_md


def test_mcp_uses_running_python_for_portable_runtime(tmp_path):
    from app.main import _mcp_python_path

    assert _mcp_python_path(tmp_path) == sys.executable
