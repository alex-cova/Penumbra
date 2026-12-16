"""Generate the Armada source fixture and inventory from the supplied IDEA export."""
from pathlib import Path
import csv
import re
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parents[1]
scheme = ET.parse(sys.argv[1]).getroot()
assert scheme.get("name") == "Armada Dark"
captures = {}
for path in (root / "Sources").rglob("highlights*.scm"):
    text = path.read_text()
    marker = re.search(r"^; theme-language: (\w+)", text, re.M)
    language = marker[1] if marker else path.parent.name.removeprefix("TreeSitter").removesuffix("Queries").lower()
    captures.setdefault(language, set()).update(re.findall(r"@([\w.-]+)", re.sub(r";[^\n]*", "", text)))
captures["typescript"].update(captures["javascript"] - {"variable.parameter"})
with (root / "docs/ArmadaCaptures.csv").open("w") as file:
    writer = csv.writer(file, lineterminator="\n")
    writer.writerow(["language", "query captures"])
    for language, names in sorted(captures.items()):
        writer.writerow([language, " ".join(sorted(names))])

# Exact refers to the explicit source channels only, never inherited Darcula defaults.
exact = {
    "ANNOTATION_ATTRIBUTE_NAME_ATTRIBUTES": "java:attribute.argument",
    "CONSTRUCTOR_DECLARATION_ATTRIBUTES": "java:type.constructor.declaration",
    "ENUM_CONST": "java:constant.enum",
    "WHITESPACES": "invisibleCharacters", "RIGHT_MARGIN_COLOR": "pageGuideHairline",
    "LINE_NUMBER_ON_CARET_ROW_COLOR": "selectedLinesLineNumber",
    "LUA_NUMBER": "lua:number", "LUA_OPERATORS": "lua:operator", "LUA_SELF": "lua:variable.builtin",
    "R_NUMBER": "r:number", "R_OPERATION_SIGN": "r:operator", "ZIG_BUILTIN": "zig:function.builtin",
    "org.toml.BOOLEAN": "toml:constant.builtin", "org.toml.DATE": "toml:string.special",
    "org.rust.PRIMITIVE_TYPE": "rust:type.builtin", "org.rust.SELF_EXPRESSION": "rust:variable.builtin",
    "org.rust.MACRO": "rust:function.macro", "org.rust.MACRO_IDENTIFIER": "rust:function.macro",
    "TYPE_PARAMETER_NAME_ATTRIBUTES": "java:type.parameter",
    "STATIC_FINAL_FIELD_ATTRIBUTES": "java:constant.static", "STATIC_METHOD_ATTRIBUTES": "java:function.call.static",
    "DEFAULT_PREDEFINED_SYMBOL": "variable.builtin",
    "CSS.FUNCTION": "css:function", "CSS.IMPORTANT": "css:keyword.important",
    "CSS.NUMBER": "css:number", "CSS.COLOR": "css:string.special", "CSS.UNIT": "css:type",
    "CSS.PROPERTY_NAME": "css:property.name", "CSS.TAG_NAME": "css:keyword.tag",
    "CSS.CLASS_NAME": "css:property", "CSS.ATTRIBUTE_NAME": "css:property",
    "KOTLIN_NAMED_ARGUMENT": "kotlin:parameter.named", "KOTLIN_TYPE_PARAMETER": "kotlin:type.parameter",
    "YAML_ALIAS": "yaml:type.alias", "YAML_ANCHOR": "yaml:type.anchor",
    "YAML_SCALAR_STRING": "yaml:string", "YAML_SINGLE_QUOTED_STRING": "yaml:string",
    "SQL_NUMBER": "sql:number", "SQL_TYPE": "sql:type", "JSON.PROPERTY_KEY": "json:property",
    "JSON.KEYWORD": "json:boolean + constant.builtin", "GO_BUILTIN_CONSTANT": "go:constant.builtin",
    "CARET_ROW_COLOR": "selectedLineBackground", "GUTTER_BACKGROUND": "gutterBackground",
    "LINE_NUMBERS_COLOR": "lineNumber", "SELECTION_BACKGROUND": "selectionColor",
    "TEXT": "text + background", "HTML_TAG_NAME": "html:keyword.tag",
    "HTML_ATTRIBUTE_NAME": "html:property", "HTML_ATTRIBUTE_VALUE": "html:string",
    "ANNOTATION_NAME_ATTRIBUTES": "java:attribute.annotation",
    "KOTLIN_FUNCTION_DECLARATION": "kotlin:function.declaration",
    "KOTLIN_ENUM_ENTRY": "kotlin:constant.enum",
    "JS.FUNCTION_DECLARATION_IDENTIFIER": "javascript:function.declaration",
    "JS.THIS_IDENTIFIER": "javascript:variable.builtin.this",
    "JS.REGEXP": "javascript:string.special.regex",
    "JS.LABEL": "javascript:label",
    "JS.PARENTHS": "javascript:punctuation.bracket.parenthesis",
    "TS.PARAMETER": "typescript:variable.parameter",
    "PY.STRING": "python:string", "PY.DECORATOR": "python:function",
    "PY.METHOD_CALL": "python:function.method", "PY.BUILTIN_NAME": "python:function.builtin",
    "MARKDOWN_LINK_LABEL": "markup.link.label", "MARKDOWN_LINK_DESTINATION": "markup.link.url",
    "MARKDOWN_STRIKE_THROUGH": "markdown:markup.strikethrough",
    **{f"MARKDOWN_HEADER_LEVEL_{n}": f"markup.heading.{n}" for n in range(1, 7)},
}
for role, names in {
    "comment": "BLOCK_COMMENT LINE_COMMENT DOC_COMMENT", "keyword": "KEYWORD",
    "string": "STRING", "string.escape": "VALID_STRING_ESCAPE", "number": "NUMBER",
    "function": "FUNCTION_CALL FUNCTION_DECLARATION", "constant": "CONSTANT",
    "property": "INSTANCE_FIELD STATIC_FIELD", "type": "CLASS_NAME CLASS_REFERENCE INTERFACE_NAME",
    "punctuation": "BRACES BRACKETS DOT PARENTHS", "operator": "OPERATION_SIGN",
    "attribute": "ATTRIBUTE", "text": "IDENTIFIER",
}.items():
    exact.update({"DEFAULT_" + name: role for name in names.split()})
