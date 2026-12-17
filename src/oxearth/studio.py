from __future__ import annotations

import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import platform
import queue
import re
import secrets
import shutil
import subprocess
import threading
from typing import Any, Dict, List, Optional
from urllib.parse import parse_qs, urlparse
import uuid
import webbrowser

import yaml

from oxearth import __version__
from oxearth.demo_server import DemoServer
from oxearth.lanes.browser import BrowserLane
from oxearth.lanes.desktop import DesktopLane
from oxearth.llm import LLMConfig, LiteLLMClient, OfflineDemoLLM, _is_loopback_base_url
from oxearth.runner import FlowRunner, WorkflowCancelled
from oxearth.savings import SavingsLedger
from oxearth.schema import Flow, FlowStep
from oxearth.security.gate import SafetyGate
from oxearth.security.redactor import SecretRedactor
from oxearth.security.runtime import (
    RuntimeSecurityError,
    ensure_private_runtime_root,
    safe_read_flow_in_dir,
    validate_flow_filename,
)


_STUDIO_HTML = """<!doctype html>
<html lang="en" data-theme="dark">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1" />
  <title>OxEarth Studio — Say It Once. Run It Reliably.</title>
  <style>
    :root, [data-theme="dark"] {
      --bg: #0c1218;
      --panel: #131d27;
      --panel-2: #192634;
      --border: #243546;
      --border-hi: #324a62;
      --text: #eef3f7;
      --muted: #8fa5ba;
      --teal: #26a69a;
      --teal-soft: rgba(38,166,154,.16);
      --sky: #38bdf8;
      --sky-soft: rgba(56,189,248,.16);
      --amber: #e8a838;
      --amber-soft: rgba(232,168,56,.16);
      --coral: #e05252;
      --mono: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
    }
    [data-theme="light"] {
      --bg: #f3f4ef;
      --panel: #ffffff;
      --panel-2: #e9ece4;
      --border: #d2d8cc;
      --border-hi: #aeb8a5;
      --text: #101820;
      --muted: #4b5d6c;
      --teal: #0f766e;
      --teal-soft: rgba(15,118,110,.12);
      --sky: #0369a1;
      --sky-soft: rgba(3,105,161,.12);
      --amber: #b45309;
      --amber-soft: rgba(180,83,9,.12);
      --coral: #c81e1e;
    }
    * { box-sizing: border-box; }
    body {
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Inter, sans-serif;
      background: var(--bg);
      background-image:
        radial-gradient(circle at 88% 0%, var(--teal-soft), transparent 36%),
        radial-gradient(circle at 12% 10%, var(--sky-soft), transparent 30%);
      color: var(--text);
      min-height: 100vh;
    }
    .wrap { max-width: 1180px; margin: 0 auto; padding: 22px 20px 44px; }
    header { display: flex; justify-content: space-between; align-items: center; gap: 14px; margin-bottom: 18px; flex-wrap: wrap; }
    .brand { display: flex; align-items: center; gap: 12px; }
    .brand h1 { font-size: 20px; margin: 0; letter-spacing: -0.025em; }
    .brand small { color: var(--muted); display: block; font-size: 12px; }
    .hdr-right { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
    .pill { font-size: 12px; padding: 6px 12px; border-radius: 999px; background: var(--panel); border: 1px solid var(--border); color: var(--muted); font-family: var(--mono); }
    .pill strong { color: var(--teal); }
    .kpis { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 12px; margin-bottom: 18px; }
    .kpi { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; padding: 14px 16px; }
    .kpi .label { font-size: 11px; text-transform: uppercase; letter-spacing: 0.07em; color: var(--muted); }
    .kpi .val { font-size: 26px; font-weight: 800; margin-top: 4px; font-family: var(--mono); }
    .val.teal { color: var(--teal); }
    .val.sky { color: var(--sky); }
    .val.amber { color: var(--amber); }

    .cmd-box {
      background: var(--panel); border: 1px solid var(--border-hi); border-radius: 16px;
      padding: 16px; margin-bottom: 18px; box-shadow: 0 14px 36px rgba(0,0,0,.22);
    }
    .cmd-row { display: flex; gap: 10px; flex-wrap: wrap; align-items: center; }
    input[type="text"], input[type="url"] {
      background: var(--bg); border: 1px solid var(--border); color: var(--text);
      border-radius: 10px; padding: 11px 14px; font-size: 14px; outline: none;
    }
    input:focus { border-color: var(--teal); }
    .grow { flex: 1 1 300px; }
    .url-in { flex: 0 1 260px; }
    button {
      border: none; border-radius: 10px; padding: 10px 15px; font-size: 13px;
      font-weight: 700; cursor: pointer; display: inline-flex; align-items: center; gap: 6px;
    }
    button:disabled { opacity: 0.45; cursor: not-allowed; }
    .btn-teal { background: var(--teal); color: #051412; }
    .btn-sky { background: var(--sky); color: #04131e; }
    .btn-amber { background: var(--amber); color: #191002; }
    .btn-coral { background: var(--coral); color: #ffffff; }
    .btn-ghost { background: var(--panel-2); color: var(--text); border: 1px solid var(--border); }
    .btn-mic.listening { background: var(--coral); color: #fff; }
    .sub-row { display: flex; justify-content: space-between; align-items: center; margin-top: 12px; font-size: 12px; color: var(--muted); flex-wrap: wrap; gap: 10px; }
    .grid { display: grid; grid-template-columns: 1.15fr 0.85fr; gap: 16px; }
    @media (max-width: 860px) { .grid { grid-template-columns: 1fr; } .kpis { grid-template-columns: repeat(2, 1fr); } }
    .card { background: var(--panel); border: 1px solid var(--border); border-radius: 14px; padding: 16px; display: flex; flex-direction: column; min-height: 360px; }
    .card h2 { font-size: 12px; text-transform: uppercase; letter-spacing: 0.07em; color: var(--muted); margin: 0 0 12px; display: flex; justify-content: space-between; align-items: center; }
    .flow-item { background: var(--panel-2); border: 1px solid var(--border); border-radius: 12px; padding: 13px 14px; margin-bottom: 10px; }
    .flow-top { display: flex; justify-content: space-between; align-items: start; gap: 10px; }
    .flow-name { font-weight: 700; font-size: 15px; }
    .flow-meta { font-size: 12px; color: var(--muted); margin-top: 4px; word-break: break-word; }
    .badge { display: inline-block; font-size: 11px; font-weight: 700; padding: 3px 8px; border-radius: 999px; margin-left: 6px; font-family: var(--mono); }
    .b-teal { background: var(--teal-soft); color: var(--teal); }
    .b-amber { background: var(--amber-soft); color: var(--amber); }
    .flow-actions { display: flex; gap: 8px; margin-top: 10px; flex-wrap: wrap; align-items: center; }
    .var-input { padding: 6px 10px !important; font-size: 12px !important; width: 148px; }
    .timeline { flex: 1; background: var(--bg); border: 1px solid var(--border); border-radius: 10px; padding: 12px; overflow-y: auto; max-height: 440px; font-family: var(--mono); font-size: 12px; }
    .ev { padding: 6px 9px; border-radius: 8px; margin-bottom: 6px; border-left: 3px solid var(--border); background: var(--panel); word-break: break-word; }
    .ev.replay { border-left-color: var(--teal); }
    .ev.ai { border-left-color: var(--sky); }
    .ev.healed { border-left-color: var(--amber); }
    .ev.error { border-left-color: var(--coral); }
    pre.yaml { background: var(--bg); border: 1px solid var(--border); border-radius: 10px; padding: 12px; overflow-x: auto; font-size: 12px; font-family: var(--mono); margin: 10px 0 0; max-height: 240px; overflow-y: auto; }
    .modal-bg { position: fixed; inset: 0; background: rgba(0,0,0,.72); display: none; place-items: center; z-index: 999; padding: 20px; }
    .modal-bg.open { display: grid; }
    .modal { background: var(--panel); border: 1px solid var(--amber); border-radius: 16px; padding: 22px; max-width: 480px; width: 100%; }
    .modal h3 { margin: 0 0 8px; color: var(--amber); }
  </style>
</head>
<body>
  <div class="wrap">
    <header>
      <div class="brand">
        <svg width="36" height="36" viewBox="0 0 36 36" fill="none" aria-hidden="true">
          <circle cx="18" cy="18" r="14" stroke="var(--teal)" stroke-width="2.2" />
          <ellipse cx="18" cy="18" rx="14" ry="5.5" stroke="var(--sky)" stroke-width="1.6" transform="rotate(-22 18 18)" />
          <circle cx="18" cy="18" r="3" fill="var(--teal)" />
          <circle cx="29" cy="12.5" r="2.6" fill="var(--amber)" />
        </svg>
        <div>
          <h1>OxEarth Studio <span style="font-size:12px;color:var(--muted);font-weight:500;">v__VERSION__</span></h1>
          <small>Say It Once → Compile .oxflow.yaml → Replay for $0 → Verified Self-Heal</small>
        </div>
      </div>
      <div class="hdr-right">
        <div class="pill" id="model-pill">Checking model...</div>
        <button class="btn-ghost" id="theme-btn" type="button">Theme</button>
      </div>
    </header>

    <div class="kpis">
      <div class="kpi"><div class="label">$0 Replays</div><div class="val teal" id="kpi-replays">0</div></div>
      <div class="kpi"><div class="label">LLM Calls Avoided (Est.)</div><div class="val sky" id="kpi-avoided">0</div></div>
      <div class="kpi"><div class="label">Time Saved (Est.)</div><div class="val teal" id="kpi-time">0.0s</div></div>
      <div class="kpi"><div class="label">Verified Self-Heals</div><div class="val amber" id="kpi-heals">0</div></div>
    </div>

    <div class="cmd-box">
      <div class="cmd-row">
        <button class="btn-ghost btn-mic" id="mic-btn" type="button" title="Toggle voice input (Option+Space)">Voice</button>
        <input type="text" id="prompt-in" class="grow" placeholder='Describe a task once (e.g. Filter invoices for "Acme Corp" and export report)...' />
        <input type="url" id="url-in" class="url-in" placeholder="Start URL (https://...)" />
        <button class="btn-sky" id="compile-btn" type="button">Run Once &amp; Compile</button>
        <button class="btn-coral" id="cancel-btn" type="button" style="display:none;">Cancel</button>
      </div>
      <div class="sub-row">
        <div>
          <label><input type="checkbox" id="visible-cb" checked /> Live Chrome window + visual overlay</label>
          <span style="margin-left:14px;">Voice toggle: <strong>Option+Space</strong> · Localhost only</span>
        </div>
        <button class="btn-amber" id="demo-btn" type="button">Run 4-Act Self-Healing Demo</button>
      </div>
    </div>

    <div class="grid">
      <div class="card">
        <h2>
          <span>Compiled Workflows (.oxflow.yaml)</span>
          <button class="btn-ghost" id="refresh-btn" type="button" style="padding:5px 10px;font-size:11px;">Refresh</button>
        </h2>
        <div id="flows-list">Loading...</div>
      </div>

      <div class="card">
        <h2>
          <span>Authenticated Live Event Stream</span>
          <button class="btn-ghost" id="clear-btn" type="button" style="padding:5px 10px;font-size:11px;">Clear</button>
        </h2>
        <div class="timeline" id="timeline">
          <div class="ev">Ready. Click "Run 4-Act Self-Healing Demo" or describe a task above.</div>
        </div>
      </div>
    </div>
  </div>

  <div class="modal-bg" id="safety-modal">
    <div class="modal">
      <h3>Safety Gate Confirmation (30s TTL)</h3>
      <p id="safety-msg" style="color:var(--muted);line-height:1.45;"></p>
      <div style="display:flex;gap:10px;justify-content:flex-end;margin-top:16px;">
        <button class="btn-ghost" id="deny-btn" type="button">Cancel Step</button>
        <button class="btn-amber" id="approve-btn" type="button">Approve Once</button>
      </div>
    </div>
  </div>

  <script nonce="__NONCE__">
  (function () {
    "use strict";
    const OX_TOKEN = "__TOKEN__";
    let pendingConfirmId = null;
    let recognition = null;
    let listening = false;
    let streamActive = true;

    function authHeaders(isJson) {
      const h = { "X-OxEarth-Token": OX_TOKEN };
      if (isJson) h["Content-Type"] = "application/json";
      return h;
    }

    function addEvent(text, cls) {
      const box = document.getElementById("timeline");
      const div = document.createElement("div");
      div.className = "ev" + (cls ? " " + cls : "");
      div.textContent = "[" + new Date().toLocaleTimeString() + "] " + String(text);
      box.appendChild(div);
      box.scrollTop = box.scrollHeight;
    }

    function setBusy(busy) {
      document.getElementById("compile-btn").disabled = busy;
      document.getElementById("demo-btn").disabled = busy;
      document.getElementById("cancel-btn").style.display = busy ? "inline-flex" : "none";
    }

    async function postJson(path, body) {
      const res = await fetch(path, {
        method: "POST",
        headers: authHeaders(true),
        body: JSON.stringify(body),
      });
      if (!res.ok) {
        let detail = "HTTP " + res.status;
        try {
          const j = await res.json();
          if (j && j.error) detail = j.error;
        } catch (_e) {}
        addEvent("Request rejected (" + path + "): " + detail, "error");
        return false;
      }
      return true;
    }

    function renderModelPill(data) {
      const pill = document.getElementById("model-pill");
      pill.textContent = "";
      if (data.llm_configured) {
        pill.appendChild(document.createTextNode("Model: "));
        const st = document.createElement("strong");
        st.textContent = String(data.model || "");
        pill.appendChild(st);
      } else {
        pill.appendChild(document.createTextNode("Mode: "));
        const st = document.createElement("strong");
        st.textContent = "Offline Demo";
        pill.appendChild(st);
        pill.appendChild(document.createTextNode(" (set LLM_API_KEY in .env)"));
      }
    }

    function buildFlowCard(f) {
      const card = document.createElement("div");
      card.className = "flow-item";

      const top = document.createElement("div");
      top.className = "flow-top";

      const left = document.createElement("div");
      const title = document.createElement("div");
      title.className = "flow-name";
      title.textContent = String(f.name || f.filename || "");
      const desc = document.createElement("div");
      desc.className = "flow-meta";
      desc.textContent = String(f.source_prompt || f.description || "");
      left.appendChild(title);
      left.appendChild(desc);

      const badges = document.createElement("div");
      const aiMs = f.stats && f.stats.ai_run_ms;
      const repMs = f.stats && f.stats.last_replay_ms;
      const speedBadge = document.createElement("span");
      speedBadge.className = "badge b-teal";
      speedBadge.textContent = (aiMs && repMs) ? (Math.max(1, Math.round(aiMs / repMs)) + "x faster") : "Ready ($0 replay)";
      badges.appendChild(speedBadge);

      if (f.heals > 0) {
        const healBadge = document.createElement("span");
        healBadge.className = "badge b-amber";
        healBadge.textContent = "healed x" + f.heals;
        badges.appendChild(healBadge);
      }

      top.appendChild(left);
      top.appendChild(badges);
      card.appendChild(top);

      const meta = document.createElement("div");
      meta.className = "flow-meta";
      meta.textContent =
        String(f.steps) + " steps · AI: " + (aiMs ? aiMs + " ms" : "-") +
        " · Replay: " + (repMs ? repMs + " ms ($0)" : "-");
      card.appendChild(meta);

      const actions = document.createElement("div");
      actions.className = "flow-actions";

      const varInputs = [];
      const inputsObj = f.inputs || {};
      Object.keys(inputsObj).forEach((k) => {
        const inp = document.createElement("input");
        inp.type = "text";
        inp.className = "var-input";
        inp.dataset.varKey = k;
        inp.placeholder = k;
        inp.value = String(inputsObj[k] || "");
        varInputs.push(inp);
        actions.appendChild(inp);
      });

      const replayBtn = document.createElement("button");
      replayBtn.type = "button";
      replayBtn.className = "btn-teal";
      replayBtn.textContent = "$0 Replay";
      replayBtn.addEventListener("click", async () => {
        const vars = {};
        varInputs.forEach((el) => { vars[el.dataset.varKey] = el.value; });
        const visible = document.getElementById("visible-cb").checked;
        addEvent("Starting $0 Replay of " + f.filename + "...", "replay");
        if (await postJson("/api/replay", { filename: f.filename, variables: vars, headless: !visible })) {
          setBusy(true);
        }
      });
      actions.appendChild(replayBtn);

      const yamlPre = document.createElement("pre");
      yamlPre.className = "yaml";
      yamlPre.style.display = "none";

      const yamlBtn = document.createElement("button");
      yamlBtn.type = "button";
      yamlBtn.className = "btn-ghost";
      yamlBtn.textContent = "YAML";
      yamlBtn.addEventListener("click", async () => {
        if (yamlPre.style.display === "block") { yamlPre.style.display = "none"; return; }
        const res = await fetch("/api/flow?name=" + encodeURIComponent(f.filename), { headers: authHeaders(false) });
        const j = await res.json();
        yamlPre.textContent = String(j.yaml || j.error || "");
        yamlPre.style.display = "block";
      });
      actions.appendChild(yamlBtn);

      card.appendChild(actions);
      card.appendChild(yamlPre);
      return card;
    }

    async function refreshState() {
      const res = await fetch("/api/state", { headers: authHeaders(false) });
      if (!res.ok) { addEvent("State refresh failed: HTTP " + res.status, "error"); return; }
      const data = await res.json();
      renderModelPill(data);
      const l = data.ledger || {};
      document.getElementById("kpi-replays").textContent = String(l.zero_llm_replays || 0);
      document.getElementById("kpi-avoided").textContent = String(l.llm_calls_avoided_est || 0);
      document.getElementById("kpi-time").textContent = (((l.time_saved_ms || 0) / 1000).toFixed(1)) + "s";
      document.getElementById("kpi-heals").textContent = String(l.total_heals || 0);
      setBusy(Boolean(data.busy));

      const list = document.getElementById("flows-list");
      list.textContent = "";
      if (!data.flows || data.flows.length === 0) {
        const empty = document.createElement("div");
        empty.className = "flow-meta";
        empty.textContent = "No compiled workflows yet. Describe a task or run the 4-Act Demo.";
        list.appendChild(empty);
        return;
      }
      data.flows.forEach((f) => list.appendChild(buildFlowCard(f)));
    }

    document.getElementById("theme-btn").addEventListener("click", () => {
      const cur = document.documentElement.getAttribute("data-theme") || "dark";
      document.documentElement.setAttribute("data-theme", cur === "dark" ? "light" : "dark");
    });
    document.getElementById("refresh-btn").addEventListener("click", refreshState);
    document.getElementById("clear-btn").addEventListener("click", () => {
      document.getElementById("timeline").textContent = "";
    });

    document.getElementById("compile-btn").addEventListener("click", async () => {
      const prompt = document.getElementById("prompt-in").value.trim();
      const url = document.getElementById("url-in").value.trim();
      if (!prompt) { addEvent("Enter or speak a task first.", "error"); return; }
      const visible = document.getElementById("visible-cb").checked;
      addEvent('Running once with AI & compiling: "' + prompt + '"', "ai");
      if (await postJson("/api/compile", { prompt: prompt, start_url: url || null, headless: !visible })) {
        setBusy(true);
      }
    });

    document.getElementById("demo-btn").addEventListener("click", async () => {
      const visible = document.getElementById("visible-cb").checked;
      addEvent("Launching 4-Act Demo (AI Compile -> $0 Replay -> UI Break Self-Heal -> $0 Replay)...", "ai");
      if (await postJson("/api/demo", { headless: !visible })) {
        setBusy(true);
      }
    });

    document.getElementById("cancel-btn").addEventListener("click", async () => {
      await postJson("/api/cancel", {});
      addEvent("Cancel signal sent.", "error");
    });

    async function respondSafety(allow) {
      if (!pendingConfirmId) return;
      const cid = pendingConfirmId;
      pendingConfirmId = null;
      document.getElementById("safety-modal").classList.remove("open");
      await postJson("/api/confirm", { id: cid, allow: allow });
    }
    document.getElementById("deny-btn").addEventListener("click", () => respondSafety(false));
    document.getElementById("approve-btn").addEventListener("click", () => respondSafety(true));

    function toggleVoice() {
      const SR = window.SpeechRecognition || window.webkitSpeechRecognition;
      if (!SR) { addEvent("Browser SpeechRecognition unavailable; type your task instead.", "error"); return; }
      const btn = document.getElementById("mic-btn");
      if (listening && recognition) { recognition.stop(); return; }
      recognition = new SR();
      recognition.continuous = false;
      recognition.interimResults = true;
      recognition.lang = "en-US";
      recognition.onstart = () => { listening = true; btn.classList.add("listening"); btn.textContent = "Listening..."; };
      recognition.onresult = (e) => {
        document.getElementById("prompt-in").value = Array.from(e.results).map((r) => r[0].transcript).join("");
      };
      recognition.onend = () => { listening = false; btn.classList.remove("listening"); btn.textContent = "Voice"; };
      recognition.onerror = (e) => { addEvent("Mic error: " + e.error, "error"); };
      recognition.start();
    }
    document.getElementById("mic-btn").addEventListener("click", toggleVoice);
    window.addEventListener("keydown", (e) => {
      if (e.altKey && e.code === "Space") { e.preventDefault(); toggleVoice(); }
    });

    // Authenticated fetch streaming with reliable reconnect on both errors AND clean EOF
    async function connectEventStream() {
      if (!streamActive) return;
      try {
        const res = await fetch("/api/events", { headers: authHeaders(false) });
        if (!res.ok || !res.body) throw new Error("SSE HTTP " + res.status);
        const reader = res.body.getReader();
        const decoder = new TextDecoder();
        let buf = "";
        while (true) {
          const chunk = await reader.read();
          if (chunk.done) break;
          buf += decoder.decode(chunk.value, { stream: true });
          const frames = buf.split("\\n\\n");
          buf = frames.pop() || "";
          for (const frame of frames) {
            const line = frame.split("\\n").find((l) => l.startsWith("data: "));
            if (!line) continue;
            handleStreamEvent(JSON.parse(line.slice(6)));
          }
        }
      } catch (_err) {
        // Reconnect scheduled in finally
      } finally {
        if (streamActive) setTimeout(connectEventStream, 2000);
      }
    }

    function handleStreamEvent(ev) {
      if (ev.type === "ping") return;
      if (ev.type === "confirm_request") {
        pendingConfirmId = ev.id;
        document.getElementById("safety-msg").textContent =
          String(ev.step_id) + " (" + String(ev.action) + ": " + String(ev.intent) + ") — " + String(ev.reason);
        document.getElementById("safety-modal").classList.add("open");
        return;
      }
      if (ev.type === "step_done") {
        addEvent("[" + ev.mode + "] " + ev.step.id + " " + ev.step.action + " -> " + ev.result, ev.mode === "ai" ? "ai" : "replay");
      } else if (ev.type === "drift") {
        addEvent("[DRIFT] " + ev.step_id + " selector broke — waking AI to self-heal...", "healed");
      } else if (ev.type === "healed") {
        addEvent("[SELF-HEALED] " + ev.step_id + ": " + ev.old_target + " -> " + ev.new_target + " (" + ev.reason + ")", "healed");
      } else if (ev.type === "info") {
        addEvent(ev.message, ev.kind || "");
      } else if (ev.type === "error") {
        addEvent("ERROR: " + ev.message, "error");
        setBusy(false);
      } else if (ev.type === "run_done") {
        addEvent("DONE (" + ev.mode + "): " + ev.summary + " [" + ev.elapsed_ms + " ms, " + ev.llm_calls + " LLM calls]", ev.mode === "compile" ? "ai" : "replay");
        setBusy(false);
        refreshState();
      }
    }

    window.addEventListener("beforeunload", () => { streamActive = false; });
    refreshState();
    connectEventStream();
  })();
  </script>
</body>
</html>
"""


