# Loki UI direction

The `Loki` scheme in `Loki.xcodeproj` builds `Loki.app` with the local `Packages/LokiCore` package. The app keeps its original store at `~/Library/Application Support/Grollia/Grollia.store`.

## Theme
A quiet native reading workspace modelled on a bot roster. Each bot owns one long-running conversation, and a group room is just another entry in that same roster — the sidebar is one list, not a bot section plus a room section. Both sides of the transcript are bubbles: the reader's own message is a compact near-black one on the right, a reply is a pale grey one on the left under its sender's mark. The static sample is clearly labelled.

The app follows the system appearance. Light and dark are one design, not two: the same roles, the same type scale, the same hairline geometry, with only the surface values flipped. A near-white page and a near-black page are both first-class.

## Palette
Every colour comes from `Theme.Palette` in `Theme.swift`, resolved through a dynamic `NSColor` provider so a window that flips appearance repaints without a view rebuild. No view carries a literal colour, and nothing branches on `colorScheme`.

| Role | Light | Dark | Use |
|---|---|---|---|
| canvas | `#FCFCFC` | `#111111` | conversation, window floor (`Theme.Palette.canvas`) |
| sidebar | `#F5F5F5` | `#171717` | roster plane |
| surface / surfaceRaised | quiet greys | quiet greys | code, quotes, cards, search |
| selection | muted plate | muted plate | roster selection |
| accent | `#5A6067` | `#9AA1A9` | window accent: focus rings, pickers, menus |
| bubbleUser | `#1C1C1C` | `#383838` | the reader’s message in white text |
| bubbleAssistant | `#EFEFEF` | `#232323` | a reply |
| composer | `#FFFFFF` beneath glass | `#222222` beneath glass | the composer bar |
| hairline / hairlineStrong | `black 8%` / `14%` | `white 8%` / `14%` | separators; frames and focus |
| textPrimary / Secondary / Tertiary | `#1C1C1C` / 68% / `#707070` | `#F5F5F5` / 66% / `#858585` | body; metadata; timestamps |
| link / unread / danger / warning | `#1D6FD0` / `#1D6FD0` / `#C8352F` / `#965A00` | `#4C9EFF` / `#4C9EFF` / `#FF6B6B` / `#E3B341` | links; the unread mark; failures; unverified |

**Source of truth is `Theme.swift`.** This table is a summary; when they disagree, update the doc, not the code. The primary action is still an inversion plate (`PrimaryButtonStyle`). Colour appears in bot marks, bylines, links, and intentional glyphs (`FeatureGlyph` may use a soft gradient wash). The composer and floating controls use a subtle black shadow.

Keep body text legible against both bubble fills in light and dark appearances. Avatar colors belong to identity marks and never tint the message or send control.

## Typography
Apple system fonts for native legibility and CJK fallback, on one scale (`Theme.Typography`): h1 20 semibold (−0.2 tracking), h2 16 semibold, h3 14.5 semibold, body 14 with 5 pt line spacing, byline 12.5 medium, meta 11.5, micro 10.5 medium, mono 12.5 SF Mono. Timings and every clock use tabular figures. Code uses the system monospaced face. No view picks a size that is not on this scale.

## Components
Native menus, list selection, buttons, disclosure, and text fields preserve keyboard focus and press feedback. Radius scale: 6 pt chips, 8 pt rows, 10 pt blocks, 12 pt cards, 16 pt bubbles, 21 pt composer. Each 50 pt roster row has 12 pt corners, a 32 pt avatar, a name and the latest message preview. Hovering reveals an ellipsis on the right for row actions. Double-clicking the selected conversation returns to its latest message. A row with something unread says so in its preview line — a blue dot and the words `有未读回复` — in place of the last thing said; a failed background task turns the dot red and the words to `后台任务失败`. Opening the conversation clears it, and `+` → View Unread opens the next unread row.

The roster has a compact form, switched from the `+` menu and not from a shortcut: an 84 pt rail of 40 pt marks set 58 pt apart, with the unread dot on the mark's corner. It has no header: the marks start under the traffic lights, and the sidebar toggle, `+`, search and archive sit at the foot of the rail, stacked and centred 34 pt apart. It is for a small window, where names and previews are the first thing to give up.

The roster's top row is two round glyph buttons, search and new, not a permanent field: a control that is idle almost all the time should not own a strip of the window. ⌘K and ⌘F both open the search and command palette. Connect apps sits at the end of the `+` menu and in the search palette's Actions, opening a sheet. Bot editing stays with the individual bot, in its row or conversation menu.