partial = {
    "KOTLIN_MUTABLE_VARIABLE": "kotlin:variable.local.mutable (file-local bindings, straight underline)",
    "KOTLIN_PACKAGE_PROPERTY": "kotlin:variable.package (declaration italics, mutable bindings underlined)",
    "org.rust.SELF_PARAMETER": "rust:variable.builtin (parameter capture can override)",
    "BASH.EXTERNAL_COMMAND": "shell:function (external status unknown)",
    "LUA_GLOBAL_FUNCTION_ID": "lua:function (scope unresolved)",
    "STATIC_METHOD_IMPORTED_ATTRIBUTES": "java:function.call.static (import status unknown)",
    "STATIC_FINAL_FIELD_IMPORTED_ATTRIBUTES": "java:constant.static (missing italic import distinction)",
    "STATIC_FIELD_IMPORTED_ATTRIBUTES": "java:property.static (missing italic import distinction)",
    "MARKDOWN_EXPLICIT_LINK": "markup.link.label and markup.link.url (separate ranges)",
    "MARKDOWN_LINK_TEXT": "markup.link.label (effect not verified)",
    "PY.TYPE_ANNOTATION": "python:type (partial grammar coverage)",
    "KOTLIN_ANNOTATION_ATTRIBUTE_NAME_ATTRIBUTES": "kotlin:parameter.named (annotation context unresolved)",
    "JS.INSTANCE_MEMBER_VARIABLE": "javascript:property.instance (this.x and non-static fields; other receivers unresolved)",
    "JS.GLOBAL_VARIABLE": "javascript:variable.global (semantic; module-level values that are not functions or classes)",
    "HTML_TAG": "html:punctuation.bracket (different color)",
    "HTML_CUSTOM_TAG_NAME": "html:keyword.tag (no custom element distinction)",
    "CSS.PSEUDO": "css:property (overlapping selector captures)",
    "JS.GLOBAL_FUNCTION": "javascript:function (scope unresolved)",
    "JS.EXPORTED.FUNCTION": "javascript:function (visibility unresolved)",
    "KOTLIN_PACKAGE_FUNCTION_CALL": "kotlin:function.call (scope unresolved)",
    "GO_EXPORTED_FUNCTION_CALL": "go:function (visibility unresolved)",
    "TS.INSTANCE_MEMBER_VARIABLE": "typescript:property (static distinction unresolved)",
    "YAML_SCALAR_LIST": "yaml:string (no separate list color)",
    "MARKDOWN_BLOCK_QUOTE": "markdown:markup.quote (includes markers)",
    "DEFAULT_METADATA": "attribute.annotation (Java only)",
    "DEFAULT_TAG": "tag (HTML has its own override)",
    "DEFAULT_DOC_COMMENT_TAG": "comment.documentation.tag (provider dependent)",
    "DEFAULT_INVALID_STRING_ESCAPE": "string.escape (missing invalid classification)",
    "JS.PARAMETER": "javascript:variable.parameter (declarations from the grammar; references need semantic highlighting)",
    "PY.SELF_PARAMETER": "python:variable.parameter.self (simple parameters)",
    "TS.TYPE_PARAMETER": "typescript:type.parameter (provider dependent)",
    "MARKDOWN_CODE_BLOCK": "markup.raw (different background)",
    "MARKDOWN_CODE_FENCE": "markup.raw (different background)",
}
# Classify by the missing capability. Never infer a binding from a coincident RGB value.
def gap(section, name, values, current):
    if name.startswith(("BLOCK_TERMINAL", "CONSOLE_", "DEBUGGER_", "LOGCAT_", "VCS_", "TERMINAL_",
                        "FILESTATUS", "ScrollBar.", "BREADCRUMBS_", "COMPOSER_", "COMPOSE_", "KUBERNETES_",
                        "LOG_", "TextMateCustomRule_log", "TAB_", "ActionButton.", "IMAGES_", "Bookmark.",
                        "NEXT_EDIT.", "RECENT_LOCATIONS", "NOTIFICATION_", "LOOKUP_", "MODIFIED_TAB")):
        return "outside editor", "IDE surface"
    if not values:
        return "unresolved", "missing base " + current.get("baseAttributes") if current.get("baseAttributes") else "empty source style"
    if section == "colors":
        return "unsupported", "editor chrome without a corresponding palette role"
    if name.startswith(("PERL", "OC_", "OC.", "NGINX", "POWER_SHELL", "PROPERTIES.", "PROTOTEXT",
                        "CUSTOM_", "SASS", "LESS_", "NG.", "REST.", "REGEXP.", "BEAN.", "ReSharper.")):
        return "unsupported", "no dedicated grammar or IDE plugin binding"
    if name.startswith(("INLAY", "INLINE_", "CODE_LENS", "DIFF_", "LINE_", "EVALUATED_", "LIVE_TEMPLATE",
                        "BOOKMARK", "BREAKPOINT", "FOLDED_", "NOT_TOP_FRAME", "EXECUTIONPOINT", "DOC_TIPS",
                        "INJECTED_", "CTRL_CLICKABLE", "TEMPLATE_VARIABLE", "HYPERLINK", "FOLLOWED_", "INACTIVE_HYPERLINK")):
        return "unsupported", "editor overlay outside token styling"
    if any(term in name for term in ("ERROR", "WARNING", "SEARCH_RESULT", "UNDER_CARET", "BRACE_ATTRIBUTES",
                                     "WRONG_REFERENCE", "TYPO", "TODO_", "BAD_CHARACTER", "INFO_ATTRIBUTES",
                                     "TEXT_STYLE", "NOT_USED", "DUPLICATE_FROM_SERVER")):
        return "unsupported", "diagnostic or search overlay owns styling"
    if any(term in name for term in ("REASSIGNED", "MUTABLE", "SMART_", "SHADOW", "GLOBAL", "PRIVATE",
                                     "PROTECTED", "PUBLIC_", "IMPORTED", "STATIC", "DEPRECATED", "REMOVAL",
                                     "DYNAMIC_", "PACKAGE_", "EXPORT", "DISABLED", "COMPILED", "UP_VALUE",
                                     "STD_API", "MUT_BINDING", "PREDEFINED", "BUILTIN", "IMPLICIT", "UNSAFE")):
        return "unsupported", "needs semantic or project context"
    return "unsupported", "no distinct verified capture"


attributes = {x.get("name"): x for x in scheme.find("attributes")}
with (root / "docs/ArmadaDark.csv").open("w") as file:
    writer = csv.writer(file, lineterminator="\n")
    writer.writerow(["section", "source", "base", "values", "status", "target or gap"])
    for section in ["attributes", "colors"]:
        for entry in scheme.find(section):
            name = entry.get("name")
            base = entry.get("baseAttributes", "")
            current = entry
            seen = set()
            while current.get("baseAttributes") in attributes and current not in seen:
                seen.add(current)
                current = attributes[current.get("baseAttributes")]
            values = entry.get("value") or " ".join(
                x.get("name") + "=" + x.get("value", "") for x in current.findall("value/option"))
            key = name if name in exact or name in partial else current.get("name")
            if key != name and key in exact:
                status, target = "approximate", exact[key] + " (base only, capture unverified)"
            elif key in exact:
                status, target = "exact", exact[key]
            elif key in partial:
                status, target = "approximate", partial[key]
            else:
                status, target = gap(section, name, values, current)
            writer.writerow([section, name, base, values, status, target])
