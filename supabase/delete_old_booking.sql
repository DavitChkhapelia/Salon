-- Admin-only: delete ONE past booking (used by the "წაშლა" button in the admin past-bookings list).
-- Run once in Supabase -> SQL Editor. Requires hours_and_cleanup.sql to have been run before.
create or replace function public.delete_old_booking(p_id uuid)
returns boolean language plpgsql security definer set search_path to 'public' as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  perform set_config('app.skip_notify', '1', true);   -- no "cancelled" message to the owner
  delete from public.bookings
   where id = p_id
     and (d + t) <= (now() at time zone 'Asia/Tbilisi');   -- only bookings that already happened
  return found;
end $$;
revoke all on function public.delete_old_booking(uuid) from public, anon;
grant execute on function public.delete_old_booking(uuid) to authenticated;

-- Optional: the bulk function from the previous step is no longer used by the site
-- drop function if exists public.purge_old_bookings(integer);

notify pgrst, 'reload schema';
