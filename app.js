/* New Monis Bakery - Production & Stock Transfer PWA (v2)
   Works offline: entries are kept on the phone and synced automatically.
   Back end: Supabase (Auth + Postgres functions in supabase_setup.sql). */
"use strict";

// ================================================================ config & storage
const LS = {
  get(k, d) { try { const v = localStorage.getItem("nm2_" + k); return v == null ? d : JSON.parse(v); } catch (_) { return d; } },
  set(k, v) { try { localStorage.setItem("nm2_" + k, JSON.stringify(v)); return true; } catch (_) { return false; } },
  del(k) { try { localStorage.removeItem("nm2_" + k); } catch (_) {} },
};
function cfg() {
  const file = window.NM_CONFIG || {};
  const over = LS.get("cfg", {});
  return {
    url: (file.SUPABASE_URL || over.url || "").replace(/\/+$/, ""),
    key: file.SUPABASE_KEY || over.key || "",
    emailBase: file.STAFF_EMAIL_BASE || over.emailBase || "",
  };
}
const configured = () => { const c = cfg(); return !!(c.url && c.key && c.emailBase); };
function usernameToEmail(u) {
  u = String(u || "").trim().toLowerCase();
  if (u.includes("@")) return u;
  const [local, domain] = cfg().emailBase.split("@");
  return `${local}+${u}@${domain}`;
}

// ================================================================ labels
const $app = document.getElementById("app");
const LOC = {
  BAKERY: ["Bakery", "බේකරිය"],
  PRODUCTION: ["Production Store (Main Store)", "නිෂ්පාදන ගබඩාව (ප්‍රධාන ගබඩාව)"],
  MINI: ["Mini Store", "කුඩා ගබඩාව"],
  SHOP: ["Main Shop", "ප්‍රධාන සාප්පුව"],
  TRANSIT: ["In transit to Shop", "සාප්පුවට යමින්"],
  LOSS: ["Written off", "අලාභ ලෙස සටහන් කළ"],
  RETURNS: ["Returns (expired / damaged)", "ආපසු (කල් ඉකුත් / හානි)"],
};
const REASON = { UNSOLD: ["Unsold", "නොවිකුණුණු"], EXPIRED: ["Expired", "කල් ඉකුත්"], DAMAGED: ["Damaged", "හානි වූ"] };
const isBranch = (code) => branches(true).some((b) => b.code === code);
const billKind = (bill) => String(bill || "").slice(0, 2);
const MOVES = {
  PRODUCTION: { title: ["Production intake", "නිෂ්පාදන ඇතුළත් කිරීම"], from: "BAKERY", to: "PRODUCTION",
                qty: ["Finished pieces received", "ලැබුණු නිමි කෑලි ගණන"], roles: ["STOREKEEPER", "ADMIN"] },
  TRANSFER:   { title: ["Send to Mini Store", "කුඩා ගබඩාවට යැවීම"], from: "PRODUCTION", to: "MINI",
                qty: ["Quantity sent", "යවන ප්‍රමාණය"], roles: ["STOREKEEPER", "ADMIN"] },
  COLLECTION: { title: ["Collect for Main Shop", "ප්‍රධාන සාප්පුවට ලබා ගැනීම"], from: "MINI", to: "SHOP",
                qty: ["Quantity physically collected", "ගණන් කර ගත් සැබෑ ප්‍රමාණය"], roles: ["MANAGER", "ADMIN"], note: true },
  DISPATCH:   { title: ["Send directly to Main Shop", "කෙලින්ම ප්‍රධාන සාප්පුවට යැවීම"], from: "PRODUCTION", to: "TRANSIT",
                qty: ["Quantity sent", "යවන ප්‍රමාණය"], roles: ["STOREKEEPER", "MANAGER", "ADMIN"] },
  RECEIPT:    { title: ["Receive delivery (Shop / Branch)", "භාණ්ඩ භාරගැනීම (සාප්පුව / ශාඛාව)"], from: "TRANSIT", to: "SHOP", roles: ["MANAGER", "CASHIER", "ADMIN"] },
  BRANCH:     { title: ["Send to Branch (bill)", "ශාඛාවට යැවීම (බිල්පත)"], from: "PRODUCTION", to: "TRANSIT", roles: ["STOREKEEPER"] },
  ADJUST:     { title: ["Admin adjustment", "පරිපාලක සංශෝධනය"], from: "TRANSIT", to: "PRODUCTION", roles: [] },
};
const ROLE = { PENDING: ["Waiting for approval", "අනුමැතිය බලාපොරොත්තුවෙන්"], STOREKEEPER: ["Storekeeper", "ගබඩා භාරකරු"], CASHIER: ["Cashier", "මුදල් අයකැමි"],
               MANAGER: ["Manager", "කළමනාකරු"], ADMIN: ["Owner / Admin", "හිමිකරු / පරිපාලක"] };
const STATUS = {
  pending:   ["Pending – will sync", "සමමුහුර්ත වීමට ඇත"],
  synced:    ["Synced ✓", "සමමුහුර්තයි ✓"],
  review:    ["Needs attention – Admin review", "අවධානය අවශ්‍යයි – පරිපාලක සමාලෝචනය"],
  attention: ["Needs attention", "අවධානය අවශ්‍යයි"],
  cancelled: ["Cancelled by Admin", "පරිපාලක විසින් අවලංගු කළා"],
};

// ================================================================ utils
const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const bi = (p) => `${esc(p[0])}<span class="si">${esc(p[1])}</span>`;
const pname = (p) => `<b>${esc(p.name_si)}</b> / ${esc(p.name_en)}`;
function uuid() {
  if (crypto.randomUUID) return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16)); b[6] = (b[6] & 15) | 64; b[8] = (b[8] & 63) | 128;
  const h = Array.from(b, (x) => x.toString(16).padStart(2, "0")).join("");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}
const LKFMT = new Intl.DateTimeFormat("en-GB", { timeZone: "Asia/Colombo", year: "numeric", month: "2-digit", day: "2-digit",
  hour: "2-digit", minute: "2-digit", second: "2-digit", hourCycle: "h23" });
function lkTime(d) { // "YYYY-MM-DD HH:MM:SS" in Sri Lanka time
  const p = Object.fromEntries(LKFMT.formatToParts(new Date(d)).map((x) => [x.type, x.value]));
  return `${p.year}-${p.month}-${p.day} ${p.hour}:${p.minute}:${p.second}`;
}
const APP_VERSION = "2.19.0";
const todayLk = () => lkTime(Date.now()).slice(0, 10);
let toastTimer;
function toast(msg, kind = "info", ms = 3500) {
  const t = document.getElementById("toast"); t.className = kind; t.textContent = msg;
  clearTimeout(toastTimer); toastTimer = setTimeout(() => (t.className = ""), ms);
}

// ================================================================ Supabase client (fetch only)
class NetError extends Error { constructor(m) { super(m); this.network = true; } }
class AuthError extends Error { constructor(m) { super(m); this.auth = true; } }
class ApiError extends Error { constructor(m, status) { super(m); this.status = status; } }

async function http(path, opts = {}, timeoutMs = 15000) {
  const c = cfg();
  const ctl = new AbortController(); const tm = setTimeout(() => ctl.abort(), timeoutMs);
  let res;
  try {
    res = await fetch(c.url + path, { ...opts, signal: ctl.signal,
      headers: { apikey: c.key, "Content-Type": "application/json", ...(opts.headers || {}) } });
  } catch (_) { throw new NetError("No internet connection"); }
  finally { clearTimeout(tm); }
  let data = null; try { data = await res.json(); } catch (_) {}
  return { res, data };
}
const session = () => LS.get("session", null);
function saveSession(s) {
  LS.set("session", { access_token: s.access_token, refresh_token: s.refresh_token,
    expires_at: s.expires_at || Math.floor(Date.now() / 1000) + (s.expires_in || 3600), user_id: s.user && s.user.id });
}
function authMsg(d) {
  const m = (d && (d.msg || d.error_description || d.message || d.error)) || "Sign-in failed";
  if (/invalid login credentials/i.test(m)) return "Wrong username or password / පරිශීලක නාමය හෝ මුරපදය වැරදියි";
  if (/already registered|already exists/i.test(m)) return "That username is already taken";
  return m;
}
async function signIn(username, password) {
  const { res, data } = await http("/auth/v1/token?grant_type=password", { method: "POST",
    body: JSON.stringify({ email: usernameToEmail(username), password }) });
  if (!res.ok) throw new ApiError(authMsg(data), res.status);
  saveSession(data);
}
async function signUp(username, fullName, password) {
  const { res, data } = await http("/auth/v1/signup", { method: "POST",
    body: JSON.stringify({ email: usernameToEmail(username), password, data: { username: username.trim().toLowerCase(), full_name: fullName } }) });
  if (!res.ok) throw new ApiError(authMsg(data), res.status);
  if (!data.access_token) throw new ApiError("Account created, but email confirmation is ON in Supabase. Turn off 'Confirm email' (see setup guide), then sign in.");
  saveSession(data);
}
let refreshing = null;
async function refreshSession() {
  const s = session(); if (!s) throw new AuthError("Please sign in");
  if (!refreshing) refreshing = (async () => {
    const { res, data } = await http("/auth/v1/token?grant_type=refresh_token", { method: "POST",
      body: JSON.stringify({ refresh_token: s.refresh_token }) });
    if (!res.ok) { if (res.status >= 500) throw new NetError("Server busy"); throw new AuthError("Please sign in again"); }
    saveSession(data);
  })().finally(() => (refreshing = null));
  return refreshing;
}
async function rpc(fn, p = {}) {
  let s = session(); if (!s) throw new AuthError("Please sign in");
  if (s.expires_at && s.expires_at - 60 < Date.now() / 1000) { await refreshSession(); s = session(); }
  const call = () => http("/rest/v1/rpc/" + fn, { method: "POST", headers: { Authorization: "Bearer " + session().access_token },
    body: JSON.stringify({ p }) });
  let { res, data } = await call();
  if (res.status === 401) { await refreshSession(); ({ res, data } = await call()); }
  if (res.status === 401) throw new AuthError("Please sign in again");
  if (!res.ok) {
    const m = (data && (data.message || data.msg)) || "Server error " + res.status;
    if (res.status >= 500) throw new NetError(m);
    if (/^NOT_SIGNED_IN/.test(m)) throw new AuthError("Please sign in again");
    const err = new ApiError(m.replace(/^[A-Z_]+: /, ""), res.status); const cm = /^([A-Z_]+): /.exec(m); err.code = cm && cm[1];
    throw err;
  }
  return data;
}

// ================================================================ app state
const S = {
  boot: LS.get("boot", null),            // last data from server: me, products, balances, ...
  queue: LS.get("queue", []),            // entries saved on this phone
  online: navigator.onLine,
  syncing: false,
  needSignIn: false,
};
const me = () => S.boot && S.boot.me;
const saveQueue = () => { if (!LS.set("queue", S.queue)) toast("Phone storage is full - entries may not be kept!", "bad", 8000); };
const products = () => ((S.boot && S.boot.products) || []).filter((p) => p.active);
const productByBarcode = (code) => products().find((p) => p.barcode === String(code).trim());
const productById = (id) => ((S.boot && S.boot.products) || []).find((p) => p.id === id);

function effect(entry) {
  const m = MOVES[entry.type]; let to = m.to;
  if (entry.type === "RECEIPT") to = entry.destination || "SHOP";
  const from = entry.type === "DISPATCH" ? entry.source || "PRODUCTION" : m.from;
  return { from: from === "BAKERY" ? null : from, to };
}
const branches = (all) => ((S.boot && S.boot.branches) || []).filter((b) => all || b.active);
function syncLocs() { branches(true).forEach((b) => (LOC[b.code] = [b.name_en, b.name_si])); }
function setBoot(b) {
  b.fetched_at = Date.now(); S.boot = b; LS.set("boot", b); syncLocs();
  // after the Admin's master reset, entries kept on this phone from before it are removed
  if (b.reset_at && LS.get("reset_at", null) !== b.reset_at) {
    const cut = Date.parse(b.reset_at);
    const before = S.queue.length; S.queue = S.queue.filter((e) => Date.parse(e.saved_at) > cut);
    if (S.queue.length !== before) { saveQueue(); toast("The Admin reset the stock – old entries on this phone were cleared", "info", 7000); }
    LS.set("reset_at", b.reset_at);
  }
}
const titleOf = (e) => (e.type === "DISPATCH" && billKind(e.bill_no) === "RT" ? ["Return to Main Shop (bill)", "ප්‍රධාන සාප්පුවට ආපසු (බිල්පත)"]
  : e.type === "DISPATCH" && billKind(e.bill_no) === "TR" ? ["Branch to branch (bill)", "ශාඛාවෙන් ශාඛාවට (බිල්පත)"]
  : e.type === "DISPATCH" && e.destination && e.destination !== "SHOP" ? MOVES.BRANCH.title : MOVES[e.type].title);
// Balances = last server balances + entries on this phone that have not synced yet.
function projectedBalances() {
  const b = JSON.parse(JSON.stringify((S.boot && S.boot.balances) || {}));
  for (const e of S.queue) {
    if (e.status !== "pending") continue;
    const { from, to } = effect(e);
    for (const it of e.items) {
      const k = String(it.product_id); b[k] = b[k] || { PRODUCTION: 0, MINI: 0, SHOP: 0, TRANSIT: 0 };
      if (from) b[k][from] = (b[k][from] || 0) - it.qty; b[k][to] = (b[k][to] || 0) + it.qty;
    }
  }
  return b;
}
const pendingCount = () => S.queue.filter((e) => e.status === "pending").length;
const attentionCount = () => S.queue.filter((e) => e.status === "attention" || e.status === "review").length;

async function refreshBoot() {
  const b = await rpc("app_bootstrap", {});
  b.fetched_at = Date.now();
  setBoot(b);
  return b;
}

// ================================================================ sync engine
async function syncEntry(e) {
  e.tries = (e.tries || 0) + 1; e.last_try = Date.now();
  let r;
  try {
    r = await rpc("post_movement", { request_id: e.rid, type: e.type, note: e.note, saved_at: e.saved_at,
      offline: !!e.offline, bill_no: e.bill_no, received_by: e.received_by,
      destination: e.type === "DISPATCH" ? e.destination || "SHOP" : undefined, source: e.type === "DISPATCH" ? e.source || "PRODUCTION" : undefined, driver: e.driver, vehicle: e.vehicle, preset_name: e.preset_name,
      items: e.items.map((i) => ({ product_id: i.product_id, qty: i.qty })),
      reasons: e.type === "DISPATCH" && e.items.some((i) => i.reason) ? e.items.map((i) => ({ product_id: i.product_id, reason: i.reason })) : undefined,
      batches: (e.type === "TRANSFER" || e.type === "PRODUCTION" || e.type === "DISPATCH") && e.items.some((i) => i.batch_no)
        ? (e.type === "DISPATCH" ? e.items.filter((i) => i.batch_no) : e.items).map((i) => ({ product_id: i.product_id, batch_no: i.batch_no, mfd: i.mfd, exp: i.exp, rack_size: i.rack_size, packets: i.packets, produced_by: i.produced_by })) : undefined });
  } catch (err) {
    if (err.network) { e.offline = true; e.message = "Waiting for internet"; return "net"; }
    if (err.auth) { S.needSignIn = true; e.message = "Sign in again to sync"; return "auth"; }
    if (err.code === "WAIT") { e.message = err.message; return "wait"; }
    e.status = "attention"; e.message = err.message; return "done";
  }
  if (r.status === "REJECTED") {
    e.status = "attention"; e.shortages = r.shortages;
    e.message = "Not enough stock: " + r.shortages.map((x) => `${x.name_en} requested ${x.requested}, available ${x.available}`).join("; ");
    return "done";
  }
  e.movement = r.movement; e.duplicate = !!r.duplicate; e.synced_at = Date.now(); e.shortages = r.shortages || null;
  if (r.status === "POSTED") {
    e.status = "synced"; e.message = r.duplicate ? "Already on server – counted once" : "";
    // apply to cached balances at once, so the screen is right before the next refresh
    const bal = (S.boot && S.boot.balances) || {}; const { from, to } = effect(e);
    if (!r.duplicate) for (const it of r.movement.items) {
      const k = String(it.product_id); bal[k] = bal[k] || { PRODUCTION: 0, MINI: 0, SHOP: 0, TRANSIT: 0 };
      if (from) bal[k][from] = (bal[k][from] || 0) - it.qty; bal[k][to] = (bal[k][to] || 0) + it.qty;
    }
  } else if (r.status === "REVIEW") {
    e.status = "review";
    e.message = "Stock was already used by another device. Kept for Admin review – not added to balances. " + (r.movement.review_reason || "");
  } else if (r.status === "CANCELLED") {
    e.status = "cancelled"; e.message = "Cancelled by Admin";
  }
  return "done";
}

// Only one sync runs at a time; a request during a sync makes it go round once more.
function syncAll() {
  if (!configured()) return Promise.resolve();
  if (S.syncing) { S.again = true; return S.syncPromise; }
  S.syncing = true;
  S.syncPromise = (async () => {
    try { do { S.again = false; await syncOnce(); } while (S.again); }
    finally { S.syncing = false; renderNet(); }
  })();
  return S.syncPromise;
}
async function syncOnce() {
  const run = async () => {
    S.queue = LS.get("queue", S.queue); // another tab may have changed it
    const uid = session() && session().user_id;
    let changed = false;
    for (const e of S.queue) {
      if (e.status !== "pending" || e.user_id !== uid) continue;
      const out = await syncEntry(e); changed = true; saveQueue();
      if (out === "net" || out === "auth") break;
    }
    if (navigator.onLine && session() && !S.needSignIn) {
      try { await refreshBoot(); S.online = true; changed = true; }
      catch (err) { if (err.network) S.online = false; if (err.auth) S.needSignIn = true; }
    }
    if (changed) onDataChanged();
  };
  if (navigator.locks) await navigator.locks.request("nm-sync", run); else await run();
}
window.addEventListener("online", () => { S.online = true; renderNet(); syncAll(); });
window.addEventListener("offline", () => { S.online = false; renderNet(); });
document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible") syncAll(); });
setInterval(() => { if (document.visibilityState === "visible") syncAll(); }, 15000);

function renderNet() {
  const n = document.getElementById("netbar"); const p = pendingCount(); const a = attentionCount();
  if (S.needSignIn && p) { n.className = "netbar bad"; n.innerHTML = `${p} entr${p > 1 ? "ies" : "y"} waiting – please sign in again to sync`; }
  else if (!navigator.onLine || !S.online) { n.className = "netbar off"; n.innerHTML = `📴 Offline – saving on this phone${p ? ` · ${p} pending` : ""}<br><span class="small">අන්තර්ජාලය නැත – දුරකථනයේ සුරැකේ</span>`; }
  else if (p) { n.className = "netbar wait"; n.innerHTML = `⏳ ${p} pending – syncing… / සමමුහුර්ත වෙමින්`; }
  else if (a) { n.className = "netbar bad"; n.innerHTML = `⚠ ${a} entr${a > 1 ? "ies need" : "y needs"} attention – open "My entries"`; }
  else { n.className = "netbar"; n.innerHTML = ""; }
}
let onDataChanged = () => { renderNet(); };

// ================================================================ auth screens
function renderWho() {
  const w = document.getElementById("whoami"); const u = me();
  if (!u || !session()) { w.innerHTML = ""; return; }
  w.innerHTML = `${esc(u.full_name)}<br><span class="small">${esc(ROLE[u.role][0])}</span> <button id="btnOut">Sign out</button>`;
  document.getElementById("btnOut").onclick = signOut;
}
function signOut() {
  const mine = S.queue.filter((e) => e.status === "pending" && e.user_id === (session() || {}).user_id).length;
  if (mine && !document.getElementById("confirmOut")) {
    $app.insertAdjacentHTML("afterbegin", `<div class="card" id="confirmOut" style="background:#fde3e1"><b>${mine} of your entries have not synced yet.</b>
      They stay on this phone and will sync when you sign in again.<br><button class="danger block" id="outYes">Sign out anyway</button></div>`);
    document.getElementById("outYes").onclick = doSignOut; window.scrollTo(0, 0); return;
  }
  doSignOut();
}
function doSignOut() {
  stopCamera();
  const s = session();
  if (s && navigator.onLine) http("/auth/v1/logout", { method: "POST", headers: { Authorization: "Bearer " + s.access_token } }).catch(() => {});
  LS.del("session"); S.boot = null; LS.del("boot"); S.needSignIn = false;
  location.hash = ""; route();
}

function viewSetup() {
  const c = cfg();
  $app.innerHTML = `<div class="card"><h1>First-time setup<span class="si">පළමු සැකසුම</span></h1>
    <p class="small muted">Only needed if config.js was not filled in. Each phone that opens this link needs these once.</p>
    <form id="f"><label>Supabase Project URL</label><input name="url" value="${esc(c.url)}" placeholder="https://xxxx.supabase.co" required>
    <label>Publishable / anon key</label><input name="key" value="${esc(c.key)}" required>
    <label>Owner's Gmail (for staff usernames)</label><input name="emailBase" type="email" value="${esc(c.emailBase)}" placeholder="yourname@gmail.com" required>
    <button class="block">Save</button></form></div>`;
  const f = document.getElementById("f");
  f.onsubmit = (e) => { e.preventDefault(); LS.set("cfg", { url: f.url.value.trim(), key: f.key.value.trim(), emailBase: f.emailBase.value.trim() }); route(); };
}

function viewLogin(mode) {
  const signup = mode === "signup";
  $app.innerHTML = `<div class="card">
    <h1>${signup ? bi(["Create staff sign-in", "කාර්ය මණ්ඩල ගිණුමක් සාදන්න"]) : bi(["Sign in", "පුරන්න"])}</h1>
    ${!navigator.onLine ? `<p class="err">You are offline. Signing in needs internet the first time.</p>` : ""}
    <form id="f">
      ${signup ? `<label>Your full name / සම්පූර්ණ නම</label><input name="n" required maxlength="80">` : ""}
      <label>Username / පරිශීලක නාමය</label>
      <input name="u" autocomplete="username" autocapitalize="none" pattern="[A-Za-z0-9._\\-]{3,30}" title="3-30 letters or numbers, no spaces" required>
      <label>Password / මුරපදය</label><input name="p" type="password" minlength="6" autocomplete="${signup ? "new-password" : "current-password"}" required>
      <button class="block">${signup ? "Create / සාදන්න" : "Sign in / පුරන්න"}</button>
      <p id="err" class="err"></p>
    </form>
    <button class="block ghost" id="swap">${signup ? "I already have a sign-in" : "New staff member? Create your sign-in"}</button>
    ${signup ? `<p class="small muted">After you create it, the Admin must give you a role (Storekeeper or Manager). The very first account becomes the Admin.</p>` : ""}
  </div>`;
  const f = document.getElementById("f");
  document.getElementById("swap").onclick = () => viewLogin(signup ? "login" : "signup");
  f.onsubmit = async (e) => {
    e.preventDefault(); const btn = f.querySelector("button"); btn.disabled = true;
    try {
      if (signup) await signUp(f.u.value, f.n.value.trim(), f.p.value); else await signIn(f.u.value, f.p.value);
      S.needSignIn = false; await refreshBoot(); location.hash = "#home"; route(); syncAll();
    } catch (er) { document.getElementById("err").textContent = er.network ? "No internet – try again when online" : er.message; }
    finally { btn.disabled = false; }
  };
}

