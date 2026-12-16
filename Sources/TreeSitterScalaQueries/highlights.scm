; theme-language: scala
; From tree-sitter-scala d25364a (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

(xml_processing_instruction) @keyword.directive

(xml_cdata) @string

(xml_comment) @spell @comment

(xml_text) @spell

(xml_string) @string

(xml_attribute key: (xml_name) @tag.attribute)

(xml_name) @tag

(using_directive_value) @string

(using_directive_key) @parameter

(
  (identifier) @function.builtin
  (#match? @function.builtin "^super$")
)

((identifier) @variable.builtin
 (#match? @variable.builtin "^this$"))

((identifier) @type (#match? @type "^[A-Z]"))

(operator_identifier) @operator

(indented_cases
  (case_clause ("case") @keyword))

(case_block
  (case_clause ("case") @keyword))

(block_comment) @spell @comment

(comment) @spell @comment

"return" @keyword.return

[
  "try"
  "catch"
  "throw"
] @keyword

["import" "export"] @include

[
 "=>"
 "<-"
 "@"
] @operator

"def" @keyword.function

[
  "do"
  "for"
  "while"
  "yield"
] @keyword

[
 "."
 ","
] @punctuation.delimiter

[
 "("
 ")"
 "["
 "]"
 "{"
 "}"
]  @punctuation.bracket

[
  "else"
  "if"
  "match"
  "then"
] @keyword

"new" @keyword.operator

(annotation) @attribute

(wildcard) @parameter

(null_literal) @constant.builtin

(inline_modifier) @keyword

[
  "abstract"
  "final"
  "lazy"
  "sealed"
  "private"
  "protected"
] @type.qualifier

(extension_definition "extension" @keyword)

(end_marker) @keyword

[
  "case"
  "class"
  "enum"
  "extends"
  "derives"
  "finally"
  "forSome"
;; `macro` not implemented yet
  "object"
  "override"
  "package"
  "trait"
  "type"
  "val"
  "var"
  "with"
  "given"
  "using"
  "implicit"
  "with"
] @keyword

(open_modifier) @type.qualifier

(transparent_modifier) @type.qualifier

(infix_modifier) @keyword

(opaque_modifier) @type.qualifier

(interpolation "$" @punctuation.special)

[
  (string)
  (character_literal)
  (interpolated_string_expression)
] @string

(floating_point_literal) @number

(integer_literal) @number

(boolean_literal) @boolean

(infix_type operator: (operator_identifier) @operator)

(infix_type operator: (operator_identifier) @operator)

(call_expression
  function: (postfix_expression (identifier) @operator .)
  arguments: (colon_argument))

(infix_expression operator: (operator_identifier) @operator)

(infix_expression operator: (identifier) @operator)

(function_definition
      name: (identifier) @function)

(function_declaration
      name: (identifier) @function)

(binding
  name: (identifier) @parameter)

(parameter
  name: (identifier) @parameter)

(function_definition
  name: (identifier) @function)

(interpolated_string_expression
  interpolator: (identifier) @function.call)

(generic_function
  function: (identifier) @function.call)

((call_expression
   function: (identifier) @constructor)
 (#match? @constructor "^[A-Z]"))

(call_expression
  function: (field_expression
    field: (identifier) @function.call))

(call_expression
  function: (operator_identifier) @function.call)

(call_expression
  function: (identifier) @function.call)

((namespace_selectors (identifier) @type) (#match? @type "^[A-Z]"))

((stable_identifier (identifier) @type) (#match? @type "^[A-Z]"))

((export_declaration
  path: (identifier) @type) (#match? @type "^[A-Z]"))

((stable_identifier (identifier) @namespace))

(export_declaration
  path: (identifier) @namespace)

((stable_identifier (identifier) @type) (#match? @type "^[A-Z]"))

((import_declaration
  path: (identifier) @type) (#match? @type "^[A-Z]"))

((stable_identifier (identifier) @namespace))

(import_declaration
  path: (identifier) @namespace)

(var_declaration
  name: (identifier) @variable)

(val_declaration
  name: (identifier) @variable)

(var_definition
  pattern: (identifier) @variable)

(val_definition
  pattern: (identifier) @variable)

(type_definition
  name: (type_identifier) @type.definition)

(interpolation (block) @none)

(interpolation (identifier) @none)

(self_type (identifier) @parameter)

(class_parameter
  name: (identifier) @parameter)

(simple_enum_case
  name: (identifier) @type)

(full_enum_case
  name: (identifier) @type)

(trait_definition
  name: (identifier) @type)

(object_definition
  name: (identifier) @type)

(enum_definition
  name: (identifier) @type)

(class_definition
  name: (identifier) @type)

(type_identifier) @type

(field_expression value: (identifier) @type
 (#match? @type "^[A-Z]"))

(field_expression field: (identifier) @property)
