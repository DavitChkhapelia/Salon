-- Telegram notifications for clients + phone login via the bot.
-- Run once in Supabase -> SQL Editor (whole file). Safe to re-run.
-- Prerequisites: pg_net enabled (you already use it), Vault secrets tg_bot_token (you already have it).

-- 1) Tables -----------------------------------------------------------------
alter table public.bookings add column if not exists lang text not null default 'ka';
do $$ begin
  alter table public.bookings add constraint bookings_lang_check check (lang in ('ka','en','ru'));
exception when duplicate_object then null; end $$;

create table if not exists public.tg_links (        -- phone -> telegram chat
  phone text primary key check (phone ~ '^9955[0-9]{8}$'),
  chat_id bigint not null,
  lang text not null default 'ka',
  created_at timestamptz not null default now()
);
create unique index if not exists tg_links_chat_idx on public.tg_links(chat_id);
create table if not exists public.tg_devices (      -- site device token -> verified phone
  token text primary key,
  phone text not null,
  created_at timestamptz not null default now()
);
create table if not exists public.tg_codes (        -- one-time start codes
  code text primary key,
  token text not null,
  lang text not null default 'ka',
  chat_id bigint,
  created_at timestamptz not null default now()
);
create table if not exists public.booking_reminders (
  booking_id uuid primary key references public.bookings(id) on delete cascade,
  sent_at timestamptz not null default now()
);
alter table public.tg_links enable row level security;
alter table public.tg_devices enable row level security;
alter table public.tg_codes enable row level security;
alter table public.booking_reminders enable row level security;
revoke all on public.tg_links, public.tg_devices, public.tg_codes, public.booking_reminders from anon, authenticated;

-- 2) Sending helpers ------------------------------------------------------------
create or replace function public.tg_send(p_chat bigint, p_text text)
returns void language plpgsql security definer set search_path to 'public','pg_temp' as $$
declare v_token text;
begin
  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'tg_bot_token';
  if v_token is null then return; end if;
  perform net.http_post(
    url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    headers := jsonb_build_object('Content-Type','application/json'),
    body := jsonb_build_object('chat_id', p_chat, 'text', p_text));
exception when others then null;
end $$;

create or replace function public.tg_text(p_kind text, p_b public.bookings)
returns text language plpgsql stable security definer set search_path to 'public' as $$
declare
  l text := coalesce(p_b.lang,'ka');
  v_svc text; v_sum int; v_head text; v_addr text;
  v_when text := to_char(p_b.d,'DD.MM.YYYY') || ' ' || to_char(p_b.t,'HH24:MI') || '–'
                 || to_char(p_b.t + make_interval(mins => p_b.minutes),'HH24:MI');
begin
  select string_agg(case l when 'en' then coalesce(nullif(s.name_en,''), s.name)
                           when 'ru' then coalesce(nullif(s.name_ru,''), s.name)
                           else s.name end, ', ' order by s.sort, s.created_at),
         coalesce(sum(s.price),0)
    into v_svc, v_sum from public.services s where s.id = any(p_b.services);
  v_svc := coalesce(v_svc, array_to_string(p_b.services, ', '));
  v_head := case p_kind
    when 'confirm'   then case l when 'en' then 'Your booking is confirmed ✅'        when 'ru' then 'Запись подтверждена ✅'               else 'ჯავშანი დადასტურებულია ✅' end
    when 'remind'    then case l when 'en' then '⏰ Reminder: your visit is in 1 hour' when 'ru' then '⏰ Напоминание: визит через час'        else '⏰ შეხსენება: ვიზიტი ერთ საათში' end
    when 'moved'     then case l when 'en' then '🔁 Your booking was moved'             when 'ru' then '🔁 Запись перенесена'                  else '🔁 ჯავშანი გადატანილია' end
    else                  case l when 'en' then '❌ Your booking was cancelled'         when 'ru' then '❌ Запись отменена'                    else '❌ ჯავშანი გაუქმდა' end
  end;
  v_addr := case l when 'en' then '1 Davit Tavkhelidze St., Tbilisi'
                   when 'ru' then 'ул. Давида Тавхелидзе, 1, Тбилиси'
                   else 'დავით თავხელიძის ქ. 1, თბილისი' end;
  return v_head || E'\n' || v_svc || ' (' || v_sum || ' ₾)' || E'\n' || v_when || E'\n' || v_addr;
