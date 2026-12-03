import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.List
import core.text.{ Text, from_utf8 }
import mettle_foundation.{ Span, SOURCE_BYTES }
import super.token.{ Kind, Token }
import super.tree.{ NodeId, NodeKind, SyntaxNode, Parsed }
import super.parser.{ is_identifier, is_type_fragment, parse }

pub copy type ExpansionError { pub span: Span; pub fault: ExpansionFault }
pub copy enum ExpansionFault {
    RuleSubset, Malformed, DuplicateCapture, Unbound, NoMatch, Item, ItemTarget, Hygiene, Depth, Recursion, Scope, Expression, Size
}

extend ExpansionFault {
    pub fn unsupported(): bool {
        match self {
            ExpansionFault.RuleSubset | ExpansionFault.Item | ExpansionFault.ItemTarget | ExpansionFault.Hygiene => true,
            ExpansionFault.Scope | ExpansionFault.Expression => true,
            _ => false
        }
    }

    pub fn message(): read Text from static {
        match self {
            ExpansionFault.RuleSubset => "unsupported matcher or template in native macro expansion",
            ExpansionFault.Malformed => "malformed macro rule",
            ExpansionFault.DuplicateCapture => "duplicate macro capture",
            ExpansionFault.Unbound => "unbound macro metavariable",
            ExpansionFault.NoMatch => "no matching rule for macro invocation",
            ExpansionFault.Item => "native item macros must emit functions, extensions, or unqualified file-level macro calls",
            ExpansionFault.ItemTarget => "native generated item macro calls require a fixed name and an active same-file definition",
            ExpansionFault.Hygiene => "native item macro cannot separate overlapping template and captured names",
            ExpansionFault.Depth => "macro capture is used at the wrong repetition depth",
            ExpansionFault.Recursion => "macro recursion limit of 256 exceeded",
            ExpansionFault.Scope => "native macro expansion requires file-level definitions",
            ExpansionFault.Expression => "native macro expansion requires an expression invocation",
            ExpansionFault.Size => "expanded source exceeds the span representation"
        }
    }
}
pub copy type Origin { pub start: usize; pub spelling: Span; pub invocation: Span?; pub reference: bool }
pub type Expansion { pub bytes: List<u8>; pub origins: List<Origin>; pub assemblies: List<u32> }

copy enum Fragment { Ident, Literal, Symbol, Type }
copy enum Matcher { Fixed(Span), Capture(Fragment) }
copy enum Substitution { Fixed(Token), Trivia(Span), Capture(Slot), Repeat(usize) }
copy enum Quantifier { Star, Plus, Optional }
copy type Repetition { separator: Span?; quantifier: Quantifier }
copy type Slot { index: usize; repeated: bool }
type Pattern { fixed: List<Matcher>; repeated: List<Matcher>; repetition: Repetition?; suffix: List<Matcher> }
type RepeatTemplate { parts: List<Substitution>; repetition: Repetition }
type Template { parts: List<Substitution>; repeats: List<RepeatTemplate>; reference: bool }
type Rule { pattern: Pattern; output: Template }
copy type CaptureValue { span: Span; identifier: bool }
type Captures { fixed: List<CaptureValue>; repeated: List<List<CaptureValue>> }
copy enum PieceOrigin { Template, Argument, Forwarded }
type Piece { bytes: List<u8>; span: Span; origin: PieceOrigin; reference: bool }
pub type Edit { span: Span; tokens: List<Piece>; item: bool }
copy enum NameRole { Other, BareType, CallReceiver, ProjectionReceiver, IntegerConstantReceiver, Interface, Member }
copy type NameUses { fixed: bool; captured: bool; fixed_other: bool; captured_other: bool; forwarded_interface: bool }

type Arguments<region r> {
    bytes: read [u8] from r
    origins: read [Origin] from r
    pieces: read [Piece] from r
}

extend<region r> Arguments<region r> {
    fn piece_at(offset: usize): usize {
        var begin = 0usize
        var end = self.pieces.len()
        while begin < end {
            let middle = begin + (end - begin) / 2usize
            if self.origins[2usize * middle].start <= offset { begin = middle + 1usize }
            else { end = middle }
        }
        begin - 1usize
    }

    fn capture_origin(value: CaptureValue, span: Span): (Span, PieceOrigin) throws ExpansionError {
        if self.pieces.is_empty() { return (value.span, PieceOrigin.Argument) }
        let index = self.piece_at(value.span.begin as usize)
        let offset = self.origins[2usize * index].start
        let piece = read self.pieces[index]
        if value.span.end as usize > offset + piece.bytes.len() {
            throw ExpansionError(span, ExpansionFault.RuleSubset)
        }
        let origin = if value.identifier {
            if let PieceOrigin.Argument = piece.origin { PieceOrigin.Argument } else { PieceOrigin.Forwarded }
        } else { PieceOrigin.Argument }
        (Span(piece.span.source, piece.span.begin + (value.span.begin as usize - offset) as u32,
            piece.span.begin + (value.span.end as usize - offset) as u32), origin)
    }
}

fn spelling<region r>(read bytes: [u8] from r, span: Span): read [u8] from r {
    read bytes[span.begin as usize..span.end as usize]
}

fn significant(read parsed: Parsed, tree: SyntaxNode): List<Token> {
    var tokens = List<Token>()
    for index in (tree.tokens.begin + 1u32)..(tree.tokens.end - 1u32) {
        let token = parsed.tokens[index as usize]
        if !token.kind.is(Kind.Space) && !token.kind.is(Kind.Comment) && !token.kind.is(Kind.Newline) {
            tokens.push(token)
        }
    }
    tokens
}

fn at(read bytes: [u8], read tokens: List<Token>, index: usize, read text: [u8]): bool {
    index < tokens.len() && spelling(bytes, tokens[index].span) == text
}

fn close_group(read bytes: [u8], read tokens: List<Token>, opening: usize): usize {
    let open = spelling(bytes, tokens[opening].span)
    let close = if open == b"(" { b")" } else { b"}" }
    var depth = 1usize
    for i in (opening + 1usize)..tokens.len() {
        if at(bytes, tokens, i, open) { depth += 1usize }
        if at(bytes, tokens, i, close) {
            depth -= 1usize
            if depth == 0usize { return i }
        }
    }
    tokens.len()
}

fn repetition_suffix(read bytes: [u8], read tokens: List<Token>, mut index: usize, error: ExpansionError): Repetition throws ExpansionError {
    var separator: Span? = none
    if !at(bytes, tokens, index, b"*") && !at(bytes, tokens, index, b"+") && !at(bytes, tokens, index, b"?") {
        if !at(bytes, tokens, index, b",") && !at(bytes, tokens, index, b";") { throw error }
        separator = present(tokens[index].span)
        index += 1usize
    }
    let quantifier = if at(bytes, tokens, index, b"*") { Quantifier.Star }
        else if at(bytes, tokens, index, b"+") { Quantifier.Plus }
        else if at(bytes, tokens, index, b"?") && separator.is_none() { Quantifier.Optional }
        else { throw error }
    index += 1usize
    Repetition(separator, quantifier)
}

fn literal(read bytes: [u8], token: Token): bool {
    token.kind.is(Kind.Integer) || token.kind.is(Kind.Floating) || token.kind.is(Kind.Character) ||
        token.kind.is(Kind.Byte) || token.kind.is(Kind.Text) || token.kind.is(Kind.PrefixedText) ||
        (token.kind.is(Kind.Word) && (spelling(bytes, token.span) == b"true" || spelling(bytes, token.span) == b"false"))
}

