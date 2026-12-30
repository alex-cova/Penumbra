# The vendored Java grammar

`Sources/TreeSitterJava/src/parser.c` is generated from [tree-sitter-java](https://github.com/tree-sitter/tree-sitter-java)
v0.23.5 (`94703d5`) with the changes below, for Java 25 syntax:

- `import module M;` (JEP 511).
- Statements before `this(…)` or `super(…)` in a constructor (JEP 513).

To regenerate, apply the patch to a clone of that tag and run tree-sitter CLI 0.24.4, which reproduces the upstream
`parser.c` byte for byte from the unpatched grammar:

```sh
tree-sitter generate --abi 14
tree-sitter test
cp src/parser.c <repo>/Sources/TreeSitterJava/src/parser.c
```

```diff
--- a/grammar.js	2026-12-30 14:21:51
+++ b/grammar.js	2026-12-30 14:24:32
@@ -840,9 +840,11 @@
 
     import_declaration: $ => seq(
       'import',
-      optional('static'),
-      $._name,
-      optional(seq('.', $.asterisk)),
+      choice(
+        // `import module java.base;` (JEP 511).
+        seq('module', $._name),
+        seq(optional('static'), $._name, optional(seq('.', $.asterisk))),
+      ),
       ';',
     ),
 
@@ -976,10 +978,10 @@
       field('parameters', $.formal_parameters),
     ),
 
+    // Statements may come before `this(…)` or `super(…)` (JEP 513).
     constructor_body: $ => seq(
       '{',
-      optional($.explicit_constructor_invocation),
-      repeat($.statement),
+      repeat(choice($.statement, $.explicit_constructor_invocation)),
       '}',
     ),
 
```
