// Sends "bag stock low" to the owner's Telegram (same bot and chat as the attendance reports).
// Called only by the database (nm.bag_alerts_send) with the key kept in Supabase Vault.
const KEY_SHA256 = "706eec308ce630aa953cdd9f9ac98fded7d600cfd8f7a50272a4f1b85f45f356";
const CHAT_ID = "7834819647";
const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b), (v) => v.toString(16).padStart(2, "0")).join("");
const n = (v: unknown) => Number(v).toLocaleString("en-US");
Deno.serve(async (req) => {
  if (req.method !== "POST") return Response.json({}, { status: 405 });
  const key = req.headers.get("x-bag-key") || "";
  if (hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(key))) !== KEY_SHA256) return Response.json({}, { status: 403 });
  const token = Deno.env.get("TELEGRAM_BOT_TOKEN");
  if (!token) return Response.json({ error: "setup" }, { status: 503 });
  try {
    const a = await req.json();
    const text = `⚠️ බෑග් ස්ටොක් එක ලෝ / Bag stock LOW\n\n🛍 ${String(a.name_si).slice(0, 80)} / ${String(a.name_en).slice(0, 80)}\n` +
      `ඉතිරි / Left: ${n(a.qty)}\nඅවම මට්ටම / Minimum: ${n(a.min_qty)}\n🕒 ${String(a.at_lk).slice(0, 16)}\n\nNew Monis Production Stocks`;
    const r = await fetch(`https://api.telegram.org/bot${token}/sendMessage`, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: CHAT_ID, text }), signal: AbortSignal.timeout(13000) });
    const j = await r.json();
    return Response.json({ ok: j.ok === true }, { status: j.ok ? 200 : 502 });
  } catch { return Response.json({ error: "telegram_unavailable" }, { status: 502 }); }
});
