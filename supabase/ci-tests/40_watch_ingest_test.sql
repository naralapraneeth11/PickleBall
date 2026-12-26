-- Behaviour tests for migration 4 (Apple Watch backend contract): the
-- journal checksum, validated and idempotent ingest, cloud receipts,
-- conflicts kept for review, account boundaries, private workout
-- summaries and rollout switches.
--
-- Cast: lou and max are friends. A Watch match lou scores against max
-- waits for max's confirmation; one against a guest is final at once.

\o /dev/null
\set ON_ERROR_STOP 1

\set lou '00000000-0000-0000-0000-000000000401'
\set max '00000000-0000-0000-0000-000000000402'
\set guest '00000000-0000-0000-0000-0000000004f1'
\set m1 '70000000-0000-0000-0000-000000000401'
\set m2 '70000000-0000-0000-0000-000000000402'
\set m3 '70000000-0000-0000-0000-000000000403'
\set watch '00000000-0000-0000-0000-0000000004d1'

\set as_admin 'reset role; set request.jwt.claim.sub = '''';'
\set as_anon  'reset role; set request.jwt.claim.sub = ''''; set role anon;'
\set as_lou 'reset role; set request.jwt.claim.sub = ''00000000-0000-0000-0000-000000000401''; set role authenticated;'
\set as_max 'reset role; set request.jwt.claim.sub = ''00000000-0000-0000-0000-000000000402''; set role authenticated;'

:as_admin
insert into auth.users (id, email) values (:'lou', 'lou@example.com'), (:'max', 'max@example.com');
insert into public.profiles (id, username, display_name) values (:'lou', 'lou', 'Lou'), (:'max', 'max', 'Max');

-- A finished Watch match, as the iPhone uploads it: singles to 11, won 11-0.
create function test.watch_match(mid uuid, winners text default 'AAAAAAAAAAA', extra jsonb default '{}') returns jsonb
language sql as $$
  select test.match(mid, jsonb_build_object(
    'source', 'watch', 'points', jsonb_build_array(11, 0), 'rally_winners', winners,
    'rally_offsets', (select coalesce(jsonb_agg(i * 10), '[]'::jsonb) from generate_series(1, length(winners)) i)
  )) || extra
$$;

-- The Watch's attestation for it.
create function test.journal(acct uuid, sum text default '11-ddeb99194c32693a', final_sequence int default 13,
                             extra jsonb default '{}') returns jsonb
language sql as $$
  select jsonb_build_object('schema', 2, 'acct', acct, 'device', '00000000-0000-0000-0000-0000000004d1'::uuid,
    'epoch', 1, 'final_sequence', final_sequence, 'checksum', sum) || extra
$$;

create function test.workout(extra jsonb default '{}') returns jsonb language sql as $$
  select '{"duration":1800,"averageHeartRate":128,"peakHeartRate":171,"calories":310,"secondsInZone":[60,400,800,400,140],"maxHeartRate":185}'::jsonb || extra
$$;

grant execute on all functions in schema test to anon, authenticated;

:as_lou
select public.request_friend(:'max');
:as_max
select public.respond_friend(:'lou', true);

-- ── W1. The checksum matches CourtKit ───────────────────────────────────
-- Same vectors as CourtKit's MatchJournalTests.testChecksumMatchesTheServer.

select test.eq(private.journal_checksum(''), '0-cbf29ce484222325', 'empty rally log');
select test.eq(private.journal_checksum('A'), '1-af63bc4c8601b62c', 'one rally to A');
select test.eq(private.journal_checksum('B'), '1-af63bf4c8601bb45', 'one rally to B');
select test.eq(private.journal_checksum('AABAB'), '5-66b1bab6f43f5798', 'a short log');
select test.eq(private.journal_checksum('AAAAAAAAAAA'), '11-ddeb99194c32693a', 'eleven straight');
select test.eq(private.journal_checksum('ABABABABABABABABBBBBBAAAAA'), '26-360802cc189d5a38', 'a long log');
select test.throws($$select private.journal_checksum('AXB')$$, 'invalid rally log', 'only A and B are rallies');

-- ── W4. Ingest ──────────────────────────────────────────────────────────

:as_lou
select test.eq(public.ingest_watch_match(test.watch_match(:'m1'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)),
  test.journal(:'lou'))->>'status', 'saved', 'a Watch match is ingested');
select test.eq((select source from public.matches where id = :'m1'), 'watch', 'as a Watch match');
select test.eq((select status from public.matches where id = :'m1'), 'pending', 'waiting for the opponent');
select test.eq((select checksum from public.match_ingest_receipts where match_id = :'m1'), '11-ddeb99194c32693a',
  'with a receipt the owner can read');

