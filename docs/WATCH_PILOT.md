# Apple Watch pilot (plan step 10)

How to take Watch-owned scoring from "CI is green" to "safe to release".
CI proves that the protocol, the database contract and the builds are
correct. Only real, paired devices can show Bluetooth drops, background
suspension, delayed delivery, crashes, HealthKit behaviour and battery cost.
This document is the procedure for finding those out.

The device scenarios themselves are in
[WATCH_DEVICE_TESTS.md](WATCH_DEVICE_TESTS.md) (groups A–H). This file is
the plan around them: who, on what, in what order, what to collect, and
when to go forward or stop.

## What has to be true to ship

These are the plan's acceptance criteria. Each pilot phase checks all of
them.

| # | Criterion | How it's checked |
|---|-----------|------------------|
| 1 | No rally lost and none counted twice, through disconnects, crashes and late delivery | Rally count on the Watch's result screen = rally count on the iPhone's match page, for every pilot match |
| 2 | Scoring works fully offline | Group A2, B, C; real-play offline day |
| 3 | After Start on Watch, the iPhone never quietly takes scoring back | Group D4–D7 |
| 4 | Several finished matches wait on the Watch and all arrive | Group C; pilot report "waiting for the other device" reaches 0 |
| 5 | Denying Health leaves scoring working; no duplicate workouts; the summary survives a restart | Group G |
| 6 | Upload retries and account switches can't duplicate results or cross accounts | Group H; one receipt per match in the dashboard |

## Phases

| Phase | Who | Length | Gate to start | Gate to finish |
|-------|-----|--------|---------------|----------------|
| 0. Lab | 1–2 developers | 1–2 days | CI green on the release candidate; migration 4 on staging | A–H pass on two Watch models (see matrix) |
| 1. Internal TestFlight | 5–10 people who play weekly | 1 week | Phase 0 passed | Zero correctness failures (table below) across at least 100 Watch matches, at least 20 with an offline stretch and at least 10 crash or restart drills |
| 2. External TestFlight | 25–50 players | 2 weeks | Phase 1 passed; migration 4 on production | Zero correctness failures across at least 500 Watch matches; crash-free sessions at least 99.5% on both apps (Xcode Organizer) |
| 3. Release | Everyone | App Store phased release (7 days) | Phase 2 passed | `watch_handoff` stays on; pilot report findings reviewed weekly for a month |

The match counts and crash-free percentage are suggested gates. Adjust
them up, never down, if the pilot surfaces anything unexpected.

## Device matrix

Cover at least one cell in each row. Prefer the oldest hardware you can
find that runs the deployment targets (watchOS 26.2, iOS 26.0).

| Dimension | Cover |
|-----------|-------|
| Watch hardware | The oldest model watchOS 26 supports that you can get, and a current model (one of them an Ultra if available) |
| Watch case size | One small, one large (layout and tap targets) |
| iPhone | One older supported model, one current |
| Connection | iPhone in pocket; iPhone in a bag at the court side; iPhone left behind (out of range) |
| Power | Normal; Low Power Mode on both (G and C) |
| Accounts | One signed-in account; one shared iPhone with two accounts (H4) |
| Health | Allowed; denied (G1); score-only (G2) |

## Build and setup

1. Bump the build number. Archive in Xcode 26.6 with the Watch app
   embedded. Upload, then add the build to the TestFlight group
   **Watch pilot**.
2. Check the Watch app installs from TestFlight: on the iPhone, Watch app ›
   Available Apps.
3. Apply migration 4 to the project the build points at (staging for
   Phases 0–1, production for 2–3): `supabase db push`, or paste
   `supabase/migrations/20261226000000_watch_ingest.sql` into the SQL editor.
   Never run `supabase/ci-tests` against a real project.
4. In the dashboard, check `app_flags` has `watch_handoff = true`.
5. Each tester, before every session:
   - On the iPhone: Settings › Apple Watch diagnostics › Reset iPhone counters.
   - On the Watch: idle screen › Workout settings › Reset diagnostics.
   - Note the date, place, devices, OS versions and battery levels in the
     results sheet.

## Session scripts

**Lab (Phase 0):** run WATCH_DEVICE_TESTS.md A–H in order on each Watch
model. Record pass or fail per row. Any failure stops the phase.

**Real play (Phases 1–2):** each tester, each week:

- One normal session: 3 or more matches, iPhone nearby, workout on.
- One offline session: iPhone in Airplane Mode with Bluetooth off (or left
  at home). Reconnect afterwards and open both apps.
