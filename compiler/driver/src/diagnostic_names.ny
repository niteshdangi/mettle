import alloc.string.{ String, from_text }
import nylon_syntax.{ Kind, NodeKind }
import nylon_foundation.Span
import nylon_pipeline.{ CheckError, SourceFile }

// A group selector's span names one member; recover its import path for diagnostics.
fn import_group_name(read source: SourceFile, span: Span): String? {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    for item in parsed.nodes.as_slice() {
        if !item.kind.is(NodeKind.Import) { continue }
        var path: usize? = none
        var group: usize? = none
        for position in item.children.begin..item.children.end {
            let part = parsed.nodes[parsed.children[position as usize].index as usize]
            if part.kind.is(NodeKind.ImportPath) { path = present(position as usize) }
            if part.kind.is(NodeKind.ImportGroup) { group = present(position as usize) }
        }
        let present(path_position) = path else { continue }
        let present(group_position) = group else { continue }
        let path = parsed.nodes[parsed.children[path_position].index as usize]
        let group = parsed.nodes[parsed.children[group_position].index as usize]
        for position in group.children.begin..group.children.end {
            let entry = parsed.nodes[parsed.children[position as usize].index as usize]
            let selector = parsed.nodes[parsed.children[entry.children.begin as usize].index as usize]
            if (span.begin < selector.span.begin || span.begin >= selector.span.end) &&
                (span.begin != item.span.begin || span.end != item.span.end) { continue }
            var name = from_text("")
            for index in path.children.begin..path.children.end {
                let component = parsed.nodes[parsed.children[index as usize].index as usize]
                let token = parsed.tokens[component.tokens.begin as usize]
                let present(word) = token.identifier(bytes) else { return none }
                if !name.is_empty() { name.push_str("::") }
                name.push_str(String.from_utf8_lossy(word.as_slice()).as_text())
            }
            let token = parsed.tokens[selector.tokens.begin as usize]
            let present(word) = token.identifier(bytes) else { return none }
            if !name.is_empty() { name.push_str("::") }
            name.push_str(String.from_utf8_lossy(word.as_slice()).as_text())
            return present(name)
        }
    }
    none
}

