; theme-language: r
; From tree-sitter-r 58a2279 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

(ERROR) @error

[
  (null)
  (inf)
  (nan)
  (na)
  (dots)
  (dot_dot_i)
] @constant.builtin

[
  (true)
  (false)
] @boolean

[
  "while"
  "repeat"
  "for"
] @keyword

[
  "if"
  "else"
] @keyword

[
  "in"
  (next)
  (break)
] @keyword

(function_definition name: "\\" @operator)

(function_definition name: "function" @keyword.function)

(call
    function: (namespace_operator rhs: (identifier) @function)
)

(namespace_operator lhs: (identifier) @namespace)

(arguments (argument name: (identifier) @variable.parameter))

(parameters (parameter name: (identifier) @variable.parameter))

(
    (call function: (identifier) @keyword)
    (#eq? @keyword "return")
)

(call function: (identifier) @function)

(binary_operator
    lhs: (identifier) @function
    operator: "="
    rhs: (function_definition)
)

(binary_operator
    lhs: (identifier) @function
    operator: "<-"
    rhs: (function_definition)
)

(identifier) @variable

(comma) @punctuation.delimiter

[
  "("  ")"
  "{"  "}"
  "["  "]"
  "[[" "]]"
] @punctuation.bracket

[
  "?" ":=" "=" "<-" "<<-" "->" "->>"
  "~" "|>" "||" "|" "&&" "&"
  "<" "<=" ">" ">=" "==" "!="
  "+" "-" "*" "/" "::" ":::"
  "**" "^" "$" "@" ":" "!"
  "special"
] @operator

(comment) @comment

(string (string_content (escape_sequence) @string.escape))

(string) @string

(complex) @number

(float) @number

(integer) @number
