; theme-language: dart
; From tree-sitter-dart 0038280 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

(record_type_field
  (identifier) @variable)

(record_pattern
  (identifier) @property)

(object_pattern
  (identifier) @property)

(switch_statement_case
  "when" @keyword)

(switch_expression_case
  "when" @keyword)

(representation_declaration
  name: (identifier) @property)

(extension_type_declaration
  name: (identifier) @type)

(extension_type_declaration
  "type" @keyword)

(annotation
  "@" @attribute
  name: (identifier) @attribute)

(comment) @comment

(documentation_comment) @comment

(null_literal) @constant.null

(false) @boolean

(true) @boolean

(symbol_literal (identifier) @constant) @constant

(string_literal) @string

[
    (hex_integer_literal)
    (decimal_integer_literal)
    (decimal_floating_point_literal)
    ; TODO: inaccessbile nodes
    ; (octal_integer_literal)
    ; (hex_floating_point_literal)
] @number

(named_argument
  (label (identifier) @identifier.parameter))

(formal_parameter
    name: (identifier) @identifier.parameter)

(this) @variable.builtin

(assignment_expression
  left: (assignable_expression) @variable)

(cascade_section
  (cascade_selector (identifier) @function)
  (argument_part (arguments))
)

((selector
  (unconditional_assignable_selector (identifier) @function))
  (selector (argument_part (arguments)))
)

(cascade_section
  (cascade_selector
    (identifier) @property))

(conditional_assignable_selector
  (identifier) @property)

(unconditional_assignable_selector
  (identifier) @property)

(this) @variable.builtin

("Function" @type)

((identifier) @type
 (#match? @type "^_?[A-Z].*[a-z]"))

(inferred_type) @keyword

(enum_constant
  name: (identifier) @constant)

(enum_declaration
  name: (identifier) @type)

((scoped_identifier
  scope: (identifier) @type
  name: (identifier) @type)
 (#match? @type "^[a-zA-Z]"))

(operator_signature
  "operator" @keyword)

(setter_signature
  "set" @keyword
  name: (identifier) @function)

(getter_signature
  "get" @keyword
  (identifier) @function)

(function_signature
  name: (identifier) @function)

(scoped_identifier
  scope: (identifier) @type)

(primary_constructor
  name: (identifier) @type)

(constructor_signature
  name: (identifier) @type)

(class_definition
  name: (identifier) @type)

((type_identifier) @type.builtin
  (#match? @type.builtin "^(int|double|String|bool|List|Set|Map|Runes|Symbol)$"))

(type_identifier) @type

[
  ";"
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

(type_parameters
  "<" @punctuation.bracket
  ">" @punctuation.bracket)

(type_arguments
  "<" @punctuation.bracket
  ">" @punctuation.bracket)

[
 "@"
 "=>"
 ".."
 "??"
 "=="
 "?"
 ":"
 "&&"
 "%"
 "<"
 ">"
 "="
 ">="
 "<="
 "||"
 "~/"
 (increment_operator)
 (is_operator)
 (prefix_operator)
 (equality_operator)
 (additive_operator)
] @operator

(escape_sequence) @string.escape

(template_substitution
  "$" @punctuation.special
  (identifier_dollar_escaped) @variable
) @none

(template_substitution
  "$" @punctuation.special
  "{" @punctuation.special
  "}" @punctuation.special
) @none

(((identifier) @function (#match? @function "^_?[a-z]"))
 . (selector . (argument_part))) @function

[
    (assert_builtin)
    (break_builtin)
    (const_builtin)
    (part_of_builtin)
    (rethrow_builtin)
    (void_type)
    "abstract"
    "as"
    "async"
    "async*"
    "await"
    "base"
    "case"
    "catch"
    "class"
    "continue"
    "covariant"
    "default"
    "deferred"
    "do"
    "else"
    "enum"
    "export"
    "extends"
    "extension"
    "external"
    "factory"
    "final"
    "finally"
    "for"
    "Function"
    "hide"
    "if"
    "implements"
    "import"
    "in"
    "interface"
    "is"
    "late"
    "library"
    "mixin"
    "new"
    "on"
    "part"
    "required"
    "return"
    "sealed"
    "show"
    "static"
    "super"
    "switch"
    "sync*"
    "throw"
    "try"
    "typedef"
    "var"
    "when"
    "while"
    "with"
    "yield"
] @keyword

(identifier) @variable
