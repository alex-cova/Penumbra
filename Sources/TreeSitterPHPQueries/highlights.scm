; theme-language: php
; From tree-sitter-php c1e1349 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

"$" @operator

((name) @variable.builtin
 (#eq? @variable.builtin "this"))

(comment) @comment

(float) @number

(integer) @number

(null) @constant.builtin

(boolean) @constant.builtin

[
  (string)
  (string_content)
  (encapsed_string)
  (heredoc)
  (heredoc_body)
  (nowdoc_body)
] @string

(member_access_expression
  name: (name) @property)

(member_access_expression
  name: (variable_name (name)) @property)

(property_element
  (variable_name) @property)

(function_definition
  name: (name) @function)

(member_call_expression
  name: (name) @function.method)

(scoped_call_expression
  name: (name) @function)

(function_call_expression
  function: [
    (qualified_name (name))
    (relative_name (name))
    (name)
  ] @function)

(method_declaration
  name: (name) @function.method)

(exit_statement "exit" @function.builtin "(")

(list_literal "list" @function.builtin)

(array_creation_expression "array" @function.builtin)

(scoped_call_expression
  scope: [
    (name) @type
    (qualified_name (name) @type)
    (relative_name (name) @type)
  ])

(named_type (name) @type.builtin
  (#match? @type.builtin "^(static|self)$"))

(named_type [
  (name) @type
  (qualified_name (name) @type)
  (relative_name (name) @type)
]) @type

(cast_type) @type.builtin

(primitive_type) @type.builtin

(const_declaration (const_element (name) @constant))

((name) @constant.builtin
 (#match? @constant.builtin "^__[A-Z][A-Z\d_]+__$"))

((name) @constant
 (#match? @constant "^_?[A-Z][A-Z\\d_]+$"))

(object_creation_expression [
  (name) @constructor
  (qualified_name (name) @constructor)
  (relative_name (name) @constructor)
])

(method_declaration name: (name) @constructor
  (#eq? @constructor "__construct"))

(variable_name) @variable

(relative_scope) @variable.builtin

(relative_name "namespace" @module.builtin)

(namespace_use_clause
  type: "const"
  [
    (name) @constant
    (qualified_name
      (name) @constant)
    alias: (name) @constant
  ])

(namespace_use_clause
  type: "function"
  [
    (name) @function
    (qualified_name
      (name) @function)
    alias: (name) @function
  ])

(namespace_use_clause
  [
    (name) @type
    (qualified_name
      (name) @type)
    alias: (name) @type
  ])

(namespace_name
  (name) @module)

(namespace_definition
  name: (namespace_name
    (name) @module))

(function_static_declaration "static" @keyword)

[
  "and"
  "as"
  "break"
  "case"
  "catch"
  "class"
  "clone"
  "const"
  "continue"
  "declare"
  "default"
  "do"
  "echo"
  "else"
  "elseif"
  "enddeclare"
  "endfor"
  "endforeach"
  "endif"
  "endswitch"
  "endwhile"
  "enum"
  "exit"
  "extends"
  "finally"
  "fn"
  "for"
  "foreach"
  "function"
  "global"
  "goto"
  "if"
  "implements"
  "include"
  "include_once"
  "instanceof"
  "insteadof"
  "interface"
  "match"
  "namespace"
  "new"
  "or"
  "print"
  "require"
  "require_once"
  "return"
  "switch"
  "throw"
  "trait"
  "try"
  "use"
  "while"
  "xor"
  "yield"
  "yield from"
  (abstract_modifier)
  (final_modifier)
  (readonly_modifier)
  (static_modifier)
  (visibility_modifier)
] @keyword

[
  (php_tag)
  (php_end_tag)
] @tag
