"""Zero-dependency local stdio MCP server for 伢记 (yaji-meeting).

Run via:
    .venv/bin/python -m app.mcp_server

Protocol: Model Context Protocol (JSON-RPC 2.0 over newline-delimited stdio).
All logs go strictly to stderr; stdout carries only JSON-RPC frames.
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
from pathlib import Path
from typing import Any, Optional

from app import mcp_service

log = logging.getLogger("yaji.mcp")

SERVER_INFO = {
    "name": "yaji-meeting",
    "version": "0.8.2",
}

SUPPORTED_PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")

TOOL_DEFINITIONS: list[dict[str, Any]] = [
    {
        "name": "list_meetings",
        "description": "列出本地伢记会议记录（支持按关键词、标签、日期区间与状态筛选），返回轻量元信息、说话人名单与内容就绪状态。适合先定位目标 meeting_id。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "keyword": {"type": "string", "description": "按标题、标签或说话人姓名模糊筛选"},
                "tag": {"type": "string", "description": "按标签精确筛选"},
                "date_from": {"type": "string", "description": "起始日期（YYYY-MM-DD）"},
                "date_to": {"type": "string", "description": "截止日期（YYYY-MM-DD）"},
                "status": {"type": "string", "description": "按状态筛选（done / asr_done / error 等）"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "default": 20, "description": "返回条数上限"},
            },
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "search_meetings",
        "description": "跨多场会议全文搜索关键词（覆盖纪要、整理稿或逐字稿），返回带时间戳和说话人姓名的命中片段。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "要搜索的关键词"},
                "scope": {
                    "type": "string",
                    "enum": ["all", "summary", "transcript", "processed"],
                    "default": "all",
                    "description": "搜索范围",
                },
                "speaker": {"type": "string", "description": "按说话人姓名或编号筛选（仅逐字稿生效）"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
            "required": ["query"],
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "get_meeting_overview",
        "description": "读取单场会议全景信息：元信息、参会人员及发言时长占比、结构化纪要（概览/要点/决议/待办/待讨论）和议题时间轴。最省上下文，建议优先调用。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID（可从 list_meetings 获取）"},
                "include_notes": {
                    "type": "boolean",
                    "default": False,
                    "description": "是否同时附带个人笔记（需用户在设置中开启权限，默认 false）",
                },
            },
            "required": ["meeting_id"],
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "get_meeting_transcript",
        "description": "分页或按条件读取单场会议的逐字稿（raw）或润色整理稿（processed），支持按说话人、起止秒数、关键词过滤，避免一次拉取过多文本。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID"},
                "view": {
                    "type": "string",
                    "enum": ["raw", "processed"],
                    "default": "raw",
                    "description": "raw=带时间戳的逐字稿，processed=润色整理稿",
                },
                "speaker": {"type": "string", "description": "按说话人姓名或编号筛选"},
                "start_sec": {"type": "number", "description": "起始秒数（仅 raw 视图）"},
                "end_sec": {"type": "number", "description": "结束秒数（仅 raw 视图）"},
                "keyword": {"type": "string", "description": "按关键词过滤发言"},
                "offset": {"type": "integer", "minimum": 0, "default": 0, "description": "分页偏移量"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 100, "description": "每页返回句数（raw）或字符数上限（processed）"},
            },
            "required": ["meeting_id"],
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "get_meeting_action_items",
        "description": "跨最近多场会议聚合关键决议、待办事项与待讨论问题，适合写周报或同步任务清单。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "days": {"type": "integer", "minimum": 1, "description": "仅聚合最近 N 天内的会议"},
                "tag": {"type": "string", "description": "按标签筛选会议"},
                "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 20},
            },
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "get_meeting_notes",
        "description": "显式读取单场会议的个人笔记（锚定原句批注与全局笔记）。受设置项「允许外部 AI 读取个人笔记」控制，默认关闭。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID"},
            },
            "required": ["meeting_id"],
        },
        "annotations": {"readOnlyHint": True, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "update_meeting_tags",
        "description": "为指定会议添加、移除或替换标签（轻度写回，受设置项「允许外部 AI 轻度写回」控制）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID"},
                "tags": {
                    "type": "array",
                    "items": {"type": "string"},
                    "description": "标签列表（每个最长 20 字）",
                },
                "mode": {
                    "type": "string",
                    "enum": ["add", "remove", "replace"],
                    "default": "add",
                    "description": "add=追加，remove=移除，replace=整体替换",
                },
            },
            "required": ["meeting_id", "tags"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "rename_meeting_speaker",
        "description": "为指定会议中的说话人编号绑定真实姓名（如将 0 改为「张三」；传空字符串恢复默认）。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID"},
                "spk_id": {"type": "integer", "minimum": 0, "description": "说话人编号（从 0 开始）"},
                "name": {"type": "string", "description": "真实姓名（留空恢复默认）"},
            },
            "required": ["meeting_id", "spk_id", "name"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": True},
    },
    {
        "name": "add_meeting_note",
        "description": "向指定会议追加一条个人笔记（可选通过 sentence_idx 锚定到具体原句），独立保存不覆盖纪要。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "meeting_id": {"type": "string", "description": "会议 ID"},
                "text": {"type": "string", "description": "笔记内容（1~2000 字）"},
                "sentence_idx": {"type": "integer", "minimum": 0, "description": "可选：锚定的原句序号 idx"},
            },
            "required": ["meeting_id", "text"],
        },
        "annotations": {"readOnlyHint": False, "destructiveHint": False, "idempotentHint": False},
    },
]

RESOURCE_TEMPLATES: list[dict[str, Any]] = [
    {
        "uriTemplate": "yaji://meetings/{meeting_id}/overview",
        "name": "会议全景（纪要 + 人员 + 议题）",
        "description": "指定会议的结构化纪要、参会人发言统计与议题时间轴（JSON）",
        "mimeType": "application/json",
    },
    {
        "uriTemplate": "yaji://meetings/{meeting_id}/summary",
        "name": "会议纪要（Markdown）",
        "description": "指定会议的 Markdown 格式会议纪要（不含个人笔记）",
        "mimeType": "text/markdown",
    },
    {
        "uriTemplate": "yaji://meetings/{meeting_id}/transcript",
        "name": "会议逐字稿（纯文本）",
        "description": "指定会议带时间戳与真实人名的原文逐字稿",
        "mimeType": "text/plain",
    },
    {
        "uriTemplate": "yaji://meetings/{meeting_id}/participants",
        "name": "参会人员统计（JSON）",
        "description": "指定会议的说话人名单、句数与发言时长占比",
        "mimeType": "application/json",
    },
]

_URI_RE = re.compile(r"^yaji://meetings/([^/]+)/(overview|summary|transcript|participants)$")


class YajiMCPServer:
    """Stateless JSON-RPC 2.0 handler for local stdio MCP."""

    def __init__(self, config_path: Optional[Path] = None, auto_sync_config: bool = True):
        self.config_path = config_path
        self.auto_sync_config = auto_sync_config

    def _get_policy(self):
        if self.auto_sync_config:
            pol, _ = mcp_service.load_runtime_policy(self.config_path)
            return pol
        from app.config import MCPConfig
        return MCPConfig()

    def handle_message(self, msg: dict[str, Any]) -> Optional[dict[str, Any]]:
        if not isinstance(msg, dict):
            return self._error(None, -32600, "Invalid Request")
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}

        # Notifications have no id and expect no reply
        if not method:
            return self._error(req_id, -32600, "Missing method") if req_id is not None else None
        if method.startswith("notifications/"):
            return None

        try:
            if method == "initialize":
                client_ver = str(params.get("protocolVersion") or "")
                ver = client_ver if client_ver in SUPPORTED_PROTOCOL_VERSIONS else SUPPORTED_PROTOCOL_VERSIONS[0]
                return self._ok(req_id, {
                    "protocolVersion": ver,
                    "capabilities": {
                        "tools": {"listChanged": False},
                        "resources": {"subscribe": False, "listChanged": False},
                    },
                    "serverInfo": SERVER_INFO,
                    "instructions": (
                        "伢记（yaji-meeting）本地会议纪要助手 MCP。"
                        "建议先调用 list_meetings 或 search_meetings 找到 meeting_id，"
                        "再用 get_meeting_overview 读取纪要/参会人/议题，最后按需用 get_meeting_transcript 分页查阅原句。"
                    ),
                })

            if method == "ping":
                return self._ok(req_id, {})

            if method == "tools/list":
                return self._ok(req_id, {"tools": TOOL_DEFINITIONS})

            if method == "tools/call":
                return self._handle_tool_call(req_id, params)

            if method == "resources/list":
                return self._handle_resources_list(req_id)

            if method == "resources/templates/list":
                return self._ok(req_id, {"resourceTemplates": RESOURCE_TEMPLATES})

            if method == "resources/read":
                return self._handle_resources_read(req_id, params)

            return self._error(req_id, -32601, f"Method not found: {method}")
        except Exception as e:
            log.exception("MCP internal error on %s", method)
            return self._error(req_id, -32603, f"Internal error: {e}")

    def _handle_tool_call(self, req_id: Any, params: dict[str, Any]) -> dict[str, Any]:
        name = params.get("name")
        args = params.get("arguments") or {}
        if not isinstance(args, dict):
            return self._tool_error(req_id, "arguments must be an object")
        policy = self._get_policy()

        try:
            if name == "list_meetings":
                res = mcp_service.list_meetings(
                    keyword=args.get("keyword"),
                    tag=args.get("tag"),
                    date_from=args.get("date_from"),
                    date_to=args.get("date_to"),
                    status=args.get("status"),
                    limit=args.get("limit", 20),
                )
            elif name == "search_meetings":
                res = mcp_service.search_meetings(
                    query=args.get("query", ""),
                    scope=args.get("scope", "all"),
                    speaker=args.get("speaker"),
                    limit=args.get("limit", 20),
                )
            elif name == "get_meeting_overview":
                res = mcp_service.get_meeting_overview(
                    meeting_id=args.get("meeting_id", ""),
                    include_notes=bool(args.get("include_notes", False)),
                    policy=policy,
                )
            elif name == "get_meeting_transcript":
                res = mcp_service.get_meeting_transcript(
                    meeting_id=args.get("meeting_id", ""),
                    view=args.get("view", "raw"),
                    speaker=args.get("speaker"),
                    start_sec=args.get("start_sec"),
                    end_sec=args.get("end_sec"),
                    keyword=args.get("keyword"),
                    offset=args.get("offset", 0),
                    limit=args.get("limit", 100),
                )
            elif name == "get_meeting_action_items":
                res = mcp_service.get_meeting_action_items(
                    days=args.get("days"),
                    tag=args.get("tag"),
                    limit=args.get("limit", 20),
                )
            elif name == "get_meeting_notes":
                res = mcp_service.get_meeting_notes(
                    meeting_id=args.get("meeting_id", ""),
                    policy=policy,
                )
            elif name == "update_meeting_tags":
                res = mcp_service.update_meeting_tags(
                    meeting_id=args.get("meeting_id", ""),
                    tags=args.get("tags"),
                    mode=args.get("mode", "add"),
                    policy=policy,
                )
            elif name == "rename_meeting_speaker":
                res = mcp_service.rename_meeting_speaker(
                    meeting_id=args.get("meeting_id", ""),
                    spk_id=args.get("spk_id"),
                    name=args.get("name", ""),
                    policy=policy,
                )
            elif name == "add_meeting_note":
                res = mcp_service.add_meeting_note(
                    meeting_id=args.get("meeting_id", ""),
                    text=args.get("text", ""),
                    sentence_idx=args.get("sentence_idx"),
                    policy=policy,
                )
            else:
                return self._error(req_id, -32602, f"Unknown tool: {name}")

            return self._ok(req_id, {
                "content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False, indent=2)}],
                "isError": False,
            })
        except mcp_service.MCPServiceError as e:
            return self._tool_error(req_id, str(e))

    def _handle_resources_list(self, req_id: Any) -> dict[str, Any]:
        self._get_policy()
        resources = [
            {
                "uri": "yaji://meetings",
                "name": "最近会议列表",
                "description": "伢记本地最近 20 场会议的元信息列表",
                "mimeType": "application/json",
            }
        ]
        recent = mcp_service.list_meetings(limit=20)["meetings"]
        for m in recent:
            mid = m["id"]
            title = m["title"] or mid
            resources.append({
                "uri": f"yaji://meetings/{mid}/summary",
                "name": f"{title} · 纪要",
                "description": f"{m['created_at']} · {m['duration_text']} · 纪要（Markdown）",
                "mimeType": "text/markdown",
            })
        return self._ok(req_id, {"resources": resources})

    def _handle_resources_read(self, req_id: Any, params: dict[str, Any]) -> dict[str, Any]:
        uri = str(params.get("uri") or "").strip()
        policy = self._get_policy()
        try:
            if uri == "yaji://meetings":
                body = json.dumps(mcp_service.list_meetings(limit=50), ensure_ascii=False, indent=2)
                return self._ok(req_id, {
                    "contents": [{"uri": uri, "mimeType": "application/json", "text": body}]
                })
            m = _URI_RE.match(uri)
            if not m:
                return self._error(req_id, -32602, f"Unsupported resource URI: {uri}")
            mid, kind = m.group(1), m.group(2)
            if kind == "overview":
                body = json.dumps(
                    mcp_service.get_meeting_overview(meeting_id=mid, include_notes=False, policy=policy),
                    ensure_ascii=False,
                    indent=2,
                )
                mime = "application/json"
            elif kind == "summary":
                body = mcp_service.render_summary_markdown(mid)
                mime = "text/markdown"
            elif kind == "transcript":
                body = mcp_service.render_transcript_plain(mid)
                mime = "text/plain"
            else:  # participants
                ov = mcp_service.get_meeting_overview(meeting_id=mid, include_notes=False, policy=policy)
                body = json.dumps(
                    {"meeting_id": mid, "title": ov["meta"]["title"], "participants": ov["participants"]},
                    ensure_ascii=False,
                    indent=2,
                )
                mime = "application/json"
            return self._ok(req_id, {
                "contents": [{"uri": uri, "mimeType": mime, "text": body}]
            })
        except mcp_service.MCPServiceError as e:
            return self._error(req_id, -32602, str(e))

    @staticmethod
    def _ok(req_id: Any, result: dict[str, Any]) -> dict[str, Any]:
        return {"jsonrpc": "2.0", "id": req_id, "result": result}

    @staticmethod
    def _error(req_id: Any, code: int, message: str) -> dict[str, Any]:
        return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}

    @staticmethod
    def _tool_error(req_id: Any, message: str) -> dict[str, Any]:
        return {
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "content": [{"type": "text", "text": message}],
                "isError": True,
            },
        }


def run_stdio(config_path: Optional[Path] = None) -> None:
    # Windows defaults to locale codepage (e.g. cp936) and CRLF on stdio; force UTF-8 + LF
    for stream, kwargs in (
        (sys.stdin, {"encoding": "utf-8", "errors": "replace"}),
        (sys.stdout, {"encoding": "utf-8", "newline": "\n"}),
        (sys.stderr, {"encoding": "utf-8"}),
    ):
        reconf = getattr(stream, "reconfigure", None)
        if callable(reconf):
            try:
                reconf(**kwargs)
            except Exception:
                pass
    logging.basicConfig(
        level=logging.WARNING,
        stream=sys.stderr,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    server = YajiMCPServer(config_path=config_path, auto_sync_config=True)
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as e:
            resp = server._error(None, -32700, f"Parse error: {e}")
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()
            continue
        resp = server.handle_message(msg)
        if resp is not None:
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()


def main(argv: Optional[list[str]] = None) -> None:
    parser = argparse.ArgumentParser(description="伢记（yaji-meeting）本地 stdio MCP 服务")
    parser.add_argument("--config", help="指定 config.yaml 路径（默认项目根目录 config.yaml）")
    args = parser.parse_args(argv)
    run_stdio(Path(args.config).expanduser().resolve() if args.config else None)


if __name__ == "__main__":
    main()
