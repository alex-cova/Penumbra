# Remaining issues

## Open, known
| ID | Pri | Issue |
|---|---|---|
| R-01 | P2 | An edit made by code while an input method is composing text is dropped (F-09). |
| R-02 | P2 | Closing a window with several unsaved files asks about each one, not once for all (F-10). |
| R-03 | P2 | `IDEAgentConversation.swift` is 4,624 lines (F-12). Splitting it now would open about 150 private members to the module. |
| R-04 | P2 | Umbra is English-only. It has no localization system. |
| R-05 | P3 | Paste does not re-indent the pasted lines (F-09). |
| R-06 | P3 | Consoles keep their text colours when Increase Contrast is switched while they are open, until the theme changes. |
| R-07 | P3 | At the smallest window with the agent open, the bottom panel's toolbar is cut on the right. |
| R-08 | P3 | A Java file closed at the moment its project is being checked again can still be analysed once more. |
| R-09 | P3 | The locking inside the app's `@unchecked Sendable` classes was not reviewed, only screened (F-20). |

## Needs a person or another setup
VoiceOver speech and reading order; real input methods and dead keys; several displays; Intel or slower Macs; the live ACP agents;
signing, notarization, the updater, and a first launch on a clean Mac.

The 20 agent UI tests: run `Scripts/ci-acp-ui-tests.sh` and enter the password when macOS asks to enable Automation Mode.

## Tools
- `swiftlint` is not installed on this Mac, so `check-lint.sh` did not run.
