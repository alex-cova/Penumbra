# Manual verification checklist

Everything below is **Unverified**: no item has been performed by a person on a running Umbra, and none may be marked
Verified until someone records who ran it, on what macOS and hardware, and the result. The automated tests cited in
`PARITY_MATRIX.md` use simulated input (`setMarkedText`, synthesized key events, direct tick calls) and do not stand in
for these.

| # | Check | How | Expected | Status |
| --- | --- | --- | --- | --- |
| 1 | Dead keys | ABC – Extended: ⌥E then `e` | `é`; one undo step; no stray `´` | Unverified |
| 2 | Japanese (Kana) | type `kanji`, Space to convert, Return | candidate window under the caret, committed text correct, one undo step | Unverified |
| 3 | Chinese (Pinyin) | type `nihao`, pick a candidate with a number key | same | Unverified |
| 4 | Korean (2-Set) | type `ㅎㅏㄴ` | syllable composes in place; Backspace decomposes before deleting | Unverified |
| 5 | IME with several carets | ⌥-click two lines, compose in Japanese | composition appears at both carets, commit leaves both | Unverified |
| 6 | Edit during composition | start composing, trigger Format Document / a code action | nothing applied, composition intact (`TextEditApplicator` refuses) | Unverified |
| 7 | Emoji picker | ⌃⌘Space, choose 👨‍👩‍👧 | inserted whole; one Backspace removes it whole | Unverified |
| 8 | Unicode Hex Input | ⌥ + `0041` | `A` | Unverified |
| 9 | Press-and-hold accents | hold `e` | accent popup, selection inserts | Unverified |
| 10 | VoiceOver, text area | VO on, arrow through a file | each line read; caret movement announced | Unverified |
| 11 | VoiceOver, selection | Shift+arrows | selection change announced | Unverified |
| 12 | VoiceOver, new commands | run Reverse Lines, Unwrap, Select Inside | result announced or discoverable | Unverified |
| 13 | Indentation guides | open a nested Java file, Core Graphics and Metal modes | guides at each level, through blank lines, same positions in both backends | Unverified |
| 14 | Guides while scrolling | scroll a 100k-line file quickly | no tearing or lag | Unverified |
| 15 | Bracket highlight | caret after `(` in code, in a string, in a comment | partner highlighted only for code brackets | Unverified |
| 16 | Drag autoscroll | drag a selection below the window, hold still | view keeps scrolling; stops at the end of the file and on release | Unverified |
| 17 | Page Up / Down | in a long file, with and without Shift | caret and view move a page | Unverified |
| 18 | Enter continuation | `//` comment and Markdown list in the app | continued; empty item ends the list | Unverified |
| 19 | Smart Backspace, paste re-indent | space-indented file | stops at indent levels; pasted block re-indented | Unverified |
| 20 | Smoothness at 120 Hz | ProMotion display, scroll and type in a large file | no visible stutter | Unverified |
| 21 | Keybinding file | add a bad entry to `keybindings.json` | entry ignored, problem logged (no UI yet) | Unverified |

Record results as `date, macOS version, hardware, result, who`, one line per check, below this table when performed.
