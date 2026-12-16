; theme-language: terraform
; Penumbra's own highlights for Terraform (tree-sitter-hcl ships none).
; The earlier pattern wins, so specific patterns come first.

(comment) @comment

; Block types (`resource`, `variable`, `module` …) and attribute names.
(block (identifier) @keyword)
(attribute (identifier) @property)
(object_elem key: (expression (variable_expr (identifier) @property)))
(get_attr (identifier) @property)

(function_call (identifier) @function)

((variable_expr (identifier) @variable.builtin)
 (#match? @variable.builtin "^(var|local|module|data|each|count|path|terraform|self)$"))

((variable_expr (identifier) @type.builtin)
 (#match? @type.builtin "^(string|number|bool|any|list|map|set|object|tuple)$"))

["for" "in" "if" "else" "endif" "endfor"] @keyword

(numeric_lit) @number
(bool_lit) @constant.builtin
(null_lit) @constant.builtin

; The literal parts only, so that interpolations keep their own colours.
(template_literal) @string
[
  (quoted_template_start)
  (quoted_template_end)
  (heredoc_start)
  (heredoc_identifier)
] @string

(template_interpolation_start) @punctuation
(template_interpolation_end) @punctuation

[
  "=" "==" "!=" "<" ">" "<=" ">=" "&&" "||" "!" "+" "-" "*" "/" "%" "?" ":" "=>"
] @operator

[
  (block_start)
  (block_end)
  (object_start)
  (object_end)
  (tuple_start)
  (tuple_end)
  "(" ")" "[" "]" "," "." "{" "}"
] @punctuation
