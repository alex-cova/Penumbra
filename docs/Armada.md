# Armada Dark and highlight styles

[Implementation plan and handoff](ARMADA_THEME_PLAN.md) · [Source comparison](ArmadaDark.csv) · [Bundled query inventory](ArmadaCaptures.csv)

The reference is Armada Dark, scheme 142, IDEA 2026.3.1.0.0, parent Darcula. Regenerate the CSV files from the repository root with `python3 Scripts/armada-audit.py /path/to/Armada_Dark.icls`. This is a reporting tool. Umbra still loads JSON themes.

| Status | Entries | Interpretation |
| --- | ---: | --- |
| Exact | 94 | Matching explicit values for the listed role. Other inherited formatting and capture coverage are unverified. |
| Approximate | 49 | Shared capture, partial coverage or a base value without a confirmed language mapping. |
| Unsupported | 285 | No verified binding. The matrix records which capability is missing. |
| Unresolved | 58 | 49 empty styles and nine missing base attributes. |
| Outside editor | 154 | Identified IDE surfaces such as the terminal and debugger. |

The inventory lists query names, including predicate helpers. A name alone does not establish that it wins overlapping captures. The matrix retains original effect numbers and base references. Darcula defaults, smart casts, debugger state, reassignment and error-stripe styling are not inferred. The generic keyword color is explicit but the inherited font weight is uncertain, so Armada keeps the existing keyword weight.

## Audit of the initial 476 gaps

The second pass identified 19 exact matches and 14 approximations. It separated 92 additional IDE surfaces and 58 unresolved source entries. The first Java and Kotlin semantic pass added three exact Java mappings and two Kotlin approximations. The JavaScript pass added two exact mappings, labels and parentheses, and moved global variables to an approximation. The remaining 285 entries break down as follows.

| Missing capability | Entries |
| --- | ---: |
| Distinct verified capture | 107 |
| Dedicated grammar or plugin | 65 |
| Editor overlays such as inlays and folding | 37 |
| Editor chrome roles | 28 |
| Semantic or project context | 25 |
| Diagnostic and search styling | 23 |

These are coverage estimates based on query inspection and explicit source channels. The source fixture test checks every exact channel against the resolved palette. Separate grammar tests check the actual rendered token colors for representative samples. For example, TOML dates use `string.special`, while Rust boolean and numeric literals share `constant.builtin`. Applying the boolean color to that shared Rust capture would also recolor numbers, so that distinction remains open.

## Custom themes

Add either or both optional sections to a complete palette. Colors use six-digit RGB.

```json
{
  "highlights": {
    "string.escape": { "foreground": "#82D2CE" },
    "keyword": { "fontTraits": [] },
    "markup.quote": { "background": "#2A2B2D" },
    "markup.strikethrough": { "effect": "strikethrough", "effectColor": "#909194" }
  },
  "languages": {
    "kotlin": {
      "highlights": {
        "function.declaration": { "fontTraits": ["bold"] },
        "constant.enum": { "fontTraits": ["italic"] }
      }
    }
  }
}
```

Each field resolves independently. The grammar-specific exact name and its dotted parents precede global names and parents, then the existing palette defaults. An empty trait list clears theme traits. Font traits support bold and italic. Effects support underline, dotted, wavy and strikethrough. An absent effect color uses the syntax foreground.

Queries declare their grammar with a `; theme-language: kotlin` comment. The last declaration wins in combined queries. Injected syntax uses its own query. Shared grammars use the same style key, including HTML for XML, CSS for SCSS, and Java for Groovy. Semantic providers use the document grammar. Semantic foreground, background and effect each override the corresponding syntax style within the reported range. Missing channels retain syntax styling. Removing semantic tokens restores the syntax result. Fonts remain syntax-driven to keep layout stable.

### Java and Kotlin semantic coverage

Java distinguishes static method declarations, instance fields, constructor declarations and annotation types. Annotation argument keys retain their syntax color. Qualified enum entries resolve when the enum is declared in the file and the qualifier is unambiguous.

Kotlin tracks file properties, instance properties, parameters and local bindings. Armada uses a straight underline in #555558 for resolved mutable bindings, an approximation of effect 1. Top-level declarations use italic #AF9CFF. References retain their syntax font. The provider handles simple this-qualified properties and skips arbitrary receiver members and named argument labels. It has no classpath or receiver type inference.

Scope handling follows Kotlin's own rules where the file alone settles them. Destructured names, loop variables and `when` subjects become visible after their initializer, iterable or subject, so `for (row in row)` colors the iterable as the outer `row`. Plain constructor parameters reach property initializers, `init` blocks and delegation only. Accessors see class members but not constructor parameters, and `field` keeps its syntax color. Inside an extension function, an extension accessor or a lambda that may carry a receiver, members and file properties are left to the grammar, because an implicit receiver could own the name. Lambdas from the standard library that pass `it` instead of a receiver, such as `let`, `map` and `forEach`, keep resolution. Locals and parameters always win. Ranges stay correct after characters outside the Basic Multilingual Plane, and a cancelled request returns nothing.