fn template_token(read bytes: [u8], token: Token): bool {
    if literal(bytes, token) { return true }
    if !token.kind.is(Kind.Symbol) { return false }
    let text = spelling(bytes, token.span)
    text == b"(" || text == b")" || text == b"+" || text == b"-" || text == b"*" ||
        text == b"/" || text == b"%" || text == b"==" || text == b"!=" || text == b"<=" ||
        text == b">=" || text == b"&&" || text == b"||" || text == b","
}

fn reference_shape(read bytes: [u8], read tokens: [Token]): bool {
    let symbols = [0u8, b'.', 0u8, b'.', 0u8, b'<', 0u8, b'>', b'(', b')', b'.', 0u8]
    if tokens.len() != symbols.len() { return false }
    for index in 0usize..symbols.len() {
        let token = tokens[index]
        let expected = symbols[index]
        if expected == 0u8 {
            if !is_identifier(bytes, token) { return false }
        } else if token.span.end - token.span.begin != 1u32 || bytes[token.span.begin as usize] != expected {
            return false
        }
    }
    true
}

fn matcher(read bytes: [u8], read tokens: List<Token>, mut index: usize, end: usize,
    mut slots: Map<List<u8>, Slot>, repeated: bool, first_slot: usize, error: ExpansionError): List<Matcher> throws ExpansionError {
    var pattern = List<Matcher>()
    var count = first_slot
    while index < end {
        let token = tokens[index]
        let text = spelling(bytes, token.span)
        if text == b"$" {
            if at(bytes, tokens, index + 1usize, b"(") && !repeated { break }
            if index + 3usize >= end || !at(bytes, tokens, index + 2usize, b":") { throw error }
            let present(name) = tokens[index + 1usize].identifier(bytes) else { throw error }
            let fragment = spelling(bytes, tokens[index + 3usize].span)
            let kind = if fragment == b"ident" || fragment == b"identifier" { Fragment.Ident }
                else if fragment == b"literal" { Fragment.Literal }
                else if fragment == b"tt" || fragment == b"token-tree" { Fragment.Symbol }
                else if (fragment == b"ty" || fragment == b"type") && index + 4usize < end &&
                    at(bytes, tokens, index + 4usize, b"=>") { Fragment.Type }
                else { throw error }
            if slots.insert(take name, Slot(count, repeated)).is_present() {
                throw ExpansionError(token.span, ExpansionFault.DuplicateCapture)
            }
            pattern.push(Matcher.Capture(kind))
            count += 1usize
            index += 4usize
        } else {
            if text == b"(" || text == b")" || text == b"[" || text == b"{" || text == b"]" || text == b"}" { throw error }
            pattern.push(Matcher.Fixed(token.span))
            index += 1usize
        }
    }
    pattern
}

fn repetition_boundary(read bytes: [u8], first: Matcher, repetition: Repetition, token: Token): bool {
    let text = spelling(bytes, token.span)
    if let present(separator) = repetition.separator {
        if text == spelling(bytes, separator) { return false }
    }
    match first {
        Matcher.Fixed(span) => spelling(bytes, span) != text,
        Matcher.Capture(Fragment.Ident) => !is_identifier(bytes, token),
        Matcher.Capture(Fragment.Literal) => !literal(bytes, token) && text != b"-",
        Matcher.Capture(Fragment.Symbol) => !token.kind.is(Kind.Symbol),
        Matcher.Capture(Fragment.Type) => false
    }
}

fn template_parts(read bytes: [u8], read tokens: List<Token>, begin: usize, end: usize,
    read slots: Map<List<u8>, Slot>, repeated: bool, item: bool, mut repeats: List<RepeatTemplate>,
    error: ExpansionError): List<Substitution> throws ExpansionError {
    var output = List<Substitution>()
    var i = begin
    var previous = tokens[begin - 1usize].span.end
    var has_repeated = false
    while i < end {
        let token = tokens[i]
        if item && previous < token.span.begin {
            output.push(Substitution.Trivia(Span(token.span.source, previous, token.span.begin)))
        }
        i += 1usize
        if spelling(bytes, token.span) == b"$" {
            if i >= end { throw error }
            if at(bytes, tokens, i, b"(") {
                if repeated { throw error }
                let close = close_group(bytes, tokens, i)
                if close >= end { throw error }
                var nested = List<RepeatTemplate>()
                let parts = try template_parts(bytes, tokens, i + 1usize, close, slots, true, item, mut nested, error)
                i = close + 1usize
                let repetition = try repetition_suffix(bytes, tokens, mut i, error)
                if i > end { throw error }
                output.push(Substitution.Repeat(repeats.len()))
                repeats.push(RepeatTemplate(take parts, repetition))
            } else {
                let present(name) = tokens[i].identifier(bytes) else { throw error }
                let present(slot) = slots.get(name) else {
                    throw ExpansionError(tokens[i].span, ExpansionFault.Unbound)
                }
                if slot.repeated && !repeated { throw ExpansionError(tokens[i].span, ExpansionFault.Depth) }
                has_repeated = has_repeated || slot.repeated
                output.push(Substitution.Capture(*slot))
                i += 1usize
            }
        } else {
            if !item && !template_token(bytes, token) { throw error }
            output.push(Substitution.Fixed(token))
        }
        previous = tokens[i - 1usize].span.end
    }
    if item && previous < tokens[end].span.begin {
        output.push(Substitution.Trivia(Span(tokens[end].span.source, previous, tokens[end].span.begin)))
    }
    if repeated && !has_repeated { throw ExpansionError(tokens[begin - 1usize].span, ExpansionFault.Depth) }
    output
}

fn rules(read bytes: [u8], read tokens: List<Token>, span: Span, item: bool): List<Rule> throws ExpansionError {
    let unsupported = ExpansionError(span, ExpansionFault.RuleSubset)
    let malformed = ExpansionError(span, ExpansionFault.Malformed)
    var result = List<Rule>()
    var i = 0usize
    while i < tokens.len() {
        if !at(bytes, tokens, i, b"(") { throw unsupported }
        let end = close_group(bytes, tokens, i)
        if end == tokens.len() { throw malformed }
        i += 1usize
        var slots = Map<List<u8>, Slot>()
        let fixed = try matcher(bytes, tokens, mut i, end, mut slots, false, 0usize, unsupported)
        let fixed_count = slots.len()
        var repeated = List<Matcher>()
        var repetition: Repetition? = none
        var suffix = List<Matcher>()
        if i < end {
            let close = close_group(bytes, tokens, i + 1usize)
            if close >= end { throw malformed }
            i += 2usize
            repeated = try matcher(bytes, tokens, mut i, close, mut slots, true, 0usize, unsupported)
            if repeated.is_empty() { throw unsupported }
            i = close + 1usize
            let segment = try repetition_suffix(bytes, tokens, mut i, unsupported)
            repetition = present(segment)
            if i < end {
                let boundary = tokens[i]
                if spelling(bytes, boundary.span) == b"$" ||
                    !repetition_boundary(bytes, repeated[0usize], segment, boundary) { throw unsupported }
                suffix = try matcher(bytes, tokens, mut i, end, mut slots, false, fixed_count, unsupported)
                if i != end { throw unsupported }
            }
        }
        i = end + 1usize
        if !at(bytes, tokens, i, b"=>") || !at(bytes, tokens, i + 1usize, b"{") { throw malformed }
        let close = close_group(bytes, tokens, i + 1usize)
        if close == tokens.len() { throw malformed }
        var repeats = List<RepeatTemplate>()
        let reference = !item && reference_shape(bytes, read tokens.as_slice()[i + 2usize..close])
        let output = try template_parts(bytes, tokens, i + 2usize, close, slots, false, item || reference, mut repeats, unsupported)
        if output.is_empty() && !item { throw unsupported }
        result.push(Rule(Pattern(take fixed, take repeated, repetition, take suffix),
            Template(take output, take repeats, reference)))
        i = close + 1usize
        while at(bytes, tokens, i, b";") { i += 1usize }
    }
    result
}

