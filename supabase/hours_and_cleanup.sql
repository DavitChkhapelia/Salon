-- Working hours until 21:00 (last 1-hour booking starts at 20:00) + clean-up of old bookings.
-- Run once in Supabase -> SQL Editor (whole file). Safe to re-run.

-- 1) Allow bookings until 21:00 -----------------------------------------------------
alter table public.bookings drop constraint if exists bookings_fit_check;
alter table public.bookings add constraint bookings_fit_check
  check ((((extract(hour from t))::integer * 60) + (extract(minute from t))::integer + minutes) <= 1260);

alter table public.bookings drop constraint if exists bookings_t_check;
alter table public.bookings add constraint bookings_t_check
  check (t >= '10:00:00' and t < '21:00:00' and extract(second from t) = 0
         and ((extract(minute from t))::integer % 5) = 0);

-- blocks are hourly: "20:00" means the 20:00-21:00 hour is blocked as well
alter table public.blocks drop constraint if exists blocks_check2;
alter table public.blocks add constraint blocks_check2
  check (t_from >= '10:00:00' and t_to <= '20:00:00');

-- existing upcoming whole-day blocks (10:00-18:00) must still cover the whole day
update public.blocks set t_to = '20:00:00'
 where t_from = '10:00:00' and t_to = '18:00:00'
   and d >= (now() at time zone 'Asia/Tbilisi')::date;

-- 2) create_booking: same function, new closing time ----------------------------------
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
  if v_s < 600 or v_s % 30 <> 0 or v_s + v_min > 1260 then raise exception 'bad_time'; end if;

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
$function$;;

-- 3) Bulk clean-up must not spam the owner with "cancelled" messages ------------------------
CREATE OR REPLACE FUNCTION public.notify_telegram()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
declare
  r public.bookings;
  v_token text;
  v_chat text;
  v_svc text;
  v_sum int;
  v_head text;
  v_old text := '';
begin
  if tg_op = 'DELETE' then r := old; else r := new; end if;
  -- bulk clean-up of old bookings must not message the owner
  if tg_op = 'DELETE' and coalesce(current_setting('app.skip_notify', true), '') = '1' then return null; end if;
  if r.token is null then return null; end if;

  select decrypted_secret into v_token from vault.decrypted_secrets where name = 'tg_bot_token';
  select decrypted_secret into v_chat from vault.decrypted_secrets where name = 'tg_chat_id';
  if v_token is null or v_chat is null then return null; end if;

  select string_agg(s.name, ', ' order by s.sort, s.created_at), coalesce(sum(s.price), 0)
    into v_svc, v_sum
    from public.services s where s.id = any(r.services);
  v_svc := coalesce(v_svc, array_to_string(r.services, ', '));

  v_head := case tg_op
    when 'INSERT' then '🆕 ახალი ჯავშანი'
    when 'UPDATE' then '🔁 ჯავშანი გადატანილია'
    else '❌ ჯავშანი გაუქმდა'
  end;

  if tg_op = 'UPDATE' then
    v_old := E'\nადრე: ' || to_char(old.d, 'DD.MM.YYYY') || ' ' || to_char(old.t, 'HH24:MI');
  end if;

  perform net.http_post(
    url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
    headers := '{"Content-Type":"application/json"}'::jsonb,
    body := jsonb_build_object(
      'chat_id', v_chat,
      'text', v_head || E'\n' ||
        r.name || E'\n' ||
        v_svc || ' (' || v_sum || ' ₾)' || E'\n' ||
        to_char(r.d, 'DD.MM.YYYY') || ' ' || to_char(r.t, 'HH24:MI') || '–' ||
        to_char(r.t + make_interval(mins => r.minutes), 'HH24:MI') ||
        v_old || E'\n' ||
        '+' || substr(r.phone,1,3) || ' ' || substr(r.phone,4,3) || ' ' ||
        substr(r.phone,7,2) || ' ' || substr(r.phone,9,2) || ' ' || substr(r.phone,11)
    )
  );
  return null;
exception when others then
  return null;
end;
$function$;

-- 4) Admin-only: delete bookings older than p_days (0 = everything before today) ------------
create or replace function public.purge_old_bookings(p_days integer)
returns integer language plpgsql security definer set search_path to 'public' as $$
declare v_n integer;
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if p_days is null or p_days < 0 then raise exception 'bad_days'; end if;
  perform set_config('app.skip_notify', '1', true);
  delete from public.bookings
   where d < (now() at time zone 'Asia/Tbilisi')::date - p_days;
  get diagnostics v_n = row_count;
  return v_n;
end $$;
revoke all on function public.purge_old_bookings(integer) from public, anon;
grant execute on function public.purge_old_bookings(integer) to authenticated;
grant execute on function public.create_booking(text, text, text[], date, time without time zone, text, text) to anon, authenticated;

notify pgrst, 'reload schema';
