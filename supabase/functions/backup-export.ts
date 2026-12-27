// Supabase Edge Function: backup-export
// pg_cron (every night) -> this function -> one ZIP with CSV files -> the owner's Telegram chat.
// Secrets needed (Edge Functions -> Secrets): TG_BOT_TOKEN (already set for tg-webhook), BACKUP_SECRET
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.
// Deploy with "Verify JWT" turned OFF: the caller proves itself with the x-backup-secret header.
import { createClient } from "jsr:@supabase/supabase-js@2";
import { zipSync } from "npm:fflate@0.8.2";

const TOKEN = Deno.env.get("TG_BOT_TOKEN")!;
const SECRET = Deno.env.get("BACKUP_SECRET") ?? "";
const sb = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

// Explicit column lists on purpose: device tokens (bookings.token) are NOT exported.
const TABLES = [
  { name: "bookings", order: "id", cols: ["id", "name", "phone", "d", "t", "minutes", "services", "qty", "lang", "consent_at", "created_at"] },
  { name: "clients", order: "phone", cols: ["phone", "note", "updated_at"] },
  { name: "services", order: "id", cols: ["id", "name", "name_en", "name_ru", "price", "duration_min", "max_qty", "unit", "unit_en", "unit_ru", "icon", "active", "sort", "created_at"] },
  { name: "blocks", order: "id", cols: ["id", "d", "t_from", "t_to", "note", "created_at"] },
  { name: "settings", order: "key", cols: ["key", "value", "updated_at"] },
] as const;

// --- helpers (pure) ---
function cell(v: unknown): string {
  if (v === null || v === undefined) return "";
  let s = Array.isArray(v) ? v.join(";") : typeof v === "object" ? JSON.stringify(v) : String(v);
  // spreadsheet formula injection: a client name like "=HYPERLINK(...)" must stay text
  if (/^[=+\-@\t\r]/.test(s)) s = "'" + s;
  return /[",\r\n]/.test(s) ? '"' + s.replace(/"/g, '""') + '"' : s;
}
function toCsv(cols: readonly string[], rows: Record<string, unknown>[]): string {
  const lines = [cols.join(",")];
  for (const r of rows) lines.push(cols.map((c) => cell(r[c])).join(","));
  return "\uFEFF" + lines.join("\r\n") + "\r\n"; // BOM so Excel/Numbers read Georgian correctly
}
function safeEq(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let d = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) d |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return d === 0;
}
const clean = (m: string) => m.split(TOKEN).join("***"); // fetch errors contain the URL, which contains the token
// --- end helpers ---

async function fetchAll(t: typeof TABLES[number]) {
  const out: Record<string, unknown>[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await sb.from(t.name).select(t.cols.join(",")).order(t.order).range(from, from + 999);
    if (error) throw new Error(`${t.name}: ${error.message}`);
    out.push(...((data ?? []) as unknown as Record<string, unknown>[]));
    if (!data || data.length < 1000) break;
  }
  return out;
}

async function tgText(chat: number, text: string) {
  try {
    await fetch(`https://api.telegram.org/bot${TOKEN}/sendMessage`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ chat_id: chat, text }),
    });
  } catch (_) { /* nothing more we can do */ }
}

Deno.serve(async (req) => {
  if (!SECRET || !safeEq(req.headers.get("x-backup-secret") ?? "", SECRET)) {
    return new Response("forbidden", { status: 401 });
  }
  let chat = 0;
  try {
    const c = await sb.rpc("backup_chat_id");
    if (c.error || !c.data) throw new Error("backup_chat_id: " + (c.error?.message ?? "empty"));
    chat = Number(c.data);

    const enc = new TextEncoder();
    const files: Record<string, Uint8Array> = {};
    const counts: string[] = [];
    for (const t of TABLES) {
      const rows = await fetchAll(t);
      files[`${t.name}.csv`] = enc.encode(toCsv(t.cols, rows));
      counts.push(`${t.name}: ${rows.length}`);
    }
    const day = new Date().toLocaleDateString("sv-SE", { timeZone: "Asia/Tbilisi" });
    const zip = zipSync(files, { level: 6 });

    const fd = new FormData();
    fd.append("chat_id", String(chat));
    fd.append("caption", `Suzie’s backup ${day}\n${counts.join(", ")}`);
    fd.append("document", new Blob([zip as BlobPart], { type: "application/zip" }), `suzies-backup-${day}.zip`);
    const r = await fetch(`https://api.telegram.org/bot${TOKEN}/sendDocument`, { method: "POST", body: fd });
    if (!r.ok) throw new Error(`telegram ${r.status}: ${(await r.text()).slice(0, 200)}`);
    return new Response("ok");
  } catch (e) {
    const msg = clean(String((e as Error)?.message ?? e));
    console.error("backup failed:", msg);
    if (chat) await tgText(chat, "⚠️ Suzie’s backup FAILED: " + msg.slice(0, 300));
    return new Response("error", { status: 500 });
  }
});
