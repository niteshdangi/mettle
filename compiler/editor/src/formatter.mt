import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.Diagnostics
import mettle_syntax.{ Kind, Token, NodeKind, Parsed, parse }

pub enum FormatError {
    InvalidSource(Diagnostics), ChangedTokens, ChangedSyntax, NotIdempotent
}

copy type Hint { opaque_end: u32; angle: bool; match_body: bool; discard: bool; macro_body: bool }
copy type Open { indent: usize; line: usize; brace: bool; match_body: bool; macro_body: bool }

fn spelling<region r>(read bytes: [u8] from r, token: Token): read [u8] from r {
    read bytes[token.span.begin as usize..token.span.end as usize]
}

fn same_bytes(read left: [u8], read right: [u8]): bool { left == right }

fn symbol(read bytes: [u8], token: Token, read text: Text): bool {
    token.kind.is(Kind.Symbol) && same_bytes(spelling(bytes, token), text.as_bytes())
}

fn spaced_operator(read text: [u8]): bool {
    for op in ["=", "==", "!=", "<=", ">=", "+=", "-=", "*=", "/=",
        "%=", "&=", "|=", "^=", "<<=", ">>=", "=>", "->", "??"] {
        if same_bytes(text, op.as_bytes()) { return true }
    }
    false
}

fn space_before(read bytes: [u8], left: Token, right: Token): bool {
    let written = left.span.end != right.span.begin
    let l = spelling(bytes, left)
    if right.kind.is(Kind.Comment) {
        return spelling(bytes, right).starts_with("//".as_bytes()) || written
    }
    if left.kind.is(Kind.Comment) { return written }
    let r = spelling(bytes, right)
    let l_single = if left.kind.is(Kind.Symbol) && l.len() == 1usize { l[0usize] } else { 0u8 }
    let r_single = if right.kind.is(Kind.Symbol) && r.len() == 1usize { r[0usize] } else { 0u8 }
    if "([".as_bytes().contains(l_single) || ")],;:".as_bytes().contains(r_single) { return false }
    if ",;:".as_bytes().contains(l_single) { return true }
    if r_single == b'.' || symbol(bytes, right, "?.") {
        return written && (left.kind.is(Kind.Integer) || left.kind.is(Kind.Floating))
    }
    if l_single == b'.' || symbol(bytes, left, "?.") { return false }
    if l_single == b'{' { return r_single != b'}' }
    if r_single == b'}' { return true }
    if r_single == b'{' { return written || !"$@!&*-+|".as_bytes().contains(l_single) }
    if l_single == b'}' { return written || (r_single != b'?' && r_single != b'!') }
    (left.kind.is(Kind.Symbol) && spaced_operator(l)) ||
        (right.kind.is(Kind.Symbol) && spaced_operator(r)) || written
}

fn continues(read bytes: [u8], token: Token, hint: Hint, match_body: bool): bool {
    if !token.kind.is(Kind.Symbol) { return false }
    let text = spelling(bytes, token)
    if text.len() == 1usize {
        let byte = text[0usize]
        if byte == b',' { return !match_body }
        if byte == b'<' || byte == b'>' { return hint.angle }
        return "=|^&+-*/%".as_bytes().contains(byte)
    }
    if same_bytes(text, ">>".as_bytes()) { return hint.angle }
    for op in ["..", "..=", "&&", "||", "<<"] {
        if same_bytes(text, op.as_bytes()) { return true }
    }
    spaced_operator(text)
}

fn redundant_item_separator(read bytes: [u8], read tree: Parsed, node: mettle_syntax.SyntaxNode): usize? {
    if !node.semicolon { return none }
    let kind = node.kind
    if !(kind.is(NodeKind.Import) || kind.is(NodeKind.ModuleDeclaration) || kind.is(NodeKind.Alias) ||
        kind.is(NodeKind.NegativeExtension) || kind.is(NodeKind.Constant) || kind.is(NodeKind.Static)) { return none }
    var before = node.tokens.begin as usize
    while before != 0 && tree.tokens[before - 1].kind.is(Kind.Space) { before -= 1 }
    if before != 0 && !tree.tokens[before - 1].kind.is(Kind.Newline) { return none }
    var index = node.tokens.end as usize
    while tree.tokens[index].kind.is(Kind.Space) { index += 1 }
    if !symbol(bytes, tree.tokens[index], ";") { return none }
    var next = index + 1
    while tree.tokens[next].kind.is(Kind.Space) || tree.tokens[next].kind.is(Kind.Comment) { next += 1 }
    if tree.tokens[next].kind.is(Kind.Newline) || tree.tokens[next].kind.is(Kind.End) { present(index) } else { none }
}

