let ws = null;
let mediaStream = null;
let audioCtx = null;
let proc = null;
let meetingId = null;
let timerInterval = null;
let startTime = 0;
let stopFallbackTimer = null;  // B6: stop 后等不到 final 的兜底跳转

// 断线续录状态：断线不跳走，自动重连，服务端宽限期内复用同一引擎无缝续录
let stopping = false;          // 用户点了停止：其后的 onclose 是正常收尾
let disconnected = false;      // 当前处于断线重连中
let disconnectAt = 0;
let reconnectAttempts = 0;
let reconnectTimer = null;
let pendingStop = false;       // 断线中点了停止：重连成功后补发 stop
const RECONNECT_DELAYS_S = [1, 2, 4, 8, 16, 30];
const RECONNECT_MAX_MS = 10 * 60 * 1000;  // 与服务端宽限期对齐
const origTitle = document.title;
const liveNotesQueue = []; // { ts, text, synced }
const hasNativeAudio = !!(window.__tingjiNativeAudio && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.tingjiAudio);
let captureMode = hasNativeAudio ? "both" : "mic";
let usingNativeCapture = false;
let latestLiveMinutes = null;
let liveMinutesVersion = 0;
let liveSentenceCount = 0;
let activeLivePane = "lines"; // 窄栏默认先看实时字幕，随时可切实时纪要

const $ = (id) => document.getElementById(id);

function setModeButtonsDisabled(disabled) {
  document.querySelectorAll(".live-mode-btn").forEach(b => { b.disabled = disabled; });
  const trig = $("live-mode-trigger");
  if (trig) trig.disabled = disabled;
}

if (hasNativeAudio && $("live-mode-bar")) {
  $("live-mode-bar").classList.remove("hidden");
  document.querySelectorAll(".live-mode-btn").forEach(btn => {
    btn.addEventListener("click", () => {
      if (btn.disabled) return;
      captureMode = btn.dataset.mode || "both";
      document.querySelectorAll(".live-mode-btn").forEach(b => b.classList.toggle("active", b === btn));
      const trig = $("live-mode-trigger");
      if (trig) trig.textContent = (btn.dataset.label || btn.textContent.trim()) + " ▾";
      const menu = $("live-mode-menu");
      if (menu) menu.classList.add("hidden");
    });
  });
}

if ($("live-perm-btn")) {
  $("live-perm-btn").addEventListener("click", () => {
    if (hasNativeAudio) {
      window.webkit.messageHandlers.tingjiAudio.postMessage({ action: "openScreenPermission" });
    }
  });
}

function showPermBanner(msg, showBtn) {
  const bar = $("live-perm-banner");
  if (!bar) return;
  if (!msg) { bar.classList.add("hidden"); return; }
  $("live-perm-text").textContent = msg;
  $("live-perm-btn").classList.toggle("hidden", !showBtn);
  bar.classList.remove("hidden");
}

function updateMeters(sysPeak, micPeak) {
  const eq = $("live-eq");
  if (eq) {
    const bars = eq.querySelectorAll("span");
    const p1 = Math.max(4, Math.min(14, Math.round(4 + (sysPeak || 0) * 32)));
    const p2 = Math.max(5, Math.min(14, Math.round(5 + Math.max(sysPeak || 0, micPeak || 0) * 36)));
    const p3 = Math.max(4, Math.min(14, Math.round(4 + (micPeak || 0) * 32)));
    if (bars[0]) bars[0].style.height = `${p1}px`;
    if (bars[1]) bars[1].style.height = `${p2}px`;
    if (bars[2]) bars[2].style.height = `${p3}px`;
  }
}

// 原生 macOS 采集器回调（100ms 一次 16kHz Int16 PCM Base64 + 双路电平）
window.__onNativeAudioStarted = (mode) => {
  showPermBanner("", false);
  $("live-start").classList.add("hidden");
  $("live-stop").classList.remove("hidden");
  $("live-stop").disabled = false;
  const recAct = $("live-rec-active");
  if (recAct) recAct.classList.remove("hidden");
  setModeButtonsDisabled(true);
  startTime = Date.now();
  timerInterval = setInterval(updateTimer, 1000);
  setRecordingIndicator(true);
  const label = mode === "both" ? "双路内录中（会议+麦）" : (mode === "system" ? "系统声音内录中" : "麦克风录音中");
  setStatus(label);
};

window.__onNativeAudioChunk = (b64, sysPeak, micPeak) => {
  updateMeters(sysPeak || 0, micPeak || 0);
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  const bin = atob(b64);
  const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  ws.send(bytes.buffer);
};