// Work in the checked token stream. Offsets in an expanded source do not
// necessarily point into the file that will be displayed to the user.
pub parent fn describe_name(read source: SourceFile, error: CheckError, mut out: String): Unit {
    let message = error.message()
    let importing = message == "unresolved or inaccessible import"
    let function = message == "unresolved function" || message == "function is private"
    let value = message == "unresolved value" || message == "constant is private"
    let duplicate = message == "duplicate function"
    let immutable = message == "cannot assign immutable binding more than once"
    let moved = message == "generic binding has already been moved" || message == "binding may have been moved"
    let uninitialized = message == "binding may be uninitialized"
    let loop_name = message == "unknown loop label"
    let unknown_type = message == "unresolved or inaccessible type" || message == "unresolved type alias target"
    let unknown_field = message == "unknown field"
    let private_field = message == "private or restricted field"
    let non_const = message == "call to non-const function in a constant expression"
    if !importing && !function && !value && !duplicate && !immutable && !moved && !loop_name &&
        !unknown_type && !unknown_field && !private_field && !uninitialized && !non_const && message != "duplicate parameter" { return }

    let bytes = source.bytes.as_slice()
    var path = from_text("")
    var next_word = true
    var skip = loop_name
    // An alias target error spans the whole alias declaration: name the target after its '='.
    var alias_head = false
    if message == "unresolved type alias target" {
        for token in source.syntax.tokens.as_slice() {
            if token.span.begin < error.span.begin { continue }
            if token.span.begin >= error.span.end { break }
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            let raw = read bytes[token.span.begin as usize..token.span.end as usize]
            alias_head = raw == b"alias" || raw == b"pub" || raw == b"internal"
            break
        }
    }
    for token in source.syntax.tokens.as_slice() {
        if token.span.begin < error.span.begin { continue }
        if token.span.begin >= error.span.end { break }
        if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
        let raw = read bytes[token.span.begin as usize..token.span.end as usize]
        // A field access is reported over the whole access; the field is its last name.
        if private_field {
            if let present(word) = token.identifier(bytes) {
                path = from_text(String.from_utf8_lossy(word.as_slice()).as_text())
            }
            continue
        }
        if alias_head {
            if raw == b"=" { alias_head = false }
            continue
        }
        if skip {
            if raw == b"label" { skip = false }
            continue
        }
        if !next_word {
            if value && path.as_text() == "self" { break }
            if raw != b"." || !(importing || function || value || unknown_type || immutable || uninitialized || moved || non_const) { break }
            next_word = true
            continue
        }
        if (importing && (raw == b"pub" || raw == b"import")) ||
            (duplicate && (raw == b"pub" || raw == b"fn" || raw == b"unsafe" || raw == b"const")) { continue }
        let present(word) = token.identifier(bytes) else { break }
        if !path.is_empty() {
            if importing { path.push_str("::") } else { path.push_str(".") }
        }
        path.push_str(String.from_utf8_lossy(word.as_slice()).as_text())
        next_word = false
    }
    if importing {
        let group = import_group_name(source, error.span)
        if group.is_present() { path = group.or_panic() }
    }
    if unknown_field {
        // The span covers the whole field access; the field is its last token.
        path = from_text("")
        for token in source.syntax.tokens.as_slice() {
            if token.span.begin < error.span.begin { continue }
            if token.span.begin >= error.span.end { break }
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            path = from_text("")
            if let present(word) = token.identifier(bytes) {
                path.push_str(String.from_utf8_lossy(word.as_slice()).as_text())
            }
        }
    }
    if path.is_empty() { return }
    if importing { out.push_str("unresolved, inaccessible, ambiguous or cyclic import") }
    else if function { out.push_str("unresolved or inaccessible function") }
    else if value { out.push_str("unresolved value") }
    else if duplicate { out.push_str("duplicate function or value binding") }
    else if immutable { out.push_str("cannot assign immutable binding") }
    else if moved || uninitialized { out.push_str("binding") }
    else if unknown_type { out.push_str("unresolved or inaccessible type") }
    else if non_const { out.push_str("call to non-const function") }
    else { out.push_str(message) }
    out.push_str(" '")
    out.push_str(path.as_text())
    out.push_str("'")
    if immutable { out.push_str(" more than once") }
    if moved { out.push_str(" may have been moved") }
    if uninitialized { out.push_str(" may be uninitialized") }
    if private_field { out.push_str(" is inaccessible") }
    if non_const { out.push_str(" in a constant expression") }
}

fn type_syntax(kind: NodeKind): bool {
    kind.is(NodeKind.Name) || kind.is(NodeKind.TypeName) || kind.is(NodeKind.TypeGroup) || kind.is(NodeKind.TypeTuple) ||
        kind.is(NodeKind.TypeSlice) || kind.is(NodeKind.TypeArray) || kind.is(NodeKind.TypePointer) ||
        kind.is(NodeKind.TypeOwner) || kind.is(NodeKind.TypePinned) || kind.is(NodeKind.TypeBorrow) ||
        kind.is(NodeKind.TypeOptional) || kind.is(NodeKind.TypeSources) || kind.is(NodeKind.TypeApply) ||
        kind.is(NodeKind.TypeArguments) || kind.is(NodeKind.TypeArgument) || kind.is(NodeKind.TypeErased) ||
        kind.is(NodeKind.TypeOpaque) || kind.is(NodeKind.TypeProjection) || kind.is(NodeKind.TypeOutcome) ||
        kind.is(NodeKind.TypeCallable) || kind.is(NodeKind.TypeModifier) || kind.is(NodeKind.TypeEffect)
}

fn parent_of(read source: SourceFile, target: usize): usize? {
    let parsed = read source.syntax
    for index in 0usize..parsed.nodes.len() {
        let item = parsed.nodes[index]
        for position in item.children.begin..item.children.end {
            if parsed.children[position as usize].index as usize == target { return present(index) }
        }
    }
    none
}

