# TASK-26 — two paid plans: Transcription $5/mo and Full $15/mo

Owner decisions: 17, grilled 2026-12-02, recorded in MetaWhisp TASK-26 notes (source of truth) and
`metawhisp-research/briefs/TASK-26/MAP.md` (map of today's code). This spec turns them into work.

## The plans

| | Free | Transcription · $5/mo | Full · $15/mo | Legacy Pro (existing subs only) |
|---|---|---|---|---|
| Local dictation on the Mac, offline, no account | yes | yes | yes | yes |
| Cloud dictation (mic → text) | — | 1,200 counted min/period | 1,200 counted min/period | 5,400 min/period, shared with meetings |
| Meetings (cloud transcript, recap, tasks, Live Coach) | — | — | 1,200 min/period, by real length, once | in the shared 5,400 |
| AI: Structured/Target, translation, MetaChat, memory, summaries, TTS, hints, agent | — | — | up to $3.00 provider cost/period | up to $3.00 provider cost/period |
| Trial | — | — | 7 days for $1.99, once per account and per card; quarter limits: 300 / 300 / $0.75 | — |

- Counted minute: `max(10 s, audio length)` per dictation request (Groq bills a 10 s minimum).
- A period is the paid Stripe period of the subscription (trial: the trial). Legacy keeps today's anniversary period.
- When cloud dictation runs out, dictation continues on the Mac until the reset date, with one notice.
- When meeting minutes run out, the recording is kept; no cloud transcript or recap until the reset date.
- Upgrade $5 → $15: now, the prorated difference is charged; meeting minutes and AI for the rest of the period are
  prorated to the remaining days. Downgrade $15 → $5: from the next period; switching back before then costs nothing.
- New buyers: monthly only. $7.77/mo and $30/yr are closed to new buyers; existing subscriptions renew as they are.
- Email 3 days before the first $15 charge after a trial, with a cancel link.

## Protection (decision 4) — the rules every layer keeps

1. The server counts what it sees: audio seconds it received, provider cost it was billed. A client flag
   (`count_usage=false`) or a client booking (`POST /api/usage`) never lowers what is counted.
2. Every counter is reserved atomically before the provider call (the existing `quota_holds` pattern), released
   when the provider did not run, kept when the outcome is unknown. Store unavailable → 503, no provider call.
3. The plan is checked on every `/api/pro/*` route before any provider call. Transcription plan → only
   dictation-class `/api/pro/transcribe`; everything else answers 403 `plan_required`.
4. A key shared or stolen costs at most the plan's ceilings. Unknown model price → no paid call.
5. Payment only after sign-in; checkout attempts per account per day are capped; a full refund cuts access (exists).

## User stories

- **US1 Free.** As a Free user I dictate on my Mac offline, signed out. *Done when* local dictation makes no request
  to api.metawhisp.com and needs no account.
- **US2 $5 dictation.** As a $5 subscriber my dictation goes to the cloud up to 1,200 counted minutes, then continues
  on the Mac with one notice. *Done when* the 1,200th minute is the last cloud one, the next dictation is local, and
  the counter resets on the paid renewal.
- **US3 $5 boundary.** As a $5 subscriber, a $15 feature shows a lock and one "Upgrade to $15" button. *Done when*
  the app does not call premium routes on $5 and the server answers 403 `plan_required` to a direct call, before
  any provider.
- **US4 $15.** As a $15 subscriber I get every paid feature, 1,200 dictation minutes, 1,200 meeting minutes by real
  length once, and AI up to the ceiling; Settings shows what is left and the reset date.
- **US5 Trial.** As a new customer I start $15 with 7 days for $1.99. *Done when* my card is checked before any
  charge, a second trial on the same account or card is refused without a charge, the trial has quarter limits, and
  an email arrives 3 days before the $15 charge.
- **US6 Change plan.** As a $5 subscriber I upgrade now and pay the prorated difference; as a $15 subscriber I
  downgrade from the next period; switching back before then costs nothing. *Done when* no path charges twice.
- **US7 Legacy.** As an existing Pro subscriber I keep my price and 5,400 shared minutes, get every $15 feature and
  the same protection.
- **US8 Owner.** As the owner, a modified app or a shared key cannot cost more than the plan ceilings.
- **US9 Site = app.** The pricing page, account page and app show the same plans, prices, limits and periods.

## Design

### Server (`~/Code/metawhisp-api`, branch `feat/paid-tiers` from `main`)

- **Offers.** `transcription` and `full` (monthly, USD) map to new bindings `STRIPE_TRANSCRIPTION_PRICE`,
  `STRIPE_FULL_PRICE`, `STRIPE_TRIAL_FEE_PRICE` (one-time $1.99). Unknown offer → 400 before Stripe. `monthly` and
  `annual` stay accepted while `LEGACY_OFFERS` is on (today's site), then close. New offers open only for
  accounts in `NEW_PLANS_ALLOW` (comma list of account ids, or `all`).
- **Entitlement from what was paid.** `licenses.plan` ∈ `pro` (legacy), `transcription`, `full`; additive columns
  `stripe_price_id`, `paid_period_start_ms`, `paid_period_end_ms`, `trial_end_ms`. Written only from Stripe: the
  paid invoice's subscription line (price → plan, line period → paid period), the trial (status `trialing` with its
  paid trial fee). Idempotent: a replayed or late event never moves the period back or revives a refunded one.
  Access = active licence AND now < paid period end (new plans); legacy keeps today's rule. `past_due` gives no new
  period for new plans.
- **One contract for clients.** `/api/auth/session`, `/api/subscription/status`, `GET /api/usage` add `plan`
  (`free|transcription|full|legacy`), `trial`, `period_end`, and per bucket `{used, limit}` for `dictation`,
  `meetings`, `ai` (percent). Old fields stay for 1.5.0 and older.
- **Route gate.** One function maps a request to the capability it needs (`cloud_dictation` or `full`) and runs
  after `validateProLicense`, before any provider, on every `PRO_ROUTES` entry. Meeting-class transcribe (meeting
  id, `count_usage=false`, or audio > 600 s) needs `full` (legacy has it).
- **Monthly counters.** Generalise `reserveDaily` to a period key: buckets `dictation_s`, `meeting_s`,
  `meeting_audio_s` (hidden), `ai_micro_usd`, `legacy_min`. Caps from the plan (trial = quarter; upgrade = prorated
  for the current period). `license_caps` overrides still apply.
  - Dictation: reserve `max(10, seconds)` before Groq; release on provider failure.
  - Meetings: new clients send `meeting_id` (UUID, bound to the licence on first use) and the chunk's `start`/`end`
    on the meeting timeline. The visible counter grows by the meeting's high-water mark (`max(end)`), so both
    channels, live passes, the final pass and retries count once. The hidden `meeting_audio_s` ceiling is 4× the
    meeting cap and stops a client that lies about offsets. Old clients (no meeting id): meeting audio counts
    half its seconds (two channels).
  - `POST /api/usage` stops adding minutes (kept as 200 for old clients).
  - AI: before each provider attempt reserve the attempt's maximum cost (prompt estimate + `max_tokens` at the
    model's `API_PRICES`); settle to the metered cost; unknown price → refuse. Covers process, advice (stream),
    gate, vision, chat-with-tools, tts, embed, agent, decisions. Existing daily caps on agent/decisions stay.
- **Checkout v2.**
  - `$5` and `$15` without trial: today's path (subscription `default_incomplete`, client confirms the invoice's
    PaymentIntent), with the offer's price.
  - `$15` with trial (account never subscribed): SetupIntent first (card saved, no charge) → server reads the
    PaymentMethod's `card.fingerprint` (the ConfirmationToken preview has no fingerprint — Stripe docs, checked
    2026-12-02) → fingerprint already in `trial_cards` → 409 `trial_card_used`, no charge, offer $15 now → otherwise
    the fingerprint hash + account are taken in `trial_cards` and one subscription is made: `trial_period_days=7`, the
    $1.99 as `add_invoice_items` on its first invoice, the card as default, `payment_behavior=error_if_incomplete`,
    `off_session=true` (owner, 2026-12-02, after Codex review 3: one Stripe object, no separate $1.99 payment).
    Refused card → nothing is made, 402, the claim is released. A bank that asks to confirm the charge itself → 402
    `authentication_required` (Stripe: `error_if_incomplete` takes no 3DS), use another card or the $15 plan.
    Unknown outcome → found by its mark in Stripe; the claim lasts a day from the last try.
  - Attempts per account per day capped (daily quota pattern). Free sign-in creates no Stripe object.
