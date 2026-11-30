-- =====================================================================
-- Listing check-ins ("Is your pet still missing?")
--  * 60 days after a missing/found listing went live (90 for adoption), the owner gets
--    an email in Greek and English with two buttons: "Still missing" and "My pet is home".
--  * "Still missing" keeps it live for another 60 (or 90) days. "Home" closes it.
--  * No answer within 14 days: the listing closes by itself (hidden, not deleted).
--    The owner can reopen it from their account, or with the "Still missing" button later.
--  * Owners with no email address are never closed automatically. Their listings show in
--    the "Over 60 days" tab of the moderation page instead.
-- Runs every day at 04:15 UTC (06:15 Cyprus time in winter, 07:15 in summer) with pg_cron.
-- Needs the Brevo key in Vault (see notify-moderators.sql). Without it no emails go out,
-- and so nothing is ever closed automatically.
-- Run once in Supabase → SQL Editor (after setup.sql). Safe to run again.
-- =====================================================================

create extension if not exists pg_net;
create extension if not exists pg_cron;

create table if not exists public.notify_settings (
  id           int primary key default 1 check (id = 1),
  enabled      boolean not null default true,
  sender_email text not null default 'noreply@findmypetcy.com',
  sender_name  text not null default 'Find My Pet Cyprus',
  site_url     text not null default 'https://www.findmypetcy.com'
);
insert into public.notify_settings (id) values (1) on conflict (id) do nothing;
alter table public.notify_settings enable row level security;

alter table public.listings add column if not exists closed_at     timestamptz;
alter table public.listings add column if not exists renewed_at    timestamptz;  -- last "still missing" / renew
alter table public.listings add column if not exists check_sent_at timestamptz;  -- when the check-in email went out
alter table public.listings add column if not exists closed_reason text;         -- null = owner, 'expired', 'home', 'moderator'

-- The secret in the email buttons. Kept in its own table because listings are publicly readable.
create table if not exists public.listing_check_tokens (
  listing_id bigint primary key references public.listings(id) on delete cascade,
  token      uuid not null unique,
  created_at timestamptz not null default now()
);
alter table public.listing_check_tokens enable row level security;   -- no policies: nobody reads it directly
revoke all on public.listing_check_tokens from anon, authenticated;

create or replace function public.html_escape(t text) returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;');
$$;

-- How long a listing stays up before we check in, and how long we wait for an answer.
create or replace function public.listing_check_days(p_status text) returns int language sql immutable as $$
  select case when p_status = 'adoption' then 90 else 60 end;
$$;
create or replace function public.listing_check_due(l public.listings) returns timestamptz language sql stable as $$
  select coalesce(l.renewed_at, l.reviewed_at, l.created_at) + make_interval(days => public.listing_check_days(l.status));
$$;

create or replace function public.listing_owner_email(p_id bigint) returns text
language sql stable security definer set search_path = public, auth as $$
  select coalesce(nullif(btrim(c.email), ''), case when not coalesce(u.is_anonymous, false) then nullif(u.email, '') end)
  from public.listings l
  left join public.listing_contacts c on c.listing_id = l.id
  left join auth.users u on u.id = l.owner_id
  where l.id = p_id;
$$;
revoke execute on function public.listing_owner_email(bigint) from public, anon, authenticated;

-- ---------- The daily job ---------------------------------------------
create or replace function public.listing_checkins_run()
returns jsonb language plpgsql security definer set search_path = public, extensions as $$
declare
  s record; api_key text; r record; tok uuid; email text; n_sent int := 0; n_closed int := 0;
  kind_en text; kind_el text; title text; days int; base text; html text; subj text;
