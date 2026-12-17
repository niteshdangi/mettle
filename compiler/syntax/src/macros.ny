import alloc.hash_map.Map
import alloc.string.String
import alloc.vec.List
import core.text.{ Text, from_utf8 }
import nylon_foundation.{ Span, SOURCE_BYTES }
import super.lexer.tokenize
import super.token.{ Kind, Token }
import super.tree.{ NodeId, NodeKind, SyntaxNode, Parsed }
import super.parser.{ is_identifier, is_type_fragment, parse, fragment_end }

pub copy type ExpansionError { pub span: Span; pub fault: ExpansionFault }
pub copy enum ExpansionFault {
    RuleSubset, Malformed, DuplicateCapture, Unbound, NoMatch, Item, ItemTarget, Hygiene, Depth, Follow, EmptyPlus, MultipleOptional, Recursion, Scope, Expression, Size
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
            ExpansionFault.Follow => "invalid token after macro fragment",
            ExpansionFault.EmptyPlus => "nonempty macro repetition has no elements",
            ExpansionFault.MultipleOptional => "optional macro repetition has more than one element",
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

copy enum Fragment { Ident, Literal, Symbol, Type, Expr, Stmt, Pat, Block, Item, Path, Vis, Meta }
copy enum Quantifier { Star, Plus, Optional }
copy type Repetition { separator: Span?; quantifier: Quantifier }
copy type Slot { index: usize; depth: usize }

enum MatcherNode {
    Fixed(Span),
    Capture(Fragment, usize, Span),
    Group(Span, Span, usize, usize),
    Repeat(usize, usize, Repetition, List<usize>)
}
type Pattern { nodes: List<MatcherNode>; root_begin: usize; root_end: usize; slot_count: usize }

enum Substitution {
    Fixed(Token),
    Trivia(Span),
    Capture(Slot),
    BuiltinCapture(Token),
    Repeat(usize, usize, Repetition, List<usize>)
}
type Template { nodes: List<Substitution>; root_begin: usize; root_end: usize; reference: bool }
type Rule { pattern: Pattern; output: Template }

copy type CaptureValue { span: Span; identifier: bool; multi_token: bool }
type CaptureBinding { depth: usize; value: CaptureValue; fragment: Fragment; item_ids: List<usize> }
copy type Follower { text: Span?; variable: bool }

copy enum PieceOrigin { Template, Argument, Forwarded }
type Piece { bytes: List<u8>; span: Span; origin: PieceOrigin; reference: bool }
pub type Edit { span: Span; tokens: List<Piece>; item: bool; generated: bool }
pub copy type GeneratedText { pub begin: usize; pub end: usize; pub source: Span }

// Generated syntax is already laid out. Keep its whitespace and source mappings.
pub fn generated_edit(site: Span, take bytes: List<u8>, read mappings: List<GeneratedText>): Edit {
    var pieces = List<Piece>()
    var position = 0usize
    var origin = Span(site.source, site.begin, site.begin)
    for mapping in mappings.as_slice() {
        if position < mapping.begin {
            pieces.push(Piece(bytes.as_slice()[position..mapping.begin].to_vec(), origin, PieceOrigin.Template, false))
        }
        let span = Span(mapping.source.source, mapping.source.begin, mapping.source.begin)
        if mapping.begin == mapping.end { origin = span }
        else {
            pieces.push(Piece(bytes.as_slice()[mapping.begin..mapping.end].to_vec(), span, PieceOrigin.Template, false))
        }
        position = mapping.end
    }
    if position < bytes.len() {
        pieces.push(Piece(bytes.as_slice()[position..bytes.len()].to_vec(), origin, PieceOrigin.Template, false))
    }
    Edit(site, take pieces, true, true)
}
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
        if value.span.begin == value.span.end { return (span, PieceOrigin.Argument) }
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

    fn capture_bounds(value: CaptureValue, span: Span): (Span, Span) throws ExpansionError {
        if self.pieces.is_empty() || value.span.begin == value.span.end {
            let (origin_span, _) = try self.capture_origin(value, span)
            return (Span(origin_span.source, origin_span.begin, origin_span.begin),
                Span(origin_span.source, origin_span.end, origin_span.end))
        }
        let first_idx = self.piece_at(value.span.begin as usize)
        let first_off = self.origins[2usize * first_idx].start as u32
        let first_piece = read self.pieces[first_idx]
        let begin_pos = first_piece.span.begin + (value.span.begin - first_off)
        let last_idx = self.piece_at((value.span.end - 1u32) as usize)
        let last_off = self.origins[2usize * last_idx].start as u32
        let last_piece = read self.pieces[last_idx]
        let end_pos = last_piece.span.begin + (value.span.end - last_off)
        (Span(first_piece.span.source, begin_pos, begin_pos),
            Span(last_piece.span.source, end_pos, end_pos))
    }

    fn emit_capture(value: CaptureValue, span: Span, mut out: List<Piece>): Unit throws ExpansionError {
        if value.span.begin == value.span.end { return }
        if self.pieces.is_empty() {
            out.push(Piece(spelling(self.bytes, value.span).to_vec(), value.span, PieceOrigin.Argument, false))
            return
        }
        var cursor = value.span.begin
        while cursor < value.span.end {
            let index = self.piece_at(cursor as usize)
            let offset = self.origins[2usize * index].start as u32
            let piece = read self.pieces[index]
            let piece_end = offset + piece.bytes.len() as u32
            let chunk_end = if value.span.end < piece_end { value.span.end } else { piece_end }
            if chunk_end > cursor {
                let origin = if value.identifier {
                    if let PieceOrigin.Argument = piece.origin { PieceOrigin.Argument } else { PieceOrigin.Forwarded }
                } else { PieceOrigin.Argument }
                let spelled = Span(piece.span.source, piece.span.begin + (cursor - offset), piece.span.begin + (chunk_end - offset))
                out.push(Piece(spelling(self.bytes, Span(value.span.source, cursor, chunk_end)).to_vec(), spelled, origin, false))
            }
            cursor = chunk_end
            if cursor < value.span.end {
                if index + 1usize < self.pieces.len() {
                    let next_start = self.origins[2usize * (index + 1usize)].start as u32
                    if next_start > cursor { cursor = next_start }
                    else { break }
                } else { break }
            }
        }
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

fn is_opener(read bytes: [u8], token: Token): bool {
    if !token.kind.is(Kind.Symbol) { return false }
    let text = spelling(bytes, token.span)
    text == b"(" || text == b"[" || text == b"{"
}

fn is_closer(read bytes: [u8], token: Token): bool {
    if !token.kind.is(Kind.Symbol) { return false }
    let text = spelling(bytes, token.span)
    text == b")" || text == b"]" || text == b"}"
}

fn pair_tokens(read bytes: [u8], read tokens: List<Token>): List<usize>? {
    var close = List<usize>()
    var open = List<usize>()
    var expected = List<u8>()
    for _ in 0usize..tokens.len() { close.push(tokens.len()) }
    for i in 0usize..tokens.len() {
        let token = tokens[i]
        if !token.kind.is(Kind.Symbol) { continue }
        let text = spelling(bytes, token.span)
        if text.len() != 1usize { continue }
        let byte = text[0usize]
        if byte == b'(' || byte == b'[' || byte == b'{' {
            open.push(i)
            expected.push(if byte == b'(' { b')' } else if byte == b'[' { b']' } else { b'}' })
        } else if byte == b')' || byte == b']' || byte == b'}' {
            let present(start) = open.pop() else { return none }
            let want = expected.pop().or_panic()
            if byte != want { return none }
            close[start] = i
        }
    }
    if !open.is_empty() { return none }
    present(take close)
}

fn close_group(read bytes: [u8], read tokens: List<Token>, opening: usize): usize {
    let open = spelling(bytes, tokens[opening].span)
    let close = if open == b"(" { b")" } else if open == b"[" { b"]" } else { b"}" }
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

fn repetition_suffix(read bytes: [u8], read tokens: List<Token>, mut index: usize, end: usize,
    malformed: ExpansionError, unsupported: ExpansionError): (Repetition, usize) throws ExpansionError {
    if index >= end { throw malformed }
    var separator: Span? = none
    if !at(bytes, tokens, index, b"*") && !at(bytes, tokens, index, b"+") && !at(bytes, tokens, index, b"?") {
        if is_opener(bytes, tokens[index]) || is_closer(bytes, tokens[index]) { throw unsupported }
        separator = present(tokens[index].span)
        index += 1usize
        if index >= end { throw malformed }
    }
    let quantifier = if at(bytes, tokens, index, b"*") { Quantifier.Star }
        else if at(bytes, tokens, index, b"+") { Quantifier.Plus }
        else if at(bytes, tokens, index, b"?") {
            if separator.is_present() { throw malformed }
            Quantifier.Optional
        } else { throw malformed }
    index += 1usize
    (Repetition(separator, quantifier), index)
}

fn literal(read bytes: [u8], token: Token): bool {
    token.kind.is(Kind.Integer) || token.kind.is(Kind.Floating) || token.kind.is(Kind.Character) ||
        token.kind.is(Kind.Byte) || token.kind.is(Kind.Text) || token.kind.is(Kind.PrefixedText) ||
        (token.kind.is(Kind.Word) && (spelling(bytes, token.span) == b"true" || spelling(bytes, token.span) == b"false"))
}

fn parse_fragment(read text: [u8]): Fragment? {
    let t = read text
    if t == b"ident" || t == b"identifier" { present(Fragment.Ident) }
    else if t == b"literal" { present(Fragment.Literal) }
    else if t == b"tt" || t == b"token-tree" || t == b"symbol" { present(Fragment.Symbol) }
    else if t == b"ty" || t == b"type" { present(Fragment.Type) }
    else if t == b"expr" || t == b"expression" { present(Fragment.Expr) }
    else if t == b"stmt" || t == b"statement" { present(Fragment.Stmt) }
    else if t == b"pat" || t == b"pattern" { present(Fragment.Pat) }
    else if t == b"block" { present(Fragment.Block) }
    else if t == b"item" { present(Fragment.Item) }
    else if t == b"path" { present(Fragment.Path) }
    else if t == b"vis" || t == b"visibility" { present(Fragment.Vis) }
    else if t == b"meta" { present(Fragment.Meta) }
    else { none }
}

fn reference_shape(read bytes: [u8], read tokens: [Token]): bool {
    if tokens.len() == 3usize && is_identifier(bytes, tokens[0usize]) &&
        tokens[1usize].span.end - tokens[1usize].span.begin == 1u32 && bytes[tokens[1usize].span.begin as usize] == b'(' &&
        tokens[2usize].span.end - tokens[2usize].span.begin == 1u32 && bytes[tokens[2usize].span.begin as usize] == b')' {
        return true
    }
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

fn is_blank(read text: [u8]): bool {
    for ch in text { if ch != b' ' && ch != b'\t' && ch != b'\n' && ch != b'\r' { return false } }
    true
}

// A parameter or generic parameter the template declares must stay distinct from a captured
// identifier spelled the same way, so the template's uses of that name are renamed.
fn separate_binders(mut pieces: List<Piece>) {
    var significant_pieces = List<usize>()
    for index in 0usize..pieces.len() {
        if !is_blank(pieces[index].bytes.as_slice()) { significant_pieces.push(index) }
    }
    var colliding = List<List<u8>>()
    for position in 1usize..significant_pieces.len() {
        let index = significant_pieces[position]
        if let PieceOrigin.Template = pieces[index].origin {} else { continue }
        if position + 1usize >= significant_pieces.len() { continue }
        let before = pieces[significant_pieces[position - 1usize]].bytes.as_slice()
        let after = pieces[significant_pieces[position + 1usize]].bytes.as_slice()
        let binding_statement = (before == b"let" || before == b"var") && (after == b":" || after == b"=")
        let annotated = after == b":" && (before == b"(" || before == b"," || before == b"<" ||
            before == b"take" || before == b"read" || before == b"mut")
        let generic = before == b"<" && (after == b">" || after == b",") && position >= 2usize &&
            pieces[significant_pieces[position - 2usize]].bytes.as_slice() == b"extend"
        if !(binding_statement || annotated || generic) { continue }
        let spelled = pieces[index].bytes.as_slice()
        for other in significant_pieces.as_slice() {
            if let PieceOrigin.Argument = pieces[other].origin, pieces[other].bytes.as_slice() == spelled {
                colliding.push(spelled.to_vec())
                break
            }
        }
    }
    if colliding.is_empty() { return }
    for position in 0usize..significant_pieces.len() {
        let index = significant_pieces[position]
        if let PieceOrigin.Template = pieces[index].origin {} else { continue }
        if position > 0usize && pieces[significant_pieces[position - 1usize]].bytes.as_slice() == b"." { continue }
        var matched = false
        for spelled in colliding.as_slice() {
            if spelled.as_slice() == pieces[index].bytes.as_slice() { matched = true }
        }
        if matched { pieces[index].bytes.extend_from_slice(b"__item") }
    }
}

fn mark_template_calls(mut pieces: List<Piece>) {
    var candidate: usize? = none
    var before: List<u8> = List<u8>()
    for index in 0usize..pieces.len() {
        if is_blank(pieces[index].bytes.as_slice()) { continue }
        let text = pieces[index].bytes.as_slice().to_vec()
        if text.as_slice() == b"(", let present(found) = candidate {
            pieces[found].reference = true
        }
        candidate = none
        let template = if let PieceOrigin.Template = pieces[index].origin { true } else { false }
        if template && before.as_slice() != b"." && before.as_slice() != b"fn" && !text.is_empty() {
            let first = text[0usize]
            if (first >= b'a' && first <= b'z') || first == b'_' { candidate = present(index) }
        }
        before = take text
    }
}

fn parse_matcher(read bytes: [u8], read tokens: List<Token>, start: usize, end: usize,
    mut slots: Map<List<u8>, Slot>, mut slot_depths: List<usize>, depth: usize,
    mut nodes: List<MatcherNode>, mut collected_slots: List<usize>,
    malformed: ExpansionError, unsupported: ExpansionError): (usize, usize) throws ExpansionError {
    var index = start
    var items = List<MatcherNode>()
    while index < end {
        let token = tokens[index]
        let text = spelling(bytes, token.span)
        if text == b"$" {
            if index + 1usize >= end { throw malformed }
            if at(bytes, tokens, index + 1usize, b"(") {
                let close = close_group(bytes, tokens, index + 1usize)
                if close >= end { throw malformed }
                var inner_slots = List<usize>()
                let (c_begin, c_end) = try parse_matcher(bytes, tokens, index + 2usize, close, mut slots,
                    mut slot_depths, depth + 1usize, mut nodes, mut inner_slots, malformed, unsupported)
                let (repetition, next_i) = try repetition_suffix(bytes, tokens, close + 1usize, end, malformed, unsupported)
                for slot_idx in inner_slots.as_slice() { collected_slots.push(slot_idx) }
                items.push(MatcherNode.Repeat(c_begin, c_end, repetition, take inner_slots))
                index = next_i
            } else {
                if index + 3usize >= end || !at(bytes, tokens, index + 2usize, b":") { throw malformed }
                let present(name) = tokens[index + 1usize].identifier(bytes) else { throw malformed }
                let fragment_text = spelling(bytes, tokens[index + 3usize].span)
                let present(kind) = parse_fragment(fragment_text) else { throw unsupported }
                let slot_index = slot_depths.len()
                if slots.insert(take name, Slot(slot_index, depth)).is_present() {
                    throw ExpansionError(token.span, ExpansionFault.DuplicateCapture)
                }
                let slot_depth = depth
                slot_depths.push(take slot_depth)
                let collected = slot_index
                collected_slots.push(take collected)
                items.push(MatcherNode.Capture(kind, slot_index, Span(token.span.source, token.span.begin, tokens[index + 3usize].span.end)))
                index += 4usize
            }
        } else if is_opener(bytes, token) {
            let close = close_group(bytes, tokens, index)
            if close >= end { throw malformed }
            let child_depth = depth
            let (c_begin, c_end) = try parse_matcher(bytes, tokens, index + 1usize, close, mut slots,
                mut slot_depths, child_depth, mut nodes, mut collected_slots, malformed, unsupported)
            items.push(MatcherNode.Group(token.span, tokens[close].span, c_begin, c_end))
            index = close + 1usize
        } else if is_closer(bytes, token) {
            throw malformed
        } else {
            items.push(MatcherNode.Fixed(token.span))
            index += 1usize
        }
    }
    let begin = nodes.len()
    nodes.append(mut items)
    (begin, nodes.len())
}

fn matcher(read bytes: [u8], read tokens: List<Token>, index: usize, end: usize,
    mut slots: Map<List<u8>, Slot>, repeated: bool, first_slot: usize, error: ExpansionError): List<MatcherNode> throws ExpansionError {
    var slot_depths = List<usize>()
    for _ in 0usize..first_slot { slot_depths.push(0usize) }
    var nodes = List<MatcherNode>()
    var collected = List<usize>()
    let _ = try parse_matcher(bytes, tokens, index, end, mut slots, mut slot_depths,
        if repeated { 1usize } else { 0usize }, mut nodes, mut collected, error, error)
    nodes
}

fn append_followers(mut target: List<Follower>, read extra: List<Follower>): Unit {
    for item in extra.as_slice() { target.push(item) }
}

fn starts(read nodes: List<MatcherNode>, index: usize, end: usize, read outer: List<Follower>): List<Follower> {
    var result = List<Follower>()
    if index >= end {
        append_followers(mut result, outer)
        return result
    }
    match read nodes[index] {
        MatcherNode.Fixed(span) => { result.push(Follower(present(span), false)) },
        MatcherNode.Group(open_span, _, _, _) => { result.push(Follower(present(open_span), false)) },
        MatcherNode.Capture(fragment, _, _) => {
            if let Fragment.Vis = fragment {
                result.push(Follower(none, true))
                let skipped = starts(nodes, index + 1usize, end, outer)
                append_followers(mut result, skipped)
            } else {
                result.push(Follower(none, true))
            }
        },
        MatcherNode.Repeat(r_begin, r_end, rep, _) => {
            let empty_outer = List<Follower>()
            let inner = starts(nodes, r_begin, r_end, empty_outer)
            append_followers(mut result, inner)
            if let Quantifier.Plus = rep.quantifier {} else {
                let skipped = starts(nodes, index + 1usize, end, outer)
                append_followers(mut result, skipped)
            }
        }
    }
    result
}

fn allowed_after(read bytes: [u8], fragment: Fragment, follower: Follower): bool {
    match fragment {
        Fragment.Ident | Fragment.Literal | Fragment.Symbol | Fragment.Block | Fragment.Item | Fragment.Vis | Fragment.Meta => {
            return true
        },
        _ => {}
    }
    if follower.variable { return false }
    let present(span) = follower.text else { return true }
    let text = spelling(bytes, span)
    if text == b")" || text == b"]" || text == b"}" || text == b"=>" { return true }
    match fragment {
        Fragment.Expr | Fragment.Stmt => text == b"," || text == b";",
        Fragment.Pat => text == b"," || text == b"=" || text == b"if" || text == b"in",
        Fragment.Type | Fragment.Path => text == b"," || text == b"=" || text == b";" || text == b":" ||
            text == b">" || text == b">>" || text == b"{" || text == b"[" || text == b"where",
        _ => true
    }
}

fn check_follow(read bytes: [u8], read nodes: List<MatcherNode>, begin: usize, end: usize,
    read outer: List<Follower>, mut detail: String): Unit throws ExpansionError {
    for i in begin..end {
        let next = starts(nodes, i + 1usize, end, outer)
        match read nodes[i] {
            MatcherNode.Capture(fragment, _, span) => {
                for follower in next.as_slice() {
                    if !allowed_after(bytes, fragment, follower) {
                        detail.push_str("fragment '")
                        detail.push_str(from_utf8(spelling(bytes, span)).or_panic())
                        detail.push_str("' cannot be followed by ")
                        if let present(after) = follower.text {
                            detail.push_str("'")
                            detail.push_str(from_utf8(spelling(bytes, after)).or_panic())
                            detail.push_str("'")
                        } else { detail.push_str("another metavariable") }
                        throw ExpansionError(span, ExpansionFault.Follow)
                    }
                }
            },
            MatcherNode.Group(_, close_span, g_begin, g_end) => {
                var group_outer = List<Follower>()
                group_outer.push(Follower(present(close_span), false))
                try check_follow(bytes, nodes, g_begin, g_end, group_outer, mut detail)
            },
            MatcherNode.Repeat(r_begin, r_end, rep, _) => {
                var inner = List<Follower>()
                append_followers(mut inner, next)
                if let Quantifier.Optional = rep.quantifier {} else {
                    if let present(sep) = rep.separator {
                        inner.push(Follower(present(sep), false))
                    } else {
                        let empty_outer = List<Follower>()
                        let again = starts(nodes, r_begin, r_end, empty_outer)
                        append_followers(mut inner, again)
                    }
                }
                try check_follow(bytes, nodes, r_begin, r_end, inner, mut detail)
            },
            MatcherNode.Fixed(_) => {}
        }
    }
}

fn has_newline(read bytes: [u8], begin: u32, end: u32): bool {
    var i = begin as usize
    let limit = end as usize
    while i < limit {
        if bytes[i] == b'\n' { return true }
        i += 1usize
    }
    false
}

fn append_depth(mut detail: String, value: usize) {
    if value >= 10usize { append_depth(mut detail, value / 10usize) }
    let digit = value % 10usize
    detail.push_str(from_utf8(read b"0123456789"[digit..digit + 1usize]).or_panic())
}

fn parse_template(read bytes: [u8], read tokens: List<Token>, begin: usize, end: usize,
    read slots: Map<List<u8>, Slot>, read slot_depths: List<usize>, depth: usize, item: bool,
    mut nodes: List<Substitution>, mut used_slots: List<usize>, mut detail: String,
    malformed: ExpansionError, unsupported: ExpansionError): (usize, usize) throws ExpansionError {
    var items = List<Substitution>()
    var i = begin
    var previous = tokens[begin - 1usize].span.end
    while i < end {
        let token = tokens[i]
        if previous < token.span.begin && (item || has_newline(bytes, previous, token.span.begin)) {
            items.push(Substitution.Trivia(Span(token.span.source, previous, token.span.begin)))
        }
        i += 1usize
        if spelling(bytes, token.span) == b"$" {
            if i >= end { throw malformed }
            if at(bytes, tokens, i, b"(") {
                let close = close_group(bytes, tokens, i)
                if close >= end { throw malformed }
                var child_used = List<usize>()
                let (c_begin, c_end) = try parse_template(bytes, tokens, i + 1usize, close, slots,
                    slot_depths, depth + 1usize, item, mut nodes, mut child_used, mut detail, malformed, unsupported)
                var drives = false
                for slot_idx in child_used.as_slice() {
                    if slot_depths[slot_idx] >= depth + 1usize { drives = true; break }
                }
                if !drives { throw ExpansionError(token.span, ExpansionFault.Depth) }
                let (repetition, next_i) = try repetition_suffix(bytes, tokens, close + 1usize, end, malformed, unsupported)
                for slot_idx in child_used.as_slice() { used_slots.push(slot_idx) }
                items.push(Substitution.Repeat(c_begin, c_end, repetition, take child_used))
                i = next_i
            } else if at(bytes, tokens, i, b"capture") && i + 3usize < end &&
                at(bytes, tokens, i + 1usize, b"(") && is_identifier(bytes, tokens[i + 2usize]) &&
                at(bytes, tokens, i + 3usize, b")") {
                items.push(Substitution.BuiltinCapture(tokens[i + 2usize]))
                i += 4usize
            } else {
                let present(name) = tokens[i].identifier(bytes) else { throw malformed }
                let present(slot) = slots.get(name) else {
                    detail.push_str("unbound metavariable '$")
                    detail.push_str(from_utf8(spelling(bytes, tokens[i].span)).or_panic())
                    detail.push_str("'")
                    throw ExpansionError(token.span, ExpansionFault.Unbound)
                }
                if slot.depth > depth {
                    detail.push_str("metavariable '$")
                    detail.push_str(from_utf8(spelling(bytes, tokens[i].span)).or_panic())
                    detail.push_str("' is bound ")
                    append_depth(mut detail, slot.depth)
                    detail.push_str(" repetition level(s) deep but used at depth ")
                    append_depth(mut detail, depth)
                    throw ExpansionError(token.span, ExpansionFault.Depth)
                }
                used_slots.push(slot.index)
                items.push(Substitution.Capture(*slot))
                i += 1usize
            }
        } else {
            items.push(Substitution.Fixed(token))
        }
        previous = tokens[i - 1usize].span.end
    }
    if previous < tokens[end].span.begin && (item || has_newline(bytes, previous, tokens[end].span.begin)) {
        items.push(Substitution.Trivia(Span(tokens[end].span.source, previous, tokens[end].span.begin)))
    }
    let out_begin = nodes.len()
    nodes.append(mut items)
    (out_begin, nodes.len())
}

fn rules(read bytes: [u8], read tokens: List<Token>, span: Span, item: bool, mut detail: String): List<Rule> throws ExpansionError {
    let unsupported = ExpansionError(span, ExpansionFault.RuleSubset)
    let malformed = ExpansionError(span, ExpansionFault.Malformed)
    var result = List<Rule>()
    var i = 0usize
    while i < tokens.len() {
        if !is_opener(bytes, tokens[i]) { throw malformed }
        let end = close_group(bytes, tokens, i)
        if end >= tokens.len() { throw malformed }
        i += 1usize
        var slots = Map<List<u8>, Slot>()
        var slot_depths = List<usize>()
        var matcher_nodes = List<MatcherNode>()
        var root_slots = List<usize>()
        let (m_begin, m_end) = try parse_matcher(bytes, tokens, i, end, mut slots, mut slot_depths,
            0usize, mut matcher_nodes, mut root_slots, malformed, unsupported)
        var outer = List<Follower>()
        outer.push(Follower(none, false))
        try check_follow(bytes, matcher_nodes, m_begin, m_end, outer, mut detail)
        i = end + 1usize
        if !at(bytes, tokens, i, b"=>") || i + 1usize >= tokens.len() || !is_opener(bytes, tokens[i + 1usize]) { throw malformed }
        let close = close_group(bytes, tokens, i + 1usize)
        if close >= tokens.len() { throw malformed }
        var template_nodes = List<Substitution>()
        var template_used = List<usize>()
        let reference = !item && reference_shape(bytes, read tokens.as_slice()[i + 2usize..close])
        let (t_begin, t_end) = try parse_template(bytes, tokens, i + 2usize, close, slots, slot_depths,
            0usize, item || reference, mut template_nodes, mut template_used, mut detail, malformed, unsupported)
        result.push(Rule(Pattern(take matcher_nodes, m_begin, m_end, slot_depths.len()),
            Template(take template_nodes, t_begin, t_end, reference)))
        i = close + 1usize
        while at(bytes, tokens, i, b";") { i += 1usize }
    }
    result
}

fn cardinality(quantifier: Quantifier, count: usize): bool {
    match quantifier {
        Quantifier.Star => true,
        Quantifier.Plus => count != 0usize,
        Quantifier.Optional => count <= 1usize
    }
}

type Recognizer<region r> {
    definition: read [u8] from r
    bytes: read [u8] from r
    arguments: read List<Token> from r
    close: List<usize>
    text: List<u8>
    offsets: List<usize>
    lexed_tokens: List<Token>
    lex_ok: bool
    source: u32
}

extend<region r> Recognizer<region r> {
    fn span_has_ident(pos: usize, stop: usize): bool {
        for k in pos..stop {
            if is_identifier(self.bytes, self.arguments[k]) { return true }
        }
        false
    }

    fn token_at_offset(pos: usize, end: usize, offset: usize): usize? {
        for k in pos..=end {
            if self.offsets[k] == offset { return present(k) }
        }
        none
    }

    fn match_fragment(fragment: Fragment, pos: usize, end: usize): (CaptureValue, usize)? {
        if let Fragment.Vis = fragment {
            if pos < end && spelling(self.bytes, self.arguments[pos].span) == b"internal" {
                return present((CaptureValue(self.arguments[pos].span, false, false), pos + 1usize))
            }
            if pos < end && spelling(self.bytes, self.arguments[pos].span) == b"pub" {
                var stop = pos + 1usize
                if pos + 2usize < end && spelling(self.bytes, self.arguments[pos + 1usize].span) == b"parent" &&
                    (self.arguments[pos + 2usize].kind.is(Kind.Word) || self.arguments[pos + 2usize].kind.is(Kind.QuotedWord)) {
                    stop = pos + 2usize
                }
                let span = Span(self.arguments[pos].span.source, self.arguments[pos].span.begin, self.arguments[stop - 1usize].span.end)
                return present((CaptureValue(span, false, stop - pos > 1usize), stop))
            }
            let empty_span = if pos < self.arguments.len() {
                Span(self.arguments[pos].span.source, self.arguments[pos].span.begin, self.arguments[pos].span.begin)
            } else if pos > 0usize {
                Span(self.arguments[pos - 1usize].span.source, self.arguments[pos - 1usize].span.end, self.arguments[pos - 1usize].span.end)
            } else {
                Span(self.source, 0u32, 0u32)
            }
            return present((CaptureValue(empty_span, false, false), pos))
        }
        if pos >= end { return none }
        let token = self.arguments[pos]
        match fragment {
            Fragment.Ident => {
                if !is_identifier(self.bytes, token) { return none }
                present((CaptureValue(token.span, true, false), pos + 1usize))
            },
            Fragment.Literal => {
                var span = token.span
                var next = pos + 1usize
                if spelling(self.bytes, token.span) == b"-" && next < end &&
                    (self.arguments[next].kind.is(Kind.Integer) || self.arguments[next].kind.is(Kind.Floating)) {
                    span.end = self.arguments[next].span.end
                    next += 1usize
                } else if !literal(self.bytes, token) { return none }
                present((CaptureValue(span, false, next - pos > 1usize), next))
            },
            Fragment.Symbol => {
                if is_closer(self.bytes, token) { return none }
                if is_opener(self.bytes, token) {
                    let closing = self.close[pos]
                    if closing >= end { return none }
                    let stop = closing + 1usize
                    let span = Span(token.span.source, token.span.begin, self.arguments[closing].span.end)
                    return present((CaptureValue(span, self.span_has_ident(pos, stop), stop - pos > 1usize), stop))
                }
                if token.kind.is(Kind.FormatOpen) {
                    var depth = 0usize
                    var j = pos
                    while j < end {
                        if self.arguments[j].kind.is(Kind.FormatOpen) { depth += 1usize }
                        else if self.arguments[j].kind.is(Kind.FormatClose) {
                            depth -= 1usize
                            if depth == 0usize {
                                let stop = j + 1usize
                                let span = Span(token.span.source, token.span.begin, self.arguments[j].span.end)
                                return present((CaptureValue(span, self.span_has_ident(pos, stop), stop - pos > 1usize), stop))
                            }
                        }
                        j += 1usize
                    }
                    return none
                }
                present((CaptureValue(token.span, is_identifier(self.bytes, token), false), pos + 1usize))
            },
            Fragment.Meta => {
                var j = pos
                if j < end && spelling(self.bytes, self.arguments[j].span) == b"@" { j += 1usize }
                if j >= end || !(self.arguments[j].kind.is(Kind.Word) || self.arguments[j].kind.is(Kind.QuotedWord)) {
                    return none
                }
                j += 1usize
                while j + 1usize < end && spelling(self.bytes, self.arguments[j].span) == b"." &&
                    (self.arguments[j + 1usize].kind.is(Kind.Word) || self.arguments[j + 1usize].kind.is(Kind.QuotedWord)) {
                    j += 2usize
                }
                if j < end && spelling(self.bytes, self.arguments[j].span) == b"(" {
                    let closing = self.close[j]
                    if closing >= end { return none }
                    j = closing + 1usize
                } else if j + 1usize < end && spelling(self.bytes, self.arguments[j].span) == b"=" {
                    j += 1usize
                    if j + 1usize < end && spelling(self.bytes, self.arguments[j].span) == b"-" &&
                        (self.arguments[j + 1usize].kind.is(Kind.Integer) || self.arguments[j + 1usize].kind.is(Kind.Floating)) {
                        j += 2usize
                    } else if j < end && literal(self.bytes, self.arguments[j]) {
                        j += 1usize
                    } else { return none }
                }
                let span = Span(token.span.source, token.span.begin, self.arguments[j - 1usize].span.end)
                present((CaptureValue(span, self.span_has_ident(pos, j), j - pos > 1usize), j))
            },
            Fragment.Vis => none,
            Fragment.Expr | Fragment.Stmt | Fragment.Pat | Fragment.Type | Fragment.Path | Fragment.Block | Fragment.Item => {
                if !self.lex_ok { return none }
                let kind_code = match fragment {
                    Fragment.Expr => 0u32,
                    Fragment.Stmt => 1u32,
                    Fragment.Pat => 2u32,
                    Fragment.Type => 3u32,
                    Fragment.Path => 4u32,
                    Fragment.Block => 5u32,
                    Fragment.Item => 6u32,
                    _ => { return none }
                }
                let present(parsed_end) = fragment_end(self.lexed_tokens.as_slice(), self.text.as_slice(), self.source, kind_code, self.offsets[pos]) else {
                    return none
                }
                let present(stop) = self.token_at_offset(pos, end, parsed_end) else { return none }
                if stop <= pos || stop > end { return none }
                let span = Span(token.span.source, token.span.begin, self.arguments[stop - 1usize].span.end)
                present((CaptureValue(span, self.span_has_ident(pos, stop), stop - pos > 1usize), stop))
            }
        }
    }

    fn match_nodes(read nodes: List<MatcherNode>, begin: usize, end: usize, arg_end: usize,
        mut pos: usize, mut bindings: List<usize>, mut pool: List<CaptureBinding>): bool {
        for idx in begin..end {
            match read nodes[idx] {
                MatcherNode.Fixed(span) => {
                    if pos >= arg_end || spelling(self.definition, span) != spelling(self.bytes, self.arguments[pos].span) {
                        return false
                    }
                    pos += 1usize
                },
                MatcherNode.Group(open_span, _, c_begin, c_end) => {
                    if pos >= arg_end || spelling(self.definition, open_span) != spelling(self.bytes, self.arguments[pos].span) {
                        return false
                    }
                    let closing = self.close[pos]
                    if closing >= arg_end { return false }
                    var inner_pos = pos + 1usize
                    if !self.match_nodes(nodes, c_begin, c_end, closing, mut inner_pos, mut bindings, mut pool) ||
                        inner_pos != closing {
                        return false
                    }
                    pos = closing + 1usize
                },
                MatcherNode.Capture(fragment, slot_idx, _) => {
                    let present((value, next_pos)) = self.match_fragment(fragment, pos, arg_end) else { return false }
                    let id = pool.len()
                    pool.push(CaptureBinding(0usize, value, fragment, List<usize>()))
                    bindings[slot_idx] = id
                    pos = next_pos
                },
                MatcherNode.Repeat(c_begin, c_end, rep, child_slots) => {
                    var iter_lists = List<List<usize>>()
                    for _ in 0usize..child_slots.len() { iter_lists.push(List<usize>()) }
                    var iter_count = 0usize
                    loop {
                        if let Quantifier.Optional = rep.quantifier {
                            if iter_count == 1usize { break }
                        }
                        let saved = pos
                        if iter_count != 0usize {
                            if let present(sep) = rep.separator {
                                if pos >= arg_end || spelling(self.definition, sep) != spelling(self.bytes, self.arguments[pos].span) {
                                    break
                                }
                                pos += 1usize
                            }
                        }
                        if pos >= arg_end {
                            pos = saved
                            break
                        }
                        var inner_bindings = List<usize>()
                        for b in bindings.as_slice() { inner_bindings.push(b) }
                        let started = pos
                        var inner_pos = pos
                        if !self.match_nodes(nodes, c_begin, c_end, arg_end, mut inner_pos, mut inner_bindings, mut pool) ||
                            inner_pos == started {
                            pos = saved
                            break
                        }
                        pos = inner_pos
                        for k in 0usize..child_slots.len() {
                            let bound = inner_bindings[child_slots[k]]
                            iter_lists[k].push(take bound)
                        }
                        iter_count += 1usize
                    }
                    if !cardinality(rep.quantifier, iter_count) { return false }
                    let empty_val = CaptureValue(Span(0u32, 0u32, 0u32), false, false)
                    for k in 0usize..child_slots.len() {
                        let slot_idx = child_slots[k]
                        var items = List<usize>()
                        for item_id in iter_lists[k].as_slice() { items.push(item_id) }
                        let sub_depth = if items.is_empty() { 1usize } else { pool[items[0usize]].depth + 1usize }
                        let id = pool.len()
                        pool.push(CaptureBinding(sub_depth, empty_val, Fragment.Ident, take items))
                        bindings[slot_idx] = id
                    }
                }
            }
        }
        true
    }

    fn match_rule(read pattern: Pattern, mut pool: List<CaptureBinding>): List<usize>? {
        pool.clear()
        let empty_id = pool.len()
        pool.push(CaptureBinding(0usize, CaptureValue(Span(0u32, 0u32, 0u32), false, false), Fragment.Ident, List<usize>()))
        var bindings = List<usize>()
        for _ in 0usize..pattern.slot_count {
            let id = empty_id
            bindings.push(take id)
        }
        var pos = 0usize
        if !self.match_nodes(pattern.nodes, pattern.root_begin, pattern.root_end, self.arguments.len(),
            mut pos, mut bindings, mut pool) {
            return none
        }
        if pos != self.arguments.len() { return none }
        present(take bindings)
    }
}

type Materializer<region r> {
    definition: read [u8] from r
    arguments: Arguments<region r>
    pieces: List<Piece>
}

extend<region r> Materializer<region r> {
    mut fn emit(read nodes: List<Substitution>, begin: usize, end: usize,
        mut env: List<usize>, read pool: List<CaptureBinding>, span: Span): Unit throws ExpansionError {
        for idx in begin..end {
            match read nodes[idx] {
                Substitution.Fixed(token) => {
                    self.pieces.push(Piece(spelling(self.definition, token.span).to_vec(), token.span, PieceOrigin.Template, false))
                },
                Substitution.Trivia(trivia) => {
                    self.pieces.push(Piece(spelling(self.definition, trivia).to_vec(), trivia, PieceOrigin.Template, false))
                },
                Substitution.BuiltinCapture(token) => {
                    self.pieces.push(Piece(spelling(self.definition, token.span).to_vec(), span, PieceOrigin.Argument, false))
                },
                Substitution.Capture(slot) => {
                    let binding = read pool[env[slot.index]]
                    if binding.depth != 0usize {
                        throw ExpansionError(span, ExpansionFault.Depth)
                    }
                    let value = binding.value
                    let is_expr = if let Fragment.Expr = binding.fragment { true } else { false }
                    let grouped = is_expr && value.multi_token
                    if grouped {
                        let (open_span, close_span) = try self.arguments.capture_bounds(value, span)
                        self.pieces.push(Piece(b"(".to_vec(), open_span, PieceOrigin.Template, false))
                        try self.arguments.emit_capture(value, span, mut self.pieces)
                        self.pieces.push(Piece(b")".to_vec(), close_span, PieceOrigin.Template, false))
                    } else {
                        try self.arguments.emit_capture(value, span, mut self.pieces)
                    }
                },
                Substitution.Repeat(c_begin, c_end, rep, used_slots) => {
                    var count: usize? = none
                    var repeating = List<usize>()
                    for slot_idx in used_slots.as_slice() {
                        let binding = read pool[env[slot_idx]]
                        if binding.depth == 0usize { continue }
                        var seen = false
                        for existing in repeating.as_slice() {
                            if existing == slot_idx { seen = true; break }
                        }
                        if seen { continue }
                        let len = binding.item_ids.len()
                        if let present(expected) = count {
                            if expected != len { throw ExpansionError(span, ExpansionFault.Depth) }
                        } else {
                            count = present(len)
                        }
                        repeating.push(slot_idx)
                    }
                    let present(repeat_count) = count else {
                        throw ExpansionError(span, ExpansionFault.Depth)
                    }
                    if !cardinality(rep.quantifier, repeat_count) {
                        if let Quantifier.Plus = rep.quantifier { throw ExpansionError(span, ExpansionFault.EmptyPlus) }
                        throw ExpansionError(span, ExpansionFault.MultipleOptional)
                    }
                    var saved = List<usize>()
                    for slot_idx in repeating.as_slice() {
                        let id = env[slot_idx]
                        saved.push(take id)
                    }
                    for row in 0usize..repeat_count {
                        if row != 0usize, let present(separator) = rep.separator {
                            self.pieces.push(Piece(spelling(self.definition, separator).to_vec(), separator, PieceOrigin.Template, false))
                        }
                        for k in 0usize..repeating.len() {
                            let slot_idx = repeating[k]
                            let saved_index = saved[k]
                            let item = pool[saved_index].item_ids[row]
                            env[slot_idx] = item
                        }
                        try self.emit(nodes, c_begin, c_end, mut env, pool, span)
                    }
                    for k in 0usize..repeating.len() {
                        let slot_idx = repeating[k]
                        let restored = saved[k]
                        env[slot_idx] = restored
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
        let edit = try materialize(self.bytes, self.syntax, declaration, arguments, parsed, invocation, site, mut detail)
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
        separate_binders(mut edit.tokens)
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
        Edit(edit.span, take output, true, false)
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
        if item.kind.is(NodeKind.Constant) { continue }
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
            if parsed.nodes[parsed.children[index as usize].index as usize].kind.is(NodeKind.Name) { break }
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

// Validate active definitions even if no invocation selects a rule.
pub fn validate_definition(read bytes: [u8], read parsed: Parsed, declaration: SyntaxNode,
    mut detail: String): Unit throws ExpansionError {
    let template = child(parsed, declaration, declaration.children.end - declaration.children.begin - 1u32)
    let _ = try rules(bytes, significant(parsed, template), declaration.span, false, mut detail)
}

fn materialize(read definition: [u8], read definition_syntax: Parsed, declaration: SyntaxNode,
    read input: Arguments, read parsed: Parsed, invocation: SyntaxNode, site: Span, mut detail: String): Edit throws ExpansionError {
    let item = invocation.operation.is_none()
    let template = child(definition_syntax, declaration, declaration.children.end - declaration.children.begin - 1u32)
    let ruleset = try rules(definition, significant(definition_syntax, template), declaration.span, item, mut detail)
    let arguments = significant(parsed, child(parsed, invocation, invocation.children.end - invocation.children.begin - 1u32))
    let present(close) = pair_tokens(input.bytes, arguments) else {
        throw ExpansionError(site, ExpansionFault.NoMatch)
    }
    var rec_text = List<u8>()
    var rec_offsets = List<usize>()
    var rec_prev: Token? = none
    for token in arguments.as_slice() {
        if let present(p) = rec_prev {
            if p.span.source != token.span.source || p.span.end != token.span.begin {
                rec_text.push(b' ')
            }
        }
        rec_offsets.push(rec_text.len())
        rec_text.extend_from_slice(spelling(input.bytes, token.span))
        rec_prev = present(token)
    }
    rec_offsets.push(rec_text.len())
    let rec_lexed = tokenize(rec_text.as_slice(), site.source)
    let rec_lex_ok = rec_lexed.diagnostics.error_count == 0usize
    let recognizer = Recognizer(read definition, read input.bytes, read arguments, take close, take rec_text, take rec_offsets, take rec_lexed.tokens, rec_lex_ok, site.source)
    var pool = List<CaptureBinding>()
    for rule in ruleset.as_slice() {
        var present(env) = recognizer.match_rule(rule.pattern, mut pool) else { continue }
        if rule.output.reference && declaration.span.source != invocation.span.source {
            throw ExpansionError(site, ExpansionFault.RuleSubset)
        }
        var output = Materializer(read definition, Arguments(input.bytes, input.origins, input.pieces), List<Piece>())
        try output.emit(rule.output.nodes, rule.output.root_begin, rule.output.root_end, mut env, pool, site)
        if rule.output.reference {
            let nodes = rule.output.nodes.as_slice()
            let index = if let Substitution.Trivia(_) = nodes[rule.output.root_begin] { 1usize } else { 0usize }
            output.pieces[index].reference = true
            let last = output.pieces.len() - 1usize
            let field = if let Substitution.Trivia(_) = nodes[rule.output.root_end - 1usize] { last - 1usize } else { last }
            output.pieces[field].reference = true
        }
        if !item && !rule.output.reference && declaration.span.source != invocation.span.source {
            // A function the template calls by its bare name resolves where the macro is defined.
            mark_template_calls(mut output.pieces)
        }
        if !item {
            var local_names = List<List<u8>>()
            var pi = 0usize
            while pi < output.pieces.len() {
                let p = read output.pieces[pi]
                if let PieceOrigin.Template = p.origin,
                    p.bytes.as_slice() == b"let" || p.bytes.as_slice() == b"var" {
                    var ni = pi + 1usize
                    while ni < output.pieces.len() {
                        let np = read output.pieces[ni]
                        let b = np.bytes.as_slice()
                        var only_ws = true
                        for ch in b { if ch != b' ' && ch != b'\t' && ch != b'\n' && ch != b'\r' { only_ws = false; break } }
                        if only_ws { ni += 1usize; continue }
                        if let PieceOrigin.Template = np.origin, b != b"mut" && b != b"_" && !b.is_empty() &&
                            ((b[0usize] >= b'a' && b[0usize] <= b'z') || (b[0usize] >= b'A' && b[0usize] <= b'Z') || b[0usize] == b'_') {
                            var dup = false
                            for ex in local_names.as_slice() { if ex.as_slice() == b { dup = true; break } }
                            if !dup { local_names.push(b.to_vec()) }
                        }
                        break
                    }
                }
                pi += 1usize
            }
            if !local_names.is_empty() {
                var suffix = List<u8>()
                suffix.extend_from_slice(b"__m_")
                var n = site.begin
                var digits = List<u8>()
                if n == 0u32 { digits.push(b'0') }
                while n > 0u32 { digits.push(b'0' + (n % 10u32) as u8); n /= 10u32 }
                digits.reverse()
                suffix.extend_from_slice(digits.as_slice())
                var prev_dot = false
                for ri in 0usize..output.pieces.len() {
                    var only_ws = true
                    var is_match = false
                    var is_dot = false
                    if true {
                        let b = output.pieces[ri].bytes.as_slice()
                        for ch in b { if ch != b' ' && ch != b'\t' && ch != b'\n' && ch != b'\r' { only_ws = false; break } }
                        if !only_ws {
                            is_dot = b == b"."
                            if let PieceOrigin.Template = output.pieces[ri].origin, !prev_dot {
                                for ln in local_names.as_slice() {
                                    if ln.as_slice() == b {
                                        is_match = true
                                        break
                                    }
                                }
                            }
                        }
                    }
                    if only_ws { continue }
                    if is_match {
                        output.pieces[ri].bytes.extend_from_slice(suffix.as_slice())
                    }
                    prev_dot = is_dot
                }
            }
        }
        return Edit(site, take output.pieces, item, false)
    }
    let identifier = child(definition_syntax, declaration, declaration.children.end - declaration.children.begin - 2u32)
    detail.push_str("no rule of macro '")
    detail.push_str(from_utf8(spelling(definition, identifier.span)).or_panic())
    detail.push_str("' matches the invocation")
    throw ExpansionError(site, ExpansionFault.NoMatch)
}

pub fn expand_invocation(read definition: [u8], read definition_syntax: Parsed, declaration: SyntaxNode,
    read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode,
    mut detail: String, read locals: Map<List<u8>, NodeId> = Map<List<u8>, NodeId>()): Edit throws ExpansionError {
    let origins = List<Origin>()
    let pieces = List<Piece>()
    let input = Arguments(read bytes, origins.as_slice(), pieces.as_slice())
    if invocation.operation.is_present() {
        return try materialize(definition, definition_syntax, declaration, input, parsed, invocation, invocation.span, mut detail)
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
        let wrap_parens = if edit.item || edit.generated { false } else {
            var is_stmt = false
            var first_idx = 0usize
            while first_idx < edit.tokens.len() {
                let b = edit.tokens[first_idx].bytes.as_slice()
                var only_ws = true
                for ch in b { if ch != b' ' && ch != b'\t' && ch != b'\n' && ch != b'\r' { only_ws = false; break } }
                if !only_ws { break }
                first_idx += 1usize
            }
            if first_idx < edit.tokens.len() {
                let first = edit.tokens[first_idx].bytes.as_slice()
                if first == b"let" || first == b"var" || first == b"const" || first == b"return" ||
                    first == b"break" || first == b"continue" || first == b"while" || first == b"for" ||
                    first == b"loop" {
                    is_stmt = true
                } else {
                    var depth = 0usize
                    for token in edit.tokens.as_slice() {
                        let b = token.bytes.as_slice()
                        if b == b"(" || b == b"[" || b == b"{" { depth += 1usize }
                        else if (b == b")" || b == b"]" || b == b"}") && depth > 0usize { depth -= 1usize }
                        else if depth == 0usize && (b == b";" || b == b"=") { is_stmt = true; break }
                    }
                }
            }
            !is_stmt
        }
        if wrap_parens { try self.group(b'(', edit.span) }
        for token in edit.tokens.as_slice() {
            if edit.generated {
                try self.append(token.bytes.as_slice(), token.span, none, false)
            } else {
                try self.append(token.bytes.as_slice(), token.span, present(edit.span), token.reference)
                try self.group(b' ', edit.span)
            }
        }
        if !edit.generated {
            if edit.item { try self.group(b'\n', edit.span) }
            else if wrap_parens { try self.group(b')', edit.span) }
        }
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