- **Change plan.** Upgrade: `POST /v1/subscriptions/{id}` new price, `proration_behavior=always_invoice`,
  `payment_behavior=pending_if_incomplete` (applies only once paid; Stripe docs checked 2026-12-02). Downgrade:
  subscription schedule from the subscription, phase 2 = $5 from `current_period_end`, phase `proration_behavior=none`;
  cancel the downgrade = release the schedule. Entitlement follows the paid line, so the plan changes when Stripe's
  invoice is paid. No plan changes during a trial (cancel instead).
- **Trial reminder.** `customer.subscription.trial_will_end` (default 3 days before; sent at once for shorter
  trials) → one email through the existing mail sender with the portal link; idempotent per subscription.
- **Refunds.** Existing rules; a full refund of the $1.99 made while the trial lasts cancels the trial subscription for
  good, whatever its state by then; one made after it leaves the paid month on.

### Mac app (this worktree, branch from `release/1.5.0`; released by the release coordinator in 1.5.2)

- `LicenseService` decodes `plan`, trial, period end and buckets; a pure `Entitlement` value answers
  `cloudDictation` and `fullAccess` (legacy = both). Every premium gate that reads `isPro` today moves to
  `fullAccess`; cloud dictation reads `cloudDictation`. `ProCloudDefault` turns on AI modes only with `fullAccess`.