begin
  -- 1. Close listings whose check-in email got no answer within 14 days.
  update public.listings set closed = true, closed_reason = 'expired', closed_at = now()
  where not closed and moderation_status = 'approved'
    and check_sent_at is not null and check_sent_at < now() - interval '14 days';
  get diagnostics n_closed = row_count;

  -- 2. Send check-in emails for listings that are due.
  select * into s from public.notify_settings where id = 1;
  if not found or not s.enabled then return jsonb_build_object('closed', n_closed, 'emailed', 0, 'note', 'emails switched off'); end if;
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  if api_key is null or api_key = '' then return jsonb_build_object('closed', n_closed, 'emailed', 0, 'note', 'no Brevo key'); end if;

  for r in
    select l.* from public.listings l
    where not l.closed and l.moderation_status = 'approved' and l.check_sent_at is null
      and public.listing_check_due(l) <= now()
    order by l.created_at
    limit 100                                   -- stays well inside Brevo's free daily limit
  loop
    email := public.listing_owner_email(r.id);
    continue when email is null or email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$';
    tok  := gen_random_uuid();
    days := public.listing_check_days(r.status);
    kind_en := lower(coalesce(nullif(r.exotic_type, ''), case r.species when 'Other' then 'pet' else r.species end));
    kind_el := case r.species when 'Dog' then 'σκύλος' when 'Cat' then 'γάτα' else 'κατοικίδιο' end;
    title := public.html_escape(coalesce(nullif(r.name, ''), coalesce(nullif(r.color, ''), array_to_string(r.colours, ' & ')) || ' ' || kind_en));
    base  := s.site_url;

    subj := case r.status
      when 'missing'  then 'Είναι ακόμα χαμένο; / Is ' || coalesce(nullif(r.name, ''), 'your ' || kind_en) || ' still missing?'
      when 'found'    then 'Ψάχνετε ακόμα τον ιδιοκτήτη; / Still looking for the owner?'
      else                 'Ψάχνει ακόμα σπίτι; / Still looking for a home?' end;
    subj := left(regexp_replace(subj, '[\r\n]+', ' ', 'g'), 120);

    html := '<div style="font-family:Arial,sans-serif;max-width:540px;color:#201e1d;font-size:15px;line-height:1.5">'
      || case when r.photos[1] is not null then '<img src="' || replace(r.photos[1], '"', '') || '" alt="" style="width:100%;max-width:540px;border-radius:14px;margin-bottom:14px">' else '' end
      -- Greek
      || '<p style="margin:0 0 4px;font-size:18px"><b>' || title || '</b> · ' || public.html_escape(r.area) || '</p>'
      || '<p style="margin:0 0 14px">' || case r.status
           when 'missing' then 'Η αγγελία σας είναι στο Find My Pet Cyprus εδώ και ' || days || ' μέρες. Είναι ακόμα χαμένο;'
           when 'found'   then 'Η αγγελία σας είναι στο Find My Pet Cyprus εδώ και ' || days || ' μέρες. Ψάχνετε ακόμα τον ιδιοκτήτη;'
           else                'Η αγγελία σας είναι στο Find My Pet Cyprus εδώ και ' || days || ' μέρες. Ψάχνει ακόμα σπίτι;' end
      || ' Αν δεν απαντήσετε μέσα σε 14 μέρες, η αγγελία θα κλείσει αυτόματα. Μπορείτε να την ανοίξετε ξανά όποτε θέλετε.</p>'
      || '<p style="margin:0 0 22px">'
      || '<a href="' || base || '/el/renew.html?t=' || tok || '&a=renew" style="display:inline-block;background:#c67139;color:#fff;padding:11px 20px;border-radius:999px;text-decoration:none;font-weight:bold;margin:0 8px 8px 0">'
      || case r.status when 'missing' then 'Ακόμα χαμένο' when 'found' then 'Ακόμα ψάχνω' else 'Ακόμα διαθέσιμο' end || '</a>'
      || '<a href="' || base || '/el/renew.html?t=' || tok || '&a=home" style="display:inline-block;background:#fff;color:#201e1d;border:1.5px solid #d8d2cc;padding:10px 20px;border-radius:999px;text-decoration:none;font-weight:bold;margin:0 8px 8px 0">'
      || case r.status when 'missing' then 'Βρέθηκε, είναι σπίτι' when 'found' then 'Βρέθηκε ο ιδιοκτήτης' else 'Υιοθετήθηκε' end || '</a></p>'
      -- English
      || '<hr style="border:none;border-top:1px solid #ece7e2;margin:0 0 18px">'
      || '<p style="margin:0 0 14px">' || case r.status
           when 'missing' then 'Your listing has been on Find My Pet Cyprus for ' || days || ' days. Is your pet still missing?'
           when 'found'   then 'Your listing has been on Find My Pet Cyprus for ' || days || ' days. Are you still looking for the owner?'
           else                'Your listing has been on Find My Pet Cyprus for ' || days || ' days. Is this pet still looking for a home?' end
      || ' If we don''t hear from you within 14 days, the listing will close by itself. You can reopen it at any time.</p>'
      || '<p style="margin:0 0 22px">'
      || '<a href="' || base || '/renew.html?t=' || tok || '&a=renew" style="display:inline-block;background:#c67139;color:#fff;padding:11px 20px;border-radius:999px;text-decoration:none;font-weight:bold;margin:0 8px 8px 0">'
      || case r.status when 'missing' then 'Still missing' when 'found' then 'Still looking' else 'Still available' end || '</a>'
      || '<a href="' || base || '/renew.html?t=' || tok || '&a=home" style="display:inline-block;background:#fff;color:#201e1d;border:1.5px solid #d8d2cc;padding:10px 20px;border-radius:999px;text-decoration:none;font-weight:bold;margin:0 8px 8px 0">'
      || case r.status when 'missing' then 'Found, they''re home' when 'found' then 'Owner found' else 'Adopted' end || '</a></p>'
      || '<p style="font-size:12px;color:#777;margin:0">Find My Pet Cyprus · ' || base || '<br>Λαμβάνετε αυτό το email επειδή δημοσιεύσατε αυτή την αγγελία. / You get this email because you posted this listing.</p></div>';

    perform net.http_post(
      url     := 'https://api.brevo.com/v3/smtp/email',
      headers := jsonb_build_object('api-key', api_key, 'Content-Type', 'application/json', 'accept', 'application/json'),
      body    := jsonb_build_object(
                   'sender', jsonb_build_object('name', s.sender_name, 'email', s.sender_email),
                   'to', jsonb_build_array(jsonb_build_object('email', email)),
                   'subject', subj,
                   'htmlContent', html));
    update public.listings set check_sent_at = now() where id = r.id;
    insert into public.listing_check_tokens (listing_id, token) values (r.id, tok)
      on conflict (listing_id) do update set token = excluded.token, created_at = now();
    n_sent := n_sent + 1;
  end loop;

  return jsonb_build_object('closed', n_closed, 'emailed', n_sent);