end $$;

-- 3) Notify the client when a booking is created / moved / cancelled ----------------
create or replace function public.notify_client()
returns trigger language plpgsql security definer set search_path to 'public','pg_temp' as $$
declare r public.bookings; v_chat bigint; v_kind text;
begin
  if tg_op = 'DELETE' then
    r := old; v_kind := 'cancelled';
    if (r.d + r.t) <= (now() at time zone 'Asia/Tbilisi') then return null; end if;
  elsif tg_op = 'INSERT' then
    r := new; v_kind := 'confirm';
  else
    r := new; v_kind := 'moved';
    delete from public.booking_reminders where booking_id = r.id;   -- remind again for the new time
  end if;
  select chat_id into v_chat from public.tg_links where phone = r.phone;
  if v_chat is null then return null; end if;
  perform public.tg_send(v_chat, public.tg_text(v_kind, r));
  return null;
exception when others then return null;
end $$;

drop trigger if exists bookings_notify_client_ins on public.bookings;
drop trigger if exists bookings_notify_client_del on public.bookings;
drop trigger if exists bookings_notify_client_upd on public.bookings;
create trigger bookings_notify_client_ins after insert on public.bookings
  for each row execute function public.notify_client();
create trigger bookings_notify_client_del after delete on public.bookings
  for each row execute function public.notify_client();
create trigger bookings_notify_client_upd after update of d, t on public.bookings
  for each row when (old.d is distinct from new.d or old.t is distinct from new.t)
  execute function public.notify_client();

-- 4) Reminder 1 hour before the visit (called by pg_cron every 5 minutes) ---------------
create or replace function public.send_reminders()
returns integer language plpgsql security definer set search_path to 'public' as $$
declare b public.bookings; v_chat bigint; n int := 0;
        now_t timestamp := now() at time zone 'Asia/Tbilisi';
begin
  for b in
    select x.* from public.bookings x
     where (x.d + x.t) > now_t
       and (x.d + x.t) <= now_t + interval '60 minutes'
       and (x.created_at at time zone 'Asia/Tbilisi') < (x.d + x.t) - interval '60 minutes'
       and not exists (select 1 from public.booking_reminders r where r.booking_id = x.id)
  loop
    select chat_id into v_chat from public.tg_links where phone = b.phone;
    if v_chat is not null then
      perform public.tg_send(v_chat, public.tg_text('remind', b));
      insert into public.booking_reminders(booking_id) values (b.id) on conflict do nothing;
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create extension if not exists pg_cron with schema pg_catalog;
select cron.schedule('send-reminders', '*/5 * * * *', 'select public.send_reminders()');

-- 5) Linking a device to a phone via the bot --------------------------------------------
create or replace function public.tg_link_start(p_token text, p_lang text default 'ka')
returns text language plpgsql security definer set search_path to 'public' as $$
declare v_code text;
begin
  if p_token is null or char_length(p_token) < 20 then raise exception 'bad_token'; end if;
  delete from public.tg_codes where created_at < now() - interval '1 day' or token = p_token;
  v_code := replace(gen_random_uuid()::text, '-', '');
  insert into public.tg_codes(code, token, lang)
    values (v_code, p_token, case when p_lang in ('en','ru') then p_lang else 'ka' end);
  return v_code;
end $$;

create or replace function public.tg_linked(p_token text)
returns boolean language sql stable security definer set search_path to 'public' as $$
  select p_token is not null and char_length(p_token) >= 20
     and exists (select 1 from public.tg_devices where token = p_token)
$$;

