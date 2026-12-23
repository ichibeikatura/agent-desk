// agent-desk の画面。2秒ごとにカードを取り直し、作り直さずに中身だけ書き換える（返事の欄を消さないため）。
"use strict";

const TOKEN = document.querySelector('meta[name="desk-token"]').content;
const LABEL = { working: "作業中", asking: "質問", permission: "許可待ち", done: "終わった", idle: "待機",
                error: "エラー", ended: "終了", unknown: "不明" };
const ORDER = { permission: 0, asking: 0, error: 1, done: 2, working: 3, idle: 4 };
const cards = new Map();  // "session pane" → { el, card }
let serverNow = Date.now() / 1000, offset = 0;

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

function cut(text, n) { text = text || ""; return text.length > n ? text.slice(0, n) + "…" : text; }

function showError(entry, error) { entry.el.querySelector(".error").textContent = error ? String(error.message || error) : ""; }

async function act(entry, path, body) {
  showError(entry, "");
  try { await api(path, { s: entry.card.session, p: entry.card.pane, ...body }); setTimeout(refresh, 400); return true; }
  catch (e) { showError(entry, e); return false; }
}

// ---- 待っている質問・許可 ----

function optionButton(entry, n, label, description) {
  return el("button", { type: "button", onclick: () => act(entry, "/api/key", { key: String(n) }) },
            n + ". " + label, description ? el("small", {}, description) : null);
}

async function renderAsk(entry) {
  const { card, el: root } = entry;
  const box = root.querySelector(".ask");
  const sig = card.state + " " + card.since;
  if (box.dataset.sig === sig) return;
  box.dataset.sig = sig;
  box.replaceChildren();
  if (card.state === "asking" && card.question) {
    const qs = card.question;
    if (qs.length === 1 && !qs[0].multiSelect) {
      box.append(el("div", { className: "q" }, qs[0].question || ""),
                 el("div", { className: "options" }, ...(qs[0].options || []).map((o, i) => optionButton(entry, i + 1, o.label, o.description))));
    } else {
      for (const q of qs) box.append(el("div", { className: "q" }, q.question || ""));
      box.append(el("div", {}, "質問が複数あるか、複数選べる質問です。「画面」を開いてキーで答えてください。"));
      openScreen(entry, true);
    }
  } else if (card.state === "permission" || card.state === "asking") {
    const p = card.permission || {};
    box.append(el("div", { className: "q" }, ((p.tool ? p.tool + "：" : "") + (p.input || "")) || "確認を待っています"));
    try {
      const { options } = await api(`/api/screen?s=${encodeURIComponent(card.session)}&p=${card.pane}`);
      if (box.dataset.sig !== sig) return;
      if (options.length) box.append(el("div", { className: "options" }, ...options.map(o => optionButton(entry, o.n, o.label))));
      else { box.append(el("div", {}, "選択肢を読み取れませんでした。「画面」を開いて答えてください。")); openScreen(entry, true); }
    } catch (e) { showError(entry, e); }
  }
}

// ---- 画面・履歴 ----

async function loadScreen(entry) {
  const box = entry.el.querySelector(".screen");
  if (box.hidden) return;
  try {
    const { screen } = await api(`/api/screen?s=${encodeURIComponent(entry.card.session)}&p=${entry.card.pane}`);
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

async function loadHistory(entry) {
  const box = entry.el.querySelector(".history");
  box.replaceChildren(el("div", {}, "読んでいます…"));
  try {
    const h = await api(`/api/history?s=${encodeURIComponent(entry.card.session)}&p=${entry.card.pane}`);
    const items = [];
    if (h.worklogs.length) {
      const shown = el("div", { className: "worklog", hidden: true });
      items.push(el("div", { className: "worklogs" }, "作業ログ：", ...h.worklogs.map(name => el("button", { type: "button", onclick: async () => {
        try { const { text } = await api(`/api/worklog?s=${encodeURIComponent(entry.card.session)}&p=${entry.card.pane}&name=${encodeURIComponent(name)}`);
              shown.textContent = text; shown.hidden = false; } catch (e) { showError(entry, e); }
      } }, name.slice(8, 18)))), shown);
    }
    if (!h.turns.length) items.push(el("div", {}, entry.card.transcript ? "会話はまだありません" : "会話記録が見つかりません"));
    for (const t of h.turns) {
      const tools = Object.entries(t.tools).map(([k, v]) => v > 1 ? `${k}×${v}` : k).join("  ");
      items.push(el("div", { className: "turn" },
        el("div", { className: "t" }, t.t ? new Date(t.t).toLocaleString("ja-JP", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" }) : ""),
        el("div", { className: "you" }, cut(t.prompt, 600)),
        tools ? el("div", { className: "tools" }, tools) : null,
        t.answer ? el("details", {}, el("summary", {}, cut(t.answer.split("\n").find(l => l.trim()) || "", 120)), el("p", { className: "ai" }, t.answer)) : null));
    }
    box.replaceChildren(...items);
  } catch (e) { box.replaceChildren(); showError(entry, e); }
}

// ---- カード ----

function makeCard(key) {
  const node = document.getElementById("card").content.firstElementChild.cloneNode(true);
  const entry = { el: node, card: null };
  const area = node.querySelector("textarea");
  const send = async () => {
    const text = area.value;
    if (!text.trim()) return;
    if (await act(entry, "/api/send", { text })) area.value = "";
  };
  node.querySelector(".send").addEventListener("click", send);
  area.addEventListener("keydown", e => { if (e.key === "Enter" && e.metaKey && !e.isComposing) { e.preventDefault(); send(); } });
  node.querySelector(".esc").addEventListener("click", () => act(entry, "/api/key", { key: "esc" }));
  node.querySelector(".toggle-screen").addEventListener("click", () => openScreen(entry));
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
}

const notifyButton = document.getElementById("notify");
if ("Notification" in window && Notification.permission === "default") {
  notifyButton.hidden = false;
  notifyButton.addEventListener("click", () => Notification.requestPermission().then(() => { notifyButton.hidden = true; }));
}
refresh();
setInterval(refresh, 2000);