fn layout_hints(read bytes: [u8], read tree: Parsed, canonical: bool): List<Hint> {
    var hints = with_capacity<Hint>(tree.tokens.len())
    for _ in tree.tokens.as_slice() { hints.push(Hint(0u32, false, false, false, false)) }
    if canonical {
        var format_start = 0usize
        var format_depth = 0usize
        for i in 0usize..tree.tokens.len() {
            let kind = tree.tokens[i].kind
            if kind.is(Kind.FormatOpen) {
                if format_depth == 0 { format_start = i }
                format_depth += 1
            } else if kind.is(Kind.FormatClose) && format_depth != 0 {
                format_depth -= 1
                if format_depth == 0 { hints[format_start].opaque_end = (i + 1) as u32 }
            }
        }
    }
    for node in tree.nodes.as_slice() {
        if !canonical && node.kind.is(NodeKind.TokenTree) || node.kind.is(NodeKind.Interpolation) ||
            node.kind.is(NodeKind.MacroInvocation) {
            let begin = node.tokens.begin as usize
            if hints[begin].opaque_end < node.tokens.end { hints[begin].opaque_end = node.tokens.end }
        } else if node.kind.is(NodeKind.Binary) {
            if let present(operator) = node.operation { hints[operator as usize].angle = true }
        } else if canonical && node.kind.is(NodeKind.MacroDefinition) {
            for i in node.children.begin as usize..node.children.end as usize {
                let part = tree.nodes[tree.children[i].index as usize]
                if part.kind.is(NodeKind.TokenTree) { hints[part.tokens.begin as usize].macro_body = true }
            }
        } else if node.kind.is(NodeKind.Match) {
            let subject = tree.nodes[tree.children[node.children.begin as usize].index as usize]
            var index = subject.tokens.end as usize
            while index < node.tokens.end as usize {
                let token = tree.tokens[index]
                if symbol(bytes, token, "{") { hints[index].match_body = true; break }
                index += 1
            }
            if canonical, let present(index) = redundant_item_separator(bytes, tree, node) { hints[index].discard = true }
        }
    }
    hints
}

fn line_text<region r>(read bytes: [u8] from r, token: Token, canonical: bool): read [u8] from r {
    let text = spelling(bytes, token)
    if !canonical || !token.kind.is(Kind.Comment) || !text.starts_with("//".as_bytes()) { return text }
    var end = text.len()
    while end != 0 && " \t\u{b}\u{c}\r".as_bytes().contains(text[end - 1]) { end -= 1 }
    read text[0usize..end]
}