-- Retries: a lost response, an app relaunch, a second iPhone.
select test.eq(public.ingest_watch_match(test.watch_match(:'m1'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)),
  test.journal(:'lou'))->>'status', 'duplicate', 'a retry is recognised');
select public.ingest_watch_match(test.watch_match(:'m1'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)), test.journal(:'lou'));
select test.eq((select attempts from public.match_ingest_receipts where match_id = :'m1'), 3, 'every attempt is counted');
select test.eq((select count(*) from public.matches where id = :'m1'), 1::bigint, 'one match, however many retries');
select test.eq((select count(*) from public.match_participants where match_id = :'m1'), 2::bigint, 'with its two players');

-- Confirmation isn't undone by a late retry.
:as_max
select public.confirm_match(:'m1', true);
:as_lou
select test.eq((select status from public.matches where id = :'m1'), 'confirmed', 'the opponent confirms');
select test.eq(public.ingest_watch_match(test.watch_match(:'m1'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)),
  test.journal(:'lou'))->>'status', 'duplicate', 'a retry after confirmation');
select test.eq((select status from public.matches where id = :'m1'), 'confirmed', 'leaves it confirmed');

-- A different result for the same match changes nothing and is kept.
select test.eq(public.ingest_watch_match(test.watch_match(:'m1', 'AAAAAAAAAAB'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)),
  test.journal(:'lou', private.journal_checksum('AAAAAAAAAAB')))->>'status', 'conflict', 'a second stream is refused');
select test.eq((select rally_winners from public.matches where id = :'m1'), 'AAAAAAAAAAA', 'the stored result stays');
:as_admin
select test.eq((select count(*) from private.match_ingest_conflicts where match_id = :'m1'), 1::bigint,
  'and the other one is kept for review');

-- Validation.
:as_lou
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)),
  test.journal(%L, '11-0000000000000000'))$$, :'m2', :'lou', :'max', :'lou'),
  'does not match', 'a rally log that isn''t the one the Watch sealed');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)),
  test.journal(%L))$$, :'m2', :'lou', :'max', :'max'),
  'another account', 'a match recorded under another account');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)),
  test.journal(%L, final_sequence => 5))$$, :'m2', :'lou', :'max', :'lou'),
  'invalid journal', 'fewer operations than rallies');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)),
  test.journal(%L, extra => '{"schema":3}'))$$, :'m2', :'lou', :'max', :'lou'),
  'unsupported journal', 'a newer journal version');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L, extra => '{"source":"phone"}'),
  jsonb_build_array(test.p(%L, 0), test.p(%L, 1)), test.journal(%L))$$, :'m2', :'lou', :'max', :'lou'),
  'not a Watch match', 'only Watch matches');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L) - 'ended_at',
  jsonb_build_array(test.p(%L, 0), test.p(%L, 1)), test.journal(%L))$$, :'m2', :'lou', :'max', :'lou'),
  'not finished', 'only finished matches');
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L, extra => '{"rules":{}}'),
  jsonb_build_array(test.p(%L, 0), test.p(%L, 1)), test.journal(%L))$$, :'m2', :'lou', :'max', :'lou'),
  'invalid rules', 'and save_match''s own checks still apply');
select test.ok(not exists (select 1 from public.matches where id = :'m2'), 'nothing refused was stored');

-- Account boundaries.
:as_max
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)),
  test.journal(%L))$$, :'m1', :'max', :'lou', :'max'),
  'not your match', 'nobody else can ingest a match that''s backed up');
select test.eq((select count(*) from public.match_ingest_receipts), 0::bigint, 'receipts are private to their owner');
:as_anon
select test.throws(format($$select public.ingest_watch_match(test.watch_match(%L), '[]', test.journal(%L))$$, :'m2', :'lou'),
  'permission denied', 'signed-out callers can''t ingest');

-- Receipts are written only by ingest.
:as_lou
select test.throws(format($$insert into public.match_ingest_receipts (match_id, owner_id, owner_device_id, authority_epoch,
  final_sequence, rally_count, checksum) values (%L, %L, %L, 1, 13, 11, 'x')$$, :'m2', :'lou', :'watch'),
  'permission denied', 'a receipt can''t be forged');
select test.throws(format($$update public.match_ingest_receipts set checksum = 'x' where match_id = %L$$, :'m1'),
  'permission denied', 'or edited');

-- ── W5. A backed-up result can't be rewritten ───────────────────────────