Both voices use flat fills, 16 pt corners, 12 pt horizontal and 7 pt vertical padding. User bubbles reach 520 pt and prose replies reach 560 pt. Short replies hug their text. Code and tables can extend across the full 760 pt reading column.

A table is drawn cell by cell outside the renderer, so each cell runs its own inline parse: emphasis, code and links appear as they do in prose, and a link is dropped unless it passes the same allow-list the reply uses. Columns are sized from their content, not split evenly — an even split crushed a prose column into three or four characters a line in a narrow window — and the leftover width is shared in proportion, with a floor that keeps a label column readable. The trace fold sits on the page above the bubble rather than inside it, because the trace is the run's record and the words are what the reader came for. A bubble appears with its first word: while a turn is starting there is nothing to put in it, and an empty plate is only a grey box on the page — the caption below already says the turn is running.

A direct chat does not repeat the sender on every turn: the bot's mark and name sit in the header, and the transcript is just the two voices. A room does name each sender above the bubble, with the mark in the gutter, because there the identity is what the reader has to tell apart.

The window hides its title bar; the conversation header centres the conversation's mark and title without an overflow menu. The title toggles a docked details column beside the transcript. The column has an editable bot name, an avatar chooser, Activity and a searchable Library. Selecting content in the Library does not close the column. Activity shows the bot’s runtime selector under Computer. The This Mac row opens advanced settings. Archive stays in the conversation row's context menu. The composer stops an active reply, and rooms keep member editing next to mentions. Each bot has a shape + colour mark (`AvatarShape` × `AvatarColor`) drawn the Grok way: a solid colour plate with a white shape on it and no face, shown in the sidebar, the conversation header, the reply byline and the details column; an unset mark is derived from the name with FNV-1a so it never changes between launches. Follow-ups are quiet chips: surface fill, hairline frame, one step brighter under the pointer. The send button disables for blank input, Return sends the message, and Shift+Return inserts a line break inside the draft.

Hovering a message reveals a glass action bar anchored at the opposite edge of the row. It includes the direct message time, reply, copy, eligible retries, reactions and a menu for sharing or copying IDs. If the action bar would cover the content, an ellipsis in the opposite gutter opens the actions in a popover. VoiceOver presents them in a separate row. Revealing the overlay preserves row height. Room messages retain sender identity and time. Date separators, queue controls and failures stay visible.

Selecting text inside a reply floats one small `Add to chat` pill above the selection, and ⌘L does the same from the keyboard. The selection lands at the top of the draft as a Markdown blockquote, so the reader's own sentence reads underneath the quoted words; the composer takes focus back with the caret after the quote. The pill is a solid plate with a hairline, never a blur: it floats above text and must not smear it.

An attachment is a card, not a footnote: an icon plate, the file name and its size on a raised plate with a hairline. A picture is a thumbnail. A file is something a message can contain, so it reads as a thing rather than as metadata.

A table keeps the app's block geometry — hairline grid, 10 pt radius, 8 pt cells — and every cell is selectable text, so a reader can pick one meeting's name out of a row and quote it like a sentence. This is why top-level tables are lifted out of the markdown and drawn as a `Grid` of `Text`: the renderer draws a table as one attachment inside the reply's text view, and an attachment selects as a single character. A table nested in a quote or a list stays with the renderer and keeps the coarser selection.

The trace fold is a line of muted text, not a filled card: a chevron, the step count and, while the turn runs, a small spinner. The rows hang underneath in a lightly inset block — surface fill, hairline frame, 10 pt radius. The fold shares the reading column with the reply text, one 10 pt chevron column carries every disclosure, and row detail sits one 16 pt step inside it, so the whole timeline reads as one indentation grid. A row shows a human summary — the command, the file, the pattern — never the runtime's raw JSON payload, which belongs in the expanded detail behind its own disclosure.

The day separator is a centred date with no rules beside it: two lines across the column would read as a section break in a document rather than a day in a conversation. It carries the time of the first message of the stretch (`Today 10:34`), and a gap of an hour or more starts a new one.

Every message prints its own time in the caption row under it, the reader's own message included. The clock is always on: a turn can be dated without hovering for it.

## Motion
Motion explains a change of state; it never decorates one. Every duration and curve lives in `Theme.Motion`, and every animation is applied through `.gAnimation` or `.gEntrance`, which collapse to an instant change when the reader turns on Reduce Motion.

