# Third-party notices

Penumbra itself is licensed under the Apache License 2.0 (see [LICENSE](LICENSE)); it is a macOS port of
[simonbs/Runestone](https://github.com/simonbs/Runestone).

## Markdown preview dependencies

The markdown preview (`MarkdownPreviewController`) renders Mermaid diagrams through Luna,
a first-party package under `Packages/Luna/` (Apache 2.0, see `Packages/Luna/LICENSE`).
It is compiled as a local SPM path target, not fetched from GitHub at build time.

Luna's graph layout (`Sources/Luna/Mermaid/src_luna_layout.swift`, engine in
`Sources/Luna/Layout/`) ports the layered, compound and lane layouts, the
preprocessing and the YAML subset from [obsidianmd/pele](https://github.com/obsidianmd/pele)
(MIT, Copyright (c) 2026 kepano), commit `8603bf3313ad`; see `Packages/Luna/NOTICE`.
The former ElkSwift (Eclipse Public License 2.0) dependency has been removed.

Textual, ConcurrencyExtras, and SwiftUIMath are also vendored under `Vendor/` for future use;
only Luna is wired into the build today.

## Umbra on-device models (MLX)

Umbra's agent can run models downloaded from Hugging Face on the Mac's own GPU. This is compiled into
Umbra only (`Packages/AgentKitMLX`), never into `Penumbra` or `EditorIntelligence`. The model search and
download code is ported from the author's Hextech app.

| Component | Source | License |
| --- | --- | --- |
| MLX Swift | [ml-explore/mlx-swift](https://github.com/ml-explore/mlx-swift) (includes MLX and MLX-C) | MIT |
| MLX Swift LM | [ml-explore/mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm) | MIT |
| swift-transformers | [huggingface/swift-transformers](https://github.com/huggingface/swift-transformers) | Apache License 2.0 |
| swift-jinja | [huggingface/swift-jinja](https://github.com/huggingface/swift-jinja) | Apache License 2.0 |
| yyjson | [ibireme/yyjson](https://github.com/ibireme/yyjson) | MIT |
| swift-crypto, swift-asn1 | [apple/swift-crypto](https://github.com/apple/swift-crypto), [apple/swift-asn1](https://github.com/apple/swift-asn1) | Apache License 2.0 |
| EventSource | [mattt/EventSource](https://github.com/mattt/EventSource) | MIT |

Model weights are not part of Umbra. Each model has its own license, shown on its Hugging Face page,
and is the user's to accept; gated models need the user's own access token.

## Umbra Java coverage (JaCoCo)

Run with Coverage starts the user's program or tests with the JaCoCo agent and reads the report the
JaCoCo command line tool writes. Both jars are resources of the Umbra app, fetched at build time by
`Umbra/Sources/Umbra/Tools/JaCoCo/fetch.sh` (pinned release, SHA-256 checked) from Maven Central, run as
child processes, and never linked into `Penumbra`, `EditorIntelligence` or `JavaIntelligence`.

| Component | Source | License |
| --- | --- | --- |
| JaCoCo agent (`org.jacoco.agent`, runtime) and command line tool (`org.jacoco.cli`, nodeps) | [jacoco/jacoco](https://github.com/jacoco/jacoco), 0.8.15 | Eclipse Public License 2.0 |

JaCoCo stays under EPL-2.0 in binary distributions; its source is available from the project above.
Profiling uses Java Flight Recorder and the `jfr` tool of the user's own JDK, and bundles nothing.

## Umbra split views

Umbra's split panes (`Umbra/Sources/Umbra/SplitView/`) are vendored from
[stevengharris/SplitView](https://github.com/stevengharris/SplitView), MIT (see
`Umbra/Sources/Umbra/SplitView/LICENSE`), by way of the Hextech app. They are compiled into the Umbra
app only, not into `Penumbra`.

## Umbra welcome backgrounds (React Bits)

Umbra's welcome-page animated backgrounds (`Umbra/Sources/Umbra/WelcomeBackgrounds/`) are
native Metal and SwiftUI ports inspired by [davidhdev/react-bits](https://github.com/davidhdev/react-bits)
(MIT + Commons Clause; see upstream `LICENSE.md`). The ported shaders and effects are used
inside the Umbra app only, not redistributed as a standalone component library. Aero Shards
is an Umbra approximation — the upstream component uses the `vgpu` runtime and was not
ported line-for-line.

The **Balatro** background is not from React Bits: it is a Metal port of the paint-swirl
shader by localthunk ([playbalatro.com](https://www.playbalatro.com)), kept with its
original colours and constants and credited in `IDEWelcomeShaderMetalSource.swift`. No
license file accompanies the original shader.

## Umbra terminal (Ghostty libghostty-vt)

Umbra's terminal backend links `libghostty-vt`, the VT parser/emulator core of
[ghostty-org/ghostty](https://github.com/ghostty-org/ghostty) (MIT, (c) 2024
Mitchell Hashimoto and Ghostty contributors), as a prebuilt
`Umbra/Vendor/GhosttyVt.xcframework` binary target of the `Umbra` target only —
never of `Penumbra` or `EditorIntelligence`. The binary is the official
libghostty-vt 1.0.1 XCFramework
([ghostty-vt-1.0.1.xcframework.zip](https://release.files.ghostty.org/libghostty-vt/1.0.1/ghostty-vt-1.0.1.xcframework.zip),
SHA256 `c0f9631277f726154c8f521954d17cdc41aac4626fc0df8cf925a19ee58e829b`,
tag `vt-1.0.1`, commit `108cacb17ed8990840cd14abfce43d8ed8503ca1`), with the
bundle directory renamed to `GhosttyVt.xcframework`. Umbra links the macOS
arm64 + x86_64 slice. The zip's iOS slices are kept so the tree matches the
release. PTY spawning, grid rendering and key encoding are Umbra's own code
(`Umbra/Sources/Umbra/Terminal/`).

## Umbra project wizard (Xcode project format)

Umbra's New Project wizard and Xcode project system (`Umbra/Sources/Umbra/ProjectWizard/`,
`Umbra/Sources/Umbra/Projects/IDEXcodeProject*.swift`) read and write Xcode 27's `project.xcproj` with
[apple/xcode-project-format](https://github.com/apple/xcode-project-format) (`XcodeProjectFormat`).
It is fetched as a SwiftPM dependency of the `Umbra` target only, not of `Penumbra` or
`EditorIntelligence`.

| Component | Source | License |
| --- | --- | --- |
| XcodeProjectFormat | [apple/xcode-project-format](https://github.com/apple/xcode-project-format) | Apache License 2.0 with Runtime Library Exception |

## Swift intelligence (swift-syntax)

`SwiftIntelligence` parses Swift with [swiftlang/swift-syntax](https://github.com/swiftlang/swift-syntax)
(`SwiftSyntax`, `SwiftParser`, `SwiftLexicalLookup`) for the work that must be exact about the grammar:
scope lookup, and later inspections and refactoring edits. It is a SwiftPM dependency of that one target;
`Penumbra`, `EditorIntelligence` and the other libraries do not link it, and it never runs on a keystroke.

| Component | Source | License |
| --- | --- | --- |
| swift-syntax | [swiftlang/swift-syntax](https://github.com/swiftlang/swift-syntax) | Apache License 2.0 with Runtime Library Exception |

## Bundled Tree-sitter grammars

The `PenumbraLanguages`, `PenumbraGraphQLLanguage`, and `PenumbraMarkdownLanguage`
products embed third-party Tree-sitter grammars and highlight queries. Each grammar
keeps the license of its upstream project: all are MIT except Terraform (Apache 2.0).

| Language pack | Grammar source | License |
| --- | --- | --- |
| HTML, JavaScript, JSON, Python, YAML | [simonbs/TreeSitterLanguages](https://github.com/simonbs/TreeSitterLanguages) | MIT |
| CSS, TypeScript | [simonbs/TreeSitterLanguages](https://github.com/simonbs/TreeSitterLanguages) | MIT |
| TOML, SQL, Java, Go, Bash | [simonbs/TreeSitterLanguages](https://github.com/simonbs/TreeSitterLanguages) | MIT |
| Swift | [alex-pinkus/tree-sitter-swift](https://github.com/alex-pinkus/tree-sitter-swift) 0.7.4 | MIT |
| Kotlin | [fwcd/tree-sitter-kotlin](https://github.com/fwcd/tree-sitter-kotlin) | MIT |
| GraphQL | [bkegley/tree-sitter-graphql](https://github.com/bkegley/tree-sitter-graphql) | MIT |
| Markdown | [MDeiml/tree-sitter-markdown](https://github.com/MDeiml/tree-sitter-markdown) | MIT |
| HTTP | [rest-nvim/tree-sitter-http](https://github.com/rest-nvim/tree-sitter-http) | MIT |
| Mermaid | [monaqa/tree-sitter-mermaid](https://github.com/monaqa/tree-sitter-mermaid) | MIT |
| `.gitignore` and similar ignore files | [shunsambongi/tree-sitter-gitignore](https://github.com/shunsambongi/tree-sitter-gitignore) (`src/` from the main branch; the highlight query is Penumbra's own, upstream ships none) | MIT |
| PHP | [tree-sitter/tree-sitter-php](https://github.com/tree-sitter/tree-sitter-php) `c1e1349` (highlight query adapted) | MIT |
| C# | [tree-sitter/tree-sitter-c-sharp](https://github.com/tree-sitter/tree-sitter-c-sharp) `e3971fc` (highlight query adapted) | MIT |
| Scala | [tree-sitter/tree-sitter-scala](https://github.com/tree-sitter/tree-sitter-scala) `d25364a` (highlight query adapted) | MIT |
| Zig | [tree-sitter-grammars/tree-sitter-zig](https://github.com/tree-sitter-grammars/tree-sitter-zig) `6479aa1` (highlight query adapted) | MIT |
| Terraform | [tree-sitter-grammars/tree-sitter-hcl](https://github.com/tree-sitter-grammars/tree-sitter-hcl) `64ad627` (the highlight query is Penumbra's own, upstream ships none) | Apache 2.0 |
| Ruby | [tree-sitter/tree-sitter-ruby](https://github.com/tree-sitter/tree-sitter-ruby) `ad907a6` (highlight query adapted) | MIT |
| R | [r-lib/tree-sitter-r](https://github.com/r-lib/tree-sitter-r) `58a2279` (highlight query adapted) | MIT |
| Lua | [tree-sitter-grammars/tree-sitter-lua](https://github.com/tree-sitter-grammars/tree-sitter-lua) `10fe005` (highlight query adapted) | MIT |
| Dart | [UserNobody14/tree-sitter-dart](https://github.com/UserNobody14/tree-sitter-dart) `0038280` (highlight query adapted) | MIT |

The TOML/SQL/Java/Go/Bash and Kotlin `*Penumbra` wrapper targets were migrated
from Hextech's former `Vendor/PenumbraLanguages` package; the Kotlin wrapper is
hand-written to match the other language targets since simonbs/TreeSitterLanguages
does not ship Kotlin. The Swift grammar is vendored from alex-pinkus/tree-sitter-swift
0.7.4 (`Sources/TreeSitterSwift/VERSION`); its highlight queries ship with that
grammar.

### PHP, C#, Scala, Zig, Ruby, R, Lua and Dart grammars

- PHP: Copyright (c) 2017 Josh Vera, GitHub
- C#: Copyright (c) 2014-2023 Max Brunsfeld, Damien Guard, Amaan Qureshi, and contributors.
- Scala: Copyright (c) 2018 Max Brunsfeld and GitHub
- Zig: Copyright (c) 2024 Amaan Qureshi <amaanq12@gmail.com>
- Ruby: Copyright (c) 2016 Rob Rix
- R: Copyright (c) 2025 tree-sitter-r authors
- Lua: Copyright (c) 2021 Munif Tanjim
- Dart: Copyright (c) 2020-2023 UserNobody14 and others

```
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### tree-sitter-hcl (Terraform)

```
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

### simonbs/TreeSitterLanguages

```
MIT License

Copyright (c) 2021 Simon Støvring

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### alex-pinkus/tree-sitter-swift

```
MIT License

Copyright (c) 2021 alex-pinkus

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