// ================================================================ router
function route() {
  stopCamera(); renderWho(); renderNet();
  if (!configured()) return viewSetup();
  if (!session() || !S.boot) return viewLogin("login");
  if (S.needSignIn) return viewLogin("login");
  const u = me();
  if (u.role === "PENDING") return viewPending();
  const [a, b] = (location.hash.slice(1) || "home").split("-");
  onDataChanged = () => { renderNet(); };
  if (navigator.onLine) setTimeout(syncAll, 0); // fresh balances from the server whenever a screen opens
  if (a === "move" && MOVES[b] && !["RECEIPT", "ADJUST", "BRANCH"].includes(b)) return viewMove(b);
  if (a === "branchbill" && ["STOREKEEPER", "MANAGER", "ADMIN"].includes(u.role)) return viewBranchBill();
  if (a === "branches" && ["STOREKEEPER", "ADMIN"].includes(u.role)) return viewBranches();
  if (a === "receive" && ["MANAGER", "CASHIER", "ADMIN"].includes(u.role)) return viewReceive();
  if (a === "labels" && ["STOREKEEPER", "ADMIN"].includes(u.role)) return viewLabels();
  if (a === "bags" && ["STOREKEEPER", "ADMIN"].includes(u.role)) return viewBags();
  if (a === "entries") return viewEntries();
  if (a === "void" && ["STOREKEEPER", "MANAGER", "CASHIER", "ADMIN"].includes(u.role)) return viewVoid(b);
  if (a === "additem" && (u.role === "STOREKEEPER" || u.role === "ADMIN")) return viewAddItem();
  if (a === "report" && u.role === "STOREKEEPER") return viewReport();
  if (a === "daily" && ["STOREKEEPER", "ADMIN"].includes(u.role)) return viewDaily();
  if (a === "admin" && u.role === "ADMIN") return viewAdmin(b || "report");
  return viewHome();
}
window.addEventListener("hashchange", route);

function viewPending() {
  $app.innerHTML = `<div class="card"><h1>${bi(["Waiting for approval", "අනුමැතිය බලාපොරොත්තුවෙන්"])}</h1>
    <p>Hello ${esc(me().full_name)}. Ask the Admin to open <b>Staff</b> and give you a role.</p>
    <button class="block" id="chk">Check again / නැවත පරීක්ෂා කරන්න</button></div>`;
  document.getElementById("chk").onclick = async () => {
    try { await refreshBoot(); route(); } catch (e) { toast(e.network ? "No internet" : e.message, "bad"); }
  };
}

// ================================================================ home
function balancesTable() {
  const b = projectedBalances(); const locs = ["PRODUCTION", "MINI", "SHOP", ...branches(false).map((x) => x.code), "TRANSIT",
    ...(me().role === "ADMIN" && Object.values(b).some((x) => x.RETURNS > 0) ? ["RETURNS"] : [])];
  return `<div class="scroll"><table>
    <tr><th>Product / භාණ්ඩය</th>${locs.map((l) => `<th class="n">${esc(LOC[l][0])}<span class="si">${esc(LOC[l][1])}</span></th>`).join("")}</tr>
    ${products().map((p) => `<tr><td>${pname(p)}<div class="small muted">${esc(p.barcode)}</div></td>
      ${locs.map((l) => `<td class="n"><b>${(b[p.id] || {})[l] ?? 0}</b></td>`).join("")}</tr>`).join("")}
  </table></div>
  <p class="small muted">Server balances as of ${S.boot.fetched_at ? esc(lkTime(S.boot.fetched_at)) : "—"} (Sri Lanka time)${pendingCount() ? ", plus entries pending on this phone" : ""}.</p>`;
}
function expiringCard() {
  const soon = lkTime(Date.now() + 2 * 864e5).slice(0, 10), today = todayLk();
  const list = ((S.boot && S.boot.prod_batches) || []).filter((b) => b.exp <= soon);
  if (!list.length) return "";
  return `<div class="card" style="border-left:6px solid var(--bad)"><b>⚠ Batches expiring soon / ඉක්මනින් කල් ඉකුත් වන කාණ්ඩ</b>
    ${list.slice(0, 12).map((b) => { const p = productById(b.product_id) || {}; return `<div class="small" style="padding:3px 0">${esc(p.name_si || "")} / ${esc(p.name_en || "")} · batch <b>${esc(b.batch_no)}</b> · EXP <b class="${b.exp < today ? "err" : ""}">${esc(b.exp)}</b>${b.exp < today ? " (expired / ඉකුත්)" : ""}</div>`; }).join("")}
    <p class="small muted">From production batches of the last 45 days.</p></div>`;
}
function viewHome() {
  const u = me(); const actions = [];
  if (u.role === "STOREKEEPER") actions.push(["#move-PRODUCTION", MOVES.PRODUCTION.title], ["#daily", DAILY], ["#bags", BAGS], ["#move-TRANSFER", MOVES.TRANSFER.title],
                                             ["#move-DISPATCH", MOVES.DISPATCH.title], ["#branchbill", MOVES.BRANCH.title],
                                             ["#branches", ["Branches & presets", "ශාඛා සහ ලැයිස්තු"]], ["#additem", ["Add new item", "අලුත් භාණ්ඩයක් එක් කරන්න"]], ["#labels", ["Barcode labels (A4)", "බාර්කෝඩ් ලේබල (A4)"]],
                                             ["#report", ["Stock report (view / print)", "තොග වාර්තාව (බැලීම / මුද්‍රණය)"]]);
  if (u.role === "MANAGER") actions.push(["#move-COLLECTION", MOVES.COLLECTION.title], ["#move-DISPATCH", MOVES.DISPATCH.title],
                                         ["#branchbill", u.location && isBranch(u.location)
                                           ? [`Send / return from ${LOC[u.location][0]} (bill)`, `${LOC[u.location][1]} සිට යැවීම / ආපසු (බිල්පත)`]
                                           : ["Send from Main Shop to Branch (bill)", "ප්‍රධාන සාප්පුවෙන් ශාඛාවට යැවීම (බිල්පත)"]], ["#receive", MOVES.RECEIPT.title]);
  if (u.role === "CASHIER") actions.push(["#receive", MOVES.RECEIPT.title]);
  if (u.role === "ADMIN") actions.push(["#move-PRODUCTION", MOVES.PRODUCTION.title], ["#daily", DAILY], ["#bags", BAGS], ["#move-TRANSFER", MOVES.TRANSFER.title],
                                       ["#branchbill", MOVES.BRANCH.title], ["#move-DISPATCH", MOVES.DISPATCH.title], ["#move-COLLECTION", MOVES.COLLECTION.title],
                                       ["#receive", MOVES.RECEIPT.title], ["#additem", ["Add new item", "අලුත් භාණ්ඩයක් එක් කරන්න"]]);
  if (u.role === "ADMIN") actions.push(["#admin-bills", ["Bills dashboard", "බිල්පත් පුවරුව"]], ["#branches", ["Branches & presets", "ශාඛා සහ ලැයිස්තු"]], ["#admin-report", ["Reports", "වාර්තා"]], ["#admin-staff", ["Staff sign-ins", "කාර්ය මණ්ඩලය"]],
                                       ["#admin-products", ["Products & barcodes", "භාණ්ඩ සහ බාර්කෝඩ්"]], ["#labels", ["Barcode labels (A4)", "බාර්කෝඩ් ලේබල (A4)"]]);
  const draw = () => {
    const att = attentionCount() + (u.role === "ADMIN" ? (S.boot.review_count || 0) : 0);
    $app.innerHTML = `
      <h1>Hello, ${esc(u.full_name)}<span class="si">${esc(ROLE[u.role][1])}</span></h1>
      ${u.role === "ADMIN" && S.boot.void_waiting ? `<a href="#void" style="text-decoration:none;color:inherit"><div class="card" style="border-left:6px solid var(--bad)"><b>🗑 ${S.boot.void_waiting} delete request${S.boot.void_waiting > 1 ? "s" : ""} waiting for you</b><span class="si">මකන්න ඉල්ලීම් ${S.boot.void_waiting}ක් ඔබේ අනුමැතිය බලාපොරොත්තුවෙන්</span></div></a>` : ""}
      ${lowBagsCard()}${expiringCard()}
      ${actions.map(([h, t]) => `<a href="${h}"><button class="bigbtn">${bi(t)}</button></a>`).join("")}
      <div class="card"><div class="row"><h2 style="margin:0">Stock balances<span class="si">තොග ශේෂ</span></h2>
        <button class="secondary" id="refresh" style="flex:0 0 auto">↻</button></div>${balancesTable()}</div>
      <a href="#entries"><button class="bigbtn secondary">${bi(["My entries", "මගේ සටහන්"])}
        ${pendingCount() ? `<span class="badge" style="background:#d89b1d">${pendingCount()}</span>` : ""}${att ? `<span class="badge">${att}</span>` : ""}</button></a>
      <a href="#void"><button class="bigbtn secondary">${bi(VOID)}</button></a>
      <p class="small muted" style="text-align:center">App version ${APP_VERSION} · updates itself / ස්වයංක්‍රීයව යාවත්කාලීන වේ</p>`;
    document.getElementById("refresh").onclick = async () => {
      try { await refreshBoot(); draw(); toast("Updated", "ok", 1200); } catch (e) { toast(e.network ? "Offline – showing saved balances" : e.message, "bad"); }
    };
  };
  onDataChanged = () => { renderNet(); if (location.hash.slice(1) === "home" || !location.hash) draw(); };
  draw();
}

// ================================================================ scanner
let camStream = null, camTimer = null;
function stopCamera() {
  if (camTimer) { clearTimeout(camTimer); camTimer = null; }
  if (camStream) { camStream.getTracks().forEach((t) => t.stop()); camStream = null; }
  const box = document.getElementById("cam"); if (box) box.innerHTML = "";
}
let detector = null;
async function getDetector() {
  if (!("BarcodeDetector" in window)) return null;
  if (!detector) {
    const want = ["code_128", "ean_13", "ean_8", "upc_a", "upc_e", "code_39", "itf", "qr_code"];
    let sup = want; try { sup = await BarcodeDetector.getSupportedFormats(); } catch (_) {}
    detector = new BarcodeDetector({ formats: want.filter((f) => sup.includes(f)) });
  }
  return detector;
}
async function startCamera(onCode) {
  const det = await getDetector();
  if (!det) { toast("This browser cannot read barcodes. Use Chrome on Android, or type the code.", "bad", 6000); return; }
  try {
    camStream = await navigator.mediaDevices.getUserMedia({ video: { facingMode: { ideal: "environment" }, width: { ideal: 1280 } }, audio: false });
  } catch (e) { toast("Camera not allowed: " + e.message + ". Allow camera for this site in Chrome settings.", "bad", 7000); return; }
  const box = document.getElementById("cam");
  box.innerHTML = `<div class="camera"><video playsinline muted></video><div class="aim"></div></div>
    <button class="block secondary" id="camStop">Stop camera / කැමරාව නවත්වන්න</button>`;
  document.getElementById("camStop").onclick = stopCamera;
  const v = box.querySelector("video"); v.srcObject = camStream; await v.play().catch(() => {});
  const tick = async () => {
    if (!camStream) return;
    try {
      const f = await det.detect(v);
      if (f.length) { if (navigator.vibrate) navigator.vibrate(80); const code = f[0].rawValue; stopCamera(); onCode(code); return; }
    } catch (_) {}
    camTimer = setTimeout(tick, 150);
  };
  tick();
}
async function decodePhoto(file, onCode) {
  const det = await getDetector();
  if (!det) { toast("This browser cannot read barcodes – type the code instead.", "bad"); return; }
  try {
    const img = await createImageBitmap(file); const f = await det.detect(img);
    if (f.length) onCode(f[0].rawValue); else toast("No barcode found in the photo – try again closer", "bad");
  } catch (e) { toast("Could not read photo: " + e.message, "bad"); }
}
function scannerHtml(pick) {
  return `<label>Scan barcode / බාර්කෝඩ් ස්කෑන් කරන්න</label>
    <button class="block" id="camBtn">📷 Scan with camera / කැමරාවෙන් ස්කෑන්</button><div id="cam"></div>
    <div class="row"><input id="code" autocomplete="off" autocapitalize="characters" placeholder="or type / Bluetooth scanner">
      <button id="lookup" style="flex:0 0 auto">OK</button></div>
    <label class="small muted" style="font-weight:400"><u id="photoLink">Camera not working? Take a photo of the barcode</u>
      <input type="file" id="photo" accept="image/*" capture="environment"></label>
    ${pick ? `<label>Or choose the item / නැත්නම් භාණ්ඩය තෝරන්න</label><select id="pick"><option value="">Choose… / තෝරන්න</option>
      ${products().map((p) => `<option value="${esc(p.barcode)}">${esc(p.name_si)} – ${esc(p.name_en)} (${esc(p.barcode)})</option>`).join("")}</select>` : ""}`;
}
function wireScanner(onCode) {
  const inp = document.getElementById("code");
  const go = () => { const c = inp.value.trim(); if (c) { inp.value = ""; onCode(c); } };
  document.getElementById("lookup").onclick = go;
  inp.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); go(); } });
  document.getElementById("camBtn").onclick = () => startCamera(onCode);
  const ph = document.getElementById("photo");
  ph.onchange = () => { if (ph.files[0]) decodePhoto(ph.files[0], onCode); ph.value = ""; };
  const pk = document.getElementById("pick");
  if (pk) pk.onchange = () => { const c = pk.value; pk.value = ""; if (c) onCode(c); };
}

