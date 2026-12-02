"use strict";
const $ = (s) => document.querySelector(s);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const ic = (name, cls = "ic") => `<svg class="${cls}"><use href="#i-${name}"/></svg>`;
const iconBtn = (name, label) => { const b = el("button", "icon-btn sm"); b.innerHTML = ic(name); b.title = label; b.setAttribute("aria-label", label); return b; };
const GB = 1024 ** 3, fmtGB = (b) => (b / GB).toFixed(1) + " GB";

const S = { conv: null, workspaces: [], status: null, models: [], abort: null, generating: false, switching: false, tab: "changes", repoRoot: null };

async function api(path, opts = {}) {
  if (opts.json !== undefined) { opts.body = JSON.stringify(opts.json); opts.headers = { "Content-Type": "application/json" }; delete opts.json; }
  const r = await fetch(path, opts);
  const data = r.headers.get("content-type")?.includes("json") ? await r.json() : await r.text();
  if (!r.ok) throw new Error(data?.detail || data || r.statusText);
  return data;
}
function showError(msg) { const b = $("#errorBar"); b.hidden = !msg; b.textContent = msg || ""; }

/* ---------- markdown (escape first, then a small safe subset) ---------- */
function md(src) {
  const blocks = [];
  src = src.replace(/```([\w+-]*)\n?([\s\S]*?)(```|$)/g, (_, lang, code) => {
    blocks.push(`<div class="code"><div class="bar"><span>${esc(lang || "code")}</span><button class="copy">Copy</button></div><pre>${esc(code.replace(/\n$/, ""))}</pre></div>`);
    return `\u0000${blocks.length - 1}\u0000`;
  });
  const inline = (t) => esc(t)
    .replace(/`([^`]+)`/g, "<code>$1</code>")
    .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>")
    .replace(/(^|[^*])\*([^*\s][^*]*)\*/g, "$1<em>$2</em>")
    .replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noopener noreferrer">$1</a>');
  const out = []; let list = null;
  const close = () => { if (list) { out.push(`</${list}>`); list = null; } };
  for (const line of src.split("\n")) {
    let m;
    if (/^\u0000\d+\u0000$/.test(line.trim())) { close(); out.push(blocks[+line.trim().slice(1, -1)]); }
    else if ((m = line.match(/^(#{1,3})\s+(.*)/))) { close(); out.push(`<h${m[1].length}>${inline(m[2])}</h${m[1].length}>`); }
    else if ((m = line.match(/^\s*[-*]\s+(.*)/))) { if (list !== "ul") { close(); out.push("<ul>"); list = "ul"; } out.push(`<li>${inline(m[1])}</li>`); }
    else if ((m = line.match(/^\s*\d+[.)]\s+(.*)/))) { if (list !== "ol") { close(); out.push("<ol>"); list = "ol"; } out.push(`<li>${inline(m[1])}</li>`); }
    else if (!line.trim()) { close(); }
    else { close(); out.push(`<p>${inline(line)}</p>`); }
  }
  close();
  return out.join("").replace(/\u0000(\d+)\u0000/g, (_, i) => blocks[+i]);
}
document.addEventListener("click", (e) => {
  if (e.target.classList.contains("copy")) {
    navigator.clipboard.writeText(e.target.closest(".code").querySelector("pre").textContent);
    e.target.textContent = "Copied"; setTimeout(() => (e.target.textContent = "Copy"), 1200);
  }
  if (!e.target.closest(".picker")) closeMenu();
});

function diffEl(diff) {
  const pre = el("pre", "diff");
  for (const l of diff.split("\n")) {
    const cls = l.startsWith("@@") ? "h" : l.startsWith("+") && !l.startsWith("+++") ? "a" : l.startsWith("-") && !l.startsWith("---") ? "d" : "";
    pre.append(el("span", cls, l || " "));
  }
  return pre;
}

/* ---------- status + model picker ---------- */
async function pollStatus() {
  try {
    const s = await api("/api/status"); S.status = s;
    let state = s.state;
    let label = { ready: "Ready", loading: "Loading", stopped: "Idle", error: "Error" }[s.state] || s.state;
    if (s.phase === "initializing") { state = "initializing"; label = "Starting"; }
    else if (S.switching) { state = "loading"; label = "Switching"; }
    else if ((S.generating || s.busy) && s.state === "ready") { state = "generating"; label = "Generating"; }
    $("#modelBtn").className = "model-btn st-" + state;
    $("#modelName").textContent = s.model.label;
    $("#statusText").textContent = label;
    $("#pulse").hidden = !(state === "generating" || state === "loading");
    if (s.state === "error") showError(s.error); else if (S.lastEngineError && $("#errorBar").textContent === S.lastEngineError) showError("");
    S.lastEngineError = s.state === "error" ? s.error : null;
    $("#sendBtn").disabled = s.state !== "ready" || S.generating;
    if (S.tab === "system") renderSystem();
  } catch {
    $("#modelBtn").className = "model-btn st-error"; $("#statusText").textContent = "Backend offline";
  }
}
function closeMenu() { $("#modelMenu").hidden = true; $("#modelBtn").setAttribute("aria-expanded", "false"); }
async function openMenu() {
  S.models = await api("/api/models");
  const menu = $("#modelMenu"); menu.replaceChildren();
  for (const m of S.models) {
    const o = el("button", "opt"); o.setAttribute("role", "option"); o.setAttribute("aria-selected", m.active);
    o.disabled = !m.available || S.generating;
    o.innerHTML = `<span class="n">${esc(m.label)}</span>${m.active ? ic("check") : ""}<span class="d">${esc(m.note || "")}</span>` + (m.missing ? `<span class="miss">${esc(m.missing)}</span>` : "");
    o.onclick = () => selectModel(m);
    menu.append(o);
  }
  menu.append(el("div", "menu-foot", S.generating ? "Stop the current answer to switch models." : "Switching unloads the current model and loads the new one."));
  menu.hidden = false; $("#modelBtn").setAttribute("aria-expanded", "true");
}
async function selectModel(m) {
  closeMenu(); if (m.active) return;
  S.switching = true; pollStatus();
  try { await api("/api/models/select", { method: "POST", json: { id: m.id } }); showError(""); }
  catch (e) { showError(e.message); }
  S.switching = false; settingsCache = null; pollStatus();
}
$("#modelBtn").onclick = (e) => { e.stopPropagation(); $("#modelMenu").hidden ? openMenu() : closeMenu(); };

/* ---------- conversations ---------- */
async function loadConvs() {
  const convs = await api("/api/conversations?search=" + encodeURIComponent($("#convSearch").value));
  const list = $("#convList"); list.replaceChildren();
  if (!convs.length) list.append(el("p", "note", $("#convSearch").value ? "No chats match." : "Your chats appear here."));
  for (const c of convs) {
    const row = el("div", "conv" + (S.conv?.id === c.id ? " active" : ""));
    row.tabIndex = 0;
    const t = el("span", "t", c.title); row.append(t);
    const act = el("span", "act"), rn = iconBtn("edit", "Rename"), del = iconBtn("trash", "Delete");
    act.append(rn, del); row.append(act);
    row.onclick = () => openConv(c.id);
    row.onkeydown = (e) => { if (e.key === "Enter" && e.target === row) openConv(c.id); };
    rn.onclick = (e) => { e.stopPropagation(); renameInline(t, c); };
    del.onclick = async (e) => {
      e.stopPropagation();
      if (!confirm(`Delete the chat "${c.title}"? This cannot be undone.`)) return;
      await api(`/api/conversations/${c.id}`, { method: "DELETE" });
      if (S.conv?.id === c.id) { S.conv = null; renderConv(); }
      loadConvs();
    };
    list.append(row);
  }
}
function renameInline(t, c) {
  const inp = el("input"); inp.value = c.title; t.replaceWith(inp); inp.focus(); inp.select();
  let done = false;
  const finish = async (save) => { if (done) return; done = true; if (save && inp.value.trim()) await api(`/api/conversations/${c.id}`, { method: "PATCH", json: { title: inp.value.trim() } }); loadConvs(); if (S.conv?.id === c.id) openConv(c.id); };
  inp.onkeydown = (e) => { if (e.key === "Enter") finish(true); if (e.key === "Escape") finish(false); };
  inp.onblur = () => finish(true); inp.onclick = (e) => e.stopPropagation();
}
async function openConv(id) { S.conv = await api(`/api/conversations/${id}`); renderConv(); loadConvs(); }
async function ensureConv() {
  if (!S.conv) { const ws = $("#wsSelect").value || null; S.conv = { ...(await api("/api/conversations", { method: "POST", json: { workspace: ws } })), messages: [], attachments: [] }; loadConvs(); }
  return S.conv;
}

function renderConv() {
  const box = $("#messages"); box.replaceChildren();
  $("#convTitle").textContent = S.conv?.title || "New chat";
  $("#wsSelect").value = S.conv?.workspace || "";
  renderAttachments();
  if (!S.conv || !S.conv.messages.length) { box.append(emptyState()); return; }
  for (const m of S.conv.messages) {
    if (m.role === "user") box.append(userMsg(m.content));
    else if (m.role === "assistant") {
      const v = assistantMsg();
      if (m.meta?.reasoning) v.think(m.meta.reasoning);
      for (const t of m.meta?.tools || []) v.toolDone(t);
      v.setText(m.content, false); if (m.meta?.stats) v.stats(m.meta.stats);
      box.append(v.node);
    }
  }
  box.scrollTop = box.scrollHeight;
}
const STARTERS = [
  "Explain how this repository is structured and where to start reading.",
  "Find the bug behind the failing test and propose a fix.",
  "Write unit tests for the most important module.",
  "Review my uncommitted changes.",
];
function emptyState() {
  const d = el("div", "empty");
  d.innerHTML = `<img src="/static/zeus.svg" alt="" class="logo-xl"><h1>What are we building?</h1>
    <p>Choose a workspace in the top bar so ZEUS can read your repo, propose edits and run checks you approve. Everything stays on this PC.</p>`;
  const g = el("div", "starters");
  for (const s of STARTERS) { const b = el("button", "starter", s); b.onclick = () => { $("#input").value = s; autosize(); $("#input").focus(); }; g.append(b); }
  d.append(g); return d;
}
function renderAttachments() {
  const bar = $("#attachBar"), a = S.conv?.attachments || [];
  bar.hidden = !a.length; bar.replaceChildren(...a.map((x) => { const c = el("span", "chip"); c.innerHTML = ic("file") + esc(`${x.name}  ${(x.size / 1024).toFixed(1)} KB`); return c; }));
}
function userMsg(text) {
  const m = el("div", "msg user"); m.append(el("div", "bubble", text)); return m;
}
function assistantMsg() {
  const m = el("div", "msg assistant"); const av = el("img", "av"); av.src = "/static/zeus.svg"; av.alt = "";
  const body = el("div", "body");
  const extra = el("div"); const txt = el("div", "md"); const foot = el("div", "stats");
  body.append(extra, txt, foot); m.append(av, body);
  let think = null, raw = "";
  const v = {
    node: m,
    think(t) { if (!think) { think = el("details", "think"); think.append(el("summary", null, "Reasoning"), el("div")); extra.prepend(think); } think.lastChild.textContent += t; },
    setText(t, live = true) { raw = t; txt.innerHTML = md(t); txt.classList.toggle("caret", live); },
    add(t) { v.setText(raw + t); },
    toolStart(t) { const d = el("details", "tool"); d.innerHTML = `<summary>${ic("tool")}<span class="tn">${esc(t.tool)}</span><span class="st">Running</span></summary><pre>${esc(t.args)}</pre>`; extra.append(d); return d; },
    toolDone(t, d) {
      d = d || v.toolStart(t); const st = d.querySelector(".st"), fail = t.result?.startsWith("ERROR");
      st.textContent = fail ? "Failed" : "Done"; st.classList.toggle("fail", !!fail);
      d.querySelector("pre").textContent = `${t.args}\n\n${t.result || ""}`;
    },
    card(c) { extra.append(c); },
    stats(s) {
      if (!s?.tok_per_s) return;
      foot.replaceChildren(el("span", null, `${s.tokens ?? "?"} tokens`), el("span", null, `${s.tok_per_s.toFixed(2)} tok/s`));
      if (s.prompt_tok_per_s) foot.append(el("span", null, `prompt ${s.prompt_tok_per_s.toFixed(0)} tok/s`));
    },
    done() { txt.classList.remove("caret"); },
  };
  return v;
}

/* ---------- chat streaming ---------- */
async function send(text) {
  const conv = await ensureConv();
  showError("");
  const box = $("#messages"); box.querySelector(".empty")?.remove();
  box.append(userMsg(text));
  const v = assistantMsg(); box.append(v.node); v.setText("");
  box.scrollTop = box.scrollHeight;
  setGenerating(true);
  const ctrl = new AbortController(); S.abort = ctrl;
  let lastTool = null;
  try {
    const r = await fetch(`/api/conversations/${conv.id}/chat`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ content: text }), signal: ctrl.signal });
    if (!r.ok) throw new Error((await r.json()).detail || r.statusText);
    const reader = r.body.getReader(), dec = new TextDecoder(); let buf = "";
    for (;;) {
      const { value, done } = await reader.read(); if (done) break;
      buf += dec.decode(value, { stream: true });
      let i;
      while ((i = buf.indexOf("\n\n")) >= 0) {
        const line = buf.slice(0, i); buf = buf.slice(i + 2);
        if (!line.startsWith("data: ")) continue;
        const ev = JSON.parse(line.slice(6));
        const stick = box.scrollHeight - box.scrollTop - box.clientHeight < 80;
        if (ev.type === "token") v.add(ev.text);
        else if (ev.type === "reasoning") v.think(ev.text);
        else if (ev.type === "tool_start") lastTool = v.toolStart(ev);
        else if (ev.type === "tool_end") v.toolDone(ev, lastTool);
        else if (ev.type === "change") { v.card(changeCard(ev.change)); refreshChanges(); }
        else if (ev.type === "approval") v.card(approvalCard(ev));
        else if (ev.type === "stats") { v.stats(ev.stats); $("#genInfo").textContent = ev.stats.tok_per_s ? `Last answer: ${ev.stats.tok_per_s.toFixed(2)} tokens per second` : ""; }
        else if (ev.type === "error") showError(ev.text);
        else if (ev.type === "notice") v.card(el("div", "note", ev.text));
        if (stick) box.scrollTop = box.scrollHeight;
      }
    }
  } catch (e) {
    if (e.name !== "AbortError") showError(e.message); else v.card(el("div", "note", "Stopped. The partial answer is saved."));
  } finally {
    v.done(); setGenerating(false); S.abort = null;
    S.conv = await api(`/api/conversations/${conv.id}`); $("#convTitle").textContent = S.conv.title; loadConvs();
  }
}
function setGenerating(on) { S.generating = on; $("#stopBtn").hidden = !on; $("#sendBtn").hidden = on; pollStatus(); }

function changeCard(ch) {
  const c = el("div", "card"); c.dataset.change = ch.id;
  const hd = el("div", "hd"); hd.append(el("span", "path", ch.path), el("span", "tag " + ch.status, { pending: "Waiting for review", applied: "Applied", rejected: "Rejected", stale: "Outdated" }[ch.status] || ch.status));
  c.append(hd);
  if (ch.explanation) c.append(el("div", "ex", ch.explanation));
  c.append(diffEl(ch.diff));
  if (ch.status === "pending") {
    const acts = el("div", "acts"), ok = el("button", "btn ok sm"), no = el("button", "btn sm");
    ok.innerHTML = ic("check") + "Apply"; no.innerHTML = ic("x") + "Reject";
    ok.onclick = () => decideChange(ch.id, "apply"); no.onclick = () => decideChange(ch.id, "reject");
    acts.append(ok, no, el("span", "note", ch.workspace)); c.append(acts);
  }
  return c;
}
async function decideChange(id, action) {
  try { const ch = await api(`/api/changes/${id}/${action}`, { method: "POST" }); document.querySelectorAll(`[data-change="${id}"]`).forEach((n) => n.replaceWith(changeCard(ch))); }
  catch (e) { showError(e.message); }
  refreshChanges();
}
function approvalCard(ev) {
  const c = el("div", "card approval"); c.dataset.approval = ev.id;
  const hd = el("div", "hd"); hd.append(el("span", "title", "Run this command?"), el("span", "tag pending", "Needs your approval")); c.append(hd);
  c.append(el("div", "ex", `${ev.reason}\nRuns in ${ev.cwd} with your user permissions. Read it before running.`), el("div", "cmd", ev.command));
  const acts = el("div", "acts"), ok = el("button", "btn ok sm"), no = el("button", "btn sm");
  ok.innerHTML = ic("play") + "Run"; no.innerHTML = ic("x") + "Reject";
  const decide = async (approve) => { ok.disabled = no.disabled = true; try { await api(`/api/approvals/${ev.id}`, { method: "POST", json: { approve } }); acts.replaceChildren(el("span", "note", approve ? "Approved. Running…" : "Rejected.")); } catch (e) { showError(e.message); } };
  ok.onclick = () => decide(true); no.onclick = () => decide(false);
  acts.append(ok, no); c.append(acts); return c;
}

/* ---------- side panel ---------- */
function setTab(tab) {
  S.tab = tab; document.querySelectorAll(".tab").forEach((t) => t.classList.toggle("active", t.dataset.tab === tab));
  for (const n of ["changes", "repo", "system"]) $("#tab-" + n).hidden = n !== tab;
  $("#app").classList.remove("panel-off"); $("#app").classList.add("panel-on");
  if (tab === "changes") refreshChanges(); if (tab === "repo") renderRepo(); if (tab === "system") { settingsCache = null; renderSystem(); }
}
async function refreshChanges() {
  const list = await api("/api/changes"); const pending = list.filter((c) => c.status === "pending");
  $("#chCount").hidden = !pending.length; $("#chCount").textContent = pending.length;
  if (S.tab !== "changes") return;
  const box = $("#tab-changes"); box.replaceChildren();
  if (!list.length) box.append(el("p", "note", "No proposed edits yet. When ZEUS suggests a change, its diff appears here and nothing is written until you apply it."));
  for (const ch of list) box.append(changeCard(ch));
}

async function loadWorkspaces() {
  S.workspaces = await api("/api/workspaces");
  const sel = $("#wsSelect"); sel.replaceChildren(new Option("No workspace", ""));
  for (const w of S.workspaces) sel.append(new Option(w.split("/").slice(-2).join("/"), w));
  sel.value = S.conv?.workspace || "";
  const list = $("#wsList"); list.replaceChildren();
  for (const w of S.workspaces) {
    const it = el("div", "ws-item" + (S.repoRoot === w ? " active" : "")); it.append(el("span", null, w));
    const open = el("button", "btn sm", "Open"), rm = iconBtn("x", "Remove from ZEUS (files are not touched)");
    open.onclick = () => { S.repoRoot = w; renderRepo(); };
    rm.onclick = async () => { await api("/api/workspaces?path=" + encodeURIComponent(w), { method: "DELETE" }); if (S.repoRoot === w) S.repoRoot = null; loadWorkspaces(); renderRepo(); };
    it.append(open, rm); list.append(it);
  }
}
async function renderRepo() {
  await loadWorkspaces();
  const v = $("#repoView"); v.replaceChildren();
  const root = S.repoRoot || S.conv?.workspace; if (!root) { v.append(el("p", "note", "Add the path of a local Git repository, then open it here. To let a chat use it, pick it in the top bar.")); return; }
  try {
    const [idx, git] = await Promise.all([api("/api/workspace/index?root=" + encodeURIComponent(root)), api("/api/workspace/git?root=" + encodeURIComponent(root))]);
    v.append(el("h4", null, "Overview"));
    const kv = el("div", "kv");
    for (const [k, val] of [["Files", idx.file_count], ["Size", (idx.bytes / 1048576).toFixed(1) + " MB"], ["Languages", Object.entries(idx.languages).map(([l, n]) => `${l} ${n}`).join(", ")], ["Config files", idx.config_files.join(", ") || "None"], ["Git", idx.is_git ? "Yes" : "No"]]) kv.append(el("div", null, k), el("div", null, String(val)));
    v.append(kv);
    v.append(el("h4", null, "Search code"));
    const row = el("div", "row"), q = el("input", "input"); q.placeholder = "Regular expression"; const go = el("button", "btn", "Search"); row.append(q, go); v.append(row);
    const results = el("pre", "box"); results.hidden = true; v.append(results);
    const search = async () => { const r = await api(`/api/workspace/search?root=${encodeURIComponent(root)}&q=${encodeURIComponent(q.value)}`).catch((e) => ({ hits: [e.message] })); results.hidden = false; results.textContent = r.hits.join("\n") || "No matches."; };
    go.onclick = search; q.onkeydown = (e) => e.key === "Enter" && search();
    v.append(el("h4", null, "Git status"), el("pre", "box", git.status));
    if (git.diff && git.diff !== "(no output)") { v.append(el("h4", null, "Uncommitted changes")); const d = diffEl(git.diff); d.style.borderRadius = "8px"; v.append(d); }
    v.append(el("h4", null, `Files (${idx.file_count})`));
    const fl = el("div", "filelist");
    for (const f of idx.files) { const d = el("div", null, f); d.onclick = () => viewFile(root, f); fl.append(d); }
    v.append(fl);
  } catch (e) { v.append(el("p", "note", e.message)); }
}
async function viewFile(root, path) {
  try { const r = await api(`/api/workspace/file?root=${encodeURIComponent(root)}&path=${encodeURIComponent(path)}`); $("#modalTitle").textContent = path; $("#modalBody").textContent = r.content; $("#modal").hidden = false; }
  catch (e) { showError(e.message); }
}

let settingsCache = null;
async function renderSystem() {
  const s = S.status; if (!s) return;
  const box = $("#tab-system");
  if (!settingsCache) { settingsCache = await api("/api/settings"); box.replaceChildren(); }
  let info = box.querySelector("#sysInfo");
  if (!info) { info = el("div"); info.id = "sysInfo"; box.append(info, buildSettings()); }
  const m = s.memory, ramUsed = m.ram_total - m.ram_available, ep = m.engine_process || {}, st = s.last_stats, mo = s.model;
  const pct = (a, b) => (b ? Math.min(100, (100 * a) / b).toFixed(0) : 0);
  info.innerHTML = `<h4>Model</h4><div class="kv">
    <div>Model</div><div>${esc(mo.label)}</div>
    <div>Engine</div><div>llama.cpp (Vulkan), ${esc(s.state)}</div>
    <div>Source</div><div>${esc(mo.file)}${mo.size ? ` (${fmtGB(mo.size)})` : ""}${mo.missing ? `<br><span style="color:var(--warn)">${esc(mo.missing)}</span>` : ""}</div>
    ${mo.engine === "llamacpp" ? `<div>Context</div><div>${mo.ctx_size} tokens</div><div>GPU layers</div><div>${mo.gpu_layers}</div>` : ""}
    <div>Last speed</div><div>${st?.tok_per_s ? `${st.tok_per_s.toFixed(2)} tokens per second` : "No answer yet"}</div>
    <div>Repo tools</div><div>${{ native: "On in chats with a workspace (native tool calls)", prompt: "On in chats with a workspace (text protocol)" }[s.tool_mode] || "Off for this model"}</div></div>
    <h4>Memory</h4>
    <div class="meter-row"><span>RAM</span><span>${fmtGB(ramUsed)} of ${fmtGB(m.ram_total)}</span></div><div class="meter"><i style="width:${pct(ramUsed, m.ram_total)}%"></i></div>
    <div class="meter-row"><span>VRAM</span><span>${m.vram_total ? `${fmtGB(m.vram_used)} of ${fmtGB(m.vram_total)}` : "No AMD GPU found"}</span></div><div class="meter"><i style="width:${pct(m.vram_used, m.vram_total)}%"></i></div>
    <div class="meter-row"><span>Swap and zram free</span><span>${fmtGB(m.swap_free)}</span></div>
    <div class="meter-row"><span>Model process</span><span>${ep.rss ? `${fmtGB(ep.rss)} (peak ${fmtGB(ep.peak_rss)})` : "Not running"}</span></div>
    <div class="btn-row">
      <button class="btn sm" data-eng="start">Load model</button><button class="btn sm" data-eng="stop">Unload</button><button class="btn sm" data-eng="restart">Restart engine</button>
      <button class="btn danger sm" id="quitBtn">Shut down ZEUS</button></div>`;
  info.querySelectorAll("[data-eng]").forEach((b) => (b.onclick = async () => { b.disabled = true; await api("/api/engine/" + b.dataset.eng, { method: "POST" }).catch((e) => showError(e.message)); pollStatus(); }));
  info.querySelector("#quitBtn").onclick = async () => { if (!confirm("Shut down ZEUS and unload the model?")) return; await api("/api/shutdown", { method: "POST" }); document.body.innerHTML = "<p style='padding:48px;color:#949cab'>ZEUS has shut down. You can close this tab.</p>"; };
}
function buildSettings() {
  const c = settingsCache, f = el("div"), id = c.active_model, mp = { ...c.llamacpp, ...c.models[id] };
  const tools = mp.tools === false ? "off" : mp.tools === "prompt" ? "prompt" : "native";
  f.innerHTML = `<h4>Settings for ${esc(mp.label)}</h4><div class="form">
    <label>Context (tokens)<input class="input" name="ctx_size" type="number" min="512" step="512"></label>
    <label>GPU layers<input class="input" name="gpu_layers" type="number" min="0" max="99"></label>
    <label class="full">Model file<input class="input" name="model_file"></label>
    <label>Max answer length (tokens)<input class="input" name="max_tokens" type="number" min="64" step="256"></label>
    <label>Temperature<input class="input" name="temperature" type="number" min="0" max="2" step="0.05"></label>
    ${mp.cpu_moe !== undefined ? `<label>Expert layers kept in RAM<input class="input" name="cpu_moe" type="number" min="0" max="99"></label>` : ""}
    <label class="chk full"><input type="checkbox" name="thinking"> ${mp.reasoning === "prompt" ? "Plan before answering (prompted reasoning): better answers, a bit slower" : "Thinking mode: better reasoning, much slower answers"}</label>
    <label class="full">Repo tools<select name="tools">
      <option value="native">Native tool calls (best for Qwen)</option>
      <option value="prompt">Text protocol (for models without tool support)</option>
      <option value="off">Off: chat only</option></select></label>
    </div><h4>General</h4><div class="form">
    <label>CPU threads<input class="input" name="threads" type="number" min="1" max="32"></label>
    <label class="full">Model folder<input class="input" name="model_dir"></label>
    <label class="full">Skipped folders (comma-separated)<input class="input" name="exclude_dirs"></label>
    </div><div class="btn-row"><button class="btn primary sm" id="saveSettings">Save settings</button><span class="note" id="saveNote"></span></div>`;
  const q = (n) => f.querySelector(`[name="${n}"]`);
  q("ctx_size").value = mp.ctx_size; q("gpu_layers").value = mp.gpu_layers; q("model_file").value = mp.model_file;
  q("tools").value = tools;
  q("threads").value = c.llamacpp.threads; q("max_tokens").value = mp.max_tokens ?? c.generation.max_tokens; q("temperature").value = mp.temperature ?? c.generation.temperature;
  q("model_dir").value = c.model_dir; q("exclude_dirs").value = c.exclude_dirs.join(", "); q("thinking").checked = mp.thinking ?? c.generation.thinking; if (q("cpu_moe")) q("cpu_moe").value = mp.cpu_moe;
  f.querySelector("#saveSettings").onclick = async () => {
    const body = { model_dir: q("model_dir").value.trim(), llamacpp: { threads: +q("threads").value },

      exclude_dirs: q("exclude_dirs").value.split(",").map((s) => s.trim()).filter(Boolean) };
    body.models = { [id]: { tools: { native: true, prompt: "prompt", off: false }[q("tools").value],
      max_tokens: +q("max_tokens").value, temperature: +q("temperature").value, thinking: q("thinking").checked,
      ...(q("cpu_moe") ? { cpu_moe: +q("cpu_moe").value } : {}), ctx_size: +q("ctx_size").value, gpu_layers: +q("gpu_layers").value, model_file: q("model_file").value.trim() } };
    try { const r = await api("/api/settings", { method: "PUT", json: body }); f.querySelector("#saveNote").textContent = r.restart_needed ? "Saved. Click Restart engine to use the new model settings." : "Saved."; }
    catch (e) { showError(e.message); }
  };
  return f;
}
/* ---------- wiring ---------- */
$("#composer").onsubmit = (e) => { e.preventDefault(); const t = $("#input").value.trim(); if (!t || S.generating || S.status?.state !== "ready") return; $("#input").value = ""; autosize(); send(t); };
$("#input").onkeydown = (e) => { if (e.key === "Enter" && !e.shiftKey) { e.preventDefault(); $("#composer").requestSubmit(); } };
const autosize = () => { const t = $("#input"); t.style.height = "auto"; t.style.height = Math.min(t.scrollHeight, 220) + "px"; };
$("#input").oninput = autosize;
$("#stopBtn").onclick = () => S.abort?.abort();
$("#newChat").onclick = () => { S.conv = null; renderConv(); loadConvs(); $("#input").focus(); };
let searchT; $("#convSearch").oninput = () => { clearTimeout(searchT); searchT = setTimeout(loadConvs, 200); };
$("#attachBtn").onclick = () => $("#fileInput").click();
$("#fileInput").onchange = async (e) => {
  const conv = await ensureConv();
  for (const f of e.target.files) {
    const fd = new FormData(); fd.append("file", f);
    try { await api(`/api/conversations/${conv.id}/upload`, { method: "POST", body: fd }); } catch (err) { showError(`${f.name}: ${err.message}`); }
  }
  e.target.value = ""; S.conv = await api(`/api/conversations/${conv.id}`); renderAttachments();
};
$("#wsSelect").onchange = async (e) => { if (S.conv?.id) { await api(`/api/conversations/${S.conv.id}`, { method: "PATCH", json: { workspace: e.target.value || null } }); S.conv.workspace = e.target.value || null; } };
document.querySelectorAll("[data-tab]").forEach((b) => (b.onclick = () => setTab(b.dataset.tab)));
$("#togglePanel").onclick = () => { $("#app").classList.toggle("panel-off"); $("#app").classList.toggle("panel-on"); };
$("#wsAdd").onclick = async () => { try { await api("/api/workspaces", { method: "POST", json: { path: $("#wsPath").value.trim() } }); S.repoRoot = $("#wsPath").value.trim(); $("#wsPath").value = ""; renderRepo(); } catch (e) { showError(e.message); } };
$("#modalClose").onclick = () => ($("#modal").hidden = true);
document.addEventListener("keydown", (e) => { if (e.key === "Escape") { $("#modal").hidden = true; closeMenu(); } });

(async () => { await pollStatus(); setInterval(pollStatus, 2000); await loadWorkspaces(); await loadConvs(); refreshChanges(); renderConv(); })();