-- called by the Edge Function right after the phone is confirmed
create or replace function public.tg_after_link(p_phone text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare b public.bookings; v_chat bigint;
begin
  select chat_id into v_chat from public.tg_links where phone = p_phone;
  if v_chat is null then return; end if;
  for b in select * from public.bookings
            where phone = p_phone and (d + t) > (now() at time zone 'Asia/Tbilisi') order by d, t
  loop
    perform public.tg_send(v_chat, public.tg_text('confirm', b));
  end loop;
end $$;

-- "My bookings" now also shows every booking of the verified phone
create or replace function public.my_bookings(p_token text)
returns table(id uuid, name text, services text[], minutes integer, d date, t time without time zone)
language sql stable security definer set search_path to 'public' as $$
  select b.id, b.name, b.services, b.minutes, b.d, b.t from public.bookings b
   where p_token is not null and char_length(p_token) >= 20
     and (b.token = p_token or b.phone in (select v.phone from public.tg_devices v where v.token = p_token))
   order by b.d, b.t
$$;

create or replace function public.cancel_my_booking(p_id uuid, p_token text)
returns boolean language plpgsql security definer set search_path to 'public' as $$
begin
  if p_token is null or char_length(p_token) < 20 then return false; end if;
  delete from public.bookings b
   where b.id = p_id
     and (b.token = p_token or b.phone in (select v.phone from public.tg_devices v where v.token = p_token))
     and (b.d + b.t) > (now() at time zone 'Asia/Tbilisi');
  return found;
end $$;

-- 6) create_booking now stores the site language (p_lang) -------------------------------
drop function if exists public.create_booking(text, text, text[], date, time without time zone, text);
CREATE OR REPLACE FUNCTION public.create_booking(p_name text, p_phone text, p_services text[], p_date date, p_time time without time zone, p_token text, p_lang text default 'ka')
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_now timestamp := now() at time zone 'Asia/Tbilisi';
  v_id uuid;
  v_list text[];
  v_min int;
  v_n int;
  v_s int;
begin
  if p_token is null or char_length(p_token) < 20 then raise exception 'bad_token'; end if;
  if p_date is null or p_time is null then raise exception 'bad_time'; end if;
  if (p_date + p_time) <= v_now or p_date > v_now::date + 21 then raise exception 'bad_time'; end if;
  -- Monday is a day off (extract dow: 0=Sunday, 1=Monday)
  if extract(dow from p_date) = 1 then raise exception 'bad_time'; end if;

  select array_agg(s.id order by s.sort, s.created_at), coalesce(sum(s.duration_min), 0), count(*)
    into v_list, v_min, v_n
    from public.services s where s.id = any(p_services) and s.active;
  if p_services is null or v_n = 0 or v_n <> (select count(distinct x) from unnest(p_services) x) then
    raise exception 'bad_service';
  end if;

  v_s := extract(hour from p_time)::int * 60 + extract(minute from p_time)::int;
  -- начало записи только в :00 или :30
  if v_s < 600 or v_s % 30 <> 0 or v_s + v_min > 1140 then raise exception 'bad_time'; end if;

  if exists (select 1 from public.blocks k
              where k.d = p_date
                and v_s < extract(hour from k.t_to)::int * 60 + extract(minute from k.t_to)::int + 60
                and v_s + v_min > extract(hour from k.t_from)::int * 60 + extract(minute from k.t_from)::int) then
    raise exception 'slot_taken';
  end if;

  insert into public.bookings (name, phone, services, minutes, d, t, token, lang)
  values (btrim(p_name), p_phone, v_list, v_min, p_date, p_time, p_token,
          case when p_lang in ('en','ru') then p_lang else 'ka' end)
  returning id into v_id;
  return v_id;
exception when unique_violation or exclusion_violation then
  raise exception 'slot_taken';
end;
$function$;

-- 7) Permissions ----------------------------------------------------------------------------
revoke all on function public.tg_send(bigint, text), public.tg_text(text, public.bookings),
  public.notify_client(), public.send_reminders(), public.tg_after_link(text)
  from public, anon, authenticated;
grant execute on function public.tg_send(bigint, text), public.tg_text(text, public.bookings),
  public.notify_client(), public.send_reminders(), public.tg_after_link(text) to service_role;
grant execute on function public.tg_link_start(text, text), public.tg_linked(text),
  public.my_bookings(text), public.cancel_my_booking(uuid, text),
  public.create_booking(text, text, text[], date, time without time zone, text, text) to anon, authenticated;

notify pgrst, 'reload schema';