// ================================================================ stock movement screen
// ================================================================ bag stock
const BAGS = ["🛍 Bag Stock", "බෑග් ස්ටොක්"];
const BAG_KIND = { OPENING: ["Opening stock", "ආරම්භක තොගය"], ADD: ["Bags added", "බෑග් එකතු කළා"], USED: ["Used in production", "නිෂ්පාදනයට ගියා"], COUNT: ["Count corrected", "ගණන නිවැරදි කළා"], RETURN: ["Back – entry deleted", "ආපසු – සටහන මැකුවා"] };
const bagList = () => (S.boot && S.boot.bags) || [];
const bagOf = (pid) => bagList().find((b) => b.product_id === pid);
const num = (n) => Number(n).toLocaleString("en-US");
function lowBagsCard() {
  const low = bagList().filter((b) => b.low && productById(b.product_id)); if (!low.length) return "";
  return `<a href="#bags" style="color:inherit;text-decoration:none"><div class="card" id="lowBags" style="border-left:6px solid var(--bad);background:#fde3e1">
    <b class="err">⚠ Bag stock low / බෑග් ස්ටොක් ලෝ</b>
    ${low.map((b) => `<div style="display:flex;justify-content:space-between;gap:10px;padding:5px 0"><span>${pname(productById(b.product_id))}</span>
      <span style="text-align:right"><b class="err">${num(b.qty)}</b><br><span class="small muted">min ${num(b.min_qty)}</span></span></div>`).join("")}</div></a>`;
}
function bagUseLines(lines) { // shown before a production entry is confirmed
  const sum = {}; lines.forEach((l) => (sum[l.product.id] = (sum[l.product.id] || 0) + l.qty));
  const rows = Object.keys(sum).map((id) => { const b = bagOf(+id); if (!b) return "";
    const used = Math.ceil(sum[id] / b.pieces_per_bag), left = b.qty - used;
    return `<div class="small">🛍 ${esc(productById(+id).name_en)}: −${num(used)} bags → <b class="${left <= b.min_qty ? "err" : ""}">${num(left)} left / ඉතිරි</b></div>`; }).join("");
  return rows && `<div style="margin-top:6px">${rows}</div>`;
}
function viewBags() {
  const admin = me().role === "ADMIN";
  $app.innerHTML = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a>
    <h1>${bi(BAGS)}</h1>
    <p class="small muted">Production entries take bags off automatically. / නිෂ්පාදනය ඇතුළත් කරන විට බෑග් ස්වයංක්‍රීයව අඩු වේ.</p>
    <div id="bagForm"></div><div id="bagList"></div>
    <h2>Bag history<span class="si">බෑග් ඉතිහාසය</span></h2><div id="bagHist"></div>
    ${admin ? `<button class="block ghost" id="bagReset" style="color:var(--bad);border-color:var(--bad);margin-top:24px">Reset bag stock / බෑග් ස්ටොක් නැවත සකසන්න</button>` : ""}`;
  const form = document.getElementById("bagForm"), list = document.getElementById("bagList"), hist = document.getElementById("bagHist");
  const drawList = () => {
    const free = products().filter((p) => !bagOf(p.id));
    list.innerHTML = `${bagList().filter((b) => productById(b.product_id)).map((b) => `<div class="card" data-bag="${b.product_id}" ${b.low ? 'style="border-left:6px solid var(--bad)"' : ""}>
        <div style="display:flex;justify-content:space-between;gap:10px"><span>${pname(productById(b.product_id))}${b.low ? `<br><span class="st attention">LOW / ලෝ</span>` : ""}</span>
          <b style="font-size:26px" class="${b.low ? "err" : ""}">${num(b.qty)}</b></div>
        <div class="small muted">Minimum / අවම: <b>${num(b.min_qty)}</b> · ${b.pieces_per_bag} pc${b.pieces_per_bag > 1 ? "s" : ""} per bag / බෑගයකට කෑලි ${b.pieces_per_bag}</div>
        ${b.qty < 0 ? `<p class="small err">Below zero – please count the bags. / බෑග් ගණන් කර නිවැරදි කරන්න.</p>` : ""}
        <button class="block" data-do="ADD">+ Add bags / බෑග් එකතු කරන්න</button>
        ${admin ? `<div class="row"><button class="secondary" data-do="COUNT">Correct count<span class="si">ගණන හදන්න</span></button><button class="secondary" data-do="SETUP">Settings<span class="si">සැකසුම්</span></button></div>` : ""}</div>`).join("")
      || `<p class="muted">${admin ? "No bags yet. Add the first one below. / පළමු බෑග් එක පහළින් එකතු කරන්න." : "The Admin has not added bags yet. / පරිපාලක තවම බෑග් එකතු කර නැත."}</p>`}
      ${admin && free.length ? `<button class="block ghost" id="newBag">+ New bag type / අලුත් බෑග් වර්ගයක්</button>` : ""}`;
    list.querySelectorAll("[data-do]").forEach((x) => (x.onclick = () => openForm(x.dataset.do, +x.closest("[data-bag]").dataset.bag)));
    const nb = document.getElementById("newBag"); if (nb) nb.onclick = () => openForm("NEW");
  };
  const drawHist = async () => {
    try {
      const rows = await rpc("bag_history", {}); if (!hist.isConnected) return;
      hist.innerHTML = rows.length ? rows.map((r) => `<div class="card" style="padding:10px 14px;margin:8px 0"><div style="display:flex;justify-content:space-between;gap:10px">
          <span>${pname(r)}<br><span class="small">${esc(BAG_KIND[r.kind][0])} / ${esc(BAG_KIND[r.kind][1])}</span></span>
          <span style="text-align:right"><b>${r.qty > 0 ? "+" : ""}${num(r.qty)}</b><br><span class="small muted">= ${num(r.qty_after)}</span></span></div>
        <div class="small muted">${esc(r.at_lk.slice(0, 16))} · ${esc(r.staff_name)}${r.note ? ` · 📝 ${esc(r.note)}` : ""}</div></div>`).join("") : `<p class="muted">Nothing yet / තවම නැත</p>`;
    } catch (e) { if (hist.isConnected) hist.innerHTML = `<p class="muted">${e.network ? "History needs internet / අන්තර්ජාලය අවශ්‍යයි" : esc(e.message)}</p>`; }
  };
  const close = () => { form.innerHTML = ""; };
  function openForm(kind, pid) {
    const b = bagOf(pid), p = productById(pid), rid = uuid(); let sure = false; // same rid if the save is tried again
    const nf = (name, label, v = "", min = 0, max = 9999999) => `<label>${label}</label><input name="${name}" type="number" inputmode="numeric" min="${min}" max="${max}" step="1" value="${v}" required>`;
    const setup = (x) => nf("min_qty", "Minimum level (alert) / අවම මට්ටම *", x ? x.min_qty : "") + nf("pieces_per_bag", "Pieces in one bag / බෑගයකට කෑලි ගණන *", x ? x.pieces_per_bag : 1, 1, 9999);
    form.innerHTML = `<div class="card found"><form>
      <h2 style="margin-top:0">${kind === "NEW" ? bi(["New bag type", "අලුත් බෑග් වර්ගයක්"]) : `${pname(p)} – ${kind === "ADD" ? "Add bags / එකතු කරන්න" : kind === "COUNT" ? "Correct count / ගණන හදන්න" : "Settings / සැකසුම්"}`}</h2>
      ${kind === "NEW" ? `<label>Item / භාණ්ඩය *</label><select name="product_id">${products().filter((x) => !bagOf(x.id)).map((x) => `<option value="${x.id}">${esc(x.name_si)} / ${esc(x.name_en)}</option>`).join("")}</select>
        ${nf("qty", "Bags in stock now / දැනට ඇති බෑග් ගණන *")}${setup()}` : ""}
      ${kind === "ADD" ? nf("qty", "How many bags came in / ආ බෑග් ගණන *", "", 1) : ""}
      ${kind === "COUNT" ? nf("qty", `Real count now (app shows ${num(b.qty)}) / සැබෑ ගණන *`) : ""}
      ${kind === "SETUP" ? setup(b) : ""}
      ${kind === "ADD" || kind === "COUNT" ? `<label>Note (optional) / සටහන</label><input name="note" maxlength="200">` : ""}
      <div id="bagSure"></div><button class="block" id="bagSave">Save / සුරකින්න</button>
      <button type="button" class="block secondary" id="bagCancel">Cancel / අවලංගු කරන්න</button>
      ${kind === "SETUP" ? `<button type="button" class="block ghost" id="bagOff">Stop keeping bags for this item / මේ බෑග් එක ඉවත් කරන්න</button>` : ""}</form></div>`;
    form.scrollIntoView({ block: "center" });
    const f = form.querySelector("form"), btn = document.getElementById("bagSave"), box = document.getElementById("bagSure");
    const unsure = () => { sure = false; box.innerHTML = ""; btn.textContent = "Save / සුරකින්න"; };
    f.oninput = unsure; document.getElementById("bagCancel").onclick = close;
    const send = async (body) => {
      btn.disabled = true; S.busy = true;
      try {
        const r = await rpc("bag_save", body); S.boot.bags = r.bags; LS.set("boot", S.boot);
        close(); drawList(); drawHist(); toast("Saved ✓ / සුරැකිණි", "ok");
      } catch (e) { toast(e.network ? "No internet – not confirmed yet. Tap Save again when online. / අන්තර්ජාලය නැත" : e.message, "bad", 7000); btn.disabled = false; }
      finally { S.busy = false; }
    };
    f.onsubmit = (ev) => {
      ev.preventDefault(); const v = Object.fromEntries(new FormData(f)); const id = pid || +v.product_id, q = +v.qty;
      if (!sure) {
        sure = true; const n = esc(productById(id).name_en);
        box.innerHTML = `<div class="card" style="background:#fff8ec"><b>Please confirm / තහවුරු කරන්න</b><br>${
          kind === "ADD" ? `${n}: ${num(b.qty)} + ${num(q)} = <b>${num(b.qty + q)}</b> bags` : kind === "COUNT" ? `${n}: ${num(b.qty)} → <b>${num(q)}</b> bags`
          : `${n}: ${kind === "NEW" ? `<b>${num(q)}</b> bags, ` : ""}minimum <b>${num(v.min_qty)}</b>, <b>${esc(v.pieces_per_bag)}</b> pc per bag`}</div>`;
        btn.textContent = "Confirm & save / තහවුරු කර සුරකින්න"; return;
      }
      send({ ...v, action: kind === "NEW" ? "SETUP" : kind, product_id: id, request_id: rid });
    };
    const off = document.getElementById("bagOff");
    if (off) off.onclick = () => { if (!off.dataset.sure) { off.dataset.sure = "1"; off.textContent = "Tap again to stop / නැවත ඔබන්න"; return; } send({ action: "OFF", product_id: pid }); };
  }
  const rb = document.getElementById("bagReset");
  if (rb) rb.onclick = () => {
    form.innerHTML = `<div class="card" style="border-left:6px solid var(--bad)"><form><h2 style="margin-top:0">${bi(["Reset bag stock", "බෑග් ස්ටොක් නැවත සකසන්න"])}</h2>
      <p>Every bag count goes to <b>0</b> and the bag history is cleared. Bag types and minimum levels stay. Production stock does not change. This cannot be undone.
        <span class="si">සියලුම බෑග් ගණන් 0 වේ, බෑග් ඉතිහාසය මැකේ. බෑග් වර්ග සහ අවම මට්ටම් එලෙසම තිබේ. නිෂ්පාදන තොගය වෙනස් නොවේ. ආපසු හැරවිය නොහැක.</span></p>
      <label>Type <b>RESET</b> to confirm / තහවුරු කිරීමට RESET ලියන්න</label><input id="brTxt" autocomplete="off" autocapitalize="characters">
      <button class="danger block" id="brBtn" disabled>Reset now / දැන් නැවත සකසන්න</button>
      <button type="button" class="block secondary" id="brNo">Cancel / අවලංගු කරන්න</button></form></div>`;
    form.scrollIntoView({ block: "center" });
    const t = document.getElementById("brTxt"), btn = document.getElementById("brBtn"), ok = () => t.value.trim() === "RESET";
    t.oninput = () => (btn.disabled = !ok()); document.getElementById("brNo").onclick = close;
    form.querySelector("form").onsubmit = async (ev) => {
      ev.preventDefault(); if (!ok()) return; btn.disabled = true; S.busy = true;
      try {
        const r = await rpc("bag_reset", { confirm: "RESET" }); S.boot.bags = r.bags; LS.set("boot", S.boot);
        close(); drawList(); drawHist(); toast("Bag stock reset ✓ / නැවත සැකසුවා", "ok");
      } catch (e) { toast(e.network ? "No internet – try again when online / අන්තර්ජාලය නැත" : e.message, "bad", 7000); btn.disabled = false; }
      finally { S.busy = false; }
    };
  };
  onDataChanged = () => { renderNet(); drawList(); };
  drawList(); drawHist();
}
function viewMove(type) {
  const M = MOVES[type];
  if (!M.roles.includes(me().role)) { $app.innerHTML = `<p class="err">Not allowed for your role.</p>`; return; }
  const st = { lines: [], confirming: false, saving: false };
  $app.innerHTML = `
    <a href="#home"><button class="secondary">← Back / ආපසු</button></a>
    <h1>${bi(M.title)}</h1>
    <p class="muted">${esc(LOC[M.from][0])} → <b>${esc(LOC[M.to][0])}</b><br><span class="small">${esc(LOC[M.from][1])} → ${esc(LOC[M.to][1])}</span></p>
    ${M.from !== "BAKERY" ? `<div class="card" id="srcBal"></div>` : ""}
    <div class="card">${scannerHtml(true)}<div id="found"></div></div>
    <div class="card"><h2 style="margin-top:0">Items to save<span class="si">සුරැකීමට ඇති භාණ්ඩ</span></h2>
      <div class="lines" id="lines"></div>
      ${M.note ? `<label>Collection note / ලබා ගැනීමේ සටහන *</label><textarea id="note" maxlength="500" placeholder="e.g. For evening counter"></textarea>`
               : `<label>Note (optional) / සටහන</label><input id="note" maxlength="500">`}
      <div id="confirm"></div>
      <button class="block" id="save" disabled>Save / සුරකින්න</button>
      <p class="small muted">Your name and the Sri Lanka date & time are recorded automatically. Works without internet.</p>
    </div>`;

  const available = (pid) => {
    if (M.from === "BAKERY") return null;
    const b = projectedBalances()[pid] || {}; const inList = st.lines.filter((l) => l.product.id === pid).reduce((a, l) => a + l.qty, 0);
    return (b[M.from] || 0) - inList;
  };
  const drawSrc = () => {
    const av = document.getElementById("avail"); if (av) av.textContent = available(+av.dataset.pid);
    const el = document.getElementById("srcBal"); if (!el) return;
    el.innerHTML = `<b>${esc(LOC[M.from][0])} now / දැනට</b>
      ${products().map((p) => `<div class="line" style="display:flex;justify-content:space-between;padding:6px 0;border-bottom:1px solid var(--line)">
        <span>${pname(p)}</span><b>${available(p.id)}</b></div>`).join("")}`;
  };
  drawSrc();
  onDataChanged = () => { renderNet(); drawSrc(); };

  function onCode(code) {
    const f = document.getElementById("found");
    const p = productByBarcode(code);
    if (!p) {
      f.innerHTML = `<p class="err">No product has barcode "${esc(code)}". / මෙම බාර්කෝඩ් එකට භාණ්ඩයක් නැත.</p>
        ${me().role === "STOREKEEPER" ? `<button class="block ghost" id="addNew">+ Add as a new item / අලුත් භාණ්ඩයක් ලෙස එක් කරන්න</button>` : ""}`;
      const an = document.getElementById("addNew");
      if (an) an.onclick = () => { S.prefillBarcode = code; location.hash = "#additem"; };
      return;
    }
    const av = available(p.id);
    f.innerHTML = `<div class="card found">
      <div style="font-size:22px">${pname(p)}</div><div class="small muted">Barcode ${esc(p.barcode)}</div>
      ${av === null ? "" : `<p>Available at ${esc(LOC[M.from][0])}: <b id="avail" data-pid="${p.id}">${av}</b> <span class="small muted">(තිබෙන)</span></p>`}
      ${(type === "TRANSFER" || type === "PRODUCTION") ? `<div class="batchbox">
        <label>Batch No / කාණ්ඩ අංකය *</label><input id="bBatch" maxlength="40" autocomplete="off" autocapitalize="characters" list="bList">
        <datalist id="bList">${type === "TRANSFER" ? prodBatches(p.id).map((b) => `<option value="${esc(b.batch_no)}">${esc(b.mfd)} → ${esc(b.exp)} · ${b.qty} pcs</option>`).join("") : ""}</datalist>
        ${type === "TRANSFER" && prodBatches(p.id).length ? `<div class="small muted">Today's production batches – tap one / අද නිෂ්පාදන කාණ්ඩ:</div><div class="chips">${prodBatches(p.id).slice(0, 6).map((b) => `<button type="button" class="secondary chip" data-bn="${esc(b.batch_no)}">${esc(b.batch_no)}<span class="small"> ${esc(b.mfd.slice(5))}</span></button>`).join("")}</div>` : ""}
        <div class="row"><div><label>MFD / නිෂ්පාදිත දිනය *</label><input id="bMfd" type="date" value="${todayLk()}"></div>
          <div><label>EXP / කල් ඉකුත් දිනය *</label><input id="bExp" type="date"></div></div>
        ${type === "TRANSFER" ? `<label>How many on one rack / රාක්කයකට කීයද *</label><input id="bRack" type="number" inputmode="numeric" min="1" value="${esc(rackSize(p))}">` : ""}</div>` : ""}
      <label>${bi(M.qty)}</label>
      <div class="qty"><button class="secondary" id="minus">−</button>
        <input id="qty" type="number" inputmode="numeric" min="1" step="1" pattern="[0-9]*">
        <button class="secondary" id="plus">+</button></div>
      ${type === "PRODUCTION" ? `<label>Packets (0 if not packed) / පැකට් ගණන (පැක් කර නැත්නම් 0) *</label><input id="bPack" type="number" inputmode="numeric" min="0" step="1">
        <label>Produced by / නිෂ්පාදනය කළේ *</label><input id="bBy" maxlength="80" autocomplete="off" list="byList" value="${esc(st.lines.length ? st.lines[st.lines.length - 1].produced_by || "" : "")}">
        <datalist id="byList">${LS.get("producers", []).map((x) => `<option value="${esc(x)}">`).join("")}</datalist>` : ""}
      <p id="qerr" class="err"></p>
      <button class="block" id="add">Add / එක් කරන්න</button></div>`;
    const q = document.getElementById("qty"); (document.getElementById("bBatch") || q).focus();
    const fillBatch = (bn) => { const b = prodBatches(p.id).find((x) => x.batch_no === bn.trim().toUpperCase());
      if (b) { document.getElementById("bBatch").value = b.batch_no; document.getElementById("bMfd").value = b.mfd; document.getElementById("bExp").value = b.exp; } };
    const bb = document.getElementById("bBatch");
    if (bb) bb.addEventListener("change", () => fillBatch(bb.value));
    f.querySelectorAll("[data-bn]").forEach((c) => (c.onclick = () => { fillBatch(c.dataset.bn); q.focus(); }));
    document.getElementById("minus").onclick = () => (q.value = Math.max(1, (+q.value || 1) - 1));
    document.getElementById("plus").onclick = () => (q.value = (+q.value || 0) + 1);
    const add = () => {
      const n = Number(q.value); const qe = document.getElementById("qerr");
      if (!Number.isInteger(n) || n < 1 || n > 100000) { qe.textContent = "Enter a whole number, 1 or more"; return; }
      const avNow = available(p.id);
      if (avNow !== null && n > avNow) { qe.textContent = `Only ${avNow} available – you cannot take more / ${avNow} ක් පමණි`; return; }
      let bt = null;
      if ((type === "TRANSFER" || type === "PRODUCTION")) {
        bt = { batch_no: document.getElementById("bBatch").value.trim().toUpperCase(), mfd: document.getElementById("bMfd").value,
               exp: document.getElementById("bExp").value, rack_size: type === "TRANSFER" ? Number(document.getElementById("bRack").value) : null };
        if (st.lines.some((l) => l.product.id === p.id)) { qe.textContent = "This item is already on the list – remove it (✕) to change it."; return; }
        if (!bt.batch_no) { qe.textContent = "Write the batch number / කාණ්ඩ අංකය ලියන්න"; return; }
        if (!bt.mfd || !bt.exp) { qe.textContent = "Choose the manufacture and expiry dates / දින තෝරන්න"; return; }
        if (bt.exp < bt.mfd) { qe.textContent = "Expiry date is before the manufacture date"; return; }
        if (type === "TRANSFER") {
          if (!Number.isInteger(bt.rack_size) || bt.rack_size < 1) { qe.textContent = "Write how many go on one rack / රාක්කයකට කීයද ලියන්න"; return; }
          rememberRack(p.id, bt.rack_size);
        } else {
          const pk = document.getElementById("bPack").value.trim(), by = document.getElementById("bBy").value.trim();
          if (!/^\d{1,6}$/.test(pk)) { qe.textContent = "Write the number of packets, or 0 / පැකට් ගණන ලියන්න (නැත්නම් 0)"; return; }
          if (+pk > n) { qe.textContent = "Packets cannot be more than the pieces / පැකට් ගණන කෑලි ගණනට වඩා වැඩියි"; return; }
          if (!by) { qe.textContent = "Write who produced it / නිෂ්පාදනය කළ අයගේ නම ලියන්න"; return; }
          bt.packets = +pk; bt.produced_by = by; rememberProducer(by);
        }
      }
      st.lines.push({ product: p, qty: n, ...(bt || {}) }); f.innerHTML = ""; drawLines(); drawSrc();
      toast(`${p.name_en}: ${n} added`, "ok", 1200);
    };
    document.getElementById("add").onclick = add;
    q.addEventListener("keydown", (e) => { if (e.key === "Enter") { e.preventDefault(); const pk = document.getElementById("bPack"); if (pk && !pk.value) pk.focus(); else add(); } });
  }
  wireScanner(onCode);

  function drawLines() {
    st.confirming = false; document.getElementById("confirm").innerHTML = "";
    const el = document.getElementById("lines");
    el.innerHTML = st.lines.length ? st.lines.map((l, i) => `<div class="line"><div>${pname(l.product)}${l.batch_no ? `<div class="small">Batch <b>${esc(l.batch_no)}</b> · MFD ${esc(l.mfd)} · EXP ${esc(l.exp)}${l.rack_size ? `<br>${racks(l.qty, l.rack_size).length} rack(s): ${racks(l.qty, l.rack_size).join(" + ")}` : ""}${madeBy(l)}</div>` : ""}</div>
      <div><b>${l.qty}</b> <button class="secondary" data-i="${i}">✕</button></div></div>`).join("")
      : `<p class="muted">Nothing scanned yet / තවම ස්කෑන් කර නැත</p>`;
    el.querySelectorAll("button[data-i]").forEach((b) => (b.onclick = () => { st.lines.splice(+b.dataset.i, 1); drawLines(); drawSrc(); }));
    const s = document.getElementById("save"); s.disabled = !st.lines.length; s.textContent = "Save / සුරකින්න";
  }
  drawLines();

  document.getElementById("save").onclick = async () => {
    const note = document.getElementById("note").value.trim();
    if (M.note && !note) { toast("Please write a collection note / සටහනක් ලියන්න", "bad"); document.getElementById("note").focus(); return; }
    const btn = document.getElementById("save");
    if (!st.confirming) {
      st.confirming = true;
      document.getElementById("confirm").innerHTML = `<div class="card" style="background:#fff8ec"><b>Please confirm / තහවුරු කරන්න</b><br>
        ${esc(LOC[M.from][0])} → ${esc(LOC[M.to][0])}<br>
        ${st.lines.map((l) => `${esc(l.product.name_en)} (${esc(l.product.name_si)}): <b>${l.qty}</b>${l.batch_no ? ` · batch ${esc(l.batch_no)} · MFD ${esc(l.mfd)} · EXP ${esc(l.exp)}${l.rack_size ? ` · ${racks(l.qty, l.rack_size).length} token(s)` : ""}${madeBy(l)}` : ""}`).join("<br>")}
        ${type === "PRODUCTION" ? bagUseLines(st.lines) : ""}${note ? `<br>Note: ${esc(note)}` : ""}</div>`;
      btn.textContent = "Confirm & save / තහවුරු කර සුරකින්න"; return;
    }
    if (st.saving) return; st.saving = true; S.busy = true; btn.disabled = true;
    // 1) keep it on the phone first - nothing is lost if the app closes now
    const now = new Date();
    let entry = { rid: uuid(), type, note, saved_at: now.toISOString(), saved_lk: lkTime(now), bill_no: type === "DISPATCH" ? genBill() : type === "TRANSFER" ? genBill("MS") : undefined,
      user_id: session().user_id, user_name: me().full_name, offline: !navigator.onLine, status: "pending",
      items: st.lines.reduce((acc, l) => { const x = acc.find((a) => a.product_id === l.product.id);
        if (x) x.qty += l.qty; else acc.push({ product_id: l.product.id, barcode: l.product.barcode, name_en: l.product.name_en, name_si: l.product.name_si, qty: l.qty,
          ...(l.batch_no ? { batch_no: l.batch_no, mfd: l.mfd, exp: l.exp, rack_size: l.rack_size, packets: l.packets, produced_by: l.produced_by } : {}) });
        return acc; }, []) };
    S.queue.unshift(entry); saveQueue();
    st.lines = []; document.getElementById("note").value = ""; drawLines(); drawSrc();
    // 2) try to send it now (through the single sync queue)
    if (navigator.onLine) await syncAll();
    entry = S.queue.find((x) => x.rid === entry.rid) || entry;
    st.saving = false; S.busy = false; renderNet(); drawSrc();
    const msg = { pending: ["Saved on phone – will sync when online", "info"], synced: ["Saved ✓ / සුරැකිණි", "ok"],
                  attention: [entry.message, "bad"], review: [entry.message, "bad"] }[entry.status];
    toast(msg[0], msg[1], 6000);
    const r = document.createElement("div"); r.innerHTML = `<h2>Last entry<span class="si">අවසන් සටහන</span></h2>${entryCard(entry)}`;
    const old = document.getElementById("lastEntry"); if (old) old.remove(); r.id = "lastEntry"; $app.appendChild(r);
    wireEntryActions(r); r.scrollIntoView({ behavior: "smooth" });
    if (entry.bill_no && entry.status !== "attention") toast(`Bill ${entry.bill_no} – tap "Print bill"`, "ok", 6000);
  };
}

// next free NM barcode, e.g. NM1009
function nextCode() {
  const all = (S.boot && S.boot.products) || [];
  const n = all.map((p) => (/^NM(\d+)$/.exec(p.barcode) || [])[1]).filter(Boolean).map(Number);
  return "NM" + (n.length ? Math.max(...n) + 1 : 1001);
}
function printOneLabel(el) {
  let pa = document.getElementById("printArea"); if (!pa) { pa = document.createElement("div"); pa.id = "printArea"; document.body.appendChild(pa); }
  pa.innerHTML = `<div class="label-sheet">${el.innerHTML}</div>`;
  document.body.classList.add("print-note");
  const done = () => document.body.classList.remove("print-note");
  window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
  try { window.print(); } catch (_) { done(); }
}

