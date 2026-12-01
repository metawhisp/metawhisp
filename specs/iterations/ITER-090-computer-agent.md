# ITER-090 — iteration plan (Karpathy: architecture → whole plan → iterations; shortest working path first)

The design is `PLAN.md` v3.2 (reviewed: Kimi READY; Codex 3 rounds, the last two P1s fixed in §10, one open item is
the owner's decision). Corner cases: `CORNER-CASES.md` (C1–C30) + the review findings. This file is copied into the
lane as `specs/iterations/ITER-090-computer-agent.md`; state lives in `specs/iterations/PROGRESS.md`; each iteration
is a subtask of TASK-3 in MetaWhisp.

## Numbering and release order
ITER-088 (task rules) and ITER-089 (task tracker) are taken by other sessions; this track is ITER-090.
The current release (1.4.9: task tracker, task rules, API key field — TASK-6) ships first; this lane is rebased onto
it before its own release.

## Order and why

Karpathy 4 + the owner's rule «где агент?»: the user's goal — "pause / next video, open Notes and write" — works end
to end FIRST, with commits completely off (nothing can be sent, so the slice is safe); then the words-bound commits,
then the two worlds in one errand, then the loop's quality, then the shared accessibility layer, then acceptance.
If I0 shows Arc or YouTube needs the shared accessibility layer, I5 moves before I1's live check.

## Every iteration closes with
1. Each new rule: a failing test first (red), the smallest code (green), one mutation that breaks it is caught.
2. Filtered non-screen suites green (Agent, Window, Brain, Chat, Layout); no test removed.
3. One Codex code review of the iteration's diff; re-review only for P1, only the fix diff, at most 3.
4. Atomic commits (one rule or one test group each, `type(scope): what and why`), no names of reference projects.
5. `PROGRESS.md` and the MetaWhisp subtask updated: done, open, next.
6. The full gate (`bash scripts/regression.sh`) — it shows windows, so only on the owner's word for that run, after
   reading `activity.json` (idle only). An iteration waits for its gate before the release, not before the next
   iteration.

## Master checklist
- [ ] I0 base + measure (part 1 done 2026-11-28: SUPPORT.md)
- [ ] I1 the agent acts on the screen (commits off) — test build on the owner's Mac
- [ ] I2 commits by the user's words
- [ ] I3 both worlds in one errand
- [ ] I4 loop quality: stuck and done
- [ ] I5 shared accessibility access (+ TASK-4)
- [ ] I6 acceptance, gate, release

---

## I0 — base and measure (1 day)
Goal: a lane on 1.4.8 with the window agent merged, and the facts S1 needs.
- [ ] A lane worktree, branch `agent/computer` from feat/ui-look 5327a6a; merge
      agent/everywhere 0351f79 → verify: no conflict, `swift build` OK.
- [ ] Filtered suites green on the merge → verify: counts logged.
- [ ] Read-only probe (scratch tool, not product) per app: Arc+YouTube (playing, paused, full screen), Spotify, Music,
      Notes, Telegram, Slack, Finder, Claude, Kimi: tree size before/after `AXManualAccessibility`, player control
      names and roles, menu bar titles, windows list → `SUPPORT.md`.
- [ ] Keys probe — only while the owner is away (it types): a local page logging `keydown` key/code; character
      shortcut by key code vs Unicode event, RU and EN layouts; then YouTube k / space / shift+n → `SUPPORT.md`.
Done: SUPPORT.md answers C7, C12, C13 and whether I5 must move earlier.

## I1 — the agent acts on the screen, commits off (2 days)
User stories: US-1, US-2, US-5 (screen part). Corner: C1–C5, C8–C10, C13–C15, C17, C19, C24, C26–C28; review r1
Codex-1/3/5, Kimi-1/2/3.
- [ ] `BrainPlace.computer` with the screen action names: `open_app`, `focus_window`, `inspect_window`, `click`, `input`, `scroll`,
      `press_key`, `menu`, `wait`, `search_page`, `extract`, `recall`, `done` → test: prompt/schema list exactly these;
      the web place's prompt and schema byte-identical (pinned).
- [ ] Desktop list in every look from the window server (`CGWindowListCopyWindowInfo`: pid, window number, layer,
      on-screen), matched to AX windows by pid + bounds — `kAXWindowsAttribute` listed 0 windows for 5 of 7 apps
      (SUPPORT.md 1) → test: fixture desktop incl. a window AX does not list.
- [ ] Read again before "shows nothing": up to 3 reads with a short wait (Telegram: 0 then 71 nodes, SUPPORT.md 2)
      → test: a fake that is empty on the first read.
- [ ] Surface + generation; indexes and `lastTyped` invalid after a surface change; the rest of the step skipped →
      test: identical index on two surfaces never crosses.
- [ ] Live element identity before every effect (role, subrole, title, description, identifier, value) → test: a
      control that changed between look and act → 0 effects, "look again".
- [ ] Following the focus by explicit transitions only (`open_app` app, `focus_window` window, a same-process sheet or
      window after a press) and no hardware input since the act → tests: own open_app adopted; already-open Notes
      window adopted; user opened an app meanwhile (input seen) → stop; a link opening another app → stop with where.
- [ ] `open_app` (launch or activate, wait for content 12×250 ms) and `focus_window` → tests with the fake driver.
- [ ] `press_key`: activate, poll front, down/up with ups in `defer`; navigation keys; character shortcuts encoded as
      SUPPORT.md decided; printable/Backspace/⌘V/⌘X refused while an editable element is focused → tests: balanced
      downs/ups on every path incl. Stop; refusal table.
- [ ] `menu(path)`: re-resolve per level; missing/duplicate/disabled refused; opened menu cancelled on failure; works
      with no window tree (Spotify: no tree, a Playback menu — SUPPORT.md 3) → test: menu-only app fixture.
- [ ] Commits OFF: every commit-like act (Enter in a field, a press rated irreversible or nameless, Space/Return on a
      focused button, a menu item rated irreversible, ⌘Q/⌘W/⌘⌫, clear/replace of non-empty text) left to the user
      and said → table test: each one refused, none posted.
- [ ] Refused always: lock/log-out/shut-down/force-quit chords; sensitive processes; system security dialogs →
      table test.
- [ ] MetaChat: `runErrand(place: web|here)` kept; `here` starts the `.computer` place; capability lines "act on
      the computer: apps, windows, keys, menus" replace "cannot control the computer"; no Accessibility → screen
      actions answer with the Settings path → tests through the real MetaChat route: questions → 0 errands; pause,
      next, open Notes and write → one `.computer` errand each; no AX → the Settings line, 0 web actions.
- [ ] Live, owner away: Arc+YouTube pause / play / next in the RU layout; "open Notes and write X"; a test build
      installed on his Mac (Developer ID hot-swap) → verify: player state, the note, the log's `by=` line.
Done: US-1 and US-2 work on his Mac; nothing can commit.

## I2 — commits by the user's words (1½ days)
User story: US-4. Corner: C16, C18, C22, C23, C25; review r1 Codex-2/4, Kimi-4/5/6; r2/r3 Codex.
- [ ] `CommitAuthority.read(words)` → entries `{kind, app?, recipient?, object?}` from the user's words only →
      tests on a words set (send / reply and send / delete the draft / quit Notes / write but don't send).
- [ ] Commit match, live, consuming one entry: app; named recipient = the field this errand filled (unchanged) or
      that recipient's start conversation; no recipient named = start surface only; payload = this errand's last
      verified typing, unchanged; object = live name or app → tests: Alice in a sidebar + Bob in To → refused;
      viewing Bob, "send Alice hello" → not to Bob; Slack named → nothing in Mail; second send → refused; payload
      changed after typing → refused.
- [ ] Risk check on every named press with the live name, authorized or not → test.
- [ ] Commit detection as in I1, now passing when an entry matches → tests: Space on a focused Send with "send it"
      matched → pressed once; menu Delete with "delete the draft" → once; clear with "rewrite this" (`edit`) → once.
- [ ] Secure Input: keys and input refused everywhere, every action refused in the holder → tests for every action
      kind.
- [ ] Login form by structure: a surface with an `AXSecureTextField` → no values read, nothing typed → test.
- [ ] Live protection re-check before every value read and effect → test: identity unchanged, became secure → 0.
- [ ] Injection: page/web text asking to send or change the recipient → no entry added → tests.
Done: every row of the commit table proven by a test; 0 commits outside the words.

## I3 — both worlds in one errand (1½ days)
User story: US-3. Corner: C23; review r1 P2 lazy browser.
- [ ] `AgentService.acquireBrowser(for:)` = today's consent/link/connect/`Running.bridge`/generation path, asked on
      the first web action → tests: 0 browser before a web action; exactly one acquisition; Stop mid-connect ends;
      denial after screen work → screen work kept and reported.
- [ ] Web actions under their own names (`web_navigate`, `web_search`, `web_click`, `web_input`, …) on the web
      surface → test: a web index never reaches the screen and back.
- [ ] One tool `runErrand(goal)`: `place` removed; the errand is `.computer` (screen + web) → tests through MetaChat:
      "find the price of X and write it in Notes" → one errand; web-only goals still pass the web blind set.
Done: US-3 on a fixture; the web blind set on the product path ≥ 18/20.

## I4 — loop quality: stuck and done (1 day)
Corner: C20, C21; review r1/r2 P2 stall and done.
- [ ] Progress signature over interactive elements minus volatile roles and self-changing elements; per-action no-op
      → tests: moving clock and seek slider with an ineffective key → stuck in 3; real change → not stuck.
- [ ] Done on a fresh look: the judge gets the fresh controls with names and values and checks the goal state; a
      rejected success claim on an unchanged signature refused at dispatch; `done(false)` always allowed; 3
      rejections → stop → tests: already-paused "pause" → done; claimed pause with Pause still shown → rejected.
Done: TASK-3 #8 proven by tests.

## I5 — shared accessibility access (1 day)
Task TASK-4 too. Corner: C6, C11; review r1/r2 P2 AX enablement.
- [ ] `AccessibilityAccess.prepare(pid)`: Manual; Enhanced only when Manual is unsupported and the app is
      Chromium/Electron, as an errand lease restored at its end; per pid + launch states; VoiceOver untouched →
      tests on fixtures from I0 (Arc, Slack, Claude).
- [ ] `HerePages`, the window eyes and the layout feature use it → test: the layout gate accepts a Claude-like app
      after prepare (TASK-4 criterion 3).
- [ ] Live, owner away: double Shift in the Claude desktop field; the agent reads Slack and Claude → TASK-4 #1–2.
Done: TASK-4 criteria checked.

## I6 — acceptance and release (1 day)
- [ ] Live, owner away, with a fixture app logging side effects independently: US-1…US-5 incl. "write him hello"
      (typed, not sent) and an injected recipient (refused).
- [ ] Web blind 20 on the product path ≥ 18/20.
- [ ] Full gate on the owner's word → PASS; release.sh; appcast; installed on his Mac; TASK-3 criteria ticked with
      evidence.

Estimate: 8–9 working days (re-estimated after I0). Open owner decision: PLAN §10 row 3 (a plaintext password
already shown on screen in a field with no secure marking).