Token backgrounds and effects enter the editor's existing fragment highlight list before transient highlights. Diagnostic underlines suppress intersecting token underlines for that run. Selection and marked text retain their existing compositing paths. The settings sample uses attributed text and does not reproduce custom Metal decorations.

### JavaScript coverage

The grammar colors statement labels, parentheses and parameter declarations, including defaults, rest parameters and destructured names. `this.x` and fields declared without `static` use `property.instance`. Static fields keep `property`. Other receivers stay `property`, because the grammar cannot tell an instance from a module object.

The TypeScript provider, which also serves JavaScript, marks module-level variables as `variable.global` unless their value is a function or class, which the grammar already colors as a function. It also marks class and interface fields as `property.instance` unless they are static. Armada colors these only in JavaScript. TypeScript keeps its own palette, so its parentheses and globals look as before. Older palettes have no `variable.global` color and resolve `property.instance` to `property`, so they are unchanged.

## Visual reference

The top row shows Hextech Dark and Tomorrow. The bottom row shows Armada Dark and Hextech Light. Each panel contains Swift, Java, Kotlin, JavaScript, TypeScript, Python, JSON and HTML in order. These are rendered syntax samples without semantic services.

![Four theme comparison](ArmadaPreview.png)

## P0 closed · 2026-12-16