// ================================================================ add a new item (Storekeeper / Admin)
function viewAddItem() {
  const pre = S.prefillBarcode || ""; S.prefillBarcode = "";
  $app.innerHTML = `
    <a href="#home"><button class="secondary">← Back / ආපසු</button></a>
    <h1>${bi(["Add new item", "අලුත් භාණ්ඩයක් එක් කරන්න"])}</h1>
    <p class="small muted">Check the list first so the same item is not added twice. Only the Admin can change or switch off items later.</p>
    <div class="card"><form id="ni">
      <label>Sinhala name / සිංහල නම *</label><input name="name_si" required maxlength="60" placeholder="උදා: මාළු බනිස්">
      <label>English name / ඉංග්‍රීසි නම *</label><input name="name_en" required maxlength="60" placeholder="e.g. Fish Bun">
      <label>Barcode / බාර්කෝඩ්</label>
      <div class="row"><input name="barcode" id="nbc" value="${esc(pre)}" autocomplete="off" autocapitalize="characters" placeholder="Scan the pack, or leave blank">
        <button type="button" class="secondary" id="nscan" style="flex:0 0 auto">📷</button></div>
      <div id="cam"></div>
      <p class="small muted">No barcode on the pack? Leave it blank and the app makes one for you (next: <b>${esc(nextCode())}</b>) – then print its label.<br>බාර්කෝඩ් එක හිස්ව තැබුවොත් ඇප් එක අලුත් එකක් සාදයි.</p>
      <div id="niConfirm"></div>
      <button class="block" id="niSave">Add item / එක් කරන්න</button>
    </form></div>
    <div id="niDone"></div>
    <div class="card" id="niList"></div>`;
  const isAdmin = me().role === "ADMIN";
  const drawList = () => {
    const box = document.getElementById("niList");
    box.innerHTML = `<b>Items already in the list / දැනට ඇති භාණ්ඩ</b>
      ${isAdmin ? `<div class="small muted">Tap ✏ to change an item's name or barcode. / නම හෝ බාර්කෝඩ් වෙනස් කිරීමට ✏ ඔබන්න.</div>` : ""}
      ${products().map((p) => `<div data-item="${p.id}" style="padding:6px 0;border-bottom:1px solid var(--line)">
        <div style="display:flex;justify-content:space-between;align-items:center;gap:8px"><span style="flex:1">${pname(p)}</span><span class="small muted">${esc(p.barcode)}</span>
        ${isAdmin ? `<button class="secondary" data-edit="${p.id}" style="flex:0 0 auto;min-height:40px;padding:4px 12px">✏ Edit</button>` : ""}</div></div>`).join("")}`;
    box.querySelectorAll("[data-edit]").forEach((b) => (b.onclick = () => editItem(+b.dataset.edit)));
  };
  const editItem = (id) => {
    const p = productById(id); const row = document.querySelector(`[data-item="${id}"]`);
    document.querySelectorAll(".itemEdit").forEach((x) => x.remove());
    row.insertAdjacentHTML("beforeend", `<form class="itemEdit card" style="margin-top:6px">
      <label>Sinhala name / සිංහල නම</label><input name="name_si" value="${esc(p.name_si)}" required maxlength="60">
      <label>English name / ඉංග්‍රීසි නම</label><input name="name_en" value="${esc(p.name_en)}" required maxlength="60">
      <label>Barcode / බාර්කෝඩ්</label>
      <div class="row"><input name="barcode" value="${esc(p.barcode)}" required autocomplete="off" autocapitalize="characters">
        <button type="button" class="secondary" data-cam style="flex:0 0 auto">📷</button></div>
      <button type="button" class="secondary block" data-newcode>🔄 Make a new barcode / අලුත් බාර්කෝඩ් එකක්</button>
      <div class="label-sheet" data-prev style="margin:8px 0"></div>
      <p class="small muted">If you change the barcode, print a new label and replace the old one. / බාර්කෝඩ් වෙනස් කළොත් අලුත් ලේබලය අලවන්න.</p>
      <div class="row"><button>Save / සුරකින්න</button><button type="button" class="secondary" data-print>🖨 Label</button><button type="button" class="secondary" data-cancel>Cancel</button></div></form>`);
    const f = row.querySelector(".itemEdit");
    const prev = () => { const bc = f.barcode.value.trim(); f.querySelector("[data-prev]").innerHTML = bc ? `<div class="label"><div><b>${esc(f.name_si.value)}</b> · ${esc(f.name_en.value)}</div>${code128svg(bc)}<div class="small">${esc(bc)}</div></div>` : ""; };
    prev(); f.oninput = prev;
    f.querySelector("[data-newcode]").onclick = () => { f.barcode.value = nextCode(); prev(); };
    f.querySelector("[data-cam]").onclick = () => startCamera((code) => { f.barcode.value = code; prev(); });
    f.querySelector("[data-cancel]").onclick = () => f.remove();
    f.querySelector("[data-print]").onclick = () => printOneLabel(f.querySelector("[data-prev]"));
    f.onsubmit = async (ev) => {
      ev.preventDefault();
      const body = { id, name_si: f.name_si.value.trim(), name_en: f.name_en.value.trim(), barcode: f.barcode.value.trim(), active: true };
      const dup = products().find((x) => x.id !== id && x.barcode === body.barcode);
      if (dup) { toast(`Barcode ${body.barcode} is already used by ${dup.name_en}`, "bad", 6000); return; }
      if (!navigator.onLine) { toast("Editing needs internet. / අන්තර්ජාලය අවශ්‍යයි.", "bad"); return; }
      try { setBoot(await rpc("admin_save_product", body)); toast(`${body.name_en} saved ✓`, "ok"); drawList(); }
      catch (e) { toast(e.message, "bad", 7000); }
    };
  };
  drawList();
  const f = document.getElementById("ni");
  document.getElementById("nscan").onclick = () => startCamera((code) => { document.getElementById("nbc").value = code; toast("Barcode " + code, "ok", 1500); });
  let confirming = false;
  f.oninput = () => { confirming = false; document.getElementById("niConfirm").innerHTML = ""; document.getElementById("niSave").textContent = "Add item / එක් කරන්න"; };
  f.onsubmit = async (e) => {
    e.preventDefault();
    const body = { name_si: f.name_si.value.trim(), name_en: f.name_en.value.trim(), barcode: f.barcode.value.trim() };
    if (!body.name_si || !body.name_en) { toast("Both names are needed", "bad"); return; }
    const dup = products().find((p) => p.name_en.toLowerCase() === body.name_en.toLowerCase() || p.name_si === body.name_si || (body.barcode && p.barcode === body.barcode));
    if (dup) { toast(`Already in the list: ${dup.name_en} (${dup.barcode})`, "bad", 6000); return; }
    if (!navigator.onLine) { toast("Adding an item needs internet. / අන්තර්ජාලය අවශ්‍යයි.", "bad", 6000); return; }
    const btn = document.getElementById("niSave");
    if (!confirming) {
      confirming = true;
      document.getElementById("niConfirm").innerHTML = `<div class="card" style="background:#fff8ec;color:#2b1d12"><b>Please confirm / තහවුරු කරන්න</b><br>
        ${esc(body.name_si)} / ${esc(body.name_en)}<br>Barcode: ${body.barcode ? esc(body.barcode) : "new code will be made"}</div>`;
      btn.textContent = "Confirm & add / තහවුරු කර එක් කරන්න"; return;
    }
    btn.disabled = true; btn.textContent = "Saving…";
    try {
      const r = await rpc("add_product", body);
      const added = r.added; delete r.added; setBoot(r);
      f.reset(); confirming = false; document.getElementById("niConfirm").innerHTML = ""; drawList();
      document.getElementById("niDone").innerHTML = `<div class="card found"><h2 style="margin-top:0">Added ✓ / එක් කළා</h2>
        <div class="label-sheet"><div class="label"><div><b>${esc(added.name_si)}</b> · ${esc(added.name_en)}</div>${code128svg(added.barcode)}<div class="small">${esc(added.barcode)}</div></div></div>
        <button class="block secondary noprint" id="niPrint">🖨 Print label / ලේබලය මුද්‍රණය</button>
        <a href="#move-PRODUCTION" class="noprint"><button class="block">Record production now / දැන් නිෂ්පාදනය ඇතුළත් කරන්න</button></a></div>`;
      document.getElementById("niPrint").onclick = () => { document.body.classList.add("print-label"); window.print(); setTimeout(() => document.body.classList.remove("print-label"), 1000); };
      document.getElementById("niDone").scrollIntoView({ behavior: "smooth" });
      toast(`${added.name_en} added – barcode ${added.barcode}`, "ok", 5000);
    } catch (er) { toast(er.network ? "No internet – try again when online" : er.message, "bad", 7000); }
    finally { btn.disabled = false; if (!confirming) btn.textContent = "Add item / එක් කරන්න"; }
  };
}

// ================================================================ my entries
function entryCard(e) {
  const m = e.movement; const t = MOVES[e.type];
  return `<div class="card entry ${e.status}" data-rid="${esc(e.rid)}">
    <div class="row"><span><span class="pill ${e.type}">${esc(titleOf(e)[0])}</span></span>
      <span style="text-align:right"><span class="st ${e.status}">${esc(STATUS[e.status][0])}</span></span></div>
    <div class="small muted">${esc(STATUS[e.status][1])}</div>
    <div style="margin-top:6px">${esc((LOC[effect(e).from || t.from] || ["?"])[0])} → <b>${esc((LOC[e.type === "DISPATCH" ? e.destination || "SHOP" : effect(e).to] || ["?"])[0])}</b></div>
    ${e.driver ? `<div class="small">🚚 Driver <b>${esc(e.driver)}</b>${e.vehicle ? ` · ${esc(e.vehicle)}` : ""}</div>` : ""}
    ${e.bill_no ? `<div style="margin-top:4px">🧾 Bill <b>${esc(e.bill_no)}</b></div>` : ""}
    ${(m ? m.items : e.items).map((i) => `<div style="display:flex;justify-content:space-between"><span>${esc(i.name_si)} / ${esc(i.name_en)}${i.batch_no ? `<br><span class="small muted">Batch ${esc(i.batch_no)} · MFD ${esc(i.mfd)} · EXP ${esc(i.exp)}${madeBy(i)}</span>` : ""}</span><b>${i.qty}${i.sent != null ? ` <span class="small muted">of ${i.sent} sent</span>` : ""}</b></div>`).join("")}
    ${e.received_by ? `<div class="small">✍ Received by <b>${esc(e.received_by)}</b></div>` : ""}
    <div class="small" style="margin-top:6px">👤 <b>${esc(e.user_name)}</b><br>🕒 Saved ${esc(e.saved_lk)} <span class="muted">Sri Lanka time</span>
      ${m && m.received_at_lk && e.offline ? `<br>☁ Reached server ${esc(m.received_at_lk)}` : ""}
      ${e.note ? `<br>📝 ${esc(e.note)}` : ""}${m ? `<br><span class="muted">Server record #${m.id}</span>` : ""}</div>
    ${e.message ? `<p class="${e.status === "synced" ? "small muted" : "err"}">${esc(e.message)}</p>` : ""}
    ${(e.type === "DISPATCH" || (e.type === "TRANSFER" && e.bill_no)) && e.status !== "attention" ? `<button class="block secondary" data-act="print">🖨 Print bill${e.type === "TRANSFER" && e.items.some((i) => i.batch_no) ? " + rack tokens" : isShopTokenBill(e.bill_no, e.destination) || billKind(e.bill_no) === "BR" ? " + item tokens" : ""} / PDF – බිල්පත මුද්‍රණය</button>` : ""}
    ${voidLine(e)}
    ${e.status === "attention" && e.type !== "RECEIPT" ? `<div class="row"><button class="secondary" data-act="edit">Fix quantity</button><button class="danger" data-act="discard">Discard</button></div>` : ""}
    ${e.status === "attention" && e.type === "RECEIPT" ? `<button class="danger block" data-act="discard">Remove from this phone</button>` : ""}
    ${e.status === "pending" && e.user_id !== (session() || {}).user_id ? `<p class="small err">Waiting for ${esc(e.user_name)} to sign in on this phone.</p>` : ""}
  </div>`;
}
function wireEntryActions(root) {
  root.querySelectorAll("[data-act]").forEach((b) => (b.onclick = () => {
    const rid = b.closest("[data-rid]").dataset.rid; const e = S.queue.find((x) => x.rid === rid); if (!e) return;
    if (b.dataset.act === "print") { printDeliveryNote(noteFromEntry(e)); return; }
    if (b.dataset.act === "discard") {
      S.queue = S.queue.filter((x) => x.rid !== rid); saveQueue(); toast("Discarded – nothing was posted", "info"); route();
    } else { // fix quantities to what is available, then retry (same entry ID - still counted once)
      const card = b.closest("[data-rid]");
      card.insertAdjacentHTML("beforeend", `<div class="card">${e.items.map((i, k) => {
        const s = (e.shortages || []).find((x) => x.product_id === i.product_id);
        return `<label>${esc(i.name_en)}${s ? ` (available ${s.available})` : ""}</label><input type="number" inputmode="numeric" min="0" data-k="${k}" value="${s ? s.available : i.qty}">`;
      }).join("")}<button class="block" data-fix>Save again</button></div>`);
      card.querySelector("[data-fix]").onclick = async () => {
        card.querySelectorAll("input[data-k]").forEach((inp) => (e.items[+inp.dataset.k].qty = Math.max(0, parseInt(inp.value, 10) || 0)));
        e.items = e.items.filter((i) => i.qty > 0);
        if (!e.items.length) { S.queue = S.queue.filter((x) => x.rid !== rid); saveQueue(); route(); return; }
        e.status = "pending"; e.message = ""; e.offline = false; saveQueue(); await syncAll(); route();
      };
    }
  }));
}
function viewEntries() {
  const draw = () => {
    const uid = (session() || {}).user_id;
    const list = S.queue.filter((e) => me().role === "ADMIN" || e.user_id === uid || e.status === "pending");
    const counts = (s) => list.filter((e) => e.status === s).length;
    $app.innerHTML = `<a href="#home"><button class="secondary">← Back</button></a>
      <h1>My entries on this phone<span class="si">මෙම දුරකථනයේ සටහන්</span></h1>
      <p><span class="st pending">${counts("pending")} pending</span> <span class="st synced">${counts("synced")} synced</span>
         <span class="st attention">${counts("attention") + counts("review")} need attention</span></p>
      <button class="block" id="syncNow">↻ Sync now / දැන් සමමුහුර්ත කරන්න</button>
      ${list.length ? list.map(entryCard).join("") : `<p class="muted">No entries yet.</p>`}
      ${counts("synced") > 20 ? `<button class="block ghost" id="clean">Remove synced entries older than 7 days from this phone</button>` : ""}`;
    wireEntryActions($app);
    document.getElementById("syncNow").onclick = () => { if (!navigator.onLine) toast("Still offline", "bad"); syncAll(); };
    const c = document.getElementById("clean");
    if (c) c.onclick = () => { const cut = Date.now() - 7 * 864e5;
      S.queue = S.queue.filter((e) => !(e.status === "synced" && (e.synced_at || 0) < cut)); saveQueue(); draw(); };
  };
  onDataChanged = () => { renderNet(); draw(); };
  draw();
}

// ================================================================ delete a wrong bill or entry (staff ask, the Admin approves; stock goes back)
const VOID = ["Delete a wrong bill / entry", "වැරදි බිල්පතක් / සටහනක් මැකීම"];
const VOID_STATE = {
  PENDING: ["Waiting for the Admin", "Admin අනුමත කරනකම්", "pending"], DELETED: ["Deleted ✓ – stock went back", "මැකුවා ✓ – තොගය ආපසු ගියා", "cancelled"],
  REJECTED: ["Not deleted – Admin refused", "මැකුවේ නැහැ – Admin ප්‍රතික්ෂේප කළා", "attention"],
};
function voidLine(e) { // on "My entries": where the request stands, or the way to ask
  if (!e.movement || !["synced", "review"].includes(e.status) || e.type === "RECEIPT") return "";
  const v = ((S.boot && S.boot.voids) || []).find((x) => x.request_id === e.rid), st = v && VOID_STATE[v.state];
  if (v && v.state !== "WITHDRAWN" && v.state !== "REJECTED") return `<p class="small" style="margin:8px 0 0"><span class="st ${st[2]}">🗑 ${esc(st[0])}</span> <span class="si">${esc(st[1])}</span>${v.by ? ` ${esc(v.by)} · ${esc(v.at_lk || "")}` : ""}</p>`;
  return `${v && v.state === "REJECTED" ? `<p class="small" style="margin:8px 0 0"><span class="st ${st[2]}">${esc(st[0])}</span>${v.note ? ` “${esc(v.note)}”` : ""}</p>` : ""}
    <a href="#void-${e.movement.id}"><button class="block secondary" style="margin-top:8px">🗑 ${me().role === "ADMIN" ? "Delete / මකන්න" : "Wrong? Ask to delete / වැරදියි, මකන්න ඉල්ලන්න"}</button></a>`;
}
function voidTitle(m) { return titleOf({ type: m.type, bill_no: m.bill_no, destination: m.dest }); }
function voidBody(m) {
  const to = m.type === "DISPATCH" ? m.dest_name || "Main Shop" : (LOC[m.to] || [m.to])[0];
  return `<div class="row"><span><span class="pill ${m.type}">${esc(voidTitle(m)[0])}</span></span>${m.bill_no ? `<b style="flex:0 0 auto">🧾 ${esc(m.bill_no)}</b>` : ""}</div>
    <div class="small">${esc(m.type === "PRODUCTION" ? LOC.BAKERY[0] : m.from_name || "")} → <b>${esc(to)}</b> · 👤 ${esc(m.user_name)} · ${esc((m.saved_at_lk || "").slice(0, 16))}</div>
    ${m.items.map((i) => `<div style="display:flex;justify-content:space-between"><span>${esc(i.name_si)} / ${esc(i.name_en)}${i.batch_no ? ` <span class="small muted">${esc(i.batch_no)}</span>` : ""}</span><b>${num(i.qty)}</b></div>`).join("")}
    ${m.note ? `<div class="small">📝 ${esc(m.note)}</div>` : ""}${m.receipt ? `<div class="small">✅ Received by ${esc(m.receipt.received_by_name)} – the receipt is deleted too / භාරගත් සටහනත් මැකෙනවා</div>` : ""}
    ${m.status === "REVIEW" ? `<div class="small err">Needs review – not counted in stock</div>` : ""}`;
}
const voidShort = (pv) => pv.places.some((x) => x.after < 0);
function voidPreview(pv) {
  const sign = (n) => (n > 0 ? "+" : "−") + num(Math.abs(n));
  return `<table style="margin-top:8px"><tr><th>Stock after deleting<span class="si">මැකුවාට පස්සේ තොගය</span></th><th class="n">Now</th><th class="n">+ / −</th><th class="n">After</th></tr>
    ${pv.places.map((x) => `<tr><td>${pname(x)}<div class="small muted">${esc(x.loc_en)}</div></td><td class="n">${num(x.now)}</td><td class="n"><b>${sign(x.qty)}</b></td><td class="n ${x.after < 0 ? "err" : ""}"><b>${num(x.after)}</b></td></tr>`).join("")
      || `<tr><td colspan="4">No change in stock / තොගයේ වෙනසක් නැහැ</td></tr>`}</table>
    ${pv.bags.length ? `<p class="small">🛍 Bags back / බෑග් ආපසු: ${pv.bags.map((x) => `${esc(x.name_en)} <b>+${num(x.qty)}</b>`).join(", ")}</p>` : ""}
    ${voidShort(pv) ? `<p class="err">Cannot delete yet: these pieces were already used by later bills. Delete those bills first, or choose them together.
      <span class="si">තාම මකන්න බැහැ: මේ කෑලි පස්සේ දාපු බිල්පත් වලට ගිහින්. ඒ බිල්පත් කලින් මකන්න, නැත්නම් එකටම තෝරන්න.</span></p>` : ""}`;
}
async function viewVoid(preId) {
  const adm = me().role === "ADMIN", t = todayLk(); preId = +preId || 0;
  $app.innerHTML = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a><h1>${bi(VOID)}</h1>
    <p class="small">${adm ? "Choose the wrong entries. The stock goes back to where it was. The record stays below under Deleted.<span class=\"si\">වැරදි සටහන් තෝරන්න. තොගය තිබුණු තැනටම ආපසු යනවා. මැකූ ඒවා පහළ ලැයිස්තුවේ තියෙනවා.</span>"
      : "Ask the Admin to delete your own wrong entry. The stock changes only after the Admin approves.<span class=\"si\">ඔබ වැරදියට දාපු සටහනක් මකන්න Adminගෙන් ඉල්ලන්න. Admin අනුමත කළාට පස්සේ විතරයි තොගය වෙනස් වෙන්නේ.</span>"}</p>
    <div id="vWait"></div>
    <div class="card"><div class="row"><div><label>From / සිට</label><input type="date" id="vf" value="${lkTime(Date.now() - 13 * 864e5).slice(0, 10)}" max="${t}"></div><div><label>To / දක්වා</label><input type="date" id="vt" value="${t}" max="${t}"></div></div></div>
    <div id="vList"></div><div id="vCheck"></div><div id="vDone"></div>`;
  const el = (id) => document.getElementById(id), picked = new Set();
  if (!navigator.onLine) { el("vList").innerHTML = `<p class="err">Deleting needs internet. / මකන්න අන්තර්ජාලය අවශ්‍යයි.</p>`; return; }
  let data = null, seq = 0;
  const failed = (e) => toast(e.network ? "No internet – try again / අන්තර්ජාලය නැත" : e.message, "bad", 8000);
  const done = async (msg) => { toast(msg, "ok", 5000); picked.clear(); el("vCheck").innerHTML = ""; preId = 0; await load(); refreshBoot().catch(() => {}); };
  // two taps on the same button: the second one does it
  const twice = (btn, text, act) => { btn.onclick = async () => {
    if (!btn.dataset.sure) { btn.dataset.sure = "1"; btn.dataset.was = btn.innerHTML; btn.innerHTML = text; return; }
    btn.disabled = true; try { await act(); } catch (e) { failed(e); if (btn.isConnected) { btn.disabled = false; delete btn.dataset.sure; btn.innerHTML = btn.dataset.was; } }
  }; };
  async function check() {
    const box = el("vCheck"), ids = [...picked], my = ++seq;
    if (!ids.length) { box.innerHTML = ""; return; }
    box.innerHTML = `<div class="card">Checking… / පරීක්ෂා කරමින්…</div>`;
    let pv; try { pv = await rpc("void_check", { movement_ids: ids }); } catch (e) { if (my === seq) { box.innerHTML = ""; failed(e); } return; }
    if (my !== seq || !el("vCheck")) return;
    box.innerHTML = `<div class="card" style="border:2px solid var(--bad)"><b>${ids.length} chosen / තෝරපු ${ids.length}</b>${voidPreview(pv)}
      ${voidShort(pv) ? "" : `<label>Why? / හේතුව *</label><input id="vWhy" maxlength="300" placeholder="e.g. Trial / අත්හදා බැලීම"><button class="danger block" id="vDel">🗑 Delete and put the stock back / මකලා තොගය ආපසු දාන්න</button>`}</div>`;
    const b = el("vDel"); if (!b) return;
    twice(b, "Tap again to delete / මකන්න නැවත ඔබන්න", async () => {
      const why = el("vWhy").value.trim();
      if (!why) { el("vWhy").focus(); throw new Error("Write the reason / හේතුව ලියන්න"); }
      const r = await rpc("void_decide", { movement_ids: ids, action: "DELETE", reason: why });
      await done(`Deleted ✓ ${r.deleted || ids.length} – stock went back / මැකුවා, තොගය ආපසු ගියා`);
    });
  }
  function draw() {
    el("vWait").innerHTML = data.waiting.length ? `<div class="card" style="border-left:6px solid ${adm ? "var(--bad)" : "#d89b1d"}"><h2 style="margin-top:0">${adm ? "Waiting for your approval" : "Waiting for the Admin"} (${data.waiting.length})<span class="si">${adm ? "ඔබේ අනුමැතිය බලාපොරොත්තුවෙන්" : "Admin අනුමත කරනකම්"}</span></h2>
      ${data.waiting.map((m) => `<div class="card" data-w="${m.id}">${voidBody(m)}<p style="margin:8px 0 0">❗ <b>${esc(m.void.reason)}</b><br><span class="small muted">${esc(m.void.asked_by)} · ${esc((m.void.asked_at_lk || "").slice(0, 16))}</span></p>
        ${adm ? `${voidPreview(m.preview)}<input data-note maxlength="300" placeholder="Admin note (optional) / සටහන" style="margin:8px 0">
          <div class="row">${voidShort(m.preview) ? "" : `<button class="danger" data-ok>Approve – delete / අනුමතයි, මකන්න</button>`}<button class="secondary" data-no>Do not delete / මකන්න එපා</button></div>`
        : `<button class="secondary block" data-back>Take the request back / ඉල්ලීම අයින් කරන්න</button>`}</div>`).join("")}</div>` : "";
    el("vWait").querySelectorAll("[data-w]").forEach((c) => {
      const id = +c.dataset.w, note = () => (c.querySelector("[data-note]") || {}).value || "", on = (q, text, f) => { const b = c.querySelector(q); if (b) twice(b, text, f); };
      on("[data-ok]", "Tap again to delete / නැවත ඔබන්න", async () => { await rpc("void_decide", { movement_ids: [id], action: "DELETE", reason: note() }); await done("Approved ✓ – stock went back / තොගය ආපසු ගියා"); });
      on("[data-no]", "Tap again / නැවත ඔබන්න", async () => { await rpc("void_decide", { movement_ids: [id], action: "REJECT", reason: note() }); await done("Kept – nothing changed / වෙනසක් නැහැ"); });
      on("[data-back]", "Tap again / නැවත ඔබන්න", async () => { await rpc("void_ask", { movement_id: id, withdraw: true }); await done("Request taken back / ඉල්ලීම අයින් කළා"); });
    });
    const row = (m) => adm ? `<label class="card entry" style="display:flex;gap:12px;align-items:flex-start;font-weight:400"><input type="checkbox" data-pick="${m.id}" ${picked.has(m.id) ? "checked" : ""} style="width:28px;height:28px;min-height:28px;flex:0 0 28px;margin:2px 0 0"><span style="flex:1;min-width:0">${voidBody(m)}</span></label>`
      : `<div class="card entry" data-e="${m.id}">${voidBody(m)}${m.void && m.void.state === "REJECTED" ? `<p class="small err">Admin refused / ප්‍රතික්ෂේප කළා${m.void.note ? `: “${esc(m.void.note)}”` : ""}</p>` : ""}<button class="secondary block" data-ask style="margin-top:8px">🗑 Ask to delete / මකන්න ඉල්ලන්න</button></div>`;
    el("vList").innerHTML = `<div class="row"><h2>${adm ? "Entries" : "Your entries"} (${data.entries.length})<span class="si">සටහන්</span></h2>${adm && data.entries.length > 1 ? `<button class="secondary" id="vAll" style="flex:0 0 auto">${picked.size ? "Clear / අයින් කරන්න" : "Choose all / ඔක්කොම"}</button>` : ""}</div>
      ${data.entries.map(row).join("") || `<p class="muted">Nothing here. / මුකුත් නැහැ.</p>`}`;
    el("vList").querySelectorAll("[data-pick]").forEach((c) => (c.onchange = () => { c.checked ? picked.add(+c.dataset.pick) : picked.delete(+c.dataset.pick); const all = el("vAll"); if (all) all.textContent = picked.size ? "Clear / අයින් කරන්න" : "Choose all / ඔක්කොම"; check(); }));
    if (el("vAll")) el("vAll").onclick = () => { if (picked.size) picked.clear(); else data.entries.slice(0, 100).forEach((m) => picked.add(m.id)); draw(); check(); };
    el("vList").querySelectorAll("[data-ask]").forEach((b) => (b.onclick = () => {
      const c = b.closest("[data-e]"); b.remove();
      c.insertAdjacentHTML("beforeend", `<label>Why is it wrong? / වැරදි මොකක්ද? *</label><input maxlength="300" data-why><button class="block" data-send>Send to the Admin / Admin ට යවන්න</button>`);
      const why = c.querySelector("[data-why]"), send = c.querySelector("[data-send]"); why.focus();
      send.onclick = async () => {
        if (!why.value.trim()) { toast("Write why it is wrong / හේතුව ලියන්න", "bad"); why.focus(); return; }
        send.disabled = true;
        try { await rpc("void_ask", { movement_id: +c.dataset.e, reason: why.value }); await done("Sent to the Admin ✓ / Admin ට යැව්වා"); } catch (e) { failed(e); send.disabled = false; }
      };
    }));
    el("vDone").innerHTML = data.deleted.length ? `<h2>Deleted (${data.deleted.length})<span class="si">මැකූ ඒවා</span></h2>${data.deleted.map((m) => `<div class="card entry" style="opacity:.8">${voidBody(m)}
      <p class="small" style="margin:8px 0 0">🗑 <b>${esc(m.void.reason)}</b><br>${m.void.asked_by !== m.void.by ? `Asked by ${esc(m.void.asked_by)} · ` : ""}Deleted by <b>${esc(m.void.by)}</b> · ${esc((m.void.at_lk || "").slice(0, 16))}${m.void.note && m.void.note !== m.void.reason ? `<br>“${esc(m.void.note)}”` : ""}</p></div>`).join("")}` : "";
  }
  async function load() {
    const my = ++seq; if (!data) el("vList").innerHTML = "Loading…";
    try {
      const r = await rpc("void_list", { from: el("vf").value, to: el("vt").value, id: preId || undefined });
      if (my !== seq || !el("vList")) return; data = r;
    } catch (e) { if (el("vList") && !data) el("vList").innerHTML = `<p class="err">${esc(e.network ? "No internet / අන්තර්ජාලය නැත" : e.message)}</p>`; else failed(e); return; }
    [...picked].forEach((id) => { if (!data.entries.some((m) => m.id === id)) picked.delete(id); });
    if (preId && adm && data.entries.some((m) => m.id === preId)) picked.add(preId);
    draw(); if (picked.size) { await check(); if (preId && el("vCheck")) el("vCheck").scrollIntoView({ block: "center" }); }
    if (preId && !adm) { const c = el("vList").querySelector(`[data-e="${preId}"]`); if (c) { c.querySelector("[data-ask]").click(); c.scrollIntoView({ block: "center" }); } }
  }
  el("vf").onchange = el("vt").onchange = () => { picked.clear(); el("vCheck").innerHTML = ""; preId = 0; load(); };
  load();
}

// ================================================================ rack tokens (2 x 2 in, 3 columns, 1 cm gap, 12 per A4)
function racks(qty, size) { const out = []; size = Math.max(1, +size || qty); for (let left = qty; left > 0; left -= size) out.push(Math.min(size, left)); return out; }
function prodBatches(pid) { return ((S.boot && S.boot.prod_batches) || []).filter((b) => b.product_id === pid); }
function rackSize(p) { const mine = LS.get("racks", {}); return mine[p.id] || p.rack_size || ""; }
function rememberRack(pid, n) { const mine = LS.get("racks", {}); mine[pid] = n; LS.set("racks", mine); }
function tokenSheets(n) {
  const toks = [];
  n.items.forEach((i) => { if (!i.batch_no) return; const r = racks(i.qty, i.rack_size);
    r.forEach((q, k) => toks.push({ ...i, rq: q, k: k + 1, of: r.length })); });
  if (!toks.length) return "";
  return printTokenSheets(toks, (t) => `<div class="tk">
    <div class="tk-co">NEW MONIS BAKERY</div><div class="tk-si">${esc(t.name_si)}</div><div class="tk-en">${esc(t.name_en)}</div>
    <table><tr><td>Batch / කාණ්ඩය</td><td>${esc(t.batch_no)}</td></tr><tr><td>MFD / නිෂ්පාදිත</td><td>${esc(t.mfd)}</td></tr>
      <tr><td>EXP / කල් ඉකුත්</td><td>${esc(t.exp)}</td></tr><tr><td>Qty / ප්‍රමාණය</td><td>${t.rq} pcs</td></tr>
      <tr><td>Rack / රාක්කය</td><td>${t.k} of ${t.of}</td></tr><tr><td>Bill / බිල්පත</td><td>${esc(n.bill_no)}</td></tr></table>
    <div class="tk-sg">Sign / අත්සන: ______________</div>
    <div class="tk-bc">${code128svg(t.batch_no)}<div>${esc(t.batch_no)}</div></div></div>`);
}

function printTokenSheets(items, renderToken, perPage = 12, cls = "") {
  const pages = [];
  for (let i = 0; i < items.length; i += perPage) {
    pages.push(`<div class="tk-sheet${cls ? " " + cls : ""}">${items.slice(i, i + perPage).map(renderToken).join("")}</div>`);
  }
  return pages.join("");
}
const isShopTokenBill = (bill, dest) => (!dest || dest === "SHOP") && /^DN\d{6}-[A-Z2-9]{4}$/.test(bill);
const shopItemToken = (bill, productId) => `T-${bill.slice(2).replace("-", "")}-${Number(productId).toString(36).toUpperCase()}`;

// Branch delivery bill: one token per tray / pack (quantity split by "per token").
// 2.5 in x 2.5 in, 2 columns, 1 cm gap between columns, 8 per A4.
function branchTokenSheets(n, to, from) {
  const toks = [];
  n.items.forEach((i) => { const p = productById(i.product_id) || {};
    const r = racks(i.qty, i.rack_size || p.rack_size || i.qty); r.forEach((q, k) => toks.push({ ...i, rq: q, k: k + 1, of: r.length })); });
  if (!toks.length) return "";
  return printTokenSheets(toks, (t) => `<div class="tk tk-br">
    <div class="tk-co">NEW MONIS BAKERY &amp; RESTAURANT</div>
    <div class="tk-si">${esc(t.name_si)}</div><div class="tk-en">${esc(t.name_en)}</div>
    <div class="tk-qty">${t.rq} <span>pcs / කෑලි</span></div>
    <table>
      <tr><td>Batch / කාණ්ඩය</td><td>${esc(t.batch_no || "–")}</td></tr>
      ${t.batch_no ? `<tr><td>MFD → EXP</td><td>${esc(t.mfd)} → ${esc(t.exp)}</td></tr>` : ""}
      <tr><td>Bill / බිල්පත</td><td>${esc(n.bill_no)}</td></tr>
      <tr><td>Date / දිනය</td><td>${esc((n.saved_lk || "").slice(0, 16))}</td></tr>
      <tr><td>From / සිට</td><td>${esc(from[0].replace(/ \(.*\)$/, ""))}</td></tr>
      <tr><td>To / වෙත</td><td>${esc(to[0])}</td></tr>
      <tr><td>Sent by / යැවූයේ</td><td>${esc(n.user_name || "")}</td></tr>
      <tr><td>Token / ටෝකනය</td><td>${t.k} of ${t.of}</td></tr></table>
    <div class="tk-bc">${code128svg(n.bill_no)}<div>${esc(n.bill_no)}</div></div></div>`, 8, "tk-sheet-br");
}
function shopTokenSheets(n) {
  if (!isShopTokenBill(n.bill_no, n.dest)) return "";
  return printTokenSheets(n.items, (i) => {
    const code = shopItemToken(n.bill_no, i.product_id);
    return `<div class="tk tk-item">
      <div class="tk-co">NEW MONIS BAKERY</div>
      <div class="tk-si">${esc(i.name_si)}</div><div class="tk-en">${esc(i.name_en)}</div>
      <div class="tk-qty">${esc(i.qty)} pcs / කෑලි</div>
      <div>Main Shop / ප්‍රධාන සාප්පුව</div><div>Bill / බිල්පත <b>${esc(n.bill_no)}</b></div>
      <div class="tk-bc">${code128svg(code)}<div>${esc(code)}</div></div></div>`;
  });
}

// ================================================================ delivery note (print / PDF)
function genBill(prefix = "DN") {
  const d = lkTime(Date.now()); const A = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
  const r = crypto.getRandomValues(new Uint8Array(4));
  return prefix + d.slice(2, 4) + d.slice(5, 7) + d.slice(8, 10) + "-" + Array.from(r, (x) => A[x % A.length]).join("");
}
const noteFromEntry = (e) => ({ bill_no: e.bill_no, saved_lk: e.saved_lk, user_name: e.user_name, note: e.note,
  items: e.movement && e.movement.items && e.movement.items.some((i) => i.batch_no) ? e.movement.items : e.items, synced: e.status === "synced",
  type: e.type, src: e.type === "TRANSFER" ? "PRODUCTION" : e.source || "PRODUCTION", dest: e.type === "TRANSFER" ? "MINI" : e.destination || "SHOP",
  driver: e.driver, vehicle: e.vehicle, preset: e.preset_name, role: (ROLE[me() && me().role] || [""])[0] });
const noteFromServer = (m) => ({ bill_no: m.bill_no, saved_lk: m.saved_at_lk, user_name: m.user_name, note: m.note, items: m.items, synced: true,
  type: m.type, src: m.from || "PRODUCTION", dest: m.dest || "SHOP", driver: m.driver, vehicle: m.vehicle, preset: m.preset_name, role: (ROLE[m.user_role] || [""])[0] });
function printDeliveryNote(n) {
  const total = n.items.reduce((a, i) => a + i.qty, 0);
  let el = document.getElementById("printArea"); if (!el) { el = document.createElement("div"); el.id = "printArea"; document.body.appendChild(el); }
  if (n.type === "TRANSFER") return printMiniBill(n, total, el);
  if ((n.dest && n.dest !== "SHOP") || ["RT", "TR"].includes(billKind(n.bill_no))) return printBranchBill(n, total, el);
  el.innerHTML = `<div class="dn">
    <div class="dn-head"><div><b class="dn-co">New Monis Bakery &amp; Restaurant (Pvt) Ltd</b><br>
      <span class="dn-title">DELIVERY NOTE / බෙදාහැරීමේ පත්‍රිකාව</span><br>Production Store → Main Shop (direct)<br>නිෂ්පාදන ගබඩාව → ප්‍රධාන සාප්පුව</div>
      <div class="dn-bill">${code128svg(n.bill_no)}<div><b>${esc(n.bill_no)}</b></div></div></div>
    <table class="dn-meta"><tr><td>Bill No / බිල් අංකය</td><td><b>${esc(n.bill_no)}</b></td></tr>
      <tr><td>Date &amp; time / දිනය සහ වේලාව</td><td><b>${esc(n.saved_lk)}</b> (Sri Lanka)</td></tr>
      ${n.note ? `<tr><td>Note / සටහන</td><td>${esc(n.note)}</td></tr>` : ""}</table>
    <table class="dn-items"><tr><th>#</th><th>Item / භාණ්ඩය</th><th>Barcode</th><th class="n">Qty sent<br>යැවූ</th><th class="n">Qty received<br>ලැබුණු</th></tr>
      ${n.items.map((i, k) => `<tr><td>${k + 1}</td><td>${esc(i.name_si)}<br>${esc(i.name_en)}</td><td>${esc(i.barcode || "")}</td><td class="n"><b>${i.qty}</b></td><td class="n"></td></tr>`).join("")}
      <tr><td></td><td><b>Total pieces / මුළු කෑලි</b></td><td></td><td class="n"><b>${total}</b></td><td></td></tr></table>
    <table class="dn-sign"><tr><td><b>Sent by / යැවූයේ</b><br>${esc(n.user_name)}<br><br>Signature: ______________________<br>Date/time: ${esc(n.saved_lk)}</td>
      <td><b>Received by / භාරගත්තේ</b><br>Name: ______________________<br><br>Signature: ______________________<br>Date/time: ______________________</td></tr></table>
    <p class="dn-foot">Shop: open "Receive delivery" and scan this bill.${isShopTokenBill(n.bill_no, n.dest) ? " Scan each item's token to select its row." : ""} Count each item, enter the actual quantities and confirm.${n.synced ? "" : " (Saved on the sender's phone – will sync to the server.)"}</p></div>
    ${shopTokenSheets(n)}`;
  document.body.classList.add("print-note");
  const done = () => document.body.classList.remove("print-note");
  window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
  try { window.print(); } catch (_) { toast("Printing is not available here", "bad"); done(); }
}

function printMiniBill(n, total, el) {
  el.innerHTML = `<div class="dn">
    <div class="dn-head"><div><b class="dn-co">New Monis Bakery &amp; Restaurant (Pvt) Ltd</b><br>
      <span class="dn-title">MINI STORE TRANSFER BILL<br>කුඩා ගබඩාවට යැවීමේ බිල්පත</span><br>${esc(LOC.PRODUCTION[0])} → <b>${esc(LOC.MINI[0])}</b><br>${esc(LOC.PRODUCTION[1])} → ${esc(LOC.MINI[1])}</div>
      <div class="dn-bill">${code128svg(n.bill_no)}<div><b>${esc(n.bill_no)}</b></div></div></div>
    <table class="dn-meta"><tr><td>Bill No / බිල් අංකය</td><td><b>${esc(n.bill_no)}</b></td></tr>
      <tr><td>Date &amp; time / දිනය සහ වේලාව</td><td><b>${esc(n.saved_lk)}</b> (Sri Lanka)</td></tr>
      <tr><td>Prepared by (signed in) / සකස් කළේ</td><td><b>${esc(n.user_name)}</b>${n.role ? ` (${esc(n.role)})` : ""}</td></tr>
      ${n.note ? `<tr><td>Note / සටහන</td><td>${esc(n.note)}</td></tr>` : ""}</table>
    ${n.items.some((i) => i.batch_no) ? `<table class="dn-items dn-batch"><tr><th>#</th><th>Item / භාණ්ඩය</th><th>Batch No<br>කාණ්ඩ අංකය</th><th>MFD<br>නිෂ්පාදිත</th><th>EXP<br>කල් ඉකුත්</th><th class="n">Racks<br>රාක්ක</th><th class="n">Qty<br>ප්‍රමාණය</th><th class="n">Checked<br>පරීක්ෂා</th></tr>
      ${n.items.map((i, k) => `<tr><td>${k + 1}</td><td>${esc(i.name_si)}<br>${esc(i.name_en)}</td><td><b>${esc(i.batch_no || "")}</b></td><td>${esc(i.mfd || "")}</td><td>${esc(i.exp || "")}</td>
        <td class="n">${i.batch_no ? racks(i.qty, i.rack_size).length : ""}</td><td class="n"><b>${i.qty}</b></td><td></td></tr>`).join("")}
      <tr><td></td><td><b>Total / එකතුව</b></td><td></td><td></td><td></td><td class="n"><b>${n.items.reduce((a, i) => a + (i.batch_no ? racks(i.qty, i.rack_size).length : 0), 0)}</b></td><td class="n"><b>${total}</b></td><td></td></tr></table>`
    : `<table class="dn-items"><tr><th>#</th><th>Item / භාණ්ඩය</th><th>Barcode</th><th class="n">Qty sent<br>යැවූ</th><th class="n">Qty checked<br>පරීක්ෂා කළ</th></tr>
      ${n.items.map((i, k) => `<tr><td>${k + 1}</td><td>${esc(i.name_si)}<br>${esc(i.name_en)}</td><td>${esc(i.barcode || "")}</td><td class="n"><b>${i.qty}</b></td><td class="n"></td></tr>`).join("")}
      <tr><td></td><td><b>Total pieces / මුළු කෑලි</b></td><td></td><td class="n"><b>${total}</b></td><td></td></tr></table>`}
    <table class="dn-sign"><tr><td><b>Sent by / යැවූයේ</b><br>${esc(n.user_name)}<br><br>Signature: ______________________<br>${esc(n.saved_lk.slice(0, 16))}</td>
      <td><b>Checked at Mini Store / පරීක්ෂා කළේ</b><br>Name: ______________________<br><br>Signature: ______________________<br>Date/time: ______________________</td></tr></table>
    <p class="dn-foot">Stock moved to the Mini Store when this bill was saved. ${n.items.some((i) => i.batch_no) ? "Each rack has a token with the same batch number, dates and quantity (printed with this bill). " : ""}Keep this bill with the goods.${n.synced ? "" : " (Saved on the sender's phone – will sync to the server.)"}</p></div>
    ${tokenSheets(n)}`;
  document.body.classList.add("print-note");
  const done = () => document.body.classList.remove("print-note");
  window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
  try { window.print(); } catch (_) { toast("Printing is not available here", "bad"); done(); }
}

function printBranchBill(n, total, el) {
  const to = LOC[n.dest] || [n.dest, ""], from = LOC[n.src || "PRODUCTION"] || LOC.PRODUCTION;
  const hasB = n.items.some((i) => i.batch_no);
  el.innerHTML = `<div class="dn">
    <div class="dn-head"><div><b class="dn-co">New Monis Bakery &amp; Restaurant (Pvt) Ltd</b><br>
      <span class="dn-title">${billKind(n.bill_no) === "RT" ? "RETURN BILL<br>ආපසු යැවීමේ බිල්පත" : billKind(n.bill_no) === "TR" ? "BRANCH TRANSFER BILL<br>ශාඛා මාරු බිල්පත" : "BRANCH DELIVERY BILL<br>ශාඛා බෙදාහැරීමේ බිල්පත"}</span><br>${esc(from[0])} → <b>${esc(to[0])}</b><br>${esc(from[1])} → ${esc(to[1])}</div>
      <div class="dn-bill">${code128svg(n.bill_no)}<div><b>${esc(n.bill_no)}</b></div></div></div>
    <table class="dn-meta"><tr><td>Bill No / බිල් අංකය</td><td><b>${esc(n.bill_no)}</b></td></tr>
      <tr><td>Date &amp; time / දිනය සහ වේලාව</td><td><b>${esc(n.saved_lk)}</b> (Sri Lanka)</td></tr>
      <tr><td>From / සිට</td><td><b>${esc(from[0])}</b> – ${esc(from[1])}</td></tr>
      <tr><td>To / වෙත</td><td><b>${esc(to[0])}</b> – ${esc(to[1])}</td></tr>
      <tr><td>Driver / රියදුරු</td><td><b>${esc(n.driver || "")}</b>${n.vehicle ? ` · Vehicle ${esc(n.vehicle)}` : ""}</td></tr>
      <tr><td>Prepared by (signed in) / සකස් කළේ</td><td><b>${esc(n.user_name)}</b>${n.role ? ` (${esc(n.role)})` : ""}</td></tr>
      ${n.preset ? `<tr><td>Preset used / භාවිත කළ ලැයිස්තුව</td><td>${esc(n.preset)}</td></tr>` : ""}
      ${n.note ? `<tr><td>Note / සටහන</td><td>${esc(n.note)}</td></tr>` : ""}</table>
    <table class="dn-items${hasB ? " dn-batch" : ""}"><tr><th>#</th><th>Item / භාණ්ඩය</th>${hasB ? "<th>Batch No<br>කාණ්ඩ අංකය</th><th>MFD<br>නිෂ්පාදිත</th><th>EXP<br>කල් ඉකුත්</th>" : "<th>Barcode</th>"}${n.items.some((i) => i.reason) ? "<th>Reason<br>හේතුව</th>" : ""}<th class="n">Qty sent<br>යැවූ</th><th class="n">Qty received<br>ලැබුණු</th></tr>
      ${n.items.map((i, k) => `<tr><td>${k + 1}</td><td>${esc(i.name_si)}<br>${esc(i.name_en)}</td>${hasB ? `<td><b>${esc(i.batch_no || "")}</b></td><td>${esc(i.mfd || "")}</td><td>${esc(i.exp || "")}</td>` : `<td>${esc(i.barcode || "")}</td>`}${n.items.some((x) => x.reason) ? `<td>${i.reason ? `${REASON[i.reason][0]}<br>${REASON[i.reason][1]}` : ""}</td>` : ""}<td class="n"><b>${i.qty}</b></td><td class="n"></td></tr>`).join("")}
      <tr><td></td><td><b>Total pieces / මුළු කෑලි</b></td>${hasB ? "<td></td><td></td><td></td>" : "<td></td>"}${n.items.some((x) => x.reason) ? "<td></td>" : ""}<td class="n"><b>${total}</b></td><td></td></tr></table>
    <table class="dn-sign dn-sign3"><tr><td><b>Prepared by / සකස් කළේ</b><br>${esc(n.user_name)}<br><br>Signature: ____________<br>${esc(n.saved_lk.slice(0, 16))}</td>
      <td><b>Driver / රියදුරු</b><br>${esc(n.driver || "")}<br><br>Signature: ____________<br>Date/time: ____________</td>
      <td><b>Received by / භාරගත්තේ</b><br>Name: ____________<br><br>Signature: ____________<br>Date/time: ____________</td></tr></table>
    <p class="dn-foot">Branch: open the New Monis app → "Receive delivery", scan this barcode, check each item and confirm. The person who confirms and the time are recorded and shown to the Admin.${billKind(n.bill_no) === "BR" ? " Each tray / pack has a token with the item, batch and quantity (printed with this bill)." : ""}${n.synced ? "" : " (Saved on the sender's phone – will sync to the server.)"}</p></div>
    ${billKind(n.bill_no) === "BR" ? branchTokenSheets(n, to, from) : ""}`;
  document.body.classList.add("print-note");
  const done = () => document.body.classList.remove("print-note");
  window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
  try { window.print(); } catch (_) { toast("Printing is not available here", "bad"); done(); }
}

// ================================================================ Branch bill: Production Store / Mini Store (Storekeeper) or Shop (Manager) -> Branch
function viewBranchBill() {
  const myLoc = me().location;
  const srcs = me().role === "MANAGER" ? [myLoc && isBranch(myLoc) ? myLoc : "SHOP"]
    : me().role === "ADMIN" ? ["PRODUCTION", "MINI", "SHOP", ...branches(false).map((b) => b.code)] : ["PRODUCTION", "MINI"];
  const destOpts = (src) => isBranch(src)
    ? [["SHOP", "Main Shop (return) – ප්‍රධාන සාප්පුව (ආපසු)"], ...branches(false).filter((b) => b.code !== src).map((b) => [b.code, `${b.name_en} – ${b.name_si}`])]
    : branches(false).map((b) => [b.code, `${b.name_en} – ${b.name_si}`]);
  const isReturn = () => isBranch(st.src) && document.getElementById("bbBranch").value === "SHOP";
  const brs = branches(false), presets = ((S.boot && S.boot.presets) || []).filter((p) => p.active);
  const back = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a>`;
  if (!brs.length) { $app.innerHTML = `${back}<div class="card"><p>No branches yet. / තවම ශාඛා නැත.</p><a href="#branches"><button class="block">Add a branch / ශාඛාවක් එක් කරන්න</button></a></div>`; return; }
  const st = { rows: [], preset: "", confirming: false, saving: false, src: srcs[0] };
  $app.innerHTML = `${back}<h1>${bi(isBranch(srcs[0]) && srcs.length === 1 ? ["Send / return (bill)", "යැවීම / ආපසු (බිල්පත)"] : MOVES.BRANCH.title)}</h1>
    <div class="card">
      <label>Send from / යවන්නේ කොහෙන්ද *</label>
      ${srcs.length > 1 ? `<div class="row wrap" id="bbSrc">${srcs.map((c) => `<button type="button" class="${c === st.src ? "" : "secondary"}" data-src="${c}">${esc(LOC[c][0])}<span class="si">${esc(LOC[c][1])}</span></button>`).join("")}</div>`
        : `<p><b>${esc(LOC[srcs[0]][0])}</b> – ${esc(LOC[srcs[0]][1])}</p>`}
      <label>Send to / යවන්නේ කොහාටද *</label><select id="bbBranch"></select>
      <label>Driver name / රියදුරුගේ නම *</label><input id="bbDriver" maxlength="80" autocomplete="off">
      <label>Vehicle no. (optional) / වාහන අංකය</label><input id="bbVehicle" maxlength="30" autocapitalize="characters" autocomplete="off"></div>
    <div class="card">
      <label>Preset (saved item list) / සුරැකි ලැයිස්තුව</label>
      <select id="bbPreset"><option value="">— None / නැත —</option>${presets.map((p) => `<option value="${p.id}">${esc(p.name)}</option>`).join("")}</select>
      ${scannerHtml(true).replace("Scan barcode / බාර්කෝඩ් ස්කෑන් කරන්න", "Add another item / තවත් භාණ්ඩයක්")}<p id="bbFind" class="err"></p></div>
    <div class="card"><h2 style="margin-top:0">Items & quantities<span class="si">භාණ්ඩ සහ ප්‍රමාණ</span></h2>
      <div id="bbRows"></div>
      <label>Note (optional) / සටහන</label><input id="note" maxlength="500">
      <div id="confirm"></div><p id="bbErr" class="err"></p>
      <button class="block" id="save">Save bill / බිල්පත සුරකින්න</button>
      <p class="small muted">Bill number, date & time (Sri Lanka) and your name are added automatically. Works without internet.</p></div>`;
  const prodAvail = (pid, idx) => ((projectedBalances()[pid] || {})[st.src] || 0) - st.rows.reduce((a, r, i) => a + (i !== idx && r.product.id === pid ? (+r.qty || 0) : 0), 0);
  const reset = () => { st.confirming = false; document.getElementById("confirm").innerHTML = ""; document.getElementById("save").textContent = "Save bill / බිල්පත සුරකින්න"; };
  const tkCount = (r) => (/^\d+$/.test(r.qty) && +r.qty > 0 ? `→ <b>${racks(+r.qty, +r.rack || +r.qty).length}</b> token(s)` : "");
  function drawRows() {
    reset(); S.dirty = st.rows.length > 0;
    const el = document.getElementById("bbRows");
    el.innerHTML = st.rows.length ? st.rows.map((r, i) => `<div class="line" style="display:flex;justify-content:space-between;align-items:center;gap:8px;padding:8px 0;border-bottom:1px solid var(--line)">
        <div style="flex:1">${pname(r.product)}<div class="small muted">In ${esc(LOC[st.src][0])} / ඇති: <b>${prodAvail(r.product.id, i)}</b></div>
          ${st.src === "PRODUCTION" && prodBatches(r.product.id).length ? `<select data-b="${i}" style="margin-top:4px"><option value="">Batch – choose / කාණ්ඩය තෝරන්න</option>${prodBatches(r.product.id).map((b) => `<option value="${esc(b.batch_no)}" ${r.batch_no === b.batch_no ? "selected" : ""}>${esc(b.batch_no)} · MFD ${esc(b.mfd)} · EXP ${esc(b.exp)}</option>`).join("")}</select>${r.batch_no ? `<div class="small">Batch <b>${esc(r.batch_no)}</b> · EXP <b>${esc(r.exp)}</b></div>` : ""}` : ""}
          ${!isReturn() && !isBranch(st.src) ? `<div class="small" style="margin-top:4px">Per token / ටෝකනයකට <input type="number" inputmode="numeric" min="1" data-k="${i}" value="${esc(r.rack || "")}" placeholder="all" style="width:80px;display:inline-block;min-height:36px;padding:2px 6px"> <span data-tc="${i}">${tkCount(r)}</span></div>` : ""}
          ${isReturn() ? `<select data-r="${i}" style="margin-top:4px">${Object.keys(REASON).map((k) => `<option value="${k}" ${r.reason === k ? "selected" : ""}>${REASON[k][0]} / ${REASON[k][1]}</option>`).join("")}</select>` : ""}</div>
        <input type="number" inputmode="numeric" min="1" data-i="${i}" value="${esc(r.qty)}" placeholder="Qty" style="width:96px;text-align:center;font-size:22px;font-weight:800">
        <button class="secondary" data-x="${i}" style="flex:0 0 auto;min-height:48px;padding:4px 12px">✕</button></div>`).join("")
      : `<p class="muted">Choose a preset or scan items. / ලැයිස්තුවක් තෝරන්න හෝ ස්කෑන් කරන්න.</p>`;
    el.querySelectorAll("input[data-i]").forEach((inp) => {
      inp.oninput = () => { st.rows[+inp.dataset.i].qty = inp.value.trim(); reset(); };
      inp.addEventListener("input", () => { const c = el.querySelector(`[data-tc="${inp.dataset.i}"]`); if (c) c.innerHTML = tkCount(st.rows[+inp.dataset.i]); });
    });
    el.querySelectorAll("[data-x]").forEach((b) => (b.onclick = () => { st.rows.splice(+b.dataset.x, 1); drawRows(); }));
    el.querySelectorAll("select[data-r]").forEach((sl) => (sl.onchange = () => { st.rows[+sl.dataset.r].reason = sl.value; reset(); }));
    el.querySelectorAll("input[data-k]").forEach((inp) => {
      inp.oninput = () => { const r = st.rows[+inp.dataset.k]; r.rack = inp.value.trim(); reset();
        const c = el.querySelector(`[data-tc="${inp.dataset.k}"]`); if (c) c.innerHTML = tkCount(r); };
      inp.onchange = () => { const r = st.rows[+inp.dataset.k]; if (/^\d+$/.test(r.rack) && +r.rack > 0) rememberRack(r.product.id, +r.rack); };
    });
    el.querySelectorAll("select[data-b]").forEach((sl) => (sl.onchange = () => {
      const r = st.rows[+sl.dataset.b], b = prodBatches(r.product.id).find((x) => x.batch_no === sl.value);
      if (b) Object.assign(r, { batch_no: b.batch_no, mfd: b.mfd, exp: b.exp }); else { delete r.batch_no; delete r.mfd; delete r.exp; }
      const q = document.querySelector(`#bbRows input[data-i="${sl.dataset.b}"]`).value; drawRows();
      const inp = document.querySelector(`#bbRows input[data-i="${sl.dataset.b}"]`); if (inp) { inp.value = q; inp.focus(); } }));
  }
  const drawDest = () => { const d = document.getElementById("bbBranch"), was = d.value;
    d.innerHTML = `<option value="">Choose… / තෝරන්න</option>` + destOpts(st.src).map(([c, t]) => `<option value="${esc(c)}" ${c === was ? "selected" : ""}>${esc(t)}</option>`).join(""); };
  drawDest();
  document.getElementById("bbBranch").onchange = () => drawRows();
  document.getElementById("bbPreset").onchange = (ev) => {
    const p = presets.find((x) => String(x.id) === ev.target.value);
    st.preset = p ? p.name : "";
    if (p) {
      const keep = Object.fromEntries(st.rows.map((r) => [r.product.id, r.qty]));
      st.rows = p.product_ids.map((id) => productById(id)).filter((x) => x && x.active).map((x) => ({ product: x, qty: keep[x.id] || "", rack: String(rackSize(x) || "") }));
    }
    drawRows();
    const first = document.querySelector("#bbRows input[data-i]"); if (first) first.focus();
  };
  wireScanner((code) => {
    const p = productByBarcode(code); const msg = document.getElementById("bbFind");
    if (!p) { msg.textContent = `No product has barcode "${code}".`; return; }
    msg.textContent = "";
    let i = st.rows.findIndex((r) => r.product.id === p.id);
    if (i < 0) { st.rows.push({ product: p, qty: "", rack: String(rackSize(p) || "") }); i = st.rows.length - 1; }
    drawRows(); const inp = document.querySelector(`#bbRows input[data-i="${i}"]`); if (inp) inp.focus();
  });
  ["bbBranch", "bbDriver", "bbVehicle", "note"].forEach((id) => (document.getElementById(id).oninput = reset));
  document.querySelectorAll("#bbSrc [data-src]").forEach((b) => (b.onclick = () => {
    st.src = b.dataset.src; st.rows.forEach((r) => { delete r.batch_no; delete r.mfd; delete r.exp; });
    document.querySelectorAll("#bbSrc [data-src]").forEach((x) => (x.className = x.dataset.src === st.src ? "" : "secondary"));
    drawDest(); drawRows();
  }));
  drawRows();
  document.getElementById("save").onclick = async () => {
    const err = document.getElementById("bbErr"); err.textContent = "";
    const dest = document.getElementById("bbBranch").value, driver = document.getElementById("bbDriver").value.trim();
    const vehicle = document.getElementById("bbVehicle").value.trim(), note = document.getElementById("note").value.trim();
    if (!dest) { err.textContent = "Choose where to send. / යවන තැන තෝරන්න."; return; }
    if (!driver) { err.textContent = "Write the driver's name. / රියදුරුගේ නම ලියන්න."; document.getElementById("bbDriver").focus(); return; }
    if (!st.rows.length) { err.textContent = "Add at least one item."; return; }
    for (let i = 0; i < st.rows.length; i++) {
      const q = st.rows[i].qty;
      if (!/^\d+$/.test(q) || +q < 1) { err.textContent = `Type the quantity for ${st.rows[i].product.name_en}, or remove it (✕).`; return; }
      const rk = st.rows[i].rack;
      if (rk && (!/^\d+$/.test(rk) || +rk < 1)) { err.textContent = `Per token for ${st.rows[i].product.name_en} must be a number (or leave it empty for one token).`; return; }
      if (+q > prodAvail(st.rows[i].product.id, i)) { err.textContent = `Only ${prodAvail(st.rows[i].product.id, i)} ${st.rows[i].product.name_en} in the ${LOC[st.src][0]}.`; return; }
    }
    const btn = document.getElementById("save");
    if (!st.confirming) {
      st.confirming = true;
      document.getElementById("confirm").innerHTML = `<div class="card" style="background:#fff8ec;color:#2b1d12"><b>Please confirm / තහවුරු කරන්න</b><br>
        From <b>${esc(LOC[st.src][0])}</b> → To <b>${esc(LOC[dest][0])}</b> · Driver <b>${esc(driver)}</b>${vehicle ? ` · ${esc(vehicle)}` : ""}<br>
        ${st.rows.map((r) => `${esc(r.product.name_en)} (${esc(r.product.name_si)}): <b>${r.qty}</b>${r.batch_no ? ` · batch ${esc(r.batch_no)} · EXP ${esc(r.exp)}` : ""}${isReturn() ? ` · ${REASON[r.reason || "UNSOLD"][0]}` : ""}`).join("<br>")}
        <br>Total pieces: <b>${st.rows.reduce((a, r) => a + +r.qty, 0)}</b></div>`;
      btn.textContent = "Confirm & save bill / තහවුරු කර සුරකින්න"; return;
    }
    if (st.saving) return; st.saving = true; S.busy = true; btn.disabled = true;
    const now = new Date();
    const ret = isReturn();
    let entry = { rid: uuid(), type: "DISPATCH", note, saved_at: now.toISOString(), saved_lk: lkTime(now),
      bill_no: genBill(ret ? "RT" : isBranch(st.src) ? "TR" : "BR"),
      source: st.src, destination: dest, driver, vehicle, preset_name: st.preset, user_id: session().user_id, user_name: me().full_name,
      offline: !navigator.onLine, status: "pending",
      items: st.rows.reduce((acc, r) => { const x = acc.find((a) => a.product_id === r.product.id);
        if (x) x.qty += +r.qty; else acc.push({ product_id: r.product.id, barcode: r.product.barcode, name_en: r.product.name_en, name_si: r.product.name_si, qty: +r.qty,
          ...(ret ? { reason: r.reason || "UNSOLD" } : {}), ...(r.batch_no && st.src === "PRODUCTION" ? { batch_no: r.batch_no, mfd: r.mfd, exp: r.exp } : {}), ...(!ret && +r.rack > 0 ? { rack_size: +r.rack } : {}) });
        return acc; }, []) };
    S.queue.unshift(entry); saveQueue(); st.rows = []; drawRows(); S.dirty = false;
    if (navigator.onLine) await syncAll();
    entry = S.queue.find((x) => x.rid === entry.rid) || entry;
    st.saving = false; S.busy = false; btn.disabled = false;
    toast(entry.status === "synced" ? `Bill ${entry.bill_no} saved ✓ – tap Print` : entry.status === "pending" ? "Saved on phone – will sync" : entry.message, entry.status === "attention" ? "bad" : "ok", 6000);
    const r = document.createElement("div"); r.id = "lastEntry"; r.innerHTML = `<h2>Saved bill<span class="si">සුරැකි බිල්පත</span></h2>${entryCard(entry)}`;
    const old = document.getElementById("lastEntry"); if (old) old.remove(); $app.appendChild(r); wireEntryActions(r); r.scrollIntoView({ behavior: "smooth" });
  };
}

