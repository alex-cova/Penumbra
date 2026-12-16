; theme-language: ruby
; From tree-sitter-ruby ad907a6 (queries/highlights.scm), with the patterns in reverse order:
; Penumbra lets the earlier pattern win, upstream the later one. See THIRD_PARTY_NOTICES.md.

[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
  "%w("
  "%i("
] @punctuation.bracket

[
  ","
  ";"
  "."
] @punctuation.delimiter

[
"="
"=>"
"->"
] @operator

(comment) @comment

(interpolation
  "#{" @punctuation.special
  "}" @punctuation.special) @embedded

[
  (nil)
  (true)
  (false)
] @constant.builtin

[
  (integer)
  (float)
] @number

(escape_sequence) @string

(regex) @string.special.regex

[
  (simple_symbol)
  (delimited_symbol)
  (hash_key_symbol)
  (bare_symbol)
] @string.special.symbol

[
  (string)
  (bare_string)
  (subshell)
  (heredoc_body)
  (heredoc_beginning)
] @string

(optional_parameter name: (identifier) @variable.parameter)

(keyword_parameter name: (identifier) @variable.parameter)

(splat_parameter (identifier) @variable.parameter)

(method_parameters (identifier) @variable.parameter)

(lambda_parameters (identifier) @variable.parameter)

(hash_splat_parameter (identifier) @variable.parameter)

(destructured_parameter (identifier) @variable.parameter)

(block_parameters (identifier) @variable.parameter)

(block_parameter (identifier) @variable.parameter)

[
  (self)
  (super)
] @variable.builtin

((constant) @constant
 (#match? @constant "^[A-Z\\d_]+$"))

(hash_splat_nil
  "**" @operator) @constant.builtin

(encoding) @constant.builtin

(line) @constant.builtin

(file) @constant.builtin

((identifier) @constant.builtin
 (#match? @constant.builtin "^__(FILE|LINE|ENCODING)__$"))

[
  (class_variable)
  (instance_variable)
] @property

(singleton_method name: [(identifier) (constant)] @function.method)

(method name: [(identifier) (constant)] @function.method)

(setter (identifier) @function.method)

(alias (identifier) @function.method)

((identifier) @function.method.builtin
 (#eq? @function.method.builtin "require"))

(call
  method: [(identifier) (constant)] @function.method)

"defined?" @function.method.builtin

(constant) @constructor

((identifier) @keyword
 (#match? @keyword "^(private|protected|public)$"))

[
  "alias"
  "and"
  "begin"
  "break"
  "case"
  "class"
  "def"
  "do"
  "else"
  "elsif"
  "end"
  "ensure"
  "for"
  "if"
  "in"
  "module"
  "next"
  "or"
  "rescue"
  "retry"
  "return"
  "then"
  "unless"
  "until"
  "when"
  "while"
  "yield"
] @keyword

(identifier) @variable
