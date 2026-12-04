-- Matokipedo 1.1.0 : add Eswatini (site code sz) and Lesotho (site code ls). Seven countries become nine.
-- Run once in Supabase -> SQL editor, project zwispqosdb (etdxreehedewcctkdvuo). Safe to repeat.
-- Naming trap: the repos are esispqos* (Eswatini) and leispqos* (Lesotho), but the data uses the ISO codes sz and ls.
--
-- What it does (additive only; nothing is deleted, no existing row changes):
--   1. Every CHECK constraint and public INSERT policy that lists the seven site codes now also allows sz and ls.
--   2. Contact helpers (add_contact_email, upsert_contact_phone, site_calling_code, qos_rpt_country) learn sz and ls.
--   3. admin_grant() lets a country admin be scoped to sz or ls.
--   4. city_regions gets the main towns of Eswatini (4 regions) and Lesotho (10 districts).

begin;

-- 1. widen every hardcoded site list (constraints + policies), found by content so none is missed
do $$
declare r record; v_new text;
begin
  for r in
    select c.conrelid::regclass as tbl, c.conname, pg_get_constraintdef(c.oid) as def
    from pg_constraint c
    where c.connamespace = 'public'::regnamespace and c.contype = 'c'
      and pg_get_constraintdef(c.oid) like '%''na''::text]%'
      and pg_get_constraintdef(c.oid) not like '%''ls''::text%'
  loop
    v_new := replace(r.def, '''na''::text]', '''na''::text, ''sz''::text, ''ls''::text]');
    execute format('alter table %s drop constraint %I', r.tbl, r.conname);
    execute format('alter table %s add constraint %I %s', r.tbl, r.conname, v_new);
  end loop;

  for r in
    select tablename, policyname, qual, with_check
    from pg_policies
    where schemaname = 'public'
      and (coalesce(qual, '') || coalesce(with_check, '')) like '%''na''::text]%'
      and (coalesce(qual, '') || coalesce(with_check, '')) not like '%''ls''::text%'
  loop
    if r.with_check is not null then
      execute format('alter policy %I on public.%I with check (%s)', r.policyname, r.tablename,
        replace(r.with_check, '''na''::text]', '''na''::text, ''sz''::text, ''ls''::text]'));
    end if;
    if r.qual is not null and r.qual like '%''na''::text]%' then
      execute format('alter policy %I on public.%I using (%s)', r.policyname, r.tablename,
        replace(r.qual, '''na''::text]', '''na''::text, ''sz''::text, ''ls''::text]'));
    end if;
  end loop;
end $$;

-- 2. contact helpers
create or replace function public.site_calling_code(p_site text)
returns text language sql immutable set search_path to 'public'
as $function$
  select case p_site when 'zw' then '263' when 'bw' then '267' when 'za' then '27' when 'zm' then '260'
    when 'mz' then '258' when 'mw' then '265' when 'na' then '264' when 'sz' then '268' when 'ls' then '266' end
$function$;

create or replace function public.qos_rpt_country(p_site text)
returns text language sql immutable set search_path to 'public'
as $function$
  select case p_site when 'zw' then 'Zimbabwe' when 'bw' then 'Botswana' when 'za' then 'South Africa'
    when 'zm' then 'Zambia' when 'mz' then 'Mozambique' when 'mw' then 'Malawi' when 'na' then 'Namibia'
    when 'sz' then 'Eswatini' when 'ls' then 'Lesotho'
    else coalesce(p_site,'?') end
$function$;

create or replace function public.add_contact_email(p_email text, p_site text)
returns void language plpgsql security definer set search_path to 'public'
as $function$
declare e text := lower(btrim(coalesce(p_email, '')));
begin
  if char_length(e) > 254 or e !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]{2,}$' then raise exception 'invalid_email' using errcode = '22023'; end if;
  if p_site is null or not (p_site = any (array['zw','bw','za','zm','mz','mw','na','sz','ls'])) then raise exception 'invalid_site' using errcode = '22023'; end if;
  insert into public.customer_emails (email, site, country) values (e, p_site, public.site_calling_code(p_site))
  on conflict (email) do update set last_seen = now(), site = excluded.site;
end $function$;

create or replace function public.upsert_contact_phone(p_phone text, p_site text, p_isp text default null::text)
returns void language plpgsql security definer set search_path to 'public'
as $function$
begin
  if p_phone is null or p_phone !~ '^\+[1-9][0-9]{7,14}$' then raise exception 'invalid_phone' using errcode = '22023'; end if;
  if p_site is null or not (p_site = any (array['zw','bw','za','zm','mz','mw','na','sz','ls'])) then raise exception 'invalid_site' using errcode = '22023'; end if;
  insert into public.customers (phone_number, site, country, detected_isp, first_seen, last_seen)
  values (p_phone, p_site, public.site_calling_code(p_site), left(p_isp, 120), now(), now())
  on conflict (phone_number) do update set last_seen = now(), site = excluded.site, detected_isp = coalesce(excluded.detected_isp, public.customers.detected_isp);
end $function$;

-- 3. Team card: country admins may be scoped to sz / ls
create or replace function public.admin_grant(p_email text, p_role text default 'viewer', p_scope text[] default '{}')
returns text
language plpgsql security definer set search_path = ''
as $$
declare
  v_uid uuid;
  v_email text := lower(trim(coalesce(p_email, '')));
  v_scope text[];
  v_actor text;
begin
  if not public.is_global_admin() then
    raise exception 'Only a global admin with break-glass ON can change the team.';
  end if;
  if p_role not in ('viewer', 'country_admin', 'global_admin') then
    raise exception 'Role must be viewer, country_admin or global_admin.';
  end if;
  select coalesce(array_agg(distinct s order by s), '{}') into v_scope
  from unnest(coalesce(p_scope, '{}')) s
  where s in ('zw', 'bw', 'za', 'zm', 'mz', 'mw', 'na', 'sz', 'ls');
  if p_role = 'country_admin' and cardinality(v_scope) = 0 then
    raise exception 'A country admin needs at least one country.';
  end if;
  select id into v_uid from auth.users where lower(email) = v_email limit 1;
  if v_uid is null then
    raise exception 'No account with that email yet. Ask them to press Create account on the sign-in page first.';
  end if;
  if v_uid = auth.uid() then
    raise exception 'You cannot change your own role here.';
  end if;

  insert into public.admins (user_id, email, role, scope, break_glass_eligible, break_glass_active, granted_by, created_at, updated_at)
  values (v_uid, v_email, p_role, case when p_role = 'country_admin' then v_scope else '{}' end, false, false, auth.uid(), now(), now())
  on conflict (user_id) do update
    set email = excluded.email, role = excluded.role, scope = excluded.scope,
        break_glass_active = false, granted_by = auth.uid(), updated_at = now();

  select email into v_actor from public.admins where user_id = auth.uid();
  insert into public.admin_audit_log (actor_user_id, actor_email, action, target_user_id, detail)
  values (auth.uid(), v_actor, 'admin_grant', v_uid, jsonb_build_object('email', v_email, 'role', p_role, 'scope', v_scope));
  return v_email;
end;
$$;
revoke all on function public.admin_grant(text, text, text[]) from public, anon;
grant execute on function public.admin_grant(text, text, text[]) to authenticated;

-- 4. towns -> region/district
insert into public.city_regions (site, city, province, level_label) values
  ('sz','Mbabane','Hhohho','Region'), ('sz','Ezulwini','Hhohho','Region'), ('sz','Lobamba','Hhohho','Region'),
  ('sz','Piggs Peak','Hhohho','Region'), ('sz','Manzini','Manzini','Region'), ('sz','Matsapha','Manzini','Region'),
  ('sz','Mankayane','Manzini','Region'), ('sz','Siteki','Lubombo','Region'), ('sz','Big Bend','Lubombo','Region'),
  ('sz','Simunye','Lubombo','Region'), ('sz','Nhlangano','Shiselweni','Region'), ('sz','Hlathikulu','Shiselweni','Region'),
  ('ls','Maseru','Maseru','District'), ('ls','Roma','Maseru','District'), ('ls','Morija','Maseru','District'),
  ('ls','Teyateyaneng','Berea','District'), ('ls','Hlotse','Leribe','District'), ('ls','Maputsoe','Leribe','District'),
  ('ls','Butha-Buthe','Butha-Buthe','District'), ('ls','Mafeteng','Mafeteng','District'),
  ('ls','Mohale''s Hoek','Mohale''s Hoek','District'), ('ls','Quthing','Quthing','District'),
  ('ls','Qacha''s Nek','Qacha''s Nek','District'), ('ls','Mokhotlong','Mokhotlong','District'),
  ('ls','Thaba-Tseka','Thaba-Tseka','District')
on conflict (site, city) do nothing;

commit;