// ================================================================ Branches & presets (Admin / Storekeeper)
function viewBranches() {
  const back = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a>`;
  if (!navigator.onLine) { $app.innerHTML = `${back}<p class="err">This screen needs internet. / අන්තර්ජාලය අවශ්‍යයි.</p>`; return; }
  const draw = (editId) => {
    const brs = branches(true), presets = (S.boot && S.boot.presets) || [], prods = products();
    const ed = editId === "new" ? { id: "", name: "", product_ids: [] } : presets.find((p) => p.id === editId);
    $app.innerHTML = `${back}<h1>${bi(["Branches & presets", "ශාඛා සහ ලැයිස්තු"])}</h1>
      <div class="card"><h2 style="margin-top:0">Branches / ශාඛා</h2>
        ${brs.map((b) => `<form class="brf" data-id="${b.id}" style="border-bottom:1px solid var(--line);padding:8px 0">
          <div class="row"><input name="name_en" value="${esc(b.name_en)}" required><input name="name_si" value="${esc(b.name_si)}" required></div>
          <div class="row" style="margin-top:6px"><button>Save</button><button type="button" class="secondary" data-act="${b.active ? 0 : 1}">${b.active ? "Switch off" : "Switch on"}</button></div>
          ${b.active ? "" : `<span class="st cancelled">switched off</span>`}</form>`).join("") || `<p class="muted">No branches yet.</p>`}
        <form id="newBr" style="margin-top:10px"><b>Add branch / ශාඛාවක් එක් කරන්න</b>
          <label>English name</label><input name="name_en" required placeholder="e.g. Kandy Branch">
          <label>Sinhala name / සිංහල නම</label><input name="name_si" required placeholder="උදා: මහනුවර ශාඛාව">
          <button class="block">Add branch</button></form></div>
      <div class="card"><h2 style="margin-top:0">Presets (saved item lists) / සුරැකි ලැයිස්තු</h2>
        <p class="small muted">A preset is a list of items. When making a branch bill, choose the preset and type the quantities.</p>
        ${presets.map((p) => `<div style="border-bottom:1px solid var(--line);padding:8px 0"><b>${esc(p.name)}</b> ${p.active ? "" : `<span class="st cancelled">off</span>`}
          <div class="small">${p.product_ids.map((id) => esc((productById(id) || { name_en: "?" }).name_en)).join(", ")}</div>
          <div class="row" style="margin-top:6px"><button class="secondary" data-edit="${p.id}">Edit</button>
          <button class="secondary" data-ptoggle="${p.id}">${p.active ? "Switch off" : "Switch on"}</button></div></div>`).join("") || `<p class="muted">No presets yet.</p>`}
        ${ed ? `<div class="card" style="background:var(--bg)"><b>${ed.id ? "Edit preset" : "New preset"}</b>
            <label>Preset name / නම</label><input id="pName" value="${esc(ed.name)}" placeholder="e.g. Kandy daily order">
            ${prods.map((x) => `<label style="display:flex;gap:10px;align-items:center;font-weight:400"><input type="checkbox" data-pid="${x.id}" ${ed.product_ids.includes(x.id) ? "checked" : ""} style="width:28px;min-height:28px"> ${pname(x)}</label>`).join("")}
            <div class="row"><button id="pSave">Save preset</button><button class="secondary" id="pCancel">Cancel</button></div></div>`
          : `<button class="block" id="pNew">+ New preset / අලුත් ලැයිස්තුවක්</button>`}</div>`;
    const call = async (fn, body, msg) => { try { setBoot(await rpc(fn, body)); toast(msg, "ok"); draw(); } catch (e) { toast(e.network ? "No internet" : e.message, "bad", 6000); } };
    $app.querySelectorAll("form.brf").forEach((f) => {
      f.onsubmit = (e) => { e.preventDefault(); call("save_branch", { id: +f.dataset.id, name_en: f.name_en.value, name_si: f.name_si.value }, "Branch saved"); };
      f.querySelector("[data-act]").onclick = (e) => call("save_branch", { id: +f.dataset.id, name_en: f.name_en.value, name_si: f.name_si.value, active: e.target.dataset.act === "1" }, "Saved");
    });
    document.getElementById("newBr").onsubmit = (e) => { e.preventDefault(); const f = e.target; call("save_branch", { name_en: f.name_en.value, name_si: f.name_si.value }, "Branch added"); };
    $app.querySelectorAll("[data-edit]").forEach((b) => (b.onclick = () => draw(+b.dataset.edit)));
    $app.querySelectorAll("[data-ptoggle]").forEach((b) => (b.onclick = () => { const p = presets.find((x) => x.id === +b.dataset.ptoggle);
      call("save_preset", { id: p.id, name: p.name, product_ids: p.product_ids, active: !p.active }, "Saved"); }));
    const pn = document.getElementById("pNew"); if (pn) pn.onclick = () => draw("new");
    const pc = document.getElementById("pCancel"); if (pc) pc.onclick = () => draw();
    const ps = document.getElementById("pSave");
    if (ps) ps.onclick = () => call("save_preset", { id: ed.id, name: document.getElementById("pName").value,
      product_ids: [...$app.querySelectorAll("input[data-pid]:checked")].map((c) => +c.dataset.pid) }, "Preset saved");
  };
  draw();
}

// ================================================================ Shop receives a delivery note
function viewReceive() {
  S.dirty = false;
  $app.innerHTML = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a>
    <h1>${bi(MOVES.RECEIPT.title)}</h1>
    <p class="muted">Scan the bill first. For Main Shop bills with item tokens, scan each token to select its item. Count the pieces by hand and enter what arrived.<br><span class="small">මුලින් බිල්පත ස්කෑන් කරන්න. භාණ්ඩයේ ටෝකනය ස්කෑන් කර අදාළ පේළිය තෝරන්න. ගණන් කළ ප්‍රමාණය ඇතුළත් කරන්න.</span></p>
    <div class="card">${scannerHtml().replace("Scan barcode / බාර්කෝඩ් ස්කෑන් කරන්න", "Scan bill, then item tokens / බිල්පත, පසුව ටෝකන් ස්කෑන් කරන්න").replace("or type / Bluetooth scanner", "or type bill or token code")}
      <p class="small" id="tokenFeedback" role="status" hidden></p></div>
    <div id="dnBox"></div>`;
  const box = document.getElementById("dnBox");
  const tokenFeedback = document.getElementById("tokenFeedback");
  let activeBill = null, tokens = new Map(), lookupId = 0;
  function tokenMessage(message, bad = false) {
    tokenFeedback.hidden = !message;
    tokenFeedback.textContent = message;
    tokenFeedback.classList.toggle("err", bad);
  }
  async function onCode(code) {
    if (S.busy) return;
    const bill = String(code).trim().toUpperCase();
    if (bill.startsWith("T-")) {
      const row = tokens.get(bill);
      if (!activeBill) { tokenMessage("Scan the bill before scanning its item tokens. / මුලින් බිල්පත ස්කෑන් කරන්න.", true); return; }
      if (!row) { tokenMessage("This token does not match an item on this bill. / ටෝකනය මේ බිල්පතට අදාළ නැත.", true); return; }
      const matched = row.querySelector("[data-token-match]");
      tokenMessage(matched.hidden
        ? "Item matched. Enter the quantity you counted. / භාණ්ඩය ගැළපේ. ගණන් කළ ප්‍රමාණය ඇතුළත් කරන්න."
        : "This token was already scanned. / මේ ටෝකනය දැනටමත් ස්කෑන් කර ඇත.");
      matched.hidden = false;
      row.querySelector("input").focus();
      return;
    }
    if (bill === activeBill) return;
    if (activeBill && !window.confirm("Open a different bill? Unsaved counts on this bill will be cleared. / වෙනත් බිල්පතක් විවෘත කරන්නද?")) return;
    const request = ++lookupId;
    activeBill = null;
    tokens.clear();
    S.dirty = false;
    tokenMessage("");
    box.innerHTML = `<p class="muted">Looking up ${esc(bill)}…</p>`;
    let d = null, err = null;
    if (navigator.onLine) { try { d = await rpc("lookup_dispatch", { bill_no: bill }); } catch (e) { if (!e.network) err = e.message; } }
    if (request !== lookupId || !box.isConnected) return;
    if (!d) d = ((S.boot && S.boot.open_dispatches) || []).find((x) => x.bill_no === bill) || null;
    if (!d) { box.innerHTML = `<p class="err">${esc(err || "Delivery note " + bill + " not found.")}<br>If it was made without internet, ask the sender to open the app while online, then scan again.</p>`; return; }
    if (d.status === "CANCELLED") { box.innerHTML = `<p class="err">Delivery note ${esc(bill)} was cancelled by the Admin.</p>`; return; }
    if (d.receipt) { box.innerHTML = `<p class="err">Already received by ${esc(d.receipt.received_by_name)} at ${esc(d.receipt.saved_at_lk)}.</p>`; return; }
    if (S.queue.some((e) => e.type === "RECEIPT" && e.bill_no === bill && e.status !== "attention")) {
      box.innerHTML = `<p class="err">This delivery note was already received on this phone (see My entries).</p>`; return;
    }
    S.dirty = true;
    activeBill = d.bill_no;
    const hasTokens = isShopTokenBill(d.bill_no, d.dest);
    box.innerHTML = `<div class="card found">
      <div style="font-size:20px">🧾 <b>${esc(d.bill_no)}</b></div>
      <div>To / වෙත: <b>${esc(d.dest_name || "Main Shop")}</b> ${d.dest_name_si ? `– ${esc(d.dest_name_si)}` : ""}${d.driver ? `<br><span class="small">🚚 Driver ${esc(d.driver)}${d.vehicle ? " · " + esc(d.vehicle) : ""}</span>` : ""}</div>
      <div class="small">Sent by <b>${esc(d.user_name)}</b> · ${esc(d.saved_at_lk)} (Sri Lanka)${d.note ? `<br>📝 ${esc(d.note)}` : ""}</div>
      ${d.status === "REVIEW" ? `<p class="err small">This note is waiting for Admin review. You can still record your count; it will be posted after the review.</p>` : ""}
      <p class="small muted">Count each item by hand and type the number you actually received. / ඇත්තටම ලැබුණු ගණන ටයිප් කරන්න.</p>
      ${d.items.map((i) => `<div class="line"${hasTokens ? ` data-token="${esc(shopItemToken(d.bill_no, i.product_id))}"` : ""} style="display:flex;justify-content:space-between;align-items:center;gap:10px;padding:8px 0;border-bottom:1px solid var(--line)">
        <div>${pname(i)}<div class="small muted">Sent / යැවූ: <b>${i.qty}</b>${i.reason ? ` · <b>${REASON[i.reason][0]} / ${REASON[i.reason][1]}</b>` : ""}</div>
        ${hasTokens ? `<div class="small token-match" data-token-match hidden>✓ Token matched / ටෝකනය ගැළපේ</div>` : ""}</div>
        <input type="number" inputmode="numeric" min="0" max="${i.qty}" data-pid="${i.product_id}" data-sent="${i.qty}" aria-label="Counted quantity / ගණන් කළ ප්‍රමාණය – ${esc(i.name_en)}" style="width:110px;text-align:center;font-size:22px;font-weight:800" placeholder="?"></div>`).join("")}
      <label>Received by (name) / භාරගත් අයගේ නම *</label><input id="rcvBy" maxlength="80" value="${esc(me().full_name)}">
      <label>Note (optional) / සටහන</label><input id="rcvNote" maxlength="500">
      <div id="rcvConfirm"></div><p id="rcvErr" class="err"></p>
      <button class="block" id="rcvSave">Save – order received / ලැබුණා ලෙස සුරකින්න</button></div>`;
    tokens = new Map([...box.querySelectorAll("[data-token]")].map((row) => [row.dataset.token, row]));
    let confirming = false;
    box.querySelectorAll("input").forEach((i) => (i.oninput = () => { confirming = false; document.getElementById("rcvConfirm").innerHTML = ""; document.getElementById("rcvSave").textContent = "Save – order received / ලැබුණා ලෙස සුරකින්න"; }));
    document.getElementById("rcvSave").onclick = async () => {
      const errEl = document.getElementById("rcvErr"); errEl.textContent = "";
      const rows = [...box.querySelectorAll("input[data-pid]")];
      const counts = rows.map((inp) => ({ inp, pid: +inp.dataset.pid, sent: +inp.dataset.sent, v: inp.value.trim() }));
      const bad = counts.find((c) => c.v === "" || !/^\d+$/.test(c.v) || +c.v > c.sent);
      if (bad) { errEl.textContent = bad.v === "" ? "Type the counted number for every item (0 if none arrived)." : `Counted number cannot be more than ${bad.sent} sent.`; bad.inp.focus(); return; }
      const by = document.getElementById("rcvBy").value.trim();
      if (!by) { errEl.textContent = "Write the name of the person who received the goods."; return; }
      const diffs = counts.filter((c) => +c.v !== c.sent);
      if (!confirming) {
        confirming = true;
        document.getElementById("rcvConfirm").innerHTML = `<div class="card" style="background:#fff8ec;color:#2b1d12"><b>Please confirm / තහවුරු කරන්න</b><br>
          ${d.items.map((i) => { const c = counts.find((x) => x.pid === i.product_id); return `${esc(i.name_en)}: <b>${c.v}</b> of ${i.qty}${+c.v !== i.qty ? ` <span class="err">(${+c.v - i.qty})</span>` : ""}`; }).join("<br>")}
          <br>Received by: <b>${esc(by)}</b>${diffs.length ? `<br><span class="err">Differences will be sent to the Admin.</span>` : ""}</div>`;
        document.getElementById("rcvSave").textContent = "Confirm & save / තහවුරු කර සුරකින්න"; return;
      }
      S.busy = true; document.getElementById("rcvSave").disabled = true;
      const now = new Date();
      let entry = { rid: uuid(), type: "RECEIPT", note: document.getElementById("rcvNote").value.trim(), saved_at: now.toISOString(), saved_lk: lkTime(now),
        user_id: session().user_id, user_name: me().full_name, offline: !navigator.onLine, status: "pending", bill_no: d.bill_no, received_by: by, destination: d.dest || "SHOP",
        items: d.items.map((i) => ({ product_id: i.product_id, barcode: i.barcode, name_en: i.name_en, name_si: i.name_si, sent: i.qty, qty: +counts.find((x) => x.pid === i.product_id).v })) };
      S.queue.unshift(entry); saveQueue(); S.dirty = false;
      if (navigator.onLine) await syncAll();
      entry = S.queue.find((x) => x.rid === entry.rid) || entry; S.busy = false;
      activeBill = null;
      tokens.clear();
      tokenMessage("");
      toast(entry.status === "synced" ? "Order received ✓ / ලැබුණා" : entry.status === "pending" ? "Saved on phone – will sync" : entry.message, entry.status === "attention" ? "bad" : "ok", 6000);
      box.innerHTML = `<h2>Saved / සුරැකිණි</h2>${entryCard(entry)}`; wireEntryActions(box);
    };
  }
  wireScanner(onCode);
}