fn layout(read bytes: [u8], read tree: Parsed, canonical: bool): List<u8> {
    let hints = layout_hints(bytes, tree, canonical)
    var out = with_capacity<u8>(bytes.len())
    var stack = List<Open>()
    var index = 0usize
    var line = 0usize
    var indent = 0usize
    var previous: usize? = none
    var last_code: usize? = none
    var preceding_code: usize? = none
    var last_line_end: usize? = none
    var blank = false
    var macros = 0usize
    while index < tree.tokens.len() {
        let token = tree.tokens[index]
        if token.kind.is(Kind.End) { break }
        if token.kind.is(Kind.Space) || hints[index].discard { index += 1; continue }
        if token.kind.is(Kind.Newline) {
            if !canonical { out.extend_from_slice(spelling(bytes, token)) }
            else if previous.is_present() {
                out.push(b'\n')
                last_line_end = previous
            } else { blank = true }
            line = index + 1
            preceding_code = last_code
            last_code = none
            previous = none
            index += 1
            continue
        }
        let brace = symbol(bytes, token, "{")
        let open = brace || symbol(bytes, token, "(") || symbol(bytes, token, "[")
        let close = symbol(bytes, token, "}") || symbol(bytes, token, ")") || symbol(bytes, token, "]")
        let top = if stack.is_empty() { Open(0usize, line, true, false, false) } else { stack[stack.len() - 1] }
        if let present(left) = previous {
            let space = if macros == 0 { space_before(bytes, tree.tokens[left], token) }
                else { tree.tokens[left].span.end != token.span.begin }
            if space { out.push(b' ') }
        } else {
            if canonical && blank, let present(last) = last_line_end {
                if !symbol(bytes, tree.tokens[last], "{") && !symbol(bytes, token, "}") { out.push(b'\n') }
            }
            indent = if stack.is_empty() || close { top.indent } else { top.indent + 1 }
            if !close && top.brace {
                if canonical && !blank && last_line_end.is_present() &&
                    (symbol(bytes, token, ".") || symbol(bytes, token, "?.")) {
                    indent += 1
                } else if let present(last) = preceding_code {
                    if continues(bytes, tree.tokens[last], hints[last], top.match_body) ||
                        symbol(bytes, token, ".") || symbol(bytes, token, "?.") { indent += 1 }
                }
            }
            blank = false
            var spaces = indent * 4
            while spaces != 0 { out.push(b' '); spaces -= 1 }
        }
        let hint = hints[index]
        if hint.opaque_end != 0u32 {
            index = hint.opaque_end as usize - 1
            out.extend_from_slice(read bytes[token.span.begin as usize..tree.tokens[index].span.end as usize])
        } else {
            out.extend_from_slice(line_text(bytes, token, canonical))
            if open {
                let level = if brace && stack.is_empty() { 0usize }
                    else if brace && top.line != line { top.indent + 1 }
                    else { indent }
                if hint.macro_body { macros += 1 }
                stack.push(Open(level, line, brace, hint.match_body, hint.macro_body))
            } else if close && !stack.is_empty() {
                if top.macro_body { macros -= 1 }
                let _ = stack.pop()
            }
        }
        previous = present(index)
        if !token.kind.is(Kind.Comment) { last_code = present(index) }
        index += 1
    }
    if canonical && previous.is_present() { out.push(b'\n') }
    out
}

fn trivia(kind: Kind, canonical: bool): bool {
    kind.is(Kind.Space) || canonical && kind.is(Kind.Newline)
}

fn signature_trivia(read bytes: [u8], read tokens: [Token], index: usize, canonical: bool): bool {
    if trivia(tokens[index].kind, canonical) { return true }
    if !canonical || !symbol(bytes, tokens[index], ";") { return false }
    var next = index + 1
    while tokens[next].kind.is(Kind.Space) || tokens[next].kind.is(Kind.Comment) { next += 1 }
    tokens[next].kind.is(Kind.Newline) || tokens[next].kind.is(Kind.End)
}

fn same_tokens(read before: [u8], read left: [Token], read after: [u8], read right: [Token], canonical: bool): bool {
    var i = 0usize
    var j = 0usize
    loop {
        while signature_trivia(before, left, i, canonical) { i += 1 }
        while signature_trivia(after, right, j, canonical) { j += 1 }
        let a = left[i]
        let b = right[j]
        if !a.kind.is(b.kind) || !same_bytes(line_text(before, a, canonical), line_text(after, b, canonical)) { return false }
        if a.kind.is(Kind.End) { return true }
        i += 1
        j += 1
    }
}

fn token_ranks(read bytes: [u8], read tokens: [Token], canonical: bool): List<u32> {
    var ranks = with_capacity<u32>(tokens.len() + 1)
    var rank = 0u32
    for i in 0usize..tokens.len() {
        let at = rank
        ranks.push(take at)
        if !signature_trivia(bytes, tokens, i, canonical) { rank += 1u32 }
    }
    ranks.push(take rank)
    ranks
}

fn same_syntax(read left_bytes: [u8], read left: Parsed, read right_bytes: [u8], read right: Parsed,
    canonical: bool): bool {
    let present(a_root) = left.root else { return false }
    let present(b_root) = right.root else { return false }
    if a_root.index != b_root.index || left.nodes.len() != right.nodes.len() ||
        left.children.len() != right.children.len() { return false }
    let a_rank = token_ranks(left_bytes, left.tokens.as_slice(), canonical)
    let b_rank = token_ranks(right_bytes, right.tokens.as_slice(), canonical)
    var index = 0usize
    while index < left.nodes.len() {
        let a = left.nodes[index]
        let b = right.nodes[index]
        let same_separator = a.semicolon == b.semicolon || canonical &&
            (redundant_item_separator(left_bytes, left, a).is_present() ||
                redundant_item_separator(right_bytes, right, b).is_present())
        if !a.kind.is(b.kind) || !same_separator ||
            a.children.begin != b.children.begin || a.children.end != b.children.end ||
            a_rank[a.tokens.begin as usize] != b_rank[b.tokens.begin as usize] ||
            a_rank[a.tokens.end as usize] != b_rank[b.tokens.end as usize] { return false }
        if let present(a_op) = a.operation {
            let present(b_op) = b.operation else { return false }
            if a_rank[a_op as usize] != b_rank[b_op as usize] { return false }
        } else if b.operation.is_present() { return false }
        index += 1
    }
    index = 0usize
    while index < left.children.len() {
        if left.children[index].index != right.children[index].index { return false }
        index += 1
    }
    true
}

