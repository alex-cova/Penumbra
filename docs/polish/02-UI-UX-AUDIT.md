# UI and UX audit

From photographs of the running release app (a throwaway profile and a generated project): every tool window, mode, palette and Settings
page, dark and light, at 960×672 (the smallest window), 1280×800, 1440×900, 1728×1117 and 2560×1343 (the tallest this display allows).
Found by looking at the picture, then confirmed in the code. Status is updated in place.

| ID | Pri | Surface | Seen | Cause | Status |
|---|---|---|---|---|---|
| UI-01 | P1 | Welcome | Nearly black text on a dark animated background in light themes | The page's text followed the theme; every backdrop is drawn for dark | fixed, `IDEWelcomePaletteTests` |
| UI-02 | P3 | Status bar | "Ln 1 · Col 1", encoding and line ending with no file open | Shown whatever is open | fixed |
| UI-03 | – | Explorer | Long names run past the panel edge | The tree scrolls sideways; nothing is lost | not a defect |
| UI-04 | P2 | Menus, palette, Settings | Shortcuts written `⌘#122` | `KeyChord` had no names for F1–F12, Home, End, Page Up/Down | fixed, `KeymapTests` |
| UI-05 | P2 | Find | Replace closed the panel when Find was open | `toggle(mode:)` ignored the mode | fixed, `FindPanelControllerTests` |
| UI-06 | – | Bottom panel | Blank Run, Debug, HTTP tabs | The probe opened tabs whose menu items are hidden until they have content | not reachable |
| UI-07 | P2 | Tool windows | Two tools called "History"; Database buttons cut off | Same title twice; a fixed row | fixed: "Git History", "Local History"; the buttons stack |
| UI-08 | P1 | Smallest window | Bottom panel drawn over the Explorer and under the Agent | Its toolbars set a minimum width wider than the column | fixed |
| UI-09 | P2 | Notifications | Popover stayed open across modes | Closed only by a click outside | fixed |
| UI-10 | P2 | Minimap | Code preview left on screen over AI mode | The covered editor gets no mouse-exit | fixed |
| UI-11 | P2 | Settings ▸ Hex | Bare form unlike every other page | Did not use the shared sections | fixed |
| UI-12 | P3 | Copy | "Today's Umbra.", "requires an Umbra build configured with a GitHub App" | Written for developers | fixed |
| UI-13 | P2 | Menus, alerts, panels | Dark under a light theme | The app's appearance was set to dark at launch | fixed, `IDESystemAppearance` |
| UI-14 | P2 | Three themes | Secondary text 3.4:1 to 4.4:1 on panels | Colours taken from the theme packs | fixed, now at least 4.5:1, tested |
| UI-15 | P3 | Search Everywhere | Weak fuzzy action matches rank above classes | Sections in a fixed order | fixed: a section that holds the typed text comes first, `SearchEverywhereEngineTests` |
| UI-16 | P3 | Changed/deleted file strip | Same colour for both, no explanation | One style | fixed: different icon and colour, help on each button, shared by text and hex tabs |
| UI-17 | P3 | Go to Line, fold preview | No file length; "…" for hidden lines; Escape left the preview | Not built | fixed, tested |

Looked at and fine: the AI chat greeting that seems cut off is a typewriter animation.

F-14 (oversized JDK label in the status bar) was confirmed live and fixed.
