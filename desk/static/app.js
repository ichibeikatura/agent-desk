// agent-desk の画面。2秒ごとにカードとまとめ役を取り直し、作り直さずに中身だけ書き換える（書きかけの返事を消さないため）。
"use strict";

const TOKEN = document.querySelector('meta[name="desk-token"]').content;
const LABEL = { working: "作業中", asking: "質問", permission: "許可待ち", done: "終わった", idle: "待機",
                error: "エラー", ended: "終了", unknown: "不明" };
const ORDER = { permission: 0, asking: 0, error: 1, done: 2, working: 3, idle: 4 };
const cards = new Map();  // "session pane" → entry { el, card }
let offset = 0;

// ---- 共通 ----

async function api(path, body) {
  const res = await fetch(path, body === undefined ? { headers: { "X-Desk-Token": TOKEN } } : {
    method: "POST", headers: { "X-Desk-Token": TOKEN, "Content-Type": "application/json" }, body: JSON.stringify(body) });
  if (res.status === 403 && !sessionStorage.getItem("reloaded")) {
    sessionStorage.setItem("reloaded", "1");  // サーバーを起動し直すと合言葉が変わるので、読み込み直す（続けては1回だけ）
    location.reload();
  }
  const data = await res.json();
  if (!res.ok) throw new Error(data.error || res.statusText);
  sessionStorage.removeItem("reloaded");
  return data;
}

const q = (card) => `s=${encodeURIComponent(card.session)}&p=${encodeURIComponent(card.pane)}`;

function elapsed(since) {
  if (!since) return "";
  const s = Math.max(0, Date.now() / 1000 - offset - since);
  if (s < 60) return Math.floor(s) + "秒";
  if (s < 3600) return Math.floor(s / 60) + "分";
  return Math.floor(s / 3600) + "時間" + Math.floor((s % 3600) / 60) + "分";
}

function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (k.startsWith("on")) node.addEventListener(k.slice(2), v); else node[k] = v;
  }
  for (const c of children) if (c != null) node.append(c);
  return node;
}