fn match_type(read bytes: [u8], read arguments: List<Token>, mut i: usize): CaptureValue? {
    let first = arguments[i].span
    var depth = 0usize
    var identifiers = false
    var end = first.begin
    while i < arguments.len() {
        let token = arguments[i]
        let text = spelling(bytes, token.span)
        if token.kind.is(Kind.Symbol) {
            if depth == 0usize && text == b"=>" { break }
            if text == b"(" || text == b"[" || text == b"{" { depth += 1usize }
            if text == b")" || text == b"]" || text == b"}" {
                if depth == 0usize { return none }
                depth -= 1usize
            }
        }
        identifiers = identifiers || is_identifier(bytes, token)
        end = token.span.end
        i += 1usize
    }
    if i == arguments.len() || end == first.begin { return none }
    let span = Span(first.source, first.begin, end)
    if !is_type_fragment(spelling(bytes, span), first.source) { return none }
    present(CaptureValue(span, identifiers))
}

fn match_parts(read definition: [u8], read bytes: [u8], read parts: List<Matcher>,
    read arguments: List<Token>, mut i: usize): List<CaptureValue>? {
    var captures = List<CaptureValue>()
    for part in parts.as_slice() {
        if i >= arguments.len() { return none }
        let token = arguments[i]
        match part {
            Matcher.Fixed(span) => { if spelling(definition, span) != spelling(bytes, token.span) { return none } },
            Matcher.Capture(Fragment.Ident) => {
                if !is_identifier(bytes, token) { return none }
                captures.push(CaptureValue(token.span, true))
            },
            Matcher.Capture(Fragment.Type) => {
                let present(value) = match_type(bytes, arguments, mut i) else { return none }
                captures.push(value)
                continue
            },
            Matcher.Capture(Fragment.Literal) => {
                var span = token.span
                if spelling(bytes, token.span) == b"-" && i + 1usize < arguments.len() &&
                    (arguments[i + 1usize].kind.is(Kind.Integer) || arguments[i + 1usize].kind.is(Kind.Floating)) {
                    i += 1usize
                    span.end = arguments[i].span.end
                } else if !literal(bytes, token) { return none }
                captures.push(CaptureValue(span, false))
            },
            Matcher.Capture(Fragment.Symbol) => {
                if !token.kind.is(Kind.Symbol) { return none }
                let text = spelling(bytes, token.span)
                if text == b"(" || text == b")" || text == b"[" || text == b"]" || text == b"{" || text == b"}" {
                    return none
                }
                captures.push(CaptureValue(token.span, false))
            }
        }
        i += 1usize
    }
    present(take captures)
}

fn cardinality(quantifier: Quantifier, count: usize): bool {
    match quantifier {
        Quantifier.Star => true,
        Quantifier.Plus => count != 0usize,
        Quantifier.Optional => count <= 1usize
    }
}

fn match_rule(read definition: [u8], read bytes: [u8], read pattern: Pattern, read arguments: List<Token>): Captures? {
    var i = 0usize
    let present(prefix) = match_parts(definition, bytes, pattern.fixed, arguments, mut i) else { return none }
    var fixed = take prefix
    var repeated = List<List<CaptureValue>>()
    if let present(repetition) = pattern.repetition {
        let boundary = if !pattern.suffix.is_empty(), let Matcher.Fixed(span) = pattern.suffix[0usize] {
            present(spelling(definition, span))
        } else { none }
        while i < arguments.len() {
            if let present(text) = boundary {
                if text == spelling(bytes, arguments[i].span) { break }
            }
            if !repeated.is_empty(), let present(separator) = repetition.separator {
                if spelling(definition, separator) != spelling(bytes, arguments[i].span) { return none }
                i += 1usize
            }
            let present(group) = match_parts(definition, bytes, pattern.repeated, arguments, mut i) else { return none }
            repeated.push(take group)
        }
        if !cardinality(repetition.quantifier, repeated.len()) { return none }
    }
    if !pattern.suffix.is_empty() {
        var present(suffix) = match_parts(definition, bytes, pattern.suffix, arguments, mut i) else { return none }
        fixed.append(mut suffix)
    }
    if i != arguments.len() { return none }
    present(Captures(take fixed, take repeated))
}

type Materializer<region r> {
    definition: read [u8] from r
    arguments: Arguments<region r>
    pieces: List<Piece>
}

extend<region r> Materializer<region r> {
    mut fn emit(read parts: List<Substitution>, read repeats: List<RepeatTemplate>,
        read captures: Captures, row: usize, span: Span): Unit throws ExpansionError {
        for part in parts.as_slice() {
            match part {
                Substitution.Fixed(token) => {
                    self.pieces.push(Piece(spelling(self.definition, token.span).to_vec(), token.span, PieceOrigin.Template, false))
                },
                Substitution.Trivia(trivia) => {
                    self.pieces.push(Piece(spelling(self.definition, trivia).to_vec(), trivia, PieceOrigin.Template, false))
                },
                Substitution.Capture(slot) => {
                    let value = if slot.repeated { captures.repeated[row][slot.index] } else { captures.fixed[slot.index] }
                    let (spelled_at, origin) = try self.arguments.capture_origin(value, span)
                    self.pieces.push(Piece(spelling(self.arguments.bytes, value.span).to_vec(), spelled_at, origin, false))
                },
                Substitution.Repeat(index) => {
                    let segment = read repeats[index]
                    let count = captures.repeated.len()
                    if !cardinality(segment.repetition.quantifier, count) {
                        throw ExpansionError(span, ExpansionFault.Depth)
                    }
                    for row in 0usize..count {
                        if row != 0usize, let present(separator) = segment.repetition.separator {
                            self.pieces.push(Piece(spelling(self.definition, separator).to_vec(), separator, PieceOrigin.Template, false))
                        }
                        try self.emit(segment.parts, repeats, captures, row, span)
                    }
                }
            }
        }
    }
}

type Replacement { begin: usize; end: usize; edit: Edit }

type ItemScope<region r> {
    bytes: read [u8] from r
    syntax: read Parsed from r
    definitions: read Map<List<u8>, NodeId> from r
    root: Span
    active: List<Span>
    names: Map<List<u8>, NameUses>
}