window.__onNativeAudioError = (msg, needsScreenPerm) => {
  setStatus(msg);
  showPermBanner(msg, !!needsScreenPerm);
  cleanupAudio();
  $("live-start").disabled = false;
  $("live-start").classList.remove("hidden");
  $("live-stop").classList.add("hidden");
  setModeButtonsDisabled(false);
  if (ws) {
    try { ws.close(); } catch {}
    ws = null;
  }
};

function defaultLiveTitle() {
  const d = new Date();
  const pad = (n) => String(n).padStart(2, "0");
  return `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())} 会议`;
}

if ($("live-title") && !$("live-title").value.trim()) {
  $("live-title").value = defaultLiveTitle();
}

function setRecordingIndicator(on) {
  const dot = $("live-rec-dot");
  if (dot) dot.classList.toggle("recording", on);
}

async function syncPendingLiveNotes() {
  if (!meetingId) return;
  for (const item of liveNotesQueue) {
    if (item.synced) continue;
    item.synced = true;
    const prefix = item.ts ? `[${item.ts}] ` : "";
    try {
      await fetch(`/api/meetings/${meetingId}/notes`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ text: `${prefix}${item.text}`, anchor: null }),
      });
    } catch {
      item.synced = false;
    }
  }
}

function renderLiveNotes() {
  const box = $("live-notes-list");
  if (!box) return;
  if (!liveNotesQueue.length) {
    box.classList.add("hidden");
    return;
  }
  box.classList.remove("hidden");
  box.innerHTML = liveNotesQueue.map(n =>
    `<div class="live-note-chip"><span class="ts">${escapeHtml(n.ts || "速记")}</span><span>${escapeHtml(n.text)}</span></div>`
  ).join("");
  box.scrollTop = box.scrollHeight;
}

function addLiveNote() {
  const input = $("live-note-input");
  if (!input) return;
  const text = input.value.trim();
  if (!text) return;
  const ts = startTime ? formatTimer(Date.now() - startTime) : "";
  liveNotesQueue.push({ ts, text, synced: false });
  input.value = "";
  renderLiveNotes();
  syncPendingLiveNotes();
}

if ($("live-note-add")) $("live-note-add").addEventListener("click", addLiveNote);
if ($("live-note-input")) {
  $("live-note-input").addEventListener("keydown", (e) => {
    if (e.key === "Enter" && !e.isComposing) {
      e.preventDefault();
      addLiveNote();
    }
  });
}

if ($("live-copy-btn")) {
  $("live-copy-btn").addEventListener("click", async () => {
    const lines = [...document.querySelectorAll("#live-lines .live-line:not(.live-placeholder)")].map(li => {
      const ts = li.querySelector(".live-ts")?.textContent || "";
      const tx = li.querySelector(".live-text")?.textContent || "";
      return ts ? `${ts} ${tx}` : tx;
    }).filter(Boolean);
    const out = lines.join("\n");
    if (!out) return;
    try { await navigator.clipboard.writeText(out); } catch {}
    const btn = $("live-copy-btn");
    btn.textContent = "✓ 已复制";
    setTimeout(() => { btn.textContent = "复制字幕"; }, 1600);
  });
}

// === 窄栏上下分割线拖拽调高（双击复位，持久化比例） ===
(function initLiveSplitter() {
  const splitter = $("live-splitter");
  const panes = $("live-panes");
  const topPane = $("live-pane-minutes");
  if (!splitter || !panes || !topPane) return;

  const KEY = "tingji_live_split_pct";
  const applyPct = (pct) => {
    const clamped = Math.max(22, Math.min(78, pct));
    topPane.style.flex = `0 0 ${clamped}%`;
  };
  try {
    const saved = parseFloat(localStorage.getItem(KEY) || "");
    if (!isNaN(saved) && saved >= 22 && saved <= 78) applyPct(saved);
  } catch {}

  let dragging = false;
  splitter.addEventListener("mousedown", (e) => {
    dragging = true;
    splitter.classList.add("dragging");
    document.body.style.cursor = "row-resize";
    e.preventDefault();
  });
  window.addEventListener("mousemove", (e) => {
    if (!dragging) return;
    const rect = panes.getBoundingClientRect();
    if (rect.height <= 0) return;
    const pct = ((e.clientY - rect.top) / rect.height) * 100;
    applyPct(pct);
    try { localStorage.setItem(KEY, String(Math.round(Math.max(22, Math.min(78, pct))))); } catch {}
  });
  window.addEventListener("mouseup", () => {
    if (!dragging) return;
    dragging = false;
    splitter.classList.remove("dragging");
    document.body.style.cursor = "";
  });
  splitter.addEventListener("dblclick", () => {
    applyPct(54);
    try { localStorage.removeItem(KEY); } catch {}
  });
})();