| Moment | Motion |
|---|---|
| a message arriving | 4–6 pt rise with a 0.99→1 scale, `spring(response: 0.28, damping: 0.86)`; only messages newer than two seconds animate, so scrolling back never replays entrances |
| a reply streaming | the bubble fades in over 0.18 s; no per-token animation |
| hover (roster row, action glyph, chip) | fill or colour over 0.12 s, no movement |
| press | `scaleEffect(0.97)` (0.94 for the send key), 0.08 s down, 0.12 s back |
| composer draft | the model label collapses with the first character and returns when the draft clears |
| roster search | the field expands and collapses over 0.18 s, moving in from the trailing edge |
| send | quote strip and attachment chips fold away as the composer shrinks, one 0.18 s motion |
| run finishing | the live stage cross-fades into the finished caption in place, 0.2 s, no movement |
| trace fold | 0.18 s, chevron rotates 90° on the same curve; a new row rises 4 pt over 0.16 s |
| quote pill | fade plus 4 pt rise, `spring(response: 0.24, damping: 0.9)` |

Never: parallax, glow, pulsing, gradient sweeps, looping animation beyond the spinner, any transition longer than 0.3 s, or any hover effect that moves text or changes row height. `scaleEffect` is only for round or capsule controls, never for a text block, where it would blur the glyphs.

## Layout
The transcript and composer share a centered 760 pt column and 16 pt side gutters. They shrink together in narrower windows. Turn spacing is 14 pt, with 4 pt between consecutive bubbles from one sender. The composer sits 16 pt above the bottom edge and starts at 42 pt high, with 6 pt padding and 30 pt circular controls. Its native glass has a 0.5 pt stroke of black at 8% in light mode or white at 10% in dark mode, with an 8 pt black shadow at 8% opacity offset down 2 pt. While a draft contains text, the model button keeps its icon, chevron, tooltip and accessibility value. Opening the picker or moving focus leaves the button width and draft wrapping unchanged. The stop control appears during a run and sending another message remains available.

## Depth
Background steps and 1 pt hairlines distinguish surfaces. Bubbles are fill only — no border, no shadow — so the step between the fill and the canvas is the whole separation, and that step has to be wide enough to see on a near-black floor. The four planes keep the same order in both appearances: canvas, then the composer, then a reply bubble, then the reader's own message. Light climbs away from a near-white canvas; dark climbs away from a near-black one, which is why the dark user bubble is lighter than the canvas rather than darker. Once the transcript is scrolled, its top edge fades into the header rather than ending on a hard line; the fade spans a whole line of body text (34 pt) so a clipped line reads as faded rather than cut. While the reader is away from the tail, the transcript's bottom edge fades the same way, so the floating jump-to-latest button sits over faded words instead of covering a sentence. No floating message cards, decorative shadows, gradients or blur materials.

## Window behaviour
Thread settings open in a sheet, never as an inline disclosure: an inline disclosure could grow the detail column's minimum height, and `.windowResizability(.contentMinSize)` then persisted a split view taller than any display, which reopened the window off-screen and painted an empty window.

## Guardrails
Use plain text for user input. Use Markdown only for assistant content. Run the CLI the way its owner already runs it: tools execute without an approval round-trip, so the permission panel is an exception path for a CLI that asks anyway, not part of the normal turn. A room asks every member, in member order, one at a time, so the room never turns back into a queue with one fixed speaker. A mention names exactly who answers and excludes everyone else. Keep trace rows collapsed by default; only the reasoning row that is streaming right now auto-expands, and it collapses when it finishes. A running tool row keeps its one-line summary and never opens the raw payload on its own. Show the live stage and elapsed time in the reply's caption slot, so the stage becomes the finished caption in place instead of a bar appearing above the composer; the fold header does not repeat the run's state. Keep every trace row and that caption on the reading column's left edge. Collapse a row only when expanding it reveals something new: a thinking row whose whole text already fits on one line is not expandable. Label sample activity explicitly. Do not imply a runtime ran when it did not. Keep icon-only actions labeled for accessibility.

## Responsive behavior
NavigationSplitView handles sidebar visibility. Long content wraps; fenced code scrolls horizontally. Follow-up actions switch to a vertical stack when space is tight. Respect native appearance and accessibility settings, including Reduce Motion.

## Future component guide
Use `Theme.Palette` and `Theme.Typography` roles rather than literals; add a token instead of a one-off value. Keep new reply content within the 760 pt column. Give each bot its own avatar colour and keep everything else achromatic. Expose runtime status as text; never repeat the same status in two places on the same screen. Keep one roster: do not reintroduce per-kind sections for bots, rooms or history. Any new animation goes through `Theme.Motion` and `.gAnimation`. A template gallery reuses the roster’s 50 pt row geometry and its grouped list, so choosing a starting point reads as the same list the window already shows, not as a second navigation system.
