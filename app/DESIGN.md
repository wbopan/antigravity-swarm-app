# Agentix design system

Read this before changing anything Agentix shows, and check every rule in "Before you ship" before
handing the work over. These are decisions the user already made; several were lost before because a
new change rebuilt something from scratch. When a change needs to break a rule, ask him first, then
update this file in the same PR. General preferences for all of the user's apps are in
[docs/design-preferences.md](../../../docs/design-preferences.md); history and pitfalls in
[docs/notes/swarm.md](../../../docs/notes/swarm.md).

## Principles

- **Native first.** System controls, system colors, system menus, real Liquid Glass. A web control
  that stands in for a native one must look and press like it.
- **One of each.** One token per value, one implementation per component. A new feature uses the
  ones below; if none fits, extend the shared one, never add a second copy.
- **Nothing moves without a reason.** No layout jump, nothing that grows and shrinks back; content
  only ever gets added below. A large area that changes its content fades (see "Page
  transitions"); nothing else about it moves.
- **the user's words are the only blue** (and a new agent's brief, which starts its conversation). Everything else an agent says is one layer in one format.
- **No instructional copy.** No "tap to…", no summary counts nobody asked for (AGENTS.md "UI copy").

## Tokens

The web views and the native views share one set, in two files that must agree:
`Swarm/Web/tokens.css` (CSS variables) and `Swarm/Theme.swift` (`Corner`, `Motion`, `Space`).
`scripts/design-lint.js` fails on a literal radius or duration anywhere else and on any drift
between the two files.

| Role | Web | Native | Value |
| --- | --- | --- | --- |
| Card spanning a column (live area, Board, checklist, question card, Overview cards, sheets, reel) | `--r-card` | `Corner.card` | 22 |
| Blue bubble, queued message | `--r-bubble` | | 20 |
| Photo grid in a bubble | `--r-media` | | 16 |
| Floating menu / its rows | `--r-menu` / `--r-menu-item` | | 14 / 9 |
| Block in a reply (code, table, image, embed, artifact card, attachment) | `--r-block` | `Corner.block` | 12 |
| Control or thumbnail inside a card, 12 in from its edge | `--r-tile` | `Corner.tile` | 10 |
| List row, small field | `--r-row` | `Corner.row` | 8 |
| Small button in a block, file link | `--r-small` | | 6 |
| Inline mark (inline code, chip in text, tiny icon) | `--r-mark` | `Corner.mark` | 4 |
| Pill, chip, capsule button | `--r-capsule` (or `999px`) | `Capsule()` | |
| Round button | `50%` | `Circle()` | |
| App-style icon square | | `Corner.icon(size)` | size × 0.25 |
| Shape that slides off a screen corner | | `Corner.screen` | device's own |
| Side margin on the phone (conversation, Overview) | `--pad-x` | `Space.side` | 16 (Mac page 32) |
| Widest a conversation's text runs (messages, queued messages, composer), centred | `--read-w` | | 640 (Mac 756) |
| Edge strip where a sideways swipe opens a drawer | `--edge-swipe` | `Space.edgeSwipe` | 56 |
| Fades, toggles, hover, press release | `--t-quick` | `Motion.quick` | 0.15 s |
| A control changing state, a menu appearing | `--t-standard` | `Motion.standard` | 0.2 s |
| Height and layout, panes, drawers, rolling figures | `--t-slow` | `Motion.slow` | 0.3 s |
| A state mark popping | | `Motion.pop` | spring |
| Page transition, old content out (ease-in) | `--t-leave` | `Motion.leave` (`leaveTime`) | 0.15 s |
| Page transition, new content in (ease-out) | `--t-arrive` | `Motion.arrive` (`arriveTime`) | 0.2 s |
| Wait before a placeholder (spinner) shows | `--t-wait` | `Motion.wait` | 1 s |

