# Grollia UI direction

## Theme
A quiet native reading workspace. Replies are documents, with one left alignment and no chat bubbles. The static sample is clearly labeled.

## Palette
Use adaptive AppKit textBackgroundColor for the conversation, native sidebar material, controlBackgroundColor for the composer, primary/secondary text, and a restrained green accent (RGB 0.23, 0.43, 0.32). No decorative backgrounds.

## Typography
Apple system fonts for native legibility and CJK fallback. Body 14–15 pt, reply headings 23 pt semibold, section headings 16 pt semibold, labels 12–13 pt. Timings use tabular figures. Code uses the system monospaced face.

## Components
Native menus, list selection, buttons, disclosure, and text fields preserve keyboard focus and press feedback. Radius scale: 8 pt for embedded details, 12 pt for composer. Follow-ups are text actions with full prompt in help text. The send button disables for blank input.

## Layout
Sidebar ideal 270 pt. Conversation reading column max 720 pt with 32 pt outer gutters. Minimum window 820 × 620 pt. Persistent composer below a scrolling transcript.

## Depth
Background steps and subtle native fills distinguish controls. No floating message cards, decorative shadows, or gradients.

## Guardrails
Use plain text for user input. Use Markdown only for assistant content. Keep trace rows collapsed by default; only the step running right now auto-expands, and it collapses when it finishes. Show the live stage and elapsed time in one line, and keep it in lockstep with the finished caption. Label sample activity explicitly. Do not imply a runtime ran when it did not. Keep icon-only actions labeled for accessibility.

## Responsive behavior
NavigationSplitView handles sidebar visibility. Long content wraps; fenced code scrolls horizontally. Follow-up actions switch to a vertical stack when space is tight. Respect native appearance and accessibility settings; no custom animation.

## Future component guide
Use the existing primary/secondary foreground roles, 8 pt embedded detail radius and 12 pt composer radius. Keep new reply content within the 720 pt column. Use the green accent only for agent identity or primary actions, and expose runtime status as text.