// ================================================================ A4 barcode label sheets (3in x 1.4in, 2 columns, 1 cm gap)
const LABELS_PER_PAGE = 14; // 2 columns x 7 rows
function viewLabels() {
  const list = products();
  const saved = LS.get("labelCopies", {});
  const copies = {}; list.forEach((p) => (copies[p.id] = Math.max(0, parseInt(saved[p.id], 10) || 0)));
  $app.innerHTML = `<div class="noprint"><a href="#home"><button class="secondary">← Back / ආපසු</button></a>
    <h1>${bi(["Barcode labels (A4)", "බාර්කෝඩ් ලේබල (A4)"])}</h1>
    <p class="small muted">Label 3 in × 1.4 in · 2 columns, 1 cm gap · ${LABELS_PER_PAGE} labels per A4 page. Print, or choose "Save as PDF" in the print screen.<br>
      ලේබලය අඟල් 3 × 1.4 · තීරු 2යි, පරතරය සෙ.මී. 1 · A4 පිටුවකට ලේබල ${LABELS_PER_PAGE}.</p>
    <div class="card"><div class="row" style="flex-wrap:wrap">
      <button class="secondary" id="lbAll1">All items × 1 / සියල්ල</button>
      <button class="secondary" id="lbAllPage">All items – full page</button>
      <button class="secondary" id="lbClear">Clear / හිස් කරන්න</button></div>
      <label style="display:flex;gap:10px;align-items:center;font-weight:400;margin-top:12px"><input type="checkbox" id="lbBorder" style="width:28px;min-height:28px" checked> Show cutting lines / කපන ඉරි</label></div>
    <div class="card"><b>Items and copies / භාණ්ඩ සහ පිටපත් ගණන</b>
      ${list.map((p) => `<div class="line" style="display:flex;justify-content:space-between;align-items:center;gap:8px;padding:8px 0;border-bottom:1px solid var(--line)">
        <div style="flex:1">${pname(p)}<div class="small muted">${esc(p.barcode)}</div></div>
        <div class="qty" style="flex:0 0 auto"><button class="secondary" data-minus="${p.id}" style="flex:0 0 48px;min-height:48px">−</button>
          <input type="number" inputmode="numeric" min="0" max="500" data-copies="${p.id}" value="${copies[p.id]}" style="width:72px;min-height:48px;font-size:20px">
          <button class="secondary" data-plus="${p.id}" style="flex:0 0 48px;min-height:48px">+</button></div>
        <button class="secondary" data-page="${p.id}" style="flex:0 0 auto;min-height:48px;padding:4px 10px;font-size:14px">Full page</button></div>`).join("")}</div>
    <div id="lbSummary" class="card"></div>
    <button class="block" id="lbPrint">🖨 Print / Save as PDF</button>
    <h2>Preview / පෙරදසුන</h2></div>
    <div id="labelSheets"></div>`;
  const sheets = document.getElementById("labelSheets");
  const draw = () => {
    LS.set("labelCopies", copies);
    $app.querySelectorAll("[data-copies]").forEach((i) => (i.value = copies[i.dataset.copies]));
    const labels = []; list.forEach((p) => { for (let k = 0; k < copies[p.id]; k++) labels.push(p); });
    const pages = Math.ceil(labels.length / LABELS_PER_PAGE);
    document.getElementById("lbSummary").innerHTML = labels.length
      ? `<b>${labels.length}</b> labels on <b>${pages}</b> A4 page${pages > 1 ? "s" : ""} / ලේබල ${labels.length} · පිටු ${pages}`
      : `<span class="muted">Choose items above / ඉහළින් භාණ්ඩ තෝරන්න</span>`;
    document.getElementById("lbPrint").disabled = !labels.length;
    const border = document.getElementById("lbBorder").checked;
    let html = "";
    for (let pg = 0; pg < pages; pg++) {
      html += `<div class="a4${border ? " cut" : ""}"><div class="a4grid">${labels.slice(pg * LABELS_PER_PAGE, (pg + 1) * LABELS_PER_PAGE).map((p) =>
        `<div class="lbl"><div class="lbl-name"><b>${esc(p.name_si)}</b> · ${esc(p.name_en)}</div><div class="lbl-bc">${code128svg(p.barcode)}</div><div class="lbl-code">${esc(p.barcode)}</div></div>`).join("")}</div></div>`;
    }
    sheets.innerHTML = html;
    fit();
  };
  const fit = () => { // shrink the A4 preview to the phone's width (printing always uses real size)
    const w = Math.min(sheets.clientWidth || 360, 794);
    sheets.style.setProperty("--zoom", (w / 794).toFixed(3));
  };
  window.addEventListener("resize", fit);
  const set = (id, v) => { copies[id] = Math.max(0, Math.min(500, v | 0)); draw(); };
  $app.querySelectorAll("[data-copies]").forEach((i) => (i.oninput = () => set(+i.dataset.copies, parseInt(i.value, 10) || 0)));
  $app.querySelectorAll("[data-minus]").forEach((b) => (b.onclick = () => set(+b.dataset.minus, copies[b.dataset.minus] - 1)));
  $app.querySelectorAll("[data-plus]").forEach((b) => (b.onclick = () => set(+b.dataset.plus, copies[b.dataset.plus] + 1)));
  $app.querySelectorAll("[data-page]").forEach((b) => (b.onclick = () => { list.forEach((p) => (copies[p.id] = 0)); set(+b.dataset.page, LABELS_PER_PAGE); }));
  document.getElementById("lbAll1").onclick = () => { list.forEach((p) => (copies[p.id] = 1)); draw(); };
  document.getElementById("lbAllPage").onclick = () => { const n = Math.max(1, Math.floor(LABELS_PER_PAGE / Math.max(1, list.length))); list.forEach((p) => (copies[p.id] = n)); draw(); };
  document.getElementById("lbClear").onclick = () => { list.forEach((p) => (copies[p.id] = 0)); draw(); };
  document.getElementById("lbBorder").onchange = draw;
  document.getElementById("lbPrint").onclick = () => {
    document.body.classList.add("print-labels");
    const done = () => document.body.classList.remove("print-labels");
    window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
    try { window.print(); } catch (_) { toast("Printing is not available here", "bad"); done(); }
  };
  draw();
}

