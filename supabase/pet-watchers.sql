-- =====================================================================
-- Pet watchers: people who get an email when a pet goes missing near their home.
--
-- SAFE FOR THE LIVE SITE: this script only ADDS new tables and functions.
-- It never changes, moves or deletes listings. The one link to listings is a
-- trigger that READS a listing when a moderator approves it and queues emails;
-- if anything in it fails, the approval still goes through.
--
--  * A watcher sets their home (rounded to about 100 m), picks 1, 2 or 5 km,
--    chooses whether to hear about found pets too, and gives an email address.
--  * The email is confirmed with a link before any alert is sent.
--  * Home locations can be read only by their owner. Not by other members,
--    not by moderators, not through any page or function of the site.
--  * When a missing (or found) listing is approved, every confirmed watcher
--    within their distance is queued for one email. A job sends the queue every
--    5 minutes, staying under watch_daily_limit emails a day (Brevo free plan:
--    300 a day for everything). Emails over the limit go out the next day;
--    alerts older than 3 days are dropped.
--  * Every email has a one-tap unsubscribe link, which deletes the watcher's data.
--
-- Needs the Brevo key in Vault (see notify-moderators.sql). Without it nothing is
-- sent and nothing else changes.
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
-- Most pet-watcher emails sent per day (UTC). Raise it after upgrading Brevo:
--   update public.notify_settings set watch_daily_limit = 2000;
alter table public.notify_settings add column if not exists watch_daily_limit int not null default 150;

create or replace function public.html_escape(t text) returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;');
$$;

