; theme-language: lua
; From tree-sitter-lua 10fe005 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

(escape_sequence) @string.escape

(string) @string

(number) @number

(hash_bang_line) @keyword

(comment) @comment

(function_call
  (identifier) @function.builtin
  (#any-of? @function.builtin
    ; built-in functions in Lua 5.1
    "assert" "collectgarbage" "dofile" "error" "getfenv" "getmetatable" "ipairs" "load" "loadfile"
    "loadstring" "module" "next" "pairs" "pcall" "print" "rawequal" "rawget" "rawset" "require"
    "select" "setfenv" "setmetatable" "tonumber" "tostring" "type" "unpack" "xpcall"))

(function_call
  name: [
    (identifier) @function.call
    (dot_index_expression
      field: (identifier) @function.call)
    (method_index_expression
      method: (identifier) @function.call)
  ])

(table_constructor
  (field
    name: (identifier) @function
    value: (function_definition)))

(assignment_statement
  (variable_list
    .
    name: [
      (identifier) @function
      (dot_index_expression
        field: (identifier) @function)
    ])
  (expression_list
    .
    value: (function_definition)))

(function_declaration
  name: (method_index_expression
    method: (identifier) @function))

(function_declaration
  name: [
    (identifier) @function
    (dot_index_expression
      field: (identifier) @function)
  ])

(parameters
  (identifier) @parameter)

(table_constructor
  [
    "{"
    "}"
  ] @constructor)

(dot_index_expression
  field: (identifier) @property)

(field
  name: (identifier) @property)

[
  (false)
  (true)
] @boolean

(nil) @constant.builtin

(vararg_expression) @constant

((identifier) @constant
  (#match? @constant "^[A-Z][A-Z_0-9]*$"))

(variable_list
  (attribute
    "<" @punctuation.bracket
    (identifier) @attribute
    ">" @punctuation.bracket))

((identifier) @variable.builtin
  (#eq? @variable.builtin "self"))

(identifier) @variable

[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
] @punctuation.bracket

[
  ";"
  ":"
  ","
  "."
] @punctuation.delimiter

[
  "and"
  "not"
  "or"
] @keyword.operator

"=" @operator

(unary_expression
  operator: _ @operator)

(binary_expression
  operator: _ @operator)

(function_definition
  [
    "function"
    "end"
  ] @keyword.function)

(function_declaration
  [
    "function"
    "end"
  ] @keyword.function)

(for_statement
  [
    "for"
    "do"
    "end"
  ] @keyword)

(else_statement
  [
    "else"
    "end"
  ] @keyword)

(elseif_statement
  [
    "elseif"
    "then"
    "end"
  ] @keyword)

(if_statement
  [
    "if"
    "elseif"
    "else"
    "then"
    "end"
  ] @keyword)

(repeat_statement
  [
    "repeat"
    "until"
  ] @keyword)

(while_statement
  [
    "while"
    "do"
    "end"
  ] @keyword)

(do_statement
  [
    "do"
    "end"
  ] @keyword)

(break_statement) @keyword

(label_statement) @label

[
  "goto"
  "in"
  "local"
  "global"
] @keyword

"return" @keyword.return