end $$;
revoke execute on function public.listing_checkins_run() from public, anon, authenticated;

-- ---------- The email buttons (no sign-in needed, the token is the key) ----------
create or replace function public.listing_check_info(p_token uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('id', l.id, 'status', l.status, 'species', l.species, 'exotic_type', l.exotic_type, 'name', l.name,
           'color', l.color, 'colours', l.colours, 'district', l.district, 'area', l.area, 'photo', l.photos[1],
           'closed', l.closed, 'closed_reason', l.closed_reason, 'days', public.listing_check_days(l.status))
  from public.listing_check_tokens k join public.listings l on l.id = k.listing_id
  where p_token is not null and k.token = p_token and l.moderation_status = 'approved';
$$;

create or replace function public.listing_check_answer(p_token uuid, p_answer text)
returns text language plpgsql security definer set search_path = public as $$
declare l public.listings;
begin
  if p_answer not in ('renew', 'home') then raise exception 'Invalid answer.'; end if;
  select l2.* into l from public.listing_check_tokens k join public.listings l2 on l2.id = k.listing_id
  where p_token is not null and k.token = p_token and l2.moderation_status = 'approved' for update of l2;
  if not found then return 'invalid'; end if;
  if p_answer = 'renew' then
    if l.closed and coalesce(l.closed_reason, 'owner') <> 'expired' then return 'closed'; end if;  -- closed on purpose: reopen from the account
    update public.listings set closed = false, closed_reason = null, closed_at = null,
      renewed_at = now(), check_sent_at = null where id = l.id;
    delete from public.listing_check_tokens where listing_id = l.id;
    return 'renewed';
  end if;
  update public.listings set closed = true, closed_reason = 'home', closed_at = coalesce(closed_at, now()) where id = l.id;
  delete from public.listing_check_tokens where listing_id = l.id;
  return 'home';
end $$;
revoke execute on function public.listing_check_info(uuid), public.listing_check_answer(uuid, text) from public;
grant execute on function public.listing_check_info(uuid), public.listing_check_answer(uuid, text) to anon, authenticated;

-- ---------- Owner: renew or reopen from "Your account" ----------
create or replace function public.renew_listing(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.listings set renewed_at = now(), check_sent_at = null
  where id = p_id and owner_id = auth.uid() and not closed and moderation_status = 'approved';
  if not found then raise exception 'Listing not found.'; end if;
  delete from public.listing_check_tokens where listing_id = p_id;
end $$;

create or replace function public.reopen_listing(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.listings set closed = false, closed_reason = null, closed_at = null,
    renewed_at = now(), check_sent_at = null
  where id = p_id and owner_id = auth.uid() and closed and moderation_status = 'approved';
  if not found then raise exception 'Listing not found.'; end if;
  delete from public.listing_check_tokens where listing_id = p_id;
end $$;

-- Owner closing a listing clears any open check-in (replaces the version in setup.sql).
create or replace function public.close_listing(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
begin
  update public.listings set closed = true, closed_reason = null, closed_at = coalesce(closed_at, now())
  where id = p_id and owner_id = auth.uid();
  if not found then raise exception 'Listing not found.'; end if;
  delete from public.listing_check_tokens where listing_id = p_id;
end $$;

revoke execute on function public.renew_listing(bigint), public.reopen_listing(bigint), public.close_listing(bigint) from public, anon;
grant execute on function public.renew_listing(bigint), public.reopen_listing(bigint), public.close_listing(bigint) to authenticated;

-- ---------- Moderators: old listings whose owner can't be emailed ----------
create or replace function public.moderation_stale()
returns setof jsonb language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not is_moderator() then raise exception 'Moderators only.'; end if;
  return query
    select to_jsonb(l)
      || jsonb_build_object('contact_name', c.name, 'contact_phone', c.phone, 'contact_email', c.email,
           'owner_created_at', u.created_at, 'owner_is_anonymous', coalesce(u.is_anonymous, false),
           'owner_recent_count', 0, 'check_due', public.listing_check_due(l))
    from public.listings l
    left join public.listing_contacts c on c.listing_id = l.id
    left join auth.users u on u.id = l.owner_id
    where not l.closed and l.moderation_status = 'approved' and l.check_sent_at is null
      and public.listing_check_due(l) <= now()
      and public.listing_owner_email(l.id) is null
    order by l.created_at;
end $$;

create or replace function public.moderate_stale(p_id bigint, p_action text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not is_moderator() then raise exception 'Moderators only.'; end if;
  if p_action = 'keep' then
    update public.listings set renewed_at = now() where id = p_id and not closed;
  elsif p_action = 'close' then
    update public.listings set closed = true, closed_reason = 'moderator', closed_at = now() where id = p_id and not closed;
  else raise exception 'Invalid action.'; end if;
  if not found then raise exception 'Listing not found.'; end if;
  insert into public.moderation_log (listing_id, moderator_id, from_status, to_status, note)
  values (p_id, auth.uid(), 'approved', 'approved', case p_action when 'keep' then 'Kept after 60 days (no email)' else 'Closed after 60 days (no email)' end);
end $$;
revoke execute on function public.moderation_stale(), public.moderate_stale(bigint, text) from public, anon;
grant execute on function public.moderation_stale(), public.moderate_stale(bigint, text) to authenticated;

-- ---------- Schedule: every day ----------
do $$
begin
  perform cron.unschedule('listing-checkins') where exists (select 1 from cron.job where jobname = 'listing-checkins');
  perform cron.schedule('listing-checkins', '15 4 * * *', 'select public.listing_checkins_run()');
end $$;

-- Check: how many live listings are due for a check-in, and when the next ones are.
select count(*) filter (where public.listing_check_due(l) <= now())                    as due_now,
       count(*) filter (where public.listing_check_due(l) <= now()
                        and public.listing_owner_email(l.id) is null)                as due_without_email,
       min(public.listing_check_due(l)) filter (where public.listing_check_due(l) > now()) as next_due
from public.listings l
where not l.closed and l.moderation_status = 'approved';
