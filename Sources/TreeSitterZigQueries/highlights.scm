; theme-language: zig
; From tree-sitter-zig 6479aa1 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

((comment) @comment.documentation
  (#match? @comment.documentation "^//!"))

(comment) @comment @spell

(payload
  "|" @punctuation.bracket)

[
  ";"
  "."
  ","
  ":"
  "=>"
  "->"
] @punctuation.delimiter

[
  "["
  "]"
  "("
  ")"
  "{"
  "}"
] @punctuation.bracket

(escape_sequence) @string.escape

(boolean) @boolean

(float) @number.float

(integer) @number

([
  (string)
  (multiline_string)
] @string
  (#set! "priority" 95))

(character) @string

[
  "="
  "*="
  "*%="
  "*|="
  "/="
  "%="
  "+="
  "+%="
  "+|="
  "-="
  "-%="
  "-|="
  "<<="
  "<<|="
  ">>="
  "&="
  "^="
  "|="
  "!"
  "~"
  "-"
  "-%"
  "&"
  "=="
  "!="
  ">"
  ">="
  "<="
  "<"
  "&"
  "^"
  "|"
  "<<"
  ">>"
  "<<|"
  "+"
  "++"
  "+%"
  "-%"
  "+|"
  "-|"
  "*"
  "/"
  "%"
  "**"
  "*%"
  "*|"
  "||"
  ".*"
  ".?"
  "?"
  ".."
] @operator

[
  "volatile"
  "allowzero"
  "noalias"
  "addrspace"
  "align"
  "callconv"
  "linksection"
  "pub"
  "inline"
  "noinline"
  "extern"
  "comptime"
  "packed"
  "threadlocal"
] @keyword.modifier

[
  "try"
  "catch"
] @keyword.exception

[
  "usingnamespace"
  "export"
] @keyword.import

[
  "for"
  "while"
  "break"
  "continue"
] @keyword.repeat

[
  "if"
  "else"
  "switch"
] @keyword.conditional

"return" @keyword.return

[
  "and"
  "or"
  "orelse"
] @keyword.operator

"fn" @keyword.function

[
  "async"
  "await"
  "suspend"
  "nosuspend"
  "resume"
] @keyword.coroutine

[
  "struct"
  "union"
  "enum"
  "opaque"
] @keyword.type

[
  "asm"
  "defer"
  "errdefer"
  "test"
  "error"
  "const"
  "var"
] @keyword

(calling_convention
  (identifier) @variable.builtin)

((identifier) @variable.builtin
  (#eq? @variable.builtin "_"))

[
  "c"
  "..."
] @variable.builtin

(variable_declaration
  (identifier) @module
  (builtin_function
    (builtin_identifier) @keyword.import
    (#match? @keyword.import "^(@import|@cImport)$")))

(function_declaration
  name: (identifier) @function)

(call_expression
  function: (field_expression
    member: (identifier) @function.call))

(call_expression
  function: (identifier) @function.call)

(builtin_identifier) @function.builtin

(initializer_list
  (assignment_expression
    left: (field_expression
      .
      member: (identifier) @property)))

(container_field
  name: (identifier) @property)

(field_expression
  (_)
  member: (identifier) @property)

(field_initializer
  .
  (identifier) @property)

(break_label
  (identifier) @label)

(block_label
  (identifier) @label)

(enum_declaration
  (container_field
    type: (identifier) @constant))

(field_expression
  .
  member: (identifier) @constant)

[
  "null"
  "unreachable"
  "undefined"
] @constant.builtin

((identifier) @constant
  (#match? @constant "^[A-Z][A-Z_0-9]+$"))

[
  (builtin_type)
  "anyframe"
] @type.builtin

(variable_declaration
  (identifier) @type
  "="
  [
    (struct_declaration)
    (enum_declaration)
    (union_declaration)
    (opaque_declaration)
  ])

((identifier) @type
  (#match? @type "^[A-Z_][a-zA-Z0-9_]*"))

(parameter
  type: (identifier) @type)

(payload
  (identifier) @variable.parameter)

(parameter
  name: (identifier) @variable.parameter)

(identifier) @variable
