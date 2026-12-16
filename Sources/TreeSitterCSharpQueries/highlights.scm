; theme-language: csharp
; From tree-sitter-c-sharp e3971fc (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

(invocation_expression (member_access_expression name: (identifier) @function))

(type_parameter_constraints_clause (identifier) @property.definition)

(parameter
  name: (identifier) @variable.parameter)

(attribute name: (identifier) @attribute)

(directive_value) @string

(directive_separator) @punctuation.delimiter

(directive_name) @variable

(directive_kind) @keyword

(ignored_directive "#:" @keyword)

(shebang_directive) @keyword

[
  "add"
  "alias"
  "as"
  "base"
  "break"
  "case"
  "catch"
  "checked"
  "class"
  "continue"
  "default"
  "delegate"
  "do"
  "else"
  "enum"
  "event"
  "explicit"
  "extern"
  "finally"
  "for"
  "foreach"
  "global"
  "goto"
  "if"
  "implicit"
  "interface"
  "is"
  "lock"
  "namespace"
  "notnull"
  "operator"
  "params"
  "return"
  "remove"
  "sizeof"
  "stackalloc"
  "static"
  "struct"
  "switch"
  "throw"
  "try"
  "typeof"
  "unchecked"
  "using"
  "while"
  "new"
  "await"
  "in"
  "yield"
  "get"
  "set"
  "when"
  "out"
  "ref"
  "from"
  "where"
  "select"
  "record"
  "init"
  "with"
  "let"
  "unsafe"
] @keyword

[
  (modifier)
  "this"
  (implicit_type)
] @keyword

[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
  (interpolation_brace)
]  @punctuation.bracket

[
  "--"
  "-"
  "-="
  "&"
  "&="
  "&&"
  "+"
  "++"
  "+="
  "<"
  "<="
  "<<"
  "<<="
  "="
  "=="
  "!"
  "!="
  "=>"
  ">"
  ">="
  ">>"
  ">>="
  ">>>"
  ">>>="
  "|"
  "|="
  "||"
  "?"
  "??"
  "??="
  "^"
  "^="
  "~"
  "*"
  "*="
  "/"
  "/="
  "%"
  "%="
  ":"
  ".."
] @operator

[
  ";"
  "."
  ","
] @punctuation.delimiter

(comment) @comment

[
  (boolean_literal)
  (null_literal)
] @constant.builtin

(escape_sequence) @string.escape

[
  (character_literal)
  (string_literal)
  (raw_string_literal)
  (verbatim_string_literal)
  (interpolated_string_expression)
  (interpolation_start)
  (interpolation_quote)
 ] @string

[
  (real_literal)
  (integer_literal)
] @number

(enum_member_declaration (identifier) @property.definition)

(predefined_type) @type.builtin

(base_list (identifier) @type)

(_ type: (identifier) @type)

(destructor_declaration name: (identifier) @constructor)

(constructor_declaration name: (identifier) @constructor)

(is_expression right: (identifier) @type)

(as_expression right: (identifier) @type)

(type_argument_list (identifier) @type)

(parameter type: (identifier) @type)

(type_parameter (identifier) @property.definition)

(generic_name (identifier) @type)

(namespace_declaration name: (identifier) @module)

(record_declaration (identifier) @type)

(struct_declaration (identifier) @type)

(enum_declaration name: (identifier) @type)

(class_declaration name: (identifier) @type)

(interface_declaration name: (identifier) @type)

(local_function_statement name: (identifier) @function)

(method_declaration name: (identifier) @function)

(identifier) @variable