class StudioState:
    def __init__(self, flows_dir: Path = Path("flows"), token: str = ""):
        self.flows_dir = flows_dir
        self.flows_dir.mkdir(parents=True, exist_ok=True)
        self.runtime_root = ensure_private_runtime_root()
        self.token = token or secrets.token_hex(32)
        self.csp_nonce = secrets.token_hex(16)
        self.redactor = SecretRedactor.from_environment([self.token])
        self.ledger = SavingsLedger()
        self._lock = threading.Lock()
        self._subscribers: List[queue.Queue] = []
        self._pending_confirms: Dict[str, Dict[str, Any]] = {}
        self._busy = False
        self._closed = False
        self._active_cancel: Optional[threading.Event] = None

    def close(self) -> None:
        with self._lock:
            self._closed = True
            if self._active_cancel is not None:
                self._active_cancel.set()
            subs = list(self._subscribers)
            confirms = list(self._pending_confirms.values())
            self._pending_confirms.clear()
        for box in confirms:
            box["allow"] = False
            box["event"].set()
        for q in subs:
            try:
                q.put_nowait(None)
            except queue.Full:
                try:
                    q.get_nowait()
                    q.put_nowait(None)
                except Exception:
                    pass

    def subscribe(self) -> queue.Queue:
        q: queue.Queue = queue.Queue(maxsize=200)
        with self._lock:
            self._subscribers.append(q)
        return q

    def unsubscribe(self, q: queue.Queue) -> None:
        with self._lock:
            if q in self._subscribers:
                self._subscribers.remove(q)

    def broadcast(self, event: Dict[str, Any], high_priority: bool = False) -> None:
        safe_event = self.redactor.redact_obj(event)
        with self._lock:
            subs = list(self._subscribers)
        for q in subs:
            try:
                q.put_nowait(safe_event)
            except queue.Full:
                if high_priority:
                    try:
                        q.get_nowait()
                        q.put_nowait(safe_event)
                    except Exception:
                        pass

    def ask_confirm(self, step: FlowStep, reason: str) -> bool:
        cid = uuid.uuid4().hex[:10]
        evt = threading.Event()
        box: Dict[str, Any] = {"event": evt, "allow": False}
        with self._lock:
            cancelled = self._active_cancel
            if self._closed or (cancelled is not None and cancelled.is_set()):
                return False
            self._pending_confirms[cid] = box
        self.broadcast(
            {
                "type": "confirm_request",
                "id": cid,
                "step_id": step.id,
                "action": step.action,
                "intent": step.intent,
                "reason": reason,
            },
            high_priority=True,
        )
        # Aligned cleanly below SafetyGate's 30s approval TTL
        evt.wait(timeout=28)
        with self._lock:
            self._pending_confirms.pop(cid, None)
            return bool(box["allow"]) and not (cancelled is not None and cancelled.is_set())

    def resolve_confirm(self, cid: str, allow: bool) -> None:
        with self._lock:
            box = self._pending_confirms.pop(cid, None)
            if box:
                box["allow"] = bool(allow)
                box["event"].set()

    def cancel_active(self) -> None:
        with self._lock:
            if self._active_cancel is not None:
                self._active_cancel.set()
            confirms = list(self._pending_confirms.values())
            self._pending_confirms.clear()
        for box in confirms:
            box["allow"] = False
            box["event"].set()

    def _make_llm(self, allow_offline_demo: bool = False) -> Any:
        cfg = LLMConfig.from_env()
        if cfg.api_key or _is_loopback_base_url(cfg.base_url):
            self.redactor.register(cfg.api_key)
            return LiteLLMClient(cfg, redactor=self.redactor)
        if allow_offline_demo:
            return OfflineDemoLLM()
        return None

    def get_snapshot(self) -> Dict[str, Any]:
        cfg = LLMConfig.from_env()
        flows: List[Dict[str, Any]] = []
        if self.flows_dir.is_dir():
            for p in sorted(self.flows_dir.glob("*.oxflow.yaml"), key=lambda x: x.stat().st_mtime, reverse=True):
                try:
                    yaml_text = safe_read_flow_in_dir(self.flows_dir, p.name)
                    fl = Flow.loads(yaml_text)
                    flows.append(
                        {
                            "filename": p.name,
                            "name": fl.name,
                            "completed": fl.completed,
                            "description": fl.description,
                            "source_prompt": fl.source_prompt,
                            "steps": len(fl.steps),
                            "inputs": fl.inputs,
                            "stats": fl.stats,
                            "heals": sum(s.healed_count for s in fl.steps),
                        }
                    )
                except Exception:
                    continue
        with self._lock:
            busy = self._busy
        return {
            "version": __version__,
            "llm_configured": bool(cfg.api_key or _is_loopback_base_url(cfg.base_url)),
            "model": cfg.model,
            "busy": busy,
            "ledger": self.ledger.load(),
            "flows": flows,
        }

    def start_background(self, fn: Any) -> bool:
        with self._lock:
            if self._busy or self._closed:
                return False
            self._busy = True
            cancelled = self._active_cancel = threading.Event()

        def _wrap() -> None:
            try:
                fn(cancelled)
            except WorkflowCancelled as exc:
                self.broadcast({"type": "info", "message": str(exc)})
            except Exception as exc:
                self.broadcast({"type": "error", "message": self.redactor.redact(str(exc))})
            finally:
                with self._lock:
                    self._active_cancel = None
                    self._busy = False

        threading.Thread(target=_wrap, daemon=True).start()
        return True


