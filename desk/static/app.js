// agent-desk の画面。左に「いま動いているもの」（裏でまとめ役が答える）と各エージェントのツリー、右に選んだものを大きく出す。
// 2秒ごとに取り直し、要素は作り直さずに中身だけ書き換える（書きかけの返事を消さないため）。
"use strict";

const TOKEN = document.querySelector('meta[name="desk-token"]').content;
const LABEL = { working: "作業中", asking: "質問", permission: "許可待ち", done: "終わった", idle: "待機",
                error: "エラー", ended: "終了", unknown: "不明" };
const ORDER = { permission: 0, asking: 0, error: 1, done: 2, working: 3, idle: 4 };
const SCREEN_LINES = 300;
let offset = 0;

const view = {
  key: location.hash.slice(1) ? decodeURIComponent(location.hash.slice(1)) : "manager",  // "manager" か "session pane"
  tab: null,
  cards: new Map(),  // "session pane" → card
  nodes: new Map(),  // "session pane" → ツリーの行
  groups: new Map(),  // session → ツリーのまとまり
  manager: { running: false, card: null, turns: [], error: "" },
  sessionPrefs: {},  // "session pane" → ここで選んだ考える深さと、打ち込んだ結果
  quits: {},
  loaded: false,
  drafts: new Map(),  // 選んでいるもの → 書きかけの文
  talkSig: "",
  status: null,  // /api/status の中身
  claude: null,  // /api/claude の中身
  statusSig: "",
};
const detail = document.getElementById("detail");
const $ = (sel) => detail.querySelector(sel);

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

// 作業中なのに、しばらく動きがない（詰まっているかもしれない）
const stillText = (card) => card.still ? `（動きなし ${elapsed(card.still)}）` : "";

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

function showError(error) { $(".error").textContent = error ? String(error.message || error) : ""; }

// Shift+Enter か ⌘Enter で送る（Enter だけなら改行。変換中の Enter は確定なので送らない）
function sendOnCmdEnter(area, send) {
  area.addEventListener("keydown", e => {
    if (e.key === "Enter" && (e.metaKey || e.shiftKey) && !e.isComposing) { e.preventDefault(); send(); }
  });
}

const isManager = () => view.key === "manager";
const isStatus = () => view.key === "status" || view.key.startsWith("status:") || isClaude();
const isClaude = () => view.key === "claude" || view.key.startsWith("claude:");
const current = () => isManager() ? view.manager.card : view.cards.get(view.key) || null;

async function act(path, body) {
  const card = current();
  if (!card) return false;
  showError("");
  try { await api(path, { s: card.session, p: card.pane, ...body }); setTimeout(refresh, 400); return true; }
  catch (e) { showError(e); return false; }
}

// ---- 手番：質問・許可待ちと、まだ見ていない「終わった」「エラー」（Emacs の画面と同じ数え方） ----

let seen = {};  // カード → 見たときの since
try { seen = JSON.parse(localStorage.getItem("seen")) || {}; } catch { /* 壊れていれば、まだ何も見ていないことにする */ }

function isPending(card) {
  const quit = view.quits[card.session];
  if (quit && !quit.end) return false;
  return ORDER[card.state] === 0 || (["done", "error"].includes(card.state) && seen[card.session + " " + card.pane] !== card.since);
}

// 右に出ているものを、見たことにする（この画面を見ているときだけ）
function see() {
  const card = isManager() ? null : current();
  if (!card || !document.hasFocus() || !["done", "error"].includes(card.state) || !isPending(card)) return;
  seen[view.key] = card.since;
  seen = Object.fromEntries(Object.entries(seen).filter(([key]) => view.cards.has(key)));
  localStorage.setItem("seen", JSON.stringify(seen));
}

function nextPending() {
  const keys = [...view.cards.keys()], at = keys.indexOf(view.key);
  return [...keys.slice(at + 1), ...keys.slice(0, Math.max(at, 0))].find(key => isPending(view.cards.get(key)));
}

// key を片づけたので、次の手番へ。カーソルは書く欄に置く（続けて押したキーが、次の相手のペインに届かないように）
function advance(key) {
  const next = key === view.key && !isManager() && nextPending();
  if (!next) return;
  select(next);
  $(".reply textarea").focus();
}

// 選択肢のボタンやキーで答えたら、質問が片づくのを待って次へ進む（続けて別の質問が出ている間と、書きかけの文があるときは動かさない）
const leaving = { key: null, at: 0 };
function answered() {
  const card = current();
  if (card && ORDER[card.state] === 0) Object.assign(leaving, { key: view.key, at: Date.now() });
}
function leaveAnswered() {
  if (!leaving.key || live.key) return;
  const card = view.cards.get(leaving.key);
  if (leaving.key !== view.key || Date.now() - leaving.at > 8000 || $(".reply textarea").value) { leaving.key = null; return; }
  if (card && ORDER[card.state] === 0) return;
  leaving.key = null;
  advance(view.key);
}

function paintPending() {
  see();
  const count = [...view.cards.values()].filter(isPending).length, button = document.getElementById("next");
  document.title = (count ? `(${count}) ` : "") + "agent-desk";
  document.getElementById("counts").textContent = `${view.cards.size} 件` + (count ? `・あと ${count}` : "");
  button.hidden = !nextPending();
  button.textContent = `次の手番（あと ${count}）`;
}

function setupPending() {
  const go = () => { const next = nextPending(); if (next) select(next); };
  document.getElementById("next").addEventListener("click", go);
  document.addEventListener("keydown", (e) => {
    if (e.key !== "n" || e.metaKey || e.ctrlKey || e.altKey || e.isComposing) return;
    if (e.target.closest("textarea, input, select, dialog, [contenteditable]")) return;
    e.preventDefault();
    go();
  });
}

// ---- 左のツリー ----

function nowLine(card) {
  if (!card) return "";
  if (card.state === "working") return card.doing || card.summary || "";
  return card.title || card.summary || "";
}

function makeNode(key) {
  const node = el("div", { className: "node", onclick: () => select(key) },
                  el("span", { className: "dot" }), el("span", { className: "label" }), el("span", { className: "elapsed" }),
                  el("div", { className: "line2" }));
  node.dataset.key = key;
  view.nodes.set(key, node);
  return node;
}

function paintNode(node, card, label, quitting) {
  node.className = "node " + (card ? card.state : "off") + (node.dataset.key === view.key ? " selected" : "") +
                   (node.classList.contains("root") ? " root" : "") + (quitting ? " quitting" : "");
  node.querySelector(".label").textContent = label;
  node.querySelector(".elapsed").textContent = quitting ? "終了中" : card ? (ORDER[card.state] === 0 || (node.dataset.key !== "manager" && isPending(card)) ? LABEL[card.state] + " " : "") + elapsed(card.since) + stillText(card) : "";
  node.classList.toggle("pending", !!card && node.dataset.key !== "manager" && isPending(card));
  node.querySelector(".line2").textContent = cut(nowLine(card), 80);
}

function renderTree(list) {
  const root = document.getElementById("agents");
  const bySession = new Map();
  for (const card of list) {
    if (!bySession.has(card.session)) bySession.set(card.session, []);
    bySession.get(card.session).push(card);
  }
  const seenNodes = new Set(), seenGroups = new Set();
  [...bySession.entries()].forEach(([session, cards], i) => {
    seenGroups.add(session);
    let group = view.groups.get(session);
    if (!group) {
      group = el("div", { className: "group" }, el("div", { className: "glabel" }), el("div", { className: "gbody" }));
      view.groups.set(session, group);
    }
    const quitting = view.quits[session] && !view.quits[session].end;
    group.querySelector(".glabel").textContent = cards.length > 1 ? session : "";
    group.classList.toggle("multi", cards.length > 1);
    const body = group.querySelector(".gbody");
    cards.forEach((card, j) => {
      const key = card.session + " " + card.pane;
      seenNodes.add(key);
      const node = view.nodes.get(key) || makeNode(key);
      const label = cards.length > 1 ? "claude（" + card.pane.replace("terminal_", "#") + "）" : session;
      paintNode(node, card, label, quitting);
      if (body.children[j] !== node) body.insertBefore(node, body.children[j] || null);
    });
    if (root.children[i] !== group) root.insertBefore(group, root.children[i] || null);
  });
  for (const [key, node] of view.nodes) if (!seenNodes.has(key)) { node.remove(); view.nodes.delete(key); }
  for (const [s, g] of view.groups) if (!seenGroups.has(s)) { g.remove(); view.groups.delete(s); }
  paintManagerRoot(list);
}

