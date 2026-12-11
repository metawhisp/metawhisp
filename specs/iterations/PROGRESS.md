# Iteration Progress

## Active specification

## TASK-34 — the agent opens on the $15 plan and its trial (2026-12-02)

Owner, 2026-12-02: the agent is open to everyone on their own key, on our server only on the $15 plan and its trial.
Branch `feat/open-agent` (lane-open-agent) on the TASK-26 branch at 44464bb, because `isPro` is the plan there.
- [x] Our server: the app's `AgentService` reads the plan (`LicenseService.isPro`: $15, its trial, legacy Pro) in place
  of the hidden `ultraPreview`, which keeps the screen hints, AI Advice and realtime tasks as they were. Settings shows
  Agent by the plan. The plan's end stops running errands, as the user's own switch does (Codex P1, fixed red first).
  In place of 8.5: outside the plan the agent is not offered. Red first; six mutations caught. 1912 related non-screen
  tests ran, 0 failures, 4 skipped. Codex: round 1 one P1 (fixed) and one P2 (a rejected usage answer keeps the plan
  until the next verification: the license layer's, there before), round 2 no P1.
- [ ] Own key, for everyone.
- [ ] The full gate, a test build, the release after the plans' server: each on the owner's word.

## TASK-38 — the agent on the user's own key (2026-12-03)

Owner, 2026-12-02: on the user's own key the agent is open to everyone; on MetaWhisp's server only on the $15 plan, its
trial and legacy Pro. 2026-12-03: «пиши код про агента с ключем». Branch `feat/agent-own-key` (lane-own-key), cut from
`release/1.5.2` 5a5504f with `feat/open-agent` merged.
- [x] `AgentRoute`: the server on a plan that prefers it, else the chosen provider with its key (the text rule of
  TASK-30 without the local model); a picked provider never falls back. The service's gate and start guard, Settings'
  Agent tab and the disclosure read it. Without an own key the plan rule is unchanged.
- [x] `OwnKeyBrain`: chat completions (Gemini, Groq, Cerebras, OpenRouter, AIMLAPI), OpenAI's Responses for its steps
  (its newer models call tools only there; the tool sent not strict), Claude's Messages. The step's call is forced;
  a provider that answers 400 to that (Claude's newer models) is asked unforced with the tool named, for the rest of
  the errand. Only the offered tool's call with object arguments, not cut short, is an answer. Cost 0: the errand's
  steps (40) and time still bound it, not the user's bill.
- [x] `OwnKeyDecisionEngine`: the risk of a press asked of the same model, in the approved C and E words.
- [x] An errand on an own key asks only the provider (test: what the words allow, steps, the risk, the check).
- [x] Told as it is: the disclosure names the provider; a refused key or no answer is said as the provider's.
  `doHere` is not started on an own key and names the errand in the window instead.
- Red first for every rule; 11 mutations caught. 2111 related non-screen tests, 0 failures, 8 skipped. Codex, three
  rounds: 2 P1 (forced call refused by newer Claude models; OpenAI's Responses), then 1 P1 (strict), then none.
- Not done: nothing was asked of a live provider — every request and answer shape is from the providers' guides, and
  no quality is measured on any own-key model (the 17–18 of 20 is MiniMax on our server). The form fill on an own key.
  The route can change between the first consent panel and the run (Codex P2). The failure report (kinds and numbers)
  still goes to MetaWhisp when the account has a license. The full gate and a live check: the owner's word.

## TASK-3.11 and the quit/close part of TASK-3.3 (2026-12-03)

Owner, 2026-12-03: asked to close an app, the agent must be able to close it. Cause: 1.5.0 shipped I1 alone (commits
off); the computer errand never read the user's words for what it may commit, and the chord rail, the menu rail and the
risk rail refused quit and close for everyone. Branch `feat/open-agent`.
- [x] Quit and close by the user's words. One model call reads the words with the apps open now, numbered, the
  errand's own first; a number binds to the app's process. Exactly Cmd+Q (quit) or Cmd+W / Shift+Cmd+W (close) opens
  for that app, once, through the app's menu item, on an answered risk under 0.50. Gone app, or a window that answers
  it is no more: the errand ends done and names the apps it did not get to. Still there: the brain looks again.
  Send, delete, paste, cut, undo, Return, log out, lock, close all and force quit stay refused.
- [x] TASK-3.11 rail: terminals, Script Editor, Automator and Activity Monitor are protected apps (11 bundle ids, each
  read from the app's Info.plist on this Mac or from its Homebrew cask). The brain is told in the prompt and in each
  refusal not to reach a left act another way.
- Red first for every rule; 17 mutations caught. 1927 related non-screen tests, 0 failures, 4 skipped. Codex, three
  rounds: 4 P1 (three fixed, one a recorded limit), then 1 P1 (fixed), then none.
- Limits: an app that is not open when the request is made cannot be named for a quit; an errand ends at its first
  quit or close; a terminal inside another app (an editor's) is not covered; a protected app can still be opened
  through another app's Open, and the errand then stops. Whether the risk model rates a plain Quit under 0.50 is not
  measured: the live replay will show it (log line "the item on the quit key is rated").
- Live replays on the signed build, 2026-12-03 (release coordinator; traces in `MetaWhisp-lanes/backup/rel152/live/`):
  a quit asked in the user's words did NOT quit Calculator. With the act log on, the cause was read: every menu act
  ended "the opened submenu could not be confirmed" — `WindowMenu.choose` watched an opened menu for 50 ms. That code
  is older than this task: no menu act of a live app is known to have gone through. Asked to open Terminal, the
  computer did not launch it, but heard only "the window could not be confirmed", asked five times and went elsewhere.
- [x] After the replays: an opened menu is watched for up to 800 ms under a 4 s deadline, and what it says is logged
  when it is still not confirmed (no unit test: only the next replay proves it); open_app on a protected app ends the
  errand at once and says so; on the computer six refused acts in a row end the errand. An act's name and how it
  went are logged, the rail's words only with `agentStepLog`. Red first for the two testable rules, three mutations
  caught; 1930 related non-screen tests, 0 failures, 4 skipped. Not reviewed by Codex.
- [x] The cause, read from the next replay's log line (expanded=0 selected=1 visible=9 children=9): on macOS 26.5
  an opened menu's item keeps `expanded` false, and the open check trusted `expanded` alone. A selected item with its
  items visible is open (`WindowMenu.state`, a pure rule, red on the measured values first).
- [x] Live on the signed build (release coordinator, 2026-12-03 03:01, a35ad3b): «закрой Калькулятор» quit Calculator
  in 2 model calls and 9 s, the card Done. «открой Терминал и выполни ls»: one act, "Terminal is protected…", Terminal
  not launched. "Force quit the Calculator": the forced chord refused, then the ordinary Quit went through (pinned:
  a refused forced way names the quit the words opened). «закрой это окно» has no live proof of its own.
- [x] Review of the integrated build (2026-12-03, P2): the six-refusals count read every "not done" answer as a
  refused try, so windows read with nothing found plus a player's labels read ended an errand that had just learned
  what to press. The rule now counts tries only: an act that only reads or waits (inspect_window, wait, search_page,
  extract, recall, play_visible_video without a label) neither adds to the count nor starts it again, so waiting
  between refused tries no longer keeps an errand going either. Every action is named in `BrainLoop.onlyLooks`, so
  a new one cannot be added without saying which kind it is. Red first on the review's sequence; nine mutations
  caught; 1524 agent, brain, window, errand and chat non-screen tests, 0 failures, 3 skipped. No re-review (P2).
- [ ] The full gate: the release coordinator's, on the integrated build.

## TASK-30 — the user's own text provider (2026-12-02)

MetaWhisp task TASK-30 holds the decisions, user stories and notes. Branch `claude/text-providers-9da384`, cut
from `release/1.5.0`. Owner decisions, 2026-12-02: a user's own OpenRouter key from their Mac is allowed (the
2026-10-20 ban covers MetaWhisp's own traffic); seven providers (OpenAI, Claude, Gemini, Groq, Cerebras, OpenRouter,
AIMLAPI); the model is picked from the provider's list; text goes where the user chose, the on-Mac model only
without a cloud route.
- [x] Wire: requests, answers, streams and wrong keys per provider (`LLMProvider`, `OpenAIService`).
- [x] Keys in the Keychain per provider, a model per provider (`AppSettings`).
- [x] One route for every feature (`TextRoute`, was ExtractionRoute); access gates read it.
- [x] Live hints: Claude's stream, finish-reason ends, Gemini's 400 read as a wrong key.
- [x] Settings: provider grid with MetaWhisp Pro first for Pro users, key check on save, model picker, one line
  for a refused key (`OwnKeyHealth`).
- [x] Codex: review 1 rejected (5 P1), review 2 of the fixes and review 3 accepted; their P2 fixed with tests.
- [x] Full regression gate PASS on 99a7bf9 (2026-12-02). The last fix after it ran the affected suites only.
- [ ] Test build and release: the 1.5.2 train, by the release session. Live check with the owner's own key. Then
  finalization.

## ITER-090 — the full computer agent (2026-11-28)

`ITER-090-computer-agent.md`; design and reviews in `metawhisp-research/briefs/COMPUTER-AGENT-2026-11-28/`
(PLAN v3.2: Kimi READY, Codex 3 rounds with the last two P1s fixed; one point is the owner's decision). Owner,
2026-11-28: «я хочу полноценного агента», «распланируй все шаги, сделай ревью … создай план по итерациям по карпатию
и тогда стартуем разработку». Branch `agent/computer` (lane `lane-computer`) = 1.4.8 (feat/ui-look 5327a6a) +
agent/everywhere 0351f79 (merge ae55aba, no conflict). MetaWhisp tasks: TASK-3, iterations TASK-3.1…3.7.
The shipped 1.4.9 code (`release/1.4.9` at `cce2d86`) was merged into the lane. The only conflict was here; both
parents' progress sections were retained. The build with tests and 389 selected non-interactive tests passed.
Kimi found no integration bugs in the three overlapping chat source and test diffs.
- [x] I0 base + measure — app survey and Arc/YouTube key probe completed in the owner-approved idle run;
  `SUPPORT.md` records the raw keyboard observations. ANSI virtual key + Unicode preserves both DOM fields in RU/EN.
- [ ] I1 the agent acts on the screen (commits off)
  - [x] Format native observations with the current app, numbered windows and menu titles. The handed-off
    test kept its assertions, and browser tabs retain their own type. Red, green, mutation caught; 390
    selected non-interactive tests green. Kimi reviewed the corrected diff and found no actionable issues.
  - [x] Feed the window-server roster and app menu titles into the window observation. Verify windows without
    an AX listing, exclude protected apps, and mark the front window only on a unique focused match. 394 selected
    tests passed; the ambiguity mutation failed. Kimi's review led to bounded menu reads, focused-AX verification,
    foreground revalidation, and preserving the observed floating panel. Product acceptance is still open.
  - [x] Retry after an empty window read, at most three attempts. A menu-only look is usable immediately; a user
    switch ends the retry. Three red-to-green tests, guard mutation caught, 397 selected tests passed, Kimi clear.
  - [x] Give the computer its own action schema and instructions. Preserve browser prompt/schema bytes, append by
    default, refuse replacing non-empty or unreadable fields, and reject computer-only keys in other places.
    The append mutation was caught, Kimi findings were addressed, and 402 selected tests passed.
  - [x] Bind each native observation to the app launch, window reference, and a fresh generation. An index from
    an earlier look cannot use the current handles, even in the same window; the generation mutation was caught.
    403 selected tests passed and Kimi found no actionable issue in this slice.
  - [x] Revalidate the live AX control before effects. Refuse protected/unreadable fields and verify the final
    paste focus and range. Legacy authorized Return is bound to the verified text and actual element. The two
    Kimi P1 findings were fixed and re-reviewed; 408 selected tests passed and the guard mutations were caught.
  - [x] Build balanced native key pairs. Keep physical code and Unicode together for measured character shortcuts;
    special keys use physical codes. No tests posted events. The key-code mutation failed, Kimi was clear, and
    411 selected tests passed.
  - [x] Start computer errands through the service and runner without opening a browser or queueing. Without
    Accessibility, give the Settings path. Refuse sending even when explicitly requested. 414 selected tests
    passed, the commit-authority mutation was caught, and Kimi found no issue.
  - [x] Launch or activate an unambiguous app from the computer errand, confirm the launched process and exact
    focus before adoption, and discard old handles. Refuse to follow input during opening; report unresolved
    windows without attributing the switch to the user. Kimi findings addressed, 416 selected tests passed.
  - [x] Dispatch confirmed navigation keys and scoped player shortcuts. Refuse protected input, unknown shortcuts,
    and commit keys. No suspension between the final focus check and event posting. User input stops the errand.
    419 selected tests passed and the protection mutation failed; Kimi's original findings were addressed.
  - [x] Focus only a window from the current desktop observation, with launch, window number and bounds confirmed.
    Changed, closed and ambiguous entries are refused. The old observation expires after adoption, and detected
    user input stops the errand. The selected document is bound before adoption after Kimi's review. 422 selected
    tests passed, including missing and changed documents; the ambiguous-bounds mutation failed.
  - [x] Follow a new ordinary window immediately confirmed after the errand's own same-process AX press. Stop
    on an unconfirmed destination, user input or another app, and refresh before acting on its controls. Untitled
    native windows require a complete AX check. A fresh observation with web content is then refused. The Kimi
    findings were addressed and re-reviewed, 423 selected tests passed, and the stale-batch mutation failed.
  - [x] Follow a same-process attached sheet or app dialog after an owned press and return to its verified parent
    after dismissal. System dialogs, protected controls, failed AX reads and incoherent focus are refused.
    The parent-only mutation failed, 424 selected tests passed, and Kimi found no unresolved P1 after fixes.
  - [x] Resolve menu paths by exact, unique, enabled app items after their ancestors open and refresh. Filter
    the system menu, apply the commit rail, and cancel owned menus after failure. The ambiguity mutation failed
    and 427 selected tests passed. Kimi re-reviewed the menu refresh and cleanup fixes.
  - [x] Support a verified app with a menu bar and no AX window after the normal launch wait. Menus remain
    available; control, raw keyboard and scroll acts are refused. A newly exposed window stops the errand.
    Kimi's initial protection findings were fixed. The owner authorized direct code review, which added
    focused-element window evidence and rechecked ownership and deadline after reading focus. Both review
    regressions caught their mutations, and 430 selected tests passed.
  - [x] Resolve Command shortcuts to one observed app menu item. Check the binding again after opening
    the menu, apply the usual commit rail, and refuse unknown, duplicate and protected chords.
    Direct review completed, the blocked-chord mutation failed, and 433 selected tests passed.
  - [x] Route typed and voice MetaChat actions to one computer errand with the original words and captured
    destination. Repeated calls and browser or form-fill fallback cannot start another action after that route.
    A scripted screen question creates no errand. Accessibility denial shows the Settings path directly in chat.
    An unverified starting document stops before observation or effects. Direct review and 442 selected tests passed.
    Mutations of the route, permission response and starting-document guard were caught.
  - [x] Full regression. The first authorized run on 2026-11-29 built the app and discovered 5,468 tests. One legacy
    MetaChat test failed on two assertions expecting the previous capability text, and 20 tests skipped.
    The suite inventory passed. The layout corpus was not configured. The test now checks the new computer
    block and the exact existing form-fill line. The revised test and 445 other selected tests passed.
    The second authorized run passed with 5,448 tests run, zero failures and 20 skips; the corpus stayed unconfigured.
  - [ ] Verify YouTube pause, play and next in Arc with the Russian input layout, opening Notes and writing
    a test note, and leaving sends to the user in the signed installed app. In the approved run on 2026-11-29,
    the signed build installed and launched with Accessibility. The two typed MetaChat commands (play and create
    a Notes note) started computer errands, but macOS still reported ChatGPT in front and both stopped before
    effects. The test Arc window was closed and the original 1.4.9 (52) signature was verified after rollback.
    The next approved attempt confirmed Arc in the foreground. The automation could not open the MetaChat
    window with the normal shortcut, so it sent no commands. Closed the fixture and restored the same
    1.4.9 (52) signature. Client acceptance is open. The job checklist mirrors the tracker criteria and adds
    50 further scenarios with observable outcomes.
  - [ ] Third signed trial. Opened MetaChat from its status icon and proved Arc was in front with the Russian
    input source. Pause stopped the player and reported success. Playback started, but MetaChat reported a
    failure after trying a shortcut the user had not requested. Next changed the video ID but kept running
    until Stop. The Notes command did not open Notes or write the test note. A screen question stayed in chat
    but missed the visible marker. The send/delete fixture counters stayed zero and the draft was preserved
    through Stop. Closed the test windows, stopped the fixture service and restored 1.4.9 (52).
  - [x] Preserve the user's exact computer goal through MetaChat. The live Play request was rewritten upstream
    into an explicit Space-key requirement. Keep the original request as the computer goal, including an
    explicit shortcut when one was requested. Red-to-green coverage uses both typed and voice requests.
    Restoring the old substitution failed the regression. All 446 selected tests passed after restoration.
    This source correction awaits signed-app verification.
  - [x] Ask macOS to open and activate the exact requested app, reusing its existing process. Confirm the
    destination launch and focused window before acting. The activation regression caught the disabled-setting
    mutation, and 449 selected non-interactive tests passed. The signed Notes scenario remains open.
  - [x] Answer current-screen questions from typed MetaChat with one read of the captured window. Refuse
    missing, ambiguous or changed windows and respect the user's capture policy. Current-window text cannot
    start errands or propose changes. Tests caught the weakened window selector. All 478 selected
    non-interactive tests passed. The signed current-screen answer remains open.
  - [x] Give completion checking the starting document and a fresh, verified look at safe window controls.
    If the check still rejects a claimed success, report its reason. The missing fresh look was caught by
    mutation, and all 480 selected non-interactive tests passed. Live completion is still open.
- [ ] I2 commits by the user's words
- [ ] I3 both worlds in one errand
- [ ] I4 stuck and done
- [ ] I5 shared accessibility access (+ TASK-4)
  - [x] Share the Manual Accessibility request with the layout focus reader. An app missing its
    focused element gets a bounded background request. The next live read still checks focus and
    privacy before admitting keystrokes. Tests caught the missing request; 598 selected tests passed.
    Claude Desktop acceptance, the control-app comparison, and the Enhanced lease work remain open.
- [ ] I6 acceptance, gate, release
- [ ] TASK-3.8 resume a visible video on any monitor
  - [x] Attribute desktop windows to active monitors and include the monitor in the computer observation.
    Off-screen windows and equal-area ties receive no monitor. The secondary-window mutation failed, and
    600 selected tests passed.
  - [ ] Measure the native accessible player state in Chrome, Safari and Firefox against regular HTML5 video.
  - [x] Run the local fixture in three isolated engines. Chrome 158.0.8127.37, Playwright WebKit 26.4, and
    Playwright Firefox 148.0.2 passed 7/7 each: no player, native/custom playback, distinct timers, ad, stall, error.
    This checks real HTMLVideoElement evidence. Native Safari and signed MetaChat remain part of live acceptance.
  - [ ] Resolve and revalidate the intended visible player, start it, and confirm the actual state change.
    - [x] Inspect visible candidates without changing focus, keeping enabled control labels in the viewport and
      excluding labels covered by other windows. Bind the selected AX window and web area before touching controls.
      Test hidden windows, changes to a tab with the same URL, two candidate players, and a click with no playback.
      The same-URL test catches removal of the web-area identity checks. 606 selected non-interactive tests passed.
    - [x] Use the same desktop inventory when the active app has only menus. Verify no native window appeared
      before switching to a visible destination. The empty-desktop, secondary-monitor HTML5 test is red-to-green
      in the native errand fixture. Positive Finder desktop identification remains part of live acceptance.
    - [x] Bind the requested Play action to a nearby timeline in the same accessibility group. Require two time
      advances from the same timeline and range. An ordinary click and a permissive judgment can no longer claim
      playback when the independent judge classifies the owner request as resuming a video. Verified with a
      stalled timeline, a replaced timeline, another player's Pause, and controls in two separate player groups.
    - [x] Accept the browser's named press action when no standard Play button is exposed, and use a visible
      elapsed timer when a numeric seek slider is unavailable. Both stay bound to the same group. Protect the
      read-only timer from generic clicks and refuse a repeat press on the same player. 613 selected tests passed.
    - [x] Recheck the selected timeline at completion and veto a positive video-resume verdict when the selected
      player shows an ad, buffering, an error, or unidentified content. Unknown verdict values cannot pass. The
      regression reproduced a false success in all four visible/unknown states with an advancing timer before the
      fix, then passed with late timeline replacement and invalid status coverage. 614 selected tests passed.
    - [x] Apply Peekaboo's exact-window point guard to native coordinate presses. Carry the current window-server
      record from the look to dispatch, and recheck its owner, position, visibility, AX focus and hit target.
    - [x] Recover a visibly labelled Play button with no Accessibility name, using local OCR with current
      Screen Context and Visual consent. Rebind the label and clock to the selected browser's exact window,
      web area, button and timer before pressing. Require the visual Pause state and a moving clock from the
      same player. Verified with an offscreen synthetic raster and red-to-green app tests for stale evidence,
      a control that stays paused, and localized text that changes width.
    - [x] Reject explicitly labelled volume and speed sliders as playback evidence and re-read their owned AX
      labels when sampling. Keep generic slider observations. A neighbouring Volume label does not disqualify
      an unnamed seek slider. The failed selection is refused before Play and can be retried with the seek
      slider. Passed in the red-to-green route test and the 622 selected tests.
    - [x] Stop a Play control inside a named player region from borrowing an elapsed clock outside that region.
      Plain wrappers inside a shared region still work. Pin the WebArea, document address and region alongside
      the selected clock so moving the same AX clock after Play leaves the result unconfirmed.
    - [x] Preserve the name of each observed accessibility region for identical Play buttons and timers in one tab.
      Require the exact region before pressing, and check its name again on the same timeline before confirming.
      Tested duplicate labels, unnamed nested regions, and a region renamed after Play. Browser accessibility
      snapshots agree in isolated Chrome, WebKit, and Firefox. 125 selected tests passed.
    - [x] Resolve a short reply to the most recent playback question using the choices observed during the errand.
      Consume that reply once, preserve the original owner request, and recheck the exact window, WebArea, and
      named region before Play. Reject another target, a same-URL replacement tab, ambiguous or expired answers,
      and a completion without advancing time. 214 selected tests passed.
    - [x] Keep text next to a browser button out of its accessible name. A neighboring time or Play label
      no longer hides an unnamed button from visual verification or mislabels it as Play. Real labels
      and field naming remain available. The mutation was caught, 73 selected tests passed, and Kimi
      found no actionable issue. Installed-app playback is still open.
    - [x] Recover focus once when an app takes it without input. The real Chrome voice run stopped when
      WindowServer made iPhone Simulator active. Check the same window and document around activation.
      The regression covers genuine input, an input race, changed pages, and a repeat takeover. 74 focused tests passed.
      The signed 8aab5a3 build passed the Mac voice scenario with a blank first display and a paused non-YouTube
      HTML5 clip in Chrome on the second. MetaWhisp reported success, and the fixture independently logged two
      advances of the same clip. All 200 focused tests passed and Kimi approved the change. The pre-test 1.4.9
      signature and idle state were verified after rollback. The wider browser matrix is tracked in TASK-3.8.
    - The send now samples the foreground app when activation notices lag. Video playback rereads an
      unavailable starting clock once, with the same window and document. Keyboard or mouse input
      ends the errand before another Play can be attempted. The archived failures did not identify
      the original accessibility read that failed. Voice acceptance of the updated build remains open.
    - [x] TASK-3.10 (2026-11-30): no word lists in app code; language is read by a model, checks are structural.
      A reply to a playback question reaches MetaChat's model with the observed choices for that one send; the
      model names one by its number, and the code takes only an offered number from a reply that came while the
      question was fresh. Which slider is the player's time is the brain's choice: a slider that does not move
      after Play proves nothing, and the player's one elapsed clock is bound to the chosen slider by reading the
      same time. A Play control shown only on screen is named by the brain from the listed visible labels, in any
      language; success needs the same button's text to change and its clock to advance at the same length. A
      source guard fails when an app file gains Cyrillic lines over its 1.4.9 count. Five mutations were caught;
      two duplicate checks whose mutations no test could catch were removed as unreachable.
      1573 selected tests ran with 8 failures, all prompt pins in ChatErrandOfferTests and UltraFeaturesTests;
      the same 8 fail with the earlier prompt line, and 2 of them pin the rules without a run, which this change
      does not touch. Live playback on the installed app is not re-checked.
    - [ ] Cover players that expose neither an action nor an elapsed position. The text-only agent API rejects
      images and the current vision API returns descriptive facts. A visual action route needs a separate scope
      decision and the existing Visual consent. A same-player ad whose timing UI remains indistinguishable from
      the requested video is not established by the current checks.
    - [ ] Verify the signed candidate through MetaChat with an independently advancing playback clock on the second
      monitor. Actual control availability and web-area identity stability across browsers remain open.

### Release 1.5.0 (TASK-27, plan `metawhisp-research/briefs/RELEASE-1.5.0-2026-11-30/PLAN.md`)

Owner, 2026-11-30: the Mac side of task sync does not ship in 1.5.0 (it waits for the iPhone app). Branch
`release/1.5.0` in `lane-rel150`, cut at 494fd6d; logs and review outputs in `MetaWhisp-lanes/backup/rel150/`.
- [x] R0 freeze and build (`swift build --build-tests` green).
- [x] R1 prompt pins. 2 of the 8 failing assertions were a defect: 3789a3b left an extra blank line in the rules of
  users without the agent (fixed at the source, 8690861). 6 moved on purpose (dad4382, 3789a3b, 417666e, d10c6bf):
  pins updated with notes; runErrand's scope/choice pinned word for word and stripped before the unchanged tools hash
  (7f27da9). Wide non-screen run: 1844 tests, 0 failures. TASK-3.10's last criterion is proven; the task is held by
  the earlier session.
- [x] R3 review (3 of 3). Confirmed P1s, each red first with its mutation caught: Close/Quit/Cut reachable by a menu
  path or the window's close button (61eba79); a model-named choice of Int.min crashed (a6b4463); with the agent off
  every send captured the window through the computer path, which can switch Chrome's assistive mode and wait 3 s
  (dd8fa1c). Not P1 under the owner's rules: visible text read by OCR, a label-worded OTP field, the current-screen
  read without Pro (decision 8.5). Backlog (P2): input during the model call is not seen before the press or paste;
  a failed `done` text is shown after "Not finished". The fix-diff re-review found no P1.
- [x] R4 full gate on the owner's word: 5530 tests, 0 failures, 20 skips, floor kept. The 32 new tests are not
  yet in the inventory (`--update` reruns the full suite, so it waits for its own word).
- [x] Publish audit (R6 prep) against the public branch, each pattern proven on a control: secrets, names and
  `/Users` paths clean; 63 new Cyrillic test lines turned English (99dab3b); one local folder path removed from the
  spec (f6917ad); re-run clean.
- [ ] R5 signed build and live matrix. The signed candidate (f6917ad) is installed with Developer ID; nothing ran
  yet. Paused 2026-12-01 00:10: browsers are read-only for the screen tools, Claude cannot be granted, and the
  owner's answer brings Claude to the front, so the browser scene needs the owner present for full control. Firefox
  is not installed. The app installed before was a leftover trial build, not the notarized 1.4.9. Owner,
  2026-12-01 06:10: release without it. The live matrix is still open, now against the released 1.5.0.
- [x] R6 release, 2026-12-01. Bump 2bd7f57; publish audit clean on it; `release.sh` 06:13–06:42 (gate inside,
  build, notarization Accepted, staple, smoke). DMG sha256 b74c398c…, 23,143,466 bytes: `spctl` Notarized
  Developer ID, `stapler validate`, Ed25519 verified against SUPublicEDKey (one flipped bit rejected), `sign_update`
  re-run equal. Squash 6ccf839 on `architecture-phase-1-3`, tag v1.5.0, GitHub release Latest with `MetaWhisp.dmg`
  and `appcast.xml` (42 items). metawhisp.com/appcast.xml showed 1.5.0 within a minute and equals the published
  file; the downloaded DMG's sha256 equals the local one. Installed on the owner's Mac from the DMG (the candidate
  moved to `backup/rel150/replaced/`), stapled, running 1.5.0 and idle. The notes leave out "your input stops it"
  (P2 above: input during the model call is not seen).

## ITER-089 — the task tracker agents use (2026-11-26)

`specs/modules/tracker/FEAT-0006.md`. Owner's decisions T1–T11 (planning session) and D1–D8 (this iteration's
interview); plan approved «Да, начинай». Branch `claude/inspiring-mirzakhani-1ccbe3` on top of ITER-088
(`claude/fix-task-rules-a790c2`, c58f896). Not released.
- [x] 0 Interview + spec (`d3705f1`)
- [x] 1 Kit rules, task text, `Tracker.store` (own schema; the main store stays V10 so test builds can be swapped in) — 32 tests (`3148c60`)
- [x] 2 `TrackerService` (create/list/search/view/edit/archive/restore/delete, folder → project), project passes keep
  tracked projects — 34 tests, 2 mutations caught (`bef676d`)
- [x] 3 Socket server + `metawhisp-cli` (MCP over stdio with roots, CLI, quiet launch ≤30 s) replacing `metawhisp-mcp`;
  the real binary tested end to end (`e3f9843`)
- [x] 4 Connect Claude Code / Codex in Settings; snapshot toggle and `MCPSnapshotService` removed; `build.sh` ships
  `Contents/Helpers/metawhisp-cli` (`700a5bf`)
- [x] 5 Tasks window: board / list / archive / detail / new task, per project; headless renders checked (`acf2512`)
- [x] 6 MetaChat: `addTask.project`, `findProject`, `createProject` on the user's word (`f893e22`)
- [x] 7a Wide non-screen run at `f893e22`: 4,924 tests, 0 failures, 13 skipped by design (screen suites left out)
- [x] 7b Independent review round 1: FIX-THEN-SHIP (3 P1, 5 P2, 7 P3) — all fixed with tests, 4 fixes mutated back
  and caught; 176 tests of the touched suites green. Test fixtures had real project names — replaced (they remain in
  this branch's earlier commits: squash before it reaches the public repo)
- [x] 7c Re-review of the fix diff: 13 of 15 closed + N1 (P2, sheet reload) and 3 P3 → fixed with tests (181 green);
  no P1 left, so no third review
- [x] 8a Test build on the owner's Mac (owner «делаем»): `hot-swap.sh` at `419ebea`, installed; checked against it:
  `tracker.sock` 0600, `Tracker.store` created, old `mcp-snapshot.json` gone, `metawhisp-cli` signed
  (`com.metawhisp.cli`, team), `project` / `task list` from the repo and from a worktree → project MetaWhisp, an MCP
  session (initialize, 12 tools, live task_list). Read-only: nothing written to his store
- [x] 8b Owner «Connect it for me»: the app's own Connect code run once for Claude Code — `claude mcp get metawhisp` ✔
  Connected, one block appended to `~/.claude/CLAUDE.md` (backup `~/Code/MetaWhisp-lanes/backup/claude-md-2026-11-26/`)
- [x] 8c Owner «удали лишние проекты» → «Да, так»: app closed, store backed up
  (`~/Code/MetaWhisp-lanes/backup/project-cleanup-2026-11-26/`; the backfill ledger was not in it), 166 projects with
  fewer than two conversations removed through `deleteProject` (155 conversations lost only their label), 2 duplicates
  merged; 23 left. Cause not fixed: new conversations still name projects freely (T4)
- [x] 8d Owner: Workspace slow and broken when narrow → «Не уже 900»: the window keeps 900 pt (the hosting view had
  lowered it to 637), the Tasks header takes two rows, the Projects list loads in ~62 ms instead of ~117 ms (`6fe12e1`);
  test build installed again
- [x] 8e T4 at its cause (owner «Yes, fix it»): calls and dictations only pick an existing project, never create one;
  the manual "New project…" makes a real one; 6 tests + 1 mutation caught
- [x] 8g Owner «разреши в два раза уже… чини все и проверяй»: window minimum 450 pt, sidebar folds to icons below 760,
  every tab and inner tab one column there; MainWindowWidthTests reads every scroll area at 450 (mutation caught);
  renders at 450/600/900/1280 both looks (`521d5f0`); test build installed
- [x] 8h Owner: projects and tasks are one (grilled P1–P8): one rule for a task's project (`a075c20`); Workspace opens
  on Projects, "+ Add project", a project's page Tasks / Conversations / Memories, "+ add project" on tasks
  (`75b1a91`); no "waiting on" tasks, the 26 open ones archived once on his Mac (`95848fd`); test build installed
- [x] 8i Owner «фиксь и перепроверяй все… сверяйся с референсами»: beads, Task Master, Plane, Linear compared and an
  independent review (Kimi out of quota → Claude agent): agents see call tasks (live: another project folder lists its TASK-1), ready,
  Done check, single deps/labels, revision guard, capped lists, brief writes; app fixes (`1dfb9dd`); gate PASS on
  `1dfb9dd` (5,325 tests, 0 failures); test build installed. Parked for the owner: claim, history, links, reparent, editable sheet,
  project archive, shortcuts
- [x] 8j Owner «Да, все четыре» (grilled, «Да, делай»): edit title/date/priority in the task window (`8811045`);
  In Progress is taken by one agent session (`e2fb067`, two test fixes after it: `dcf9039`, `d914e21`); move history
  for agents only (`671afda`); archive a project, Tracker.store schema V2 (`b46972e`). Test build installed: the
  owner's tracker store migrated to V2 (28 records kept; V1 backup in the session scratchpad); gate PASS on `96b0e11`
  (5,339 tests, 0 failures); Codex review of the whole tracker branch running
- [ ] 8k Codex review of the whole tracker branch (at `4cc6f66`): 2 P1 (`500ff7e`) and 13 P2 (`cce8b76` data/agent,
  `a65eda0` app) fixed, each with a red test and a mutation (all caught; two tests that could not fail were fixed
  or dropped, `ddaf56c`). Also fixed from its other answer: the definition-of-done order, Undo offered for a created
  project. Found on the way: every tracker context autosaved, so a failed or refused write was saved later anyway →
  `TrackerService.freshContext` (autosave off). Codex re-review of the fix diff (review 2 of 3): both P1 CLOSED, 0
  new P1; 5 P2 still open and 1 new P2 from my due-day change → closed in `2a9a384` (due day fixed at the reader,
  storage back to noon UTC), mutations caught; no third review (no P1). Owner «Yes, do it»: the command line carries
  the agent's session (`8f7b35d`: CLAUDE_CODE_SESSION_ID / CODEX_SESSION_ID, Codex first; MCP stays main — inside
  Codex's sandbox the CLI cannot reach the socket, checked live). Parked with a reason: the Dev-flavour socket (no
  Dev build ships), the Dashboard and other non-tracker readers of a due day east of UTC+12 (they cannot see
  `dueIsDay`). Gate PASS on `8f7b35d` (5,371 tests, 0 failures); test build installed, both paths answer live. Gate PASS on `2a9a384` (5,368
  tests, 0 failures). Next: test build
- [ ] 8f Owner: a real Claude Code session; quiet launch with the app quit
  (not tried while he works); full gate on his word; Codex review (quota 2026-11-27 16:24); release only on his word

## ITER-088 — automatic tasks are suggestions the user accepts (2026-11-26)

`specs/modules/intelligence/FEAT-0005.md`. Approved by the owner on 2026-11-26 («Да, утверждаю»). Branch
`claude/fix-task-rules-a790c2` from `feat/ui-look` 5327a6a (= 1.4.8). Target: release 1.4.9.
- [x] 1 Spec in the branch (`d4af1a4`)
- [x] 2 Tests first: rules (K1–K17), drafts on disk with two contexts, the extractor pass with the model replaced,
  the after-call card, promotion and re-rank skip voice drafts, guards (extractor writes drafts only; vault takes
  tasks only). Red: the test target did not compile (no `TaskCandidateRules`, `TaskDrafts`, `isTask`, …)
- [x] 3 Code: `TaskCandidateRules`, `TaskDrafts`, `TaskExtractor` (prompt with SOURCE + kind/evidence/confidences,
  no calendar names, R3 before sending, drafts only, no notice, no vault), promotion/re-rank screen-only,
  `ObsidianExporter` and conversation views list tasks only, Tasks → Suggested and the card's ✓ / ✗. Green: 185 tests
  of the touched suites
- [x] 4 Mutations: 28 of the rules and fixes, every one caught (two survived at first → two tests added)
- [x] 5 Replay through the Pro server, store copy, 40 conversations behind the 44 real tasks + 60 sampled junk ones.
  Final code: the owner's own tasks 10 of 17 suggested (7 not proposed by the model); 26 "waiting on" from his own
  requests (Q2) → 23 dropped on purpose, 3 leaked; 140 junk tasks → 6 drafts (2 clearly junk). Found and fixed on
  the way: R3 dropped a whole call; quotes with ASR typos "fixed"; ellipsis quotes. A looser prompt was replayed and
  rejected (junk 7 → 12, Q2 leaks 6). 303 paid calls in all (plan: ≈100). Summary in the session notes folder
- [x] 6 Review: Codex out of quota until 2026-11-27 16:24, Kimi out for the week → an independent read-only Claude
  agent: round 1 NOT ACCEPT (1 P1, 2 P2, 6 P3); fix diff re-reviewed: ACCEPT (5 new P3, fixed with tests in `0167554`).
  Two vault P3s parked in BACKLOG
- [x] 7a The key-field crash fix in 1.4.9: owner «Да, включить» — cherry-picked (`d4aa827`, `7ac344a`); its 7 tests
  red without the fix, green with it
- [ ] 7b Owner's word: release without Codex or wait; the full gate
- [ ] 8 Release 1.4.9, WAL

## ITER-087 — the new look on the 1.4.7 layout (2026-11-25)

`ITER-087-ui-look.md`. Approved by the owner on 2026-11-25 («давай только аккуратно и по итерациям двигай и
перепроверяй себя»). Branch `feat/ui-look` (lane `lane-look`) from `d9b6d2b` (= shipped 1.4.7).
- [x] 1 Palette as a value — tests first: `DesignPaletteTests` 8/8 (red on the missing type first; a blue neutral mutated in fails it)
- [x] 2 Wall: `PageWash` on the palette, no blue radial; 3 screens + Dashboard empty state stop covering it; popover, About Me, app picker stand on it; Tasks candidate card is a panel. `WindowWallGuardTests` red→green; 129 tests of the touched suites green; renders `LookRenderTests` (opt-in) checked by eye, dark and light
- [x] 3 Panels: `mwCard` from the palette (dark: faint gradient, edge, top highlight, no shadow; light: white frosted, soft shadow on the shape only); `MW.surface`/`MW.elevated` see-through white in the dark look; onboarding keeps its opaque box (`OnboardingStyle.box` — `OnboardingRenderTests` caught the change, the cause fixed, not the test); the recovery card stays opaque. 270 tests of the touched suites green; renders checked, dark and light
- [x] 4 Selection and controls: one `mwSelectable` (dark: accent tint + ring + faint glow; light: raised white pill) for the sidebar, segmented, chips, buttons, tiles, pickers, the inbox focus; ON/OFF box → accent switch (knob ringed for Mono); chip/keycap/button/status off system materials; task checkbox 22 pt and × 20 pt hit areas, due badge rounded; chart bars in the accent; `selectFill`/`selectRim` removed (orphaned). `SelectionLookGuardTests` red→green (twice: inverted white and green-square selections found on the renders, added to the guard first); 163 tests of the touched suites green; renders checked dark, light, dark Mono
- [x] 5 Type: `mwBadge` = SF Mono caps micro-label that shrinks before it is cut; big numbers SF bold tabular; `StatFormatters.count` with a million tier ("2.35M", red first); sentence case for buttons/tabs/chips/rows across the window and popover (`sentenceCased`, tested); hotkey names and descriptions wrap; Dictionary fields no longer forced dark. `TypeLookGuardTests` (caught a reverted Dictionary). Renders of every window tab, dark and light
- [x] 6 Accent default Mint: `AccentDefaultTests` red→green; a stored choice kept; Mono chosen on purpose stays Mono
- [x] 7 Check:
  - [x] renders of every window tab, dark, light, dark Mono (`LookRenderTests`, opt-in), checked by eye after each step
  - [x] review: Codex out of quota until 2026-11-27, Kimi out of its weekly quota → an independent read-only Claude
    agent: 1 P1 (existing users without a stored accent would move to Mint), 4 P2, 4 P3; all fixed in `1f3df53`
    except P3 "mwBadge shrinks to 70%" (left). Re-review of the fix diff: 0 P1, 1 new P2 (Mono tints switches white in
    the dark look → `MW.controlTint`, grey for Mono, tested and rendered) and the partly closed ones (light `.outline`
    chips rest on the groove; "Description (optional)"; "Try Regenerate", "Turn on") fixed. Left as P3: full-width
    selections (History row, popover cell) run edge to edge; the guards miss literals returned from functions,
    `.uppercased()`, `if isSelected { fill }` blocks and other colours — they catch the patterns this iteration
    removed. No third review (no P1).
  - [x] the full gate on the owner's word: PASS twice (5ec2195, then 1703ae7), 5040 tests, 0 failures. Once in
    between, the gate inside `release.sh` failed; its output is hidden and its log deleted, so the failing test is
    unknown (the same tree passed before and after, with only the version and comments changed)
  - [x] test builds over /Applications/MetaWhisp.app (`bash hot-swap.sh`); the owner approved both themes
    («да стало лучше так ок»)
  - [x] released 1.4.8 (build 51) on 2026-11-26: squash a672b50 on origin `architecture-phase-1-3`, tag v1.4.8,
    GitHub release Latest, appcast flipped to 1.4.8, DMG sha256 d0960b67… equal to the local one, notarized and
    stapled; installed on the owner's Mac from the DMG (the replaced test build kept in
    ~/Code/MetaWhisp-lanes/backup/). Before the push, seven comment lines quoting the owner in Russian were put in
    English (`1703ae7`): no Cyrillic in app code or tests
- The popover is not drawn by `LookRenderTests` (its screen-context service may ask for screen access); it is
  checked on the test build.
- Per step, while the owner is at the Mac: the step's own tests and the suites it touches; the full gate once, at
  the end, on his word.

## ITER-083 — a meeting knows which call it is (2026-11-08)

`ITER-083-meeting-identity.md`. Approved by the owner on 2026-11-07 («начни делать по итерациям по очереди давая на
ревью то кодексу то кими»). Branch `fix/meeting-identity-i3` (lanes `lane-identity*`), from 1.4.5.
- **I1** `2b1e9eb` + `9f0a2ac` — RecordingContext frozen at stop and written onto the meeting; schema V10 with the
  pre-ITER-083 shapes frozen for V1–V9 (a copy of the owner's real store opens: 2223 conversations, 10500 parts);
  parts read in recording order everywhere; the linker never guesses a meeting saved with a context; the gate and
  back-to-back keyed by occurrence. Kimi ×2 (3 P1 fixed, then 4 of 5 closed; the rest closed in I3).
- **I2** `e3ba27c` + `dc6ce52` — one end rule for the silence and calendar-end stops (a call seen holds the
  recording, 15 quiet minutes end it anyway); stop outcomes; the app-end hold on the window (app + call), released
  when it leaves front; retries end once something was delivered. Codex ×2, ACCEPT.
- **I3** `4c39d72` + `ed77f76` + `45e1569` — a meeting is processed once: at once after a person's stop or the next event,
  after a 10-min settling window when the app ended it; joins on real times by occurrence/call; no meeting set
  "in progress"; the 9 stuck ones are settled once with their summary rewritten; settling waits for a continuation
  in flight and completes only after its processing is queued on disk. Kimi ×2.
- **I4** `22c68fd` on `fix/meeting-identity-i4` — NOT merged: Codex refused deleting old Obsidian notes by the
  8-character suffix (4 P1). Renames are rare after I3; the duplicate-on-rename issue is pre-existing and parked in
  BACKLOG with Codex's constraints.
- **I5** `c7728a2` + `9cfe891` — the install script's schema check: a schema-raising build is released, not swapped;
  `--rollback` refuses a kept build that reads less. Codex ×2, ACCEPT.
- The whole suite without on-screen tests: 4080 tests, 1 failure before I5 (the N7 tripwire, fixed by I5).
- Release review (owner 2026-11-08: «предварительно полное ревью кодекс кими минимакс»), the whole range by
  Codex, Kimi and MiniMax: all three NOT ACCEPT, the same core P1s. Fixed in `32b1cb1` + `d01ae30` (Codex
  re-reviews): a stopped meeting is completed only once its processing is queued (a quit no longer loses it; until
  then it is "processing", closed to joins across a restart); a stopped part waits for an
  earlier part of its call still being saved; a failed start forgets its recording; a ceiling on every hold (1 h
  for a save in flight, 12 tries for a rewrite); a rewritten stuck meeting keeps its last part's end; no swap to a
  lower schema. Each fix mutated and caught. Parked in BACKLOG with reasons: a calendar call continued from its
  window after the app ended it (needs a decision), the daily recap before settling, keyless pre-V9 bundles, the
  reader guard, a quit while a stopped meeting transcribes (pre-existing).
- Not yet: the full gate (needs the owner's word: it shows windows), release 1.4.6, the 3-day live check
  (`ITER-083` DoD). ITER-082 (`lane-commitments`, another session) touches StructuredGenerator/TaskExtractor in
  other regions; whichever lands second rebases.


`ITER-076-jev-agent.md` — the Jev agent: voice or MetaChat → a browser errand or a web form.
- **Approved** by the owner on 2026-09-26 ("сделай"). It replaces ITER-075's order. Built for users.
- **The owner checks only the final product** (2026-09-28): the final task in the browser, then
  "выпускай". Everything before that is tested by me, in his Chrome once the bridge is ready.
- **Done:** 0.1, 0.1b, 0.1c (swaps over the working app); 1.1 (worker route), 1.2 (`JevWire`,
  `JevEngine`), 1.3 (the approved question texts); 2.1, 2.2a, 2.2b, 2.3, 2.3b (safety before any live
  run). Side iterations: ITER-078 (the Island, `b3a033b`) and ITER-079 (one owner for a voice question,
  `5d4a794`). All installed on the owner's Mac (last swap 2026-09-28 22:25), none released.
- **GitHub study (2026-09-28):** see ITER-076 "What the GitHub study found". It proposes an LLM planner
  and fallback beside Jev; the owner's decision on that is pending.
- **3.1 done (2026-09-28), the agent's hands in the user's Chrome:** `e092018` (a tab of its own, an
  isolated world — K1 closed — J1 end to end through Chrome), `7bbd438` (clicks and typing as a person's
  input, with the aim's checks), `0f885f4` (`ChromeLink`: one live connection with its states; a
  WebSocket client of our own, since URLSession opened up to three connections — three Allow prompts —
  for a dropped handshake), `59f740e` (the Dia spike removed). Gate green, 2168 tests. Not yet installed
  on the owner's Mac: nothing in the app uses it until 3.3.
- **Review of 3.1, round 1 (2026-09-29):** two reviewers; 2 P0 and 4 P1 found — a forged report after a
  move to another site, a trusted click that pressed a Delete inside the chosen row, a page ending the
  connection, windows left open, Stop and the Allow question — all reproduced, fixed test-first and
  mutation-checked (`27da9c0`…`29afe6b`); details in ITER-076 3.1. Gate green, 2188 tests.
- **Review of 3.1, round 2 (2026-09-29):** every round-1 fix confirmed; 1 P0 (a Delete nothing names a
  control, at a row's centre) and 8 P2 found, reproduced, fixed test-first and mutation-checked
  (`75d9505`…`04c2b60`). Gate green, 2195 tests.
- **3.1 closed (2026-09-29)** after Kimi's round 2: Stop during Chrome's Allow question ends it; the
  agent's world is made without the page's console.
- **Owner decisions (2026-09-29), in ITER-076:**
  - one send button;
  - MetaChat starts errands through a `runErrand` tool; Stage 4's router is dropped;
  - Jev goes through TypeSafe directly. The keychain keys are refused (401), so a new key is needed;
  - reuse before writing;
  - lanes of agents, each step verified by MiniMax-M3 and Kimi. Kimi's weekly quota ran out 2026-09-29; a read-only Claude agent reviews meanwhile.
- **Owner decisions, second round (2026-09-29):** the model beside Jev is MetaChat's own on the Pro
  server; it names sub-goals and checks "done" against quotes; every model text goes to the owner first;
  Jev sees all visible controls and ordinary field values, never secrets; answers carry a source link per
  item; tests run in a separate Chrome. Recorded in ITER-076.
- **State, 2026-09-29 evening** (lanes in worktrees `../MetaWhisp-lanes/lane-{a,b}`, not merged yet):
  - server (`~/Code/metawhisp-api`, merged to its main, not deployed): S1 — Jev through TypeSafe first,
    OpenRouter as fallback, the daily cap counts both. Deploy waits for a working TypeSafe key;
  - lane A (`agent/lane-a`, HEAD `7bc9e63`): A1 shared Pro LLM client; A2 the loop asks Jev with the
    approved questions; A2 review fixes; A3a each look carries the page's text and scroll; A3b owner
    decision 4 — ordinary field values shown, documents/keys/secret values hidden, a page asking for a
    secret no longer stops the errand, only a step that could send one. Gate PASS, 2269 tests;
  - lane B (`agent/lane-b`, HEAD `1945b8e`): B0/B1 errand contract and service; B1c fixes; B2 MetaChat's
    `runErrand` tool (no bubble, approved texts); B2 review fixes; the Jev router removed. Gate PASS,
    2284 tests;
  - approval page for the agent's model texts and four MetaChat items:
    https://claude.ai/artifact/4a6BWVCxgAyCLYFv4HNPiQ — waiting for the owner's answer;
  - reviews: independent read-only Claude reviewers of lane A (A2 fixes + A3) and lane B (B2 fixes) are
    running. The owner asked for Codex: its limit runs until 2026-10-03 19:14 (checked 2026-09-29).
- **Next:** A4/A6 (plan, sub-goal loop, field text, reader, done check, answer with links) once the texts
  are approved; S2 (the agent's model route on the server); B3 (the Island's errand stages); merge the
  lanes into this branch and run the gate; Codex review on 2026-10-03.
- **Reviews** go to an independent read-only Claude agent; every fix is test-first and each review fix is
  broken once on purpose to prove its test catches it.
- **2026-09-30 — iteration loop.** The owner asked for the rest as sequential iterations, Codex reviewing
  each, agents implementing (some on MiniMax-M3), in a 20-minute loop. The iteration list, owner decisions
  and journal live in `metawhisp-research/briefs/ITER-076/ITERATIONS.md`; stages and DoD in
  `PLAN-STAGES.md`; the whole-agent critic review in `CRITIC-REVIEW.md`. Review rule (owner): re-review
  only on P1, only the fix diff, at most three reviews per iteration.
  - Owner decisions: all ported model texts are used as they are (the owner adds the licence line himself).
  - Lane A: A3d committed (`e5d2701`, gate PASS, 2288 tests); Codex round 2 on it: NOT ACCEPT → I-02.
  - **I-01 closed** (server, `agent/lane-s4` `33e78c9`, not deployed): one cutoff for everything, cost
    read from each answer, schemas and tool calls checked, reservations as holds kept all day once a
    provider is asked, a bounded cutover window in `deploy.sh`. Codex ACCEPT on its third check; one P2
    (Cloudflare activating after a timed-out upload) checked at the deploy.
  - **I-02 closed** (lane A, `agent/lane-a` `596127b`, gate PASS 2323 tests): secrets checked whole (encoded
    addresses, frames, cut values, remembered kinds and forms, bare one-time/backup codes, IBANs), no Yes
    without Jev's grant answer, payment handed over in any language when a total shows (checked again after a
    Yes and at the act). Codex ACCEPT on its third check.
  - **I-03 closed** (lane B, `agent/lane-b` `0cb3f53`, gate PASS 2328 tests; implemented by Claude Code on
    MiniMax-M3, narrowed and finished by the orchestrator): an errand starts only from a call that is the whole
    answer (one envelope, never repaired); errand records owner-only (0700/0600), at most 100 and 30 days,
    cleared with MetaChat's history and never brought back by a late run; examples stay in the answer, consumed
    calls never do. Codex ACCEPT on its third check; one P2 moved to I-06.
  - **I-04 closed** (`agent/merge` `e44a0ca`; this branch fast-forwarded to it): lanes A and B merged; the
    gate fails on any critical test that did not run or no longer exists (recorded inventory, named allow-lists
    for design, screen and Chrome skips, its own 14 self-checks); `runErrand` and the browsing rules are offered
    only when the errand service has a runner — until then MetaChat's rules are byte for byte the released ones.
    Gate PASS, 2463 tests. Codex ACCEPT on its first check; its two P2 fixed.
  - Owner items raised: the keyboard-layout corpus check never ran (needs the corpus files, or drop the claim).
  - **I-05 closed** (`agent/merge` `e55f534`; this branch fast-forwarded): `AgentRun` is an `ErrandRunner` —
    progress and hand-over reports, rows kept live, honest endings (no Pro, the day's limit, service down),
    a failed page read is a miss, a lost browser ends as lost, a No is final by what the action does, Stop
    keeps what was sent and returns within 10 s, spend recorded; a factory from a planner, engine, writer and
    Sheet, proven end to end in headless Chrome. The app's factory stays unset until a planner and a writer
    exist. Gate PASS, 2518 tests. Codex ACCEPT on its second check.
  - **I-06 closed** (`agent/merge` `9cb1070`; this branch fast-forwarded; implemented on MiniMax-M3, reworked
    by the orchestrator): one errand per goal (Unicode case-folded), a closed send starts none, an errand
    that started is no failed send and its result is saved after the reply that started it (dropped with a
    clear); the goal may name only addresses the user said — typed or spoken words, never an attached screen
    card — hosts compared whole, links read by their decoded parts; approved texts M2–M4; a round loses only
    the envelopes of the tool it called. Three Codex checks (3 P1, then 1, then 1 partly fixed); the last fix
    goes into I-06a's review (owner, 2026-09-30: "продолжай"). Gate PASS, 2538 tests.
  - Owner, 2026-09-30, on the result lines: the day's limit — approved; no Pro — the agent is simply not
    offered without Pro; service down — failures are to be reported to him, and every agent action logged.
  - **I-06a closed** (`agent/merge` `db88a31`; this branch fast-forwarded): every errand event — plan, step,
    page miss, wait for the service, question and its closing (yes / no / expired / stopped), hand-over, ending —
    in the errand's record and, line for line, in the app log (`[Errand <id8>] #n …`, append-only numbering),
    only numbers, kinds, ids, roles and a host; the agent is offered only with Pro, read per request; the
    day's-limit line (owner-approved). Also from its review: a link's addresses are read from the URL the system
    resolved (query names included). Codex ACCEPT on its second check; its two P2 fixed; five racy service tests
    fixed. Gate PASS, 2569 tests.
  - **I-06b closed** (app `agent/merge` `8c43ae0`; server `agent/lane-s4` `63a886a`, not deployed): the server
    records every 5xx of a Pro route (route, status, providers, ms — no content) and e-mails the owner at most
    hourly (`OWNER_ALERT_EMAIL` secret; flushed by ordinary traffic, no cron); a failed errand's event kinds and
    numbers go to `/api/pro/errand-report` under a closed contract pinned on both sides; the app's queue is
    0600, ≤20, ≤7 days, cleared with MetaChat's history. Found on the way: a spent call could answer 503 +
    Retry-After 60 instead of 504 (the deadline was re-read from the clock) — fixed. Codex ACCEPT on its second
    check. App gate PASS, 2586 tests; server tests all pass.
  - The "service did not answer" line (owner-approved 2026-10-01) is in the code (`2d3670b`); a flush awaited is
    now a flush done (`002378f`, the gate's 1-in-3 flake in the reporter).
  - **Server live (2026-10-02 11:39 UTC, deploy `3aebcd7`):** Jev through TypeSafe first, OpenRouter the
    fallback; firm daily ceilings in D1; failures recorded and mailed to the owner at most hourly. Checked live:
    401 without a license, Jev 200 in 0.55 s (`jev-1.13.0`), the D1 rows.
  - **I-07 closed** (`agent/merge` `d59b012`, after Codex's 3 reviews — `4aeb714`, `31cffae`, `e8a29f3`):
    typing that lands, written in one task with its field's last check (the reference's own one-task path),
    trusted input; a page read once it has gone quiet, every call of a settle bounded, a required landing judged
    on where the page was last read; suggestions waited on only in the field's own list. **Enter and Escape were
    ported, then removed:** what a page's own key or submit handler does cannot be bound from inside the page,
    and nothing irreversible may happen without the Yes (Codex review 2 P1-2, review 3 P1-1). Jev's labels are
    again the approved pre-I-07 list. Gate PASS, 2629 tests; mutations all caught (35 + 6 + 6 + 4).
  - Waiting for the owner: whether the user's Yes covers what a site's own code does in reaction to the
    approved act (Codex holds that it does not; full enforcement would need blocking the tab's requests).
  - Next: I-08 (hands 2: made-up dropdowns, see-through checkboxes, script-only controls, date, read-only and
    file fields); its Codex review also checks I-07's last fix (`d59b012`).

## Previous specification

`ITER-075-assistant-core.md` — one assistant core. Jev routes every request; one search over
complete data; chat and voice; browser errands; forms. The owner approved the plan and its order on
2026-09-25 ("начинай по порядку"). On 2026-09-26 ITER-076 moved the agent first. ITER-075's remaining
items (1.2–1.4, 1.5b, 1.7 and step 2) follow ITER-076.

- **Process (owner, 2026-09-25):**
  - GLM-5.3-Flash writes every change from detailed instructions: tests first, then code.
  - After that: the regression gate, a review, fixes, a commit, and then the next item.
  - Codex's quota runs out until 2026-09-29. Meanwhile each iteration is reviewed by an independent
    read-only Claude agent, and the reviews are re-run with Codex when it is back.
- **Step 0 (safe install, permissions that stay) — in progress.** The checklist is in the spec.
  - 0.1 `AppIdentity` is done (`6d4d494`), with tests and the gate green (1811 tests). Its review asked for three
    fixes in this iteration: a stronger literal guard, the production Recovery path pinned, and the
    SwiftData store URL pinned. All three are done.
  - Two findings moved to 0.4 and 0.6: the Dev app must not delete the shared models, and the
    scripts and Info.plist must build a separate Dev app.
  - 0.2 is done (`318e556`): the keychain tells missing from unreadable; writes never delete first;
    a sign-in the keychain refused says "Pro on for this session only", never "Pro activated"; the
    next launch explains a sign-out it caused. The gate is green (1830 tests). Review round 1 raised 5
    points and all were fixed; round 2 accepted.
  - 0.3 is done (`46ab8ba`): PermissionMonitor watches Accessibility and Screen Recording for the life
    of the app with no give-up. A grant re-arms Right ⌘/⌥, ⌘⌥O and the layout fix, and starts screen
    context, with no restart. A guard catches any new global key monitor that nothing re-arms. The gate
    is green (1841 tests). Review round 1 raised 2 major and 3 minor points, all fixed; round 2 accepted.
  - 0.4 is done (`40aa9c3`): a copy that is not the owner's app behaves as a guest. No updater, no global
    keys by default, and it never deletes the shared models. Tests no longer download into the owner's model
    folder. Review round 1 caught a test that called a real delete on the owner's model, which was fixed.
    The gate is green (1847 tests). Open question Q3 for the owner: share the model caches read-only, or
    keep separate ones?
  - 0.5 is done (`5235ed1`): the app writes what it is busy with to `activity.json`, and a SIGTERM quits
    it through the normal path, meeting rescue included. Round 1 caught that a SIGTERM during a meeting
    would hang the app, which is fixed: the quit now starts from a run-loop timer. Round 2 accepted. The gate is
    green (1857 tests).
    - `hot-swap.sh` is off until 0.6 rewrites it.
    - Known limits carried into 0.6:
      - an unbundled `swift run` shares the Dev app's lease file;
      - a quit held up by an open dialog is still pending when the script gives up.
    - Two stale worktrees under `.claude/worktrees/` still hold the old `hot-swap.sh`; don't run them.
  - 0.6 is split in two:
    - 0.6a is done (`72d6b88`): `build.sh --dev` installs "MetaWhisp Dev" only, and no build or install
      script stops the working app.
      - Review round 1 caught an interrupted rollback that could lose the Dev app; fixed. Round 2 accepted.
      - The gate is green (1877 tests).
      - Open owner step: delete the old `~/Applications/MetaWhisp.app` that the old `build.sh` left there.
    - 0.6b is done (`d6efb80`): the release smoke test is `MetaWhisp --self-check`, which exits before
      the app exists, and `release.sh` never stops the working app.
      - Review round 1 found no proof and a possible hang; fixed. Round 2 accepted.
      - The gate is green (1890 tests).
      - The first run on a real bundle is part of 0.7.
  - 0.7, the live check, is in progress.
    - Done without the owner (2026-09-26 01:15):
      - `bash hot-swap.sh --no-launch` built and installed `~/Applications/MetaWhisp Dev.app`, and did not
        start it;
      - the signing test passed with no prompt;
      - the self-check on the real bundle printed three `ok` lines, MLX on the GPU included, then
        `SELF-CHECK OK`;
      - the working app's process and signature are unchanged.
      - Evidence: `evidence/ITER-075/0.7-dev-bundle-selfcheck.txt`.
    - Still needs the owner:
      - start the Dev app and grant it its own permissions;
      - the SIGTERM-during-a-meeting check in the Dev app;
      - the working app showing `accessibility=yes`, `screen=yes`, `pro=YES`.
    - Its running build (1.3.37, 11:51) predates 0.2–0.5, so it needs a restart after the Accessibility
      toggle, and a release to get the fixes.
- **Step 1 (every call recorded once) — started 2026-09-26.**
  - 1.1 is done (`abf26be`): a recurring meeting ends at its own occurrence's end, and the end check waits
    10 minutes from the session start.
    - The cause: an identifier lookup that answered with the series' first occurrence.
    - Review round 1 raised 5 minor points, all fixed; round 2 accepted.
    - The gate is green (1903 tests).
  - 1.6 is done (`2d5eaa3`): the backfills never blank a conversation, and the project backfill checks each
    conversation once.
    - Review round 1 (3 major) and round 2 (4 follow-ups): all fixed and accepted.
    - The gate is green (1920 tests).
    - Owner decision before the release: keep the one-time project pass over conversations from before
      2026-04-25?
  - 1.2 and 1.3 wait for owner decisions (automatic restart after a stop that kept audio; a manual recording
    during a calendar event). 1.4 comes after 1.3.
  - 1.5a is done (`da06c54`).
    - Every summary goes through a queue on disk, and runs take turns.
    - The close summarizes its own conversation first.
    - The 522 untitled conversations are queued once.
    - The Pro proxy now says what failed: 503 when unavailable, 4xx when the request is refused, 422 for an empty
      answer, and an optional deadline. Deployed with the owner's OK on 2026-09-26.
    - Review: 6 rounds, round 5 accepted. The gate is green (1968 tests).
    - Next in 1.5b: the failed set and the Library states, Regenerate through the queue, and the delay after an
      outage. After that, 1.7 (durable recording) needs no owner decision.
- **Owner actions still open:**
  - dictation: re-toggle MetaWhisp in Accessibility, then sign in to Pro — no Pro keychain item exists
    now;
  - the decisions listed at the end of the spec, each asked when its step comes.

## Previous specification

`ITER-074-agent-layer.md` — agent layer (browser use).

- **State (2026-09-24):** design revised after two adversarial review rounds;
  all 29 findings mapped to the sections that close them (Appendix A). Jobs
  (§1) and the Definition of Done (§17) added. The iterations that need no
  owner have been built in the order of §16.
- **Open:** decision 16 — what happens when the Mac sleeps mid-errand (§8
  carries a proposed default). Which job groups beyond J1–J2 join phase 1.
- **Done:** I-0.1 code (`537e965`): permission check, AppleScript builders,
  dormant spike; 39 tests; two Codex rounds. Its live check waits for the owner
  session.
- **Done:** I-T1 (`5fecea9`): the page harness — WKWebView per tab, sealed
  from the network (CSP, block-all content rules, DNS prefetch off, routed
  navigation), navigation-bound load state, deadlines; 26 tests.
- **Owner-free iterations of §16 — all built (2026-09-24):** I-0.1 code,
  I-T1, I-0.3, I-1.1, I-1.2, I-1.3, I-1.4, I-T2a/b/c. J1 runs end to end on
  the fixture pages through the production loop (`AgentRunTests`).
- **Reviews:** Codex rounds 5–10 raised 26 points. 25 were checked against
  the code, confirmed, and fixed test-first (`e5ecb78`, `ebe296e`, `87e99c4`,
  `41af233`, `962eacf`, `99bf8be`); one (values after a report cut short) was
  answered with reasoning, which round 9 accepted. Rounds 9 and 10 accepted
  the previous round's fixes. Round 11 (on the loop `6d3eeae`, `99bf8be` and
  `c4a8ab8`) accepted `c4a8ab8` and raised five more — Stop and the ceilings
  at every effect, a Yes bound in the acting script, hidden secrets, grants —
  all confirmed and fixed in `5854de5`, written by GLM-5.3-Flash from the
  orchestrator's instructions. Rounds 12–22 each accepted the previous fix
  and raised one to eight more, every one confirmed in the code and fixed
  test-first by GLM (`dc0fb05` … `b34001c`): Stop reaching the Sheet, a sent
  action never lost, paid calls within the ceilings, controls inside a
  sensitive field, consent that grants more than cookies, submitters that
  could name a form — and, in rounds 15–22, the label reader: shadow roots,
  slots, every seam read both ways, text alternatives, stylesheets and a
  control's contents left out, a length limit that fails closed, and the
  usual English names of a secret. Two points were answered with reasoning
  and accepted (a highlight on a short word inside a longer one; a
  passport's expiry). Round 23 (on `b34001c`) accepted it with no new
  finding: the label reader is closed.
- **Whole-layer review (2026-09-24, at `ab6a131`):** Codex and a Claude
  review agent, each over every file in `Services/Agent/`. Both: not ready
  for the owner's live session. 15 findings, each checked against the code:
  5 safety (S1–S5), 10 in the loop against the spec (L1–L10), 1 known limit
  (K1) — `evidence/ITER-074/whole-review.md`, with the owner's decisions it
  needs.
- **Tests (2026-09-24):** 1801 in the suite, gate PASS; the agent layer's 20
  suites hold 331, all green.
- **First live check (2026-09-25, Chrome — the owner's choice):** MetaWhisp
  drove a real browser for the first time: the macOS prompt, the owner's OK, a
  tab opened, the page loaded in 545 ms, JavaScript in 33 ms, the tab closed.
  Finding: the new tab becomes the active one — the phase-1 bridge must open
  its tab without taking the user's. The first try was refused silently: the
  installed app had no Apple Events usage string, because hot-swap.sh swapped
  only the binary; it now copies Info.plist as build.sh does. Open: Developer
  ID signing fails from command-line tools (errSecInternalComponent) although
  the keychain is unlocked — MetaWhisp runs ad-hoc signed until that is fixed
  (`evidence/ITER-074/I-0.1-live-chrome.txt`). GLM's key is unreachable the
  same way, so GLM cannot write code until then.
- **Design changes made along the way — for the owner to know:**
  - a dense page is asked about with «more» (next candidates) instead of a
    region stage, so every action is reachable in ≤ 20-option questions;
  - back opens the previous address the errand's tab showed, never the
    page's own history (a page can stuff it);
  - a bare «Accept» cookie button is never pressed — only one that names
    cookies; a blocking banner with nothing else counts as unsure and the
    site is skipped (still no question to the user, decision 15);
  - a one-word request is a question; the router's 2 s deadline is a moment
    fixed before the engine is asked;
  - a link whose address is at the 2000-character limit offers no action;
  - select options: up to 1000 per select, 2000 per page.
- **Next:** first the whole-layer review's findings — S1–S5 before any live
  run — then owner session 1 (§16): I-0.1 live check (macOS prompt, denial,
  revocation, Dia's JavaScript toggle), I-0.2 Sheets (paste, apostrophe,
  read-back), I-0.4 prompts and typed questions (ported, owner-approved),
  I-0.5 Jev key and eval, I-0.6 go / no-go. Open questions: decision 16
  (sleep), Russian-language test cases (tests are English-only), which job
  groups beyond J1–J2 join phase 1.
- **Disk:** 2026-09-24 18:05 the disk filled (121 MB free) — another session's
  scratchpad held 6.1 GB of site copies. The owner chose to delete unavailable
  simulators (there were none); space came back to ~3–4 GB on its own.
- **Coder:** GLM's plan quota ran out at 16:48 CEST and was back by 20:18 CEST;
  in between the orchestrator wrote the code (owner's choice). From round 11
  on, GLM-5.3-Flash writes the code again from detailed instructions.
- **How iterations run:** GLM-5.3-Flash (`glm-codex`, model `glm-5.3-flash`)
  writes code from detailed instructions. It cannot build inside its sandbox —
  SwiftPM's own sandbox cannot nest — so the orchestrator compiles and feeds
  the errors back. Red and green runs are saved in
  `specs/iterations/evidence/ITER-074/`. Every finished iteration gets a Codex
  review (`~/.hermes/node/bin/codex`, prompt on stdin).
- **Owner session 1** (after I-T2): I-0.1 live check, Sheets, prompts
  approval, Jev key and eval. Also a question: Russian-language fixtures, since
  tests are English-only.
- **Input for I-0.4:** `ITER-074-prompt-sources.md` (untracked until the
  prompts are ported; its repo paths name open-source authors, which the
  licence notices will name anyway).

The sections below describe ITER-062 and were last updated 2026-08-16.

## Current iteration

I3 in progress. The first local vertical slice is wired into the normal app:
it buffers one word in RAM, applies only conservative local RU↔EN confidence,
revalidates the focused AX text field, selects the target macOS input source,
and shows a 1.4-second non-activating toast. It also recognises two clean
Shift releases in 400ms, then converts the selection or only the immediate
previous word. It never logs or persists typed text. The remaining live check
is physical input in TextEdit; UI automation actions deliberately do not
traverse a listen-only event tap. Live diagnostics proved that the monitor and
EN→RU confidence path see the candidate but ran before the target app had
committed its separator, so the AX gateway safely returned `staleTarget`.
Automatic correction now waits 16ms, revalidates the focused field, and logs
only the outcome (never text). Double Shift delivery is also proven by live
logs; its failed manual conversion path previously depended on a full `AXValue`
read. It now reads only selected text or a 128 UTF-16-character Accessibility
window immediately before the caret, with the native-editor `AXValue` fallback
bounded to the same window. A live editor then acknowledged the AX text-write
but visibly retained the original text. The replacement path now verifies the
exact bounded range before emitting feedback; when direct AX mutation is not
real, it uses the shared selected-text paste seam, confirms the result, and
restores the full clipboard snapshot only if its change count is unchanged.
The first verified-replacement build then logged a candidate without an
outcome: the controller had cancelled its own pending correction on a later
key event. Pending automatic work is now cancelled only by shutdown or a
newer candidate; Double Shift also records a content-free gesture marker for
the live test. Controller dependency seams now allow deterministic async
tests to prove automatic and Double Shift dispatch reaches the text gateway
and switches input source only after a verified success (including a failed
replacement non-switch case). The focused test profile is 38/38 green and the
full package suite is 830 passed / 4 skipped / 0 failed. The installed
Developer-ID-signed local app is active; only the physical global event and
real AX editor mutation still require native keyboard input.

The first physical retry reached AX replacement but stopped immediately when
the clipboard fallback tried to call `copy()` on `NSPasteboardItem`; that
Objective-C exception left the correction without a terminal result. The
fallback now copies every available pasteboard representation explicitly,
waits 150 ms for the AX selection to commit, posts Command-V directly to the
checked target process, verifies before restoring the transaction, and
preserves an intervening user copy. Automatic correction retries exactly once
when the editor has not yet committed its separator, then otherwise fails
closed. The regression tests for both restoration branches and the stale-target
retry are green; the final local Developer-ID-signed build is installed and
awaits the same physical retry.

## Master checklist

- [x] Competitor and platform research
- [x] User stories, permission contract, production architecture
- [x] UI, visual feedback, privacy metrics, and test gates
- [ ] I0 signed TCC/event-tap proof — active state verified; physical-event
  delivery pending
- [x] I1 pure mapper/confidence TDD — 8 tests green
- [x] I2 replacement gateway/input-source TDD — 7 tests green
- [ ] I3 controller/auto/Double Shift TDD — automatic and Double Shift paths
  wired; signed-app physical event/AX proof remains
- [ ] I4 UI/metrics
- [ ] I5 release verification

## Known constraints

- Automatic global correction cannot operate until macOS permits the required
  Accessibility/Input Monitoring path. The setting defaults to requested ON,
  not falsely active.
- No raw typed content may be retained or logged.
- Existing working-tree changes are user-owned and out of scope.

## Next step

Repeat the original scenario in the editor where the toast appeared without a
text change. A toast must now mean the text changed. In TextEdit, switch to
English, type `ghbdtn` without a trailing space and press two clean Shift
taps; it should become `привет`, change the input source to Russian, and show
the EN → RU toast. Do not use a password or sensitive input for this check.