def _make_handler(state: StudioState, bound_port_ref: Dict[str, int]):
    html_bytes = (
        _STUDIO_HTML.replace("__VERSION__", __version__)
        .replace("__TOKEN__", state.token)
        .replace("__NONCE__", state.csp_nonce)
        .encode("utf-8")
    )
    csp_header = (
        f"default-src 'self'; script-src 'nonce-{state.csp_nonce}'; "
        "style-src 'unsafe-inline'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'"
    )

    class Handler(BaseHTTPRequestHandler):
        def _allowed_hosts(self) -> set:
            port = bound_port_ref["port"]
            return {f"127.0.0.1:{port}", f"localhost:{port}"}

        def _studio_blocked_origins(self) -> List[str]:
            port = bound_port_ref["port"]
            return [f"http://127.0.0.1:{port}", f"http://localhost:{port}"]

        def _check_host_and_origin(self) -> bool:
            host = (self.headers.get("Host") or "").strip().lower()
            if host not in self._allowed_hosts():
                self._send_json(403, {"error": "Blocked invalid Host header (DNS rebinding protection)"})
                return False
            origin = (self.headers.get("Origin") or "").strip().lower()
            if origin:
                allowed_origins = {f"http://{h}" for h in self._allowed_hosts()}
                if origin not in allowed_origins:
                    self._send_json(403, {"error": "Blocked cross-origin request"})
                    return False
            return True

        def _check_api_auth(self) -> bool:
            if not self._check_host_and_origin():
                return False
            supplied = self.headers.get("X-OxEarth-Token") or ""
            if not hmac.compare_digest(state.token, supplied):
                self._send_json(401, {"error": "Missing or invalid X-OxEarth-Token"})
                return False
            return True

        def _send_json(self, code: int, payload: Dict[str, Any]) -> None:
            body = json.dumps(payload).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _read_json(self) -> Dict[str, Any]:
            length = int(self.headers.get("Content-Length", "0"))
            if length > 1_048_576:
                raise ValueError("Payload exceeds 1 MiB limit")
            raw = self.rfile.read(length) if length > 0 else b"{}"
            parsed = json.loads(raw.decode("utf-8"))
            if not isinstance(parsed, dict):
                raise ValueError("Expected JSON object body")
            return parsed

        def do_GET(self) -> None:
            if self.path == "/" or self.path.startswith("/?"):
                if not self._check_host_and_origin():
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Cache-Control", "no-store")
                self.send_header("X-Frame-Options", "DENY")
                self.send_header("Content-Security-Policy", csp_header)
                self.send_header("Content-Length", str(len(html_bytes)))
                self.end_headers()
                self.wfile.write(html_bytes)
                return

            if not self._check_api_auth():
                return

            if self.path == "/api/state":
                self._send_json(200, state.get_snapshot())
                return

            if self.path.startswith("/api/flow?name="):
                qs = parse_qs(urlparse(self.path).query)
                filename = qs.get("name", [""])[0]
                try:
                    content = safe_read_flow_in_dir(state.flows_dir, filename)
                except (RuntimeSecurityError, OSError):
                    self._send_json(404, {"error": "Flow not found or path refused"})
                    return
                self._send_json(200, {"yaml": content})
                return

            if self.path == "/api/events":
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Cache-Control", "no-store")
                self.send_header("Connection", "keep-alive")
                self.end_headers()
                q = state.subscribe()
                try:
                    while True:
                        try:
                            ev = q.get(timeout=15)
                        except queue.Empty:
                            ev = {"type": "ping"}
                        if ev is None:
                            break
                        chunk = f"data: {json.dumps(ev)}\n\n".encode("utf-8")
                        self.wfile.write(chunk)
                        self.wfile.flush()
                except Exception:
                    pass
                finally:
                    state.unsubscribe(q)
                return

            self._send_json(404, {"error": "Not found"})

        def do_POST(self) -> None:
            if not self._check_api_auth():
                return
            try:
                data = self._read_json()
            except Exception as exc:
                self._send_json(400, {"error": str(exc)})
                return

            if self.path == "/api/confirm":
                state.resolve_confirm(str(data.get("id", "")), bool(data.get("allow", False)))
                self._send_json(200, {"ok": True})
                return

            if self.path == "/api/cancel":
                state.cancel_active()
                self._send_json(200, {"ok": True})
                return

            if self.path == "/api/compile":
                prompt = str(data.get("prompt", "")).strip()
                if not prompt:
                    self._send_json(400, {"error": "Prompt cannot be empty"})
                    return
                start_url = data.get("start_url")
                headless = bool(data.get("headless", False))
                slug = re.sub(r"[^a-z0-9]+", "-", prompt.lower()).strip("-")[:40] or "workflow"
                out_path = state.flows_dir / validate_flow_filename(f"{slug}.oxflow.yaml")
                blocked = self._studio_blocked_origins()

                def _job(cancelled: threading.Event) -> None:
                    llm = state._make_llm(allow_offline_demo=False)
                    if llm is None:
                        raise RuntimeError("Configure LLM_API_KEY in .env (or use the 4-Act Demo) before compiling.")
                    browser = BrowserLane(
                        headless=headless,
                        visual=not headless,
                        visual_delay_ms=250 if not headless else 0,
                        blocked_origins=blocked,
                        allow_loopback=False,
                    )
                    gate = SafetyGate(
                        allow_test_decider=False,
                        blocked_origins=blocked,
                        allow_loopback=False,
                    )
                    runner = FlowRunner(
                        browser=browser,
                        desktop=DesktopLane(),
                        gate=gate,
                        redactor=state.redactor,
                        on_event=state.broadcast,
                        ledger=state.ledger,
                        cancel_event=cancelled,
                    )
                    try:
                        runner.run_and_compile(
                            prompt=prompt,
                            flow_name=slug,
                            out_path=out_path,
                            llm=llm,
                            start_url=start_url,
                            default_lane="browser",
                            allowed_lanes=["browser"],
                            confirm_cb=state.ask_confirm,
                        )
                    finally:
                        browser.close()

                if not state.start_background(_job):
                    self._send_json(409, {"error": "Another task is currently running"})
                    return
                self._send_json(202, {"started": True})
                return

            if self.path == "/api/replay":
                filename = str(data.get("filename", ""))
                try:
                    yaml_text = safe_read_flow_in_dir(state.flows_dir, filename)
                    loaded_flow = Flow.loads(yaml_text)
                except (RuntimeSecurityError, OSError):
                    self._send_json(404, {"error": "Invalid or missing flow filename"})
                    return
                except (yaml.YAMLError, ValueError, KeyError, TypeError, AttributeError):
                    self._send_json(400, {"error": "Invalid workflow YAML or schema"})
                    return
                flow_path = state.flows_dir / filename
                headless = bool(data.get("headless", False))
                variables = data.get("variables") or {}
                allow_loopback = bool(data.get("allow_loopback", False))
                blocked = self._studio_blocked_origins()

                def _job(cancelled: threading.Event) -> None:
                    llm = state._make_llm(allow_offline_demo=False)
                    browser = BrowserLane(
                        headless=headless,
                        visual=not headless,
                        visual_delay_ms=200 if not headless else 0,
                        blocked_origins=blocked,
                        allow_loopback=allow_loopback,
                    )
                    gate = SafetyGate(
                        allow_test_decider=False,
                        blocked_origins=blocked,
                        allow_loopback=allow_loopback,
                    )
                    runner = FlowRunner(
                        browser=browser,
                        desktop=DesktopLane(),
                        gate=gate,
                        redactor=state.redactor,
                        on_event=state.broadcast,
                        ledger=state.ledger,
                        cancel_event=cancelled,
                    )
                    try:
                        runner.replay(
                            flow_path=flow_path,
                            flow_override=loaded_flow,
                            llm=llm,
                            self_heal=llm is not None,
                            variables=variables,
                            confirm_cb=state.ask_confirm,
                        )
                    finally:
                        browser.close()

                if not state.start_background(_job):
                    self._send_json(409, {"error": "Another task is currently running"})
                    return
                self._send_json(202, {"started": True})
                return

            if self.path == "/api/demo":
                headless = bool(data.get("headless", False))
                flow_path = state.flows_dir / "demo-invoice-export.oxflow.yaml"
                blocked = self._studio_blocked_origins()

                def _job(cancelled: threading.Event) -> None:
                    llm = state._make_llm(allow_offline_demo=True)
                    with DemoServer() as srv:
                        browser = BrowserLane(
                            headless=headless,
                            visual=not headless,
                            visual_delay_ms=350 if not headless else 0,
                            blocked_origins=blocked,
                            allow_loopback=True,
                        )
                        gate = SafetyGate(
                            allow_test_decider=False,
                            blocked_origins=blocked,
                            allow_loopback=True,
                        )
                        runner = FlowRunner(
                            browser=browser,
                            desktop=DesktopLane(),
                            gate=gate,
                            redactor=state.redactor,
                            on_event=state.broadcast,
                            ledger=state.ledger,
                            cancel_event=cancelled,
                        )
                        try:
                            state.broadcast({"type": "info", "kind": "ai", "message": "Act 1/4: AI runs once & compiles .oxflow.yaml"})
                            runner.run_and_compile(
                                prompt='Filter invoices for "Acme Corp" and export the report',
                                flow_name="demo-invoice-export",
                                out_path=flow_path,
                                llm=llm,
                                start_url=srv.v1_url,
                                inputs={"client": "Acme Corp"},
                                auto_confirm=True,
                            )
                            state.broadcast({"type": "info", "kind": "replay", "message": "Act 2/4: Instant $0 Replay (0 LLM calls)"})
                            runner.replay(flow_path=flow_path, llm=llm, auto_confirm=True)
                            state.broadcast({"type": "info", "kind": "healed", "message": "Act 3/4: UI redesigned (v1 -> v2) — Verified Self-Heal!"})
                            runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
                            state.broadcast({"type": "info", "kind": "replay", "message": "Act 4/4: Re-Replay on v2 — back to $0 & 0 LLM calls!"})
                            runner.replay(flow_path=flow_path, llm=llm, override_url=srv.v2_url, auto_confirm=True)
                        finally:
                            browser.close()

                if not state.start_background(_job):
                    self._send_json(409, {"error": "Another task is currently running"})
                    return
                self._send_json(202, {"started": True})
                return

            self._send_json(404, {"error": "Not found"})

        def log_message(self, format: str, *args: object) -> None:
            return

    return Handler