function scrollLinesToBottom() {
  const box = $("live-lines-scroll") || $("live-lines");
  if (box) box.scrollTop = box.scrollHeight;
}

function formatLiveClock(sec) {
  const s = Math.max(0, Math.floor(Number(sec) || 0));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const r = s % 60;
  const pad = (n) => String(n).padStart(2, "0");
  return h > 0 ? `${h}:${pad(m)}:${pad(r)}` : `${m}:${pad(r)}`;
}

function setLiveMinutesMeta(text, isUpdating = false) {
  const el = $("live-minutes-meta");
  if (el) {
    el.textContent = text;
    el.classList.toggle("updating", !!isUpdating);
  }
  const badge = $("live-minutes-badge");
  if (badge && text) badge.textContent = text;
}

function renderLiveMinutes(data, version, updatedAt) {
  latestLiveMinutes = data;
  if (version) liveMinutesVersion = version;
  const body = $("live-minutes-body");
  if (!body) return;
  if (!data) return;

  const renderList = (title, items, isAction = false) => {
    if (!items || !items.length) return "";
    const lis = items.map(item => {
      const text = typeof item === "string" ? item : (item.text || "");
      const tsArr = (typeof item === "object" && Array.isArray(item.ts)) ? item.ts.slice(0, 2) : [];
      const tsHtml = tsArr.map(t => `<span class="lm-ts">${formatLiveClock(t)}</span>`).join("");
      const marker = isAction ? `<span class="lm-chk" aria-hidden="true"></span>` : `<span class="lm-dash" aria-hidden="true"></span>`;
      return `<li>${marker}<span>${escapeHtml(text)}${tsHtml}</span></li>`;
    }).join("");
    return `<div class="lm-sec-row"><span class="lm-eyebrow">${title}</span><ul class="lm-items">${lis}</ul></div>`;
  };

  let html = "";
  if (data.summary) {
    const verLabel = liveMinutesVersion ? `第 ${liveMinutesVersion} 版` : "自动提炼";
    html += `<div class="lm-summary-box"><div class="lm-box-head"><span class="lm-eyebrow">核心进展</span><span class="lm-eyebrow-meta">${verLabel}${updatedAt ? ` · ${updatedAt}` : ""}</span></div><p class="lm-summary-p">${escapeHtml(data.summary)}</p></div>`;
  }
  html += renderList("核心要点", data.key_points, false);
  html += renderList("已定结论", data.decisions, false);
  html += renderList("待办事项", data.action_items, true);
  html += renderList("待确认问题", data.open_questions, false);

  if (!html) {
    html = `<div class="live-placeholder">暂未提炼出结构化要点，继续发言将自动更新…</div>`;
  }
  body.innerHTML = html;

  const verText = liveMinutesVersion ? `第 ${liveMinutesVersion} 版` : "已更新";
  const timeText = updatedAt ? ` · ${updatedAt}` : "";
  setLiveMinutesMeta(`${verText}${timeText}`, false);
}

function buildLiveMinutesMarkdown() {
  if (!latestLiveMinutes) return "";
  const title = ($("live-title")?.value || "实时会议").trim();
  const lines = [`# ${title}（实时纪要）`];
  if (latestLiveMinutes.summary) {
    lines.push("", "## 当前进展", latestLiveMinutes.summary);
  }
  const addSec = (h, arr, prefix) => {
    if (!arr || !arr.length) return;
    lines.push("", `## ${h}`);
    for (const item of arr) {
      const text = typeof item === "string" ? item : (item.text || "");
      if (text) lines.push(`${prefix}${text}`);
    }
  };
  addSec("核心要点", latestLiveMinutes.key_points, "- ");
  addSec("已定结论", latestLiveMinutes.decisions, "- ");
  addSec("待办事项", latestLiveMinutes.action_items, "- [ ] ");
  addSec("待确认问题", latestLiveMinutes.open_questions, "- ");
  if (liveNotesQueue.length) {
    lines.push("", "## 会中速记");
    for (const n of liveNotesQueue) lines.push(`- ${n.ts ? `[${n.ts}] ` : ""}${n.text}`);
  }
  return lines.join("\n").trim();
}

