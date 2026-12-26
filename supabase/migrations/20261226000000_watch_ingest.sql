-- ─────────────────────────────────────────────────────────────────────────
-- Migration 4: the backend contract for Apple Watch matches.
--
--   W1. journal_checksum: the same fingerprint CourtKit puts in a Watch
--       match's finish operation, so the server can tell the uploaded
--       rally log is the one the Watch recorded.
--   W2. Cloud receipts (match_ingest_receipts): what the server holds for
--       each Watch match. Owner-readable only; written only by ingest.
--       The app shows "Backed up" from these. Backed up is not
--       opponent-confirmed.
--   W3. Conflicts: a different result for a match that is already backed
--       up changes nothing and is kept for review, never merged or
--       overwritten.
--   W4. ingest_watch_match: validated and idempotent. Retries return the
--       same receipt; the account a match was recorded under is the only
--       one that can upload it.
--   W5. A backed-up Watch result's rally log can't be changed afterwards
--       (not even through save_match).
--   W6. private_workout_summaries: optional, owner-only workout backup.
--       Health data never goes on a match row others can read.
--   W7. Account deletion removes both.
--   W8. app_flags: read-only switches for staged rollout (e.g. turning
--       off "Score on Apple Watch" hand-off without an app update).
-- ─────────────────────────────────────────────────────────────────────────

-- ── W1. Journal checksum ────────────────────────────────────────────────

-- FNV-1a (64-bit) over the rally winners, as CourtKit's
-- MatchJournal.checksum: each rally contributes (team rawValue + 1), i.e.
-- 1 for "A" and 2 for "B". Result: "<count>-<lowercase hex, no padding>".
-- Arithmetic is done in numeric modulo 2^64 (bigint would overflow).
create or replace function private.journal_checksum(winners text) returns text
language plpgsql immutable as $$
declare
  modulus constant numeric := 18446744073709551616;   -- 2^64
  prime constant numeric := 1099511628211;             -- 0x100000001b3
  h numeric := 14695981039346656037;                   -- 0xcbf29ce484222325
  v int;
  low int;
  hex text := '';
  digits constant text := '0123456789abcdef';
  n numeric;
  i int;