extend<region r> ItemScope<region r> {
    mut fn expand(declaration: SyntaxNode, read arguments: Arguments, read parsed: Parsed,
        invocation: SyntaxNode, site: Span, mut detail: String): Edit throws ExpansionError {
        let identifier = child(self.syntax, declaration, declaration.children.end - declaration.children.begin - 2u32)
        var name = identifier.span
        if self.syntax.tokens[identifier.tokens.begin as usize].kind.is(Kind.QuotedWord) {
            name.begin += 1u32
            name.end -= 1u32
        }
        if self.active.len() == 256usize {
            detail.push_str(ExpansionFault.Recursion.message())
            detail.push_str(" while expanding '")
            detail.push_str(from_utf8(spelling(self.bytes, name)).or_panic())
            detail.push_str("!'; expansion path: ")
            var first = true
            for entry in self.active.as_slice() {
                if !first { detail.push_str(" -> ") }
                detail.push_str(from_utf8(spelling(self.bytes, entry)).or_panic())
                detail.push_str("!")
                first = false
            }
            throw ExpansionError(self.root, ExpansionFault.Recursion)
        }
        self.active.push(name)
        let edit = try materialize(self.bytes, self.syntax, declaration, arguments, parsed, invocation, site)
        let result = try self.expand_items(take edit, mut detail)
        let _ = self.active.pop()
        take result
    }

    mut fn expand_items(take edit: Edit, mut detail: String): Edit throws ExpansionError {
        var edit = take edit
        var generated = Expansion(List<u8>(), List<Origin>(), List<u32>())
        try generated.write_edit(edit)
        let arguments = Arguments(generated.bytes.as_slice(), generated.origins.as_slice(), edit.tokens.as_slice())
        let parsed = parse(arguments.bytes, edit.span.source)
        var references = List<usize>()
        let calls = try item_calls(edit, arguments, parsed, mut references)
        try check_item_names(mut self.names, arguments, parsed, calls.as_slice())
        var replacements = List<Replacement>()
        for call in calls.as_slice() {
            let begin = arguments.piece_at(call.span.begin as usize)
            let end = arguments.piece_at(call.span.end as usize - 1usize) + 1usize
            let site = edit.tokens[begin].span
            let token = parsed.tokens[call.tokens.begin as usize]
            let present(name) = token.identifier(arguments.bytes) else { throw ExpansionError(site, ExpansionFault.ItemTarget) }
            let present(id) = self.definitions.get(name) else { throw ExpansionError(site, ExpansionFault.ItemTarget) }
            let declaration = self.syntax.nodes[id.index as usize]
            let replacement = try self.expand(declaration, arguments, parsed, call, site, mut detail)
            replacements.push(Replacement(begin, end, take replacement))
        }
        for index in references.as_slice() { edit.tokens[index].reference = true }
        if calls.is_empty() { return take edit }
        replacements.reverse()
        var output = List<Piece>()
        var index = 0usize
        var skip_until = 0usize
        for piece in take edit.tokens {
            if let present(next) = replacements.last(), next.begin == index {
                let replacement = replacements.pop().or_panic()
                var tokens = take replacement.edit.tokens
                output.append(mut tokens)
                let site = replacement.edit.span
                output.push(Piece(b"\n".to_vec(), Span(site.source, site.end, site.end), PieceOrigin.Template, false))
                skip_until = replacement.end
            }
            if index >= skip_until { output.push(take piece) }
            index += 1usize
        }
        Edit(edit.span, take output, true)
    }
}

fn implementation_names(read parsed: Parsed, extension: SyntaxNode, mut roles: Map<u32, NameRole>): Unit {
    let target = if child(parsed, extension, 0u32).kind.is(NodeKind.GenericParameters) { 1u32 } else { 0u32 }
    let bound = child(parsed, extension, target + 1u32)
    let name = if bound.kind.is(NodeKind.TypeApply) { child(parsed, bound, 0u32) } else { bound }
    if !name.kind.is(NodeKind.TypeName) || name.children.end - name.children.begin != 1u32 { return }
    let _ = roles.insert(child(parsed, name, 0u32).span.begin, NameRole.Interface)
    let members = child(parsed, extension, extension.children.end - extension.children.begin - 1u32)
    for index in members.children.begin..members.children.end {
        let member = parsed.nodes[parsed.children[index as usize].index as usize]
        if !member.kind.is(NodeKind.Function) { continue }
        for part in member.children.begin..member.children.end {
            let name = parsed.nodes[parsed.children[part as usize].index as usize]
            if name.kind.is(NodeKind.Name) {
                let _ = roles.insert(name.span.begin, NameRole.Member)
                break
            }
        }
    }
}

fn integer_constant_receiver(read bytes: [u8], base: SyntaxNode, member: SyntaxNode): bool {
    if !base.kind.is(NodeKind.Name) { return false }
    let field = spelling(bytes, member.span)
    if field != b"BITS" && field != b"MIN" && field != b"MAX" &&
        field != b"`BITS`" && field != b"`MIN`" && field != b"`MAX`" { return false }
    let name = spelling(bytes, base.span)
    name == b"i8" || name == b"i16" || name == b"i32" || name == b"i64" || name == b"i128" || name == b"isize" ||
        name == b"u8" || name == b"u16" || name == b"u32" || name == b"u64" || name == b"u128" || name == b"usize"
}

fn check_item_names(mut names: Map<List<u8>, NameUses>, read arguments: Arguments, read parsed: Parsed,
    read calls: [SyntaxNode]): Unit throws ExpansionError {
    var roles = Map<u32, NameRole>()
    for node in parsed.nodes.as_slice() {
        if node.kind.is(NodeKind.TypeName) && node.children.end - node.children.begin == 1u32 {
            let name = child(parsed, node, 0u32)
            if name.kind.is(NodeKind.Name) {
                let offset = name.span.begin
                let _ = roles.insert(offset, NameRole.BareType)
            }
        } else if node.kind.is(NodeKind.Projection) {
            let subject = child(parsed, node, 0u32)
            if subject.kind.is(NodeKind.Name) {
                let _ = roles.insert(subject.span.begin, NameRole.ProjectionReceiver)
            }
        } else if node.kind.is(NodeKind.Field) {
            let base = child(parsed, node, 0u32)
            if integer_constant_receiver(arguments.bytes, base, child(parsed, node, 1u32)) {
                let _ = roles.insert(base.span.begin, NameRole.IntegerConstantReceiver)
            }
        } else if node.kind.is(NodeKind.Call) {
            let callee = child(parsed, node, 0u32)
            if callee.kind.is(NodeKind.Field) {
                let _ = roles.insert(child(parsed, callee, 1u32).span.begin, NameRole.Member)
                let base = child(parsed, callee, 0u32)
                if base.kind.is(NodeKind.Name) {
                    let offset = base.span.begin
                    let _ = roles.insert(offset, NameRole.CallReceiver)
                }
            }
        } else if node.kind.is(NodeKind.Extension) {
            implementation_names(parsed, node, mut roles)
        }
    }
    var call = 0usize
    var index = 0usize
    for token in parsed.tokens.as_slice() {
        while call < calls.len() && calls[call].span.end <= token.span.begin { call += 1usize }
        if call < calls.len() && calls[call].span.begin <= token.span.begin { continue }
        let present(name) = token.identifier(arguments.bytes) else { continue }
        let role = if let present(found) = roles.get(token.span.begin) { *found } else { NameRole.Other }
        while index + 1usize < arguments.pieces.len() &&
            arguments.origins[2usize * (index + 1usize)].start <= token.span.begin as usize {
            index += 1usize
        }
        let piece = read arguments.pieces[index]
        var uses = if let present(found) = names.get(name) { *found } else { NameUses(false, false, false, false, false) }
        match piece.origin {
            PieceOrigin.Argument => {
                uses.captured = true
                match role {
                    NameRole.BareType | NameRole.Interface | NameRole.CallReceiver | NameRole.ProjectionReceiver | NameRole.IntegerConstantReceiver => {},
                    _ => { uses.captured_other = true }
                }
            },
            PieceOrigin.Template => {
                uses.fixed = true
                match role {
                    NameRole.BareType | NameRole.Interface => {},
                    _ => { uses.fixed_other = true }
                }
            },
            PieceOrigin.Forwarded => match role {
                NameRole.Member => { continue },
                NameRole.Interface => { uses.forwarded_interface = true },
                _ => { throw ExpansionError(piece.span, ExpansionFault.Hygiene) }
            }
        }
        if (uses.fixed && uses.captured && (uses.fixed_other || uses.captured_other)) ||
            (uses.forwarded_interface && (uses.fixed || uses.captured)) {
            throw ExpansionError(piece.span, ExpansionFault.Hygiene)
        }
        let _ = names.insert(take name, uses)
    }
}