if ($("live-refresh-minutes-btn")) {
  $("live-refresh-minutes-btn").addEventListener("click", () => {
    if (!ws || ws.readyState !== WebSocket.OPEN) {
      setLiveMinutesMeta("请先开始记录", false);
      return;
    }
    ws.send(JSON.stringify({ action: "refresh_minutes" }));
  });
}

if ($("live-copy-minutes-btn")) {
  $("live-copy-minutes-btn").addEventListener("click", async () => {
    const md = buildLiveMinutesMarkdown();
    if (!md) return;
    try { await navigator.clipboard.writeText(md); } catch {}
    const btn = $("live-copy-minutes-btn");
    btn.textContent = "✓ 已复制";
    setTimeout(() => { btn.textContent = "复制纪要"; }, 1600);
  });
}

// escapeHtml 见 static/common.js
// v0.7：增强模式（GPU sidecar）暂不提供，实时页只保留标准模式，引擎选择器已移除。

function setStatus(msg) {
  $("live-status-line").textContent = msg;
}

function formatTimer(ms) {
  const totalSec = Math.floor(ms / 1000);
  const m = String(Math.floor(totalSec / 60)).padStart(2, "0");
  const s = String(totalSec % 60).padStart(2, "0");
  return `${m}:${s}`;
}

function updateTimer() {
  if (!startTime) return;
  $("live-timer").textContent = formatTimer(Date.now() - startTime);
}

function appendSentence(s) {
  const ul = $("live-lines");
  const placeholder = ul.querySelector(".live-placeholder");
  if (placeholder) placeholder.remove();

  const li = document.createElement("li");
  li.className = "live-line";
  const tsStr = startTime ? formatTimer(Date.now() - startTime) : "";
  li.innerHTML = `${tsStr ? `<span class="live-ts">${tsStr}</span>` : ""}<span class="live-text">${escapeHtml(s.text)}</span>`;
  ul.appendChild(li);
  scrollLinesToBottom();
  liveSentenceCount += 1;
  const cnt = $("live-lines-count");
  if (cnt) {
    cnt.textContent = String(liveSentenceCount);
    cnt.classList.remove("hidden");
  }
}

function updatePartial(text) {
  const ul = $("live-lines");
  let partial = ul.querySelector(".live-partial");
  if (!partial) {
    const placeholder = ul.querySelector(".live-placeholder");
    if (placeholder) placeholder.remove();
    partial = document.createElement("li");
    partial.className = "live-line live-partial";
    partial.innerHTML = `<span class="live-text"></span>`;
    ul.appendChild(partial);
  }
  partial.querySelector(".live-text").textContent = text;
  scrollLinesToBottom();
}

function clearPartial() {
  const partial = $("live-lines").querySelector(".live-partial");
  if (partial) partial.remove();
}

function wsUrl() {
  const proto = location.protocol === "https:" ? "wss:" : "ws:";
  const tokQs = window.__tingjiLanToken ? `?token=${encodeURIComponent(window.__tingjiLanToken)}` : "";
  return `${proto}//${location.host}/ws/realtime/${meetingId}${tokQs}`;
}

function attachWsHandlers(sock) {
  sock.onmessage = (ev) => {
    let d;
    try { d = JSON.parse(ev.data); } catch (e) { return; }  // B6: 畸形帧忽略，不抛
    if (d.type === "status") {
      setStatus(d.message || "正在准备…");
    } else if (d.type === "ready") {
      setStatus("正在实时记录 · 请说话");
    } else if (d.type === "sentence") {
      clearPartial();
      appendSentence(d);
    } else if (d.type === "partial") {
      updatePartial(d.text);
    } else if (d.type === "live_minutes") {
      renderLiveMinutes(d.data, d.version, d.updated_at);
    } else if (d.type === "live_minutes_status") {
      setLiveMinutesMeta(d.message || "", d.status === "updating");
    } else if (d.type === "resumed") {
      // 宽限期内重连成功：用服务端快照重建列表（页面挂起/重载后 DOM 可能不完整）
      disconnected = false;
      reconnectAttempts = 0;
      document.title = origTitle;
      setStatus("已重连，继续实时记录…");
      const ul = $("live-lines");
      ul.innerHTML = "";
      liveSentenceCount = 0;
      (d.sentences || []).forEach(appendSentence);
      if (d.live_minutes) {
        renderLiveMinutes(d.live_minutes, d.minutes_version, d.minutes_updated_at);
      }
      if (pendingStop) {
        pendingStop = false;
        stop();
      }
    } else if (d.type === "final") {
      if (stopFallbackTimer) { clearTimeout(stopFallbackTimer); stopFallbackTimer = null; }
      setStatus("保存完成，正在跳转…");
      location.href = `/m/${d.meeting_id}`;
    } else if (d.type === "error") {
      setStatus("错误：" + d.message);
      if ($("live-stop").classList.contains("hidden")) {
        // 未进入录音态（如该会议已有活跃连接）：复位开始按钮
        $("live-start").disabled = false;
        cleanupAudio();
      } else {
        stop();
      }
    }
  };

  sock.onerror = () => { /* onclose 会紧跟着触发，统一在那里处理 */ };

  sock.onclose = () => {
    if (sock !== ws) return;   // 失败的重连尝试的旧 socket，忽略
    if (stopping) return;      // 用户主动停止：stop() 里已安排兜底跳转
    if (meetingId && !$("live-stop").classList.contains("hidden")) {
      enterReconnect();        // 断线续录：不跳走，自动重连
      return;
    }
    setStatus("连接已断开");
    cleanupAudio();
    $("live-start").disabled = false;
  };
}

