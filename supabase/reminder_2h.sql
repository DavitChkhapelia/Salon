-- Reminder 2 hours before the visit (was 1 hour). Run once in Supabase -> SQL Editor.
-- Updates the reminder text and the time window used by the 5-minute cron job; nothing else changes.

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
    when 'remind'    then case l when 'en' then '⏰ Reminder: your visit is in 2 hours' when 'ru' then '⏰ Напоминание: визит через 2 часа'        else '⏰ შეხსენება: ვიზიტი ორ საათში' end
    when 'moved'     then case l when 'en' then '🔁 Your booking was moved'             when 'ru' then '🔁 Запись перенесена'                  else '🔁 ჯავშანი გადატანილია' end
    else                  case l when 'en' then '❌ Your booking was cancelled'         when 'ru' then '❌ Запись отменена'                    else '❌ ჯავშანი გაუქმდა' end
  end;
  v_addr := case l when 'en' then '1 Davit Tavkhelidze St., Tbilisi'
                   when 'ru' then 'ул. Давида Тавхелидзе, 1, Тбилиси'
                   else 'დავით თავხელიძის ქ. 1, თბილისი' end;
  return v_head || E'\n' || v_svc || ' (' || v_sum || ' ₾)' || E'\n' || v_when || E'\n' || v_addr;
end $$;;

create or replace function public.send_reminders()
returns integer language plpgsql security definer set search_path to 'public' as $$
declare b public.bookings; v_chat bigint; n int := 0;
        now_t timestamp := now() at time zone 'Asia/Tbilisi';
begin
  for b in
    select x.* from public.bookings x
     where (x.d + x.t) > now_t
       and (x.d + x.t) <= now_t + interval '120 minutes'
       and (x.created_at at time zone 'Asia/Tbilisi') < (x.d + x.t) - interval '120 minutes'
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
end $$;;

-- Revoke again (CREATE OR REPLACE keeps existing grants, this is just for safety)
revoke all on function public.tg_text(text, public.bookings), public.send_reminders() from public, anon, authenticated;
grant execute on function public.tg_text(text, public.bookings), public.send_reminders() to service_role;