// ================================================================ admin
const BILL_STATE = { IN_TRANSIT: ["On the way", "යමින්", "pending"], RECEIVED: ["Received ✓", "ලැබුණා", "synced"],
  DIFFERENCE: ["Received – difference", "වෙනසක් ඇත", "attention"], CLOSED: ["Difference settled", "විසඳුවා", "cancelled"] };
const billState = (m) => (m.type === "TRANSFER" ? (m.status === "POSTED" ? ["In Mini Store ✓", "කුඩා ගබඩාවට", "synced"] : m.status === "CANCELLED" ? ["Cancelled", "අවලංගුයි", "cancelled"] : ["Needs review", "සමාලෝචනය", "review"]) : m.status === "REVIEW" ? ["Needs review", "සමාලෝචනය", "review"] : m.status === "CANCELLED" ? ["Cancelled", "අවලංගුයි", "cancelled"] : BILL_STATE[m.dispatch_state] || [m.dispatch_state, "", ""]);
async function adminBills() {
  const pane = document.getElementById("pane"); const t = todayLk();
  const wk = lkTime(Date.now() - 6 * 864e5).slice(0, 10);
  pane.innerHTML = `<h1>Bills dashboard<span class="si">බිල්පත් පුවරුව</span></h1>
    <div class="card noprint"><div class="row"><div><label>From / සිට</label><input type="date" id="bf" value="${wk}"></div><div><label>To / දක්වා</label><input type="date" id="bt" value="${t}"></div></div>
      <div class="row"><div><label>To / වෙත</label><select id="bd"><option value="">All / සියල්ල</option><option value="SHOP">Main Shop</option><option value="MINI">Mini Store</option>${branches(true).map((b) => `<option value="${esc(b.code)}">${esc(b.name_en)}</option>`).join("")}</select></div>
        <div><label>Status</label><select id="bs"><option value="">All</option><option value="IN_TRANSIT">On the way</option><option value="RECEIVED">Received ✓</option><option value="DIFFERENCE">Difference</option><option value="CLOSED">Settled</option><option value="REVIEW">Needs review</option></select></div></div>
      <button class="block" id="bgo">Show bills / පෙන්වන්න</button></div>
    <div id="bReturns"></div><div id="bDetail"></div><div id="bList"></div>`;
  const drawReturns = () => {
    const bal = (S.boot && S.boot.balances) || {};
    const items = products().map((p) => ({ p, q: (bal[p.id] || {}).RETURNS || 0 })).filter((x) => x.q > 0);
    const box = document.getElementById("bReturns");
    box.innerHTML = items.length ? `<div class="card" style="border-left:6px solid var(--bad)"><h2 style="margin-top:0">Returned expired / damaged<span class="si">ආපසු ආ කල් ඉකුත් / හානි</span></h2>
      ${items.map((x) => `<div style="display:flex;justify-content:space-between;padding:4px 0">${pname(x.p)}<b>${x.q}</b></div>`).join("")}
      <input id="woNote" placeholder="Admin note (optional)" style="margin:8px 0"><button class="danger block" id="woBtn">Write off all as loss / සියල්ල අලාභ ලෙස ලියා හරින්න</button></div>` : "";
    const wb = document.getElementById("woBtn");
    if (wb) wb.onclick = async () => {
      if (wb.dataset.sure !== "1") { wb.dataset.sure = "1"; wb.textContent = "Tap again to confirm / තහවුරු කිරීමට නැවත ඔබන්න"; return; }
      try { await rpc("write_off_returns", { items: items.map((x) => ({ product_id: x.p.id, qty: x.q })), note: document.getElementById("woNote").value });
        await refreshBoot(); toast("Written off ✓", "ok"); drawReturns(); } catch (e) { toast(e.message, "bad"); }
    };
  };
  drawReturns();
  let bills = [];
  const run = async () => {
    const out = document.getElementById("bList"); out.innerHTML = "Loading…";
    try {
      const r = await rpc("list_bills", { from: document.getElementById("bf").value, to: document.getElementById("bt").value,
        destination: document.getElementById("bd").value, state: document.getElementById("bs").value });
      bills = r.bills;
      const pcs = (m) => m.items.reduce((a, i) => a + i.qty, 0);
      out.innerHTML = `<p class="small muted">${bills.length} bill(s) · ${esc(r.from)} to ${esc(r.to)} (Sri Lanka time) · tap a bill number to open it</p>
        <div class="scroll"><table class="stack"><thead><tr><th>Bill No</th><th>Date &amp; time</th><th>From → To</th><th>Driver</th><th>Prepared by</th><th class="n">Pieces</th><th>Status</th><th>Confirmed by</th></tr></thead><tbody>
        ${bills.map((m) => { const s = billState(m); return `<tr><td><button class="secondary" data-bill="${m.id}" style="min-height:40px;padding:4px 10px;font-size:15px">🧾 ${esc(m.bill_no)}</button></td>
          <td class="small" style="white-space:nowrap">${esc(m.saved_at_lk)}</td><td>${esc(m.from_name || "")} → ${esc(m.dest_name || "Main Shop")}</td><td>${esc(m.driver || "–")}</td><td>${esc(m.user_name)}</td>
          <td class="n">${pcs(m)}</td><td><span class="st ${s[2]}">${esc(s[0])}</span></td>
          <td class="small">${m.receipt ? `<b>${esc(m.receipt.user_name)}</b><br>${esc(m.receipt.saved_at_lk)}` : "–"}</td></tr>`; }).join("")}</tbody></table></div>`;
      out.querySelectorAll("[data-bill]").forEach((b) => (b.onclick = () => showBill(bills.find((x) => x.id === +b.dataset.bill))));
    } catch (e) { out.innerHTML = `<p class="err">${esc(e.message)}</p>`; }
  };
  function showBill(m) {
    const s = billState(m), rc = m.receipt;
    const rcvd = rc ? Object.fromEntries((rc.items || []).map((i) => [i.product_id, i.qty])) : null;
    const box = document.getElementById("bDetail");
    box.innerHTML = `<div class="card" style="border-left:6px solid var(--brand)">
      <div class="row"><h2 style="margin:0">🧾 ${esc(m.bill_no)}</h2><span style="flex:0 0 auto"><span class="st ${s[2]}">${esc(s[0])}</span></span></div>
      ${code128svg(m.bill_no).replace("<svg", '<svg style="width:100%;max-width:300px;height:56px;display:block;margin:8px 0"')}
      <div class="kv"><span>Date &amp; time</span><b>${esc(m.saved_at_lk)} (Sri Lanka)</b>
        <span>From → To</span><b>${esc(m.from_name || LOC.PRODUCTION[0])} → ${esc(m.dest_name || "Main Shop")}</b>
        ${m.driver ? `<span>Driver</span><b>${esc(m.driver)}${m.vehicle ? " · " + esc(m.vehicle) : ""}</b>` : ""}
        <span>Prepared by</span><b>${esc(m.user_name)} (${esc((ROLE[m.user_role] || [""])[0])})</b>
        ${m.preset_name ? `<span>Preset</span><b>${esc(m.preset_name)}</b>` : ""}
        ${m.note ? `<span>Note</span><b>${esc(m.note)}</b>` : ""}
        ${m.was_offline ? `<span>Synced</span><b>${esc(m.received_at_lk)} (saved offline)</b>` : ""}</div>
      <table style="margin-top:10px"><tr><th>Item</th><th class="n">Sent</th><th class="n">Received</th></tr>
        ${m.items.map((i) => { const got = rcvd ? rcvd[i.product_id] ?? 0 : null; return `<tr><td>${pname(i)}</td><td class="n"><b>${i.qty}</b></td>
          <td class="n">${got == null ? "–" : `<b class="${got !== i.qty ? "err" : ""}">${got}</b>`}</td></tr>`; }).join("")}</table>
      ${rc ? `<div class="card" style="background:var(--bg);margin-top:10px"><b>✅ Confirmed / තහවුරු කළේ</b><div class="kv" style="margin-top:6px">
          <span>User</span><b>${esc(rc.user_name)} (@${esc(rc.username || "")}, ${esc((ROLE[rc.user_role] || [rc.user_role || ""])[0])})</b>
          <span>User ID</span><b class="small">${esc(String(rc.user_id || "").slice(0, 8))}</b>
          <span>Received by (name)</span><b>${esc(rc.received_by_name)}</b>
          <span>Confirmed at</span><b>${esc(rc.saved_at_lk)} (Sri Lanka)</b>
          ${rc.note ? `<span>Note</span><b>${esc(rc.note)}</b>` : ""}</div></div>` : `<p class="muted">Not confirmed yet. / තවම තහවුරු කර නැත.</p>`}
      ${m.dispatch_state === "CLOSED" ? `<p class="small">Difference settled by ${esc(m.resolved_by_name || "")} · ${esc(m.resolved_at_lk || "")} ${m.resolve_note ? "– " + esc(m.resolve_note) : ""}</p>` : ""}
      <div class="row"><button id="bPrint">🖨 Print / PDF</button><button class="secondary" id="bClose">Close</button></div>
      ${m.status === "CANCELLED" ? (m.resolve_note ? `<p class="small">🗑 ${esc(m.resolve_note)} · ${esc(m.resolved_by_name || "")} · ${esc(m.resolved_at_lk || "")}</p>` : "") : `<a href="#void-${m.id}"><button class="danger block" style="margin-top:10px">🗑 Delete this bill / මේ බිල්පත මකන්න</button></a>`}</div>`;
    document.getElementById("bPrint").onclick = () => printDeliveryNote(noteFromServer(m));
    document.getElementById("bClose").onclick = () => (box.innerHTML = "");
    box.scrollIntoView({ behavior: "smooth" });
  }
  document.getElementById("bgo").onclick = run;
  run();
}
// Storekeepers can see and print the report; only the Admin settles differences and reviews (the server checks this too)
const canDecide = () => me().role === "ADMIN";
const ADMIN_DECIDES = "The Admin will decide. / තීරණය Admin විසින් ගනු ලැබේ.";
function diffSection(r) {
  const list = r.differences || []; if (!list.length) return "";
  return `<div class="card" style="border-left:6px solid var(--bad)"><h2 style="margin-top:0">⚠ Received with a difference (${list.length})<span class="si">වෙනසක් සහිතව ලැබුණු</span></h2>
    <p class="small">The Shop counted less than was sent. The missing pieces are still "In transit". ${canDecide() ? "Decide what happened:" : ADMIN_DECIDES}</p>
    ${list.map((m) => `<div class="card" data-did="${m.id}"><b>🧾 ${esc(m.bill_no)}</b> · sent by ${esc(m.user_name)} · ${esc(m.saved_at_lk)}<br>
      ${m.receipt ? `Received by <b>${esc(m.receipt.received_by_name)}</b> (${esc(m.receipt.user_name)}) · ${esc(m.receipt.saved_at_lk)}<br>` : ""}
      ${canDecide() ? `<input placeholder="Admin note (optional)" style="margin:8px 0">
      <div class="row"><button data-diff="RETURN">Return missing to ${esc(m.from_name || "Production Store")}</button><button class="danger" data-diff="WRITE_OFF">Write off as loss</button></div>` : ""}</div>`).join("")}</div>`;
}
function transitSection(r) {
  const list = r.in_transit || []; if (!list.length) return "";
  return `<div class="card" style="border-left:6px solid #d89b1d"><h2 style="margin-top:0">🚚 Sent to Shop, not yet received (${list.length})<span class="si">තවම භාර නොගත්</span></h2>
    ${list.map((m) => `<div style="padding:6px 0;border-bottom:1px solid var(--line)"><b>${esc(m.bill_no)}</b> · ${esc(m.user_name)} · ${esc(m.saved_at_lk)}<br>
      <span class="small">${m.items.map((i) => `${esc(i.name_en)} ${i.qty}`).join(", ")}</span>
      <button class="secondary" style="min-height:40px;padding:4px 10px" data-print="${m.id}">🖨 Note</button></div>`).join("")}</div>`;
}
function viewAdmin(tab) {
  const tabs = [["bills", "Bills"], ["report", "Report"], ["staff", "Staff"], ["products", "Products"], ["reset", "Reset"]];
  $app.innerHTML = `<div class="noprint"><a href="#home"><button class="secondary">← Back</button></a>
    <div class="tabs">${tabs.map(([k, t]) => `<a href="#admin-${k}"><button class="${k === tab ? "on" : ""}">${t}</button></a>`).join("")}</div></div>
    <div id="pane"></div>`;
  if (!navigator.onLine) { document.getElementById("pane").innerHTML = `<p class="err">Admin screens need internet. / අන්තර්ජාලය අවශ්‍යයි.</p>`; return; }
  ({ bills: adminBills, report: adminReport, staff: adminStaff, products: adminProducts, reset: adminReset }[tab] || adminReport)();
}
// ================================================================ daily production sheet (printed and filed every evening)
const DAILY = ["Daily production report (print)", "දෛනික නිෂ්පාදන වාර්තාව (මුද්‍රණය)"];
const rememberProducer = (n) => LS.set("producers", [n, ...LS.get("producers", []).filter((x) => x.toLowerCase() !== n.toLowerCase())].slice(0, 20));
const madeBy = (i) => (i.packets == null && !i.produced_by ? "" : `<br>${i.packets == null ? "" : `Packets / පැකට් <b>${i.packets}</b>`}${i.produced_by ? ` · 👨‍🍳 <b>${esc(i.produced_by)}</b>` : ""}`);
function dailyPlaces(r) {
  return ["PRODUCTION", "MINI", "SHOP", ...branches(false).map((b) => b.code), "TRANSIT",
    ...(r.products.some((p) => p.balance.RETURNS > 0) ? ["RETURNS"] : [])].filter((c) => LOC[c]);
}
function dailyProducts(r) { // produced today (pieces, packets) + end-of-day stock; items no longer used are left out when empty
  return r.products.map((p) => { const e = r.entries.filter((x) => x.product_id === p.id);
    return { ...p, made: e.reduce((a, x) => a + x.qty, 0), packs: e.some((x) => x.packets == null) ? null : e.reduce((a, x) => a + x.packets, 0), n: e.length }; })
    .filter((p) => p.active || p.made || Object.values(p.balance).some((x) => x));
}
async function viewDaily() {
  $app.innerHTML = `<a href="#home"><button class="secondary">← Back / ආපසු</button></a><h1>${bi(DAILY)}</h1>
    <div class="card"><label>Date / දිනය</label><input type="date" id="dd" value="${todayLk()}" max="${todayLk()}">
      <button class="block" id="dPrint" disabled>🖨 Print / Save as PDF – මුද්‍රණය</button>
      <p class="small muted">Print this every evening and keep it in the file. If the app is ever down, the last sheet shows the stock.<br>
        සෑම දිනකම හවසට මුද්‍රණය කර ගොනුවේ තබන්න. ඇප් එක ක්‍රියා නොකළොත් අවසන් පත්‍රිකාවෙන් තොගය බලාගත හැක.</p></div><div id="dOut">Loading…</div>`;
  const dd = document.getElementById("dd"), out = document.getElementById("dOut"), btn = document.getElementById("dPrint");
  let seq = 0;
  const load = async () => {
    const my = ++seq, date = dd.value || todayLk(); btn.disabled = true; out.innerHTML = "Loading…";
    let r, warn = "";
    try {
      if (pendingCount() && navigator.onLine) await syncAll();
      r = await rpc("daily_production", { date }); r.saved = r.generated_at_lk; LS.set("daily", r);
    } catch (e) {
      r = e.network ? LS.get("daily", null) : null;
      if (!document.body.contains(out) || my !== seq) return;
      if (!r) { out.innerHTML = `<p class="err">${e.network ? "No internet. / අන්තර්ජාලය නැත." : esc(e.message)}</p>`; return; }
      warn = `No internet – this is the copy saved on this phone at ${r.saved}. / අන්තර්ජාලය නැත – මෙය ${r.saved} ට සුරැකි පිටපතයි.`;
      dd.value = r.date;
    }
    if (!document.body.contains(out) || my !== seq) return;
    const wait = S.queue.filter((e) => e.type === "PRODUCTION" && e.status !== "synced" && lkTime(Date.parse(e.saved_at)).slice(0, 10) === r.date).length;
    const warns = [warn, wait ? `${wait} production entry(s) on this phone are not on the server yet and are NOT in this report. / මෙම දුරකථනයේ ඇතුළත් කිරීම් ${wait} ක් තවම වාර්තාවට එකතු වී නැත.` : ""].filter(Boolean);
    const L = dailyPlaces(r), P = dailyProducts(r);
    out.innerHTML = `${warns.map((w) => `<div class="card" style="border-left:6px solid var(--bad)"><b>⚠ ${esc(w)}</b></div>`).join("")}
      <div class="card"><h2 style="margin-top:0">Production on ${esc(r.date)} (${r.entries.length})<span class="si">නිෂ්පාදනය</span></h2>
        ${r.entries.length ? r.entries.map((e) => `<div style="display:flex;justify-content:space-between;gap:10px;padding:8px 0;border-bottom:1px solid var(--line)"><span>${pname(e)}
          <span class="small muted"><br>Batch <b>${esc(e.batch_no || "–")}</b> · MFD ${esc(e.mfd || "–")} · EXP ${esc(e.exp || "–")}<br>👨‍🍳 ${esc(e.produced_by || "–")} · 👤 ${esc(e.entered_by)} · ${esc(e.saved_at_lk.slice(11, 16))}</span></span>
          <span style="text-align:right;white-space:nowrap"><b style="font-size:20px">${num(e.qty)}</b><span class="small muted"><br>${e.packets == null ? "–" : num(e.packets)} packets</span></span></div>`).join("")
          : `<p class="muted">No production entered on this day. / මෙම දිනයේ නිෂ්පාදන ඇතුළත් කර නැත.</p>`}</div>
      <div class="card"><h2 style="margin-top:0">Stock ${r.date === r.today ? "now" : "at the end of the day"}<span class="si">තොග ශේෂ</span></h2><div class="scroll"><table>
        <tr><th>Product</th>${L.map((l) => `<th class="n">${esc(LOC[l][0])}</th>`).join("")}</tr>
        ${P.map((p) => `<tr><td>${pname(p)}</td>${L.map((l) => `<td class="n"><b>${num(p.balance[l] || 0)}</b></td>`).join("")}</tr>`).join("")}</table></div></div>`;
    btn.disabled = false; btn.onclick = () => printDaily(r, L, P, warns);
  };
  dd.onchange = load; load();
}
function printDaily(r, L, P, warns) {
  let el = document.getElementById("printArea"); if (!el) { el = document.createElement("div"); el.id = "printArea"; document.body.appendChild(el); }
  const sum = (a, k) => a.reduce((t, x) => t + x[k], 0), blank = `<span class="dp-blank"></span>`;
  const packs = r.entries.some((e) => e.packets == null) ? blank : num(sum(r.entries, "packets"));
  el.innerHTML = `<div class="dn dp">
    <div class="dn-head"><div><b class="dn-co">New Monis Bakery &amp; Restaurant (Pvt) Ltd</b><br>
      <span class="dn-title">DAILY PRODUCTION REPORT<br>දෛනික නිෂ්පාදන වාර්තාව</span></div>
      <div class="dp-date"><span>Date / දිනය</span><b>${esc(r.date)}</b><span>Printed ${esc(lkTime(Date.now()).slice(0, 16))}<br>by ${esc(me().full_name)}</span></div></div>
    ${warns.map((w) => `<p class="dp-warn">⚠ ${esc(w)}</p>`).join("")}
    <h3>1. Production / නිෂ්පාදනය</h3>
    <table><thead><tr><th>#</th><th>Time<br>වේලාව</th><th>Item<br>භාණ්ඩය</th><th>Batch No<br>කාණ්ඩ අංකය</th><th>MFD<br>EXP</th><th class="n">Quantity<br>කෑලි ගණන</th><th class="n">Packets<br>පැකට්</th><th>Produced by<br>නිෂ්පාදනය කළේ</th><th>Entered by<br>ඇතුළත් කළේ</th></tr></thead><tbody>
      ${r.entries.map((e, k) => `<tr><td>${k + 1}</td><td>${esc(e.saved_at_lk.slice(11, 16))}</td><td>${esc(e.name_si)}<br>${esc(e.name_en)}</td><td><b>${esc(e.batch_no || "")}</b></td>
        <td class="dp-d">${esc(e.mfd || "")}<br>${esc(e.exp || "")}</td><td class="n"><b>${num(e.qty)}</b></td><td class="n"><b>${e.packets == null ? blank : num(e.packets)}</b></td><td>${e.produced_by ? esc(e.produced_by) : blank}</td><td>${esc(e.entered_by)}</td></tr>`).join("")
        || `<tr><td colspan="9">No production entered on this day. / මෙම දිනයේ නිෂ්පාදන ඇතුළත් කර නැත.</td></tr>`}
      ${r.entries.length ? `<tr><td></td><td colspan="4"><b>Total / එකතුව</b></td><td class="n"><b>${num(sum(r.entries, "qty"))}</b></td><td class="n"><b>${packs}</b></td><td></td><td></td></tr>` : ""}</tbody></table>
    <h3>2. Stock ${r.date === r.today ? `at ${esc(r.saved.slice(11, 16))}` : "at the end of the day"} / තොග ශේෂ</h3>
    <table><thead><tr><th>Item / භාණ්ඩය</th><th class="n">Produced<br>නිෂ්පාදිත</th>${L.map((l) => `<th class="n">${esc(LOC[l][0].replace(/ \(.*\)/, ""))}</th>`).join("")}</tr></thead><tbody>
      ${P.map((p) => `<tr><td>${esc(p.name_si)} / ${esc(p.name_en)}</td><td class="n">${num(p.made)}</td>${L.map((l) => `<td class="n"><b>${num(p.balance[l] || 0)}</b></td>`).join("")}</tr>`).join("")}</tbody></table>
    <table class="dn-sign dn-sign3"><tr><td><b>Prepared by / සකස් කළේ</b><br>Storekeeper · ${esc(r.date)}<br><br>Name: _______________<br><br>Signature: ____________</td>
      <td><b>Checked by / පරීක්ෂා කළේ</b><br>Production · ${esc(r.date)}<br><br>Name: _______________<br><br>Signature: ____________</td>
      <td><b>Approved by / අනුමත කළේ</b><br>Manager / Owner · ${esc(r.date)}<br><br>Name: _______________<br><br>Signature: ____________</td></tr></table>
    <p class="dn-foot">Keep this sheet in the file. If the app is down, start from the stock on the last sheet and write each entry by hand. / මෙම පත්‍රිකාව ගොනුවේ තබන්න. ඇප් එක ක්‍රියා නොකරන විට අවසන් පත්‍රිකාවේ තොගයෙන් පටන්ගෙන අතින් ලියන්න.</p></div>`;
  document.body.classList.add("print-note");
  const done = () => document.body.classList.remove("print-note");
  window.addEventListener("afterprint", done, { once: true }); setTimeout(done, 60000);
  try { window.print(); } catch (_) { toast("Printing is not available here", "bad"); done(); }
}
function viewReport() {
  $app.innerHTML = `<div class="noprint"><a href="#home"><button class="secondary">← Back / ආපසු</button></a></div><div id="pane"></div>`;
  if (!navigator.onLine) { document.getElementById("pane").innerHTML = `<p class="err">The report needs internet. / වාර්තාවට අන්තර්ජාලය අවශ්‍යයි.</p>`; return; }
  adminReport();
}
function adminReset() {
  const pane = document.getElementById("pane");
  pane.innerHTML = `<h1>Master reset<span class="si">සම්පූර්ණ නැවත සැකසීම</span></h1>
    <div class="card" style="border-left:6px solid var(--bad)">
      <p><b>Use this only to clear trial data.</b> / අත්හදා බැලීමේ දත්ත මකන්න පමණක් භාවිත කරන්න.</p>
      <p><b>Clears / මකයි:</b> every stock entry, bill, delivery note, return and balance in every place – stock starts from zero.<br>
         <b>Keeps / තබා ගනී:</b> items &amp; barcodes, bag stock (බෑග් ස්ටොක්), places (Main Shop, branches…), staff sign-ins, presets and rack sizes.</p>
      <p class="small">Entries still waiting on any phone from before the reset will not be counted. This cannot be undone.<br>
         මෙය ආපසු හැරවිය නොහැක.</p>
      <label>Type <b>RESET</b> to confirm / තහවුරු කිරීමට RESET ලියන්න</label>
      <input id="rsTxt" autocomplete="off" autocapitalize="characters">
      <button class="danger block" id="rsBtn" disabled>Master reset now / දැන් නැවත සකසන්න</button></div>
    ${S.boot && S.boot.reset_at ? `<p class="small muted">Last reset: ${esc(lkTime(S.boot.reset_at))} (Sri Lanka)</p>` : ""}`;
  const t = document.getElementById("rsTxt"), b = document.getElementById("rsBtn");
  t.oninput = () => (b.disabled = t.value.trim() !== "RESET");
  b.onclick = async () => {
    b.disabled = true; b.textContent = "Resetting…";
    try {
      const r = await rpc("admin_master_reset", { confirm: "RESET" });
      const info = r.reset; delete r.reset; setBoot(r);
      S.queue = []; saveQueue(); LS.set("reset_at", r.reset_at);
      pane.innerHTML = `<div class="card found"><h2 style="margin-top:0">Reset done ✓ / නැවත සැකසුවා</h2>
        <p>${info.movements_removed} entries and ${info.pieces_removed} pieces of stock were cleared. Everything starts from zero.</p>
        <a href="#home"><button class="block">Go to home / මුල් පිටුවට</button></a></div>`;
      toast("Master reset done", "ok", 5000);
    } catch (e) { toast(e.message, "bad", 7000); b.disabled = false; b.textContent = "Master reset now / දැන් නැවත සකසන්න"; }
  };
}
function mvRow(m) {
  return `<tr><td class="small" style="white-space:nowrap">${esc(m.saved_at_lk.slice(0, 10))}<br>${esc(m.saved_at_lk.slice(11))}
      ${m.was_offline ? `<br><span class="muted">offline, synced ${esc((m.received_at_lk || "").slice(11, 16))}</span>` : ""}</td>
    <td class="small">${m.items.map((i) => `${esc(i.name_en)}<br><span class="muted">${esc(i.name_si)}</span>`).join("<br>")}</td>
    <td class="n small">${m.items.map((i) => `<b>${i.qty}</b>${i.sent != null && i.sent !== i.qty ? `<span class="err"> /${i.sent}</span>` : ""}<br>&nbsp;`).join("<br>")}</td>
    <td class="small">${esc(LOC[m.from][0])}</td><td class="small">${esc(LOC[m.to][0])}</td>
    <td class="small">${esc(m.user_name)}</td><td class="small">${m.bill_no ? `🧾 <b>${esc(m.bill_no)}</b><br>` : ""}${m.received_by_name ? `✍ Received by ${esc(m.received_by_name)}<br>` : ""}${esc(m.note)}
      ${m.type === "DISPATCH" ? `<br><button class="secondary" style="min-height:40px;padding:4px 10px" data-print="${m.id}">🖨 Note</button>` : ""}</td>
    <td class="small"><span class="st ${m.status === "POSTED" ? "synced" : m.status === "REVIEW" ? "review" : "cancelled"}">${esc(m.status)}</span>${m.status === "CANCELLED" && m.resolve_note ? `<br>${esc(m.resolve_note)}<br>${esc(m.resolved_by_name || "")}` : ""}</td></tr>`;
}
async function adminReport() {
  const pane = document.getElementById("pane"); const t = todayLk();
  pane.innerHTML = `<h1>Stock report<span class="si">තොග වාර්තාව</span></h1>
    <div class="card noprint"><div class="row"><div><label>From / සිට</label><input type="date" id="df" value="${t}"></div>
      <div><label>To / දක්වා</label><input type="date" id="dt" value="${t}"></div></div>
      <button class="block" id="run">Show report / පෙන්වන්න</button>
      <button class="block secondary" id="print">Print / Save as PDF</button></div><div id="out"></div>`;
  const run = async () => {
    const out = document.getElementById("out"); out.innerHTML = "Loading…";
    try {
      const r = await rpc("report", { from: document.getElementById("df").value, to: document.getElementById("dt").value });
      const L = ["PRODUCTION", "MINI", "SHOP", ...branches(true).map((x) => x.code), "TRANSIT", "LOSS"];
      out.innerHTML = `<p class="small muted">New Monis Bakery &amp; Restaurant (Pvt) Ltd · ${esc(r.from)} to ${esc(r.to)} (Sri Lanka time) · generated ${esc(r.generated_at_lk)}</p>
      ${diffSection(r)}${transitSection(r)}
      ${r.review.length ? `<div class="card" style="border-left:6px solid var(--bad)"><h2 style="margin-top:0">⚠ Needs review (${r.review.length})
        <span class="si">සමාලෝචනය අවශ්‍යයි</span></h2><p class="small">Saved offline, but another device had already used the stock. Not counted in balances until ${canDecide() ? "you decide" : "the Admin decides"}.</p>
        ${r.review.map((m) => `<div class="card" data-mid="${m.id}"><b>${esc(MOVES[m.type].title[0])}</b> · ${esc(m.user_name)} · saved ${esc(m.saved_at_lk)}<br>
          ${m.items.map((i) => `${esc(i.name_en)}: <b>${i.qty}</b>${!canDecide() ? "" : ` <input type="number" min="0" inputmode="numeric" data-pid="${i.product_id}" value="${i.qty}" style="width:110px;min-height:44px;display:inline-block">`}`).join("<br>")}
          <p class="err small">${esc(m.review_reason)}</p>${m.note ? `<p class="small">📝 ${esc(m.note)}</p>` : ""}
          ${canDecide() ? `<div class="row"><button data-res="POST">Post these quantities</button><button class="danger" data-res="CANCEL">Cancel entry</button></div>` : ""}</div>`).join("")}</div>` : ""}
      <div class="card"><h2 style="margin-top:0">Totals in period<span class="si">කාලය තුළ එකතුව</span></h2><div class="scroll"><table>
        <tr><th>Product</th><th class="n">Produced<span class="si">නිෂ්පාදිත</span></th><th class="n">To Mini Store<span class="si">කුඩා ගබඩාවට</span></th><th class="n">Mini → Shop<span class="si">සාප්පුවට</span></th><th class="n">Sent direct<span class="si">කෙලින්ම යැවූ</span></th><th class="n">Received direct<span class="si">භාරගත්</span></th></tr>
        ${r.products.map((p) => `<tr><td>${pname(p)}</td><td class="n">${p.produced}</td><td class="n">${p.transferred}</td><td class="n">${p.collected}</td><td class="n">${p.dispatched || 0}</td><td class="n">${p.received_direct || 0}</td></tr>`).join("")}</table></div></div>
      <div class="card"><h2 style="margin-top:0">Balances at end of ${esc(r.to)}<span class="si">ශේෂ</span></h2><div class="scroll"><table>
        <tr><th>Product</th>${L.map((l) => `<th class="n">${esc(LOC[l][0])}</th>`).join("")}</tr>
        ${r.products.map((p) => `<tr><td>${pname(p)}</td>${L.map((l) => `<td class="n"><b>${p.balance_end[l]}</b></td>`).join("")}</tr>`).join("")}</table></div></div>
      <h2>Movements (${r.movements.length})<span class="si">චලනයන්</span></h2>
      <div class="scroll"><table><tr><th>Date &amp; time (LK)</th><th>Product</th><th class="n">Qty</th><th>From</th><th>To</th><th>User</th><th>Note</th><th>Status</th></tr>
        ${r.movements.map(mvRow).join("")}</table></div>`;
      const byId = {}; [...r.movements, ...r.in_transit || [], ...r.differences || []].forEach((m) => (byId[m.id] = m));
      out.querySelectorAll("[data-print]").forEach((b) => (b.onclick = () => printDeliveryNote(noteFromServer(byId[b.dataset.print]))));
      out.querySelectorAll("[data-diff]").forEach((b) => (b.onclick = async () => {
        const card = b.closest("[data-did]"); b.disabled = true;
        try {
          await rpc("resolve_difference", { movement_id: +card.dataset.did, action: b.dataset.diff, note: card.querySelector("input").value });
          toast(b.dataset.diff === "RETURN" ? "Returned to where it was sent from" : "Written off", "ok"); refreshBoot().catch(() => {}); run();
        } catch (e) { toast(e.message, "bad"); b.disabled = false; }
      }));
      out.querySelectorAll("[data-res]").forEach((b) => (b.onclick = async () => {
        const card = b.closest("[data-mid]"); b.disabled = true;
        const items = [...card.querySelectorAll("input[data-pid]")].map((i) => ({ product_id: +i.dataset.pid, qty: parseInt(i.value, 10) || 0 }));
        try {
          const res = await rpc("resolve_review", { movement_id: +card.dataset.mid, action: b.dataset.res, items });
          if (res.status === "REJECTED") toast("Not enough stock: " + res.shortages.map((x) => `${x.name_en} available ${x.available}`).join(", "), "bad", 7000);
          else { toast(res.status === "POSTED" ? "Posted" : "Cancelled", "ok"); refreshBoot().catch(() => {}); run(); }
        } catch (e) { toast(e.message, "bad"); } finally { b.disabled = false; }
      }));
    } catch (e) { out.innerHTML = `<p class="err">${esc(e.message)}</p>`; }
  };
  document.getElementById("run").onclick = run;
  document.getElementById("print").onclick = () => window.print();
  run();
}
const placeOpts = (cur) => [["", "Any place / ඕනෑම තැනක්"], ["PRODUCTION", LOC.PRODUCTION[0]], ["MINI", LOC.MINI[0]], ["SHOP", LOC.SHOP[0]],
  ...branches(true).map((b) => [b.code, b.name_en])].map(([c, t]) => `<option value="${c}" ${c === cur ? "selected" : ""}>${esc(t)}</option>`).join("");