function enterReconnect() {
  if (disconnected) return;
  disconnected = true;
  disconnectAt = Date.now();
  reconnectAttempts = 0;
  document.title = "⚠ 连接中断 - 听记实时记录";
  setStatus("连接中断，正在自动重连…（恢复后继续记录，中断期间的内容不录制）");
  scheduleReconnect();
}

function scheduleReconnect() {
  if (!disconnected) return;
  if (Date.now() - disconnectAt > RECONNECT_MAX_MS) {
    // 超过服务端宽限期：服务端已自动保存，跳详情页看结果
    setStatus("重连超时，已录制内容已自动保存，正在跳转详情页…");
    cleanupAudio();
    location.href = `/m/${meetingId}`;
    return;
  }
  const d = RECONNECT_DELAYS_S[Math.min(reconnectAttempts, RECONNECT_DELAYS_S.length - 1)];
  reconnectAttempts++;
  reconnectTimer = setTimeout(tryReconnect, d * 1000);
}

function tryReconnect() {
  if (!disconnected) return;
  const nws = new WebSocket(wsUrl());
  nws.onopen = () => {
    ws = nws;
    attachWsHandlers(ws);      // 后续动作等 resumed / final 消息驱动
  };
  nws.onclose = () => { if (disconnected && ws !== nws) scheduleReconnect(); };
}