fn item_calls(read edit: Edit, read arguments: Arguments, read parsed: Parsed,
    mut references: List<usize>): List<SyntaxNode> throws ExpansionError {
    let root_id = parsed.root
    let present(root) = root_id else { throw ExpansionError(edit.span, ExpansionFault.Item) }
    if parsed.diagnostics.error_count != 0usize { throw ExpansionError(edit.span, ExpansionFault.Item) }
    let file = parsed.nodes[root.index as usize]
    var calls = List<SyntaxNode>()
    for index in file.children.begin..file.children.end {
        let item = parsed.nodes[parsed.children[index as usize].index as usize]
        if item.kind.is(NodeKind.Extension) { continue }
        if item.kind.is(NodeKind.MacroInvocation) {
            let first = arguments.piece_at(item.span.begin as usize)
            if item.operation.is_present() || item.children.end - item.children.begin != 2u32 {
                throw ExpansionError(edit.tokens[first].span, ExpansionFault.ItemTarget)
            }
            let PieceOrigin.Template = edit.tokens[first].origin else { throw ExpansionError(edit.tokens[first].span, ExpansionFault.ItemTarget) }
            calls.push(item)
            continue
        }
        if !item.kind.is(NodeKind.Function) { throw ExpansionError(edit.span, ExpansionFault.Item) }
        let body = child(parsed, item, item.children.end - item.children.begin - 1u32)
        var fixed_body = false
        if body.kind.is(NodeKind.Block) {
            let tokens = significant(parsed, body)
            if reference_shape(arguments.bytes, tokens.as_slice()) {
                fixed_body = true
                for token in tokens.as_slice() {
                    let PieceOrigin.Template = edit.tokens[arguments.piece_at(token.span.begin as usize)].origin else {
                        fixed_body = false
                        break
                    }
                }
                if fixed_body {
                    references.push(arguments.piece_at(tokens[0usize].span.begin as usize))
                    references.push(arguments.piece_at(tokens[tokens.len() - 1usize].span.begin as usize))
                }
            }
        }
        var index = item.children.begin
        while index < item.children.end {
            let part = parsed.nodes[parsed.children[index as usize].index as usize]
            if part.kind.is(NodeKind.Name) {
                let piece = arguments.piece_at(part.span.begin as usize)
                let from_argument = if let PieceOrigin.Argument = edit.tokens[piece].origin { true } else { false }
                if !from_argument {
                    if !fixed_body || index != item.children.begin || item.children.end - index != 4u32 {
                        throw ExpansionError(edit.span, ExpansionFault.Hygiene)
                    }
                    let parameters = child(parsed, item, 1u32)
                    let result = child(parsed, item, 2u32)
                    if !parameters.kind.is(NodeKind.Parameters) || parameters.children.begin != parameters.children.end ||
                        !result.kind.is(NodeKind.TypeName) || result.children.end - result.children.begin != 1u32 {
                        throw ExpansionError(edit.span, ExpansionFault.Hygiene)
                    }
                }
                break
            }
            index += 1u32
        }
        if index == item.children.end { throw ExpansionError(edit.span, ExpansionFault.Item) }
    }
    var call_count = 0usize
    for node in parsed.nodes.as_slice() {
        if node.kind.is(NodeKind.MacroInvocation) { call_count += 1usize }
        if node.kind.is(NodeKind.MacroDefinition) || node.kind.is(NodeKind.Attribute) {
            throw ExpansionError(edit.span, ExpansionFault.Item)
        }
    }
    if call_count != calls.len() { throw ExpansionError(edit.span, ExpansionFault.Item) }
    take calls
}

fn materialize(read definition: [u8], read definition_syntax: Parsed, declaration: SyntaxNode,
    read input: Arguments, read parsed: Parsed, invocation: SyntaxNode, site: Span): Edit throws ExpansionError {
    let item = invocation.operation.is_none()
    let template = child(definition_syntax, declaration, declaration.children.end - declaration.children.begin - 1u32)
    let ruleset = try rules(definition, significant(definition_syntax, template), declaration.span, item)
    let arguments = significant(parsed, child(parsed, invocation, invocation.children.end - invocation.children.begin - 1u32))
    for rule in ruleset.as_slice() {
        let present(captures) = match_rule(definition, input.bytes, rule.pattern, arguments) else { continue }
        if rule.output.reference && declaration.span.source != invocation.span.source {
            throw ExpansionError(site, ExpansionFault.RuleSubset)
        }
        var output = Materializer(read definition, Arguments(input.bytes, input.origins, input.pieces), List<Piece>())
        try output.emit(rule.output.parts, rule.output.repeats, captures, 0usize, site)
        if rule.output.reference {
            let parts = rule.output.parts.as_slice()
            let index = if let Substitution.Trivia(_) = parts[0usize] { 1usize } else { 0usize }
            output.pieces[index].reference = true
            let last = parts.len() - 1usize
            let field = if let Substitution.Trivia(_) = parts[last] { last - 1usize } else { last }
            output.pieces[field].reference = true
        }
        return Edit(site, take output.pieces, item)
    }
    throw ExpansionError(site, ExpansionFault.NoMatch)
}

pub fn expand_invocation(read definition: [u8], read definition_syntax: Parsed, declaration: SyntaxNode,
    read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode,
    mut detail: String, read locals: Map<List<u8>, NodeId> = Map<List<u8>, NodeId>()): Edit throws ExpansionError {
    let origins = List<Origin>()
    let pieces = List<Piece>()
    let input = Arguments(read bytes, origins.as_slice(), pieces.as_slice())
    if invocation.operation.is_present() {
        return try materialize(definition, definition_syntax, declaration, input, parsed, invocation, invocation.span)
    }
    if declaration.span.source != invocation.span.source {
        throw ExpansionError(invocation.span, ExpansionFault.ItemTarget)
    }
    let head = child(parsed, invocation, invocation.children.end - invocation.children.begin - 2u32)
    let root = Span(invocation.span.source, head.span.begin, invocation.span.end)
    var scope = ItemScope(read definition, read definition_syntax, read locals, root, List<Span>(), Map<List<u8>, NameUses>())
    try scope.expand(declaration, input, parsed, invocation, invocation.span, mut detail)
}

fn child(read parsed: Parsed, node: SyntaxNode, index: u32): SyntaxNode {
    parsed.nodes[parsed.children[(node.children.begin + index) as usize].index as usize]
}