async function adminStaff() {
  const pane = document.getElementById("pane");
  const draw = (list) => {
    pane.innerHTML = `<h1>Staff sign-ins<span class="si">කාර්ය මණ්ඩලය</span></h1>
      <div class="card"><h2 style="margin-top:0">Create a staff sign-in<span class="si">අලුත් සේවකයෙක් එක් කරන්න</span></h2><form id="ns">
        <label>Full name / සම්පූර්ණ නම *</label><input name="n" required maxlength="80">
        <label>Username / පරිශීලක නාමය *</label><input name="u" required autocomplete="off" autocapitalize="none" pattern="[A-Za-z0-9._\\-]{3,30}" title="3-30 letters or numbers, no spaces">
        <label>Password / මුරපදය * (6+)</label><input name="p" required minlength="6" autocomplete="new-password">
        <label>Place (optional) / ස්ථානය</label><select name="l">${placeOpts("")}</select>
        <label>Role / භූමිකාව *</label><select name="r">${["STOREKEEPER", "MANAGER", "CASHIER", "ADMIN"].map((k) => `<option value="${k}">${ROLE[k][0]} – ${ROLE[k][1]}</option>`).join("")}</select>
        <button class="block" id="nsBtn">Create / සාදන්න</button></form>
        <p class="small muted">Give the staff member their username and password. They can sign in on any phone.</p></div>
      <p class="small muted">Staff can also create their own sign-in on their phone ("New staff member?"). Then give them a role here.</p>
      ${list.map((u) => `<div class="card" data-uid="${esc(u.user_id)}">
        <b>${esc(u.full_name)}</b> <span class="muted">@${esc(u.username)}</span>
        ${u.role === "PENDING" ? `<span class="st review">NEW – needs a role</span>` : ""} ${u.active ? "" : `<span class="st cancelled">switched off</span>`}
        <div class="row" style="margin-top:8px"><select data-f="role">${Object.keys(ROLE).map((k) => `<option value="${k}" ${k === u.role ? "selected" : ""}>${ROLE[k][0]}</option>`).join("")}</select>
          <button class="secondary" data-f="active" data-v="${u.active ? 0 : 1}">${u.active ? "Switch off" : "Switch on"}</button></div>
        <label class="small">Works at / වැඩ කරන ස්ථානය</label><select data-f="loc">${placeOpts(u.location || "")}</select>
        <div class="row"><input type="password" placeholder="New password (6+)" data-f="pw"><button class="secondary" data-f="setpw">Set</button></div>
        ${u.user_id === (session() && session().user_id) ? "" : `<button class="secondary block" data-f="del" style="margin-top:8px;color:#a3261b;border-color:#a3261b">🗑 Delete sign-in / ඉවත් කරන්න</button><div data-f="delc"></div>`}</div>`).join("")}`;
    const upd = async (uid, p, msg) => { try { draw(await rpc("admin_update_staff", { user_id: uid, ...p })); toast(msg, "ok"); } catch (e) { toast(e.message, "bad"); } };
    const f = document.getElementById("ns");
    f.onsubmit = async (ev) => {
      ev.preventDefault(); const btn = document.getElementById("nsBtn"); btn.disabled = true; btn.textContent = "Creating…";
      const uname = f.u.value.trim().toLowerCase(), role = f.r.value;
      try {
        if (list.some((x) => x.username === uname)) throw new Error("That username is already taken");
        // make the sign-in without signing the Admin out (the new person's session is not kept)
        const { res, data } = await http("/auth/v1/signup", { method: "POST",
          body: JSON.stringify({ email: usernameToEmail(uname), password: f.p.value, data: { username: uname, full_name: f.n.value.trim() } }) });
        if (!res.ok) throw new Error(authMsg(data));
        const uid = (data.user && data.user.id) || data.id;
        if (!uid) throw new Error("Sign-in was not created – please try again");
        draw(await rpc("admin_update_staff", { user_id: uid, role, location: f.l.value }));
        toast(`${uname} created as ${ROLE[role][0]} ✓`, "ok", 6000);
      } catch (e) { toast(e.message, "bad", 7000); btn.disabled = false; btn.textContent = "Create / සාදන්න"; }
    };
    pane.querySelectorAll("[data-uid]").forEach((c) => {
      const uid = c.dataset.uid;
      c.querySelector('[data-f="role"]').onchange = (e) => upd(uid, { role: e.target.value }, "Role saved");
      c.querySelector('[data-f="active"]').onclick = (e) => upd(uid, { active: e.target.dataset.v === "1" }, "Saved");
      c.querySelector('[data-f="loc"]').onchange = (e) => upd(uid, { location: e.target.value }, "Place saved");
      const del = c.querySelector('[data-f="del"]');
      if (del) del.onclick = async () => {
        const box = c.querySelector('[data-f="delc"]'), name = c.querySelector("b").textContent;
        if (!del.dataset.sure) {
          del.dataset.sure = "1"; del.textContent = "Tap again to delete / නැවත ඔබන්න";
          box.innerHTML = `<p class="small err">Delete ${esc(name)}? They can no longer sign in. Anyone with stock entries is kept – use Switch off for them.<br>${esc(name)} ඉවත් කරනවාද? ඔවුන්ට තවදුරටත් පුරන්න බැහැ.</p>`;
          return;
        }
        del.disabled = true;
        try { draw(await rpc("admin_delete_staff", { user_id: uid })); toast(`${name} deleted`, "ok"); }
        catch (e) { toast(e.message, "bad", 8000); del.disabled = false; delete del.dataset.sure; del.textContent = "🗑 Delete sign-in / ඉවත් කරන්න"; box.innerHTML = ""; }
      };
      c.querySelector('[data-f="setpw"]').onclick = async () => {
        try { await rpc("admin_set_password", { user_id: uid, password: c.querySelector('[data-f="pw"]').value }); toast("Password changed", "ok"); }
        catch (e) { toast(e.message, "bad"); }
      };
    });
  };
  try { draw(await rpc("admin_list_staff", {})); } catch (e) { pane.innerHTML = `<p class="err">${esc(e.message)}</p>`; }
}
function adminProducts() {
  const pane = document.getElementById("pane");
  const all = (S.boot.products || []);
  pane.innerHTML = `<div class="noprint"><h1>Products &amp; barcodes<span class="si">භාණ්ඩ සහ බාර්කෝඩ්</span></h1>
    ${all.map((p) => `<div class="card"><form data-id="${p.id}">
      <div class="row"><div><label>English</label><input name="name_en" value="${esc(p.name_en)}" required></div>
      <div><label>සිංහල</label><input name="name_si" value="${esc(p.name_si)}" required></div></div>
      <label>Barcode (one per product, reusable)</label><input name="barcode" value="${esc(p.barcode)}" required>
      <div class="row" style="margin-top:8px"><button>Save</button>
      <button type="button" class="secondary" data-toggle="${p.active ? 0 : 1}">${p.active ? "Switch off" : "Switch on"}</button></div></form></div>`).join("")}
    <div class="card"><h2 style="margin-top:0">Add product / භාණ්ඩයක් එක් කරන්න</h2><form id="np">
      <label>English name</label><input name="name_en" required><label>Sinhala name / සිංහල නම</label><input name="name_si" required>
      <label>Barcode (scan the pack, or leave blank to make one)</label><input name="barcode">
      <button class="block">Add</button></form></div>
    <button class="block secondary" id="printLabels">🖨 Print barcode labels</button></div>
    <div class="label-sheet">${all.filter((p) => p.active).map((p) => `<div class="label"><div><b>${esc(p.name_si)}</b> · ${esc(p.name_en)}</div>
      ${code128svg(p.barcode)}<div class="small">${esc(p.barcode)}</div></div>`).join("")}</div>`;
  const save = async (body) => { try { const b = await rpc("admin_save_product", body); setBoot(b); toast("Saved", "ok"); adminProducts(); } catch (e) { toast(e.message, "bad"); } };
  pane.querySelectorAll("form[data-id]").forEach((f) => {
    f.onsubmit = (e) => { e.preventDefault(); save({ id: +f.dataset.id, ...Object.fromEntries(new FormData(f)) }); };
    f.querySelector("[data-toggle]").onclick = (e) => save({ id: +f.dataset.id, ...Object.fromEntries(new FormData(f)), active: e.target.dataset.toggle === "1" });
  });
  const np = document.getElementById("np");
  np.onsubmit = (e) => { e.preventDefault(); const b = Object.fromEntries(new FormData(np));
    if (!b.barcode) b.barcode = "NM" + (1000 + Math.max(0, ...all.map((p) => +String(p.barcode).replace(/\D/g, "") || 0)) % 1000 + 1);
    save(b); };
  document.getElementById("printLabels").onclick = () => window.print();
}

// ================================================================ start
async function start() {
  if (S.boot) syncLocs();
  if ("serviceWorker" in navigator) {
    // Automatic update: a new version installs in the background, then the app reloads itself
    // (never in the middle of a save or while items are being entered).
    const hadController = !!navigator.serviceWorker.controller;
    navigator.serviceWorker.register("sw.js").then((reg) => {
      const check = () => reg.update().catch(() => {});
      document.addEventListener("visibilitychange", () => { if (document.visibilityState === "visible") check(); });
      setInterval(check, 5 * 60 * 1000);
    }).catch(() => {});
    let reloading = false;
    navigator.serviceWorker.addEventListener("controllerchange", () => {
      if (!hadController || reloading) return;
      reloading = true;
      const go = () => {
        const onEntryScreen = /^#(move|receive|additem|bags)/.test(location.hash);
        if (S.busy || S.syncing || S.dirty || (onEntryScreen && document.querySelector("#lines .line, #dnBox .found, #bagForm form"))) {
          document.getElementById("netbar").className = "netbar wait";
          document.getElementById("netbar").textContent = "New version ready – it will update after you save. / අලුත් සංස්කරණය සූදානම්";
          return setTimeout(go, 2000);
        }
        toast("Updating to the new version… / යාවත්කාලීන වෙමින්", "info", 2000);
        setTimeout(() => location.reload(), 600);
      };
      go();
    });
  }
  if (navigator.storage && navigator.storage.persist) navigator.storage.persist().catch(() => {});
  route();
  if (configured() && session()) syncAll().then(() => { if (!S.boot) route(); });
}
start();
