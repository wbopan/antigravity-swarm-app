# Agentix design system

Read this before changing anything Agentix shows, and check every rule in "Before you ship" before
handing the work over. These are settled decisions; several were lost before because a new change
rebuilt something from scratch. When a change needs to break a rule, discuss it first, then update
this file in the same PR.

## Principles

- **Native first.** System controls, system colors, system menus, real Liquid Glass. A web control
  that stands in for a native one must look and press like it.
- **One of each.** One token per value, one implementation per component. A new feature uses the
  ones below; if none fits, extend the shared one, never add a second copy.
- **Nothing moves without a reason.** No fade unless it hides a flicker, no layout jump, nothing
  that grows and shrinks back. Content only ever gets added below.
- **The user's words are the only blue.** Everything an agent says is one layer in one format.
- **No instructional copy.** No "tap to…", no summary counts nobody asked for.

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
| Fades, toggles, hover, press release | `--t-quick` | `Motion.quick` | 0.15 s |
| A control changing state, a menu appearing | `--t-standard` | `Motion.standard` | 0.2 s |
| Height and layout, panes, drawers, rolling figures | `--t-slow` | `Motion.slow` | 0.3 s |
| A state mark popping | | `Motion.pop` | spring |

- **Concentric corners.** A shape inset by d inside another takes the outer radius minus d
  (card 22, 12 in, tile 10; a 32 pt round button centred 22 pt from a card's edges). The iPhone
  composer resting at the bottom is concentric with the screen corners (`Corner.screen`,
  `--screen-radius`).
- **Continuous corners.** Native shapes use `.rect(cornerRadius:)` (continuous). Web rectangles get
  the UIKit curve from `Web/corners.css` + `corners.js`: when an element's radius changes, change
  its `--sq-<r>` there too. Capsules, circles, glass and shadowed menus are left out on purpose.
- **Colors** are the system's: `Color(.systemBackground)` and friends in `Theme.swift`, their light
  and dark values in `app.css`. The only added colors are `IconPalette` (avatars) and the syntax
  colors (`tok*`, `--tok-*`, Xcode's). The Instructions and Plugins pages (`pages.css`) keep the palette
  of their approved design canvas.
- **Type** is the system font at iPhone sizes, 0.8× (rounded) on the Mac, native and web alike:
  `Font.ui(size:)`, `ui(_:)`, `--font-*` (the Mac block in `app.css` holds the same 0.8 sizes;
  the lint checks it). One Mac scale serves both.
- A literal that has to stay (a duration paired with a JavaScript timer, a frame-by-frame level)
  carries `design-lint: allow (reason)` on its line.

## Components

Use these; do not draw another version. Names are where the one implementation lives.

**Chrome (native)**
- Top-bar buttons: `RoundIcon` (SF Symbol, native toolbar glass platter, all the same circle).
- Title capsule: `ChatHeader`; the chat's is the toolbar's `.principal` item on iPhone/iPad. Name
  and chevron only, no avatar, also for the worker capsule in the pane.
- Pane page titles: `PaneTitle` (Overview) and `PaneBoardCapsule` (Board, no count), the same in
  the iPad/Mac pane bar and the iPhone drawer.
- Custom glass control: `.glassControl(shape)` (`.glassEffect(.regular.interactive())`), which
  gives native press feedback (brightens and grows). Never hand-roll glass or its press. The lint fails on `.glassEffect`, `*Material` and
  `Color(white:)` literals outside `Theme.swift`.
- Hit area: `.hitArea(shape)` (Mac Catalyst only takes clicks on drawn pixels).
- Menus: system menus everywhere. The agent menu is `AgentMenu`, the same items for the title
  capsule, chat list, Overview and pane (add items there, never a per-place variant). Web pages
  ask for a native menu through `NativeMenu`. `.modifier(QuietMenu())` for a menu that looks like its label.
- Avatars: `AgentIcon` / `BloubMark` (bloub shapes). Tool icons: `Sym`, `ToolIcon`.
- Step state mark: `statusGlyph` (web).

**Conversation (web, `Web/app.js` + `app.css`)**
- The user's message: the blue `.user-text` bubble, Markdown rendered as typed
  (`SwarmMarkdown.renderSource`, markers kept and dimmed), a reply's `> ` quote too (no quote
  box). Only the user's own words get it.
- Everything an agent says (replies, board posts, inbox messages, coordinator posts) is a received
  row in one format, and all of it follows Settings > Display > Show Agent Messages. No exceptions
  for the coordinator.
- Reasoning: the one live card (`.live-area`): avatar inside at its top-left, newest entry on the
  avatar's row, older rows below, errors enter the card. It rests as the avatar alone at the end.
- Progress: one card (`.checklist`) in the conversation.
- Agent named in a reply: `.member-ref`, an inline token like inline code.
- Press feedback for web controls: `Web/press.js` assigns it by selector (liquid for glass
  buttons, row, dim, field). A new web control joins one of its lists.
- Composer: `Web/composer.js` + `ChatWebHost`; geometry follows the Shortcuts panel
  (`--field-r`, `--panel-r`).

## Behavior rules

- **Liquid Glass presses** brighten and grow slightly, native or via `press.js`. No haptics.
- **The conversation never gets shorter.** Room that content gives up stays until new content
  fills it; nothing above the end shrinks the page.
- **The reasoning card gives way as the reply starts:** the reply's first words appear in the same
  moment the card collapses, never a gap and never both at full size.
- **Stop answers at once:** the stop button spins and the reasoning card's newest line becomes
  Stopping (the send's times freeze), then Stopped with how long it took; the card keeps it until
  the next message. A stop the runner refused turns that line red.
- **No fade-in unless it hides a flicker.** A chat shows at once when ready; streaming text may fade
  per character; a switch between chats hides the old one for a frame, without an opacity animation.
- **Scroll bars hide themselves** (overlay scrollers that appear only while scrolling, also on the
  Mac with a mouse attached).
- **Time stamps:** a centered time line before any message 5 minutes or more after the one before.
- **Spacing in the transcript:** 8 px between paragraphs and between two bubbles in a row; no
  blank space reserved under a finished turn.
- **iPhone composer** stays the full composer (toolbar with +, model, location, send), with or
  without the keyboard: no one-line capsule, no grabber, no swipe to grow. Resting at the bottom it
  is concentric with the screen corners; above the keyboard its corners are smaller. Its width never
  changes. Model and location open native menus on every platform. Send is a bare paper plane, not a filled circle.
- **The caret hides while the transcript scrolls** under a focused composer (it otherwise rides with
  the transcript until the scroll settles).
- **iPhone right drawer** is a push stack (Overview, then worker, page, file); Back and the left
  edge swipe pop it. Worker chips open in the pane or drawer, only the coordinator opens as the main chat.
- **Map card:** no hover cards; tapping a member replaces the plan with its details.

## Before you ship

Go through every line; say in the PR which ones you checked on screen.

1. `node scripts/design-lint.js` passes.
2. Any new radius, color, duration or margin comes from the tokens; any new control is one of the
   components above or an extension of one.
3. Simulator screenshots of what changed, zoomed into every corner: concentric,
   continuous, 16 pt side margin on the phone. Light and dark.
4. Press every new or changed control: glass brightens and grows; rows grey; nothing else moves.
5. Send a message in a chat: no blue bubble that is not the user's, the conversation never gets
   shorter, the card gives way to the reply without a jump or a fade.
6. With Show Agent Messages off, no agent's message shows.
7. Send from the composer, and open a new and an existing chat with the keyboard up and down: the composer's bottom edge and width are the same before and after,
   and neither it nor the page drops in from above (record it, read the frames).
8. No visible instructional text, no `·` or `|` between values.
9. iPad and Mac still lay out (the same code runs on all three).
10. A new design decision goes into this file in the same PR.