pub fn invocations(read parsed: Parsed, read items: [NodeId]): List<SyntaxNode> throws ExpansionError {
    var calls = List<SyntaxNode>()
    var pending = List<NodeId>()
    for id in items {
        let item = parsed.nodes[id.index as usize]
        if item.kind.is(NodeKind.MacroInvocation) { calls.push(item); continue }
        if !item.kind.is(NodeKind.Function) { continue }
        pending.push(id)
        while let present(next) = pending.pop() {
            let node = parsed.nodes[next.index as usize]
            if node.kind.is(NodeKind.MacroDefinition) {
                throw ExpansionError(node.span, ExpansionFault.Scope)
            } else if node.kind.is(NodeKind.MacroInvocation) {
                if node.operation.is_none() || node.children.end - node.children.begin != 2u32 {
                    throw ExpansionError(node.span, ExpansionFault.Expression)
                }
                calls.push(node)
            } else {
                for index in node.children.begin..node.children.end {
                    let id = parsed.children[index as usize]
                    pending.push(id)
                }
            }
        }
    }
    calls
}

pub fn apply(read bytes: [u8], take changes: List<Edit>): Expansion? throws ExpansionError {
    let assembly = List<Span>()
    try apply_with_assembly(bytes, take changes, assembly.as_slice())
}

pub fn apply_with_assembly(read bytes: [u8], take changes: List<Edit>, read assembly: [Span]): Expansion? throws ExpansionError {
    var edits = take changes
    if edits.is_empty() && assembly.is_empty() { return none }
    edits.sort_by_key(fn(read edit: Edit): u32 { edit.span.begin })
    var output = Expansion(List<u8>(), List<Origin>(), List<u32>())
    let source = if edits.is_empty() { assembly[0usize].source } else { edits[0usize].span.source }
    var start = 0u32
    for edit in edits.as_slice() {
        try output.copy_source(bytes, Span(source, start, edit.span.begin), assembly)
        try output.write_edit(edit)
        start = edit.span.end
    }
    let end = bytes.len() as u32
    try output.copy_source(bytes, Span(source, start, end), assembly)
    output.assemblies.sort_by_key(fn(read offset: u32): u32 { offset })
    output.origins.push(Origin(output.bytes.len(), Span(source, end, end), none, false))
    present(take output)
}

extend Expansion {
    mut fn copy_source(read bytes: [u8], span: Span, read assembly: [Span]): Unit throws ExpansionError {
        let start = self.bytes.len()
        try self.append(spelling(bytes, span), span, none, false)
        for selected in assembly {
            if selected.begin >= span.begin && selected.begin < span.end {
                let offset = start as u32 + selected.begin - span.begin
                self.assemblies.push(offset)
            }
        }
    }

    mut fn write_edit(read edit: Edit): Unit throws ExpansionError {
        if !edit.item { try self.group(b'(', edit.span) }
        for token in edit.tokens.as_slice() {
            try self.append(token.bytes.as_slice(), token.span, present(edit.span), token.reference)
            try self.group(b' ', edit.span)
        }
        try self.group(if edit.item { b'\n' } else { b')' }, edit.span)
    }

    mut fn append(read text: [u8], span: Span, invocation: Span?, reference: bool): Unit throws ExpansionError {
        if text.len() > SOURCE_BYTES - self.bytes.len() {
            throw ExpansionError(invocation.or(span), ExpansionFault.Size)
        }
        if text.is_empty() { return }
        self.origins.push(Origin(self.bytes.len(), span, invocation, reference))
        self.bytes.extend_from_slice(text)
    }
    mut fn group(byte: u8, span: Span): Unit throws ExpansionError {
        if self.bytes.len() == SOURCE_BYTES {
            throw ExpansionError(span, ExpansionFault.Size)
        }
        self.origins.push(Origin(self.bytes.len(), Span(span.source, span.begin, span.begin), present(span), false))
        self.bytes.push(byte)
    }
}

@test
fn repeated_extension_items(): Unit {
    let cases = [
        ("macro r { ($($t:ident),*) => { $( extend $t implements TryFrom<char> {\ntype Error = TryFromCharError\nstatic fn try_from(take value: char): Outcome<$t, TryFromCharError> {\nmatch (value as u32).checked_cast<$t>() { present(converted) => success(converted), none => failure(TryFromCharError()) }\n}\n} )* }; }\nr!(u8, u16, usize)", 3usize),
        ("macro r { ($($n:ident => $f:literal),*) => { extend<$($n: Clone),*> ($($n,)*) implements Clone {\nfn clone(): ($($n,)*) { ($($n.(Clone).clone(self.$f),)*) }\n} }; }\nr!(A => 0, B => 1)", 1usize),
        ("macro r { ($t:ident, $tr:ident, $m:ident, $op:tt) => { extend $t implements $tr<$t> {\ntype Output = $t\nfn $m(read rhs: $t): $t { self $op rhs }\n} }; }\nr!(f32, Add, add, +)", 1usize),
        ("macro r { ($t:ident; $($s:ident),*) => { $( extend $t implements From<$s> {\nstatic fn from(take value: $s): $t { value as $t }\n} )* }; }\nr!(u16; u8, bool)", 2usize)
    ]
    for (source, expected) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "item macro fixture did not parse")
        let declaration = child(parsed, root, 0u32)
        let call = child(parsed, root, 1u32)
        var detail = alloc.string.new()
        let edit = (take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, call, mut detail)).or_panic()
        var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture result.write_edit(edit)).or_panic()
        let expanded = parse(result.bytes.as_slice(), 0u32)
        let expanded_root = expanded.root
        let items = expanded.nodes[expanded_root.or_panic().index as usize].children
        assert(expanded.diagnostics.error_count == 0usize && (items.end - items.begin) as usize == expected,
            "macro emitted the wrong number of extension items")
    }
}

@test
fn generated_item_calls(): Unit {
    let bytes = b"macro leaf { ($name:ident) => { fn $name(): i32 { 21 } }; }\nmacro outer { ($name:ident) => { leaf!($name); extend u32 {} }; }\nouter!(answer)"
    let parsed = parse(bytes, 0u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    var locals = Map<List<u8>, NodeId>()
    let leaf = parsed.children[root.children.begin as usize]
    let _ = locals.insert(b"leaf".to_vec(), leaf)
    let invocation = child(parsed, root, 2u32)
    var detail = alloc.string.new()
    let edit = (take capture expand_invocation(bytes, parsed, child(parsed, root, 1u32), bytes, parsed, invocation, mut detail, locals)).or_panic()
    var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture result.write_edit(edit)).or_panic()
    let expanded = parse(result.bytes.as_slice(), 0u32)
    let expanded_root = expanded.root
    let file = expanded.nodes[expanded_root.or_panic().index as usize]
    assert(expanded.diagnostics.error_count == 0usize && file.children.end - file.children.begin == 2u32,
        "nested call did not preserve the surrounding item")
    let function = child(expanded, file, 0u32)
    let extension_item = child(expanded, file, 1u32)
    assert(function.kind.is(NodeKind.Function) && extension_item.kind.is(NodeKind.Extension),
        "nested call emitted items out of order")
    var saw_capture = false
    var saw_definition = false
    for origin in result.origins.as_slice() {
        let text = spelling(bytes, origin.spelling)
        if text == b"answer" {
            saw_capture = origin.spelling.begin > invocation.span.begin
        } else if text == b"21" {
            saw_definition = origin.spelling.begin < child(parsed, root, 1u32).span.begin
        }
    }
    assert(saw_capture && saw_definition, "nested call lost its capture or definition origin")
}