- **Concentric corners.** A shape inset by d inside another takes the outer radius minus d
  (card 22, 12 in, tile 10; a 32 pt round button centred 22 pt from a card's edges). The iPhone
  composer resting at the bottom is concentric with the screen corners (`Corner.screen`,
  `--screen-radius`).
- **Continuous corners.** Native shapes use `.rect(cornerRadius:)` (continuous). Web rectangles get
  the UIKit curve from `Web/corners.css` + `corners.js`: when an element's radius changes, change
  its `--sq-<r>` there too. Capsules, circles, glass and shadowed menus are left out on purpose.
- **Colors** are the system's: `Color(.systemBackground)` and friends in `Theme.swift`, their light
  and dark values in `app.css`. The only added colors are `IconPalette` (avatars) and the syntax
  colors (`tok*`, `--tok-*`, Xcode's). The Memory and Plugins pages (`pages.css`) keep the palette
  of their approved design canvas.
- **Type** is the system font at iPhone sizes, 0.8× (rounded) on the Mac, native and web alike:
  `Font.ui(size:)`, `ui(_:)`, `--font-*` (the Mac block in `app.css` holds the same 0.8 sizes;
  the lint checks it). the user chose one Mac scale for both on 2026-11-30.
- A literal that has to stay (a duration paired with a JavaScript timer, a frame-by-frame level)
  carries `design-lint: allow (reason)` on its line.

## Components

Use these; do not draw another version. Names are where the one implementation lives.

**Chrome (native)**
- Top-bar buttons: `RoundIcon` (SF Symbol, native toolbar glass platter, all the same circle).
- Chat list foot (the user, 2026-12-01, after the Claude app): Settings bottom-left, New Chat
  bottom-right, floating over the list's soft bottom edge. iPhone: the system bottom bar with the
  search field between them; iPad and Mac sidebar: `SidebarFoot` (`ThreadsView.swift`), search
  stays at the top, and the rows fade out behind the foot like the chat behind the composer, never
  the system's hard-edged blur band (the user, 2026-12-02: "非常自然的、渐变的遮罩"). No command
  center button on iPhone/iPad: it opens only from ⌘K.
- Title capsule: `ChatHeader`; the chat's is the toolbar's `.principal` item on iPhone/iPad. Name
  and chevron only, no avatar, also for the worker capsule in the pane.
- Pane page titles: `PaneTitle` (Overview) and `PaneBoardCapsule` (Board, no count), the same in
  the iPad/Mac pane bar and the iPhone drawer.
- Custom glass control: `.glassControl(shape)` (`.glassEffect(.regular.interactive())`), which
  gives native press feedback (brightens and grows). Never hand-roll glass or its press. Over a
  remote desktop pass `tint: .darkGlassTint`. The lint fails on `.glassEffect`, `*Material` and
  `Color(white:)` literals outside `Theme.swift`.
- Hit area: `.hitArea(shape)` (Mac Catalyst only takes clicks on drawn pixels).
- Menus: system menus everywhere. The agent menu is `AgentMenu`, the same items for the title
  capsule, chat list, Overview and pane (add items there, never a per-place variant). Web pages
  ask for a native menu through `NativeMenu`. `.modifier(QuietMenu())` for a menu that looks like its label.
- Avatars: `AgentIcon` / `BloubMark` (bloub shapes). Tool icons: `Sym`, `ToolIcon`.
- **Agent marks: one per agent.** An agent's shape, face and color come only from
  `AppModel.look(of: conversationID)` (or `looks(of: swarm)` for a whole swarm): a member's from its
  swarm's layout, a top-level conversation's from its summary. A new surface asks there, native or
  web: pages draw the shape/face/color the app sent (`members`, `agentLooks` from `Mentions.labels`,
  the `@` menu's rows) and never hash a name into a mark. `design-lint.js` fails on mark code
  elsewhere; `ONLY=agentmark web-shots.js` checks the `@` menu, @/conversation links and chips agree.
- **Agents named in text: mark and name, never the raw id** (the user, 2026-12-01). An `@id`, a board
  id, a conversation id or a display name resolves in one place: `AppModel.agentRef` natively,
  `agentRef` in `app.js` on pages (fed by `/v1/agent-labels`). Pages draw it as the `.member-ref`
  chip (`agentChipHtml`; plain text goes through `agentTextHtml`, Markdown through
  `SwarmMarkdown.mention`), native text through `model.agentText(text, size:)` (the mark inline,
  then the name; `agentNames` where only a string fits, a menu subtitle). A chip is one unbreakable
  token: mark and name never split across lines. A board tool's target (`read_conversation`,
  `post_message`, `send_message`, `swarm`) is always a chip; an id the app cannot find there is a
  gray mark and the id. Inline code whose whole content is a known agent's @id (`` `@lead` ``) is
  that agent's chip too, since agents put mentions in backticks (the user, 2026-12-02); other inline code
  and code blocks stay literal (`` `@types/node` ``, an unknown id). Posts drop their raw `#seq` in previews.
  `design-lint.js` fails on raw paths (`Text(… activity/post.text/preview …)`, `esc(detail)` and
  the like); `ONLY=agentid node scripts/web-shots.js` checks a group member, another group's agent,
  a deleted one, tool rows, inline code and that no chip wraps; `markdown-cases.js` (run by
  `testflight.sh`) checks the backticked @id.
- Step state mark: `StepGlyph` (native) and `statusGlyph` (web) draw the same shapes.

**Conversation (web, `Web/app.js` + `app.css`)**
- the user's message: the blue `.user-text` bubble, Markdown rendered as typed
  (`SwarmMarkdown.renderSource`, markers kept and dimmed), a reply's `> ` quote too (no quote
  box). Only the user's own words get it, and one exception (the user, 2026-12-02): a new agent's brief,
  the post its conversation starts with, is the same bubble with the agent that started it and its
  clock time above the bubble's right edge (`.user-from`, sharing `.user-time` and `.turn-source`'s
  `--font-ui` type scale and chip style), and no source line.