// 返事の **太字** と `コード` だけを見た目に反映する（HTML としては解釈しない）
function rich(text) {
  const node = document.createElement("span");
  for (const part of (text || "").split(/(\*\*[^*\n]+\*\*|`[^`\n]+`)/)) {
    if (part.startsWith("**") && part.endsWith("**") && part.length > 4) node.append(el("b", {}, part.slice(2, -2)));
    else if (part.startsWith("`") && part.endsWith("`") && part.length > 2) node.append(el("code", {}, part.slice(1, -1)));
    else node.append(part);
  }
  return node;
}

function cut(text, n) { text = text || ""; return text.length > n ? text.slice(0, n) + "…" : text; }

function showError(entry, error) { entry.el.querySelector(".error").textContent = error ? String(error.message || error) : ""; }

async function act(entry, path, body) {
  showError(entry, "");
  try { await api(path, { s: entry.card.session, p: entry.card.pane, ...body }); setTimeout(refresh, 400); return true; }
  catch (e) { showError(entry, e); return false; }
}

function sendOnCmdEnter(area, send) {
  area.addEventListener("keydown", e => { if (e.key === "Enter" && e.metaKey && !e.isComposing) { e.preventDefault(); send(); } });
}

// ---- 待っている質問・許可（カードとまとめ役で共通） ----

function optionButton(entry, n, label, description) {
  return el("button", { type: "button", onclick: () => act(entry, "/api/key", { key: String(n) }) },
            n + ". " + label, description ? el("small", {}, description) : null);
}

async function renderAsk(entry) {
  const { card, el: root } = entry;
  const box = root.querySelector(".ask");
  const sig = card ? card.state + " " + card.since : "";
  if (box.dataset.sig === sig) return;
  box.dataset.sig = sig;
  box.replaceChildren();
  if (!card) return;
  if (card.state === "asking" && card.question) {
    const qs = card.question;
    if (qs.length === 1 && !qs[0].multiSelect) {
      box.append(el("div", { className: "q" }, qs[0].question || ""),
                 el("div", { className: "options" }, ...(qs[0].options || []).map((o, i) => optionButton(entry, i + 1, o.label, o.description))));
    } else {
      for (const one of qs) box.append(el("div", { className: "q" }, one.question || ""));
      box.append(el("div", {}, "質問が複数あるか、複数選べる質問です。「画面」を開いてキーで答えてください。"));
      openScreen(entry, true);
    }
  } else if (card.state === "permission" || card.state === "asking") {
    const p = card.permission || {};
    box.append(el("div", { className: "q" }, ((p.tool ? p.tool + "：" : "") + (p.input || "")) || "確認を待っています"));
    try {
      const { options } = await api(`/api/screen?${q(card)}`);
      if (box.dataset.sig !== sig) return;
      if (options.length) box.append(el("div", { className: "options" }, ...options.map(o => optionButton(entry, o.n, o.label))));
      else { box.append(el("div", {}, "選択肢を読み取れませんでした。「画面」を開いて答えてください。")); openScreen(entry, true); }
    } catch (e) { showError(entry, e); }
  }
}

// ---- 画面・履歴 ----

async function loadScreen(entry) {
  const box = entry.el.querySelector(".screen");
  if (!box || box.hidden || !entry.card) return;
  try {
    const { screen } = await api(`/api/screen?${q(entry.card)}`);
    const pre = box.querySelector("pre");
    const atEnd = pre.scrollTop + pre.clientHeight >= pre.scrollHeight - 4;
    pre.textContent = screen;
    if (atEnd) pre.scrollTop = pre.scrollHeight;
  } catch (e) { showError(entry, e); }
}

function openScreen(entry, open) {
  const box = entry.el.querySelector(".screen");
  box.hidden = open === undefined ? !box.hidden : !open;
  loadScreen(entry);
}

function turnView(t, full) {
  const tools = Object.entries(t.tools).map(([k, v]) => v > 1 ? `${k}×${v}` : k).join("  ");
  const when = t.t ? new Date(t.t).toLocaleString("ja-JP", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" }) : "";
  const answer = !t.answer ? null : full ? el("div", { className: "ai" }, rich(t.answer))
    : el("details", {}, el("summary", {}, cut(t.answer.split("\n").find(l => l.trim()) || "", 120)), el("p", { className: "ai" }, rich(t.answer)));
  return el("div", { className: "turn" }, el("div", { className: "t" }, when), el("div", { className: "you" }, full ? t.prompt : cut(t.prompt, 600)),
            tools ? el("div", { className: "tools" }, tools) : null, answer);
}

async function loadHistory(entry) {
  const box = entry.el.querySelector(".history");
  box.replaceChildren(el("div", {}, "読んでいます…"));
  try {
    const h = await api(`/api/history?${q(entry.card)}`);
    const items = [];
    if (h.worklogs.length) {
      const shown = el("div", { className: "worklog", hidden: true });
      items.push(el("div", { className: "worklogs" }, "作業ログ：", ...h.worklogs.map(name => el("button", { type: "button", onclick: async () => {
        try { const { text } = await api(`/api/worklog?${q(entry.card)}&name=${encodeURIComponent(name)}`); shown.textContent = text; shown.hidden = false; }
        catch (e) { showError(entry, e); }
      } }, name.slice(8, 18)))), shown);
    }
    if (!h.turns.length) items.push(el("div", {}, entry.card.transcript ? "会話はまだありません" : "会話記録が見つかりません"));
    for (const t of h.turns) items.push(turnView(t, false));
    box.replaceChildren(...items);
  } catch (e) { box.replaceChildren(); showError(entry, e); }
}

// ---- カード ----

function makeCard(key) {
  const node = document.getElementById("card").content.firstElementChild.cloneNode(true);
  const entry = { el: node, card: null };
  const area = node.querySelector("textarea");
  const send = async () => {
    if (!area.value.trim()) return;
    if (await act(entry, "/api/send", { text: area.value })) area.value = "";
  };
  node.querySelector(".send").addEventListener("click", send);
  sendOnCmdEnter(area, send);
  node.querySelector(".esc").addEventListener("click", () => act(entry, "/api/key", { key: "esc" }));
  node.querySelector(".toggle-screen").addEventListener("click", () => openScreen(entry));
  node.querySelector(".open-diff").addEventListener("click", () => openDiff(entry));
  node.querySelector(".toggle-history").addEventListener("click", () => {
    const box = node.querySelector(".history");
    box.hidden = !box.hidden;
    if (!box.hidden) loadHistory(entry);
  });
  node.querySelectorAll(".keys button").forEach(b => b.addEventListener("click", async () => {
    await act(entry, "/api/key", { key: b.dataset.key });
    setTimeout(() => loadScreen(entry), 300);
  }));
  cards.set(key, entry);
  return entry;
}

function update(entry, card) {
  const before = entry.card;
  entry.card = card;
  const n = entry.el;
  n.className = "card " + card.state;
  n.querySelector(".badge").textContent = LABEL[card.state] || card.state;
  n.querySelector(".name").textContent = card.session + (card.pane !== "terminal_1" ? " " + card.pane : "");
  n.querySelector(".elapsed").textContent = elapsed(card.since);
  n.querySelector(".title").textContent = card.title;
  n.querySelector(".place").textContent = card.place + (card.agent !== "claude" ? "（" + card.agent + "）" : "") + (card.source === "none" ? "  記録なし" : "");
  const now = card.state === "working" ? (card.doing || card.summary) : card.state === "done" ? cut(card.last || card.summary, 300) : card.summary;
  n.querySelector(".now").textContent = now || "";
  const prompt = n.querySelector(".prompt");
  prompt.hidden = !card.prompt;
  prompt.querySelector("p").textContent = card.prompt;
  renderAsk(entry);
  if (before && before.state !== card.state && ["asking", "permission", "done"].includes(card.state)) notify(card);
}

function notify(card) {
  if (!("Notification" in window) || Notification.permission !== "granted" || !document.hidden) return;
  new Notification(`${card.session}：${LABEL[card.state]}`, { body: card.title || card.summary || "", tag: card.session + card.pane });
}

// ---- まとめ役 ----

const manager = { el: document.getElementById("manager"), card: null, sig: "" };

function setupManager() {
  const root = manager.el, area = root.querySelector("textarea");
  const say = async (text) => {
    if (!text.trim() || !manager.card) return false;
    if (await act(manager, "/api/send", { text })) { area.value = ""; return true; }
    return false;
  };
  root.querySelector(".send").addEventListener("click", () => say(area.value));
  sendOnCmdEnter(area, () => say(area.value));
  root.querySelector(".esc").addEventListener("click", () => manager.card && act(manager, "/api/key", { key: "esc" }));
  root.querySelector(".toggle-screen").addEventListener("click", () => openScreen(manager));
  root.querySelectorAll(".quick button").forEach(b => b.addEventListener("click", () => say(b.dataset.say)));
  root.querySelectorAll(".keys button").forEach(b => b.addEventListener("click", async () => {
    if (!manager.card) return;
    await act(manager, "/api/key", { key: b.dataset.key });
    setTimeout(() => loadScreen(manager), 300);
  }));
  const start = root.querySelector(".start");
  start.addEventListener("click", async () => {
    start.disabled = true;
    start.textContent = "起動しています…";
    showError(manager, "");
    try {
      const r = await api("/api/manager/start", {});
      if (r.state === "trust") showError(manager, "フォルダの信頼確認が出ています。「画面」を開いて答えてください（Enter の前に ↓ で「Yes」を選ぶ）。");
    } catch (e) { showError(manager, e); }
    start.disabled = false;
    start.textContent = "まとめ役を起動";
    refreshManager();
  });
}

async function refreshManager() {
  const root = manager.el;
  try {
    const m = await api("/api/manager");
    manager.card = m.card || null;
    root.querySelector(".start").hidden = m.running;
    root.querySelectorAll(".send, .esc, .quick button, .toggle-screen").forEach(b => { b.disabled = !manager.card; });
    const badge = root.querySelector(".badge");
    badge.textContent = manager.card ? LABEL[manager.card.state] || manager.card.state : "止まっている";
    root.className = manager.card ? manager.card.state : "";
    root.querySelector(".now").textContent = manager.card && manager.card.state === "working" ? (manager.card.doing || manager.card.summary || "") : "";
    const errorBox = root.querySelector(".error");
    if (m.error) { showError(manager, m.error); manager.lastError = m.error; }
    else if (manager.lastError && errorBox.textContent === manager.lastError) { showError(manager, ""); manager.lastError = ""; }
    const sig = m.turns.length + ":" + (m.turns.length ? (m.turns[m.turns.length - 1].answer || "").length : 0);
    if (sig !== manager.sig) {
      manager.sig = sig;
      const talk = root.querySelector(".talk");
      if (m.turns.length) {
        talk.replaceChildren(...m.turns.map(t => turnView(t, true)));
        talk.scrollTop = talk.scrollHeight;
      }
    }
    renderAsk(manager);
    loadScreen(manager);
  } catch (e) { showError(manager, e); }
}

// ---- 変更の確認 ----

const diffBox = document.getElementById("diff");
const diffState = { entry: null, notes: [] };

function composeNotes() {
  const lines = ["変更を見て、次のメモを書きました。直してください。", ""];
  for (const n of diffState.notes) {
    const mark = { "+": "足した行", "-": "消した行", " ": "そのままの行" }[n.kind] || "";
    const quote = n.text != null ? ` （${mark} \`${cut(n.text.trim(), 120)}\`）` : "";
    lines.push(`- ${n.path}${n.line ? ":" + n.line : ""}${quote}：${n.note.trim()}`);
  }
  diffBox.querySelector(".compose textarea").value = lines.join("\n");
  diffBox.querySelector(".compose").hidden = !diffState.notes.length;
}

function noteInput(row, note) {
  const next = row.nextElementSibling;
  if (next && next.classList.contains("note-row")) { next.querySelector("textarea").focus(); return; }
  const area = el("textarea", { rows: 2, placeholder: "この行へのメモ（⌘Enter で足す）" });
  const add = () => {
    if (!area.value.trim()) return;
    diffState.notes.push({ ...note, note: area.value });
    form.remove();
    row.classList.add("noted");
    composeNotes();
  };
  sendOnCmdEnter(area, add);
  const form = el("div", { className: "note-row" }, area,
                  el("div", { className: "row" }, el("span", { className: "grow" }),
                     el("button", { type: "button", onclick: () => form.remove() }, "やめる"),
                     el("button", { type: "button", onclick: add }, "メモを足す")));
  row.after(form);
  area.focus();
}

async function loadDiff() {
  const { entry } = diffState;
  const files = diffBox.querySelector(".files");
  files.replaceChildren(el("p", {}, "読んでいます…"));
  diffBox.querySelector(".error").textContent = "";
  try {
    const d = await api(`/api/diff?${q(entry.card)}`);
    diffBox.querySelector(".dsub").textContent = d.root ? `${d.root.replace(/^\/Users\/[^/]+/, "~")}  ${d.branch ? "（" + d.branch + "）" : ""}` : "";
    if (d.error) { files.replaceChildren(el("p", {}, d.error)); return; }
    if (!d.files.length) { files.replaceChildren(el("p", {}, "変更はありません（最後の commit から変わっていない）")); return; }
    files.replaceChildren(...d.files.map(f => {
      const body = el("div", { className: "lines" });
      for (const h of f.hunks) {
        if (h.header) body.append(el("div", { className: "hunk" }, h.header));
        for (const l of h.lines) {
          const row = el("div", { className: "line k" + ({ "+": "add", "-": "del", " ": "same" }[l.kind]) },
                         el("span", { className: "no" }, l.old ?? ""), el("span", { className: "no" }, l.new ?? ""),
                         el("span", { className: "code" }, l.kind + l.text));
          row.addEventListener("click", () => noteInput(row, { path: f.path, line: l.new ?? l.old, kind: l.kind, text: l.text }));
          body.append(row);
        }
      }
      if (f.cut) body.append(el("div", { className: "hunk" }, "（長いので途中までです）"));
      const fileNote = el("button", { type: "button", onclick: (e) => { e.preventDefault(); noteInput(summary, { path: f.path }); } }, "ファイルにメモ");
      const summary = el("summary", {}, el("span", { className: "status" }, f.status), " " + f.path + " ", fileNote);
      return el("details", { open: f.count < 200 }, summary, body);
    }));
  } catch (e) { files.replaceChildren(); diffBox.querySelector(".error").textContent = e.message; }
}

function openDiff(entry) {
  diffState.entry = entry;
  diffState.notes = [];
  composeNotes();
  diffBox.querySelector(".dtitle").textContent = `${entry.card.session} の変更`;
  diffBox.showModal();
  loadDiff();
}

function setupDiff() {
  diffBox.querySelector(".close").addEventListener("click", () => diffBox.close());
  diffBox.querySelector(".reload").addEventListener("click", loadDiff);
  diffBox.querySelector(".clear").addEventListener("click", () => {
    diffState.notes = [];
    diffBox.querySelectorAll(".noted").forEach(r => r.classList.remove("noted"));
    composeNotes();
  });
  diffBox.querySelector(".compose .send").addEventListener("click", async () => {
    const text = diffBox.querySelector(".compose textarea").value;
    try {
      await api("/api/send", { s: diffState.entry.card.session, p: diffState.entry.card.pane, text });
      diffBox.close();
      setTimeout(refresh, 400);
    } catch (e) { diffBox.querySelector(".error").textContent = e.message; }
  });
}

// ---- 新しい作業 ----

const newBox = document.getElementById("new");

function setupNew() {
  const form = newBox.querySelector("form");
  document.getElementById("open-new").addEventListener("click", async () => {
    newBox.querySelector(".result").textContent = "";
    try {
      const { folders, agents } = await api("/api/new");
      document.getElementById("folders").replaceChildren(...folders.map(f => el("option", { value: f })));
      form.agent.replaceChildren(...agents.map(a => el("option", { value: a }, a)));
    } catch (e) { newBox.querySelector(".result").textContent = e.message; }
    newBox.showModal();
    form.cwd.focus();
  });
  newBox.querySelector(".close").addEventListener("click", () => newBox.close());
  form.agent.addEventListener("change", () => { form.remote.disabled = form.agent.value !== "claude"; });
  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    const result = newBox.querySelector(".result"), button = form.querySelector(".send");
    button.disabled = true;
    result.textContent = "起動しています（20秒ほど）…";
    try {
      const r = await api("/api/new", { cwd: form.cwd.value, name: form.name.value.trim(), agent: form.agent.value,
                                        remote: form.remote.checked, message: form.message.value });
      const said = { ready: r.sent ? "起動して、最初の文を送りました" : "起動しました",
                     trust: "起動しました。フォルダの信頼確認が出ているので、カードの「画面」から答えてください",
                     timeout: "起動しましたが、入力を待つ画面になったか確かめられませんでした。カードの「画面」を見てください" }[r.state];
      result.textContent = `${r.session}：${said}`;
      form.message.value = form.name.value = "";
      await refresh();
      const entry = cards.get(r.session + " " + r.pane);
      if (entry && r.state !== "ready") openScreen(entry, true);
      if (r.state === "ready") setTimeout(() => newBox.close(), 1200);
    } catch (e) { result.textContent = e.message; }
    button.disabled = false;
  });
}