fn wrap_line(read bytes: [u8], begin: usize, end: usize, read candidates: [usize], mut breaks: List<usize>): Unit {
    if end - begin <= 100 || candidates.is_empty() { return }
    var indent = 0usize
    while begin + indent < end && bytes[begin + indent] == b' ' { indent += 1 }
    let width = if indent + 4 < 100 { 100 - indent - 4 } else { 1usize }
    var segment = begin
    var target = begin + 100
    var i = 0usize
    while i < candidates.len() && end > target {
        while i + 1 < candidates.len() && candidates[i + 1] <= target { i += 1 }
        let position = candidates[i]
        if position <= segment || position >= end { break }
        segment = position
        target = position + width
        breaks.push(position)
        i += 1
    }
}

fn wrap(read bytes: [u8], read tree: Parsed): List<u8>? {
    for node in tree.nodes.as_slice() {
        if node.kind.is(NodeKind.MacroDefinition) || node.kind.is(NodeKind.MacroInvocation) ||
            node.kind.is(NodeKind.Interpolation) { return none }
    }
    var binary = with_capacity<bool>(tree.tokens.len())
    for _ in tree.tokens.as_slice() { binary.push(false) }
    for node in tree.nodes.as_slice() {
        if node.kind.is(NodeKind.Binary) || node.kind.is(NodeKind.Range) || node.kind.is(NodeKind.Coalesce) {
            if let present(operator) = node.operation { binary[operator as usize] = true }
        }
    }
    var breaks = List<usize>()
    var candidates = List<usize>()
    var begin = 0usize
    var comment = false
    for i in 0usize..tree.tokens.len() {
        let token = tree.tokens[i]
        if token.kind.is(Kind.Newline) {
            if !comment { wrap_line(bytes, begin, token.span.begin as usize, candidates.as_slice(), mut breaks) }
            candidates.clear()
            comment = false
            begin = token.span.end as usize
        } else {
            if spelling(bytes, token).contains(b'\n') { return none }
            if token.kind.is(Kind.Comment) { comment = true }
            if symbol(bytes, token, ",") || binary[i] { candidates.push(token.span.end as usize) }
        }
    }
    if breaks.is_empty() { return none }
    var broken = with_capacity<u8>(bytes.len() + breaks.len())
    var at = 0usize
    for offset in breaks.as_slice() {
        broken.extend_from_slice(read bytes[at..offset])
        broken.push(b'\n')
        at = offset
    }
    broken.extend_from_slice(read bytes[at..bytes.len()])
    present(take broken)
}

fn format(read bytes: [u8], source: u32, canonical: bool): List<u8> throws FormatError {
    var before = parse(bytes, source)
    if before.diagnostics.error_count != 0usize { throw FormatError.InvalidSource(take before.diagnostics) }
    if !before.root.is_present() { throw FormatError.ChangedSyntax }
    var formatted = layout(bytes, before, canonical)
    if canonical {
        let current = parse(formatted.as_slice(), source)
        var broken = wrap(formatted.as_slice(), current)
        if broken.is_present() {
            var candidate = List<u8>()
            while let present(split) = take broken {
                let split_tree = parse(split.as_slice(), source)
                if split_tree.diagnostics.error_count != 0 || !same_syntax(bytes, before, split.as_slice(), split_tree, true) {
                    candidate.clear()
                    break
                }
                candidate = layout(split.as_slice(), split_tree, true)
                let next = parse(candidate.as_slice(), source)
                broken = wrap(candidate.as_slice(), next)
            }
            if !candidate.is_empty() { formatted = take candidate }
        }
    }
    let after = parse(formatted.as_slice(), source)
    if !same_tokens(bytes, before.tokens.as_slice(), formatted.as_slice(), after.tokens.as_slice(), canonical) {
        throw FormatError.ChangedTokens
    }
    if after.diagnostics.error_count != 0usize ||
        !same_syntax(bytes, before, formatted.as_slice(), after, canonical) { throw FormatError.ChangedSyntax }
    if layout(formatted.as_slice(), after, canonical) != formatted { throw FormatError.NotIdempotent }
    formatted
}