// 「いま動いているもの」の見出し：エージェント全体の様子（右の会話の相手＝まとめ役の状態は、答えている間だけ出す）
function paintManagerRoot(list) {
  const m = view.manager, card = m.card;
  const root = document.querySelector("#sec-manager .root");
  const top = list.map(c => c.state).sort((x, y) => (ORDER[x] ?? 5) - (ORDER[y] ?? 5))[0];
  root.className = "node root " + (top || "off") + (view.key === "manager" ? " selected" : "");
  root.querySelector(".elapsed").textContent = card && card.state === "working" ? "答えています" : view.loaded ? `${list.length} 件` : "";
  const where = (c) => c.session + (c.root ? "（" + c.root.split("/").pop() + "）" : "");
  const parts = [];
  const waiting = list.filter(c => ORDER[c.state] === 0), working = list.filter(c => c.state === "working");
  const failed = list.filter(c => c.state === "error");
  const done = list.filter(c => !waiting.includes(c) && !working.includes(c) && !failed.includes(c));
  if (waiting.length) parts.push("返事待ち：" + waiting.map(where).join("、"));
  if (failed.length) parts.push("エラー：" + failed.map(where).join("、"));
  if (working.length) parts.push("作業中：" + working.map(c => where(c) + (c.title ? " " + cut(c.title, 24) : "")).join("、"));
  if (done.length) parts.push("手が空いている：" + done.map(c => c.session).join("、"));
  root.querySelector(".line2").textContent = !view.loaded ? "" : list.length ? parts.join("。") : "動いているエージェントはありません";
  const last = m.turns.length ? m.turns[m.turns.length - 1] : null;
  const when = last && last.t ? new Date(last.t).toLocaleTimeString("ja-JP", { hour: "2-digit", minute: "2-digit" }) : "";
  root.querySelector(".when").textContent = !m.running ? "押すと右で話せます（会話の相手は止まっています）" : when ? `会話：${when} に最後の答え` + (m.modelNow ? `・${m.modelNow.replace("claude-", "")}` : "") : "押すと右で話せます";
}

// ---- 右の表示 ----

function tabsFor() { return isStatus() ? ["status"] : isManager() ? ["talk", "screen"] : ["screen", "history"]; }

function select(key, tab) {
  if (key !== view.key) {
    stopLive();
    live.note = "";
    view.drafts.set(view.key, $(".reply textarea").value);
    $(".reply textarea").value = view.drafts.get(key) || "";
    view.key = key;
    view.tab = null;
    view.talkSig = "";
    view.statusSig = "";
    $(".ask").dataset.sig = "";
    $(".screen pre").textContent = "";
    $(".history").replaceChildren();
    $(".quitbar").hidden = true;
    showError("");
    history.replaceState(null, "", "#" + encodeURIComponent(key));
  }
  setTab(tab || view.tab || tabsFor()[0]);
  document.querySelectorAll(".node").forEach(n => n.classList.toggle("selected", n.dataset.key === key));
  paintDetail();
}

function setTab(tab) {
  if (!tabsFor().includes(tab)) tab = tabsFor()[0];
  const changed = view.tab !== tab;
  view.tab = tab;
  detail.querySelectorAll(".tabs button").forEach(b => {
    b.hidden = !tabsFor().includes(b.dataset.tab);
    b.classList.toggle("on", b.dataset.tab === tab);
  });
  detail.querySelectorAll(".body .pane").forEach(p => { p.hidden = !p.classList.contains(tab); });
  if (tab !== "screen") stopLive();
  paintLive();
  if (changed && tab === "screen") loadScreen(true);
  if (changed && tab === "history") loadHistory();
  if (changed && tab === "talk") { view.talkSig = ""; paintTalk(); }
}

function paintDetail() {
  detail.classList.toggle("statusmode", isStatus());
  if (isStatus()) return paintStatus();
  const card = current(), manager = isManager();
  const session = manager ? "desk-manager" : view.key.split(" ")[0];
  const quit = view.quits[session];
  detail.className = manager ? (card && card.state === "working" ? "working" : "talkmode") : card ? card.state : "off";
  detail.querySelector(".pane.status").hidden = true;
  $(".badge").textContent = manager ? (card && card.state === "working" ? "答えています" : "会話")
    : card ? LABEL[card.state] || card.state : !view.loaded ? "読んでいます" : "なし";
  $(".name").textContent = manager ? "いま動いているもの" : view.key.replace(" terminal_1", "").replace(" terminal_", " #");
  $(".elapsed").textContent = card && !manager ? elapsed(card.since) + stillText(card) : "";
  $(".title").textContent = card && !manager ? card.title : "";
  $(".place").textContent = card && !manager ? card.place + (card.source === "none" ? "  記録なし" : "") : "";
  $(".now").textContent = card && card.state === "working" ? (card.doing || card.summary || "") :
                          card && card.state === "done" && !manager ? cut(card.last || card.summary, 400) : "";
  $(".open-diff").hidden = $(".same-place").hidden = manager || !card;
  loadReply();
  $(".start").hidden = !manager || view.manager.running || !view.loaded;
  $(".quit").hidden = !card || (quit && !quit.end);
  $(".quick").hidden = !manager;
  paintManagerPrefs(manager);
  $(".reply textarea").placeholder = manager ? "ここに話すと、全体を見て答えます（Shift+Enter で送る）" : "返事（Shift+Enter で送る）";
  detail.querySelectorAll(".reply button, .quick button").forEach(b => { b.disabled = !card; });
  $(".quitting").textContent = !quit ? "" : quit.error ? `終えられませんでした：${quit.error}` : quit.step;
  $(".quitting").classList.toggle("failed", !!(quit && quit.error));
  const gone = $(".gone");
  gone.hidden = !!card || manager || !view.loaded;
  gone.textContent = card || manager ? "" : quit && quit.end && !quit.error ? "このセッションは終えました。" : "このセッションはもうありません。";
  // 描くたびに決め直す（一覧が届く前や、いなくなって戻ったときに、隠れたままにしない）
  detail.querySelectorAll(".body .pane:not(.gone)").forEach(p => { p.hidden = !gone.hidden || !p.classList.contains(view.tab); });
  if (!card) stopLive();
  $(".live-on").disabled = !card;
  if (manager && view.manager.error) showError(view.manager.error);
  renderAsk();
  if (view.tab === "talk") paintTalk();
}

// ---- 会話の相手のモデルと考える深さ（次に「会話を始める」ときから効く） ----

const FALLBACK_MODELS = ["opus", "fable", "sonnet", "haiku"];
const FALLBACK_EFFORTS = ["low", "medium", "high", "xhigh", "max"];

function paintManagerPrefs(manager) {
  const box = $(".mprefs");
  if (!manager) return paintSessionPrefs(box, current());
  const m = view.manager, p = m.prefs || { model: "", effort: "" };
  const models = view.claude ? view.claude.choices.models : FALLBACK_MODELS;
  const efforts = view.claude ? view.claude.choices.efforts : FALLBACK_EFFORTS;
  const note = view.prefsNote && Date.now() - view.prefsNote.at < 60000 ? view.prefsNote.text : "";
  const sig = JSON.stringify([p, models, m.running, m.modelNow, note]);
  if (box.dataset.sig === sig || box.contains(document.activeElement)) return;
  box.dataset.sig = sig;
  const save = async (model, effort) => {
    showError("");
    box.querySelectorAll("select").forEach(s => { s.disabled = true; });
    try {
      const got = await api("/api/manager/prefs", { model, effort });
      m.prefs = { model: got.model, effort: got.effort };
      view.prefsNote = { text: got.note || (m.running ? "" : "次に「会話を始める」ときから効きます"), at: Date.now() };
      box.dataset.sig = ""; paintManagerPrefs(true);
    }
    catch (e) { showError(e); box.dataset.sig = ""; paintManagerPrefs(true); }
  };
  const general = view.claude ? `（Claude の設定：${view.claude.model || "既定"}・${view.claude.effort || "既定"}）` : "";
  box.replaceChildren(
    el("label", {}, "モデル ", choose([["", "Claude の設定どおり"], ...models.map(x => [x, x])], p.model, v => save(v, p.effort))),
    el("label", {}, "考える深さ ", choose([["", "Claude の設定どおり"], ...efforts.map(x => [x, x])], p.effort, v => save(p.model, v))),
    el("span", { className: "hint" }, note || ((m.running ? (m.modelNow ? `いまは ${m.modelNow.replace("claude-", "")} で動いています。` : "") +
      "変えると、手が空いていればいまの会話にもすぐ効きます" : "次に「会話を始める」ときから効きます") + general)));
}