select test.eq(public.ingest_watch_match(test.watch_match(:'m2'), jsonb_build_array(test.p(:'lou', 0), test.p(:'max', 1)),
  test.journal(:'lou'))->>'status', 'saved', 'another Watch match');
select test.throws(format($$select public.save_match(test.watch_match(%L, 'AAAAAAAAAAB'), jsonb_build_array(test.p(%L, 0), test.p(%L, 1)))$$,
  :'m2', :'lou', :'max'),
  'backed up', 'save_match can''t replace its rally log');
select test.eq((select rally_winners from public.matches where id = :'m2'), 'AAAAAAAAAAA', 'it stays as the Watch recorded it');

-- An older upload (before receipts) that was already final only gets a
-- receipt if it's the same result.
select public.save_match(test.watch_match(:'m3', 'AAAAAAAAAAB'), jsonb_build_array(test.p(:'lou', 0), test.p(:'guest', 1, 0, 'guest', 'Pat')));
select test.eq((select status from public.matches where id = :'m3'), 'confirmed', 'a match against a guest is final at once');
select test.eq(public.ingest_watch_match(test.watch_match(:'m3'), jsonb_build_array(test.p(:'lou', 0), test.p(:'guest', 1, 0, 'guest', 'Pat')),
  test.journal(:'lou'))->>'status', 'conflict', 'a different confirmed result isn''t overwritten');
select test.ok(not exists (select 1 from public.match_ingest_receipts where match_id = :'m3'), 'and gets no receipt');

-- ── W6. Private workout summaries ───────────────────────────────────────

:as_lou
select public.save_workout_summary(:'m1', now(), test.workout());
select public.save_workout_summary(:'m1', now(), test.workout('{"calories":320}'));
select test.eq((select count(*) from public.private_workout_summaries where match_id = :'m1'), 1::bigint, 'one summary per match');
select test.eq((select (summary->>'calories')::int from public.private_workout_summaries where match_id = :'m1'), 320,
  'saving again replaces it');
select test.throws(format($$select public.save_workout_summary(%L, now(), test.workout('{"duration":-1}'))$$, :'m2'),
  'invalid workout', 'implausible values are refused');
select test.throws(format($$select public.save_workout_summary(%L, now(), test.workout('{"location":[51.5,-0.1]}'))$$, :'m2'),
  'invalid workout', 'only the summary fields are kept');
select test.throws(format($$select public.save_workout_summary(%L, now(), test.workout(jsonb_build_object('shots', repeat('x', 5000))))$$, :'m2'),
  'invalid workout', 'and nothing large');
select test.throws(format($$insert into public.private_workout_summaries (owner_id, match_id, recorded_at, summary)
  values (%L, %L, now(), '{}')$$, :'lou', :'m2'),
  'permission denied', 'writes go through the checked function only');

:as_max
select test.eq((select count(*) from public.private_workout_summaries), 0::bigint, 'nobody else can read them');
delete from public.private_workout_summaries where match_id = :'m1';
:as_lou
select test.eq((select count(*) from public.private_workout_summaries where match_id = :'m1'), 1::bigint, 'or delete them');
:as_anon
select test.throws(format($$select public.save_workout_summary(%L, now(), test.workout())$$, :'m2'),
  'permission denied', 'signed-out callers can''t save one');

:as_lou
select public.save_workout_summary(:'m2', now(), test.workout());
delete from public.private_workout_summaries where match_id = :'m2';
select test.eq((select count(*) from public.private_workout_summaries where match_id = :'m2'), 0::bigint,
  'the owner can delete one');

-- ── W8. Rollout switches ────────────────────────────────────────────────

:as_anon
select test.eq((select enabled from public.app_flags where key = 'watch_handoff'), true, 'flags are readable before sign-in');
:as_lou
select test.throws($$update public.app_flags set enabled = false where key = 'watch_handoff'$$,
  'permission denied', 'and only changed from the dashboard');

-- ── W7. Deletion ────────────────────────────────────────────────────────

:as_lou
select public.delete_account();
:as_admin
select test.ok(not exists (select 1 from public.private_workout_summaries where owner_id = :'lou'), 'workout summaries are deleted');
select test.ok(not exists (select 1 from public.match_ingest_receipts where owner_id = :'lou'), 'and receipts');
select test.ok(not exists (select 1 from private.match_ingest_conflicts where owner_id = :'lou'), 'and conflicts kept for review');
select test.ok(exists (select 1 from public.matches where id = :'m1'), 'matches stay for the other player');

\echo 'watch ingest: all tests passed'