The source audit covers all 640 entries. The focused debug suite passed 93 tests with one opt-in profile skipped, including live Metal pixel checks among the passing tests. The standalone release harness recorded zero blocking GPU waits in the 120,000-line Armada run. All four smaller-file comparisons finished within the 5% investigation threshold in the [paired follow-up](#small-file-follow-up). The full release XCTest target still references debug-only APIs. Release performance conclusions here use the standalone harness.

### Resolved syntax styles

Whole-string highlighting, including the Settings preview, uses cached styles. Interactive lines still resolve named styles. Each Tree-sitter query owns an immutable catalog of capture names and component counts. Capture IDs are local to that catalog. A palette theme resolves all the names, including fallback and unstyled captures, on first use. The resulting table contains foreground colors, font overrides, traits and decorations. Contiguous captures from one query use the same table without repeated locking. JavaScript and CSS embedded in HTML select their own catalogs.

The theme retains up to 64 tables. On overflow it clears the cache before inserting the new table. An active highlight pass keeps its current table alive. The table references only immutable metadata and resolved values. Changing the theme, font or heading scale creates a new palette theme with its own cache. Custom themes and semantic overlays continue to use named lookups.

### Verification

The focused debug suite checked palette compatibility, grammar captures, semantic precedence, token decorations and Metal. The hosted pixel test samples the presented layer, checks saturated background and effect colors inside repeated string tokens, and compares with an unstyled control. It covers straight, wavy and dotted underlines and strikethrough. The opt-in renderer profile is separate.

Reproduce the release checks with a display and Metal device available. The optional theme ID selects an actual palette and the Java grammar. Omitting it preserves each command's original defaults.

```sh
swift build -c release --product PerfHarness
for theme in hextech-dark armada-dark; do
    .build/release/PerfHarness enter-session synthetic --theme "$theme" --lines 120000 --samples 15
    .build/release/PerfHarness metal-waits synthetic --theme "$theme" --lines 120000 --frames 120
done
```

[Release measurements](ArmadaBenchmarks.csv) compare palettes in the same editor build for each phase. Times are medians of per-process medians except for paste, which runs once per process. Memory figures are snapshots of malloc bytes in use, not a leak test. The size column is the requested synthetic Java line count. Enter measures insertion plus layout, page scroll includes display, and step scroll uses 400 movements of 24 points.

The initial sweep included concurrent build or benchmark activity, especially at smaller sizes. It prompted investigation of the extra Core Text run scan. The optimized sweep was run serially after restricting that scan to grammars with decorations or potential injections. Compare themes within that sweep. Timing differences between sweeps cannot be attributed exclusively to this change. Neither sweep establishes a pre-feature baseline for unchanged themes.

The serial sweep used three processes per theme for 1,000 and 10,000 lines and one each for 50,000 and 120,000. The 120,000-line Armada run showed no blocking GPU waits across first paint, paced and unpaced scrolling, typing and jumps. Page and step scrolling stayed within 5% of Hextech or faster at all four sizes. Four smaller-file measurements warrant follow-up. Fresh mid-file Enter at 1,000 lines took 0.113 ms longer. At 10,000 lines, mid-file Enter after scrolling took 0.145 ms longer, Enter with markers took 0.094 ms longer, and the 5,000-line paste took 0.439 ms longer. The larger files did not show the same pattern. Use paired runs with alternating theme order before attributing the differences to a particular code path.

### Small-file follow-up

[Paired release timings and renderer counters](ArmadaPairedTimings.csv) cover eight pairs per size, each in a fresh process with Metal active. Hextech Dark ran first in odd pairs and Armada Dark in even pairs. Use the same release executable for both. Run `enter-session synthetic --lines 1000 --samples 15 --enter-only` and then `enter-session synthetic --lines 10000 --samples 15`, adding `--theme` for each member of the pair. The 1,000-line run stops after the fresh Enter measurements. Each 10,000-line run includes one paste.

| Operation | Hextech median (ms) | Armada median (ms) | Median paired change | Pairs slower with Armada |
| --- | ---: | ---: | ---: | ---: |
| 1k fresh mid-file Enter | 1.118 | 1.085 | −1.6% | 4/8 |
| 10k mid-file Enter after scrolling | 1.148 | 1.150 | −0.7% | 3/8 |
| 10k mid-file Enter with markers | 1.209 | 1.210 | +0.2% | 4/8 |
| 10k paste of 5,000 lines | 6.462 | 6.246 | −2.8% | 0/8 |

The change column takes the median of the eight within-pair percentages. It can differ from the ratio of the two column medians. The earlier four slowdowns did not reproduce at the 5% threshold. Individual runs varied. For example, fresh Enter ranged from 10.8% faster to 14.2% slower. Both 10k Enter cases had matching glyph extract, decoration and live handle counters in every pair. Fresh Enter had matching decoration counts but differing glyph extracts in four pairs. All three Enter comparisons changed direction when grouped by which theme ran first. Eight pairs do not establish a causal ordering effect or rule out smaller regressions.

#### Isolating palette resolution

A separate optimized Swift probe linked the release editor objects. It decoded Armada with all combinations of the global and language dictionaries present or removed, keeping the base palette fixed. A representative 36-capture Java sequence included keywords, dotted method names, parameters, punctuation, literals and variables. All four variants returned identical colors and traits for that sequence. No annotation, escape or type-parameter overrides matched. Each measured batch repeated the sequence 2,000 times. Results are medians of 12 batches per variant after warm-up with balanced order. Each row was timed separately.

| Nanoseconds per capture | Neither dictionary | Global only | Languages only | Both |
| --- | ---: | ---: | ---: | ---: |
| Foreground | 186 | 341 | 368 | 532 |
| Font traits | 162 | 161 | 184 | 184 |
| Both calls | 345 | 496 | 548 | 716 |

Most extra time is spent checking foreground overrides that miss. In `PaletteTheme`, a miss walks the dotted name for Java, then again for global overrides, before the base palette lookup. The measured increment is about 0.37 ms per 1,000 lookups of this mix. This probe excludes parsing, decoration resolution, layout and GPU work. It does not establish the lookup count per edit or explain the original editor timing differences. The capture-table experiment below measures the full syntax pass, including parsing, with the same palette on both sides.

### Capture-table experiment

The release comparison used Armada Dark throughout. Each pair launched two fresh processes in alternating order. The baseline predates both the immutable query catalog and the resolved-style cache. The first prototype enabled the cache for both interactive lines and whole strings. The final version limits it to whole strings.

The probe highlighted 100 repetitions of a Java class with an annotation, typed parameters and arithmetic, or 100 HTML fragments containing a JavaScript function and a CSS rule. Each process discarded its first pass and reported the median of seven more. The editor exercise used 400 repetitions in a 1080 × 700 Metal window. It measured state creation through layout and display, then 55 scroll steps of 110 points and 35 single-character edits with deletion between samples. The opening measurement is a CPU-side operation, not time to first visible pixel. Malloc snapshots reflect process-wide memory in use after editing. They include the earlier Java workload in the HTML case.

Across 12 pairs the first prototype cut median paired highlighting time by 24.8% for Java and 31.7% for HTML. However, HTML scroll steps took 18.4% longer and Java edits took 5.6% longer. Eight additional pairs with deferred presentation disabled reduced those differences to 4.2% and 1.2%. The display timing was variable. These measurements do not isolate a cause. The shipped scope keeps the interactive resolver unchanged and retains the shared query catalog.

[Paired cache measurements](ArmadaCaptureCache.csv) include the first prototype, the synchronous presentation check, and the final whole-string implementation. The table gives median within-pair changes for the six final pairs. Negative values mean less time or memory. All 12 final processes produced the same number of attributed runs for each input.

| Input | Highlight | Open and layout | Scroll | Edit | Malloc in use |
| --- | ---: | ---: | ---: | ---: | ---: |
| Java | −23.2% | −0.5% | −0.4% | +2.5% | +0.5% |
| HTML with JS and CSS | −31.1% | +1.6% | +1.1% | +3.9% | +0.2% |

These results support caching whole strings. They do not establish faster interactive editing. Revisit interactive caching only after isolating the default-renderer scrolling difference.