// ---- 取り直し ----

async function refresh() {
  try {
    const data = await api("/api/sessions");
    offset = Date.now() / 1000 - data.now;
    const list = data.cards.slice().sort((a, b) => (ORDER[a.state] ?? 5) - (ORDER[b.state] ?? 5) || a.session.localeCompare(b.session));
    const main = document.getElementById("cards");
    const seen = new Set();
    list.forEach((card, i) => {
      const key = card.session + " " + card.pane;
      seen.add(key);
      const entry = cards.get(key) || makeCard(key);
      update(entry, card);
      if (main.children[i] !== entry.el) main.insertBefore(entry.el, main.children[i] || null);
    });
    for (const [key, entry] of cards) if (!seen.has(key)) { entry.el.remove(); cards.delete(key); }
    const waiting = list.filter(c => ORDER[c.state] === 0).length;
    document.title = (waiting ? `(${waiting}) ` : "") + "agent-desk";
    document.getElementById("counts").textContent = `${list.length} 件` + (waiting ? `・返事待ち ${waiting}` : "");
    document.getElementById("status").textContent = "";
    for (const entry of cards.values()) loadScreen(entry);
  } catch (e) {
    document.getElementById("status").textContent = "サーバーにつながりません：" + e.message;
  }
  refreshManager();
}

const notifyButton = document.getElementById("notify");
if ("Notification" in window && Notification.permission === "default") {
  notifyButton.hidden = false;
  notifyButton.addEventListener("click", () => Notification.requestPermission().then(() => { notifyButton.hidden = true; }));
}
setupManager();
setupDiff();
setupNew();
refresh();
setInterval(refresh, 2000);
