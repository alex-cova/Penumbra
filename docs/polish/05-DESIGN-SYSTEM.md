# Design system

One source: `IDEAppearance` (`Umbra/Sources/Umbra/DesignSystem/IDEAppearance.swift`). Views take spacing, type, colour, radius and
motion from it; a deliberate literal ends with `// token-exempt: <why>`.

| Need | Use |
|---|---|
| Gaps and padding | `Spacing` (`hairline` 1 to `xxl` 32) |
| Text | `Typography`: `body`, `caption`, `monoSmall`, `sectionHeader`, `titlebarTitle`… They follow the UI font and size setting |
| Secondary text | `ColorToken.muted`, never `.secondary` |
| Outcome colours | `success`, `warning`, `error` (`success` and `warning` are new) |
| Git state | `gitAdded`, `gitModified`, `gitUntracked`, `gitConflict`; not for warnings |
| Fills | `panelFill` on a panel (selected tab, well, chip), `frameFill` on the window frame and Settings pages. `tabActive` is only for the editor's tab bar, `card` for things that float |
| Hover and press | `controlHover` for rows; `hoverWash` and `pressedWash` for buttons and status items, which sit on several surfaces |
| List rows | `IDERowFill` for selection and hover (grey in an inactive window), `ColorToken.row(_:isSelected:)` for the row's secondary and status colours |
| Icon buttons | `IDEIconButton`, `IDEIconMenu`. Do not add an opacity for the disabled state: they draw it |
| Tabs in a strip | `IDEChromeTabItem`, or `IDETabTitle` for the title, which keeps one width when selected |
| Categories (tool icons) | `PaletteIcon.Tint`: one named palette, not status colours |
| Sheets with settings | `IDESettingsSection`, `IDESettingsRow`, `IDESettingsToggle`, `IDESettingsPicker` |
| Empty states | `IDEEmptyState` |
| Alerts | `IDEAlert` (`check-modal-alerts.sh`) |
| Consoles | `IDEConsoleAppearance`: recolours in place on a theme change, keeping selection and scroll |

## Themes
Four UI schemes: Umbra, Visual Studio Dark, Umbra Light, ReSharper Day. Editor themes are separate.
- Secondary text is at least 4.5:1 on panels, the editor and the sidebar in every scheme (`IDEMatchSystemAppearanceTests`).
- Git, root-folder and error colours are at least 4.5:1 on a panel, and every row colour is on the selection too (`IDEVisualTokenTests`).
- **Match System** switches one light and one dark pair (UI and editor). It is off until chosen.
- **Increase Contrast** strengthens text and edges in the interface as well as in the editor.
- Menus, alerts and file panels take the scheme's brightness (`IDESystemAppearance`).
- The Welcome page keeps the dark palette while an animated backdrop shows, because every backdrop is drawn for dark.

## Not covered
PhotoEditor has its own dark `PhotoStudio` tokens. Raw `NSColor`s remain in the flame graph and the HTTP highlighter. Fixed sizes remain in
feature folders outside `check-design-tokens.sh`'s list.