async function start() {
  if (!window.isSecureContext) {
    setStatus("当前地址不是安全上下文，浏览器不会授予麦克风权限。请使用 http://localhost:8000 访问，或在 config.yaml 中设置 server.ssl.enabled: true 后通过 HTTPS 访问。");
    $("live-start").disabled = false;
    return;
  }

  const title = $("live-title").value.trim() || "实时会议";
  $("live-start").disabled = true;
  setStatus("创建会议…");

  try {
    const r = await fetch("/api/live/start", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ title }),
    });
    const data = await r.json();
    meetingId = data.meeting_id;
    syncPendingLiveNotes();
  } catch (e) {
    setStatus("创建会议失败：" + e.message);
    $("live-start").disabled = false;
    return;
  }

  stopping = false;
  ws = new WebSocket(wsUrl());
  attachWsHandlers(ws);

  ws.onopen = async () => {
    showPermBanner("", false);
    if (hasNativeAudio) {
      usingNativeCapture = true;
      setStatus(captureMode === "mic" ? "正在启动麦克风…" : "正在启动系统音频内录（首次需授权）…");
      window.webkit.messageHandlers.tingjiAudio.postMessage({ action: "start", mode: captureMode });
      return;
    }

    usingNativeCapture = false;
    setStatus("连接成功，正在请求麦克风…");
    try {
      mediaStream = await navigator.mediaDevices.getUserMedia({
        audio: { sampleRate: 16000, channelCount: 1, echoCancellation: true },
      });
    } catch (e) {
      setStatus("麦克风授权失败：" + e.message + "（请检查浏览器权限设置，并确保通过 localhost 或 HTTPS 访问）");
      $("live-start").disabled = false;
      cleanupAudio();
      if (ws) {
        ws.close();
        ws = null;
      }
      return;
    }

    // 兼容 macOS WKWebView/Safari：按真实采样率实时线性重采样到 16000Hz Int16 PCM
    audioCtx = new (window.AudioContext || window.webkitAudioContext)({ sampleRate: 16000 });
    if (audioCtx.state === "suspended") {
      try { await audioCtx.resume(); } catch {}
    }
    const inputRate = audioCtx.sampleRate || 16000;
    const targetRate = 16000;
    const src = audioCtx.createMediaStreamSource(mediaStream);
    proc = audioCtx.createScriptProcessor(4096, 1, 1);
    let lastMeterAt = 0;
    proc.onaudioprocess = (e) => {
      // 断线重连期间保持实时语义：不缓存断线期间的音频，恢复后从新内容继续
      if (!ws || ws.readyState !== WebSocket.OPEN) return;
      const floats = e.inputBuffer.getChannelData(0);

      // 轻量实时收音反馈（每 250ms 测一次峰值）
      const now = Date.now();
      if (now - lastMeterAt > 250) {
        lastMeterAt = now;
        let peak = 0;
        for (let i = 0; i < floats.length; i += 16) {
          const v = Math.abs(floats[i]);
          if (v > peak) peak = v;
        }
        updateMeters(peak, peak);
      }

      let pcmFloat = floats;
      if (inputRate !== targetRate) {
        const ratio = inputRate / targetRate;
        const outLen = Math.max(1, Math.floor(floats.length / ratio));
        pcmFloat = new Float32Array(outLen);
        for (let i = 0; i < outLen; i++) {
          const pos = i * ratio;
          const idx = Math.floor(pos);
          const frac = pos - idx;
          const s0 = floats[idx] || 0;
          const s1 = floats[Math.min(idx + 1, floats.length - 1)] || s0;
          pcmFloat[i] = s0 + (s1 - s0) * frac;
        }
      }

      const out = new Int16Array(pcmFloat.length);
      for (let i = 0; i < pcmFloat.length; i++) {
        out[i] = Math.max(-32768, Math.min(32767, Math.round(pcmFloat[i] * 32768)));
      }
      ws.send(out.buffer);
    };
    src.connect(proc);
    proc.connect(audioCtx.destination);

    $("live-start").classList.add("hidden");
    $("live-stop").classList.remove("hidden");
    $("live-stop").disabled = false;
    const recAct = $("live-rec-active");
    if (recAct) recAct.classList.remove("hidden");
    startTime = Date.now();
    timerInterval = setInterval(updateTimer, 1000);
    setRecordingIndicator(true);
    setStatus(inputRate !== targetRate ? `已连接（${inputRate}Hz→16kHz），等待引擎就绪…` : "已连接，正在预热实时引擎…");
  };
}

function cleanupAudio() {
  if (usingNativeCapture && hasNativeAudio) {
    try { window.webkit.messageHandlers.tingjiAudio.postMessage({ action: "stop" }); } catch {}
    usingNativeCapture = false;
  }
  if (proc) { proc.disconnect(); proc = null; }
  if (audioCtx) { audioCtx.close(); audioCtx = null; }
  if (mediaStream) { mediaStream.getTracks().forEach(t => t.stop()); mediaStream = null; }
  if (timerInterval) { clearInterval(timerInterval); timerInterval = null; }
  const recAct = $("live-rec-active");
  if (recAct) recAct.classList.add("hidden");
  updateMeters(0, 0);
  setModeButtonsDisabled(false);
  setRecordingIndicator(false);
}

function stop() {
  stopping = true;
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify({ action: "stop" }));
  } else if (disconnected) {
    // 断线中点停止：立刻尝试重连，成功后补发 stop；连不上就靠服务端宽限期落盘
    pendingStop = true;
    if (reconnectTimer) { clearTimeout(reconnectTimer); reconnectTimer = null; }
    tryReconnect();
  }
  $("live-stop").disabled = true;
  setStatus("正在停止并保存…");
  cleanupAudio();
  // B6: 若服务端不回 type:'final'（崩了/超时），8s 后跳详情页让 resume 接管，
  // 避免用户永久卡在"正在停止并保存…"文案。
  if (stopFallbackTimer) clearTimeout(stopFallbackTimer);
  stopFallbackTimer = setTimeout(() => {
    stopFallbackTimer = null;
    if (meetingId) location.href = `/m/${meetingId}`;
  }, 8000);
}

window.addEventListener("beforeunload", () => {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify({ action: "stop" }));
  }
  cleanupAudio();
});

$("live-start").addEventListener("click", start);
$("live-stop").addEventListener("click", stop);
