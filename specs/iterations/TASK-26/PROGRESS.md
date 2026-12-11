# TASK-26 progress

Spec: `SPEC.md` (this folder). Owner decisions: MetaWhisp TASK-26 notes. Read both at the start of every loop.

## Now (2026-12-02)
- Server S1–S7 written on `feat/paid-tiers`, `bash tools/test.sh` green. Codex: three reviews of S1–S7 (the ceiling).
  Review 3's P1 1 fixed (`4cda95b`); P1 2, P1 3 and the open B3/B4 were the trial's separate $1.99 payment. Owner,
  2026-12-02: "Да, переделай" — the trial is now one subscription with the $1.99 on its first invoice (`01af7f2`).
  Its one Codex review found four P1 (late refund, unknown outcome, a card held for ever, the $15 plan beside an
  unsettled trial); fixed with tests (`37c83e2`). Re-check on the owner's word: two of the four were not closed, one P1 of my own
  and one P2; all fixed with tests (the last server commit), `a5bb098`. Third and last review (the ceiling): three P1, each
  reproduced; fixed with tests on the owner's word ("Да, исправь"), without a fourth review. The trial is open only to
  the allow-list until live acceptance (R4). Left as P2: an AI charge whose write failed is lost after the 2 h hold; a WAV with data
  after its audio counts that data; the trial reminder may repeat past Resend's 24 h key.
- Owner's part before the deploy (R1): live prices $5/month, $15/month and one-time $1.99; webhook event
  `customer.subscription.trial_will_end` (payment_intent.succeeded is not needed any more).
- App: A1, A2, A4, the cloud-limit fallback (c8d2f37, 6676a6d, 261183e), Codex app review fixes (0b2b587,
  156ec20: pause per account, meetings choose their engine, aiKey for AI routes, plan refresh from /api/usage,
  "legacy" = legacy Pro) — three reviews, 0 open P1. A3 meeting spans (515fba2, fdc78c5, 231f069, b77a062): every
  meeting call names its recording and span, long recordings in half days — three reviews; the third's P1 fixed with
  a test and no fourth review (ceiling). 594 tests in the affected suites green.
- Not done: the full gate (`bash scripts/regression.sh`, opens windows — only on the owner's word; it will need
  `--update`: PracticeRecorderTests.testThePracticeIsNotBilled became testThePracticeIsSentAsADictation). Known
  residue: a live call crossing a half day's end may count its few seconds twice (recordings past 12 h only).
  $5 meetings run on this Mac only when the on-device model is loaded; with cloud dictation in use it is not, so the
  meeting's audio is kept and the line names the $15 plan (loading the model for $5 meetings = owner decision).
- Rollout order matters: the app's Settings counts read the new `/api/usage`; deploy the server (R2) before the app.

## Master checklist

Server — `~/Code/metawhisp-api` worktree `metawhisp-api-tiers`, branch `feat/paid-tiers` from `main`
- [x] S1 Offers and entitlement: offer catalogue, allow-list and legacy switches, plan + paid period + trial written
      only from Stripe (idempotent), one client contract (`plan`, `trial`, `period_end`, buckets).
- [x] S2 Route gate: capability per `/api/pro/*` request, 403 `plan_required` before any provider.
- [x] S3 Minute counters: period-keyed reservations; dictation 10 s minimum; meetings by high-water mark with the
      hidden audio ceiling; old clients' meeting audio at half; `count_usage` and `POST /api/usage` no longer lower
      the count; legacy shared 5,400; trial quarter; upgrade proration.
- [x] S4 AI cost ceiling: per-attempt reservation at `API_PRICES`, settle to metered cost, unknown price refused,
      all AI routes.
- [x] S5 Checkout v2: $5 / $15 offers, trial via SetupIntent → fingerprint check → $1.99 → trialing subscription,
      `trial_cards`, attempt cap, Free sign-in creates nothing.
- [x] S6 Change plan: upgrade (pending_if_incomplete, prorated), downgrade (schedule), cancel downgrade; trial refund.
- [x] S7 Trial reminder email on `trial_will_end`.

Mac app — this worktree, branch `claude/agitated-euclid-1bd3bf` on `release/1.5.0`
- [x] A1 Plan model: decode the new contract, pure `Entitlement` (cloudDictation / fullAccess), old server fields
      still work.
- [x] A2 Gates: every premium `isPro` read → `fullAccess`; cloud dictation → `cloudDictation`; ProCloudDefault.
- [x] A3 Limits: spans; refusals told in the server's words; the local model fetched at a tenth of the minutes left
      (counts asked for at launch and with the 12 h re-check). Left on purpose: the client still sends meeting minutes
      (the old server counts by them; the new one ignores them) — remove after the new server has run a while.
- App commits 7446c45, 802dd6d, 70a8fda: Codex first review six P1 and three P2 (8edbccf), re-check three P1 and one P2
  (39db9bf), third and last: one P1 — a late 401/403 of the license probe signed out an account activated again;
  fixed with a test on the owner's word ("Да, исправь"), without a fourth review. Headless suites green.
- [x] A5 (owner, 2026-12-02): on $5 the screen is not read and calls are not watched, unless the user has a key of their
      own that works for them (2026-12-03: the chosen text provider's — both; the chosen transcription provider's —
      calls); the switches are kept. Free unchanged. Not counted: the meetings-only Deepgram and Gemini keys, whose
      fields Settings shows only while meetings are in force.
- [x] A4 Paywall and Settings → Account: two cards, plan, trial, usage, reset date, from one list of plan facts.

Site — `~/Code/metawhisp-site` worktree, branch `feat/paid-tiers` from `origin/main`
- [x] W1 `/account/` + `account.js`: offers, trial flow, explicit buy, stale form guard, dashboard (site 34c6cd6;
      checked in a local preview with a stubbed API and Stripe; real Stripe Elements are seen in R4).
- [x] W2 `/pricing/` and the service pages, ai-context, llms, generator facts, truth gate (site 72b53ff..3d50401;
      build guards green). R4 note: the API's CORS allows only metawhisp.com and staging.metawhisp.pages.dev.

Rollout — each step only on the owner's word
- [ ] R1 Owner: three live prices ($5, $15 a month, $1.99 once) + `trial_will_end` webhook event.
- [ ] R2 Worker deploy, new plans allow-list only.
- [ ] R3 App 1.5.2 via the release coordinator (`READY <sha>`).
- [ ] R4 Live acceptance with real cards and refunds.
- [ ] R5 Site deploy + open to all + legacy offers closed.

## Per-iteration checklist (copy for each item)
- [ ] Re-read CLAUDE.md, SPEC.md, this file
- [ ] RED test(s) written and seen failing
- [ ] GREEN with the least code; existing tests green
- [ ] Corner cases for this item tested
- [ ] Gate: `bash tools/test.sh` (server) / `bash scripts/regression.sh` (app) / guards (site)
- [ ] Codex review (≤3, re-review only P1)
- [ ] Commit; note in TASK-26 and here

## Known risks
- Stripe behaviour not testable in sandbox (owner's decision 15): SetupIntent → PaymentIntent → trialing
  subscription, pending updates and schedules are verified on the first allow-listed live purchases (R4).
- Live Coach audio volume per meeting is unmeasured; the hidden meeting audio ceiling (4×) may need tuning after R4.
