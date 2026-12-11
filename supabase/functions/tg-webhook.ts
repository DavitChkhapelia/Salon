// Supabase Edge Function: tg-webhook
// Telegram -> this function. Confirms the client's phone number and links it to the site device.
// Secrets needed (Edge Functions -> Secrets): TG_BOT_TOKEN, TG_WEBHOOK_SECRET
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided automatically.
import { createClient } from "jsr:@supabase/supabase-js@2";

const TOKEN = Deno.env.get("TG_BOT_TOKEN")!;
const SECRET = Deno.env.get("TG_WEBHOOK_SECRET")!;
const SITE = "https://salon.suzies.workers.dev/";
const sb = createClient(
  Deno.env.get("SUPABASE_URL")!,
  Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
  { auth: { persistSession: false } },
);

type L = "ka" | "en" | "ru";
const T = {
  hello: {
    ka: `გამარჯობა! ჯავშნის გასაკეთებლად გახსენით საიტი: ${SITE}`,
    en: `Hello! To book a visit, please open the website: ${SITE}`,
    ru: `Здравствуйте! Чтобы записаться, откройте сайт: ${SITE}`,
  },
  ask: {
    ka: "დააჭირეთ ღილაკს ნომრის გასაზიარებლად. დავადასტურებთ და გამოგიგზავნით შეტყობინებებს ჯავშნებზე.",
    en: "Tap the button below to share your phone number. We will confirm it and send you notifications about your bookings.",
    ru: "Нажмите кнопку ниже, чтобы поделиться номером телефона. Мы подтвердим его и будем присылать уведомления о записях.",
  },
  btn: {
    ka: "📱 ნომრის გაზიარება",
    en: "📱 Share my number",
    ru: "📱 Поделиться номером",
  },
  done: {
    ka: "მზადაა ✅ ახლა მიიღებთ შეტყობინებებს ჯავშნებზე. გამორთვა: /stop",
    en: "Done ✅ You will now get notifications about your bookings. To turn them off: /stop",
    ru: "Готово ✅ Теперь вы будете получать уведомления о записях. Отключить: /stop",
  },
  notOwn: {
    ka: "გთხოვთ, გააზიაროთ თქვენი საკუთარი ნომერი ღილაკით.",
    en: "Please share your own number using the button.",
    ru: "Поделитесь своим номером с помощью кнопки.",
  },
  notGe: {
    ka: "მხარდაჭერილია მხოლოდ საქართველოს მობილური ნომრები (+995 5XX).",
    en: "Only Georgian mobile numbers (+995 5XX) are supported.",
    ru: "Поддерживаются только грузинские мобильные номера (+995 5XX).",
  },
  expired: {
    ka: `ბმული ვადაგასულია. გახსენით ბოტი საიტიდან თავიდან: ${SITE}`,
    en: `This link has expired. Please open the bot from the website again: ${SITE}`,
    ru: `Ссылка устарела. Откройте бота с сайта ещё раз: ${SITE}`,
  },
  stop: {
    ka: "შეტყობინებები გამორთულია.",
    en: "Notifications are turned off.",
    ru: "Уведомления отключены.",
  },
} as const;

const pick = (l?: string): L => (l === "en" || l === "ru" ? l : "ka");
const fromTg = (c?: string): L => (c?.startsWith("ru") ? "ru" : c?.startsWith("en") ? "en" : "ka");

async function say(chat: number, text: string, extra: Record<string, unknown> = {}) {
  await fetch(`https://api.telegram.org/bot${TOKEN}/sendMessage`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ chat_id: chat, text, ...extra }),
  });
}

const tooOld = (iso: string) => Date.now() - new Date(iso).getTime() > 30 * 60 * 1000;

Deno.serve(async (req) => {
  const ok = new Response("ok");
  if (req.headers.get("x-telegram-bot-api-secret-token") !== SECRET) {
    return new Response("forbidden", { status: 401 });
  }
  try {
    const u = await req.json();
    const m = u?.message;
    if (!m || m.chat?.type !== "private") return ok;
    const chat: number = m.chat.id;
    const text: string = m.text ?? "";

    // /start <code>  (opened from the website button)
    if (text.startsWith("/start")) {
      const code = text.split(/\s+/)[1];
      if (!code) {
        await say(chat, T.hello[fromTg(m.from?.language_code)]);
        return ok;
      }
      const { data: row, error: e1 } = await sb.from("tg_codes").select("*").eq("code", code).maybeSingle();
      if (e1) console.error("select tg_codes failed:", JSON.stringify(e1));
      if (!row || tooOld(row.created_at)) {
        await say(chat, T.expired[row ? pick(row.lang) : fromTg(m.from?.language_code)]);
        return ok;
      }
      const { error: e2 } = await sb.from("tg_codes").update({ chat_id: chat }).eq("code", code);
      if (e2) console.error("update tg_codes failed:", JSON.stringify(e2));
      const l = pick(row.lang);
      await say(chat, T.ask[l], {
        reply_markup: {
          keyboard: [[{ text: T.btn[l], request_contact: true }]],
          resize_keyboard: true,
          one_time_keyboard: true,
        },
      });
      return ok;
    }

    // contact shared
    if (m.contact) {
      const { data: row, error: e3 } = await sb.from("tg_codes").select("*").eq("chat_id", chat)
        .order("created_at", { ascending: false }).limit(1).maybeSingle();
      if (e3) console.error("select by chat failed:", JSON.stringify(e3));
      const l = row ? pick(row.lang) : fromTg(m.from?.language_code);
      if (!row || tooOld(row.created_at)) {
        await say(chat, T.expired[l], { reply_markup: { remove_keyboard: true } });
        return ok;
      }
      if (m.contact.user_id !== m.from?.id) {
        await say(chat, T.notOwn[l]);
        return ok;
      }
      const phone = String(m.contact.phone_number ?? "").replace(/\D/g, "");
      if (!/^9955\d{8}$/.test(phone)) {
        await say(chat, T.notGe[l]);
        return ok;
      }
      await sb.from("tg_links").delete().eq("chat_id", chat);
      const { error: e4 } = await sb.from("tg_links").upsert({ phone, chat_id: chat, lang: l });
      if (e4) console.error("upsert tg_links failed:", JSON.stringify(e4));
      const { error: e5 } = await sb.from("tg_devices").upsert({ token: row.token, phone });
      if (e5) console.error("upsert tg_devices failed:", JSON.stringify(e5));
      await sb.from("tg_codes").delete().eq("chat_id", chat);
      await say(chat, T.done[l], { reply_markup: { remove_keyboard: true } });
      await sb.rpc("tg_after_link", { p_phone: phone });   // sends the upcoming bookings
      return ok;
    }

    // /stop
    if (text.startsWith("/stop")) {
      const { data: link } = await sb.from("tg_links").select("phone,lang").eq("chat_id", chat).maybeSingle();
      if (link) {
        await sb.from("tg_devices").delete().eq("phone", link.phone);
        await sb.from("tg_links").delete().eq("chat_id", chat);
      }
      await say(chat, T.stop[link ? pick(link.lang) : fromTg(m.from?.language_code)]);
      return ok;
    }

    await say(chat, T.hello[fromTg(m.from?.language_code)]);
  } catch (e) {
    console.error(e);
  }
  return ok;
});