// An unresolved type is reported at the declaration, binding or expression that
// spells it; the name itself still comes from the original position.
pub parent fn owner_position(read source: SourceFile, error: CheckError): Span {
    if error.message() != "unresolved or inaccessible type" { return error.span }
    let parsed = read source.syntax
    var smallest: usize? = none
    for index in 0usize..parsed.nodes.len() {
        let span = parsed.nodes[index].span
        if span.begin > error.span.begin || span.end < error.span.end { continue }
        if let present(best) = smallest {
            let current = parsed.nodes[best].span
            if span.end - span.begin >= current.end - current.begin { continue }
        }
        smallest = present(index)
    }
    let present(start) = smallest else { return error.span }
    if !type_syntax(parsed.nodes[start].kind) { return error.span }
    var cursor = start
    while let present(parent) = parent_of(source, cursor) {
        let kind = parsed.nodes[parent].kind
        if type_syntax(kind) { cursor = parent; continue }
        var begin = parsed.nodes[parent].span.begin
        if kind.is(NodeKind.Parameter) {
            let item = parsed.nodes[parent]
            for position in item.children.begin..item.children.end {
                let part = parsed.nodes[parsed.children[position as usize].index as usize]
                if part.kind.is(NodeKind.Name) { begin = part.span.begin; break }
            }
        }
        if begin > error.span.begin { return error.span }
        return Span(error.span.source, begin, error.span.end)
    }
    error.span
}

// Only offer an edit for a direct assignment to a simple initialized local.
// Search enclosing blocks, excluding declarations in completed sibling scopes.
pub parent fn binding_note(read source: SourceFile, error: CheckError): (Span, bool)? {
    let repeated = error.message() == "cannot assign immutable binding more than once"
    if !repeated && error.message() != "binding may be uninitialized" { return none }
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var target: Span? = none
    for item in parsed.nodes.as_slice() {
        if item.kind.is(NodeKind.Name) && item.span.begin == error.span.begin {
            target = present(item.span)
        }
    }
    let present(name) = target else { return none }
    let word = read bytes[name.begin as usize..name.end as usize]
    var best: usize? = none
    for index in 0usize..parsed.nodes.len() {
        let item = parsed.nodes[index]
        if !item.kind.is(NodeKind.Binding) || item.span.end > name.begin || item.children.begin == item.children.end { continue }
        let pattern = parsed.nodes[parsed.children[item.children.begin as usize].index as usize]
        if !pattern.kind.is(NodeKind.Name) || read bytes[pattern.span.begin as usize..pattern.span.end as usize] != word { continue }
        let present(parent) = parent_of(source, index) else { continue }
        let scope = parsed.nodes[parent]
        if !scope.kind.is(NodeKind.Block) || scope.span.end <= name.begin { continue }
        if let present(previous) = best, parsed.nodes[previous].span.begin > item.span.begin { continue }
        best = present(index)
    }
    let present(index) = best else { return none }
    let binding = parsed.nodes[index]
    if !repeated {
        // Point to a one-armed conditional only when it assigns this binding.
        for branch in parsed.nodes.as_slice() {
            if !branch.kind.is(NodeKind.If) || branch.span.begin < binding.span.end || branch.span.end > name.begin ||
                branch.children.end - branch.children.begin != 2u32 { continue }
            for item in parsed.nodes.as_slice() {
                if !item.kind.is(NodeKind.Assign) || item.span.begin < branch.span.begin || item.span.end > branch.span.end { continue }
                let lhs = parsed.nodes[parsed.children[item.children.begin as usize].index as usize]
                if lhs.kind.is(NodeKind.Name) && read bytes[lhs.span.begin as usize..lhs.span.end as usize] == word {
                    return present((branch.span, false))
                }
            }
        }
        return none
    }
    let present(op) = binding.operation else { return none }
    let keyword = parsed.tokens[op as usize].span
    if read bytes[keyword.begin as usize..keyword.end as usize] != b"let" { return none }
    let pattern = parsed.nodes[parsed.children[binding.children.begin as usize].index as usize]
    let last = parsed.nodes[parsed.children[(binding.children.end - 1u32) as usize].index as usize]
    for item in parsed.nodes.as_slice() {
        if !item.kind.is(NodeKind.Assign) || item.span.begin != name.begin { continue }
        let lhs = parsed.nodes[parsed.children[item.children.begin as usize].index as usize]
        return present((pattern.span, lhs.kind.is(NodeKind.Name) && last.kind.is(NodeKind.Integer)))
    }
    present((pattern.span, false))
}