pub fn format_source(read bytes: [u8], source: u32): List<u8> throws FormatError {
    try format(bytes, source, false)
}

pub fn format_command_source(read bytes: [u8], source: u32): List<u8> throws FormatError {
    try format(bytes, source, true)
}

@test
fn canonical_layout_wraps_lists_and_normalizes_blank_lines(): Unit {
    let input = "\r\nfn f(){\r\n\r\ncall(first_argument_has_a_long_name,second_argument_has_a_long_name,third_argument_has_a_long_name,fourth_argument_has_a_long_name)\r\n\r\n}\r\n\r\n"
    let expected = "fn f() {\n    call(first_argument_has_a_long_name, second_argument_has_a_long_name,\n        third_argument_has_a_long_name, fourth_argument_has_a_long_name)\n}\n"
    let success(formatted) = capture format_command_source(input.as_bytes(), 0u32) else {
        assert(false, "valid canonical layout refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "canonical wrapping or blank-line normalization differs")
    let success(repeated) = capture format_command_source(formatted.as_slice(), 0u32) else {
        assert(false, "canonical output refused")
        return
    }
    assert(formatted == repeated, "canonical wrapping was not a fixed point")
}

@test
fn preserves_line_breaks_and_statement_tails(): Unit {
    let input = "\r\nfn compare(a  : i32,b : i32):bool{\r\na>\r\nb\r\n}\r\n\r\n\r\nfn discard(){\n1;\n}"
    let expected = "\r\nfn compare(a: i32, b: i32): bool {\r\n    a>\r\n        b\r\n}\r\n\r\n\r\nfn discard() {\n    1;\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid input refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "layout changed a separator or used the wrong indentation")
    let success(repeated) = capture format_source(formatted.as_slice(), 0u32) else {
        assert(false, "formatter refused its own output")
        return
    }
    assert(formatted == repeated, "second format changed the output")
}

@test
fn distinguishes_match_arms_from_generic_continuations(): Unit {
    let input = "type Item{\nvalue: Heap<Inner<i32>>\nenabled: bool\n}\nfn f(){\nmatch 1{\n0=>0,\n1=>1,\n}\n}"
    let expected = "type Item {\n    value: Heap<Inner<i32>>\n    enabled: bool\n}\nfn f() {\n    match 1 {\n        0 => 0,\n        1 => 1,\n    }\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid match or generic refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "match arms or generic closers changed continuation indentation")
}

@test
fn leaves_macro_trees_interpolations_and_comments_intact(): Unit {
    let input = "macro echo{\n($x:expr) => { $x  };\n}\nfn f(){\nlet a=echo!( 1 ) // note  \nshow(f\"{ a  + 1 }\")\n}"
    let expected = "macro echo {\n($x:expr) => { $x  };\n}\nfn f() {\n    let a = echo!( 1 ) // note  \n    show(f\"{ a  + 1 }\")\n}"
    let success(formatted) = capture format_source(input.as_bytes(), 0u32) else {
        assert(false, "valid opaque syntax refused")
        return
    }
    assert(same_bytes(formatted.as_slice(), expected.as_bytes()), "opaque syntax or comment bytes changed")
}

@test
fn refuses_invalid_source_and_token_merging(): Unit {
    match capture format_source("fn broken() {".as_bytes(), 17u32) {
        failure(FormatError.InvalidSource(diagnostics)) => {
            assert(diagnostics.error_count != 0usize && diagnostics.issues[0usize].span.source == 17u32,
                "original parse diagnostics lost")
        },
        _ => assert(false, "malformed input did not produce a parse diagnostic")
    }
    match capture format_source("\r \n".as_bytes(), 0u32) {
        failure(FormatError.ChangedTokens) => {},
        _ => assert(false, "two distinct line endings would merge into CRLF")
    }
}
