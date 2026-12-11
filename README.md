# Salon — online booking for a beauty salon

A fast, mobile-first booking website for a beauty salon in Tbilisi, Georgia. Clients pick services and a time slot in four steps, get confirmations and reminders in Telegram, and can install the site as an app. The owner manages everything from a built-in admin panel.

**Live demo:** https://salon.suzies.workers.dev/

<!-- Add 3–4 screenshots (or a short GIF) to a docs/ folder and uncomment: -->
<!--
<p>
  <img src="docs/booking.png" width="240" alt="Booking flow">
  <img src="docs/calendar.png" width="240" alt="Date and time selection">
  <img src="docs/success.png" width="240" alt="Booking confirmed">
  <img src="docs/admin.png" width="240" alt="Admin panel">
</p>
-->

## Features

**For clients**
- Four-step booking: services → date → time → name and phone. Multiple services in one visit, with total price and duration.
- Real-time availability: busy slots are hidden, past times are not offered, and the day off (Monday) is shown as unavailable.
- Three languages (Georgian, English, Russian) and light/dark themes, with a circular reveal animation when switching the theme.
- Booking confirmation and a reminder two hours before the visit in **Telegram**, in the language the client used on the site.
- "My bookings" page; clients confirm their phone number through the Telegram bot and see all their bookings on any device.
- Installable as an app (PWA) on Android and iOS, with an in-app browser fallback (Instagram, Viber, Telegram, etc.) that explains how to open the site in a real browser.
- Skeleton loading states, a success animation, respects `prefers-reduced-motion`, 44 px touch targets and visible keyboard focus.

**For the owner (admin panel, behind login)**
- Upcoming, past and per-day booking lists with search by name or phone.
- Add, move and cancel bookings; block hours or whole days.
- Edit services (names in three languages, prices, durations).
- Client notes and statistics.
- Delete individual old bookings.
- Instant Telegram notification for every new booking.
- A separate installable admin app with its own icon.

## Tech stack

| Layer | Technology |
| --- | --- |
| Frontend | Single-file vanilla HTML, CSS and JavaScript (no framework, no build step) |
| Database and auth | Supabase (PostgreSQL, Row Level Security, Auth) |
| Server logic | PL/pgSQL `SECURITY DEFINER` functions, Supabase Edge Function (Deno / TypeScript) |
| Scheduling | `pg_cron` and `pg_net` |
| Notifications | Telegram Bot API |
| Hosting | Cloudflare Workers (static assets) |

## How it works

```
Browser (index.html) ──RPC──▶ Supabase Postgres ──pg_net──▶ Telegram Bot API ──▶ client / owner
                                  ▲   │ pg_cron (every 5 min) → reminders
Telegram ──webhook──▶ Edge Function ┘   (verifies phone via Telegram contact)
```

- **The database is the source of truth.** Overlapping bookings are rejected by an exclusion constraint, and opening hours, duration and the day off are enforced inside the booking function, so a modified client can't bypass them.
- **No direct table access for visitors.** Anonymous users can only call a small set of RPC functions (`create_booking`, `busy_slots`, `my_bookings`, `cancel_my_booking`) and read services. All tables have RLS enabled, and the admin is identified with an `is_admin()` check.
- **Per-device secret token.** A booking is tied to a random token stored on the client's device, so people can see and cancel only their own bookings.
- **Phone verification without SMS.** The bot asks the client to share their Telegram contact. The Edge Function accepts it only when the contact belongs to the sender and is a Georgian mobile number, then links the phone to the device. This avoids paying for SMS codes.
- **Secure webhook.** The Edge Function checks Telegram's secret header, and the bot token lives in Supabase Vault and function secrets, never in the repository.
- **Time zone handling.** All schedule logic uses `Asia/Tbilisi` on both the client and the server.
- **Reminders without duplicates.** A cron job sends a reminder once per booking, resets it when a booking is moved, and skips bookings made less than two hours before the visit.

## Repository structure

```
.
├── index.html                        # The whole client app and admin panel
├── manifest.webmanifest              # PWA manifest (client app)
├── manifest-admin.webmanifest        # PWA manifest (admin app)
├── og.png                            # Social preview image
├── assets/
│   └── icons/                        # Favicons and app icons (incl. maskable and admin variants)
└── supabase/
    ├── telegram_notifications.sql    # Tables, triggers, reminders, phone linking
    ├── hours_and_cleanup.sql         # Working hours 10:00–21:00, admin clean-up
    ├── delete_old_booking.sql        # Admin-only delete of one past booking
    ├── reminder_2h.sql               # Reminder time window and message texts
    └── functions/
        └── tg-webhook.ts             # Telegram webhook (Edge Function)
```

## Setup (short version)

1. Create a Supabase project and apply the database schema and the SQL files in `supabase/` using the SQL editor.
2. Create a Telegram bot with @BotFather. Store its token in Supabase Vault as `tg_bot_token` and in the Edge Function secrets as `TG_BOT_TOKEN`; add a random `TG_WEBHOOK_SECRET`.
3. Deploy `supabase/functions/tg-webhook.ts` as an Edge Function with JWT verification turned off, then register the webhook with Telegram's `setWebhook` using the secret token.
4. Put your Supabase URL, publishable key and bot username into `index.html`.
5. Deploy the static files to Cloudflare (Workers assets or Pages).

## Notes

- The Supabase publishable key in `index.html` is public by design; access is limited by RLS and the RPC functions above. No secrets are stored in this repository.
- The demo content (salon name, services, address) belongs to a sample salon.

## Author

Davit Chkhapelia — [GitHub](https://github.com/DavitChkhapelia)