begin
  winners := coalesce(winners, '');
  for i in 1 .. length(winners) loop
    v := case substr(winners, i, 1) when 'A' then 1 when 'B' then 2 else null end;
    if v is null then raise exception 'invalid rally log'; end if;
    -- v < 4, so the XOR only touches the two lowest bits.
    low := (h % 4)::int;
    h := h - low + (low # v);
    h := (h * prime) % modulus;
  end loop;
  n := h;
  if n = 0 then hex := '0'; end if;
  while n > 0 loop
    hex := substr(digits, (n % 16)::int + 1, 1) || hex;
    n := div(n, 16);
  end loop;
  return length(winners)::text || '-' || hex;
end $$;

-- ── W2. Cloud receipts ──────────────────────────────────────────────────

create table if not exists public.match_ingest_receipts (
  match_id          uuid primary key references public.matches(id) on delete cascade,
  owner_id          uuid not null references public.profiles(id) on delete cascade,
  owner_device_id   uuid not null,
  authority_epoch   bigint not null check (authority_epoch >= 1),
  final_sequence    bigint not null check (final_sequence >= 1),
  rally_count       int not null check (rally_count >= 0),
  checksum          text not null,
  attempts          int not null default 1,
  first_received_at timestamptz not null default now(),
  updated_at        timestamptz not null default now()
);
create index if not exists match_ingest_receipts_owner on public.match_ingest_receipts(owner_id, updated_at);

drop trigger if exists match_ingest_receipts_touch on public.match_ingest_receipts;
create trigger match_ingest_receipts_touch before update on public.match_ingest_receipts
  for each row execute function private.touch_updated_at();

alter table public.match_ingest_receipts enable row level security;
drop policy if exists receipts_select_own on public.match_ingest_receipts;
create policy receipts_select_own on public.match_ingest_receipts for select to authenticated
  using (owner_id = auth.uid());
revoke all on public.match_ingest_receipts from public, anon, authenticated;
grant select on public.match_ingest_receipts to authenticated;

-- ── W3. Conflicts, kept for review ──────────────────────────────────────

create table if not exists private.match_ingest_conflicts (
  id           bigserial primary key,
  match_id     uuid not null,
  owner_id     uuid not null,
  journal      jsonb not null,
  rally_winners text,
  stored_checksum text,
  received_at  timestamptz not null default now()
);
create index if not exists match_ingest_conflicts_match on private.match_ingest_conflicts(match_id);
revoke all on private.match_ingest_conflicts from public, anon, authenticated;

-- ── W4. Ingest ──────────────────────────────────────────────────────────

-- `journal` is the Watch's attestation for the match:
--   { "schema": 2, "acct": <account>, "device": <owner device>,
--     "epoch": <authority epoch>, "final_sequence": <n>, "checksum": "<count>-<hex>" }
-- Returns the receipt: { match_id, status, checksum, final_sequence,
-- received_at }. status is saved, duplicate (a retry), confirmed (already
-- final), or conflict (a different result is stored; this one is kept for
-- review and nothing changes).
create or replace function public.ingest_watch_match(m jsonb, participants jsonb, journal jsonb, events jsonb default '[]')
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
  mid uuid;
  acct uuid;
  device uuid;
  epoch bigint;
  final_seq bigint;
  sum text;
  rallies int;
  existing public.match_ingest_receipts;
  saved text;
  stored_sum text;
  receipt public.match_ingest_receipts;
begin
  if me is null then raise exception 'not signed in'; end if;
  perform private.assert_active();

  -- The attestation itself.
  if jsonb_typeof(journal) <> 'object' or pg_column_size(journal) > 1024 then
    raise exception 'invalid journal';
  end if;
  if (journal->>'schema') is distinct from '2' then raise exception 'unsupported journal version'; end if;
  begin
    mid := (m->>'id')::uuid;
    acct := (journal->>'acct')::uuid;
    device := (journal->>'device')::uuid;
    epoch := (journal->>'epoch')::bigint;
    final_seq := (journal->>'final_sequence')::bigint;
  exception when others then
    raise exception 'invalid journal';
  end;
  sum := journal->>'checksum';
  if mid is null or device is null or epoch is null or epoch < 1 or final_seq is null or sum is null
     or sum !~ '^[0-9]+-[0-9a-f]{1,16}$' then
    raise exception 'invalid journal';
  end if;

  -- Recorded under this account, and nobody else's.
  if acct is distinct from me then raise exception 'recorded under another account'; end if;

  -- A finished Watch match whose rally log is the one the Watch sealed.
  if (m->>'source') is distinct from 'watch' then raise exception 'not a Watch match'; end if;
  if (m->>'ended_at') is null or (m->>'winner_team') is null then raise exception 'match is not finished'; end if;
  if length(coalesce(m->>'rally_winners', '')) > 2000 then raise exception 'too many rallies'; end if;
  if private.journal_checksum(m->>'rally_winners') <> sum then
    raise exception 'rally log does not match the Watch''s record';
  end if;
  rallies := length(coalesce(m->>'rally_winners', ''));
  -- started + each rally + finish, at the least (undos and pauses add more).
  if final_seq < rallies + 2 then raise exception 'invalid journal'; end if;

  select * into existing from public.match_ingest_receipts where match_id = mid for update;
  if found then
    if existing.owner_id <> me then raise exception 'not your match'; end if;
    if existing.checksum = sum and existing.owner_device_id = device and existing.authority_epoch = epoch
       and existing.final_sequence = final_seq then
      -- A retry (lost response, reinstall, second phone): nothing changes.
      update public.match_ingest_receipts set attempts = attempts + 1
        where match_id = mid returning * into receipt;
      return jsonb_build_object('match_id', mid, 'status', 'duplicate', 'checksum', receipt.checksum,
        'final_sequence', receipt.final_sequence, 'received_at', receipt.first_received_at);
    end if;
    -- Two different results for one match: keep both, change nothing.
    -- (Returned, not raised, so the record of it isn't rolled back.)
    insert into private.match_ingest_conflicts (match_id, owner_id, journal, rally_winners, stored_checksum)
    values (mid, me, journal, m->>'rally_winners', existing.checksum);
    return jsonb_build_object('match_id', mid, 'status', 'conflict', 'checksum', existing.checksum,
      'final_sequence', existing.final_sequence, 'received_at', existing.first_received_at);
  end if;

  saved := public.save_match(m, participants, events);
  -- An older upload (before receipts) that was already confirmed keeps its
  -- row; it only gets a receipt if it is the same result.
  stored_sum := private.journal_checksum((select rally_winners from public.matches where id = mid));
  if stored_sum <> sum then
    insert into private.match_ingest_conflicts (match_id, owner_id, journal, rally_winners, stored_checksum)
    values (mid, me, journal, m->>'rally_winners', stored_sum);
    return jsonb_build_object('match_id', mid, 'status', 'conflict', 'checksum', stored_sum,
      'final_sequence', null, 'received_at', now());
  end if;
  insert into public.match_ingest_receipts (match_id, owner_id, owner_device_id, authority_epoch, final_sequence, rally_count, checksum)
  values (mid, me, device, epoch, final_seq, rallies, sum)
  returning * into receipt;
  return jsonb_build_object('match_id', mid, 'status', case when saved = 'confirmed' then 'confirmed' else 'saved' end,
    'checksum', receipt.checksum, 'final_sequence', receipt.final_sequence, 'received_at', receipt.first_received_at);
end $$;

revoke execute on function public.ingest_watch_match(jsonb, jsonb, jsonb, jsonb) from public, anon;
grant execute on function public.ingest_watch_match(jsonb, jsonb, jsonb, jsonb) to authenticated;
revoke execute on function private.journal_checksum(text) from public, anon;
grant execute on function private.journal_checksum(text) to authenticated, service_role;

-- ── W5. A backed-up result stays as the Watch recorded it ───────────────

-- Security definer: it must see every receipt, whoever makes the update.
create or replace function private.guard_backed_up_match() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.rally_winners is distinct from old.rally_winners
     and exists (select 1 from public.match_ingest_receipts r where r.match_id = old.id) then
    raise exception 'this Watch result is backed up and can''t be changed';
  end if;
  return new;
end $$;

drop trigger if exists matches_guard_backed_up on public.matches;
create trigger matches_guard_backed_up before update on public.matches
  for each row execute function private.guard_backed_up_match();

-- ── W6. Private workout summaries ───────────────────────────────────────

create table if not exists public.private_workout_summaries (
  owner_id     uuid not null references public.profiles(id) on delete cascade,
  match_id     uuid not null,
  recorded_at  timestamptz not null,
  summary      jsonb not null check (jsonb_typeof(summary) = 'object' and pg_column_size(summary) <= 4096),
  updated_at   timestamptz not null default now(),
  primary key (owner_id, match_id)
);

drop trigger if exists private_workout_summaries_touch on public.private_workout_summaries;
create trigger private_workout_summaries_touch before update on public.private_workout_summaries
  for each row execute function private.touch_updated_at();

alter table public.private_workout_summaries enable row level security;
drop policy if exists workouts_select_own on public.private_workout_summaries;
create policy workouts_select_own on public.private_workout_summaries for select to authenticated
  using (owner_id = auth.uid());
drop policy if exists workouts_delete_own on public.private_workout_summaries;
create policy workouts_delete_own on public.private_workout_summaries for delete to authenticated
  using (owner_id = auth.uid());
revoke all on public.private_workout_summaries from public, anon, authenticated;
grant select, delete on public.private_workout_summaries to authenticated;

-- True when `s` is a CourtKit WorkoutReport with plausible values.
create or replace function private.valid_workout(s jsonb) returns boolean
language sql immutable as $$
  select jsonb_typeof(s) = 'object'
    and not exists (select 1 from jsonb_object_keys(s) k
                    where k not in ('duration', 'averageHeartRate', 'peakHeartRate', 'calories',
                                    'secondsInZone', 'maxHeartRate', 'shots'))
    and jsonb_typeof(s->'duration') = 'number' and (s->>'duration')::numeric between 0 and 86400
    and jsonb_typeof(s->'averageHeartRate') = 'number' and (s->>'averageHeartRate')::numeric between 0 and 260
    and jsonb_typeof(s->'peakHeartRate') = 'number' and (s->>'peakHeartRate')::numeric between 0 and 260
    and jsonb_typeof(s->'calories') = 'number' and (s->>'calories')::numeric between 0 and 20000
    and jsonb_typeof(s->'secondsInZone') = 'array' and jsonb_array_length(s->'secondsInZone') <= 8
    and not exists (select 1 from jsonb_array_elements(s->'secondsInZone') z
                    where jsonb_typeof(z) <> 'number' or z::text::numeric not between 0 and 86400)
    and (not s ? 'maxHeartRate' or jsonb_typeof(s->'maxHeartRate') = 'null'
         or (jsonb_typeof(s->'maxHeartRate') = 'number' and (s->>'maxHeartRate')::numeric between 0 and 260))
    and (not s ? 'shots' or jsonb_typeof(s->'shots') in ('object', 'null'))
$$;

-- Saves (or replaces) one workout summary for the signed-in player.
create or replace function public.save_workout_summary(mid uuid, recorded_at timestamptz, summary jsonb)
returns void
language plpgsql security definer set search_path = public as $$
declare
  me uuid := auth.uid();
begin
  if me is null then raise exception 'not signed in'; end if;
  perform private.assert_active();
  if mid is null then raise exception 'invalid workout'; end if;
  if recorded_at is null or recorded_at > now() + interval '1 day' or recorded_at < now() - interval '2 years' then
    raise exception 'invalid date';
  end if;
  if pg_column_size(summary) > 4096 or not private.valid_workout(summary) then
    raise exception 'invalid workout';
  end if;
  insert into public.private_workout_summaries (owner_id, match_id, recorded_at, summary)
  values (me, mid, recorded_at, summary)
  on conflict (owner_id, match_id) do update
    set summary = excluded.summary, recorded_at = excluded.recorded_at;
end $$;

revoke execute on function public.save_workout_summary(uuid, timestamptz, jsonb) from public, anon;
grant execute on function public.save_workout_summary(uuid, timestamptz, jsonb) to authenticated;
revoke execute on function private.valid_workout(jsonb) from public, anon;
grant execute on function private.valid_workout(jsonb) to authenticated, service_role;

-- ── W7. Account deletion ────────────────────────────────────────────────

-- As in migration 3, plus the Watch receipts and private workouts.
create or replace function private.delete_user(target uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if target is null then raise exception 'no account'; end if;
  delete from public.private_workout_summaries where owner_id = target;
  delete from public.match_ingest_receipts where owner_id = target;
  delete from private.match_ingest_conflicts where owner_id = target;
  update public.matches set workout = null where created_by = target and workout is not null;
  update public.matches set court = null where created_by = target;
  delete from public.messages where sender_id = target;
  delete from public.live_matches where host_id = target;
  delete from public.share_links where created_by = target;
  update public.players set display_name = 'Former player' where id = target;
  update public.players set claimed_by = null, display_name = 'Former player' where claimed_by = target;
  delete from auth.users where id = target;
end $$;
revoke execute on function private.delete_user(uuid) from public, anon, authenticated;

-- ── W8. Rollout switches ────────────────────────────────────────────────

create table if not exists public.app_flags (
  key        text primary key check (key ~ '^[a-z][a-z0-9_]{1,40}$'),
  enabled    boolean not null,
  note       text,
  updated_at timestamptz not null default now()
);
drop trigger if exists app_flags_touch on public.app_flags;
create trigger app_flags_touch before update on public.app_flags
  for each row execute function private.touch_updated_at();

alter table public.app_flags enable row level security;
drop policy if exists app_flags_read on public.app_flags;
create policy app_flags_read on public.app_flags for select to anon, authenticated using (true);
revoke all on public.app_flags from public, anon, authenticated;
grant select on public.app_flags to anon, authenticated;

insert into public.app_flags (key, enabled, note) values
  ('watch_handoff', true, 'Shows "Score on Apple Watch" when setting up a match on iPhone.')
on conflict (key) do nothing;