-- ---------- The watchers ----------------------------------------------
create table if not exists public.pet_watchers (
  user_id        uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  email          text not null check (char_length(email) <= 200 and email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  lat            double precision not null check (lat between 34.4 and 35.8),
  lng            double precision not null check (lng between 32.2 and 34.7),
  radius_km      int not null default 1 check (radius_km in (1, 2, 5)),
  found_alerts   boolean not null default false,
  lang           text not null default 'en' check (lang in ('en', 'el')),
  paused         boolean not null default false,
  confirmed_at   timestamptz,
  confirm_token  uuid,
  confirm_sent_at timestamptz,
  unsub_token    uuid not null default gen_random_uuid(),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);
create index if not exists pet_watchers_latlng_idx on public.pet_watchers (lat, lng);
create unique index if not exists pet_watchers_confirm_idx on public.pet_watchers (confirm_token) where confirm_token is not null;
create unique index if not exists pet_watchers_unsub_idx on public.pet_watchers (unsub_token);
alter table public.pet_watchers enable row level security;

-- Only the owner can read their own row, and never the email-link secrets.
revoke all on public.pet_watchers from anon, authenticated;
grant select (user_id, email, lat, lng, radius_km, found_alerts, lang, paused, confirmed_at, created_at, updated_at)
  on public.pet_watchers to authenticated;
drop policy if exists "pet watchers: owner reads own" on public.pet_watchers;
create policy "pet watchers: owner reads own" on public.pet_watchers for select to authenticated using (user_id = auth.uid());
-- (no insert/update/delete policies: changes go through the functions below)

-- ---------- The email queue -------------------------------------------
create table if not exists public.pet_watch_queue (
  listing_id bigint not null references public.listings(id) on delete cascade,
  user_id    uuid   not null references auth.users(id) on delete cascade,
  distance_m int    not null,
  created_at timestamptz not null default now(),
  sent_at    timestamptz,
  primary key (listing_id, user_id)
);
create index if not exists pet_watch_queue_unsent_idx on public.pet_watch_queue (created_at) where sent_at is null;
alter table public.pet_watch_queue enable row level security;   -- no policies: nobody reads it through the site
revoke all on public.pet_watch_queue from anon, authenticated;

create or replace function public.km_between(a_lat double precision, a_lng double precision, b_lat double precision, b_lng double precision)
returns double precision language sql immutable as $$
  select 2 * 6371 * asin(sqrt(power(sin(radians(b_lat - a_lat) / 2), 2)
       + cos(radians(a_lat)) * cos(radians(b_lat)) * power(sin(radians(b_lng - a_lng) / 2), 2)));
$$;

-- ---------- Emails ----------------------------------------------------
create or replace function public.pet_watch_send_email(p_to text, p_subject text, p_html text)
returns boolean language plpgsql security definer set search_path = public, extensions as $$
declare s record; api_key text;
begin
  select * into s from public.notify_settings where id = 1;
  if not found or not s.enabled then return false; end if;
  select decrypted_secret into api_key from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  if api_key is null or api_key = '' then return false; end if;
  perform net.http_post(
    url     := 'https://api.brevo.com/v3/smtp/email',
    headers := jsonb_build_object('api-key', api_key, 'Content-Type', 'application/json', 'accept', 'application/json'),
    body    := jsonb_build_object('sender', jsonb_build_object('name', s.sender_name, 'email', s.sender_email),
                 'to', jsonb_build_array(jsonb_build_object('email', p_to)),
                 'subject', left(regexp_replace(p_subject, '[\r\n]+', ' ', 'g'), 150), 'htmlContent', p_html));
  return true;
end $$;
revoke execute on function public.pet_watch_send_email(text, text, text) from public, anon, authenticated;

create or replace function public.pet_watch_page(p_lang text) returns text language sql stable as $$
  select (select site_url from public.notify_settings where id = 1) || case when p_lang = 'el' then '/el' else '' end || '/pet-watchers.html';
$$;

create or replace function public.pet_watch_btn(p_href text, p_label text, p_primary boolean) returns text language sql immutable as $$
  select '<a href="' || p_href || '" style="display:inline-block;' ||
    case when p_primary then 'background:#c67139;color:#fff;' else 'background:#fff;color:#201e1d;border:1.5px solid #d8d2cc;' end ||
    'padding:11px 20px;border-radius:999px;text-decoration:none;font-weight:bold;margin:0 8px 8px 0">' || p_label || '</a>';
$$;

create or replace function public.pet_watch_send_confirm(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
declare w public.pet_watchers; link text; el boolean;
begin
  select * into w from public.pet_watchers where user_id = p_user;
  if not found or w.confirm_token is null then return; end if;
  el := w.lang = 'el';
  link := public.pet_watch_page(w.lang) || '?confirm=' || w.confirm_token;
  perform public.pet_watch_send_email(w.email,
    case when el then 'Επιβεβαιώστε ότι θέλετε να γίνετε φύλακας κατοικιδίων' else 'Confirm you want to be a pet watcher' end,
    '<div style="font-family:Arial,sans-serif;max-width:540px;color:#201e1d;font-size:15px;line-height:1.5">'
    || '<p style="font-size:20px;margin:0 0 10px"><b>' || case when el then 'Ένα βήμα ακόμα' else 'One more step' end || '</b></p>'
    || '<p style="margin:0 0 18px">' || case when el
         then 'Πατήστε το κουμπί για να αρχίσετε να λαμβάνετε email όταν χάνεται ένα κατοικίδιο μέσα σε ' || w.radius_km || ' χλμ. από το σπίτι σας.'
         else 'Tap the button to start getting an email when a pet goes missing within ' || w.radius_km || ' km of your home.' end || '</p>'
    || public.pet_watch_btn(link, case when el then 'Ναι, θέλω να βοηθήσω' else 'Yes, count me in' end, true)
    || '<p style="font-size:12px;color:#777;margin:18px 0 0">' || case when el
         then 'Αν δεν το ζητήσατε εσείς, αγνοήστε αυτό το email. Δεν θα λάβετε τίποτα άλλο.'
         else 'If this wasn''t you, ignore this email. You won''t hear from us again.' end || '</p></div>');
  update public.pet_watchers set confirm_sent_at = now() where user_id = p_user;
end $$;
revoke execute on function public.pet_watch_send_confirm(uuid) from public, anon, authenticated;

-- ---------- What the website calls ------------------------------------
-- Join, or change settings. Returns 'active', 'check_email' or 'wait' (a confirmation was sent a minute ago).
create or replace function public.pet_watch_save(p_lat double precision, p_lng double precision, p_radius int,
  p_found boolean, p_email text, p_lang text)
returns text language plpgsql security definer set search_path = public, auth as $$
declare uid uuid := auth.uid(); old public.pet_watchers; em text := lower(btrim(p_email)); acct_ok boolean;
begin
  if uid is null then raise exception 'Please sign in first.'; end if;
  if p_radius not in (1, 2, 5) then raise exception 'Choose 1, 2 or 5 km.'; end if;
  if em !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or char_length(em) > 200 then raise exception 'Please enter a valid email address.'; end if;
  if p_lat is null or p_lng is null or p_lat not between 34.4 and 35.8 or p_lng not between 32.2 and 34.7 then
    raise exception 'Please put your home pin in Cyprus.';
  end if;
  -- The account's own confirmed email needs no extra check.
  select exists (select 1 from auth.users where id = uid and lower(email) = em and email_confirmed_at is not null
                 and not coalesce(is_anonymous, false)) into acct_ok;
  select * into old from public.pet_watchers where user_id = uid;
  if not found then
    insert into public.pet_watchers (user_id, email, lat, lng, radius_km, found_alerts, lang, confirmed_at, confirm_token)
    values (uid, em, round(p_lat::numeric, 3), round(p_lng::numeric, 3), p_radius, coalesce(p_found, false),
            case when p_lang = 'el' then 'el' else 'en' end,
            case when acct_ok then now() end, case when acct_ok then null else gen_random_uuid() end);
  else
    update public.pet_watchers set lat = round(p_lat::numeric, 3), lng = round(p_lng::numeric, 3), radius_km = p_radius,
      found_alerts = coalesce(p_found, false), lang = case when p_lang = 'el' then 'el' else 'en' end, paused = false, updated_at = now(),
      email = em,
      confirmed_at = case when em = old.email and old.confirmed_at is not null then old.confirmed_at when acct_ok then now() else null end,
      confirm_token = case when (em = old.email and old.confirmed_at is not null) or acct_ok then null else coalesce(old.confirm_token, gen_random_uuid()) end
    where user_id = uid;
  end if;
  select * into old from public.pet_watchers where user_id = uid;
  if old.confirmed_at is not null then
    delete from public.pet_watchers where lower(email) = em and user_id <> uid;   -- same person, older device
    return 'active';
  end if;
  if old.confirm_sent_at is not null and old.confirm_sent_at > now() - interval '1 minute' then return 'wait'; end if;
  perform public.pet_watch_send_confirm(uid);
  return 'check_email';
end $$;

create or replace function public.pet_watch_pause(p_paused boolean) returns void
language sql security definer set search_path = public as $$
  update public.pet_watchers set paused = coalesce(p_paused, false), updated_at = now() where user_id = auth.uid();
$$;
create or replace function public.pet_watch_leave() returns void
language sql security definer set search_path = public as $$
  delete from public.pet_watchers where user_id = auth.uid();
$$;
create or replace function public.pet_watch_resend() returns text
language plpgsql security definer set search_path = public as $$
declare w public.pet_watchers;
begin
  select * into w from public.pet_watchers where user_id = auth.uid();
  if not found or w.confirmed_at is not null then return 'none'; end if;
  if w.confirm_sent_at > now() - interval '1 minute' then return 'wait'; end if;
  perform public.pet_watch_send_confirm(auth.uid());
  return 'sent';
end $$;
revoke execute on function public.pet_watch_save(double precision, double precision, int, boolean, text, text),
  public.pet_watch_pause(boolean), public.pet_watch_leave(), public.pet_watch_resend() from public, anon;
grant execute on function public.pet_watch_save(double precision, double precision, int, boolean, text, text),
  public.pet_watch_pause(boolean), public.pet_watch_leave(), public.pet_watch_resend() to authenticated;

-- Email links (no sign-in needed; the secret in the link is the key)
create or replace function public.pet_watch_confirm(p_token uuid) returns text
language plpgsql security definer set search_path = public as $$
declare w public.pet_watchers;
begin
  select * into w from public.pet_watchers where p_token is not null and confirm_token = p_token;
  if not found then return 'invalid'; end if;
  update public.pet_watchers set confirmed_at = now(), confirm_token = null, updated_at = now() where user_id = w.user_id;
  delete from public.pet_watchers where lower(email) = lower(w.email) and user_id <> w.user_id;   -- replaces an older sign-up
  return 'confirmed';
end $$;
create or replace function public.pet_watch_unsubscribe(p_token uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  delete from public.pet_watchers where p_token is not null and unsub_token = p_token;
  if not found then return 'invalid'; end if;
  return 'removed';
end $$;
revoke execute on function public.pet_watch_confirm(uuid), public.pet_watch_unsubscribe(uuid) from public;
grant execute on function public.pet_watch_confirm(uuid), public.pet_watch_unsubscribe(uuid) to anon, authenticated;

-- ---------- When a moderator approves a listing ------------------------
create or replace function public.pet_watch_queue_listing() returns trigger
language plpgsql security definer set search_path = public as $$
declare dlat double precision := 5.0 / 111; dlng double precision := 5.0 / 91;
begin
  if new.moderation_status = 'approved' and not new.closed and new.status in ('missing', 'found')
     and (tg_op = 'INSERT' or old.moderation_status is distinct from 'approved')
     and coalesce(new.event_date, current_date) >= current_date - 60 then
    insert into public.pet_watch_queue (listing_id, user_id, distance_m)
    select new.id, w.user_id, round(public.km_between(w.lat, w.lng, new.lat, new.lng) * 1000)::int
    from public.pet_watchers w
    where w.confirmed_at is not null and not w.paused
      and w.user_id <> new.owner_id
      and (new.status = 'missing' or w.found_alerts)
      and w.lat between new.lat - dlat and new.lat + dlat and w.lng between new.lng - dlng and new.lng + dlng
      and public.km_between(w.lat, w.lng, new.lat, new.lng) <= w.radius_km
    on conflict do nothing;
  end if;
  return new;
exception when others then
  return new;   -- never block or undo an approval
end $$;
revoke execute on function public.pet_watch_queue_listing() from public, anon, authenticated;
drop trigger if exists pet_watch_queue_listing on public.listings;
create trigger pet_watch_queue_listing after insert or update of moderation_status on public.listings
  for each row execute function public.pet_watch_queue_listing();

-- ---------- The sender (every 5 minutes) -------------------------------
create or replace function public.pet_watch_send_queue() returns jsonb
language plpgsql security definer set search_path = public as $$
declare s record; budget int; n int := 0; q record; el boolean; kind text; nm text; title text; dist text;
  link text; page text; html text; subj text; ok boolean;
begin
  -- drop what no longer needs sending
  delete from public.pet_watch_queue q0 where q0.sent_at is null and (q0.created_at < now() - interval '3 days'
    or not exists (select 1 from public.listings l where l.id = q0.listing_id and l.moderation_status = 'approved' and not l.closed)
    or not exists (select 1 from public.pet_watchers w where w.user_id = q0.user_id and w.confirmed_at is not null and not w.paused));
  delete from public.pet_watch_queue where sent_at < now() - interval '30 days';

  select * into s from public.notify_settings where id = 1;
  if not found or not s.enabled then return jsonb_build_object('sent', 0, 'note', 'emails switched off'); end if;
  budget := s.watch_daily_limit - (select count(*) from public.pet_watch_queue where sent_at >= date_trunc('day', now()));
  if budget <= 0 then return jsonb_build_object('sent', 0, 'note', 'daily limit reached'); end if;

  for q in
    select q1.listing_id, q1.user_id, q1.distance_m, w.email, w.lang, w.unsub_token,
           l.status, l.species, l.exotic_type, l.name, l.color, l.colours, l.area, l.district, l.photos, l.description, l.event_date
    from public.pet_watch_queue q1
    join public.pet_watchers w on w.user_id = q1.user_id
    join public.listings l on l.id = q1.listing_id
    where q1.sent_at is null
    order by q1.created_at, q1.distance_m
    limit least(budget, 200)
  loop
    el := q.lang = 'el';
    kind := case when el then case q.species when 'Dog' then 'σκύλος' when 'Cat' then 'γάτα' else coalesce(nullif(q.exotic_type, ''), 'κατοικίδιο') end
                 else lower(case q.species when 'Other' then coalesce(nullif(q.exotic_type, ''), 'pet') else q.species end) end;
    nm := nullif(btrim(q.name), '');
    title := public.html_escape(coalesce(nm, initcap(coalesce(nullif(q.color, ''), array_to_string(q.colours, ' & '), '')) || ' ' || kind));
    dist := case when q.distance_m < 1000 then (greatest(100, round(q.distance_m / 100.0) * 100))::int || ' m'
                 else to_char(round(q.distance_m / 1000.0, 1), 'FM990.0') || case when el then ' χλμ.' else ' km' end end;
    page := public.pet_watch_page(q.lang);
    link := s.site_url || case when el then '/el' else '' end || '/listing.html?id=' || q.listing_id;
    subj := case
      when q.status = 'missing' and el then 'Φύλακες κατοικιδίων: χάθηκε ' || kind || ' περίπου ' || dist || ' από το σπίτι σας'
      when q.status = 'missing'         then 'Pet watchers: a ' || kind || ' is missing about ' || dist || ' from your home'
      when el                            then 'Φύλακες κατοικιδίων: βρέθηκε ' || kind || ' περίπου ' || dist || ' από το σπίτι σας'
      else                                    'Pet watchers: a ' || kind || ' was found about ' || dist || ' from your home' end;
    html := '<div style="font-family:Arial,sans-serif;max-width:540px;color:#201e1d;font-size:15px;line-height:1.5">'
      || case when q.photos[1] is not null then '<img src="' || replace(q.photos[1], '"', '') || '" alt="" style="width:100%;max-width:540px;border-radius:14px;margin-bottom:14px">' else '' end
      || '<p style="margin:0 0 6px"><span style="background:' || case when q.status = 'missing' then '#fff2eb;color:#a85a2a' else '#f0fae1;color:#4f5d36' end
      || ';border-radius:999px;padding:3px 10px;font-size:13px;font-weight:bold">'
      || case when q.status = 'missing' then case when el then 'Χαμένο' else 'Missing' end else case when el then 'Βρέθηκε' else 'Found' end end
      || ' · ' || case when el then 'περίπου ' else 'about ' end || dist || case when el then ' μακριά' else ' away' end || '</span></p>'
      || '<p style="font-size:22px;margin:8px 0 6px"><b>' || case
           when q.status = 'missing' and nm is not null then case when el then 'Είδατε ' || public.html_escape(nm) || ';' else 'Have you seen ' || public.html_escape(nm) || '?' end
           when q.status = 'missing' then case when el then 'Το έχετε δει;' else 'Have you seen this ' || kind || '?' end
           else case when el then 'Ξέρετε σε ποιον ανήκει;' else 'Do you know whose pet this is?' end end || '</b></p>'
      || '<p style="margin:0 0 6px">' || title || ' · ' || public.html_escape(q.area) || '</p>'
      || '<p style="margin:0 0 16px;color:#4a4542">' || public.html_escape(left(coalesce(q.description, ''), 240)) || case when char_length(coalesce(q.description, '')) > 240 then '…' else '' end || '</p>'
      || '<p style="margin:0 0 16px">' || case when q.status = 'missing'
           then case when el then 'Ρίξτε μια ματιά στον κήπο, το γκαράζ και την αποθήκη σας. Τα κατοικίδια συχνά κρύβονται κοντά.'
                else 'Please check your garden, garage and any sheds. Pets often hide close by.' end
           else case when el then 'Αν το αναγνωρίζετε, δείτε την αγγελία για να επικοινωνήσετε.'
                else 'If you recognise it, open the listing to get in touch.' end end || '</p>'
      || public.pet_watch_btn(link, case when el then 'Δείτε την αγγελία' else 'See the listing' end, true)
      || '<p style="font-size:12px;color:#777;margin:18px 0 0">' || case when el
           then 'Λαμβάνετε αυτό το email επειδή είστε φύλακας κατοικιδίων για ' else 'You get this because you are a pet watcher. ' end
      || case when el then 'την περιοχή γύρω από το σπίτι σας. Το σπίτι σας δεν κοινοποιείται ποτέ. ' else 'Your home is never shared. ' end
      || '<a href="' || page || '" style="color:#a85a2a">' || case when el then 'Αλλαγή περιοχής' else 'Change area' end || '</a> · '
      || '<a href="' || page || '?unsub=' || q.unsub_token || '" style="color:#a85a2a">' || case when el then 'Διαγραφή' else 'Unsubscribe' end || '</a></p></div>';
    ok := public.pet_watch_send_email(q.email, subj, html);
    exit when not ok;   -- no key or switched off: try again later
    update public.pet_watch_queue set sent_at = now() where listing_id = q.listing_id and user_id = q.user_id;
    n := n + 1;
  end loop;
  return jsonb_build_object('sent', n);
end $$;
revoke execute on function public.pet_watch_send_queue() from public, anon, authenticated;

do $$
begin
  perform cron.unschedule('pet-watch-send') where exists (select 1 from cron.job where jobname = 'pet-watch-send');
  perform cron.schedule('pet-watch-send', '*/5 * * * *', 'select public.pet_watch_send_queue()');
end $$;

-- ---------- GDPR -------------------------------------------------------
-- Clean-up: keep guest accounts that are pet watchers; remove sign-ups never confirmed within 7 days.
-- (Same function as in gdpr.sql, plus pet watchers. Works whichever file you run first.)
create or replace function public.cleanup_old_data()
returns jsonb language plpgsql security definer set search_path = public, auth as $$
declare n_listings int; n_guests int; n_enquiries int := 0; n_watch int := 0;
begin
  if to_regclass('public.support_enquiries') is not null then   -- supporters page enquiries: kept 12 months
    execute 'delete from public.support_enquiries where created_at < now() - interval ''12 months''';
    get diagnostics n_enquiries = row_count;
  end if;
  if to_regclass('public.pet_watchers') is not null then         -- pet watcher sign-ups never confirmed: 7 days
    execute 'delete from public.pet_watchers where confirmed_at is null and created_at < now() - interval ''7 days''';
    get diagnostics n_watch = row_count;
  end if;

  delete from public.listings
  where (closed and coalesce(closed_at, reviewed_at, created_at) < now() - interval '12 months')
     or (moderation_status = 'rejected' and coalesce(reviewed_at, created_at) < now() - interval '12 months');
  get diagnostics n_listings = row_count;

  -- guest accounts with no listings (and not a pet watcher) after 30 days
  if to_regclass('public.pet_watchers') is not null then
    execute 'delete from auth.users u where coalesce(u.is_anonymous, false) and u.created_at < now() - interval ''30 days''
      and not exists (select 1 from public.listings l where l.owner_id = u.id)
      and not exists (select 1 from public.pet_watchers w where w.user_id = u.id)';
  else
    delete from auth.users u
    where coalesce(u.is_anonymous, false)
      and u.created_at < now() - interval '30 days'
      and not exists (select 1 from public.listings l where l.owner_id = u.id);
  end if;
  get diagnostics n_guests = row_count;

  return jsonb_build_object('listings_deleted', n_listings, 'guest_accounts_deleted', n_guests,
                            'enquiries_deleted', n_enquiries, 'unconfirmed_watchers_deleted', n_watch);
end $$;
revoke execute on function public.cleanup_old_data() from public, anon, authenticated;

-- Check: your listings are untouched, and the new tables are ready.
select (select count(*) from public.listings) as listings_still_there,
       (select count(*) from public.pet_watchers) as pet_watchers,
       (select watch_daily_limit from public.notify_settings where id = 1) as daily_email_limit;