- Meeting chunks (final and live) carry `meeting_id`, `start`, `end`. The client goes on sending meeting minutes until
  the new server has run a while: the old one counts by them, the new one ignores them.
- On $5 the screen is not read and calls are not watched (owner, 2026-12-02), unless the user has a key of their own
  that works for them (owner, 2026-12-03, "Нет, только рабочий" — not any provider's): the chosen text provider's opens
  both, the chosen transcription provider's opens calls only. The user's switches are kept and work again with $15 or
  with such a key.
- Server answers: 429 `dictation_limit` → this recording is transcribed on the Mac and the engine stays local until
  the reset date (local model fetched ahead when cloud minutes run low); 429 `meeting_limit` → recording kept,
  message; 403 `plan_required` → lock + "Upgrade to $15".
- Paywall (onboarding screen 4, Settings → Account): two cards, $5 "Cloud dictation" and highlighted $15 "Everything"
  with "7 days for $1.99"; equal "Stay on Free". Settings → Account shows plan, trial end, usage per bucket, reset
  date. One list of plan facts feeds both screens.

### Site (`~/Code/metawhisp-site`, branch `feat/paid-tiers` from `origin/main`)

- `/account/` + `account.js`: two offers, trial flow (setup → trial, one call; a new setup per try), explicit buy button only, stale form
  disabled while a request is in flight, dashboard with plan, trial, usage, change plan, manage subscription.
- `/pricing/` (cards, comparison, FAQ, JSON-LD offers), home pricing block, `ai-context`, features pages with prices,
  `/download/` JSON-LD, `/privacy/` limit wording, `llms.txt` + `build-llms-full.py`, `daily-publish.py` facts,
  `truth_gate.py`. Blog posts → TASK-32.

## Rollout — every step outward only on the owner's word

1. Owner creates the three live Stripe prices and adds `customer.subscription.trial_will_end` to the webhook
   (instructions from me; the live secret key lives only in the Worker).
2. Worker deploy via `tools/deploy.sh` with additive D1 migrations, new plans closed except the allow-list, legacy
   offers on. Live check: legacy users unaffected, new routes answer.
3. App 1.5.2 through the release coordinator (`READY <sha>` in TASK-26 notes).
4. Live acceptance on allow-listed accounts with real cards: $5, trial $1.99 (+ end the trial early), upgrade,
   downgrade, cancel, full refund; record each in TASK-26.
5. Site deploy and `NEW_PLANS_ALLOW=all`, `LEGACY_OFFERS=off` together.
Rollback: close new offers on the Worker; paid subscriptions keep their access.

## Corner cases (tested after every iteration where they apply)

- Two requests at 1,199.9 dictation minutes in parallel → at most one passes.
- Provider fails on every attempt → reservation released; timeout with unknown outcome → kept.
- Same meeting chunk retried, live + final passes, both channels → counted once (high-water mark).
- Meeting id from another licence → refused. Offsets that go backwards or exceed the audio → refused or capped.
- Request crossing the renewal → counted in the period it arrived; nothing counted twice.
- Webhook replayed, out of order, late invoice → same plan and period; refunded period never revived.
- Full refund → access off; partial refund → stays (existing rule); trial fee refunded → trial cancelled.
- Downgrade scheduled then upgrade back → schedule released, no charge. Upgrade payment fails → stays on $5.
- Trial cancelled → access until trial end, no $15 charge. $15 charge after trial fails → no new period.
- Card already used for a trial → no charge, $15 offered. Account with any earlier subscription → no trial.
- Account switch on the Mac → plan and counters of the new account only.
- 1.5.0 app with a $5 plan → premium routes 403 with a readable message (sales open only after 1.5.2).
- D1 unavailable → 503 and no provider call; dictation falls back to the Mac.
- Cloud dictation limit with no local model on disk → recording kept, model download starts, one notice.
- Free sign-in on the site → zero Stripe objects.
- Legacy annual subscriber → monthly anniversary reset as today.

## Verification

- Server: TDD in `test/*.mjs` (mocked Stripe and providers, `d1.mjs` real SQLite), `bash tools/test.sh` green.
- App: XCTest red → green per item; `bash scripts/regression.sh` PASS at the end of each app iteration.
- Site: `node --check src/js/account.js`, fixture tests for checkout states, `scripts/build-guards.sh` on a git export.
- Codex review per iteration (max 3, re-review only on P1).
- Live: step 4 above, real money with refunds (owner's decision 15).