- Everything an agent says (replies, board posts, inbox messages, coordinator posts) is a received
  row in one format, and all of it follows Settings > Display > Show Agent Messages. No exceptions
  for the coordinator.
- Reasoning: the one live card (`.live-area`): avatar inside at its top-left, newest entry on the
  avatar's row, older rows below, errors enter the card. It rests as the avatar alone at the end.
- Progress: one card (`.checklist`), the same in the Overview and the conversation.
- Agent named in a reply: `.member-ref`, an inline token like inline code (see "Agents named in text").
- **Turn source line** (the user picked A, 2026-12-02, unified with timestamps as A, 2026-12-03; `renderSourceHtml`, `.turn-source`): a turn the user did
  not start opens with one quiet line in `--font-ui` gray: a quarter-circle arc rising from the text's left edge to the line's middle, just short of the chip, then only what started it,
  then its `HH:MM` clock time. Another agent's post (a spawn brief
  too): that agent's chip, no title; a tap opens that agent's conversation, like a chip in the text. A wake-up it set itself (`at` post to itself)
  or its own timer/cron: an alarm glyph. Its own background job reporting: a terminal glyph. Any post of swarmd's own (a failed turn, a reported bug, any notice): the Agentix mark (the app icon's pointer) and System, never told apart, not a link. A sender the app cannot name shows nothing, never a gray dot with a raw id: the line keeps only its time. An agent reply 5 minutes or more after the previous visible message without a new source (for example a mid-turn pause or a long tool run after the user's message) uses the same left-aligned arc plus clock time (`.turn-source.turn-time`); the first reply right after a source line does not repeat it on the same day. No words beyond names, System and the time. With Show Agent
  Messages on, the post's own card opens the turn instead (glyph sources still show their line).
- Press feedback for web controls: `Web/press.js` assigns it by selector (liquid for glass
  buttons, row, dim, field). A new web control joins one of its lists.
- Composer: `Web/composer.js` + `ChatWebHost`; geometry follows the Shortcuts panel
  (`--field-r`, `--panel-r`).

## Page transitions

One transition for every large area whose content is replaced or takes time to load (the user,
2026-11-30: the two things he never wants to see are a page that goes black and then appears, and
a tap after which the old page stays and then snaps to the next; "还是使用淡入淡出吧"). This
replaces the one-frame swap of builds 281 to 308.

- **Out at the tap.** The old content starts to fade right after the tap (`Motion.leave`, 0.15 s,
  ease-in): in the same frame for native areas, and for a web view as soon as the page has taken
  the new content, within 0.3 s at most. It never waits for a load.
- **In when ready.** The new content fades in once it is laid out, scrolled to its place and painted
  (`Motion.arrive`, 0.2 s, ease-out). When it is ready before the old one is gone the two overlap,
  which reads as a cross-fade; it never waits for the fade-out to finish.
- **Opacity only.** Nothing slides, scales or settles. Content is laid out while invisible, so no
  layout is ever seen running (no initial layout animation).
- **Paper between, never black.** What shows between the two is the page's own background
  (`Color.paper`, the pages' `--bg`), never the window behind or a white web view.
- **Chrome stays.** What is the same before and after does not fade: the composer, the title
  capsule, toolbars, the pane's bar. The title changes at once.
- **Pictures too.** An image in a chat that had to load fades in when it comes (`.arrive`); one
  shown before, or smaller than 48 pt, just shows.
- **Pictures keep their place.** A picture in a message takes its final size before its bytes
  arrive, from the `w`/`h` the runner (or the composer, for your own) gives it, so the conversation
  never changes length while it loads (the user 2026-12-02). Pictures are kept on disk by the hash of
  their bytes (`MediaItem.key`, `swarm://media/<key>`), so a conversation opened again shows them at once.
- **Placeholders wait.** A spinner shows only when the wait passes 1 s (`Motion.wait`), fading in;
  the content that replaces it fades in the same way. No skeletons.
- **Slides stay slides.** Drawers, the iPhone push stack, sheets and the pane opening keep their
  own motion; what loads inside them follows the rules above.

Where it applies: a chat to another chat, Home and New Chat, Memory and Plugins, the pane's pages
(Overview, Board, a worker, a web page, an artifact, a file, the reel) and another chat's Overview,
the chat list's first load, a chat or artifact still loading. Not for small changes in place (a
row, a card's content, streaming text), which keep their own rules.

How to build it (use these, do not write another):
- A web view that swaps its whole content (`ChatWebHost`: chat, Home, Board, map, artifact): give
  the content a key in `swap(to:)` before sending it and call `armSwap()` after. On screen, a still
  picture of the old content (without the composer, which stays live) fades out over the page; off screen, the web view stays hidden until
  the page has painted and then fades in. A chat's transcript fades in by itself on `arrived`
  (`#root.arriving` in app.css).
- An area SwiftUI swaps in one frame: `.fadeSwap(key)` on a container that outlives the swap
  (the main column in `Detail`, `SwarmPane`).
- Native content that loads: `WaitSpinner` as the placeholder, `.transition(.arrive)` on the
  content under `.animation(Motion.arrive, value:)`.
- In a page: `.waits` on the placeholder, `.arrive` on what replaces it (tokens.css).

## Behavior rules

- **Liquid Glass presses** brighten and grow slightly, native or via `press.js`. No haptics.
- **Swipe to quote** (the user, 2026-12-01, like Telegram's swipe to reply but per block): a block of a
  reply (paragraph, list item, heading, table row, a whole code block, a displayed formula as its
  TeX; the user's bubble and an inbox message as a whole) dragged left follows the finger 1:1 up to
  60 pt, then rubber-bands; a round reply mark fades in at its right. Crossing 60 pt gives one light
  haptic (the only haptic in the app); letting go past it adds the block to the composer as `> `
  lines (the Reply path), once per block, in the order swiped, without raising the keyboard. Below
  60 pt nothing happens. It springs back either way. It never takes a vertical drag, the 56 pt edge
  strips (drawers), a selection, a link or chip, or a code block, table or formula that can still
  scroll left. Mac and iPad trackpad: the same from a two-finger swipe (`app.js` swipe section).
- **The conversation never gets shorter.** Room that content gives up stays until new content
  fills it; nothing above the end shrinks the page.
- **The reasoning card gives way as the reply starts:** the reply's first words appear in the same
  moment the card collapses, never a gap and never both at full size.
- **Stop answers at once:** the stop button spins and the reasoning card's newest line becomes
  Stopping (the send's times freeze), then Stopped with how long it took; the card keeps it until
  the next message. A stop the runner refused turns that line red.
- **No phase waits forever:** a send phase that runs past its limit (Sending 30 s, Starting 2 min,
  Preparing 90 s, Waiting for first token 5 min) turns red as Not sent / Couldn't start /
  No response / No reply with its time, and the chat is loaded again once; a late step still
  moves the card on (the user 2026-11-30, "这个 preparing 感觉永远不会结束了").
- **The composer never lags the page.** Fixed web boxes (composer dock, its mask) are placed at
  `top: calc(var(--vp-h) - <their own height>)` (`--dock-height`, `--composer-mask-height`, set by
  `composer.js` before paint) and take `width: var(--vp-w)` (`Web/viewport.js`), never
  `right:`/`bottom:`/`inset:` (the lint fails on them): WebKit places fixed boxes by a viewport rect
  that arrives after a size change (pane, New Chat, keyboard), seconds late on a busy Mac, so the
  composer sat at the old size while the transcript had moved on (the user 2026-11-30, "第 N 次").
  No transform to place them either: hung from `top: var(--vp-h)` and moved up by
  `translateY(-100%)` (the lint fails on it), the glass was cut off at the bottom safe area, 13 pt
  short of the box (the user 2026-12-01, the recording panel's edge ran through its buttons), and
  `top: 0` with a translate down gave the dock's buttons 774 pt tall accessibility frames.
- **Report a Bug** (2026-12-02): ⇧⌘B, Help > Report a Bug, the command center, or a shake on iPhone and iPad
  opens one native sheet (`BugReportSheet`): the screenshot taken before it opened, one field, a mic for a
  voice note, Cancel and Send. Nothing in the app advertises it.
- **Usage shows what can run out** (the user picked A, 2026-12-02): one section per account (Claude,
  Antigravity); only the limits that actually bind are full rows (Claude: week and Fable week;
  Antigravity: Gemini week), everything else folds under one Other Limits row. The runner marks
  them (`key`), the app never decides.
- **Scroll bars hide themselves** (overlay scrollers that appear only while scrolling, also on the
  Mac with a mouse attached).
- **Time stamps** (the user picked A, 2026-12-03): centered headers (`.time-sep`) mark day boundaries only (`Yesterday`, `Today`, weekday or date, never clock times) — once at the top if the conversation starts before today, and whenever the calendar day changes. Clock times (`HH:MM`) stay beside their content: left-aligned with the source arc for agent turns (`.turn-source` / `.turn-source.turn-time`, after a 5-minute pause or a new source), and right-aligned above the user's blue bubble (`.user-time`, after a 5-minute pause or a day boundary).
- **Reading width** (the user, 2026-12-01: the iPad column was much wider than the Claude app's):
  on wide iPad and Mac windows a conversation's text stops at `--read-w`, about 37 CJK or 75 Latin
  characters a line (the Claude app's 639 pt measure at 17 pt), centred, and the composer and queued
  messages take the same column so their edges line up with the text. Tables and code wider than
  that scroll inside their own box; the page never scrolls sideways. Narrow layouts never reach it.
  The Mac keeps its own wider column (756, the 820 it had before; the user 2026-12-02: the iPad
  measure scaled to the Mac was "太窄了"), not the iPad's measure at Mac type.
- **Spacing in the transcript:** 8 px between paragraphs and between two bubbles in a row; no
  blank space reserved under a finished turn.
- **iPhone composer** stays the full composer (toolbar with +, model, location, mic, send), with or
  without the keyboard: no one-line capsule, no grabber, no swipe to grow. Resting at the bottom it
  is concentric with the screen corners; above the keyboard its corners are smaller and it reaches
  almost to the screen's edges (6 pt), in line with the full-width keyboard. Model and location open
  native menus on every platform; recording never changes the composer's size. Send is a bare paper
  plane, not a filled circle.
- **Composer copy and voice** (the user, 2026-11-30): the placeholder is "Ask anything" everywhere. The
  model button shows the model's name only, never its thinking effort (that is in the menu). While
  recording the field keeps its background from the first moment, before any word. On touch alone the
  stop button ends recording without focusing the field (no keyboard); a tap on the field ends it and
  goes on to edit. With a keyboard (Mac, or a keyboard attached; the user, 2026-12-01) Enter, ⌘D and the
  stop button end recording, keep the text and put the caret at its end; a second Enter sends.
- **The cursor waits in the composer** wherever typing needs no on-screen keyboard (the user,
  2026-12-01): at launch, on New Chat, on every way into a chat (list, ⌘1…9, ⇧⌘[ ], command center),
  and when the command center, a sheet or a prompt closes. Enter while no field has the cursor sends
  the draft. Letters typed then are not moved into the composer: they would skip the Chinese input
  method. On touch alone nothing takes the focus.
- **Command center order** (the user, 2026-12-01): a much better text match (the whole name, or the
  start of its words) comes first; within the same match, what is near comes first: commands on the
  agent at the left of the field, then agents pinned in the chat list, then its own group, then
  everything else; recent use lifts a row by one step at most. Rules and tests in
  `Swarm/PaletteRank.swift` only, never weights elsewhere.
- **The composer's @** (the user, 2026-12-01) lists every agent on the board, its own group first, then
  pinned, then the rest (`PaletteRank.mentionPoints`); the draft shows names, never ids. No file
  mentions. ⌃N and ⌃P move through every keyboard list as ↓ and ↑.
- **Copy ID copies the agent's board id**; a conversation that is not on the board has no Copy ID.
  Nothing copies a conversation id (the user, 2026-12-01).
- **The caret hides while the transcript scrolls** under a focused composer (it otherwise rides with
  the transcript until the scroll settles).
- **Edge swipes** (the user, 2026-12-01: the old 32 pt strip was "clearly too small"): a sideways
  swipe starting within 56 pt of either side (`Space.edgeSwipe`) opens Chats (left) or the right
  pane (right), and pops or closes a pane over a page that scrolls sideways. Nothing in a page takes
  a touch that starts there, swipe to quote included.
- **iPhone right drawer** is a push stack (Overview, then worker, page, file); Back and the left
  edge swipe pop it. Worker chips open in the pane or drawer, only the coordinator opens as the main chat.
- **Scan card** (top of the Overview, `AgentScanCard`; the user picked "A 扫描名片", 2026-12-01): the
  agent the pane is about (the conversation in the main column), not the whole swarm. Its mark as a
  3D wireframe (`WireframeMark`, its own outline puffed into a pillow) that a line scans once when the
  card shows another agent (about 1.1 s, the figures fading in after it, opacity only, the card's size
  fixed); it turns slowly while the agent works and holds still otherwise. Beside it, 2x2, four quiet figures
  (no tiles, no colored bars): a small label, the figure a size down, and a 1.5 pt hairline, all in
  the mark's color at low opacity (lighter in dark mode, as the wireframe), so they sit in the corner
  and set a mood rather than shout ("宁可稍微不那么易读", the user 2026-12-01). Cache hit, average time
  to first token, context used in tokens ("188K", not a percent), working time. The context and
  working-time lines are split by kind in steps of the same tint, with no legend: the context's kinds
  show on hover. A tap opens Details. No name or "doing now" line, and
  never what the composer already shows (model, folder, machine): the chat has all of it
  ("没什么含金量"; the 2x2 tiles were option F of the second round, 2026-12-01). Then Parent and Started as named chips
  (marks only past six). No swarm-wide map or rail strip any more.
- **Progress in the Overview** is the focused agent's own (a parent's progress shows only as the one
  step it gave this agent, on the parent's row). A step is always one line ("换行很讨厌"): the
  agents' names and the output's title beside it where the whole line fits (Mac, iPad), marks and an
  icon otherwise; the step opens to the names.
- **Agents and Archived:** under Progress, "Agents" lists the parent first (a Parent tag, and the step
  of the parent's progress that names this agent), then the agents this one started that no step of
  its progress names, pinned workers first (pin order, as in the chat list), the rest by the time the
  row shows, newest first, lightly lifted for agents the user opened often (`AgentOrder`). The order is
  taken when the Overview appears and on a post, a state change or a member coming or going, never
  while an agent streams. Its archived workers are under "Archived", folded. Archived is one flag: the
  same worker is archived in the chat list and listed there; the user sets it from the agent menu, a
  lead with the board's `update(archive)`. There is no separate "stopped" state (the user 2026-11-30).
  An archived agent cannot be pinned (the user 2026-12-03): archiving automatically unpins it,
  unarchiving or waking it does not re-pin it, and the menu/command center hide Pin on archived
  agents. Archiving is passive (the user 2026-12-03): it never interrupts a running turn; a working
  agent finishes its current turn first and is archived and unpinned when the turn ends (a new
  post or message arriving meanwhile cancels the pending archive).
- **Subagents are their parent's hollow clones.** A subagent (agy's invoke_subagent, Claude Code's
  Agent) belongs to the tool call that started it, not to the board (the user picked this, 2026-11-30).
  Everywhere it shows it is its parent's mark hollowed out (`Look.hollow`, `Bloub.svg({hollow})`): a
  tint inside, the color as outline and eyes. On the scan card it is one of the Started chips; in Agents and in a picked member's
  details each hangs under its parent on a right-angle line (`SubagentStem`) with its newest step
  and how long it has run; in the reasoning card its call's row carries the clone; its report is a
  received row with the clone. It is listed only while its call runs, opens read-only ("Subagent of
  …"), and never shows in the chat list, search, ⇧⌘2, @ or as a plan owner. Its menu is Details,
  Open parent, Copy Session ID.

## Before you ship

Go through every line; say in the PR which ones you checked on screen.

1. `node scripts/design-lint.js` passes (it also refuses an agent mark made outside `AppModel.look(of:)`).
2. Any new radius, color, duration or margin comes from the tokens; any new control is one of the
   components above or an extension of one.
3. Simulator screenshots of what changed (`iosdev sim swarm`), zoomed into every corner: concentric,
   continuous, 16 pt side margin on the phone. Light and dark.
4. Press every new or changed control: glass brightens and grows; rows grey; nothing else moves.
5. Send a message in a chat: no blue bubble that is not the user's, the conversation never gets
   shorter, the card gives way to the reply without a jump or a fade.
   A new or changed large area follows "Page transitions": record a switch into and out of it
   (`-cycle`, see docs/notes/swarm.md) and read the frames. No frame is empty paper between two
   pages that were both ready, the old content never holds still and then snaps, nothing moves.
6. With Show Agent Messages off, no agent's message shows.
7. Dictate into the composer and end it (send, and stop), and open a new and an existing chat with
   the keyboard up and down: the composer's bottom edge and width are the same before and after (the stop button raises no keyboard),
   and neither it nor the page drops in from above (record it, read the frames). On the Mac, switch
   between a chat with the right pane open and one without, and to New Chat, with
   `-motionProbe YES -motionStall 800`: the composer is centred under the page in every frame. On New Chat the
   title rises with the composer when the keyboard comes up and never moves down first.
8. No visible instructional text, no `·` or `|` between values (AGENTS.md "UI copy").
9. iPad and Mac still lay out (the same code runs on all three).
10. A new decision from the user goes into this file in the same PR.
11. Ship to the **main app**: `iosdev ship swarm` (or `scripts/testflight.sh`) uploads Agentix
    (`com.example.agentix`), the only app that gets notifications; the user rolls back in TestFlight if a
    build is bad. `--beta` ships Agentix Beta instead, only when asked. The two apps share build
    numbers: check App Store Connect for both before bumping.