// ---- 各セッションのモデルと考える深さ（手が空いているときに /model・/effort を打ち込む） ----

const BUSY = ["working", "asking", "permission"];

function paintSessionPrefs(box, card) {
  if (!card) { box.replaceChildren(); box.dataset.sig = ""; return; }
  const key = card.session + " " + card.pane;
  const models = view.claude ? view.claude.choices.models : FALLBACK_MODELS;
  const efforts = view.claude ? view.claude.choices.efforts : FALLBACK_EFFORTS;
  const busy = BUSY.includes(card.state);
  const mine = view.sessionPrefs[key] || {};
  const note = mine.note && Date.now() - mine.note.at < 60000 ? mine.note.text : "";
  const sig = JSON.stringify([key, models, busy, card.model, mine, note]);
  if (box.dataset.sig === sig || box.contains(document.activeElement)) return;
  box.dataset.sig = sig;
  const save = async (part, value) => {
    showError("");
    if (box.contains(document.activeElement)) document.activeElement.blur();
    box.querySelectorAll("select").forEach(s => { s.disabled = true; });
    box.querySelector(".hint").textContent = "打ち込んでいます…";
    try {
      const got = await api("/api/session/prefs", { s: card.session, p: card.pane, part, value: value === "general" ? "" : value });
      const keep = view.sessionPrefs[key] = { ...(view.sessionPrefs[key] || {}), note: { text: got.note, at: Date.now() } };
      if (got.applied && part === "effort") keep.effort = value === "general" ? "auto" : value;
      setTimeout(refresh, 400);
    } catch (e) { showError(e); }
    box.dataset.sig = ""; paintSessionPrefs(box, current());
  };
  const now = card.model ? card.model.replace("claude-", "") : "";
  const model = choose([["keep", now ? `${now}（いま）` : "変える…"], ["general", `Claude の設定どおり（${(view.claude && view.claude.model) || "既定"}）`],
                        ...models.map(x => [x, x])], "keep", v => v !== "keep" && save("model", v));
  const effort = choose([["keep", mine.effort ? `${mine.effort}（ここで選んだ）` : "変える…"], ["general", "モデルの既定（auto）"],
                         ...efforts.map(x => [x, x])], "keep", v => v !== "keep" && save("effort", v));
  model.disabled = effort.disabled = busy;
  box.replaceChildren(el("label", {}, "モデル ", model), el("label", {}, "考える深さ ", effort),
    el("span", { className: "hint" }, note || (busy ? "作業中・返事待ちの間は変えられません" : "選ぶと、このセッションにすぐ効きます（ほかのセッションと全体の設定は変わりません）")));
}

// ---- 待っている質問・許可 ----

function optionButton(n, label, description) {
  return el("button", { type: "button", onclick: () => { answered(); act("/api/key", { key: String(n) }); } },
            n + ". " + label, description ? el("small", {}, description) : null);
}

async function renderAsk() {
  const card = current();
  const box = $(".ask");
  const sig = card ? view.key + " " + card.state + " " + card.since : "";
  if (box.dataset.sig === sig) return;
  box.dataset.sig = sig;
  box.replaceChildren();
  if (!card) return;
  if (card.state === "asking" && card.question) {
    const qs = card.question;
    if (qs.length === 1 && !qs[0].multiSelect) {
      box.append(el("div", { className: "q" }, qs[0].question || ""),
                 el("div", { className: "options" }, ...(qs[0].options || []).map((o, i) => optionButton(i + 1, o.label, o.description))));
    } else {
      for (const one of qs) box.append(el("div", { className: "q" }, one.question || ""));
      box.append(el("div", {}, "質問が複数あるか、複数選べる質問です。 ", liveButton()));
      setTab("screen");
    }
  } else if (card.state === "permission" || card.state === "asking") {
    const p = card.permission || {};
    box.append(el("div", { className: "q" }, ((p.tool ? p.tool + "：" : "") + (p.input || "")) || "確認を待っています"));
    try {
      const { options } = await api(`/api/screen?${q(card)}`);
      if (box.dataset.sig !== sig) return;
      if (options.length) box.append(el("div", { className: "options" }, ...options.map(o => optionButton(o.n, o.label))));
      else { box.append(el("div", {}, "番号では答えられない画面です。 ", liveButton())); setTab("screen"); }
    } catch (e) { showError(e); }
  }
}

// ---- 画面・履歴・会話 ----

let screenAsked = 0, screenShown = 0;  // 頼んだ順。遅れて届いた古い画面で、新しい画面を上書きしない

async function loadScreen(jump) {
  const card = current();
  if (view.tab !== "screen" || !card) return;
  const key = view.key, turn = ++screenAsked;
  try {
    const { screen, state } = await api(`/api/screen?${q(card)}&n=${SCREEN_LINES}`);
    if (key !== view.key || turn < screenShown) return;
    screenShown = turn;
    watchLive(state);
    const pre = $(".screen pre"), box = $(".screen");
    const atEnd = jump || box.scrollTop + box.clientHeight >= box.scrollHeight - 8;
    pre.textContent = screen.replace(/─{24,}/g, "─".repeat(24));  // 罫線は端末の幅（320桁）だけあるので縮める
    if (atEnd) box.scrollTop = box.scrollHeight;
  } catch (e) { showError(e); }
}

