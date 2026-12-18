# Grammar

In these EBNF productions, quotes mark literal tokens, commas join parts in order, and `|` separates alternatives. Square brackets enclose optional parts and braces allow zero or more repetitions. See [lexical rules](syntax.md) for identifiers and statement boundaries.

The entry file chosen by the [package manifest](packages.md#manifest) supplies the root module. Parsing determines the shape of a path. [Name lookup](modules.md) determines whether it denotes a module, a type or a value.

## Paths, imports and generic parameters

```ebnf
path          = path_head, { ".", IDENT } ;
path_head     = IDENT | "self" | "super" ;
visibility    = "pub" | "pub", "parent" | "internal" ;
module        = [ visibility ], "module", IDENT, [ ";" ]
              | [ visibility ], "module", IDENT, "{", items, "}" ;
import        = [ visibility ], "import", path,
                [ ( "as", IDENT ) | ( ".", "{", import_names, "}" )
                  | ( ".", "*" ) ], [ ";" ] ;
import_names  = IDENT, [ "as", IDENT ],
                { ",", IDENT, [ "as", IDENT ] }, [ "," ] ;
generic       = IDENT, [ ":", bounds ], [ "=", type ]
              | "region", IDENT
              | "const", IDENT, ":", type, [ "=", const_expression ] ;
bounds        = bound, { "+", bound } ;
bound         = [ "for", "<", region_list, ">" ], path, [ generic_args ]
              | callable_type
              | "unsized" ;
generic_args  = "<", generic_arg, { ",", generic_arg }, [ "," ], ">" ;
generic_arg   = type | "region", region_reference
              | "const", "{", expression, "}"
              | [ "type" ], IDENT, "=", type
              | "const", IDENT, "=", const_expression ;
region_reference = IDENT | "static" ;
where_clause  = "where", constraint, { ",", constraint } ;
constraint    = type, ":", bounds
              | type, "=", type
              | "region", IDENT, ":", region_reference ;
```

## Types

```ebnf
type          = simple_type ;
simple_type   = ( owned_type | borrowed_type | postfix_type ),
                [ "from", sources ] ;
owned_type    = ( "heap" | "shared" | "local", "shared"
               | "weak" | "local", "weak" | "pinned" ), simple_type ;
borrowed_type = ( "read" | "mut" ), postfix_type ;
postfix_type  = type_atom, { "?" } ;
type_atom     = path, [ generic_args ]
              | "Outcome", "<", type, ",", type, ">"
              | "(", type, ")"
              | "(", type, ",", type_list, ")"
              | "[", type, [ ";", const_expression ], "]"
              | "any", bounds
              | "some", bounds
              | "ptr", "<", ( "read" | "mut" ), type, ">"
              | projection_type | callable_type | "_" ;
projection_type = projection_subject, ".", "(", bound, ")", ".", IDENT,
                  [ generic_args ] ;
projection_subject = path, [ generic_args ]
                   | "[", type, [ ";", const_expression ], "]"
                   | "(", type, ")" ;
sources       = region_source | "(", region_source, { ",", region_source }, ")" ;
region_source = path | "static" ;
callable_type = [ "for", "<", region_list, ">" ],
                [ "unsafe" ], [ "extern", TEXT ],
                [ "async" ], [ "mut" | "take" ],
                "fn", "(", parameter_types, ")", result_annotation,
                [ "throws", type ] ;
result_annotation = ":", simple_type ;
```

## Declarations and implementations

At the start of an item, `extend` introduces an implementation. After `fn` or a dot it remains an identifier, so a method can be named `extend`.

```ebnf
type_item     = attributes, [ visibility ], [ "copy" ], "type", IDENT,
                [ generics ], [ "implements", bounds ], [ where_clause ],
                "{", members, "}" ;
enum_item     = attributes, [ visibility ], [ "copy" ], "enum", IDENT,
                [ generics ], [ where_clause ], "{", [ variants ], "}" ;
variant       = attributes, IDENT, [ "(", type_list, ")" | "{", fields, "}" ],
                [ "=", const_expression ] ;
interface     = attributes, [ visibility ], [ "unsafe" ], "interface", IDENT,
                [ generics ], [ ":", bounds ], [ where_clause ],
                "{", associated_items, "}" ;
implementation = [ "unsafe" ], "extend", [ generics ], type,
                 [ "implements", bound ], [ where_clause ],
                 "{", associated_items, "}" ;
function      = attributes, [ visibility ], [ "unsafe" ], [ "const" ],
                [ "async", [ "(", "heap", ")" ] ], [ "mut" | "take" | "static" ],
                "fn", IDENT, [ generics ], "(", [ parameters ], ")",
                [ result_annotation ], [ "throws", type ],
                [ where_clause ], ( block | "=>", expression | ";" ) ;
associated_type = attributes, [ visibility ], "type", IDENT, [ generics ],
                  [ ":", bounds ], [ where_clause ], [ "=", type ], [ ";" ] ;
constant      = [ visibility ], "const", IDENT, ":", type,
                "=", const_expression, [ ";" ] ;
destructor    = "drop", block ;
```

## Patterns and match arms

```ebnf
match_expr    = "match", [ "mut" | "take" ], expression, "{", arms, "}" ;
arm           = pattern, [ "if", expression ], "=>", expression ;
pattern       = or_pattern ;
or_pattern    = binding_pattern, { "|", binding_pattern } ;
binding_pattern = [ IDENT, "@" ], atomic_pattern ;
atomic_pattern = "_" | IDENT | literal
               | "-", INTEGER | "-", FLOAT
               | "none" | "present", "(", pattern, ")"
               | "success", "(", pattern, ")"
               | "failure", "(", pattern, ")"
               | path | path, "(", pattern_list, ")"
               | path, "{", field_patterns, "}"
               | "(", pattern_list, ")"
               | "[", slice_patterns, "]"
               | literal, ( ".." | "..=" ), literal ;
```

## Conditions and control flow

```ebnf
conditions    = condition, { ",", condition } ;
condition     = [ "let", pattern, "=" ], expression ;
```

## Items and lists

```ebnf
program       = items, EOF ;
items         = { SEP }, { item, { SEP } } ;
item          = type_item | enum_item | interface | implementation | function
              | module | import | constant | static_item | union_item
              | foreign_block | foreign_function | macro_definition
              | negative_property | alias_item ;
alias_item    = attributes, [ visibility ], "alias", IDENT, [ generics ],
                [ where_clause ], "=", type, [ ";" ] ;
negative_property = "extend", [ generics ], type, "not", path,
                    [ where_clause ], [ ";" ] ;
generics      = "<", generic, { ",", generic }, [ "," ], ">" ;
parameters    = parameter, { ",", parameter }, [ "," ] ;
parameter     = [ mode ], pattern, ":", type, [ "=", expression ]
              | "receiver", [ mode ], "self", ":", type ;
parameter_types = [ parameter_type, { ",", parameter_type },
                    [ ",", "..." ], [ "," ] ] ;
parameter_type = [ mode ], type ;
region_list   = "region", IDENT, { ",", "region", IDENT }, [ "," ] ;
type_list     = [ type, { ",", type }, [ "," ] ] ;
pattern_list  = [ pattern, { ",", pattern }, [ "," ] ] ;
attributes    = { "@", path, [ "(", TOKEN_TREE_CONTENTS, ")" ] } ;
members       = { SEP }, { member, { SEP } } ;
member        = attributes, [ visibility ], field
              | function | constant | associated_type | constructor | destructor ;
field         = IDENT, ":", type ;
fields        = field, { ( SEP | "," ), field }, [ SEP | "," ] ;
constructor   = "init", "(", [ parameters ], ")", [ "throws", type ], block ;
associated_items = { SEP }, { ( function | associated_type | constant ), { SEP } } ;
variants      = variant, { ( SEP | "," ), variant }, [ SEP | "," ] ;
arms          = arm, { ( SEP | "," ), arm }, [ SEP | "," ] ;
field_patterns = [ field_pattern, { ",", field_pattern }, [ "," ] ] ;
field_pattern = IDENT, [ ":", pattern ] | ".." ;
slice_patterns = [ slice_pattern, { ",", slice_pattern }, [ "," ] ] ;
slice_pattern = pattern | [ IDENT, "@" ], ".." ;
literal       = INTEGER | FLOAT | CHARACTER | BYTE | TEXT | BYTE_TEXT
              | "true" | "false" ;
const_expression = expression ;
static_item   = attributes, [ visibility ], "static", [ "mut" ],
                IDENT, ":", type, "=", expression, [ ";" ] ;
union_item    = attributes, [ visibility ], "union", IDENT, [ generics ],
                [ where_clause ], "{", fields, "}" ;
foreign_block = "extern", TEXT, "{", { foreign_declaration }, "}" ;
foreign_declaration = [ "unsafe" ], [ visibility ], "fn", IDENT,
                "(", [ parameters ], [ ",", "..." ], ")",
                result_annotation, ";"
              | [ visibility ], "static", [ "mut" ], IDENT, ":", type, [ ";" ] ;
foreign_function = "extern", TEXT, function ;
macro_definition = [ visibility ], "macro", IDENT, "{",
                   TOKEN_TREE_CONTENTS, "}" ;
```

## Statements and expressions

```ebnf
statement     = binding | assignment | return_stmt | break_stmt
              | continue_stmt | while_stmt | for_stmt | throw_stmt
              | item | expression ;
binding       = ( "let" | "var" ), pattern, [ ":", type ],
                [ "=", expression, [ "else", block ] ] ;
break_stmt    = "break", [ "label", IDENT ], [ expression ] ;
continue_stmt = "continue", [ "label", IDENT ] ;
while_stmt    = [ "label", IDENT, ":" ], "while", conditions, block ;
for_stmt      = [ "label", IDENT, ":" ], "for", pattern, "in", expression, block ;
throw_stmt    = "throw", expression ;
if_expr       = "if", conditions, block, [ "else", ( if_expr | block ) ] ;
loop_expr     = [ "label", IDENT, ":" ], "loop", block ;
expression    = range_expr ;
range_expr    = coalesce, [ ( ".." | "..=" ), [ coalesce ] ]
              | ( ".." | "..=" ), [ coalesce ] ;
coalesce      = logical_or, [ "??", coalesce ] ;
product_expr  = cast_expr, { ( "*" | "/" | "%" ), cast_expr } ;
cast_expr     = unary, { "as", type } ;
unary         = ( "-" | "!" | "*" | "take" | "read" | "mut" | "weak"
                | "heap" | "shared" | "await" | "try" | "capture" ), unary
              | "local", "shared", unary
              | "pinned", ( "heap" | "shared" | "local", "shared" ), unary
              | postfix ;
postfix       = primary, { call_suffix | field_suffix | index_suffix
                         | optional_suffix | generic_suffix } ;
field_suffix  = ".", ( IDENT | INTEGER ) ;
index_suffix  = "[", expression, "]" ;
optional_suffix = "?.", IDENT ;
generic_suffix = generic_args ;
primary       = path | projection_type | literal | "none" | unit_value
              | "present", "(", expression, ")"
              | "success", "(", expression, ")"
              | "failure", "(", expression, ")"
              | "(", expression, ")" | tuple_expr | array_expr
              | if_expr | match_expr | loop_expr | closure | block
              | "unsafe", block | macro_invocation | INTERPOLATED_TEXT ;
array_expr    = "[", [ expression, { ",", expression }, [ "," ] ], "]"
              | "[", expression, ";", const_expression, "]" ;
closure       = [ "async" ], [ "take" ], "fn", "(", [ closure_parameters ], ")",
                [ result_annotation ], [ "throws", type ],
                ( block | "=>", expression ) ;
closure_parameters = closure_parameter, { ",", closure_parameter }, [ "," ] ;
closure_parameter = [ mode ], pattern, [ ":", type ] ;
macro_invocation = path, "!", DELIMITED_TOKEN_TREE ;
```

## Qualified names

```ebnf
dotted_path   = path_head, { ".", IDENT } ;
dotted_import = [ visibility ], "import", dotted_path, [ import_tail ], [ ";" ] ;
import_tail   = "as", IDENT
              | ".", "{", import_item, { ",", import_item }, [ "," ], "}"
              | ".", "*" ;
import_item   = IDENT, { ".", IDENT }, [ "as", IDENT ] ;
interface_member = type_atom, ".", "(", bound, ")", ".", IDENT, [ generic_args ] ;
```

## Tokens after generic arguments

After a name, member or projection in an expression, parse `<...>` as generic arguments only if the list is nonempty, parses successfully and ends immediately before a token listed below. Only an unsuppressed newline counts. Thus `a<b>(c)` calls a generic function, while `a < b` compares values.

```ebnf
generic_follower = "(" | "." | ")" | "]" | "}" | "," | ";" | NEWLINE | EOF ;
```

## Format parameters

```ebnf
format_parameter = pattern, ":", "format", type ;
```

[Language reference](README.md)
