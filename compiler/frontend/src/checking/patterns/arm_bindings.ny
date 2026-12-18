import alloc.vec.List
import nylon_foundation.{ Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ EnumId, Pointee }
import super.super.super.{ Body, CheckError, CheckPhase, CheckReason, Context, ModuleVisibility, NominalType, ValueType, child, module_target, name, node, ungroup, unsupported_reason, visible_at }
import super.super.store_support.{ store_enum_id }

// The binding in a match arm's pattern spelled like this name, if any.
internal fn arm_pattern_binding(read bytes: [u8], read parsed: Parsed, arm: SyntaxNode, read wanted: [u8]): SyntaxNode? {
    if arm.children.end == arm.children.begin { return none }
    var pending = List<NodeId>()
    pending.push(child(parsed, arm, 0u32))
    while let present(id) = pending.pop() {
        let item = node(parsed, id)
        if item.kind.is(NodeKind.Name) {
            if read bytes[item.span.begin as usize..item.span.end as usize] == wanted { return present(item) }
            continue
        }
        if item.kind.is(NodeKind.PatternField) {
            if item.children.end > item.children.begin {
                let last = item.children.end - 1u32
                let next = parsed.children[last as usize]
                pending.push(next)
            }
            continue
        }
        var first = item.children.begin
        if item.kind.is(NodeKind.PatternVariant) || item.kind.is(NodeKind.PatternProduct) {
            var delimiter = item.tokens.end
            for index in item.tokens.begin..item.tokens.end {
                let token = parsed.tokens[index as usize]
                if token.kind.is(Kind.Symbol) &&
                    (read bytes[token.span.begin as usize..token.span.end as usize] == b"(" ||
                     read bytes[token.span.begin as usize..token.span.end as usize] == b"{") {
                    delimiter = index
                    break
                }
            }
            while first < item.children.end {
                let component = node(parsed, parsed.children[first as usize])
                if component.tokens.begin >= delimiter { break }
                first += 1u32
            }
        }
        for position in first..item.children.end {
            let next = parsed.children[position as usize]
            pending.push(next)
        }
    }
    none
}

// A payload bound by a match without `take` is a view; moving it out is diagnosed at its binding.
internal fn borrowed_payload_move(mut body: Body, binding: SyntaxNode, read spelling: [u8]): CheckError {
    body.detail = alloc.string.from_text("pattern binding '")
    body.detail.push_str(alloc.string.String.from_utf8_lossy(spelling).as_text())
    body.detail.push_str("' moves a non-copyable payload out of a viewed scrutinee")
    CheckError(CheckPhase.Ownership, binding.span, "pattern binding moves a non-copyable payload out of a viewed scrutinee")
}

// The pattern binding of the innermost enclosing match arm that this name refers to.
internal fn enclosing_arm_binding<region r>(read context: Context<region r>, id: NodeId): SyntaxNode? {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let value = node(parsed, id)
    if !value.kind.is(NodeKind.Name) { return none }
    let spelling = read bytes[value.span.begin as usize..value.span.end as usize]
    var cursor = id.index as usize
    var index = cursor + 1usize
    while index < parsed.nodes.len() {
        let item = parsed.nodes[index]
        var parent = false
        for position in item.children.begin..item.children.end {
            if parsed.children[position as usize].index as usize == cursor { parent = true; break }
        }
        if parent {
            if item.kind.is(NodeKind.Arm) {
                if let present(binding) = arm_pattern_binding(bytes, parsed, item, spelling) { return present(binding) }
            }
            if item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.Closure) { return none }
            cursor = index
        }
        index += 1usize
    }
    none
}

// Whether a branch value names a payload bound by this arm's pattern.
pub parent fn escaping_arm_binding<region r>(read context: Context<region r>, arm: SyntaxNode, branch: NodeId): SyntaxNode? {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let value = node(parsed, ungroup(parsed, branch))
    if !value.kind.is(NodeKind.Name) { return none }
    arm_pattern_binding(bytes, parsed, arm, read bytes[value.span.begin as usize..value.span.end as usize])
}

internal fn enum_owner<region r>(read context: Context<region r>, read body: Body, owner: SyntaxNode,
    expected: EnumId? = none, generic_origin: bool = false): EnumId? throws CheckError {
    let parsed = read context.source.syntax
    let owner = if owner.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, owner, 0u32)) } else { owner }
    let (scope, identifier) = if owner.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, owner, 0u32)), owner.span),
            node(parsed, child(parsed, owner, 1u32)))
    } else { (context.owner.module_index, owner) }
    try enum_type(context, scope, identifier, expected, generic_origin)
}

// `generic_origin` asks for the unapplied generic enum itself instead of rejecting it when no
// expected application names its type arguments.
internal fn enum_type<region r>(read context: Context<region r>, scope: usize, identifier: SyntaxNode,
    expected: EnumId? = none, generic_origin: bool = false): EnumId? throws CheckError {
    let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, identifier)
    let declarations = read context.declarations[scope]
    let (target, visibility) = if let present(target) = declarations.type_names.get(spelling) {
        (present(*target), target.visibility(context.declarations))
    } else if let present(imported) = declarations.imports.get(spelling) {
        (imported.nominal, if imported.nominal_exported { ModuleVisibility.Public } else { ModuleVisibility.Private })
    } else { (none, ModuleVisibility.Private) }
    if let present(target) = target {
        if !visible_at(context.sources, scope, context.owner.module_index, visibility) {
            throw CheckError(CheckPhase.Name, identifier.span, "enum type is private")
        }
        let resolved_id: EnumId? = match target {
            NominalType.Enumeration(id) => present(id),
            NominalType.Alias(aid) => {
                if let super.super.super.AliasState.Resolved(nylon_types.Pointee.Enumeration(id)) = context.declarations[aid.module_index].aliases[aid.index].state {
                    present(id)
                } else { none }
            },
            _ => none
        }
        if let present(id) = resolved_id {
            if !context.declarations[id.module_index].enumerations[id.index].parameters.is_empty() {
                if let present(concrete) = expected {
                    let target_enum = read context.declarations[concrete.module_index].enumerations[concrete.index]
                    if let present(application) = target_enum.application.as_view(), application.origin.is(id) {
                        return present(concrete)
                    }
                    if target_enum.name.as_slice() == context.declarations[id.module_index].enumerations[id.index].name.as_slice() &&
                        target_enum.variants.len() == context.declarations[id.module_index].enumerations[id.index].variants.len() {
                        return present(concrete)
                    }
                }
                if generic_origin { return present(id) }
                throw unsupported_reason(identifier.span, CheckReason.GenericApplicationDemand)
            }
            return present(id)
        }
    }
    none
}

internal fn pattern_enum(value: ValueType?, span: Span): EnumId throws CheckError {
    let present(ValueType.Enumeration(owner)) = value else { throw unsupported_reason(span, CheckReason.UnsupportedPatternType) }
    owner
}

internal fn pattern_enum_in_context<region r>(read context: Context<region r>, value: ValueType?, span: Span): EnumId throws CheckError {
    if let present(ValueType.Enumeration(owner)) = value { return owner }
    if let present(ValueType.Store(tid)) = value, let present(owner) = store_enum_id(context, tid) {
        return owner
    }
    throw unsupported_reason(span, CheckReason.UnsupportedPatternType)
}