- One drill session: during a match, force quit the Watch app once and
  restart the Watch once (B, G6, G9). After the match, force quit the
  iPhone app before it shows "Backed up" (H3).
- One hand-off session: set up on the iPhone, Start on Watch (D1–D3).

After each session, compare the rally count on each device for every match
(criterion 1), then send the pilot report (below).

## What to collect

**Pilot report (every session):** iPhone › Settings › Apple Watch
diagnostics › Share report. It covers both devices: the Watch publishes its
report when its app goes to the background, and from Workout settings ›
Send report to iPhone. It contains:

- save count and save time (p50, p95, max);
- operations still waiting for the other device, and the longest wait;
- duplicates ignored, conflicts refused, gaps filled, operations parked
  before their manifest;
- save and filing failures, workouts saved, failed, interrupted and
  recovered;
- each match's position (short code, role, committed and acknowledged
  sequence);
- Backed up, not yet and conflicts on the server, plus the outbox count.

Match and device identifiers appear only as short one-way codes, the same
on both devices for the same match. There are no names, scores, health
values or account details, so the report can be attached to an issue as is.

**On any failure, also take a sysdiagnose on both devices** right after it
happens:

- First install the logging profiles Apple publishes for watchOS and iOS
  connectivity and for Health, from
  developer.apple.com/bug-reporting/profiles-and-logs, on both devices.
- iPhone: press and release both volume buttons and the side button
  together. Apple Watch: press and hold the Digital Crown and the side
  button for about a second.
- Collect them from Settings › Privacy & Security › Analytics &
  Improvements › Analytics Data (the Watch's arrive on the paired iPhone).

**Performance (Phase 0, once per Watch model):** measure, don't assume.

- Instruments, Points of Interest / os_signpost, category `WatchSync`:
  "Tap saved" on the Watch (tap → saved to the journal) and "Journal
  message" on the iPhone (received → saved → receipt sent).
- Battery: percentage used per hour of play with the workout on, against
  Apple's Workout app for the same length on the same Watch.
- Responsiveness: rapid taps (F1) with Instruments' Hangs and Animation
  Hitches tools attached.

Record the numbers as the baseline in the results sheet. Later builds are
compared with them.

## Go / no-go

**Correctness failures. Any one stops the phase until fixed and re-tested:**

- a rally missing or counted twice on either device (criterion 1);
- the iPhone accepting a scoring tap on a Watch-owned match, or taking a
  match back without the Watch agreeing;
- a finished match that never reaches the iPhone after both apps were
  opened with the devices together;
- two workouts in Health for one match, or a match whose summary is lost
  after a restart;
- two match rows, two receipts, or a receipt under the wrong account for
  one match;
- a pilot report finding of "conflicting operation(s) refused", "save(s)
  failed" or "match(es) couldn't be filed" that the tester can't explain
  (e.g. a full Watch);
- any crash in the scoring or sync path.

**Investigate, but don't stop the phase:**

- a long "waiting for the other device" that clears once both apps are
  opened (expected after an offline session);
- gaps filled (expected after drops);
- a workout not saved after another app's workout took over (G8 behaviour);
- save-time p95 noticeably above the Phase 0 baseline for that model.

## Rollback

- **Hide the hand-off:** dashboard › `app_flags` › set `watch_handoff` to
  false. iPhones stop offering "Score on Apple Watch" at their next launch.
  Matches already on Watches keep working and keep uploading.
- **Fix forward:** a bad Watch or iPhone build is replaced by a new
  TestFlight build. Journals on both devices are kept and replayed by the
  new build; nothing needs migrating.
- **Never revoke `ingest_watch_match`** on a live project. Queued uploads
  would be refused and set aside permanently instead of retried. Use the
  flag, or ship a fixed build.

## Results sheet

One row per session:

| Date | Tester | Watch / watchOS | iPhone / iOS | Session type | Matches | Rally counts equal? | Findings in report | Issues filed | Battery %/h |
|------|--------|-----------------|--------------|--------------|---------|--------------------|--------------------|--------------|-------------|

## Issue template

```
Title: [Watch pilot] <what went wrong, in one line>

Build: <app version (build)> · Watch <model> watchOS <x> · iPhone <model> iOS <x>
Session: <normal / offline / drill / hand-off> · scenario <e.g. B2>
What happened:
What I expected:
Rally count on Watch / on iPhone:
Steps (as exactly as you can):

Attach: pilot report (Share report), sysdiagnose from both devices,
screenshots of both result screens.
```