@test
fn repeated_type_capture(): Unit {
    let bytes = b"macro r { ($($t:ty => $field:literal),*) => { extend ($($t,)*) {\nstatic fn fields(take value: ($($t,)*)): [u8; 2] { [$(value.$field,)*] }\n} }; }\nr!(i16 => 0, (i32, i32) => 1)\nr!(i16 + i32 => 0)"
    let tree = parse(bytes, 7u32)
    let root_id = tree.root
    let root = tree.nodes[root_id.or_panic().index as usize]
    let declaration = child(tree, root, 0u32)
    let invocation = child(tree, root, 1u32)
    var detail = alloc.string.new()
    let success(edit) = take capture expand_invocation(bytes, tree, declaration, bytes, tree, invocation, mut detail) else {
        core.panic.panic("valid type capture did not expand")
    }
    var expansion = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture expansion.write_edit(edit)).or_panic()
    let parsed = parse(expansion.bytes.as_slice(), 7u32)
    assert(parsed.diagnostics.error_count == 0usize, "captured type did not reparse")
    var copies = 0usize
    for origin in expansion.origins.as_slice() {
        if spelling(bytes, origin.spelling) == b"(i32, i32)" {
            let site = origin.invocation.or_panic()
            assert(site.source == 7u32 && site.begin == invocation.span.begin && origin.spelling.begin > site.begin,
                "type capture lost its spelling or invocation span")
            copies += 1usize
        }
    }
    assert(copies == 2usize, "repeated type capture did not preserve both substitutions")
    let invalid = child(tree, root, 2u32)
    let failure(error) = take capture expand_invocation(bytes, tree, declaration, bytes, tree, invalid, mut detail) else {
        core.panic.panic("non-type fragment matched ty")
    }
    let ExpansionFault.NoMatch = error.fault else { core.panic.panic("non-type fragment reported the wrong failure") }
    assert(error.span.begin == invalid.span.begin, "failed type match lost its invocation span")
}

@test
fn repetition_matcher_suffix(): Unit {
    let bytes = b"macro r { ($name:ident: $($prefix:literal,)* ; $last:literal) => { fn $name(): i32 { $($prefix +)* $last } }; }\nr!(zero: ; 7)\nr!(many: 1, 2, 3, ; 9)\nr!(missing: 1, 2,)\nr!(wrong: 1, 2, : 9)\nr!(incomplete: 1, 2, ;)\nr!(missing_comma: 1 ; 9)"
    let parsed = parse(bytes, 7u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    assert(parsed.diagnostics.error_count == 0usize, "suffix matcher fixture did not parse")
    let declaration = child(parsed, root, 0u32)
    let expected = ["zero7", "many1239"]
    var detail = alloc.string.new()
    for index in 1u32..7u32 {
        let invocation = child(parsed, root, index)
        let attempt = take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, invocation, mut detail)
        if index <= 2u32 {
            let success(edit) = take attempt else { core.panic.panic("valid matcher suffix did not expand") }
            var result = Expansion(List<u8>(), List<Origin>(), List<u32>())
            (capture result.write_edit(edit)).or_panic()
            let expanded = parse(result.bytes.as_slice(), 7u32)
            assert(expanded.diagnostics.error_count == 0usize, "matcher suffix output did not reparse")
            var captured = List<u8>()
            for origin in result.origins.as_slice() {
                if origin.spelling.end > origin.spelling.begin && origin.spelling.begin >= invocation.span.begin {
                    let site = origin.invocation.or_panic()
                    assert(origin.spelling.source == 7u32 && site.source == 7u32 &&
                        site.begin == invocation.span.begin && site.end == invocation.span.end,
                        "suffix or repeated capture lost its origin")
                    captured.extend_from_slice(spelling(bytes, origin.spelling))
                }
            }
            assert(captured.as_slice() == expected[(index - 1u32) as usize].as_bytes(),
                "prefix, repeated, and suffix captures were not substituted in order")
        } else {
            let failure(error) = take attempt else { core.panic.panic("invalid matcher suffix expanded") }
            let ExpansionFault.NoMatch = error.fault else { core.panic.panic("invalid suffix reported the wrong failure") }
            assert(error.span.source == 7u32 && error.span.begin == invocation.span.begin &&
                error.span.end == invocation.span.end, "invalid suffix lost its invocation span")
        }
    }
}

@test
fn generated_item_forwarding(): Unit {
    let cases = [
        ("", "self.$operation(rhs)", true),
        ("", "let apply = 1; $operation", false),
        ("<Convert>", "self.$operation(rhs)", false)
    ]
    for (parameters, body, accepts) in cases {
        var source = alloc.string.new()
        source.push_str("macro inner { ($trait:ident, $method:ident, $operation:ident, $t:ident) => { extend")
        source.push_str(parameters)
        source.push_str(" $t implements $trait<$t> { fn $method(read rhs: $t): i32 { ")
        source.push_str(body)
        source.push_str(" } } }; }\nmacro relay { ($trait:ident, $method:ident, $operation:ident, $t:ident) => { inner!($trait, $method, $operation, $t) }; }\nmacro outer { ($t:ident) => { relay!(Convert, convert, apply, $t) }; }\nouter!(Num)")
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 7u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "forwarding fixture did not parse")
        var locals = Map<List<u8>, NodeId>()
        let inner = parsed.children[root.children.begin as usize]
        let relay = parsed.children[root.children.begin as usize + 1usize]
        let _ = locals.insert(b"inner".to_vec(), inner)
        let _ = locals.insert(b"relay".to_vec(), relay)
        let outer = child(parsed, root, 2u32)
        let call = child(parsed, root, 3u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, outer, bytes, parsed, call, mut detail, locals)
        if !accepts {
            let failure(error) = take result else { core.panic.panic("forwarded identifier bypassed lexical hygiene") }
            let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong forwarded identifier failure") }
            continue
        }
        let success(edit) = take result else { core.panic.panic("forwarded interface/member identifiers failed") }
        var expanded = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture expanded.write_edit(edit)).or_panic()
        var forwarded = 0usize
        var captured = 0usize
        for origin in expanded.origins.as_slice() {
            let text = spelling(bytes, origin.spelling)
            if text == b"Convert" || text == b"convert" || text == b"apply" {
                let site = origin.invocation.or_panic()
                assert(origin.spelling.source == 7u32 && origin.spelling.begin >= outer.span.begin &&
                    origin.spelling.end <= outer.span.end && site.begin == call.span.begin && site.end == call.span.end,
                    "forwarded identifier lost its authored spelling or root invocation")
                forwarded += 1usize
            } else if text == b"Num" {
                assert(origin.spelling.source == 7u32 && origin.spelling.begin >= call.span.begin &&
                    origin.spelling.end <= call.span.end, "ordinary capture lost its caller origin")
                captured += 1usize
            }
        }
        assert(forwarded == 3usize && captured == 3usize, "forwarded output lost identifiers")
    }
}