function turnView(t, full) {
  const tools = Object.entries(t.tools).map(([k, v]) => v > 1 ? `${k}×${v}` : k).join("  ");
  const when = t.t ? new Date(t.t).toLocaleString("ja-JP", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" }) : "";
  const answer = !t.answer ? null : full ? el("div", { className: "ai" }, rich(t.answer))
    : el("details", {}, el("summary", {}, cut(t.answer.split("\n").find(l => l.trim()) || "", 160)), el("p", { className: "ai" }, rich(t.answer)));
  return el("div", { className: "turn" }, el("div", { className: "t" }, when), el("div", { className: "you" }, full ? t.prompt : cut(t.prompt, 600)),
            tools ? el("div", { className: "tools" }, tools) : null, answer);
}

async function loadHistory() {
  const card = current();
  const box = $(".history");
  if (!card) return;
  const key = view.key;
  box.replaceChildren(el("div", {}, "読んでいます…"));
  try {
    const h = await api(`/api/history?${q(card)}`);
    if (key !== view.key) return;
    const items = [el("div", { className: "row" }, el("span", { className: "grow" }), el("button", { type: "button", onclick: loadHistory }, "読み直す"))];
    if (h.worklogs.length) {
      const shown = el("div", { className: "worklog", hidden: true });
      items.push(el("div", { className: "worklogs" }, "作業ログ：", ...h.worklogs.map(name => el("button", { type: "button", onclick: async () => {
        try { const { text } = await api(`/api/worklog?${q(card)}&name=${encodeURIComponent(name)}`); shown.textContent = text; shown.hidden = false; }
        catch (e) { showError(e); }
      } }, name.slice(8, 18)))), shown);
    }
    if (!h.turns.length) items.push(el("div", {}, card.transcript ? "会話はまだありません" : "会話記録が見つかりません"));
    for (const t of h.turns) items.push(turnView(t, false));
    box.replaceChildren(...items);
  } catch (e) { box.replaceChildren(); showError(e); }
}

function paintTalk() {
  const turns = view.manager.turns;
  const sig = turns.length + ":" + (turns.length ? (turns[turns.length - 1].answer || "").length : 0);
  if (sig === view.talkSig || !turns.length) return;
  view.talkSig = sig;
  const talk = $(".talk");
  talk.replaceChildren(...turns.map(t => turnView(t, true)));
  talk.scrollTop = talk.scrollHeight;
}

// ---- 状況 ----

const hhmm = (t) => new Date(t * 1000).toLocaleString("ja-JP", { month: "numeric", day: "numeric", hour: "2-digit", minute: "2-digit" });
const bullets = (items, cls) => items && items.length ? el("ul", { className: cls || "" }, ...items.map(i => el("li", {}, rich(i)))) : null;

function summaryOf(place) {
  const s = view.status && view.status.summary;
  return s ? (s.projects || []).find(p => p.place === place) : null;
}

// 作業フォルダで今動いているエージェントの、いちばん目を引く状態
function liveState(place) {
  const states = [...view.cards.values()].filter(c => c.root === place).map(c => c.state);
  return states.sort((x, y) => (ORDER[x] ?? 5) - (ORDER[y] ?? 5))[0] || "";
}

function span(seconds) {
  const m = Math.floor(seconds / 60);
  return m >= 60 ? `${Math.floor(m / 60)}時間${m % 60}分` : `${m}分`;
}

// 今日いちばん時間を使ったものから並べる（今日使っていないものは、最後に動いた順）
function byFocus(groups) {
  return groups.slice().sort((a, b) => (b.today - a.today) || (b.last - a.last));
}

function focusLine(st) {
  const today = byFocus(st.groups).filter(g => g.today >= 60);
  if (!today.length) return "今日はまだ AI が動いていません";
  const rest = today.slice(1, 4).map(g => g.name).join("、");
  return `いちばんは ${today[0].name}（${span(today[0].today)}）` + (rest ? `。ほかに ${rest}` : "");
}

function renderStatusBox() {
  const st = view.status;
  const box = document.getElementById("sec-status");
  if (!st) return;
  const s = st.summary;
  const root = box.querySelector(".root");
  const total = st.groups.reduce((n, g) => n + g.today, 0);
  root.querySelector(".elapsed").textContent = total >= 60 ? "今日 " + span(total) : "";
  root.querySelector(".line2").textContent = s ? s.overall : focusLine(st);
  root.querySelector(".line2").title = focusLine(st);
  root.querySelector(".when").textContent = st.running ? (st.mode === "tidy" ? "整理しています…" : "要約しています…")
    : (s ? `${hhmm(s.t)} の要約` : "まだ要約がありません") + "・" + focusLine(st);
  root.querySelector(".when").title = `次の要約は ${st.next}（新しいやりとりがあれば）`;
  root.querySelector(".tidy").disabled = st.running;
  root.classList.toggle("selected", view.key === "status");
  const list = box.querySelector(".projects");
  const groups = byFocus(st.groups).slice(0, 12);
  const most = Math.max(60, ...groups.map(g => g.today));
  const sig = JSON.stringify([s && s.t, view.key, groups.map(g => [g.place, g.last, g.today, g.open.length, liveState(g.place)])]);
  if (list.dataset.sig === sig) return;
  list.dataset.sig = sig;
  list.replaceChildren(...groups.map(g => {
    const sum = summaryOf(g.place);
    const left = sum ? sum.next.length : g.open.length;
    const state = liveState(g.place);
    const row = el("div", { className: "node project " + (state || "off"), onclick: () => select("status:" + g.place) },
                   el("span", { className: "dot", title: state ? "ここで動いているエージェント：" + LABEL[state] : "動いているエージェントはなし" }),
                   el("span", { className: "label" }, g.name, left ? el("small", { className: "left", title: "やり残し" }, " 残り" + left) : null),
                   el("span", { className: "elapsed" }, g.today >= 60 ? span(g.today) : elapsed(g.last) + "前"),
                   el("div", { className: "line2" }, cut(sum ? sum.now : g.turns[0] && g.turns[0].prompt, 90)),
                   el("div", { className: "bar" }, el("i")));
    row.querySelector(".bar i").style.width = Math.round(100 * g.today / most) + "%";
    row.dataset.key = "status:" + g.place;
    row.classList.toggle("selected", row.dataset.key === view.key);
    return row;
  }));
}

function projectCard(place, sum, group) {
  return el("div", { className: "pcard" },
            el("div", { className: "phead" },
               el("a", { href: "#" + encodeURIComponent("status:" + place) }, group ? group.name : place),
               el("span", { className: "place" }, place),
               group ? el("span", { className: "elapsed" }, elapsed(group.last) + "前") : null),
            sum ? el("p", {}, rich(sum.now)) : null,
            sum && sum.next.length ? el("div", { className: "h" }, "やり残し") : null, sum ? bullets(sum.next, "next") : null,
            sum && sum.done.length ? el("div", { className: "h" }, "最近終わったこと") : null, sum ? bullets(sum.done, "done") : null,
            !sum && group && group.open.length ? el("div", { className: "h" }, "やり残し（返事から）") : null,
            !sum && group ? bullets(group.open, "next") : null);
}

function paintStatus() {
  if (isClaude()) return paintClaude();
  const st = view.status;
  const pane = detail.querySelector(".pane.status");
  detail.className = "statusmode";
  detail.querySelectorAll(".body .pane").forEach(p => { p.hidden = p !== pane; });
  $(".badge").textContent = "状況";
  $(".elapsed").textContent = "";
  $(".title").textContent = "";
  $(".place").textContent = "";
  $(".quitting").textContent = "";
  $(".gone").textContent = "";
  if (!st) { pane.replaceChildren(el("p", {}, "読んでいます…")); return; }
  const s = st.summary;
  const place = view.key === "status" ? null : view.key.slice(7);
  const group = place && st.groups.find(g => g.place === place);
  $(".name").textContent = place ? (group ? group.name : place) : "状況";
  const sig = JSON.stringify([view.key, s && s.t, st.running, st.error, group && [group.last, group.count]]);
  if (sig === view.statusSig) return;
  view.statusSig = sig;
  const head = el("div", { className: "row" },
                  el("span", { className: "when" }, st.running ? "要約しています（1〜2分）…" : s ? `${hhmm(s.t)} に${s.mode === "tidy" ? "整理" : "要約"}（AI）。次の要約は ${st.next}（新しいやりとりがあれば）` : "まだ要約がありません"),
                  el("span", { className: "grow" }),
                  el("button", { type: "button", disabled: st.running, onclick: tidy }, "整理する"));
  const items = [head, st.error ? el("div", { className: "error" }, st.error) : null];
  if (!place) {
    if (s) items.push(el("p", { className: "overall" }, rich(s.overall)));
    const groups = byFocus(st.groups);
    const most = Math.max(60, ...groups.map(g => g.total));
    items.push(el("div", { className: "h" }, `AI が動いた時間（今日／ここ3日）`),
               el("div", { className: "spent" }, ...groups.map(g => el("div", { className: "srow" },
                 el("span", {}, g.name),
                 el("span", { className: "sbar" }, el("i", { className: "total", style: `width:${Math.round(100 * g.total / most)}%` }),
                    el("i", { className: "today", style: `width:${Math.round(100 * g.today / most)}%` })),
                 el("span", { className: "elapsed" }, `${span(g.today)}／${span(g.total)}`)))));
    for (const g of groups) items.push(projectCard(g.place, summaryOf(g.place), g));
  } else {
    items.push(projectCard(place, summaryOf(place), group));
    items.push(el("div", { className: "h" }, `やりとり（新しい順。ここ${3}日で ${group ? group.count : 0} 回）`));
    for (const t of group ? group.turns : []) {
      items.push(el("div", { className: "turn" },
                    el("div", { className: "t" }, hhmm(t.t) + (t.session ? "  " + t.session : "") + (t.tools ? `  道具 ${t.tools} 回` : "")),
                    el("div", { className: "you" }, cut(t.prompt, 400)),
                    t.answer ? el("details", {}, el("summary", {}, cut(t.answer.split("\n").find(l => l.trim()) || "", 160)), el("p", { className: "ai" }, rich(t.answer))) : null,
                    t.open.length ? el("div", { className: "open" }, "やり残し：", bullets(t.open)) : null));
    }
  }
  pane.replaceChildren(...items.filter(Boolean));
}

// ---- Claude の状況 ----

const CLAUDE_PARTS = {
  model: "モデルと考える深さ",
  skills: "スキル",
  mcp: "MCP",
  plugins: "プラグイン",
  hooks: "hook",
};

const clock = (t) => new Date(t * 1000).toLocaleTimeString("ja-JP", { hour: "2-digit", minute: "2-digit" });
const dayClock = (t) => new Date(t * 1000).toLocaleString("ja-JP", { month: "numeric", day: "numeric", weekday: "short", hour: "2-digit", minute: "2-digit" });
const sameDay = (t) => new Date(t * 1000).toDateString() === new Date().toDateString();
const resetAt = (t) => t ? (sameDay(t) ? clock(t) : dayClock(t)) + " に戻る" : "";
const USAGE = { five_hour: "5時間", seven_day: "7日" };

// 枝の一言：それぞれの中身の要点だけ（見出しとは重ねない）
function claudeLines(c) {
  const off = (n) => n ? `（切っている ${n}）` : "";
  const used = c.skills.filter(s => s.count && s.state !== "off").sort((a, b) => b.count - a.count).slice(0, 3).map(s => `${s.name} ${s.count}回`).join("、");
  const mcpOff = c.mcp.filter(m => !m.on).length, plugOff = c.plugins.filter(p => !p.on).length, skillOff = c.skills.filter(s => s.state === "off").length;
  return {
    model: `${c.model || "既定"}・${c.effort || "既定"}` + (c.mode ? `・${c.mode} モード` : ""),
    skills: (used ? `よく使う：${used}` : "") + off(skillOff),
    mcp: c.mcp.filter(m => m.on).map(m => m.name).join("、") + off(mcpOff),
    plugins: c.plugins.map(p => `${p.name.split("@")[0]}${p.on ? "" : "（切）"}`).join("、") || "なし",
    hooks: [...new Set(c.hooks.map(h => h.what))].join("、") || "なし",
  };
}

function claudeCount(c, part) {
  return { model: "", skills: c.skills.length, mcp: c.mcp.length, plugins: c.plugins.length, hooks: c.hooks.length }[part];
}

// 見出し：使用量（/usage と同じ数字）
function renderClaudeBox() {
  const c = view.claude;
  if (!c) return;
  const sec = document.getElementById("sec-claude"), root = sec.querySelector(".root");
  const u = c.usage || {};
  root.classList.toggle("selected", view.key === "claude");
  root.querySelector(".elapsed").textContent = u.five_hour ? `5時間 ${u.five_hour.used}%` : "";
  root.querySelector(".line2").textContent = !u.at ? "使用量の記録がまだありません（Claude Code のステータスラインが動くと出ます）"
    : Object.entries(USAGE).filter(([k]) => u[k]).map(([k, name]) => `${name}で ${u[k].used}%（${resetAt(u[k].resets)}）`).join("・");
  root.querySelector(".when").textContent = (u.at ? `${clock(u.at)} の記録・` : "") + `Claude Code ${c.version ? "v" + c.version : ""}`;
  const list = document.getElementById("claude-items");
  const lines = claudeLines(c);
  const sig = JSON.stringify([view.key, lines]);
  if (list.dataset.sig === sig) return;
  list.dataset.sig = sig;
  list.replaceChildren(...Object.entries(CLAUDE_PARTS).map(([part, name]) => {
    const n = claudeCount(c, part);
    const row = el("div", { className: "node plain" + (view.key === "claude:" + part ? " selected" : ""), onclick: () => select("claude:" + part) },
                   el("span", { className: "dot" }), el("span", { className: "label" }, name), el("span", { className: "elapsed" }, n === "" ? "" : String(n)),
                   el("div", { className: "line2" }, lines[part]));
    row.dataset.key = "claude:" + part;
    return row;
  }));
}

function table(head, rows) {
  return el("table", { className: "list" }, el("tr", {}, ...head.map(h => el("th", {}, h))),
            ...rows.map(r => el("tr", {}, ...r.map(v => el("td", {}, v ?? "")))));
}

async function setClaude(part, name, value) {
  showError("");
  try {
    view.claude = await api("/api/claude/set", { part, name, value });
    view.statusSig = "";
    renderClaudeBox();
    paintClaude();
  } catch (e) { showError(e); view.statusSig = ""; paintClaude(); }
}

function choose(options, current, onchange) {
  const box = el("select", { onchange: () => onchange(box.value) },
                 ...options.map(([value, label]) => el("option", { value }, label)));
  box.value = current;
  return box;
}

function toggle(on, onclick) {
  return el("button", { type: "button", className: "switch" + (on ? " on" : ""), onclick: () => onclick(!on) }, on ? "入" : "切");
}

const WRITES = "変えると ~/.claude/settings.json に書きます（書く前の写しを ~/.local/state/agent-desk/settings-backup/ に残します）。新しく起動するセッションから効きます。";

function claudePart(c, part) {
  const day = (t) => t ? new Date(t * 1000).toLocaleDateString("ja-JP", { month: "numeric", day: "numeric" }) : "";
  const efforts = [["", "既定"], ...c.choices.efforts.map(e => [e, e])];
  if (part === "model") return [table(["何の", "設定"], [
      ["既定のモデル", choose([["", "既定"], ...c.choices.models.map(m => [m, m])], c.model, v => setClaude("model", "", v))],
      ["既定の考える深さ", choose(efforts, c.effort, v => setClaude("effort", "", v))],
      ...Object.keys(c.efforts).map(m => [m + " の考える深さ", choose(efforts, c.efforts[m], v => setClaude("effort", m, v))]),
      ["許可のモード", c.mode || "既定"], ["Claude Code の版", c.version]]),
    el("p", { className: "hint" }, WRITES + " 許可のモードは見るだけです。")];
  if (part === "skills") return [table(["名前", "どこの", "使い方", "使った回数", "最後に使った日", "説明"], c.skills.map(s =>
      [s.name, s.from, choose(Object.entries(c.choices.skills), s.state, v => setClaude("skill", s.name, v)), s.count || "", day(s.last), s.desc])),
    el("p", { className: "hint" }, "「名前だけ見せる」は説明を AI に渡さない、「自分で呼ぶときだけ」は AI からは呼ばず /名前 でだけ使う。" + WRITES)];
  if (part === "mcp") return [table(["名前", "入切", "種類", "使える場所"], c.mcp.map(m =>
      [m.name, m.can ? toggle(m.on, v => setClaude("mcp", m.name, v)) : "プラグインで", m.kind, m.scope])),
    el("p", { className: "hint" }, "切ると deniedMcpServers に入り、どのフォルダでも使わなくなります。プラグインの MCP はプラグインごと切ります。" + WRITES),
    el("p", { className: "hint" }, "claude.ai でつないだもの（Gmail・Google ドライブなど）は Mac の設定ファイルにないので、ここには出ません。秘密が入りうる引数・環境変数・URL のパスは出しません。")];
  if (part === "plugins") return [table(["名前", "入切", "版", "スキル", "MCP"], c.plugins.map(p =>
      [p.name, toggle(p.on, v => setClaude("plugin", p.name, v)), p.version, p.skills, p.mcp])),
    el("p", { className: "hint" }, "切ると、中のスキルと MCP がまとめて使えなくなります。" + WRITES)];
  if (part === "hooks") return [table(["いつ", "対象", "動かすもの"], c.hooks.map(h => [h.event, h.matcher, h.what])),
    el("p", { className: "hint" }, "hook は全部のセッションに響くので、ここでは見るだけです。")];
  return [];
}

// 見出しを押したとき：使用量と、「いま動いているもの」「全体像」の概要を1枚に
function claudeTop(c) {
  const u = c.usage || {};
  const items = [el("div", { className: "h" }, "使用量" + (u.at ? `（${clock(u.at)} の記録。/usage と同じ数字）` : ""))];
  if (!u.at) items.push(el("p", { className: "hint" }, "まだ記録がありません。Claude Code のステータスラインが動くと出ます。"));
  else items.push(el("div", { className: "spent usage" }, ...Object.entries(USAGE).filter(([k]) => u[k]).map(([k, name]) =>
    el("div", { className: "srow" }, el("span", {}, name),
       el("span", { className: "sbar" }, el("i", { className: "today " + (u[k].used >= 80 ? "high" : ""), style: `width:${Math.min(100, u[k].used)}%` })),
       el("span", { className: "elapsed" }, `${u[k].used}%・${resetAt(u[k].resets)}`)))));
  for (const [id, key, name] of [["sec-manager", "manager", "いま動いているもの"], ["sec-status", "status", "全体像"]]) {
    const root = document.querySelector(`#${id} .root`);
    items.push(el("div", { className: "h" }, el("a", { href: "#" + key }, name)),
               el("p", { className: "overall" }, root.querySelector(".line2").textContent || "まだありません"),
               el("div", { className: "when" }, root.querySelector(".when").textContent));
  }
  return items;
}

function paintClaude() {
  const c = view.claude, pane = detail.querySelector(".pane.status");
  detail.className = "statusmode";
  detail.querySelectorAll(".body .pane").forEach(p => { p.hidden = p !== pane; });
  $(".badge").textContent = "Claude";
  for (const k of [".elapsed", ".title", ".place", ".quitting", ".gone"]) $(k).textContent = "";
  const part = view.key.split(":")[1];
  $(".name").textContent = part ? CLAUDE_PARTS[part] : "Claude";
  if (!c) { pane.replaceChildren(el("p", {}, "読んでいます…")); return; }
  const top = part ? "" : ["#sec-manager", "#sec-status"].map(id => document.querySelector(id + " .root").innerText).join("|");
  const sig = JSON.stringify([view.key, c, top]);
  if (sig === view.statusSig) return;
  if (pane.contains(document.activeElement) && document.activeElement.tagName === "SELECT") return;  // 選んでいる途中は描き直さない
  view.statusSig = sig;
  pane.replaceChildren(...(part ? claudePart(c, part) : claudeTop(c)));
}

async function refreshClaude() {
  try {
    view.claude = await api("/api/claude");
    renderClaudeBox();
    if (isClaude()) paintClaude();
  } catch (e) { document.getElementById("status").textContent = "Claude の状況を読めません：" + e.message; }
}

async function tidy() {
  try {
    await api("/api/status/run", { mode: "tidy" });
    await refreshStatus();
  } catch (e) { showError(e); }
}

async function refreshStatus() {
  try {
    view.status = await api("/api/status");
    renderStatusBox();
    if (isStatus()) paintStatus();
  } catch (e) { document.getElementById("status").textContent = "状況を読めません：" + e.message; }
}

// ---- 直接操作：打った字とキーを、選んでいるペインに全部そのまま届ける ----

const LIVE_POLL = 400;  // 直接操作の間、画面を取り直す間（ミリ秒）
const LIVE_ECHO = 80;  // キーを届けてから、画面を取り直すまで
const LIVE_KEYS = { ArrowUp: "up", ArrowDown: "down", ArrowLeft: "left", ArrowRight: "right", Enter: "enter", Escape: "esc",
                    Tab: "tab", Backspace: "backspace", " ": "space" };
const LIVE_PASTE = 200;  // これより長い貼り付けは断る（1字ずつ届けるので）
const LIVE_WAIT = 4000;  // 打った命令の画面が、これだけ待っても開かなければ、直接操作を終える
const live = { key: null, opened: false, calm: 0, timer: 0, note: "", until: 0 };
const keyQueue = [];
let keySending = false, echoTimer = 0;

// 待っているキーを、押した順に1つずつ届ける。つまずいたら残りは捨てる（途中が抜けたまま続けない）
async function pumpKeys() {
  if (keySending) return;
  keySending = true;
  showError("");
  while (keyQueue.length) {
    try { await api("/api/key", keyQueue.shift()); }
    catch (e) { keyQueue.length = 0; showError(e); }
  }
  keySending = false;
  clearTimeout(echoTimer);
  echoTimer = setTimeout(() => loadScreen(), LIVE_ECHO);
}

function pass(...presses) {
  const card = current();
  if (!card) return;
  answered();
  for (const press of presses) keyQueue.push({ s: card.session, p: card.pane, ...press });
  pumpKeys();
}

const press = (name) => /^[0-9]$/.test(name) ? { key: name, typed: true } : { key: name };
const liveButton = () => el("button", { type: "button", onclick: () => startLive() }, "直接操作で答える");

// waiting は、打った命令の画面が開くのを待っているとき（開かないまま済む命令なら、少し待って自分で終わる）
function startLive(waiting = false) {
  if (!current()) return;
  setTab("screen");
  clearInterval(live.timer);
  Object.assign(live, { key: view.key, opened: false, calm: 0, note: "", until: waiting ? Date.now() + LIVE_WAIT : 0, timer: setInterval(() => loadScreen(), LIVE_POLL) });
  paintLive();
  $(".live-input").value = "";
  $(".live-input").focus();
  loadScreen(true);
}

function stopLive(note) {
  if (!live.key) return;
  clearInterval(live.timer);
  live.key = null;
  keyQueue.length = 0;
  live.note = note || "";
  // 続けて打った字は、ペインではなく返事の欄に入るようにする
  if (document.activeElement === $(".live-input")) $(".reply textarea").focus({ preventScroll: true });
  paintLive();
}

// 質問や一覧の画面が出て、入力待ちに戻ったら抜ける（描き直しの途中を見ないよう、2回続けて確かめる）
function watchLive(state) {
  if (!live.key) return;
  if (state !== "ready") { live.opened = true; live.calm = 0; }
  else if (live.opened && ++live.calm >= 2) stopLive("入力待ちに戻ったので、直接操作を終えました。");
  else if (!live.opened && live.until && Date.now() > live.until) stopLive();
}

function paintLive() {
  const on = !!live.key;
  $(".live").hidden = !on;
  $(".keys").hidden = on || view.tab !== "screen";
  $(".where").textContent = on ? `直接操作中 → ${live.key === "manager" ? "会話の相手" : live.key.replace(" terminal_1", "").replace(" terminal_", " #")}` : "";
  $(".keys .text").textContent = live.note || "画面を開いている間は、↑ ↓ Enter Esc Tab Space と数字キーだけがそのまま届きます（入力欄で打っているときは届きません）";
  detail.classList.toggle("livemode", on);
}

function setupLive() {
  const input = $(".live-input");
  $(".live-on").addEventListener("click", () => startLive());
  $(".live-off").addEventListener("click", () => stopLive());
  // 変換を決めた字と貼り付けた字は、欄に入ったものを1字ずつ届けて空にする
  const flush = () => {
    const text = input.value;
    if (!text || !live.key) return;
    input.value = "";
    if ([...text].length > LIVE_PASTE) return showError("長い文は、下の返事の欄から送ってください");
    pass(...[...text].map(c => /^[0-9]$/.test(c) ? press(c) : { char: c }));
  };
  input.addEventListener("compositionend", () => setTimeout(flush, 0));
  input.addEventListener("input", (e) => { if (!e.isComposing) setTimeout(flush, 0); });
  input.addEventListener("keydown", (e) => {
    if (e.isComposing || e.keyCode === 229) return;  // 変換中。Safari は、変換を決める Enter を 229 で知らせる
    if (e.ctrlKey && e.key === "g") { e.preventDefault(); return stopLive(); }
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const name = e.key === "Tab" && e.shiftKey ? "backtab" : LIVE_KEYS[e.key] || (/^[0-9]$/.test(e.key) ? e.key : null);
    if (!name && [...e.key].length !== 1) return;
    e.preventDefault();
    pass(name ? press(name) : { char: e.key });
  });
  // ほかのところを押したらやめる（ブラウザの外へ移っただけなら続ける）
  input.addEventListener("blur", () => setTimeout(() => { if (document.hasFocus() && document.activeElement !== input) stopLive(); }, 0));
}

// ---- スラッシュコマンド：名前で選ぶ。どう動かすか（do）はサーバーが決める ----

const commandBox = document.getElementById("commands");
const picking = { card: null, list: [], shown: [], at: 0, name: "" };

async function openCommands() {
  const card = current();
  if (!card || commandBox.open) return;
  stopLive();
  Object.assign(picking, { card, list: [], shown: [], at: 0 });
  commandBox.querySelector(".dtitle").textContent = "/ コマンド → " + (isManager() ? "会話の相手" : card.session);
  commandBox.querySelector(".error").textContent = "";
  commandBox.querySelector(".sure").hidden = true;
  commandBox.querySelector(".find").value = "";
  commandBox.showModal();
  commandBox.querySelector(".find").focus();
  paintCommands();
  try { picking.list = (await api(`/api/commands?${q(card)}`)).commands; paintCommands(); }
  catch (e) { commandBox.querySelector(".error").textContent = e.message; }
}

// 名前の頭が合うもの、名前の途中が合うもの、説明が合うものの順（それぞれの中は、よく使う順）
function matchCommands(list, text) {
  const word = text.trim().replace(/^\//, "").toLowerCase();
  if (!word) return list;
  const rank = (c) => { const n = c.name.toLowerCase(); return n.startsWith(word) || n.includes(":" + word) ? 0 : n.includes(word) ? 1 : (c.word || "").toLowerCase().includes(word) ? 2 : 3; };
  return list.map(c => [rank(c), c]).filter(([r]) => r < 3).sort((a, b) => a[0] - b[0]).map(([, c]) => c);
}

function paintCommands() {
  picking.shown = matchCommands(picking.list, commandBox.querySelector(".find").value);
  picking.at = Math.max(0, Math.min(picking.at, picking.shown.length - 1));
  commandBox.querySelector(".list").replaceChildren(...picking.shown.map((c, i) =>
    el("div", { className: "command" + (i === picking.at ? " on" : ""), onclick: () => runCommand(c.name) },
       el("b", {}, "/" + c.name), el("span", { className: "word" }, c.word || ""), el("span", { className: "from" }, c.from || ""))));
  const on = commandBox.querySelector(".command.on");
  if (on) on.scrollIntoView({ block: "nearest" });
}

async function runCommand(name, confirmed = false) {
  const { card } = picking, error = commandBox.querySelector(".error");
  error.textContent = "";
  let got;
  try { got = await api("/api/command", { s: card.session, p: card.pane, name, confirmed }); }
  catch (e) { error.textContent = e.message; return; }
  if (got.do === "confirm") {
    picking.name = name;
    commandBox.querySelector(".sure .text").textContent = got.ask;
    commandBox.querySelector(".sure").hidden = false;
    commandBox.querySelector(".sure .no").focus();
    return;
  }
  commandBox.close();
  const pick = (index) => {  // モデル・考える深さの選択を開く
    const select = detail.querySelectorAll(".mprefs select")[index];
    if (!select || select.disabled) return showError("作業中・返事待ちの間は変えられません");
    select.focus();
    try { select.showPicker(); } catch { /* 開けないブラウザでは、選ぶところに移るだけ */ }
  };
  if (got.do === "model") pick(0);
  else if (got.do === "effort") pick(1);
  else if (got.do === "usage") select("claude");
  else if (got.do === "quit") $(".quit").click();
  else if (got.do === "write") {
    const area = $(".reply textarea");
    area.value = got.text + area.value;
    area.focus();
    area.setSelectionRange(area.value.length, area.value.length);
  } else if (got.do === "live") startLive(true);
  else { setTab("screen"); setTimeout(refresh, 400); }
}

function setupCommands() {
  const find = commandBox.querySelector(".find");
  $(".slash").addEventListener("click", openCommands);
  commandBox.querySelector(".close").addEventListener("click", () => commandBox.close());
  commandBox.querySelector(".sure .send").addEventListener("click", () => runCommand(picking.name, true));
  commandBox.querySelector(".sure .no").addEventListener("click", () => { commandBox.querySelector(".sure").hidden = true; find.focus(); });
  find.addEventListener("input", () => { picking.at = 0; commandBox.querySelector(".sure").hidden = true; paintCommands(); });
  find.addEventListener("keydown", (e) => {
    if (e.isComposing || e.keyCode === 229) return;
    if (e.key === "ArrowDown" || e.key === "ArrowUp") {
      e.preventDefault();
      picking.at += e.key === "ArrowDown" ? 1 : -1;
      paintCommands();
    } else if (e.key === "Enter") {
      e.preventDefault();
      const typed = find.value.trim().replace(/^\//, ""), top = picking.shown[picking.at];
      // 引数まで打ったものと、一覧にない名前は、打ったとおりに頼む
      const name = typed.includes(" ") || !top ? typed : top.name;
      if (name) runCommand(name);
    }
  });
  document.addEventListener("keydown", (e) => {
    if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey || e.isComposing || isStatus() || !current()) return;
    if (e.target.closest("textarea, input, select, dialog, [contenteditable]")) return;
    e.preventDefault();
    openCommands();
  });
}

// ---- 前に送った文と、決まった頼みごと ----

const reply = { key: null, sent: [], at: -1, draft: "" };  // at は、たどっている位置（0 がいちばん新しい。-1 はたどっていない）

async function loadReply(again) {
  const card = current();
  if (!card || (reply.key === view.key && !again)) return;
  const key = view.key;
  Object.assign(reply, { key, at: -1, draft: "" }, reply.key === key ? {} : { sent: [] });
  paintSent();
  try {
    const got = await api(`/api/reply?${q(card)}`);
    if (key !== view.key) return;
    reply.sent = got.sent;
    paintSent();
    $(".phrases").replaceChildren(...got.phrases.map(p => el("button", { type: "button", title: "決まった文を返事の欄に入れる（直してから送る）",
      onclick: () => putReply($(".reply textarea").value.trim() ? $(".reply textarea").value.trimEnd() + "\n" + p.text : p.text) }, p.name)));
  } catch (e) { reply.key = null; }  // 次に描くときに取り直す
}

function paintSent() {
  const box = $(".sent");
  box.hidden = !reply.sent.length;
  box.replaceChildren(el("option", { value: "" }, "前に送った文…"), ...reply.sent.map((t, i) => el("option", { value: i }, cut(t.replace(/\s+/g, " "), 50))));
}

function putReply(text) {
  const area = $(".reply textarea");
  area.value = text;
  area.focus();
  area.setSelectionRange(text.length, text.length);
}

function walkSent(step) {
  const area = $(".reply textarea"), to = reply.at + step;
  if (to < -1 || to >= reply.sent.length) return;
  if (reply.at === -1) reply.draft = area.value;
  reply.at = to;
  putReply(to === -1 ? reply.draft : reply.sent[to]);
}

// ---- 操作 ----

function setupDetail() {
  const area = $(".reply textarea");
  const send = async (text) => {
    if (!text.trim()) return;
    const key = view.key;
    if (await act("/api/send", { text }) && key === view.key) {
      const kept = text !== area.value;  // 送っている間に書き足した文
      if (!kept) area.value = "";
      loadReply(true);
      if (!kept) advance(key);
    }
  };
  // 欄が空のときの ↑ で、前に送った文をたどる。書き換えたら、ふつうの ↑ ↓ に戻る
  area.addEventListener("keydown", (e) => {
    if (e.isComposing || e.keyCode === 229 || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    const walking = reply.at >= 0 && area.value === reply.sent[reply.at];
    if (!walking) reply.at = -1;
    if (e.key === "ArrowUp" && (walking || !area.value) && reply.sent.length) { e.preventDefault(); walkSent(1); }
    else if (e.key === "ArrowDown" && walking) { e.preventDefault(); walkSent(-1); }
  });
  $(".sent").addEventListener("change", (e) => { if (e.target.value !== "") { putReply(reply.sent[+e.target.value]); e.target.value = ""; } });
  $(".same-place").addEventListener("click", () => current() && openNew(current().place));
  $(".reply .send").addEventListener("click", () => send(area.value));
  sendOnCmdEnter(area, () => send(area.value));
  $(".reply .esc").addEventListener("click", () => act("/api/key", { key: "esc" }));
  detail.querySelectorAll(".quick button").forEach(b => b.addEventListener("click", () => send(b.dataset.say)));
  // 「画面」を開いている間は、選ぶのに使うキーだけ、直接操作でなくても届ける（入力欄で打っているときと、⌘・Ctrl・Option・Shift つきは届けない）
  const KEYMAP = { ArrowUp: "up", ArrowDown: "down", Enter: "enter", Escape: "esc", Tab: "tab", " ": "space" };
  document.addEventListener("keydown", (e) => {
    if (view.tab !== "screen" || isStatus() || !current() || e.isComposing) return;
    if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    if (e.target.closest("textarea, input, select, dialog, [contenteditable]")) return;
    const key = KEYMAP[e.key] || (/^[1-9]$/.test(e.key) ? e.key : null);
    if (!key) return;
    e.preventDefault();
    pass(press(key));
  });
  setupLive();
  detail.querySelectorAll(".tabs button").forEach(b => b.addEventListener("click", () => setTab(b.dataset.tab)));
  $(".open-diff").addEventListener("click", () => current() && openDiff(current()));
  // 節（まとめ役・全体像・Claude）は見出しを押すと右に出し、▾ で畳む（畳んだかどうかはこのブラウザに覚えておく）
  document.querySelectorAll("#tree .sec").forEach(sec => {
    const root = sec.querySelector(".root"), fold = sec.querySelector(".fold");
    root.addEventListener("click", (e) => { if (!e.target.closest("button")) select(root.dataset.key); });
    const setFold = (folded) => {
      sec.classList.toggle("folded", folded);
      fold.textContent = folded ? "▸" : "▾";
      localStorage.setItem("fold:" + sec.id, folded ? "1" : "");
    };
    setFold(!!localStorage.getItem("fold:" + sec.id));
    fold.addEventListener("click", () => setFold(!sec.classList.contains("folded")));
  });
  document.querySelector("#sec-status .tidy").addEventListener("click", tidy);

  const start = $(".start");
  start.addEventListener("click", async () => {
    start.disabled = true;
    start.textContent = "起動しています…";
    showError("");
    try {
      const r = await api("/api/manager/start", {});
      if (r.state === "trust") { showError("フォルダの信頼確認が出ています。画面の下の ↓ で「Yes」を選んで Enter を押してください。"); setTab("screen"); }
    } catch (e) { showError(e); }
    start.disabled = false;
    start.textContent = "会話を始める";
    refresh();
  });

  const bar = $(".quitbar");
  $(".quit").addEventListener("click", () => {
    const card = current();
    if (!card) return;
    const manager = isManager();
    bar.querySelector(".text").textContent = manager
      ? "会話の相手（裏で動いている Claude Code）を終えます。/exit で閉じて、zellij のセッションを消します。次に話すときは「会話を始める」で起動し直します。"
      : `${card.session} を終えます。「作業ログを書かせてから」は、${card.place}/.zellij-send/worklog-日付.md に作業ログを書かせ、書き終えたら /exit で閉じて zellij のセッションを消します（zellij-send の Q と同じ）。「すぐ終える」はログを書かせずに閉じます。`;
    bar.querySelector(".log").hidden = manager;
    bar.dataset.key = view.key;
    bar.hidden = false;
  });
  bar.querySelector(".cancel").addEventListener("click", () => { bar.hidden = true; });
  const quit = async (log) => {
    const card = current();
    if (!card || bar.dataset.key !== view.key) { bar.hidden = true; return; }
    showError("");
    try {
      const r = await api("/api/quit", { s: card.session, log });
      bar.hidden = true;
      advance(bar.dataset.key);
      if (log && !r.log && r.skip) showError(`${card.session}：作業ログは書かせずに閉じます（${r.skip}）`);
      refresh();
    } catch (e) { showError(e); }
  };
  bar.querySelector(".log").addEventListener("click", () => quit(true));
  bar.querySelector(".now-quit").addEventListener("click", () => quit(false));
}

function notify(card) {
  if (!("Notification" in window) || Notification.permission !== "granted" || !document.hidden) return;
  new Notification(`${card.session}：${LABEL[card.state]}`, { body: card.title || card.summary || "", tag: card.session + card.pane });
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
  const area = el("textarea", { rows: 2, placeholder: "この行へのメモ（Shift+Enter で足す）" });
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

function openDiff(card) {
  const entry = { card };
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

async function openNew(cwd) {
    const form = newBox.querySelector("form");
    newBox.querySelector(".result").textContent = "";
    if (cwd) form.cwd.value = cwd;
    try {
      const { folders } = await api("/api/new");
      document.getElementById("folders").replaceChildren(...folders.map(f => el("option", { value: f })));
      const models = view.claude ? view.claude.choices.models : FALLBACK_MODELS;
      const efforts = view.claude ? view.claude.choices.efforts : FALLBACK_EFFORTS;
      form.model.replaceChildren(el("option", { value: "" }, `Claude の設定どおり（${(view.claude && view.claude.model) || "既定"}）`),
                                 ...models.map(x => el("option", { value: x }, x)));
      form.effort.replaceChildren(el("option", { value: "" }, `Claude の設定どおり（${(view.claude && view.claude.effort) || "既定"}）`),
                                  ...efforts.map(x => el("option", { value: x }, x)));
    } catch (e) { newBox.querySelector(".result").textContent = e.message; }
    newBox.showModal();
    (cwd ? form.message : form.cwd).focus();
}

function setupNew() {
  const form = newBox.querySelector("form");
  document.getElementById("open-new").addEventListener("click", () => openNew());
  newBox.querySelector(".close").addEventListener("click", () => newBox.close());
  form.addEventListener("submit", async (e) => {
    e.preventDefault();
    const result = newBox.querySelector(".result"), button = form.querySelector(".send");
    button.disabled = true;
    result.textContent = "起動しています（20秒ほど）…";
    try {
      const r = await api("/api/new", { cwd: form.cwd.value, name: form.name.value.trim(),
                                        remote: form.remote.checked, message: form.message.value,
                                        model: form.model.value, effort: form.effort.value });
      const said = { ready: r.sent ? "起動して、最初の文を送りました" : "起動しました",
                     trust: "起動しました。フォルダの信頼確認が出ているので、右の画面のキー（↓ と Enter）で答えてください",
                     timeout: "起動しましたが、入力を待つ画面になったか確かめられませんでした。右の画面を見てください" }[r.state];
      result.textContent = `${r.session}：${said}`;
      form.message.value = form.name.value = "";
      await refresh();
      select(r.session + " " + r.pane, r.state === "ready" ? null : "screen");
      if (r.state === "ready") setTimeout(() => newBox.close(), 1200);
    } catch (e) { result.textContent = e.message; }
    button.disabled = false;
  });
}

// ---- 取り直し ----

async function refresh() {
  try {
    const [data, m] = await Promise.all([api("/api/sessions"), api("/api/manager")]);
    offset = Date.now() / 1000 - data.now;
    view.quits = data.quits || {};
    view.loaded = true;
    view.manager = { running: m.running, card: m.card || null, turns: m.turns || [], error: m.error || "",
                     prefs: m.prefs || { model: "", effort: "" }, modelNow: m.model_now || "" };
    const list = data.cards.slice().sort((a, b) => (ORDER[a.state] ?? 5) - (ORDER[b.state] ?? 5) || a.session.localeCompare(b.session) || a.pane.localeCompare(b.pane));
    const before = view.cards;
    view.cards = new Map(list.map(c => [c.session + " " + c.pane, c]));
    for (const [key, card] of view.cards) {
      const old = before.get(key);
      if (old && old.state !== card.state && ["asking", "permission", "done"].includes(card.state)) notify(card);
    }
    renderTree(list);
    renderStatusBox();
    paintDetail();
    loadScreen();
    leaveAnswered();
    paintPending();
    document.getElementById("status").textContent = "";
  } catch (e) {
    document.getElementById("status").textContent = "サーバーにつながりません：" + e.message;
  }
}

const notifyButton = document.getElementById("notify");
if ("Notification" in window && Notification.permission === "default") {
  notifyButton.hidden = false;
  notifyButton.addEventListener("click", () => Notification.requestPermission().then(() => { notifyButton.hidden = true; }));
}
// アドレスの # 以降だけを変えたとき（ブックマークや戻る）も、選んでいるものを合わせる
window.addEventListener("hashchange", () => select(location.hash.slice(1) ? decodeURIComponent(location.hash.slice(1)) : "manager"));
setupDetail();
setupDiff();
setupNew();
setupCommands();
setupPending();
select(view.key);
refresh();
refreshStatus();
refreshClaude();
setInterval(refresh, 2000);
setInterval(refreshStatus, 10000);
setInterval(refreshClaude, 60000);
