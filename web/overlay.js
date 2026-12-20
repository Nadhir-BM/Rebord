/* Rebord overlay logic.
   The native shell sends the mouse position (R.pointer) about 90 times a second, and lets clicks
   reach this page only inside the rectangles we report (post rects). Everything else falls through
   to the apps below. */
(() => {
"use strict";
const $ = id => document.getElementById(id);
const post = m => { try { window.webkit.messageHandlers.app.postMessage(m); } catch (e) { /* browser preview */ } };
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
const esc = s => String(s).replace(/[&<>"]/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

const PALETTE = ["#F0B43C", "#4CC77A", "#4A9BF0", "#F07A55", "#A57FF0", "#9A9CA2"];
const SIZES = [[13, 400], [14, 400], [17, 460], [20, 520]];
const SIZE_NAMES = () => [t("Small"), t("Default"), t("Large"), t("Extra large")];
const FONTS = [["System", '-apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif'],
               ["Serif", '"New York","Iowan Old Style",Georgia,serif'],
               ["Mono", 'ui-monospace,"SF Mono",Menlo,monospace']];
const L = 38, GAP = 12;
const DEFAULT_SETTINGS = {
  // last-resort copy of Resources/DefaultSettings.json (the app hands the real one to R.boot)
  side: "right", pos: 100, open: "click", hideNames: true, size: 1, font: 0, theme: "dark", sync: { on: true, exclude: [] }, syncInterval: 30, menuBar: true,
  myLaunchWidgets: true, hideFromCapture: false, screen: 0, voiceLang: "", lang: "system",
  shortcuts: { open: { key: 45, mods: 6144, label: "⌃⌥N" }, hide: { key: 4, mods: 6144, label: "⌃⌥H" }, voice: { key: 49, mods: 6144, label: "⌃⌥Space" } }
};
const uid = () => Math.random().toString(36).slice(2, 10) + Date.now().toString(36).slice(-4);
const newSticky = (name, c) => ({ id: uid(), name, c, html: "", pinned: false, created: Date.now(), updated: Date.now(), dues: [] });

let S = null;                 // the saved state
let I = { top: 0, bottom: 0, left: 0, right: 0 }; // screen insets (menu bar, Dock)
let cur = -1, mode = "hover"; // open note index, how it was opened
let peeking = false, peekRow = -1, peekTimer = null, closeTimer = null;
let keyed = false, hiddenAll = false;
let P = { x: -1, y: -1, b: 0 };
let G = null;                 // last computed geometry
let drag = null;              // dragging the tabs
let lineDrag = null;          // dragging a line inside a note
let dict = { live: false, span: null };
let pop = null;               // open popover id
let lastRects = "";
let lastTyped = 0;
let tourMode = false;

const desk = $("desk"), pills = $("pills"), peek = $("peek"), card = $("card"), body = $("body");
document.execCommand("defaultParagraphSeparator", false, "div");

/* ───────────────────────── state ───────────────────────── */
let DEFAULTS = DEFAULT_SETTINGS;
const clone = o => JSON.parse(JSON.stringify(o));
function boot(state, defaults) {
  if (defaults && typeof defaults === "object") DEFAULTS = defaults;
  S = state && state.stickies ? state : null;
  if (!S) {
    S = { v: 1, settings: {}, stickies: [newSticky(t("Quick"), "#F0B43C"), newSticky(t("To do"), "#4A9BF0"), newSticky(t("Ideas"), "#4CC77A")], archived: [], last: null };
  }
  // saved settings always win; defaults only fill what isn't saved yet (a new install, a new setting)
  const saved = S.settings || {};
  S.settings = Object.assign(clone(DEFAULTS), saved);
  S.settings.shortcuts = Object.assign(clone(DEFAULTS.shortcuts || DEFAULT_SETTINGS.shortcuts), saved.shortcuts || {});
  S.archived = S.archived || [];
  if (!S.v || S.v < 2) {            // v2: "To-dos" is now "To do" (settings are never changed by an update)
    S.stickies.concat(S.archived).forEach(n => { if (n.name === "To-dos") n.name = "To do"; });
    S.v = 2;
  }
  applyLook();
  layout();
  pills.classList.add("hello");
  setTimeout(() => pills.classList.remove("hello"), 1400);
  saveNow();
}
let saveT = null;
function save() { clearTimeout(saveT); saveT = setTimeout(saveNow, 250); }
function saveNow() { clearTimeout(saveT); mlPush(); wgPush(); post({ type: "save", state: JSON.stringify(S) }); schedulePush(); }

const curS = () => S.stickies[cur];
function isDue(s) { const now = Date.now(); return (s.dues || []).some(t => t <= now); }

/* ───────────────────────── geometry ───────────────────────── */
function geom() {
  const W = innerWidth, H = innerHeight, side = S.settings.side;
  const vertical = side === "right" || side === "left";
  const n = S.stickies.length;
  const Gn = n * L + Math.max(0, n - 1) * GAP;
  const Gall = Gn + GAP + L;                       // with the + tab
  const a0 = vertical ? I.top : I.left, a1 = vertical ? H - I.bottom : W - I.right;
  const pad = 10;
  const lo = a0 + pad + Gn / 2, hi = a1 - pad - (Gall - Gn / 2);
  const center = hi > lo ? lo + (hi - lo) * S.settings.pos / 100 : (a0 + a1) / 2;
  const start = center - Gn / 2;
  const edge = { right: I.right, left: I.left, top: I.top, bottom: I.bottom }[side];
  return { W, H, side, vertical, n, Gn, a0, a1, center, start, end: start + Gn, plusEnd: start + Gall, edge };
}
function dist(x, y) { // distance from the screen edge the tabs live on, and position along it
  const g = G;
  switch (g.side) {
    case "right": return [g.W - g.edge - x, y];
    case "left": return [x - g.edge, y];
    case "top": return [y - g.edge, x];
    default: return [g.H - g.edge - y, x];
  }
}
function tabAt(a) { // index of the tab at position a along the side; n = the + tab; -1 none
  const g = G, k = Math.floor((a - g.start + GAP / 2) / (L + GAP));
  if (a < g.start - 8 || a > g.plusEnd + 8) return -1;
  return clamp(k, 0, g.n);
}

function layout() {
  if (!S) return;
  G = geom();
  const g = G, st = S.settings;
  desk.dataset.side = g.side;
  desk.classList.toggle("hidenames", !!st.hideNames);
  // tabs
  pills.style.cssText = "";
  if (g.vertical) { pills.style.top = g.start + "px"; pills.style[g.side] = g.edge + "px"; }
  else { pills.style.left = g.start + "px"; pills.style[g.side] = g.edge + "px"; }
  drawPills();
  drawPeek();
  placeCard();
  reportRects();
}

let pillIds = [];
function drawPills() {
  let plus = pills.querySelector(".plus");
  if (!plus) {
    plus = document.createElement("div");
    plus.className = "pill plus";
    plus.innerHTML = '<svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round"><path d="M6 1.5v9M1.5 6h9"/></svg>';
    pills.appendChild(plus);
  }
  const els = [...pills.querySelectorAll(".pill:not(.plus)")];
  const ids = S.stickies.map(s => s.id);
  // add or remove tabs, keeping the ones that stay (so they animate instead of jumping)
  while (els.length > ids.length) els.pop().remove();
  while (els.length < ids.length) { const b = document.createElement("div"); pills.insertBefore(b, plus); els.push(b); }
  S.stickies.forEach((s, i) => {
    const b = els[i];
    const fresh = pillIds.length && !pillIds.includes(s.id);
    const hov = b.classList.contains("hov") ? " hov" : "";
    b.className = "pill" + (i === cur ? " on" : "") + (isDue(s) && i !== cur ? " due" : "") + hov + (fresh ? " born" : "");
    b.style.background = s.c; b.style.setProperty("--c", s.c);
    b.dataset.i = i;
    if (fresh) b.addEventListener("animationend", () => b.classList.remove("born"), { once: true });
  });
  plus.dataset.i = S.stickies.length;
  pillIds = ids;
}
let hovPill = -1, leanNow = -1;
function setPillHover(i) {
  if (i === hovPill) return;
  hovPill = i;
  pills.querySelectorAll(".pill").forEach((p, k) => p.classList.toggle("hov", k === i));
}

const measure = document.createElement("canvas").getContext("2d");
function drawPeek() {
  const g = G;
  measure.font = "600 13px -apple-system, BlinkMacSystemFont, system-ui, sans-serif";
  const names = S.stickies.map(s => s.name || t("Untitled"));
  const longest = Math.max(measure.measureText(t("New sticky")).width, ...names.map(t => measure.measureText(t).width));
  const lw = Math.ceil(clamp(longest + 43, 100, 200));
  peek.style.setProperty("--lw", lw + "px");
  peek.innerHTML = "";
  const rows = S.stickies.map((s, i) => ({ name: names[i], c: s.c, i }));
  rows.push({ name: t("New sticky"), c: "#E4E4E6", i: S.stickies.length, isNew: true });
  rows.forEach(r => {
    const row = document.createElement("div"); row.className = "pk" + (r.isNew ? " new" : "");
    const b = document.createElement("button");
    b.style.setProperty("--c", r.c); b.dataset.i = r.i;
    if (r.i === peekRow) b.className = "hov";
    b.innerHTML = (r.isNew ? '<svg viewBox="0 0 12 12" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round"><path d="M6 1.5v9M1.5 6h9"/></svg>' : "<i></i>") + "<span></span>";
    b.querySelector("span").textContent = r.name;
    row.style.setProperty("--k", r.i);
    row.appendChild(b); peek.appendChild(row);
  });
  peek.style.cssText = "--lw:" + lw + "px";
  if (g.vertical) {
    peek.style.top = g.start + "px"; peek.style[g.side] = g.edge + "px";
  } else {
    const w = lw + 22;
    peek.style.width = w + "px";
    peek.style.left = clamp(g.center - w / 2, I.left + 8, g.W - I.right - 8 - w) + "px";
    peek.style[g.side] = (g.edge + 18) + "px";
  }
}

function cardSize() {
  const g = G, [fs, w] = SIZES[S.settings.size] || SIZES[1];
  const avail = g.H - I.top - I.bottom - (g.vertical ? 24 : 60);
  return { fs, w, h: Math.min(620, avail) };
}
function cardBox() { // where the open note sits, in window coordinates
  const g = G, { w, h } = cardSize();
  let x, y;
  if (g.vertical) {
    y = clamp(g.center + L / 2 - h / 2 - 60, I.top + 12, g.H - I.bottom - 12 - h);
    x = g.side === "right" ? g.W - g.edge - 12 - w : g.edge + 12;
  } else {
    x = clamp(g.center - w / 2, I.left + 12, g.W - I.right - 12 - w);
    y = g.side === "top" ? g.edge + 22 : g.H - g.edge - 22 - h;
  }
  return { x, y, w, h };
}
function placeCard() {
  const g = G, b = cardBox(), { fs } = cardSize();
  card.style.left = b.x + "px"; card.style.top = b.y + "px";
  card.style.width = b.w + "px"; card.style.height = b.h + "px";
  card.style.setProperty("--fs", fs + "px");
  card.style.setProperty("--off", { right: "translateX(calc(100% + 24px))", left: "translateX(calc(-100% - 24px))",
    top: "translateY(calc(-100% - 30px))", bottom: "translateY(calc(100% + 30px))" }[g.side]);
}

/* rectangles where this page takes the mouse; everywhere else clicks go to the apps below */
function reportRects(force) {
  if (!S) return;
  const rects = [];
  if (!hiddenAll) {
    const g = G;
    const strip = (a, len, thick) => {
      if (g.side === "right") rects.push([g.W - g.edge - thick, a, thick + g.edge, len]);
      else if (g.side === "left") rects.push([0, a, g.edge + thick, len]);
      else if (g.side === "top") rects.push([a, 0, len, g.edge + thick]);
      else rects.push([a, g.H - g.edge - thick, len, g.edge + thick]);
    };
    strip(g.start - 4, g.Gn + 8 + (cur >= 0 ? GAP + L : 0), 14);
    if (peeking) [...peek.querySelectorAll("button")].forEach(b => {
      const r = b.getBoundingClientRect(); rects.push([r.left - 8, r.top - 6, r.width + 16, r.height + 12]);
    });
    if (cur >= 0) { const c = cardBox(); rects.push([c.x - 2, c.y - 2, c.w + 4, c.h + 4]); }
  }
  const capture = !!drag || !!lineDrag;
  const sig = JSON.stringify(rects) + capture;
  if (sig === lastRects && !force) return;
  lastRects = sig;
  post({ type: "rects", rects: rects.map(r => r.map(Math.round)), capture });
}

/* ───────────────────────── pointer ───────────────────────── */
function onPointer(x, y, b) {
  const prevB = P.b;
  P = { x, y, b };
  if (!S || !G || hiddenAll || tourMode) return;
  if (drag) { dragMove(x, y, b, prevB); return; }
  if (lineDrag) return;
  const [d, a] = dist(x, y);
  const onStrip = d <= 12 && d >= -G.edge - 2 && a >= G.start - 8 && a <= (cur >= 0 ? G.plusEnd : G.end) + 8;
  const inBand = a > G.start - 120 && a < G.plusEnd + 120;
  desk.classList.toggle("near", d < 70 && inBand);
  const lean = cur < 0 && inBand ? Math.round(clamp(1 - d / 90, 0, 1) * 20) / 20 : 0;
  if (lean !== leanNow) { leanNow = lean; pills.style.setProperty("--lean", lean); }
  const tab = onStrip ? tabAt(a) : -1;
  setPillHover(tab);
  const openMode = S.settings.open;

  if (cur < 0) {
    if (openMode === "shortcut") return;
    if (!peeking) {
      if (onStrip && tab >= 0 && tab < G.n && b === 0) startPeek(tab);
      return;
    }
    const r = onStrip ? (tab < G.n ? tab : -1) : peekRowAt(x, y);
    if (r === -2) { endPeek(); return; }
    hoverRow(r, !onStrip && r >= 0);
    return;
  }

  // a note is open
  const c = cardBox();
  const inCard = x >= c.x && x <= c.x + c.w && y >= c.y && y <= c.y + c.h;
  if (onStrip && tab >= 0 && tab < G.n && tab !== cur && b === 0 && openMode === "hover" && mode === "hover") { open(tab, "hover"); return; }
  pills.querySelector(".plus")?.classList.toggle("hov", onStrip && tab === G.n);
  const keep = inCard || (x >= c.x - 22 && x <= c.x + c.w + 22 && y >= c.y - 22 && y <= c.y + c.h + 22) || onStrip
    || pop || b !== 0 || dict.live || curS().pinned || mode === "sticky" || document.activeElement === nameEl;
  if (keep) cancelClose(); else scheduleClose();
  if (inCard && !keyed) takeKeyboard(document.activeElement !== body && document.activeElement !== $("cName"));
}

function peekRowAt(x, y) {
  const btns = [...peek.querySelectorAll("button")];
  if (!btns.length) return -2;
  let u = null;
  btns.forEach(b => { const r = b.getBoundingClientRect(); u = u ? { l: Math.min(u.l, r.left), t: Math.min(u.t, r.top), r: Math.max(u.r, r.right), b: Math.max(u.b, r.bottom) } : { l: r.left, t: r.top, r: r.right, b: r.bottom }; });
  const reach = 14;
  if (x < u.l - reach || x > u.r + reach || y < u.t - reach || y > u.b + reach) {
    // between the names and the tabs (top/bottom sides) keep the names out
    const [d, a] = dist(x, y);
    if (!G.vertical && d < 26 && a >= G.start - 8 && a <= G.end + 8) return -1;
    return -2;
  }
  const half = G.vertical ? GAP / 2 : 4;
  return btns.findIndex(b => { const r = b.getBoundingClientRect(); return y >= r.top - half && y <= r.bottom + half && x >= r.left - reach && x <= r.right + reach; });
}

function startPeek(i) {
  peeking = true; desk.classList.add("peeking");
  hoverRow(i, false);
  reportRects();
}
function endPeek() {
  clearTimeout(peekTimer); peekTimer = null;
  if (!peeking) return;
  peeking = false; peekRow = -1;
  desk.classList.remove("peeking");
  peek.querySelectorAll("button").forEach(b => b.classList.remove("hov"));
  reportRects();
}
function hoverRow(r, onName) {
  if (r !== peekRow) {
    clearTimeout(peekTimer); peekTimer = null;
    peekRow = r;
    peek.querySelectorAll("button").forEach((b, k) => b.classList.toggle("hov", k === r));
  }
  if (onName && r >= 0 && S.settings.open === "hover" && !peekTimer) {
    peekTimer = setTimeout(() => {
      peekTimer = null;
      if (!peeking || peekRow !== r) return;
      if (r === S.stickies.length) addSticky(); else open(r, "hover");
    }, 150);
  }
  if (!onName) { clearTimeout(peekTimer); peekTimer = null; }
}

function scheduleClose() {
  if (closeTimer) return;
  closeTimer = setTimeout(() => { closeTimer = null; closeCard(); }, 320);
}
function cancelClose() { clearTimeout(closeTimer); closeTimer = null; }

function takeKeyboard(focusBody) {
  if (!keyed) { keyed = true; post({ type: "focus", on: true }); }
  if (focusBody) { body.focus(); caretToEnd(); }
}

/* ───────────────────────── open / close ───────────────────────── */
function open(i, how = "hover", focus = false) {
  if (i < 0 || i >= S.stickies.length) return;
  endPeek(); cancelClose();
  if (cur >= 0 && cur !== i) flushBody();
  const switching = cur >= 0;
  cur = i; mode = how;
  S.last = curS().id;
  closePop();
  $("cColors").hidden = true;
  renderCard();
  desk.classList.add("open");
  card.classList.remove("closed"); card.setAttribute("aria-hidden", "false");
  card.classList.remove("enter", "swap", "stow", "trash");
  void card.offsetWidth; // restart the animations
  lines().forEach((l, k) => l.style.setProperty("--i", Math.min(k, 12)));
  card.classList.add(switching ? "swap" : "enter");
  clearTimeout(open._t);
  open._t = setTimeout(() => {
    card.classList.remove("enter", "swap");
    lines().forEach(l => { l.style.removeProperty("--i"); if (!l.getAttribute("style")) l.removeAttribute("style"); });
  }, 800);
  layout();
  fitFoot();
  if (focus) takeKeyboard(true);
}
function closeCard() {
  if (cur < 0) return;
  if (dict.live) stopDictation();
  flushBody();
  cancelClose(); closePop();
  $("fmt").hidden = true;
  cur = -1; mode = "hover";
  card.classList.add("closed"); card.classList.remove("due");
  card.setAttribute("aria-hidden", "true");
  desk.classList.remove("open");
  document.activeElement && document.activeElement.blur && document.activeElement.blur();
  getSelection().removeAllRanges();
  if (keyed) { keyed = false; post({ type: "focus", on: false }); }
  layout();
}
function addSticky() {
  const used = new Set(S.stickies.map(s => s.c));
  const c = PALETTE.slice(0, 5).find(p => !used.has(p)) || PALETTE[S.stickies.length % 5];
  S.stickies.push(newSticky(t("New sticky"), c));
  save();
  open(S.stickies.length - 1, mode === "sticky" ? "sticky" : "hover");
  takeKeyboard(false);
  const n = $("cName"); n.focus();
  const r = document.createRange(); r.selectNodeContents(n);
  const sel = getSelection(); sel.removeAllRanges(); sel.addRange(r);
}

function applyLook() {
  drawSyncButton();
  const st = S.settings;
  card.classList.toggle("light", st.theme === "light");
  card.style.setProperty("--font", (FONTS[st.font] || FONTS[0])[1]);
}

/* ───────────────────────── the note ───────────────────────── */
function renderCard() {
  const s = curS();
  card.style.setProperty("--c", s.c);
  $("cName").textContent = s.name;
  const ro = !!s.ro;
  card.classList.toggle("ro", ro);
  body.contentEditable = ro ? "false" : "true";
  $("cName").contentEditable = ro ? "false" : "true";
  $("bDelete").querySelector("span").textContent = ro ? t("Remove from the side") : t("Delete");
  $("bPin").classList.toggle("on", !!s.pinned);
  $("bPin").title = s.pinned ? t("Unpin") : t("Pin it open");
  body.innerHTML = s.html || "<div><br></div>";
  normalize();
  refreshTasks(true);
  updateChrome();
  $("cScroll").scrollTop = 0;
  resetDelete();
}
function flushBody() {
  if (cur < 0) return;
  const s = curS();
  linkify();
  const html = cleanHTML();
  if (html !== s.html) { s.html = html; s.updated = Date.now(); }
  s.dues = [...body.querySelectorAll("div.t[data-at]:not([data-done])")].map(l => +l.dataset.at);
  save();
}
function cleanHTML() {
  const c = body.cloneNode(true);
  c.querySelectorAll(".dict").forEach(sp => sp.replaceWith(document.createTextNode(sp.textContent)));
  c.querySelectorAll("div[data-due]").forEach(d => d.removeAttribute("data-due"));
  c.querySelectorAll(".img.sel").forEach(d => d.classList.remove("sel"));
  c.querySelectorAll("[data-anim],[data-lifted]").forEach(d => { d.removeAttribute("data-anim"); d.removeAttribute("data-lifted"); });
  c.querySelectorAll("div[style]").forEach(d => { d.style.removeProperty("--i"); d.style.removeProperty("height"); d.style.removeProperty("opacity"); if (!d.getAttribute("style")) d.removeAttribute("style"); });
  const h = c.innerHTML;
  return h === "<div><br></div>" ? "" : h;
}
let bodyT = null;
function bodyChanged() {
  clearTimeout(bodyT);
  bodyT = setTimeout(() => { refreshTasks(); flushBody(); drawPillsKeep(); }, 300);
  updateChrome();
}
function drawPillsKeep() { drawPills(); }
function updateChrome() {
  const empty = body.textContent.trim() === "" && body.children.length <= 1 && !body.querySelector("div.t,div.b,img");
  $("ph").classList.toggle("off", !empty);
  $("bClear").hidden = !body.querySelector("div.t[data-done]");
  updateMeta();
  fitFoot();
}
// "3 tasks · 1 done" under the name
function updateMeta() {
  const all = body.querySelectorAll("div.t").length, done = body.querySelectorAll("div.t[data-done]").length;
  const parts = [];
  if (all) parts.push(all === 1 ? t("1 task") : t("%@ tasks", all));
  if (done) parts.push(done === 1 ? t("1 done") : t("%@ done", done));
  const m = $("cMeta"), txt = parts.join(" · ");
  if (m.textContent !== txt) m.textContent = txt;
}
// the buttons under the note must never run under the sync and mic buttons
function fitFoot() {
  const f = card.querySelector(".c-foot");
  f.classList.remove("tight");
  if (f.scrollWidth > f.clientWidth + 1) f.classList.add("tight");
  ["bArchive", "bDelete", "bClear"].forEach(id => { const b = $(id); b.title = b.querySelector("span").textContent; });
}

const lines = () => [...body.children];
function lineOf(node) {
  while (node && node.parentNode !== body) { if (node === body) return null; node = node.parentNode; }
  return node && node.parentNode === body ? node : null;
}
function caretLine() { const s = getSelection(); return s.rangeCount ? lineOf(s.anchorNode) : null; }
function setCaret(node, atEnd) {
  const r = document.createRange(); r.selectNodeContents(node); r.collapse(!atEnd);
  const s = getSelection(); s.removeAllRanges(); s.addRange(r);
}
function caretToEnd() { const last = body.lastElementChild; if (last) setCaret(last, true); }
function atLineStart(line) {
  const s = getSelection(); if (!s.rangeCount) return false;
  const r = s.getRangeAt(0); if (!r.collapsed) return false;
  const pre = document.createRange(); pre.selectNodeContents(line); pre.setEnd(r.startContainer, r.startOffset);
  return pre.toString().length === 0;
}
function normalize() {
  const sel = getSelection();
  let keepNode = null, keepOff = 0;
  if (sel.rangeCount) { keepNode = sel.anchorNode; keepOff = sel.anchorOffset; }
  [...body.childNodes].forEach(n => {
    if (n.nodeType === 1 && n.tagName === "DIV") return;
    if (n.nodeType === 3 && n.textContent === "") { n.remove(); return; }
    if (n.nodeType === 1 && n.tagName === "BR" && body.childNodes.length > 1) { const d = document.createElement("div"); d.innerHTML = "<br>"; n.replaceWith(d); return; }
    const d = document.createElement("div"); body.insertBefore(d, n); d.appendChild(n);
    // gather following inline siblings into the same line
    while (d.nextSibling && !(d.nextSibling.nodeType === 1 && d.nextSibling.tagName === "DIV")) d.appendChild(d.nextSibling);
  });
  if (!body.firstChild) body.innerHTML = "<div><br></div>";
  if (keepNode && body.contains(keepNode)) {
    try { const r = document.createRange(); r.setStart(keepNode, Math.min(keepOff, keepNode.nodeType === 3 ? keepNode.length : keepNode.childNodes.length)); r.collapse(true); sel.removeAllRanges(); sel.addRange(r); } catch (e) {}
  }
}
function makeLine(cls) {
  const d = document.createElement("div"); if (cls) d.className = cls; d.innerHTML = "<br>"; d.dataset.anim = "born"; return d;
}
body.addEventListener("animationend", e => {
  const l = e.target;
  if (l.parentNode === body && l.dataset.anim && l.dataset.anim !== "gone") delete l.dataset.anim;
});
function setLineType(line, cls) {
  line.className = cls || "";
  if (cls !== "t") { delete line.dataset.done; delete line.dataset.at; delete line.dataset.ph; delete line.dataset.due; }
  if (!line.className) line.removeAttribute("class");
}
function splitLine(line) {
  const sel = getSelection(), r = sel.getRangeAt(0);
  r.deleteContents();
  const tail = document.createRange();
  tail.setStart(r.startContainer, r.startOffset); tail.setEnd(line, line.childNodes.length);
  const frag = tail.extractContents();
  const nl = document.createElement("div");
  if (line.className) nl.className = line.className;
  if (line.style.textAlign) nl.style.textAlign = line.style.textAlign;
  nl.appendChild(frag);
  if (!nl.textContent) nl.innerHTML = "<br>";
  nl.dataset.anim = "born";
  if (!line.textContent && !line.querySelector("br")) line.innerHTML = "<br>";
  line.after(nl);
  setCaret(nl, false);
  return nl;
}

body.addEventListener("keydown", e => {
  if (e.isComposing) return;
  const line = caretLine();
  if (e.key === "Enter" && !e.shiftKey && line) {
    const typed = line.classList.contains("t") || line.classList.contains("b");
    if (typed) {
      e.preventDefault();
      if (!line.textContent.trim()) { setLineType(line, ""); line.innerHTML = "<br>"; setCaret(line, false); }
      else splitLine(line);
      bodyChanged();
    }
    return;
  }
  if (e.key === "Backspace" && line && (line.classList.contains("t") || line.classList.contains("b")) && atLineStart(line)) {
    e.preventDefault(); setLineType(line, ""); bodyChanged(); return;
  }
  if (e.key === "Tab") { e.preventDefault(); return; }
});
body.addEventListener("input", e => {
  lastTyped = Date.now();
  normalize();
  if (e.inputType && e.inputType.startsWith("insert")) {
    const line = caretLine();
    if (line && !line.classList.contains("t") && !line.classList.contains("b")) {
      const m = /^(\[\s?\]|\[x\]|[-*•])[ \u00a0]/i.exec(line.textContent);
      if (m) {
        const cls = m[1].startsWith("[") ? "t" : "b";
        const w = document.createTreeWalker(line, NodeFilter.SHOW_TEXT);
        let left = m[0].length;
        while (left > 0 && w.nextNode()) {
          const n = w.currentNode, k = Math.min(left, n.length);
          const r = document.createRange(); r.setStart(n, 0); r.setEnd(n, k); r.deleteContents(); left -= k;
        }
        setLineType(line, cls);
        if (/x/i.test(m[1])) line.dataset.done = "1";
        if (!line.textContent) { line.innerHTML = "<br>"; setCaret(line, false); }
      }
    }
  }
  bodyChanged();
});
body.addEventListener("paste", e => {
  e.preventDefault();
  const t = (e.clipboardData && e.clipboardData.getData("text/plain")) || "";
  const types = [...((e.clipboardData && e.clipboardData.types) || [])];
  if (types.some(x => x === "Files" || x.startsWith("image/")) || !t) {
    keepRange();
    imgAPI({ action: "paste" }).then(list => {
      if (list && list.length) { restoreRange(); insertImages(list); }
      else if (t) { restoreRange(); document.execCommand("insertText", false, t); normalize(); bodyChanged(); }
    });
    return;
  }
  const trimmed = t.trim();
  if (looksLikeLink(trimmed)) {
    document.execCommand("insertHTML", false, '<a href="' + esc(trimmed) + '">' + esc(trimmed.replace(/^https?:\/\//, "")) + "</a>&nbsp;");
  } else {
    document.execCommand("insertText", false, t);
  }
  normalize(); bodyChanged();
});
const looksLikeLink = t => /^(https?:\/\/)?(www\.)?[\w-]+(\.[\w-]+)+(:\d+)?(\/\S*)?$/i.test(t) && !/\s/.test(t) && /[a-z]/i.test(t.split(".").pop());
const URL_RE = /\b((?:https?:\/\/|www\.)[^\s<]+[^\s<.,;:!?)\]'"])/gi;
function linkify() {
  const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
  const todo = [];
  while (walker.nextNode()) { const n = walker.currentNode; if (!n.parentNode.closest("a") && URL_RE.test(n.textContent)) todo.push(n); URL_RE.lastIndex = 0; }
  todo.forEach(n => {
    const frag = document.createDocumentFragment(); let last = 0; const s = n.textContent;
    s.replace(URL_RE, (m, _g, idx) => {
      frag.append(s.slice(last, idx));
      const a = document.createElement("a"); a.href = m; a.textContent = m.replace(/^https?:\/\//, ""); frag.append(a);
      last = idx + m.length; return m;
    });
    frag.append(s.slice(last)); n.replaceWith(frag);
  });
}

// ticking a box, opening a link
body.addEventListener("mousedown", e => {
  if (cur >= 0 && curS().ro) {               // a mirrored note: links open, nothing else changes
    const a = e.target.closest && e.target.closest("a");
    if (a) { e.preventDefault(); post({ type: "openURL", url: a.getAttribute("href") }); }
    return;
  }
  const line = lineOf(e.target);
  if (line && line.classList.contains("t")) {
    const r = line.getBoundingClientRect();
    if (e.clientX - r.left < (cardSize().fs + 5) && e.clientY - r.top < cardSize().fs * 1.5 + 8) {
      e.preventDefault();
      if (line.dataset.done) delete line.dataset.done; else line.dataset.done = "1";
      delete line.dataset.anim; void line.offsetWidth; line.dataset.anim = "tick";
      refreshTasks(); bodyChanged(); flushBody(); drawPills();
      return;
    }
  }
  const a = e.target.closest && e.target.closest("a");
  if (a && !e.altKey) { e.preventDefault(); post({ type: "openURL", url: a.getAttribute("href") }); }
});
card.addEventListener("mousedown", () => { if (!keyed) { keyed = true; post({ type: "focus", on: true }); } }, true);

/* ───────────────────────── tasks with a time ───────────────────────── */
const DAY_EN = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"];
const DAY_FR = ["dimanche", "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi"];
const DAY_RE = new RegExp("\\b(today|tonight|tomorrow|tmrw|aujourd'hui|ce soir|demain|apr[eè]s-demain|(?:next\\s+|on\\s+)?(?:" + DAY_EN.join("|") + ")|" + DAY_FR.join("|") + "|(?:on\\s+|le\\s+)?\\d{1,2}\\/\\d{1,2})\\b", "i");
const TIME_RES = [
  /(?:(?:^|\s)(?:at|à|@)\s*)?\b(\d{1,2})(?:[:.h](\d{2}))?\s*(am|pm|a\.m\.|p\.m\.)(?![a-z])/i,
  /(?:(?:^|\s)(?:at|à|@)\s*)?\b(\d{1,2})(?::(\d{2})|h(\d{2})?)(?![\d:])/i,
  /(?:^|\s)(?:at|à|@)\s*(\d{1,2})\b(?![:\d%€$£.,])/i,
  /\b(noon|midday|midi|midnight|minuit)\b/i
];
const IN_RE = /\b(?:in|dans)\s+(\d+|an?|une?)\s*(minutes?|mins?|min|m|hours?|hrs?|hr|h|heures?)\b/i;

function parseWhen(text, now = new Date()) {
  const inM = IN_RE.exec(text);
  if (inM) {
    const n = /^\d+$/.test(inM[1]) ? +inM[1] : 1;
    const mins = /^(m|min)/i.test(inM[2]) ? n : n * 60;
    return { at: now.getTime() + mins * 60000, s: inM.index, e: inM.index + inM[0].length };
  }
  const dm = DAY_RE.exec(text);
  let tm = null, h = null, mi = 0;
  for (const re of TIME_RES) {
    const m = re.exec(text);
    if (!m) continue;
    tm = m;
    if (/noon|midday|midi/i.test(m[0])) { h = 12; }
    else if (/midnight|minuit/i.test(m[0])) { h = 0; }
    else {
      h = +m[1];
      if (re === TIME_RES[0]) {
        mi = +(m[2] || 0);
        const ampm = m[3].toLowerCase()[0];
        if (ampm === "p" && h < 12) h += 12;
        if (ampm === "a" && h === 12) h = 0;
      } else mi = +(m[2] || m[3] || 0);
    }
    if (h > 23 || mi > 59) { tm = null; h = null; continue; }
    break;
  }
  if (!dm && !tm) return null;
  const d = new Date(now.getTime());
  d.setSeconds(0, 0);
  let dayWord = dm ? dm[1].toLowerCase() : "";
  let addDays = 0, explicitDay = !!dm;
  if (dm) {
    if (/^(tomorrow|tmrw|demain)$/.test(dayWord)) addDays = 1;
    else if (/^apr[eè]s-demain$/.test(dayWord)) addDays = 2;
    else if (/\d{1,2}\/\d{1,2}/.test(dayWord)) {
      const [dd, mm] = dayWord.match(/(\d{1,2})\/(\d{1,2})/).slice(1).map(Number);
      const t = new Date(d.getFullYear(), mm - 1, dd, 9, 0, 0, 0);
      if (t.getTime() < now.getTime() - 86400000) t.setFullYear(t.getFullYear() + 1);
      d.setFullYear(t.getFullYear(), t.getMonth(), t.getDate());
    } else {
      const name = dayWord.replace(/^(next|on)\s+/, "");
      let wd = DAY_EN.indexOf(name); if (wd < 0) wd = DAY_FR.indexOf(name);
      if (wd >= 0) { addDays = (wd - d.getDay() + 7) % 7; if (/^next/.test(dayWord) && addDays === 0) addDays = 7; }
    }
  }
  d.setDate(d.getDate() + addDays);
  if (h === null) { h = /tonight|ce soir/.test(dayWord) ? 20 : 9; mi = 0; }
  else if (/tonight|ce soir/.test(dayWord) && h < 12) h += 12;
  d.setHours(h, mi, 0, 0);
  if (dm && addDays === 0 && /^(mon|tue|wed|thu|fri|sat|sun|lun|mar|mer|jeu|ven|sam|dim)/.test(dayWord.replace(/^(next|on)\s+/, "")) && d.getTime() < now.getTime()) d.setDate(d.getDate() + 7);
  if (!explicitDay && d.getTime() <= now.getTime() - 60000) d.setDate(d.getDate() + 1);
  // the phrase that gets coloured: day and time together when they sit side by side
  let s, e;
  if (dm && tm) {
    const a = [dm.index, dm.index + dm[0].length], b = [tm.index, tm.index + tm[0].length];
    const gap = text.slice(Math.min(a[1], b[1]), Math.max(a[0], b[0]));
    if (/^[\s,]*(at|à|a|@)?\s*$/i.test(gap)) { s = Math.min(a[0], b[0]); e = Math.max(a[1], b[1]); }
    else { s = b[0]; e = b[1]; }
  } else { const m = dm || tm; s = m.index; e = m.index + m[0].length; }
  return { at: d.getTime(), s, e };
}

function refreshTasks(initial) {
  if (cur < 0) return;
  ensureLids(body);
  const now = Date.now();
  let anyDue = false;
  body.querySelectorAll("div.t").forEach(line => {
    const text = line.textContent;
    const res = parseWhen(text);
    if (res) {
      const ph = text.slice(res.s, res.e).trim().toLowerCase();
      if (line.dataset.ph !== ph || !line.dataset.at) { line.dataset.ph = ph; line.dataset.at = String(res.at); }
    } else { delete line.dataset.ph; delete line.dataset.at; }
    const due = line.dataset.at && +line.dataset.at <= now && !line.dataset.done;
    if (due) { line.dataset.due = "1"; anyDue = true; } else delete line.dataset.due;
  });
  card.classList.toggle("due", anyDue);
  paintHighlights();
  if (!initial) { const s = curS(); s.dues = [...body.querySelectorAll("div.t[data-at]:not([data-done])")].map(l => +l.dataset.at); }
}
function paintHighlights() {
  if (!window.CSS || !CSS.highlights || typeof Highlight === "undefined") return;
  const ranges = [];
  body.querySelectorAll("div.t[data-ph]:not([data-done])").forEach(line => {
    const text = line.textContent, low = text.toLowerCase();
    const idx = low.lastIndexOf(line.dataset.ph);
    if (idx < 0) return;
    const r = rangeFor(line, idx, idx + line.dataset.ph.length);
    if (r) ranges.push(r);
  });
  CSS.highlights.set("rb-when", new Highlight(...ranges));
}
function rangeFor(root, start, end) {
  const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let pos = 0, r = document.createRange(), set = false;
  while (w.nextNode()) {
    const n = w.currentNode, len = n.length;
    if (!set && start <= pos + len) { r.setStart(n, start - pos); set = true; }
    if (set && end <= pos + len) { r.setEnd(n, end - pos); return r; }
    pos += len;
  }
  return null;
}
setInterval(() => {
  if (!S) return;
  const before = pills.querySelectorAll(".due").length;
  if (cur >= 0) refreshTasks();
  const after = S.stickies.filter((s, i) => i !== cur && isDue(s)).length;
  if (before !== after) drawPills();
}, 5000);

/* ───────────────────────── selection format bar ───────────────────────── */
document.addEventListener("selectionchange", () => {
  const s = getSelection();
  const show = cur >= 0 && s.rangeCount && !s.isCollapsed && body.contains(s.anchorNode) && body.contains(s.focusNode);
  $("fmt").hidden = !show;
  if (show) {
    $("fmt").querySelector('[data-f=bold]').classList.toggle("on", document.queryCommandState("bold"));
    $("fmt").querySelector('[data-f=italic]').classList.toggle("on", document.queryCommandState("italic"));
  }
});
function selectedLines() {
  const s = getSelection(); if (!s.rangeCount) return [];
  const r = s.getRangeAt(0);
  let a = lineOf(r.startContainer), b = lineOf(r.endContainer);
  const all = lines();
  if (!a) a = all[Math.min(r.startOffset, all.length - 1)] || all[0];
  if (!b) b = all[Math.max(0, Math.min(r.endOffset - 1, all.length - 1))] || a;
  const i = all.indexOf(a), j = all.indexOf(b);
  return all.slice(Math.min(i, j), Math.max(i, j) + 1);
}
$("fmt").addEventListener("mousedown", e => {
  const b = e.target.closest("button"); if (!b) return;
  e.preventDefault();
  const f = b.dataset.f;
  if (f === "bold" || f === "italic") document.execCommand(f);
  else if (f === "list") {
    const ls = selectedLines(); const all = ls.every(l => l.classList.contains("b"));
    ls.forEach(l => setLineType(l, all ? "" : "b"));
  } else selectedLines().forEach(l => { l.style.textAlign = f === "left" ? "" : f; if (!l.getAttribute("style")) l.removeAttribute("style"); });
  bodyChanged();
  document.dispatchEvent(new Event("selectionchange"));
});
document.addEventListener("keydown", e => {
  if (cur < 0) return;
  const k = e.key.toLowerCase();
  if (e.metaKey && !e.altKey && !e.ctrlKey) {
    if (k === "b" && document.activeElement === body) { e.preventDefault(); document.execCommand("bold"); bodyChanged(); }
    else if (k === "i" && document.activeElement === body) { e.preventDefault(); document.execCommand("italic"); bodyChanged(); }
    else if (k === "n") { e.preventDefault(); addSticky(); }
    else if (k === "w") { e.preventDefault(); closeCard(); }
  }
  if (e.key === "Escape") {
    e.preventDefault();
    if (pop) closePop();
    else if (!$("cColors").hidden) $("cColors").hidden = true;
    else closeCard();
  }
});

/* ───────────────────────── moving lines ───────────────────────── */
const grip = $("grip"), scroller = $("cScroll"), dropline = $("dropline");
let gripLine = null;
scroller.addEventListener("mousemove", e => {
  if (lineDrag) return;
  if (e.target === grip || grip.contains(e.target)) return;
  const y = e.clientY;
  const ln = lines().find(l => { const r = l.getBoundingClientRect(); return y >= r.top && y < r.bottom; });
  if (ln && (ln.textContent.trim() || ln.querySelector("img"))) {
    gripLine = ln;
    const top = ln.offsetTop + Math.min(ln.offsetHeight, cardSize().fs * 1.5 + 6) / 2 - 10;
    grip.style.top = top + "px"; grip.classList.add("on");
  } else { grip.classList.remove("on"); gripLine = null; }
});
scroller.addEventListener("mouseleave", () => { if (!lineDrag) grip.classList.remove("on"); });
grip.addEventListener("mousedown", e => {
  if (!gripLine) return;
  e.preventDefault();
  lineDrag = { line: gripLine, target: null };
  card.classList.add("linedrag");
  gripLine.dataset.lifted = "1";
  reportRects();
});
document.addEventListener("mousemove", e => {
  if (!lineDrag) return;
  const all = lines().filter(l => l !== lineDrag.line);
  let before = null;
  for (const l of all) { const r = l.getBoundingClientRect(); if (e.clientY < r.top + r.height / 2) { before = l; break; } }
  lineDrag.target = before;
  const ref = before || all[all.length - 1];
  if (!ref) return;
  const top = before ? before.offsetTop - 1 : ref.offsetTop + ref.offsetHeight - 1;
  dropline.style.top = top + "px"; dropline.style.display = "block";
});
document.addEventListener("mouseup", () => {
  if (!lineDrag) return;
  const { line, target } = lineDrag;
  if (target) body.insertBefore(line, target); else body.appendChild(line);
  delete line.dataset.lifted; line.dataset.anim = "moved";
  lineDrag = null; dropline.style.display = "none"; card.classList.remove("linedrag"); grip.classList.remove("on");
  bodyChanged(); reportRects();
});

/* ───────────────────────── header, tools, footer ───────────────────────── */
const nameEl = $("cName");
nameEl.addEventListener("keydown", e => {
  if (e.key === "Enter") { e.preventDefault(); body.focus(); caretToEnd(); }
});
nameEl.addEventListener("input", () => {
  if (cur < 0) return;
  curS().name = nameEl.textContent.replace(/\s+/g, " ").trim().slice(0, 60);
  drawPeek(); save();
});
nameEl.addEventListener("blur", () => {
  if (cur < 0) return;
  if (!nameEl.textContent.trim()) { curS().name = t("Untitled"); nameEl.textContent = t("Untitled"); save(); drawPeek(); }
});
nameEl.addEventListener("paste", e => { e.preventDefault(); document.execCommand("insertText", false, (e.clipboardData.getData("text/plain") || "").replace(/\s+/g, " ")); });

$("bColour").addEventListener("click", () => {
  const row = $("cColors");
  row.hidden = !row.hidden;
  if (!row.hidden) {
    row.innerHTML = "";
    PALETTE.forEach(c => {
      const b = document.createElement("button");
      b.className = "cdot" + (c.toLowerCase() === curS().c.toLowerCase() ? " on" : "");
      b.style.setProperty("--dc", c); b.title = c;
      b.onclick = () => {
        curS().c = c; card.style.setProperty("--c", c);
        const dot = card.querySelector(".c-dot"); dot.classList.remove("flash"); void dot.offsetWidth; dot.classList.add("flash");
        row.querySelectorAll(".cdot").forEach(x => x.classList.toggle("on", x === b));
        drawPills(); drawPeek(); save();
        setTimeout(() => { row.hidden = true; }, 220);
      };
      row.appendChild(b);
    });
  }
});
$("bPin").addEventListener("click", () => {
  const s = curS(); s.pinned = !s.pinned;
  $("bPin").classList.toggle("on", s.pinned); $("bPin").title = s.pinned ? t("Unpin") : t("Pin it open");
  toast(s.pinned ? t("Pinned. It stays open.") : t("Unpinned"));
  save();
});
$("bAddTask").addEventListener("mousedown", e => e.preventDefault());
$("bAddTask").addEventListener("click", () => {
  body.focus();
  let line = caretLine();
  if (!line) { line = body.lastElementChild; }
  if (line && !line.textContent.trim() && !line.classList.contains("t")) setLineType(line, "t");
  else {
    const nl = makeLine("t");
    if (line) line.after(nl); else body.appendChild(nl);
    line = nl;
  }
  setCaret(line, true);
  bodyChanged();
});

// popovers
function openPop(id, anchor, build) {
  if (pop === id) { closePop(); return; }
  closePop();
  const el = $(id);
  if (build) build(el);
  el.hidden = false; pop = id;
  const a = anchor.getBoundingClientRect(), c = card.getBoundingClientRect();
  let left = a.left - c.left, top = a.bottom - c.top + 6;
  el.style.left = "0px"; el.style.top = "0px";
  const w = el.offsetWidth;
  left = clamp(left, 8, c.width - w - 8);
  el.style.left = left + "px"; el.style.top = top + "px";
  el.style.setProperty("--ox", clamp(a.left - c.left - left + a.width / 2, 10, w - 10) + "px");
  el.classList.remove("out");
  anchor.classList.add("on");
  el._anchor = anchor;
}
function closePop() {
  if (!pop) return;
  const el = $(pop);
  el._anchor && el._anchor.classList.remove("on");
  pop = null;
  el.classList.add("out");
  setTimeout(() => { if (el.classList.contains("out")) { el.hidden = true; el.classList.remove("out"); } }, 120);
}
document.addEventListener("mousedown", e => {
  if (!pop) return;
  const el = $(pop);
  if (!el.contains(e.target) && !(el._anchor && el._anchor.contains(e.target))) closePop();
});

let savedRange = null;
function keepRange() { const s = getSelection(); if (s.rangeCount && body.contains(s.anchorNode)) savedRange = s.getRangeAt(0).cloneRange(); }
function restoreRange() {
  body.focus();
  if (savedRange) { const s = getSelection(); s.removeAllRanges(); s.addRange(savedRange); } else caretToEnd();
}
["bAa", "bEmoji", "bGear", "bReminder"].forEach(id => $(id).addEventListener("mousedown", () => keepRange()));

$("bAa").addEventListener("click", e => openPop("popAa", e.currentTarget, el => {
  const st = S.settings;
  el.innerHTML = '<div class="sec">' + t("Text size") + '</div><div class="seg" data-k="size">' +
    SIZE_NAMES().map((n, i) => `<button data-v="${i}" class="${st.size === i ? "on" : ""}" title="${n}" style="font-size:${[10.5, 12, 13.5, 15][i]}px">A</button>`).join("") +
    '</div><div class="sec">' + t("Font") + '</div><div class="seg" data-k="font">' +
    FONTS.map((f, i) => `<button data-v="${i}" class="${st.font === i ? "on" : ""}" style="font-family:${esc(f[1])}">${t(f[0])}</button>`).join("") +
    '</div><div class="sec">' + t("Look") + '</div><div class="seg" data-k="theme">' +
    ["dark", "light"].map(x => `<button data-v="${x}" class="${st.theme === x ? "on" : ""}">${x === "dark" ? t("Dark") : t("Light")}</button>`).join("") + "</div>";
  el.onclick = ev => {
    const b = ev.target.closest("button"); if (!b) return;
    const k = b.parentNode.dataset.k; let v = b.dataset.v; if (k !== "theme") v = +v;
    setSetting(k, v);
    b.parentNode.querySelectorAll("button").forEach(x => x.classList.toggle("on", x === b));
  };
}));

const EMOJI = "😀 😂 😊 😍 🤔 😎 😴 🥳 👍 👎 👏 🙏 💪 👀 ❤️ 🔥 ✨ ⭐️ ✅ ❌ ⚠️ ❗️ ❓ 💡 📌 📎 📝 📅 ⏰ 🔔 📞 ✉️ 💬 🏠 💼 🛒 🍎 ☕️ 🍕 🎉 🎁 ✈️ 🚗 🏃 💰 📈 🧠 🐶".split(" ");
$("bEmoji").addEventListener("click", e => openPop("popEmoji", e.currentTarget, el => {
  el.innerHTML = EMOJI.map(x => `<button>${x}</button>`).join("");
  el.onmousedown = ev => ev.preventDefault();
  el.onclick = ev => {
    const b = ev.target.closest("button"); if (!b) return;
    restoreRange(); document.execCommand("insertText", false, b.textContent); keepRange(); bodyChanged();
  };
}));

$("bGear").addEventListener("click", e => openPop("popGear", e.currentTarget, el => {
  const sc = S.settings.shortcuts;
  el.innerHTML = `
    <button class="opt" data-a="search">${t("Search notes")}</button>
    <button class="opt" data-a="archived">${t("Archived notes")}</button>
    <button class="opt" data-a="iphone">${t("iPhone sync")}</button>
    ${mlInstalled && !curS().ro ? `<button class="opt" data-a="mylaunch">${t("Show in MyLaunch")}${S.mylaunch && S.mylaunch.id === curS().id ? "<kbd>✓</kbd>" : ""}</button>` : ""}
    ${mlInstalled ? `<button class="opt" data-a="mlwidget">${t("Make it a MyLaunch widget…")}</button>` : ""}
    <hr>
    <button class="opt" data-a="new">${t("New sticky")}<kbd>⌘N</kbd></button>
    <button class="opt" data-a="pin">${curS().pinned ? t("Unpin") : t("Pin it open")}</button>
    <button class="opt" data-a="hide">${t("Hide everything")}<kbd>${esc(sc.hide.label)}</kbd></button>
    <hr>
    <button class="opt" data-a="settings">${t("Settings…")}</button>`;
  el.onclick = ev => {
    const b = ev.target.closest(".opt"); if (!b) return;
    const a = b.dataset.a; closePop();
    const toSettings = { search: "search", archived: "archived", iphone: "iphone", settings: "general" }[a];
    // Settings opened from a note: the note closes first (even pinned), so the two never sit together
    if (toSettings) { closeCard(); post({ type: "openSettings", section: toSettings }); }
    else if (a === "mylaunch") { const on = S.mylaunch && S.mylaunch.id === curS().id; mlLink(on ? "" : curS().id); toast(on ? t("No longer in MyLaunch") : t("Shown in MyLaunch's Quick Note")); }
    else if (a === "mlwidget") { const id = curS().id; closeCard(); post({ type: "openMyLaunch", note: id }); }
    else if (a === "new") addSticky();
    else if (a === "pin") $("bPin").click();
    else if (a === "hide") post({ type: "hideAll" });
  };
  el.style.right = "8px";
}));

// reminder
let remPick = null;
function fmtTime(d) {
  let h = d.getHours(), m = d.getMinutes(); const ap = h >= 12 ? "pm" : "am"; h = h % 12 || 12;
  return h + (m ? ":" + String(m).padStart(2, "0") : "") + ap;
}
function phraseFor(d) {
  const now = new Date(), day0 = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  const diff = Math.round((new Date(d.getFullYear(), d.getMonth(), d.getDate()) - day0) / 86400000);
  if (i18n.code === "fr") {
    const h = d.getHours() + "h" + (d.getMinutes() ? String(d.getMinutes()).padStart(2, "0") : "");
    if (diff === 0) return "aujourd'hui à " + h;
    if (diff === 1) return "demain à " + h;
    if (diff > 1 && diff < 7) return DAY_FR[d.getDay()] + " à " + h;
    return "le " + d.getDate() + "/" + (d.getMonth() + 1) + " à " + h;
  }
  const t = fmtTime(d);
  if (diff === 0) return "today at " + t;
  if (diff === 1) return "tomorrow at " + t;
  if (diff > 1 && diff < 7) return DAY_EN[d.getDay()] + " at " + t;
  return "on " + d.getDate() + "/" + (d.getMonth() + 1) + " at " + t;
}
$("bReminder").addEventListener("click", e => openPop("popRem", e.currentTarget, el => {
  const line = savedRange ? lineOf(savedRange.startContainer) : null;
  $("remText").value = line && line.classList.contains("t") && !line.dataset.at ? line.textContent.trim() : "";
  el._line = line && line.classList.contains("t") && !line.dataset.at && line.textContent.trim() ? line : null;
  const now = new Date();
  const opts = [];
  const inHour = new Date(now.getTime() + 3600000); inHour.setSeconds(0, 0);
  opts.push([t("In 1 hour"), inHour]);
  const eve = new Date(now); eve.setHours(18, 0, 0, 0); if (eve > now) opts.push([t("This evening"), eve]);
  const tm = new Date(now); tm.setDate(tm.getDate() + 1); tm.setHours(9, 0, 0, 0); opts.push([t("Tomorrow morning"), tm]);
  const mon = new Date(now); mon.setDate(mon.getDate() + ((8 - mon.getDay()) % 7 || 7)); mon.setHours(9, 0, 0, 0); opts.push([t("Next Monday"), mon]);
  remPick = opts[0][1];
  $("remChips").innerHTML = opts.map((o, i) => `<button data-i="${i}" class="${i === 0 ? "on" : ""}">${o[0]}</button>`).join("");
  $("remChips").onclick = ev => {
    const b = ev.target.closest("button"); if (!b) return;
    remPick = opts[+b.dataset.i][1]; $("remWhen").value = "";
    $("remChips").querySelectorAll("button").forEach(x => x.classList.toggle("on", x === b));
  };
  $("remWhen").value = "";
  setTimeout(() => $("remText").focus(), 30);
}));
$("remWhen").addEventListener("input", () => {
  if ($("remWhen").value) { remPick = new Date($("remWhen").value); $("remChips").querySelectorAll("button").forEach(x => x.classList.remove("on")); }
});
$("remCancel").addEventListener("click", closePop);
$("remText").addEventListener("keydown", e => { if (e.key === "Enter") { e.preventDefault(); $("remAdd").click(); } });
$("remAdd").addEventListener("click", () => {
  const text = $("remText").value.trim() || t("Reminder");
  if (!remPick || isNaN(remPick)) return;
  const el = $("popRem");
  let line = el._line;
  const content = esc(text) + " " + esc(phraseFor(remPick));
  if (line) { line.innerHTML = content; }
  else {
    const last = body.lastElementChild;
    line = makeLine("t");
    if (last && !last.textContent.trim() && body.children.length === 1) last.replaceWith(line); else body.appendChild(line);
    line.innerHTML = content;
  }
  line.dataset.ph = phraseFor(remPick).toLowerCase(); line.dataset.at = String(remPick.getTime());
  closePop();
  body.focus(); setCaret(line, true);
  refreshTasks(); bodyChanged(); flushBody();
  toast(t("Its tab glows %@", phraseFor(remPick)));
});

// footer
function leaveWith(cls, then) {
  if (cur < 0) return;
  flushBody(); closePop();
  const i = cur;
  card.classList.add(cls);
  setTimeout(() => { then(i); cur = -1; closeAfterRemove(); setTimeout(() => card.classList.remove(cls), 60); }, cls === "stow" ? 340 : 240);
}
$("bArchive").addEventListener("click", () => leaveWith("stow", i => {
  const s = S.stickies.splice(i, 1)[0];
  s.archivedAt = Date.now(); S.archived.unshift(s);
}));
let delT = null;
function resetDelete() { clearTimeout(delT); const b = $("bDelete"); b.classList.remove("warn"); b.querySelector("span").textContent = cur >= 0 && curS().ro ? t("Remove from the side") : t("Delete"); fitFoot(); }
$("roOpen").addEventListener("click", () => { if (cur >= 0 && curS().ro) post({ type: "showNote", note: curS().ro }); });
$("bDelete").addEventListener("click", () => {
  const b = $("bDelete");
  if (cur >= 0 && curS().ro) {               // the note stays in Notes; it just stops showing here
    const s = curS();
    S.ignoredNotes = [...new Set([...(S.ignoredNotes || []), s.ro])];
    leaveWith("trash", i => { S.stickies.splice(i, 1); });
    return;
  }
  if (!b.classList.contains("warn")) {
    b.classList.add("warn"); b.querySelector("span").textContent = t("Click again to delete"); fitFoot();
    delT = setTimeout(resetDelete, 2500); return;
  }
  resetDelete();
  leaveWith("trash", i => { S.stickies.splice(i, 1); });
});
function closeAfterRemove() {
  if (!S.stickies.length) S.stickies.push(newSticky(t("Quick"), "#F0B43C"));
  card.classList.add("closed"); desk.classList.remove("open"); closePop();
  if (keyed) { keyed = false; post({ type: "focus", on: false }); }
  save(); layout();
}
$("bClear").addEventListener("click", () => {
  const done = [...body.querySelectorAll("div.t[data-done]")];
  done.forEach((l, k) => {
    l.style.height = l.offsetHeight + "px";
    l.style.animationDelay = (k * 0.035) + "s";
    l.dataset.anim = "gone";
  });
  setTimeout(() => {
    done.forEach(l => l.remove());
    normalize(); refreshTasks(); bodyChanged(); flushBody();
  }, 330 + done.length * 35);
});
let toastT = null;
function toast(msg) {
  const t = $("toast"); t.textContent = msg; t.classList.add("on");
  clearTimeout(toastT); toastT = setTimeout(() => t.classList.remove("on"), 2600);
}

/* ───────────────────────── voice ───────────────────────── */
$("mic").addEventListener("mousedown", e => { e.preventDefault(); keepRange(); });
$("mic").addEventListener("click", () => { if (dict.live) stopDictation(); else startDictation(); });
function startDictation() {
  if (cur < 0) return;
  takeKeyboard(false);
  restoreRange();
  const s = getSelection();
  let r = s.rangeCount ? s.getRangeAt(0) : null;
  if (!r || !body.contains(r.startContainer)) { caretToEnd(); r = getSelection().getRangeAt(0); }
  r.deleteContents();
  const line = lineOf(r.startContainer);
  const span = document.createElement("span"); span.className = "dict";
  const before = line ? (() => { const p = document.createRange(); p.selectNodeContents(line); p.setEnd(r.startContainer, r.startOffset); return p.toString(); })() : "";
  span.dataset.pre = before && !/\s$/.test(before) ? " " : "";
  r.insertNode(span);
  dict = { live: true, span };
  $("mic").classList.add("live");
  post({ type: "dictate", on: true });
}
function stopDictation() {
  post({ type: "dictate", on: false });
  finishDictation();
}
function finishDictation() {
  const sp = dict.span;
  dict = { live: false, span: null };
  $("mic").classList.remove("live");
  if (sp && sp.parentNode) {
    const t = document.createTextNode(sp.textContent);
    sp.replaceWith(t);
    const r = document.createRange(); r.setStartAfter(t); r.collapse(true);
    const s = getSelection(); s.removeAllRanges(); s.addRange(r);
    normalize(); bodyChanged();
  }
}

/* ───────────────────────── dragging the tabs to another side ───────────────────────── */
pills.addEventListener("mousedown", e => beginTabPress(e));
peek.addEventListener("mousedown", e => beginTabPress(e));
const HOLD_MS = 380;
const ghost = document.createElement("div"); ghost.className = "ghost"; desk.appendChild(ghost);

function beginTabPress(e) {
  const el = e.target.closest("[data-i]"); if (!el) return;
  e.preventDefault();
  drag = { i: +el.dataset.i, x: e.clientX, y: e.clientY, moving: false, cancelled: false, el };
  el.classList.add("press");
  // a click opens the note; holding still for a moment picks the tabs up
  drag.timer = setTimeout(() => { if (drag && !drag.cancelled) pickUp(); }, HOLD_MS);
  reportRects();
}
function pickUp() {
  drag.moving = true;
  drag.el.classList.remove("press");
  endPeek(); if (cur >= 0) closeCard();
  ghost.innerHTML = S.stickies.map(s => `<i style="background:${s.c}"></i>`).join("");
  desk.classList.add("dragging");
  post({ type: "haptic" });
  placeGhost(P.x >= 0 ? P.x : drag.x, P.y >= 0 ? P.y : drag.y);
}
function nearestSide(x, y) {
  const W = innerWidth, H = innerHeight;
  const dd = { right: W - I.right - x, left: x - I.left, top: y - I.top, bottom: H - I.bottom - y };
  return Object.keys(dd).reduce((a, k) => dd[k] < dd[a] ? k : a, "right");
}
function placeGhost(x, y) {
  const side = nearestSide(x, y);
  ghost.classList.toggle("h", side === "top" || side === "bottom");
  ghost.style.left = x + "px"; ghost.style.top = y + "px";
  if (drag.side !== side) {
    drag.side = side;
    const z = $("zone"), thick = 110, glow = "rgba(240,180,60,.26)";
    z.style.cssText = "";
    if (side === "right") Object.assign(z.style, { right: I.right + "px", top: "0", bottom: "0", width: thick + "px", background: `linear-gradient(to left, ${glow}, transparent)` });
    if (side === "left") Object.assign(z.style, { left: I.left + "px", top: "0", bottom: "0", width: thick + "px", background: `linear-gradient(to right, ${glow}, transparent)` });
    if (side === "top") Object.assign(z.style, { left: "0", right: "0", top: I.top + "px", height: thick + "px", background: `linear-gradient(to bottom, ${glow}, transparent)` });
    if (side === "bottom") Object.assign(z.style, { left: "0", right: "0", bottom: I.bottom + "px", height: thick + "px", background: `linear-gradient(to top, ${glow}, transparent)` });
  }
}
function dragMove(x, y, b) {
  if (!drag) return;
  if (!drag.moving && !drag.cancelled && Math.hypot(x - drag.x, y - drag.y) > 8) {
    // moved before the hold finished: neither a click nor a pick-up
    drag.cancelled = true; clearTimeout(drag.timer); drag.el.classList.remove("press");
  }
  if (drag.moving) placeGhost(x, y);
  if (b === 0) endTabPress(x, y);
}
function endTabPress(x = P.x, y = P.y) {
  const d = drag; if (!d) return;
  drag = null;
  clearTimeout(d.timer);
  d.el.classList.remove("press");
  if (d.moving) {
    // drop: the tabs land on the nearest edge, at the spot you let go
    const side = nearestSide(x, y);
    S.settings.side = side;
    const g = geom();
    const a = g.vertical ? y : x;
    const n = S.stickies.length, Gn = n * L + (n - 1) * GAP, Gall = Gn + GAP + L;
    const lo = g.a0 + 10 + Gn / 2, hi = g.a1 - 10 - (Gall - Gn / 2);
    S.settings.pos = hi > lo ? clamp((a - lo) / (hi - lo) * 100, 0, 100) : 50;
    desk.classList.remove("dragging");
    ghost.classList.add("drop");
    setTimeout(() => ghost.classList.remove("drop"), 260);
    pillIds = [];
    layout();
    pills.classList.remove("landed"); void pills.offsetWidth; pills.classList.add("landed");
    setTimeout(() => pills.classList.remove("landed"), 700);
    save(); reportRects();
    return;
  }
  reportRects();
  if (d.cancelled) return;
  // a plain click on a tab or a name
  if (d.i === S.stickies.length) { addSticky(); return; }
  if (cur === d.i && mode === "sticky") { closeCard(); return; }
  open(d.i, S.settings.open === "hover" ? "hover" : "sticky", true);
}
document.addEventListener("mouseup", e => { if (drag) endTabPress(e.clientX, e.clientY); });

/* ───────────────────────── iPhone sync ─────────────────────────
   Writing goes to a note in Apple Notes (folder "Rebord"), tasks to a Reminders list per sticky.
   The Mac app does the talking to Notes and Reminders; here we turn a sticky into both and back. */
const lid = () => "l" + Math.random().toString(36).slice(2, 10);
function ensureLids(box) {
  const seen = new Set();
  box.querySelectorAll(":scope > div.t").forEach(l => {
    if (!l.dataset.lid || seen.has(l.dataset.lid)) l.dataset.lid = lid();
    seen.add(l.dataset.lid);
  });
}
const KEEP_TAGS = ["B", "I", "STRONG", "EM", "U", "S", "STRIKE", "A", "BR"];
function cleanInline(el) {
  const c = el.cloneNode(true);
  c.querySelectorAll("*").forEach(e => {
    if (!KEEP_TAGS.includes(e.tagName)) e.replaceWith(...e.childNodes);
    else [...e.attributes].forEach(a => { if (!(e.tagName === "A" && a.name === "href")) e.removeAttribute(a.name); });
  });
  const h = c.innerHTML.replace(/&nbsp;/g, " ").trim();
  return h === "" ? "<br>" : h;
}
function taskText(l) { // the task without its time words: Reminders keeps the time as a due date
  let t = l.textContent;
  if (l.dataset.ph && l.dataset.at) {
    const i = t.toLowerCase().lastIndexOf(l.dataset.ph);
    if (i >= 0) t = t.slice(0, i) + t.slice(i + l.dataset.ph.length);
  }
  return t.replace(/\s+/g, " ").trim();
}
function syncItem(s) {
  const box = document.createElement("div");
  box.innerHTML = s.html || "";
  ensureLids(box);
  if (box.innerHTML !== (s.html || "")) s.html = box.innerHTML; // keep the ids
  // Apple Notes gets the whole sticky, in order: text, bullets, tasks (☐ / ☑, ticked in Reminders) and
  // photos (the Mac app swaps each <img data-rebord> for the image itself). Reminders gets the tasks.
  const tasks = [], parts = [];
  [...box.children].forEach(l => {
    const img = l.querySelector("img[data-img]");
    if (l.classList.contains("t")) {
      if (!l.textContent.trim()) return;
      tasks.push({ lid: l.dataset.lid, text: taskText(l), done: !!l.dataset.done, at: l.dataset.at ? +l.dataset.at : 0 });
      // the Mac app makes it a real Notes checklist item (or a ☐ / ☑ line without Accessibility)
      parts.push({ kind: "task", html: '<span data-task="' + (l.dataset.done ? 1 : 0) + '">' + esc(l.textContent.trim()) + "</span>" });
    } else if (img) parts.push({ kind: "img", html: '<img data-rebord="' + esc(img.dataset.img) + '">' });
    else parts.push({ kind: l.classList.contains("b") ? (l.dataset.n ? "n" : "b") : "p", html: cleanInline(l), empty: !l.textContent.trim() });
  });
  while (parts.length && parts[parts.length - 1].empty) parts.pop();
  let html = "<div><h1>" + esc(s.name || t("Untitled")) + "</h1></div>", inList = "";
  parts.forEach(p => {
    const want = p.kind === "b" ? "ul" : p.kind === "n" ? "ol" : "";
    if (inList && inList !== want) { html += "</" + inList + ">"; inList = ""; }
    if (want && !inList) { html += "<" + want + ">"; inList = want; }
    html += want ? "<li>" + p.html + "</li>" : "<div>" + p.html + "</div>";
  });
  if (inList) html += "</" + inList + ">";
  return { id: s.id, name: s.name || t("Untitled"), color: s.c, notes: html, notesSig: html, tasks };
}
const syncOn = () => !!(S && S.settings.sync && S.settings.sync.on);
let lastSent = {}, pushT = null;
function schedulePush(now) {
  if (!syncOn()) return;
  clearTimeout(pushT);
  pushT = setTimeout(pushNow, now ? 0 : 1500);
}
function pushNow() {
  if (!syncOn()) return;
  if (cur >= 0) { const s = curS(); s.html = cleanHTML(); }
  const ex = new Set(S.settings.sync.exclude || []);
  const items = [];
  S.stickies.forEach(s => {
    if (ex.has(s.id) || s.ro) return;
    const it = syncItem(s), sig = JSON.stringify(it);
    if (lastSent[s.id] !== sig) { lastSent[s.id] = sig; items.push(it); }
  });
  if (items.length) post({ type: "syncPush", items });
}
function notesToLines(html, checks, native) {
  const doc = new DOMParser().parseFromString("<body>" + html.normalize("NFC") + "</body>", "text/html").body;
  const out = [];
  const add = (el, cls, n) => { const d = document.createElement("div"); if (cls) d.className = cls; if (n) d.dataset.n = String(n); d.innerHTML = cleanInline(el); out.push(d); };
  const photo = im => {
    const d = document.createElement("div"), id = im.getAttribute("data-rebord");
    d.className = "img"; d.contentEditable = "false";
    d.innerHTML = '<img alt="" src="rebord-img://' + esc(id) + '" data-img="' + esc(id) + '" width="' + (+im.getAttribute("width") || 0) + '" height="' + (+im.getAttribute("height") || 0) + '">';
    out.push(d);
  };
  const list = (el, ordered) => [...el.children].forEach((li, k) => {
    li.querySelectorAll("img[data-rebord]").forEach(photo);
    if (li.textContent.trim()) add(li, "b", ordered ? k + 1 : 0);
    li.querySelectorAll(":scope > ul, :scope > ol").forEach(sub => list(sub, sub.tagName === "OL"));
  });
  [...doc.childNodes].forEach(n => {
    if (n.nodeType === 3) { if (n.textContent.trim()) { const sp = document.createElement("span"); sp.textContent = n.textContent; add(sp); } return; }
    if (n.nodeType !== 1) return;
    if (n.tagName === "UL" || n.tagName === "OL") return list(n, n.tagName === "OL");
    const inner = n.querySelector("ul,ol");
    if (inner) return list(inner, inner.tagName === "OL");
    const ims = n.querySelectorAll("img[data-rebord]");
    if (ims.length) { ims.forEach(im => im.remove()); if (n.textContent.trim()) add(n); ims.forEach(photo); return; }
    add(n);
  });
  out.shift(); // the first line is the note's title: the sticky's name
  // Notes checklist items (read by the Mac app, with their state) are tasks, not bullets
  const nat = (native || []).map(c => ({ text: c.text.normalize("NFC").replace(/\s+/g, " ").trim(), done: !!c.done }));
  for (let i = 0; i < out.length && nat.length; i++) {
    const tx = out[i].textContent.normalize("NFC").replace(/\s+/g, " ").trim().toLowerCase();
    const k = nat.findIndex(c => c.text.toLowerCase() === tx);
    if (k >= 0) { if (checks) checks.push(nat.splice(k, 1)[0]); out.splice(i--, 1); }
  }
  const blank = d => !d.classList.contains("img") && !d.textContent.trim();
  const kept = out.filter((d, i) => {
    const m = /^([☐☑])\s+(.*)$/.exec(d.textContent.trim());
    if (m) { if (checks) checks.push({ done: m[1] === "☑", text: m[2].normalize("NFC").replace(/\s+/g, " ").trim() }); return false; } // tasks: their own lines
    if (d.innerHTML === "<br><br>") return false;                        // an old "File" photo
    return !(i > 0 && blank(d) && blank(out[i - 1])); // no double blank lines
  });
  while (kept.length && blank(kept[kept.length - 1])) kept.pop();
  return kept;
}
function syncPull(msg) {
  if (!S) return;
  let i = S.stickies.findIndex(s => s.id === msg.id);
  if (i < 0) {
    if (!msg.create) return;
    const used = new Set(S.stickies.map(s => s.c));
    const c = PALETTE.slice(0, 5).find(p => !used.has(p)) || PALETTE[S.stickies.length % 5];
    S.stickies.push(Object.assign(newSticky(msg.name || t("From iPhone"), c), { id: msg.id }));
    i = S.stickies.length - 1;
  }
  const s = S.stickies[i], live = i === cur;
  if (live && Date.now() - lastTyped < 10000) {
    // you're typing in this sticky right now: the Mac version wins
    post({ type: "syncForget", id: s.id }); delete lastSent[s.id]; schedulePush(); return;
  }
  if (live) flushBody();
  const box = document.createElement("div");
  box.innerHTML = s.html || "";
  if (msg.notes != null) {
    // text, lists and photos come from Notes; tasks stay the Mac's lines (Reminders keeps them in step),
    // ticked or unticked as ☑ / ☐ says in the note, and a new ☐ line becomes a task
    const tasks = [...box.children].filter(l => l.classList.contains("t"));
    const checks = [];
    box.innerHTML = "";
    notesToLines(msg.notes, checks, msg.checks).forEach(l => box.appendChild(l));
    const norm = x => x.normalize("NFC").replace(/\s+/g, " ").trim().toLowerCase(); // Notes sends accents decomposed
    checks.forEach(c => {
      const l = tasks.find(t => !t._seen && (norm(t.textContent) === norm(c.text) || norm(taskText(t)) === norm(c.text)));
      if (l) { l._seen = true; if (c.done) l.dataset.done = "1"; else delete l.dataset.done; }
      else if (c.text) { const d = document.createElement("div"); d.className = "t"; d.textContent = c.text; if (c.done) d.dataset.done = "1"; d._seen = true; tasks.push(d); }
    });
    tasks.forEach(t => { delete t._seen; box.appendChild(t); });
    ensureLids(box);
  }
  (msg.tasks || []).forEach(t => {
    let l = box.querySelector(':scope > div.t[data-lid="' + CSS.escape(t.lid) + '"]');
    if (!l) { l = document.createElement("div"); l.className = "t"; l.dataset.lid = t.lid; box.appendChild(l); }
    const phrase = t.at ? phraseFor(new Date(t.at)) : "";
    const text = (t.text + (phrase ? " " + phrase : "")).trim();
    if (l.textContent !== text) l.textContent = text;
    if (phrase) { l.dataset.ph = phrase.toLowerCase(); l.dataset.at = String(t.at); } else { delete l.dataset.ph; delete l.dataset.at; }
    if (t.done) l.dataset.done = "1"; else delete l.dataset.done;
  });
  (msg.removed || []).forEach(id => box.querySelector(':scope > div.t[data-lid="' + CSS.escape(id) + '"]')?.remove());
  const html = box.innerHTML;
  s.html = html === "<div><br></div>" ? "" : html;
  s.dues = [...box.querySelectorAll("div.t[data-at]:not([data-done])")].map(l => +l.dataset.at);
  s.updated = Date.now();
  const echo = syncItem(s);
  lastSent[s.id] = JSON.stringify(echo); // don't echo it straight back
  if (msg.notes != null) {
    // Notes already holds this text: only Reminders still needs the tasks
    post({ type: "syncSeen", id: s.id, notes: echo.notes });
    delete lastSent[s.id]; schedulePush();
  }
  if (live) { body.innerHTML = s.html || "<div><br></div>"; normalize(); refreshTasks(); updateChrome(); }
  mlPush();
  post({ type: "save", state: JSON.stringify(S) });
  layout();
}

/* ───────────────────────── notes tagged #rebord (read-only) ─────────────────────────
   Each one is a sticky that mirrors a note in Apple Notes. Rebord never writes to it. */
function taggedHTML(body) {
  const tag = new RegExp("#" + ((S.settings.tagged && S.settings.tagged.tag) || "rebord") + "\\b", "gi");
  const box = document.createElement("div");
  notesToLines(body).forEach(l => {
    l.innerHTML = l.innerHTML.replace(tag, "").replace(/\s{2,}/g, " ").trim() || "<br>";
    box.appendChild(l);
  });
  while (box.lastElementChild && !box.lastElementChild.textContent.trim()) box.lastElementChild.remove();
  return box.innerHTML;
}
function notesTagged(list) {
  if (!S) return;
  const ignored = new Set(S.ignoredNotes || []);
  const byNote = new Map((list || []).map(n => [n.note, n]));
  const openId = cur >= 0 ? curS().id : null;
  let changed = false;
  S.stickies = S.stickies.filter(s => {
    if (!s.ro) return true;
    const n = byNote.get(s.ro);
    byNote.delete(s.ro);
    if (!n || ignored.has(s.ro)) { changed = true; if (s.id === openId) closeCard(); return false; } // tag removed, note deleted
    if (s.roMod !== n.mod) { s.name = n.name; s.html = taggedHTML(n.body); s.roMod = n.mod; s.updated = Date.now(); changed = true; }
    return true;
  });
  S.archived.forEach(a => { if (a.ro) byNote.delete(a.ro); });
  byNote.forEach(n => {
    if (ignored.has(n.note)) return;
    const used = new Set(S.stickies.map(x => x.c));
    const c = PALETTE.slice(0, 5).find(p => !used.has(p)) || PALETTE[S.stickies.length % 5];
    S.stickies.push(Object.assign(newSticky(n.name || t("Untitled"), c), { ro: n.note, roMod: n.mod, html: taggedHTML(n.body) }));
    changed = true;
  });
  if (!S.stickies.length) S.stickies.push(newSticky(t("Quick"), "#F0B43C"));
  cur = openId ? S.stickies.findIndex(x => x.id === openId) : -1;
  if (changed) {
    if (cur >= 0 && curS().ro) renderCard();
    save(); layout();
  }
}

/* ───────────────────────── photos and screenshots ─────────────────────────
   The Mac app keeps each image encrypted next to the notes; a note only holds rebord-img://<id>. */
const imgAPI = msg => (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.img)
  ? window.webkit.messageHandlers.img.postMessage(msg).catch(() => []) : Promise.resolve([]);
function insertImages(list) {
  if (!list || !list.length || cur < 0 || curS().ro) return;
  let line = caretLine();
  if (!line || !body.contains(line)) line = body.lastElementChild;
  list.forEach(im => {
    const d = document.createElement("div");
    d.className = "img"; d.contentEditable = "false"; d.dataset.anim = "born";
    d.innerHTML = '<img alt="" src="rebord-img://' + esc(im.id) + '" data-img="' + esc(im.id) + '" width="' + (+im.w || 0) + '" height="' + (+im.h || 0) + '">';
    if (line && !line.className && !line.textContent.trim() && !line.querySelector("img")) line.replaceWith(d);
    else if (line) line.after(d); else body.appendChild(d);
    line = d;
  });
  const after = makeLine(""); line.after(after);
  body.focus(); setCaret(after, false);
  bodyChanged(); flushBody();
}
$("bPhoto").addEventListener("mousedown", e => { e.preventDefault(); keepRange(); });
$("bPhoto").addEventListener("click", () => {
  if (cur < 0 || curS().ro) return;
  cancelClose();
  imgAPI({ action: "pick" }).then(list => { if (list && list.length) { restoreRange(); insertImages(list); } });
});
// drop photos from Finder, Photos or a browser onto the note
const scroll2 = $("cScroll");
const hasFiles = e => [...(e.dataTransfer && e.dataTransfer.types || [])].includes("Files");
scroll2.addEventListener("dragover", e => { if (!hasFiles(e) || cur < 0 || curS().ro) return; e.preventDefault(); card.classList.add("dropping"); });
scroll2.addEventListener("dragleave", e => { if (!scroll2.contains(e.relatedTarget)) card.classList.remove("dropping"); });
scroll2.addEventListener("drop", e => {
  card.classList.remove("dropping");
  if (!hasFiles(e) || cur < 0 || curS().ro) return;
  e.preventDefault();
  const files = [...e.dataTransfer.files].filter(f => f.type.startsWith("image/"));
  if (!files.length) return;
  const r = document.caretRangeFromPoint && document.caretRangeFromPoint(e.clientX, e.clientY);
  if (r && body.contains(r.startContainer)) { const s = getSelection(); s.removeAllRanges(); s.addRange(r); }
  keepRange();
  Promise.all(files.map(f => new Promise(ok => { const fr = new FileReader(); fr.onload = () => ok(fr.result); fr.onerror = () => ok(null); fr.readAsDataURL(f); })))
    .then(items => imgAPI({ action: "data", items: items.filter(Boolean) }))
    .then(list => { restoreRange(); insertImages(list); });
});
// click an image to select it (Delete removes it), double-click to open it in Preview
body.addEventListener("click", e => {
  const box = e.target.closest && e.target.closest(".img");
  body.querySelectorAll(".img.sel").forEach(x => { if (x !== box) x.classList.remove("sel"); });
  if (box) box.classList.add("sel");
});
body.addEventListener("dblclick", e => {
  const img = e.target.closest && e.target.closest(".img img");
  if (img) imgAPI({ action: "open", id: img.dataset.img });
});
document.addEventListener("keydown", e => {
  if (cur < 0 || curS().ro || !(e.key === "Backspace" || e.key === "Delete")) return;
  const sel = body.querySelector(".img.sel");
  if (!sel) return;
  e.preventDefault();
  const next = sel.nextElementSibling || sel.previousElementSibling;
  sel.remove();
  if (!body.firstChild) body.innerHTML = "<div><br></div>";
  if (next) { body.focus(); setCaret(next, false); }
  normalize(); bodyChanged(); flushBody();
}, true);

/* ───────────────────────── MyLaunch's Quick Note widget ─────────────────────────
   One sticky, picked by you, is the same note as the widget. The widget only holds plain text: tasks are
   ☐ / ☑ lines, bullets •. Coming back, lines that didn't change keep their formatting, reminders and
   photos (photos stay here). S.mylaunch = { id, w: the widget's text, n: the sticky's text } when both
   last agreed, which tells which side changed. */
let mlInstalled = false, mlText = "";
let mlWait = null;                 // a write the widget hasn't confirmed: the text it was based on
const mlBox = s => { const b = document.createElement("div"); b.innerHTML = s.html || ""; return b; };
const mlClean = x => x.normalize("NFC").replace(/\u00a0/g, " ").replace(/\s+$/, "");
function mlLines(box) {            // [{ el, text }] for every line but the photos
  let n = 0;
  return [...box.children].filter(l => !l.querySelector("img")).map(l => {
    n = l.classList.contains("b") && l.dataset.n ? n + 1 : 0;
    const tx = mlClean(l.textContent).replace(/\s+/g, " ");
    const pre = !tx ? "" : l.classList.contains("t") ? (l.dataset.done ? "☑ " : "☐ ") : n ? n + ". " : l.classList.contains("b") ? "• " : "";
    return { el: l, text: pre + tx };
  });
}
const mlRender = box => mlLines(box).map(l => l.text).join("\n").replace(/\s+$/, "");
function mlParse(raw) {
  const x = mlClean(raw).replace(/\s+/g, " ");
  let m;
  if ((m = /^ ?(?:[-*•] ?)?(☐|☑|✓|✔|\[ ?\]|\[[xX]\]) ?(\S.*)$/.exec(x))) return { cls: "t", done: !/^(☐|\[ ?\])$/.test(m[1]), text: m[2] };
  if ((m = /^ ?[-*•] (\S.*)$/.exec(x))) return { cls: "b", text: m[1] };
  if ((m = /^ ?(\d{1,3})\. (\S.*)$/.exec(x))) return { cls: "b", n: m[1], text: m[2] };
  return { cls: "", text: x };
}
const mlCanon = p => (p.cls === "t" ? (p.done ? "☑ " : "☐ ") : p.n ? p.n + ". " : p.cls === "b" ? "• " : "") + p.text;
function mlSetLine(el, p) {
  if (mlClean(el.textContent).replace(/\s+/g, " ") !== p.text) { if (p.text) el.textContent = p.text; else el.innerHTML = "<br>"; }
  setLineType(el, p.cls);
  if (p.n) el.dataset.n = p.n; else delete el.dataset.n;
  if (p.cls !== "t") { delete el.dataset.lid; return el; }
  if (p.done) el.dataset.done = "1"; else delete el.dataset.done;
  const tx = el.textContent, r = parseWhen(tx);
  if (!r) { delete el.dataset.ph; delete el.dataset.at; }
  else { const ph = tx.slice(r.s, r.e).trim().toLowerCase(); if (el.dataset.ph !== ph || !el.dataset.at) { el.dataset.ph = ph; el.dataset.at = String(r.at); } }
  return el;
}
/** Makes the sticky's lines say `text`, touching only the lines that differ. Returns how many stayed. */
function mlApply(box, text) {
  const old = mlLines(box), neu = text ? text.split("\n").map(mlParse) : [];
  const a = old.map(l => l.text), b = neu.map(mlCanon), A = a.length, B = b.length;
  let pre = 0, suf = 0;
  while (pre < A && pre < B && a[pre] === b[pre]) pre++;
  while (suf < A - pre && suf < B - pre && a[A - 1 - suf] === b[B - 1 - suf]) suf++;
  const m = A - pre - suf, k = B - pre - suf, pairs = [];   // longest common lines in what's left
  if (m * k <= 1e6) {
    const L2 = Array.from({ length: m + 1 }, () => new Uint32Array(k + 1));
    for (let i = m - 1; i >= 0; i--) for (let j = k - 1; j >= 0; j--) L2[i][j] = a[pre + i] === b[pre + j] ? L2[i + 1][j + 1] + 1 : Math.max(L2[i + 1][j], L2[i][j + 1]);
    for (let i = 0, j = 0; i < m && j < k;) { if (a[pre + i] === b[pre + j]) pairs.push([pre + i++, pre + j++]); else if (L2[i + 1][j] >= L2[i][j + 1]) i++; else j++; }
  }
  const kept = pre + suf + pairs.length;
  let i = pre, j = pre, last = pre ? old[pre - 1].el : null;
  const put = p => { const d = mlSetLine(document.createElement("div"), p); if (last) last.after(d); else box.prepend(d); last = d; };
  pairs.concat([[A - suf, B - suf]]).forEach(([pi, pj]) => {
    // same text in this gap (a tick, a move) goes to the same line; then the others, in order
    const gone = old.slice(i, pi), words = l => parseText(l.text);
    const want = neu.slice(j, pj).map(p => ({ p, o: null }));
    want.forEach(w => { const x = gone.findIndex(o => o && w.p.text && words(o) === w.p.text); if (x >= 0) { w.o = gone[x]; gone[x] = null; } });
    want.forEach(w => { if (!w.o) { const x = gone.findIndex(Boolean); if (x >= 0 && gone.filter(Boolean).length) { w.o = gone[x]; gone[x] = null; } } });
    want.forEach(w => {
      if (!w.o) { put(w.p); return; }
      mlSetLine(w.o.el, w.p);
      if (last && last.compareDocumentPosition(w.o.el) & Node.DOCUMENT_POSITION_PRECEDING) last.after(w.o.el);
      last = w.o.el;
    });
    gone.forEach(o => o && o.el.remove());
    if (pi < A) last = old[pi].el;
    i = pi + 1; j = pj + 1;
  });
  return kept;
}
const parseText = x => mlParse(x).text;
/** Both sides changed: nothing is dropped, the widget's new lines are added under the sticky's. */
function mlMerge(box, text, base) {
  const have = new Set([...mlLines(box).map(l => l.text), ...(base || "").split("\n").map(x => mlCanon(mlParse(x)))]);
  const words = new Set([...have].map(parseText));
  const more = text.split("\n").map(mlParse).filter(p => p.text && !words.has(p.text));
  while (more.length && box.lastElementChild && !box.lastElementChild.querySelector("img") && !box.lastElementChild.textContent.trim()) box.lastElementChild.remove();
  more.forEach(p => box.appendChild(mlSetLine(document.createElement("div"), p)));
}
function mlStore(s, box) {
  ensureLids(box);
  s.html = box.innerHTML === "<div><br></div>" ? "" : box.innerHTML;
  s.dues = [...box.querySelectorAll("div.t[data-at]:not([data-done])")].map(l => +l.dataset.at);
  s.updated = Date.now();
  if (cur >= 0 && curS() === s) { body.innerHTML = s.html || "<div><br></div>"; normalize(); refreshTasks(); updateChrome(); }
}
/** The sticky changed: write it to the widget (the Mac app refuses if the widget changed meanwhile). */
function mlPush() {
  const l = S && S.mylaunch; if (!l || !mlInstalled) return;
  const s = S.stickies.find(x => x.id === l.id);
  const n = s ? mlRender(mlBox(s)) : "";
  if (!s) delete S.mylaunch;                      // archived or deleted: its text leaves the widget too
  else if (n === l.n) return;
  const was = l.w;
  l.w = l.n = n; mlText = n;
  if (was !== n) mlWait = mlWait === null ? was || "" : mlWait;
  if (was !== n) post({ type: "myLaunchWrite", text: n, was });
}
/** The widget's text, at start and each time it changes. */
function myLaunch(installed, text, rejected) {
  mlInstalled = !!installed;
  if (text !== null) mlText = text;
  const l = S && S.mylaunch; if (!l || !mlInstalled) return;
  if (text === null) { mlPush(); return; }        // MyLaunch was reset, not emptied by you: the sticky stays
  const s = S.stickies.find(x => x.id === l.id);
  if (!s) return;
  if (text === l.w && !rejected) { mlWait = null; mlPush(); return; }
  const base = mlWait !== null ? mlWait : rejected ? "" : l.w, clash = rejected || mlWait !== null;
  mlWait = null;
  if (cur >= 0 && curS() === s) flushBody();
  const box = mlBox(s), n = mlRender(box);
  if (clash || n !== l.n) { mlMerge(box, text, base); l.n = null; }   // null: send the result back
  else {
    const copy = Object.assign(clone(s), { id: uid(), archivedAt: Date.now(), pinned: false, dues: [] });
    const lines = n.split("\n").filter(Boolean).length, keptLines = mlApply(box, text);
    // emptied or fully replaced from the widget, in one go: the old version waits in Archived
    if (lines && (!text.trim() || (lines > 1 && !keptLines))) {
      const c = mlBox(copy); c.querySelectorAll("[data-lid]").forEach(x => x.removeAttribute("data-lid")); copy.html = c.innerHTML;
      S.archived.unshift(copy);
    }
    l.n = mlRender(box);                          // agreed: what the widget wrote isn't rewritten under your fingers
  }
  l.w = text;
  mlStore(s, box); save(); layout();
}
function mlLink(id) {
  if (cur >= 0) flushBody();
  const old = S.mylaunch, s = S.stickies.find(x => x.id === id && !x.ro);
  if (old && old.id === (s && s.id)) return;
  delete S.mylaunch; mlWait = null;
  if (!s) { if (old) { post({ type: "myLaunchWrite", text: "", was: old.w }); mlText = ""; } saveNow(); return; }
  if (!old && mlText.trim()) { const box = mlBox(s); mlMerge(box, mlText, ""); mlStore(s, box); } // what was in the widget joins the sticky
  S.mylaunch = { id: s.id, w: mlText, n: null };
  saveNow(); layout();
}

/* ───────────────────────── sync now button ───────────────────────── */
/* ───────────────────────── MyLaunch's Rebord widgets ─────────────────────────
   The widgets show a copy of the notes (the Mac app seals it); ticks, new tasks and "open" come back here. */
const wgSeen = new Map();          // note id -> { html, lines }: only the notes that changed are read again
let wgLast = null;
function wgLines(s) {
  const hit = wgSeen.get(s.id);
  if (hit && hit.html === s.html) return hit.lines;
  const box = document.createElement("template"); // inert: reading a note never loads its photos
  box.innerHTML = s.html || "";
  const isOpen = cur >= 0 && curS() === s;
  if (!s.ro && !isOpen && [...box.content.children].some(l => l.matches("div.t:not([data-lid])"))) {
    const d = mlBox(s); ensureLids(d); s.html = d.innerHTML; box.innerHTML = s.html;   // a tick needs to name its line
  }
  const lines = mlLines(box.content).map(({ el }) => {
    const kind = el.classList.contains("t") ? "t" : el.classList.contains("b") ? (el.dataset.n ? "n" : "b") : "";
    const o = { kind, text: mlClean(el.textContent).replace(/\s+/g, " ").trim() };
    if (kind === "t") { o.id = el.dataset.lid || ""; o.done = !!el.dataset.done; if (el.dataset.at) o.at = +el.dataset.at; }
    return o;
  }).filter(o => o.text);
  wgSeen.set(s.id, { html: s.html, lines });
  return lines;
}
function wgPush() {
  if (!S) return;
  const on = S.settings.myLaunchWidgets !== false;
  if (wgSeen.size > S.stickies.length) { const ids = new Set(S.stickies.map(s => s.id)); for (const id of wgSeen.keys()) if (!ids.has(id)) wgSeen.delete(id); }
  const json = on ? JSON.stringify({ v: 1, notes: S.stickies.map(s => ({ id: s.id, name: s.name, color: s.c, ro: !!s.ro, updated: s.updated || 0, lines: wgLines(s) })) }) : null;
  if (json === wgLast && json !== null) return;
  wgLast = json;
  post({ type: "widgetNotes", json });
}
function wgAction(a) {
  if (a.op === "new") { addSticky(); return; }
  if (a.op === "link") {                          // "Link Rebord" in MyLaunch, or a widget chosen from here
    wgLast = null;
    if (S.settings.myLaunchWidgets === false) setSetting("myLaunchWidgets", true);
    wgPush(); return;
  }
  const i = S.stickies.findIndex(x => x.id === a.note), s = S.stickies[i];
  if (!s) return;
  if (a.op === "open") { open(i, "sticky", !s.ro); return; }
  if (s.ro) return;                               // Apple Notes shown with #rebord are never changed
  if (cur === i) flushBody();
  const box = mlBox(s);
  if (a.op === "toggle") {
    const l = [...box.children].find(x => x.classList.contains("t") && x.dataset.lid === a.line);
    if (!l || !!l.dataset.done === !!a.done) return;
    if (a.done) l.dataset.done = "1"; else delete l.dataset.done;
  } else if (a.op === "add") {
    const text = String(a.text || "").replace(/\s+/g, " ").trim().slice(0, 500);
    if (!text) return;
    const last = box.lastElementChild;            // the empty line a note ends with is reused
    const el = last && !last.querySelector("img") && !last.textContent.trim() ? last : box.appendChild(document.createElement("div"));
    mlSetLine(el, { cls: "t", done: false, text });
  } else return;
  mlStore(s, box); save(); layout();
}

let syncInfo = { on: false, syncing: false, error: "" }, syncDoneT = null;
function drawSyncButton() {
  const b = $("bSync");
  const on = !!(S && ((S.settings.sync && S.settings.sync.on) || (S.settings.tagged && S.settings.tagged.on)));
  b.hidden = !on;
  b.classList.toggle("busy", !!syncInfo.syncing);
  b.classList.toggle("err", !syncInfo.syncing && !!syncInfo.error);
  b.title = syncInfo.error && !syncInfo.syncing ? t("Sync failed. Click to try again.") : syncInfo.syncing ? t("Syncing…") : t("Sync now");
}
$("bSync").addEventListener("mousedown", e => e.preventDefault());
$("bSync").addEventListener("click", () => {
  if (syncInfo.syncing) return;
  if (cur >= 0) flushBody();
  syncInfo.syncing = true; drawSyncButton();
  post({ type: "syncNow" });
});
function syncStatus(info) {
  const was = syncInfo.syncing;
  syncInfo = Object.assign(syncInfo, info || {});
  if (syncInfo.error) { clearTimeout(syncDoneT); $("bSync").classList.remove("done"); }
  drawSyncButton();
  if (was && !syncInfo.syncing && !syncInfo.error) {
    const b = $("bSync");
    clearTimeout(syncDoneT); b.classList.remove("done"); void b.offsetWidth; b.classList.add("done");
    syncDoneT = setTimeout(() => b.classList.remove("done"), 1400);
  }
}

/* ───────────────────────── tutorial ─────────────────────────
   The tutorial window (native, MyLaunch's system) asks for each step; the notes get ready and say where
   the real elements are, so the light can fall on them. */
function tour(step) {
  if (step === "end") {
    tourMode = false; desk.classList.remove("tour");
    endPeek(); closeCard(); reportRects(true);
    return;
  }
  tourMode = true; desk.classList.add("tour");
  if (["note", "tasks", "voice"].includes(step)) {
    endPeek();
    if (cur < 0) { let i = S.stickies.findIndex(x => x.id === S.last); open(i < 0 ? 0 : i, "sticky", false); }
  } else {
    closeCard();
    if (step === "names") { if (!peeking) startPeek(0); }
    else endPeek();
  }
  setTimeout(() => post({ type: "tourRects", rects: tourRects() }), step === "names" ? 260 : 60);
}
function tourRects() {
  const g = G, r = {};
  const thick = 14;
  if (g.vertical) r.pills = [g.side === "right" ? g.W - g.edge - thick : g.edge, g.start, thick, g.Gn];
  else r.pills = [g.start, g.side === "top" ? g.edge : g.H - g.edge - thick, g.Gn, thick];
  const btns = [...peek.querySelectorAll("button")];
  if (btns.length) {
    let u = null;
    btns.forEach(b => { const q = b.getBoundingClientRect(); u = u ? [Math.min(u[0], q.left), Math.min(u[1], q.top), Math.max(u[2], q.right), Math.max(u[3], q.bottom)] : [q.left, q.top, q.right, q.bottom]; });
    if (g.side === "right") u[2] = Math.min(u[2], g.W);
    r.peek = [u[0], u[1], u[2] - u[0], u[3] - u[1]];
  }
  const c = cardBox();
  r.card = [c.x, c.y, c.w, c.h];
  r.tools = [c.x + 10, c.y + 38, Math.min(c.w - 20, 330), 30];
  r.mic = [c.x + c.w - 16 - 32, c.y + c.h - 11 - 32, 32, 32];
  return r;
}

/* ───────────────────────── settings ───────────────────────── */
function setSetting(k, v) {
  S.settings[k] = v;
  if (k === "theme" || k === "font") applyLook();
  layout(); save();
}

/* ───────────────────────── native bridge ───────────────────────── */
window.R = {
  boot,
  syncPull,
  syncStatus,
  notesTagged,
  myLaunch,
  syncNow() { lastSent = {}; schedulePush(true); },
  insets(i) { I = Object.assign({ top: 0, bottom: 0, left: 0, right: 0 }, i); if (S) layout(); },
  pointer(x, y, b) { onPointer(x, y, b); },
  outsideClick() {
    if (tourMode) return;
    if (cur >= 0 && !curS().pinned && !drag) closeCard();
  },
  dictation(text, state) {
    if (text !== null && dict.span) dict.span.textContent = dict.span.dataset.pre + text;
    if (state === "live") { $("mic").classList.add("live"); }
    else if (state === "final" || state === "idle") { if (dict.live) finishDictation(); }
    else if (state === "denied") { finishDictation(); toast(t("Allow Microphone and Speech Recognition in System Settings")); }
    else if (state === "unavailable") { finishDictation(); toast(t("Voice isn't available right now")); }
  },
  command(c) {
    if (!S) return;
    switch (c.type) {
      case "toggleLast": {
        if (cur >= 0) { closeCard(); break; }
        let i = S.stickies.findIndex(s => s.id === S.last); if (i < 0) i = 0;
        open(i, "sticky", true); break;
      }
      case "voiceStart": {
        if (cur < 0) { let i = S.stickies.findIndex(s => s.id === S.last); if (i < 0) i = 0; open(i, "sticky", true); }
        else takeKeyboard(document.activeElement !== body);
        if (!dict.live) startDictation();
        break;
      }
      case "hideAll":
        hiddenAll = !!c.on;
        if (hiddenAll) { closeCard(); endPeek(); }
        desk.classList.toggle("hidden", hiddenAll);
        reportRects(true); break;
      case "newSticky": addSticky(); break;
      case "linkMyLaunch": mlLink(c.id); break;
      case "widgetActions": (c.actions || []).forEach(wgAction); break;
      case "unignoreNotes": S.ignoredNotes = []; save(); post({ type: "syncNow" }); break;
      case "tour": tour(c.step); break;
      case "resetSettings":
        S.settings = clone(DEFAULTS);
        applyLook(); lastSent = {}; layout(); save();
        break;
      case "set": setSetting(c.key, c.value); if (c.key === "sync") { lastSent = {}; schedulePush(true); } break;
      case "setShortcut": S.settings.shortcuts[c.id] = c.value; save(); break;
      case "open": {
        const i = S.stickies.findIndex(s => s.id === c.id);
        if (i >= 0) open(i, "sticky", true);
        break;
      }
      case "restore": {
        const k = S.archived.findIndex(s => s.id === c.id); if (k < 0) break;
        const s = S.archived.splice(k, 1)[0]; delete s.archivedAt;
        S.stickies.push(s); save(); layout();
        if (c.open) open(S.stickies.length - 1, "sticky", true);
        break;
      }
      case "deleteStickies":
      case "archiveStickies": {
        const ids = new Set(c.ids || []);
        if (cur >= 0 && ids.has(curS().id)) closeCard();
        const keep = [];
        S.stickies.forEach(n => {
          if (!ids.has(n.id)) { keep.push(n); return; }
          if (c.type === "archiveStickies") { n.archivedAt = Date.now(); S.archived.unshift(n); }
        });
        S.stickies = keep;
        if (!S.stickies.length) S.stickies.push(newSticky(t("Quick"), "#F0B43C"));
        if (cur >= 0) cur = S.stickies.indexOf(S.stickies.find(n => n.id === S.last));
        save(); layout();
        break;
      }
      case "deleteArchived": {
        const k = S.archived.findIndex(s => s.id === c.id); if (k >= 0) { S.archived.splice(k, 1); save(); }
        break;
      }
      case "reorder": {
        const s = S.stickies.splice(c.from, 1)[0]; S.stickies.splice(c.to, 0, s); save(); layout(); break;
      }
    }
  }
};
addEventListener("resize", () => { if (S) layout(); });
// the language changed: redraw what's built in code (names, menus, the open note)
addEventListener("langchange", () => {
  document.documentElement.style.setProperty("--due-label", JSON.stringify(t("Due")));
  if (!S) return;
  closePop();
  if (cur >= 0) { $("bPin").title = curS().pinned ? t("Unpin") : t("Pin it open"); resetDelete(); }
  layout();
});

// in a plain browser (no Mac app around it), show a working demo
if (!window.webkit || !window.webkit.messageHandlers) {
  setTimeout(() => {
    if (S) return;
    boot(null);
    document.documentElement.style.background = "#1a1030";
    addEventListener("mousemove", e => onPointer(e.clientX, e.clientY, e.buttons));
    addEventListener("mousedown", e => onPointer(e.clientX, e.clientY, 1));
    addEventListener("mouseup", e => onPointer(e.clientX, e.clientY, 0));
  }, 300);
}
})();