@test
fn generated_item_integer_constants(): Unit {
    let cases = [
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = $t.BITS } }; }\nr!(u32)", true),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = { let u32 = 0u32; $t.BITS } } }; }\nr!(u32)", false),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: u32 = $t.other } }; }\nr!(u32)", false),
        ("macro r { ($t:ident) => { extend $t implements Width { const LEN: Amount = $t.BITS } }; }\nr!(Amount)", false)
    ]
    for (source, accepts) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 7u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        assert(parsed.diagnostics.error_count == 0usize, "integer constant fixture did not parse")
        let call = child(parsed, root, 1u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, child(parsed, root, 0u32), bytes, parsed, call, mut detail)
        if !accepts {
            let failure(error) = take result else { core.panic.panic("non-primitive or shadowed receiver passed hygiene") }
            let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong receiver diagnostic") }
            continue
        }
        let success(edit) = take result else { core.panic.panic("primitive integer receiver failed hygiene") }
        var output = Expansion(List<u8>(), List<Origin>(), List<u32>())
        (capture output.write_edit(edit)).or_panic()
        var captured = 0usize
        for origin in output.origins.as_slice() {
            if origin.spelling.begin >= call.span.begin && spelling(bytes, origin.spelling) == b"u32" {
                let site = origin.invocation.or_panic()
                assert(origin.spelling.source == 7u32 && site.begin == call.span.begin && site.end == call.span.end,
                    "primitive receiver lost its capture or invocation origin")
                captured += 1usize
            }
        }
        assert(captured == 2usize, "type and constant receiver must both use the capture")
    }
}

@test
fn generated_item_projection_subject(): Unit {
    let bytes = b"macro r { ($t:ident) => { extend $t { static fn projected(): u32 { $t.(Convert<u16>).get() } } }; }\nmacro bad { ($t:ident) => { extend $t { static fn projected(): u32 { let u32 = 0u32; $t.(Convert<u16>).get() } } }; }\nmacro fixed { ($t:ident) => { extend $t { static fn projected(): $t { u32.(Convert<u16>).get() } } }; }\nr!(u32)\nbad!(u32)\nfixed!(u32)"
    let parsed = parse(bytes, 7u32)
    let root_id = parsed.root
    let root = parsed.nodes[root_id.or_panic().index as usize]
    assert(parsed.diagnostics.error_count == 0usize, "projection fixture did not parse")
    let invocation = child(parsed, root, 3u32)
    var detail = alloc.string.new()
    let success(edit) = take capture expand_invocation(bytes, parsed, child(parsed, root, 0u32), bytes, parsed,
        invocation, mut detail) else { core.panic.panic("projection subject conflicted with a fixed type reference") }
    var output = Expansion(List<u8>(), List<Origin>(), List<u32>())
    (capture output.write_edit(edit)).or_panic()
    let expanded = parse(output.bytes.as_slice(), 7u32)
    assert(expanded.diagnostics.error_count == 0usize, "projected call did not reparse")
    var found = false
    for node in expanded.nodes.as_slice() {
        if !node.kind.is(NodeKind.Projection) { continue }
        let subject = child(expanded, node, 0u32)
        for origin in output.origins.as_slice() {
            if origin.start != subject.span.begin as usize { continue }
            let site = origin.invocation.or_panic()
            assert(spelling(bytes, origin.spelling) == b"u32" && origin.spelling.source == 7u32 &&
                origin.spelling.begin >= invocation.span.begin && origin.spelling.end <= invocation.span.end &&
                site.begin == invocation.span.begin && site.end == invocation.span.end,
                "projection subject lost its capture or invocation origin")
            found = true
        }
    }
    assert(found, "projected call lost its captured subject")
    for index in 1u32..3u32 {
        let invalid = child(parsed, root, index + 3u32)
        let failure(error) = take capture expand_invocation(bytes, parsed, child(parsed, root, index), bytes, parsed,
            invalid, mut detail) else { core.panic.panic("projection admitted a same-spelling lexical value") }
        let ExpansionFault.Hygiene = error.fault else { core.panic.panic("wrong lexical conflict diagnostic") }
    }
}

@test
fn generated_item_name_roles(): Unit {
    let cases = [
        ("macro leaf { ($t:ident) => {\nextend $t { fn convert(value: u32): $t { $t.from_be(value) } }\n}; }\nmacro outer { ($t:ident) => { leaf!($t) }; }\nouter!(u32)", true),
        ("macro leaf { ($t:ident) => {\nextend $t { fn convert(): $t { let u32 = 0u32; $t.from_be(u32) } }\n}; }\nmacro outer { ($t:ident) => { leaf!($t) }; }\nouter!(u32)", false)
    ]
    for (source, accepts) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        var locals = Map<List<u8>, NodeId>()
        let leaf = parsed.children[root.children.begin as usize]
        let _ = locals.insert(b"leaf".to_vec(), leaf)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, child(parsed, root, 1u32),
            bytes, parsed, child(parsed, root, 2u32), mut detail, locals)
        if accepts {
            assert(result.is_success(), "non-binding type and receiver uses collided")
        } else {
            match read result {
                failure(error) => {
                    if let ExpansionFault.Hygiene = error.fault { continue }
                },
                success(_) => {}
            }

            assert(false, "value binding conflict was not rejected by the hygiene guard")
        }
    }
}

@test
fn generated_item_recursion(): Unit {
    let cases = [
        ("macro step { (start, $name:ident) => { step!(finish, $name) }; (finish, $name:ident) => { fn $name(): i32 { 42 } }; }\nstep!(start, answer)", true),
        ("macro step { () => { other!() }; }\nmacro other { () => { step!() }; }\nstep!()", false)
    ]
    for (source, terminates) in cases {
        let bytes = source.as_bytes()
        let parsed = parse(bytes, 0u32)
        let root_id = parsed.root
        let root = parsed.nodes[root_id.or_panic().index as usize]
        var locals = Map<List<u8>, NodeId>()
        let step = parsed.children[root.children.begin as usize]
        let _ = locals.insert(b"step".to_vec(), step)
        if !terminates {
            let other = parsed.children[root.children.begin as usize + 1usize]
            let _ = locals.insert(b"other".to_vec(), other)
        }
        let invocation = child(parsed, root, if terminates { 1u32 } else { 2u32 })
        let declaration = child(parsed, root, 0u32)
        var detail = alloc.string.new()
        let result = take capture expand_invocation(bytes, parsed, declaration, bytes, parsed, invocation, mut detail, locals)
        if terminates {
            var edits = List<Edit>()
            edits.push(result.or_panic())
            let expanded = (take capture apply(bytes, take edits)).or_panic()
            let output = expanded.or_panic()
            let generated = parse(output.bytes.as_slice(), 0u32)
            let generated_root = generated.root
            let file = generated.nodes[generated_root.or_panic().index as usize]
            assert(generated.diagnostics.error_count == 0usize && child(generated, file, 1u32).kind.is(NodeKind.Function),
                "changing recursive arguments did not emit a function")
        } else {
            match read result {
                failure(error) => {
                    if let ExpansionFault.Recursion = error.fault {
                        assert(error.span.begin == invocation.span.begin, "recursion diagnostic is not at the root invocation")
                        var expected = alloc.string.new()
                        expected.push_str("macro recursion limit of 256 exceeded while expanding 'step!'; expansion path: step!")
                        for _ in 0usize..127usize { expected.push_str(" -> other! -> step!") }
                        expected.push_str(" -> other!")
                        assert(detail.as_text() == expected.as_text(), "incorrect recursion depth or path")
                        continue
                    }
                },
                success(_) => {}
            }
            assert(false, "nonterminating expansion did not hit the recursion limit")
        }
    }
}
