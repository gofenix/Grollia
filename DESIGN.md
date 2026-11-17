# Grollia UI direction

## Theme
A quiet native reading workspace modelled on a bot roster. Each bot owns one long-running conversation, and a group room is just another entry in that same roster — the sidebar is one list, not a bot section plus a room section. The user's own message is a compact right-aligned bubble; every reply is a document on the left with no bubble. The static sample is clearly labelled.

## Palette
Use adaptive AppKit textBackgroundColor for the conversation, native sidebar material, controlBackgroundColor for the composer, primary/secondary text, and a restrained green accent (RGB 0.23, 0.43, 0.32). Bot avatars use the fixed palette in `Avatar.swift`; the accent is no longer the only colour in the app. No decorative backgrounds or gradients.

## Typography
Apple system fonts for native legibility and CJK fallback. Body 14–15 pt, reply headings 23 pt semibold, section headings 16 pt semibold, labels 12–13 pt. Timings use tabular figures. Code uses the system monospaced face.

## Components
Native menus, list selection, buttons, disclosure, and text fields preserve keyboard focus and press feedback. Radius scale: 8 pt for embedded details, 16 pt for the user bubble, capsule for the composer and send button. Every roster row leads with one 26 pt mark — a bot avatar or a room glyph in the same circle — so the list reads as one column of identities. The window hides its title bar; the conversation menu (ellipsis) carries settings, bot editing, member editing and archive, and the roster toggle is removed rather than left floating over the sidebar. Each bot has a shape + colour mark (`AvatarShape` × `AvatarColor`) shown in the sidebar, the conversation header, the reply byline and the bot editor; an unset mark is derived from the name with FNV-1a so it never changes between launches. Follow-ups are text actions with full prompt in help text. The send button disables for blank input, Return sends the message, and Shift+Return inserts a line break inside the draft.

Every message carries the same hover actions: copy it, run its prompt again where the answer did not stand (failed, stopped, or the newest reply), and a menu holding the message id, the run id and the CLI session id. The bar keeps its width while invisible so hovering never moves the text, and it has no background of its own — three muted glyphs, not a chip competing with the reply.

Selecting text inside a reply floats one small `Add to chat` pill above the selection, and ⌘L does the same from the keyboard. The selection lands at the top of the draft as a Markdown blockquote, so the reader's own sentence reads underneath the quoted words; the composer takes focus back with the caret after the quote.

The trace fold is a line of muted text, not a filled card: a chevron, the step count and, while the turn runs, a small spinner. The rows hang underneath in a lightly inset block. The fold shares the reading column with the reply text, one 10 pt chevron column carries every disclosure, and row detail sits one 16 pt step inside it, so the whole timeline reads as one indentation grid. A row shows a human summary — the command, the file, the pattern — never the runtime's raw JSON payload, which belongs in the expanded detail behind its own disclosure.

## Layout
Sidebar ideal 270 pt. Conversation reading column max 720 pt with 32 pt outer gutters. Minimum window 820 × 620 pt. Persistent composer below a scrolling transcript.

## Depth
Background steps and subtle native fills distinguish controls. No floating message cards, decorative shadows, or gradients.

## Window behaviour
Thread settings open in a sheet, never as an inline disclosure: an inline disclosure could grow the detail column's minimum height, and `.windowResizability(.contentMinSize)` then persisted a split view taller than any display, which reopened the window off-screen and painted an empty window.

## Guardrails
Use plain text for user input. Use Markdown only for assistant content. Run the CLI the way its owner already runs it: tools execute without an approval round-trip, so the permission panel is an exception path for a CLI that asks anyway, not part of the normal turn. Keep trace rows collapsed by default; only the reasoning row that is streaming right now auto-expands, and it collapses when it finishes. A running tool row keeps its one-line summary and never opens the raw payload on its own. Show the live stage and elapsed time in the reply's caption slot, so the stage becomes the finished caption in place instead of a bar appearing above the composer; the fold header does not repeat the run's state. Keep every trace row and that caption on the reading column's left edge. Collapse a row only when expanding it reveals something new: a thinking row whose whole text already fits on one line is not expandable. Label sample activity explicitly. Do not imply a runtime ran when it did not. Keep icon-only actions labeled for accessibility.

## Responsive behavior
NavigationSplitView handles sidebar visibility. Long content wraps; fenced code scrolls horizontally. Follow-up actions switch to a vertical stack when space is tight. Respect native appearance and accessibility settings; no custom animation.

## Future component guide
Use the existing primary/secondary foreground roles, 8 pt embedded detail radius and 12 pt composer radius. Keep new reply content within the 720 pt column. Use the green accent for the user bubble, the room glyph and primary actions, and give each bot its own avatar colour. Expose runtime status as text; never repeat the same status in two places on the same screen. Keep one roster: do not reintroduce per-kind sections for bots, rooms or history.