def _open_app_window(url: str) -> None:
    sys_name = platform.system()
    candidates: List[List[str]] = []
    if sys_name == "Darwin":
        chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        if Path(chrome).exists():
            candidates.append([chrome, f"--app={url}", "--window-size=1180,820"])
    elif sys_name == "Windows":
        roots = [
            os.environ.get("LOCALAPPDATA", ""),
            os.environ.get("PROGRAMFILES", ""),
            os.environ.get("PROGRAMFILES(X86)", ""),
        ]
        rel_bins = [
            r"Google\Chrome\Application\chrome.exe",
            r"Microsoft\Edge\Application\msedge.exe",
        ]
        for root in roots:
            if not root:
                continue
            for rel in rel_bins:
                exe = Path(root) / rel
                if exe.exists():
                    candidates.append([str(exe), f"--app={url}", "--window-size=1180,820"])
        for name in ("chrome", "msedge"):
            found = shutil.which(name)
            if found:
                candidates.append([found, f"--app={url}", "--window-size=1180,820"])

    popen_kwargs: Dict[str, Any] = {
        "stdin": subprocess.DEVNULL,
        "stdout": subprocess.DEVNULL,
        "stderr": subprocess.DEVNULL,
    }
    if sys_name == "Windows":
        popen_kwargs["creationflags"] = (
            getattr(subprocess, "DETACHED_PROCESS", 0)
            | getattr(subprocess, "CREATE_NEW_PROCESS_GROUP", 0)
        )

    for cmd in candidates:
        try:
            subprocess.Popen(cmd, **popen_kwargs)
            return
        except Exception:
            continue
    webbrowser.open(url)


def run_studio(port: int = 8769, open_browser: bool = True, flows_dir: Path = Path("flows")) -> int:
    state = StudioState(flows_dir=flows_dir)
    port_ref = {"port": port}
    server = ThreadingHTTPServer(("127.0.0.1", port), _make_handler(state, port_ref))
    port_ref["port"] = server.server_address[1]
    url = f"http://127.0.0.1:{port_ref['port']}"
    print(f"OxEarth Studio running at {url} (Ctrl+C to stop)")
    if open_browser:
        threading.Timer(0.4, lambda: _open_app_window(url)).start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nStopping OxEarth Studio.")
    finally:
        state.close()
        server.server_close()
    return 0
