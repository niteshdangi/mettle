import alloc.hash_map.{ Map, Set }
import alloc.string.String
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode }
import super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, LibraryRoot, ModuleDeclaration, ModuleLink, ModuleVisibility, SourceFile, SourceModule, TestFunction, child, declared_module, integer, library_root, name, node, root_node, source_file, tracking_requires_native }
import super.super.syntax_access.unsupported_reason
import super.cfg

// The symbol an item's @export_name or @link_name gives, after its leading attributes.
fn attribute_symbol(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): (u32, List<u8>?) {
    var count = 0u32
    var symbol: List<u8>? = none
    while count < item.children.end - item.children.begin {
        let attribute = node(parsed, child(parsed, item, count))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        count += 1u32
        if attribute.children.end - attribute.children.begin != 2u32 { continue }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        if spelling != b"export_name" && spelling != b"link_name" { continue }
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        for token_index in arguments.tokens.begin..arguments.tokens.end {
            let token = parsed.tokens[token_index as usize]
            if token.kind.is(Kind.Text) && token.span.end - token.span.begin >= 2u32 {
                symbol = present(bytes[token.span.begin as usize + 1usize..token.span.end as usize - 1usize].to_vec())
            }
        }
    }
    (count, take symbol)
}

fn name_position(read parsed: Parsed, item: SyntaxNode, start: u32): u32? {
    var position = start
    while position < item.children.end - item.children.begin {
        if node(parsed, child(parsed, item, position)).kind.is(NodeKind.Name) { return present(position) }
        position += 1u32
    }
    none
}

fn member_cfg_active(read bytes: [u8], read parsed: Parsed, member: SyntaxNode,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target): bool throws CheckError {
    let count = member.children.end - member.children.begin
    var offset = 0u32
    var active = true
    while offset < count {
        let attribute = node(parsed, child(parsed, member, offset))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == b"cfg" {
            let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions, target)
            active = active && included
        }
        offset += 1u32
    }
    active
}

fn collect_local_aliases(read bytes: [u8], read parsed: Parsed, read items: List<ActiveItem>): Map<List<u8>, NodeId> {
    var aliases = Map<List<u8>, NodeId>()
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        if !item.kind.is(NodeKind.Alias) { continue }
        let count = item.children.end - item.children.begin
        if let present(at) = name_position(parsed, item, active_item.offset), at + 2u32 == count {
            let identifier = node(parsed, child(parsed, item, at)).span
            let alias_name = bytes[identifier.begin as usize..identifier.end as usize].to_vec()
            let _ = aliases.insert(take alias_name, child(parsed, item, at + 1u32))
        }
    }
    aliases
}

fn non_trivia_tokens_equal(read bytes: [u8], read parsed: Parsed, left: SyntaxNode, right: SyntaxNode): bool {
    var li = left.tokens.begin
    var ri = right.tokens.begin
    loop {
        while li < left.tokens.end {
            let tk = parsed.tokens[li as usize].kind
            if !tk.is(Kind.Space) && !tk.is(Kind.Comment) && !tk.is(Kind.Newline) { break }
            li += 1u32
        }
        while ri < right.tokens.end {
            let tk = parsed.tokens[ri as usize].kind
            if !tk.is(Kind.Space) && !tk.is(Kind.Comment) && !tk.is(Kind.Newline) { break }
            ri += 1u32
        }
        if li >= left.tokens.end || ri >= right.tokens.end {
            return li >= left.tokens.end && ri >= right.tokens.end
        }
        let ls = parsed.tokens[li as usize].span
        let rs = parsed.tokens[ri as usize].span
        if read bytes[ls.begin as usize..ls.end as usize] != read bytes[rs.begin as usize..rs.end as usize] {
            return false
        }
        li += 1u32
        ri += 1u32
    }
}

fn unwrap_storage_type(read bytes: [u8], read parsed: Parsed, read aliases: Map<List<u8>, NodeId>, id: NodeId): NodeId {
    var current_id = id
    var steps = 0usize
    while steps < 32usize {
        steps += 1usize
        let current = node(parsed, current_id)
        let count = current.children.end - current.children.begin
        if (current.kind.is(NodeKind.TypeGroup) || current.kind.is(NodeKind.Group)) && count == 1u32 {
            current_id = child(parsed, current, 0u32)
            continue
        }
        if current.kind.is(NodeKind.TypeName) && count == 1u32 {
            let seg = node(parsed, child(parsed, current, 0u32))
            if seg.kind.is(NodeKind.Name) {
                let key = bytes[seg.span.begin as usize..seg.span.end as usize].to_vec()
                if let present(target) = aliases.get(key) {
                    current_id = *target
                    continue
                }
            }
        }
        break
    }
    current_id
}

fn same_storage_type(read bytes: [u8], read parsed: Parsed, read aliases: Map<List<u8>, NodeId>,
    left_id: NodeId, right_id: NodeId, depth: usize): bool {
    if depth > 32usize { return false }
    let a = node(parsed, unwrap_storage_type(bytes, parsed, aliases, left_id))
    let b = node(parsed, unwrap_storage_type(bytes, parsed, aliases, right_id))
    if !a.kind.is(b.kind) { return false }
    match (a.operation, b.operation) {
        (none, none) => {},
        (present(oa), present(ob)) => {
            let sa = parsed.tokens[oa as usize].span
            let sb = parsed.tokens[ob as usize].span
            if read bytes[sa.begin as usize..sa.end as usize] != read bytes[sb.begin as usize..sb.end as usize] {
                return false
            }
        },
        _ => { return false }
    }
    let ca = a.children.end - a.children.begin
    let cb = b.children.end - b.children.begin
    if ca != cb { return false }
    if ca == 0u32 {
        if a.kind.is(NodeKind.Integer) {
            if let success((_, va)) = capture integer(read bytes[a.span.begin as usize..a.span.end as usize], a.span),
                let success((_, vb)) = capture integer(read bytes[b.span.begin as usize..b.span.end as usize], b.span) {
                return va == vb
            }
        }
        return non_trivia_tokens_equal(bytes, parsed, a, b)
    }
    for index in 0u32..ca {
        if !same_storage_type(bytes, parsed, aliases, child(parsed, a, index), child(parsed, b, index), depth + 1usize) {
            return false
        }
    }
    true
}

// The seed's external symbol checks between static storage and functions
// (semantics/machine_declarations.cpp), made before attributes this port cannot lower are rejected:
// (symbol, keyword span, definition, type annotation node) per static with an external name.
fn check_external_symbols(read bytes: [u8], read parsed: Parsed, read items: List<ActiveItem>,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target): Unit throws CheckError {
    let aliases = collect_local_aliases(bytes, parsed, items)
    var functions = List<List<u8>>()
    var statics = List<(List<u8>, Span, bool, NodeId)>()
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        let (attributes, symbol) = attribute_symbol(bytes, parsed, item)
        if item.kind.is(NodeKind.Function) {
            if let present(text) = symbol { functions.push(text.as_slice().to_vec()) }
        } else if item.kind.is(NodeKind.Static) {
            if let present(text) = symbol, let present(at) = name_position(parsed, item, attributes),
                at + 1u32 < item.children.end - item.children.begin {
                statics.push((text.as_slice().to_vec(), item_keyword_span(parsed, item, attributes), true, child(parsed, item, at + 1u32)))
            }
        } else if item.kind.is(NodeKind.Foreign) {
            for part in item.children.begin..item.children.end {
                let members = node(parsed, parsed.children[part as usize])
                if !members.kind.is(NodeKind.Members) { continue }
                for position in members.children.begin..members.children.end {
                    let member = node(parsed, parsed.children[position as usize])
                    if !try member_cfg_active(bytes, parsed, member, features, debug_assertions, target) { continue }
                    let (lead, linked) = attribute_symbol(bytes, parsed, member)
                    let present(at) = name_position(parsed, member, lead) else { continue }
                    let identifier = node(parsed, child(parsed, member, at)).span
                    let external = if let present(text) = linked { text.as_slice().to_vec() }
                        else { bytes[identifier.begin as usize..identifier.end as usize].to_vec() }
                    if member.kind.is(NodeKind.Function) {
                        functions.push(take external)
                    } else if member.kind.is(NodeKind.Static) && at + 1u32 < member.children.end - member.children.begin {
                        statics.push((take external, item_keyword_span(parsed, member, lead), false, child(parsed, member, at + 1u32)))
                    }
                }
            }
        }
    }
    for current in 0usize..statics.len() {
        for function in functions.as_slice() {
            if function.as_slice() == statics[current].0.as_slice() {
                throw CheckError(CheckPhase.Signature, statics[current].1, "conflicting external function and storage symbol")
            }
        }
        for earlier in 0usize..current {
            if statics[earlier].0.as_slice() != statics[current].0.as_slice() { continue }
            let same_type = same_storage_type(bytes, parsed, aliases, statics[earlier].3, statics[current].3, 0usize)
            if !same_type || (statics[earlier].2 && statics[current].2) {
                throw CheckError(CheckPhase.Signature, statics[current].1, "conflicting external symbol")
            }
        }
    }
}

fn leading_attributes(read parsed: Parsed, item: SyntaxNode): u32 {
    var count = 0u32
    while count < item.children.end - item.children.begin && node(parsed, child(parsed, item, count)).kind.is(NodeKind.Attribute) {
        count += 1u32
    }
    count
}

fn bound_head_name(read bytes: [u8], read parsed: Parsed, bound: SyntaxNode): List<u8>? {
    var head = bound
    if head.kind.is(NodeKind.TypeApply) && head.children.end > head.children.begin {
        head = node(parsed, child(parsed, head, 0u32))
    }
    if !head.kind.is(NodeKind.TypeName) || head.children.end - head.children.begin != 1u32 {
        return none
    }
    let seg = node(parsed, child(parsed, head, 0u32))
    if !seg.kind.is(NodeKind.Name) { return none }
    present(bytes[seg.span.begin as usize..seg.span.end as usize].to_vec())
}

fn extension_contract_node(read parsed: Parsed, item: SyntaxNode, offset: u32): SyntaxNode? {
    let total = item.children.end - item.children.begin
    var pos = offset
    while pos < total {
        let part = node(parsed, child(parsed, item, pos))
        if part.kind.is(NodeKind.Modifier) || part.kind.is(NodeKind.GenericParameters) {
            pos += 1u32
            continue
        }
        break
    }
    if pos + 2u32 >= total { return none }
    let contract = node(parsed, child(parsed, item, pos + 1u32))
    if contract.kind.is(NodeKind.Constraints) || contract.kind.is(NodeKind.Members) {
        return none
    }
    present(contract)
}

fn feature_in_list(read features: List<List<u8>>, read needle: [u8]): bool {
    for feature in features.as_slice() {
        if feature.as_slice() == needle { return true }
    }
    false
}

fn method_exceeds_interface_features(read supers: Map<List<u8>, List<List<u8>>>,
    read methods: Map<List<u8>, Map<List<u8>, List<List<u8>>>>,
    read root_ifaces: List<List<u8>>, read method_name: [u8],
    read impl_features: List<List<u8>>): bool {
    var pending = List<List<u8>>()
    var visited = Set<List<u8>>()
    for iface in root_ifaces.as_slice() {
        let key = iface.as_slice().to_vec()
        if visited.insert(key.as_slice().to_vec()) {
            pending.push(take key)
        }
    }
    while !pending.is_empty() {
        let current = pending.pop().or_panic()
        if let present(iface_methods) = methods.get(current) {
            let mkey = method_name.to_vec()
            if let present(declared_features) = iface_methods.get(mkey) {
                for feature in impl_features.as_slice() {
                    if !baseline_target_feature(feature.as_slice()) &&
                        !feature_in_list(declared_features, feature.as_slice()) {
                        return true
                    }
                }
            }
        }
        if let present(parents) = supers.get(current) {
            for parent in parents.as_slice() {
                let pkey = parent.as_slice().to_vec()
                if visited.insert(pkey.as_slice().to_vec()) {
                    pending.push(take pkey)
                }
            }
        }
    }
    false
}

// The seed's target-feature checks on type members (semantics/target.cpp and
// interface_implementations.cpp): a destructor runs by implicit dispatch, which cannot establish
// non-baseline features, and an interface method's implementation cannot require more than it.
fn check_member_target_features(read bytes: [u8], read parsed: Parsed, read items: List<ActiveItem>,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target): Unit throws CheckError {
    var interface_supers = Map<List<u8>, List<List<u8>>>()
    var interface_methods = Map<List<u8>, Map<List<u8>, List<List<u8>>>>()
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        if !item.kind.is(NodeKind.Interface) { continue }
        let present(name_pos) = name_position(parsed, item, active_item.offset) else { continue }
        let iface_span = node(parsed, child(parsed, item, name_pos)).span
        let iface_name = bytes[iface_span.begin as usize..iface_span.end as usize].to_vec()
        var supers = List<List<u8>>()
        var methods = Map<List<u8>, List<List<u8>>>()
        for part in item.children.begin..item.children.end {
            let child_node = node(parsed, parsed.children[part as usize])
            if child_node.kind.is(NodeKind.Bounds) {
                for bp in child_node.children.begin..child_node.children.end {
                    match take bound_head_name(bytes, parsed, node(parsed, parsed.children[bp as usize])) {
                        present(super_name) => supers.push(take super_name),
                        none => {}
                    }
                }
                continue
            }
            if !child_node.kind.is(NodeKind.Members) { continue }
            for position in child_node.children.begin..child_node.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if !member.kind.is(NodeKind.Function) { continue }
                if !try member_cfg_active(bytes, parsed, member, features, debug_assertions, target) { continue }
                if let present(at) = name_position(parsed, member, leading_attributes(parsed, member)) {
                    let identifier = node(parsed, child(parsed, member, at)).span
                    let mname = bytes[identifier.begin as usize..identifier.end as usize].to_vec()
                    let _ = methods.insert(take mname, function_target_features(bytes, parsed, member))
                }
            }
        }
        let _ = interface_supers.insert(iface_name.as_slice().to_vec(), take supers)
        let _ = interface_methods.insert(take iface_name, take methods)
    }
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        if !item.kind.is(NodeKind.Product) && !item.kind.is(NodeKind.Extension) { continue }
        var implemented = List<List<u8>>()
        if item.kind.is(NodeKind.Product) {
            for part in item.children.begin..item.children.end {
                let bounds = node(parsed, parsed.children[part as usize])
                if !bounds.kind.is(NodeKind.Bounds) { continue }
                for bp in bounds.children.begin..bounds.children.end {
                    match take bound_head_name(bytes, parsed, node(parsed, parsed.children[bp as usize])) {
                        present(iname) => implemented.push(take iname),
                        none => {}
                    }
                }
            }
        } else if let present(contract) = extension_contract_node(parsed, item, active_item.offset) {
            match take bound_head_name(bytes, parsed, contract) {
                present(iname) => implemented.push(take iname),
                none => {}
            }
        }
        for part in item.children.begin..item.children.end {
            let members = node(parsed, parsed.children[part as usize])
            if !members.kind.is(NodeKind.Members) { continue }
            for position in members.children.begin..members.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if !member.kind.is(NodeKind.Destructor) && !member.kind.is(NodeKind.Function) { continue }
                if !try member_cfg_active(bytes, parsed, member, features, debug_assertions, target) { continue }
                let member_features = function_target_features(bytes, parsed, member)
                var extended = false
                for feature in member_features.as_slice() {
                    if !baseline_target_feature(feature.as_slice()) { extended = true }
                }
                if !extended { continue }
                let attributes = leading_attributes(parsed, member)
                let span = item_keyword_span(parsed, member, attributes)
                if member.kind.is(NodeKind.Destructor) {
                    throw CheckError(CheckPhase.Feature, span, "implicit destructor dispatch cannot establish non-baseline target features")
                }
                if implemented.is_empty() { continue }
                let present(at) = name_position(parsed, member, attributes) else { continue }
                let identifier = node(parsed, child(parsed, member, at)).span
                let method_name = read bytes[identifier.begin as usize..identifier.end as usize]
                if method_exceeds_interface_features(interface_supers, interface_methods, implemented, method_name, member_features) {
                    throw CheckError(CheckPhase.Type, span, "implementation method contract does not match interface")
                }
            }
        }
    }
}

fn type_uses_destructor(read bytes: [u8], read parsed: Parsed, read aliases: Map<List<u8>, NodeId>,
    read destructor_products: Set<List<u8>>, id: NodeId, depth: usize): bool {
    if depth > 32usize { return false }
    let current = node(parsed, unwrap_storage_type(bytes, parsed, aliases, id))
    let count = current.children.end - current.children.begin
    if current.kind.is(NodeKind.TypeName) && count == 1u32 {
        let seg = node(parsed, child(parsed, current, 0u32))
        if seg.kind.is(NodeKind.Name) {
            return destructor_products.contains(bytes[seg.span.begin as usize..seg.span.end as usize].to_vec())
        }
    }
    if current.kind.is(NodeKind.TypeArray) && count >= 1u32 {
        return type_uses_destructor(bytes, parsed, aliases, destructor_products, child(parsed, current, 0u32), depth + 1usize)
    }
    if current.kind.is(NodeKind.TypeTuple) {
        for index in 0u32..count {
            if type_uses_destructor(bytes, parsed, aliases, destructor_products, child(parsed, current, index), depth + 1usize) {
                return true
            }
        }
    }
    false
}

// The seed's union declaration check (semantics/machine_declarations.cpp), for field types of
// this file that declare a destructor.
fn check_union_fields(read bytes: [u8], read parsed: Parsed, read items: List<ActiveItem>,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target): Unit throws CheckError {
    let aliases = collect_local_aliases(bytes, parsed, items)
    var destructor_products = Set<List<u8>>()
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        if !item.kind.is(NodeKind.Product) { continue }
        let present(name_pos) = name_position(parsed, item, active_item.offset) else { continue }
        var has_destructor = false
        for part in item.children.begin..item.children.end {
            let sub = node(parsed, parsed.children[part as usize])
            if sub.kind.is(NodeKind.Destructor) && try member_cfg_active(bytes, parsed, sub, features, debug_assertions, target) {
                has_destructor = true
                break
            }
            if !sub.kind.is(NodeKind.Members) { continue }
            for pos in sub.children.begin..sub.children.end {
                let member = node(parsed, parsed.children[pos as usize])
                if member.kind.is(NodeKind.Destructor) && try member_cfg_active(bytes, parsed, member, features, debug_assertions, target) {
                    has_destructor = true
                    break
                }
            }
            if has_destructor { break }
        }
        if has_destructor {
            let span = node(parsed, child(parsed, item, name_pos)).span
            let _ = destructor_products.insert(bytes[span.begin as usize..span.end as usize].to_vec())
        }
    }
    if destructor_products.is_empty() { return }
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        if !item.kind.is(NodeKind.Union) { continue }
        for part in item.children.begin..item.children.end {
            let members = node(parsed, parsed.children[part as usize])
            if !members.kind.is(NodeKind.Members) { continue }
            for position in members.children.begin..members.children.end {
                let field = node(parsed, parsed.children[position as usize])
                if !field.kind.is(NodeKind.FieldDeclaration) || field.children.end == field.children.begin { continue }
                if !try member_cfg_active(bytes, parsed, field, features, debug_assertions, target) { continue }
                let annotation = parsed.children[(field.children.end - 1u32) as usize]
                if type_uses_destructor(bytes, parsed, aliases, destructor_products, annotation, 0usize) {
                    throw CheckError(CheckPhase.Type, item_keyword_span(parsed, item, leading_attributes(parsed, item)),
                        "union fields requiring destruction must use ManuallyDrop storage")
                }
            }
        }
    }
}

pub fn active_items(read bytes: [u8], read parsed: Parsed, read features: List<String>,
    debug_assertions: bool = true, body: NodeId? = none, target: nylon_types.target.Target = nylon_types.target.hosted_target()): List<ActiveItem> throws CheckError {
    let root = if let present(id) = body { node(parsed, id) } else { try root_node(parsed) }
    var items = List<ActiveItem>()
    for index in root.children.begin..root.children.end {
        let id = parsed.children[index as usize]
        let item = node(parsed, id)
        let count = item.children.end - item.children.begin
        var offset = 0u32
        var active = true
        while offset < count {
            let attribute = node(parsed, child(parsed, item, offset))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
            if spelling == b"cfg" {
                let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions, target)
                active = active && included
            }
            offset += 1u32
        }
        if active {
            items.push(ActiveItem(id, offset, false))
        } else if item.kind.is(NodeKind.ModuleDeclaration) && count > 0u32 {
            // Inactive inline modules still have to contain well-formed cfg
            // predicates. Do not load files or expand their disabled items.
            let nested = child(parsed, item, count - 1u32)
            if node(parsed, nested).kind.is(NodeKind.ModuleBody) {
                try validate_nested_cfg(bytes, parsed, nested, features, debug_assertions, target)
            }
        }
    }
    try check_external_symbols(bytes, parsed, items, features, debug_assertions, target)
    try check_member_target_features(bytes, parsed, items, features, debug_assertions, target)
    try check_union_fields(bytes, parsed, items, features, debug_assertions, target)
    for active_item in items.as_slice() {
        let item = node(parsed, active_item.id)
        let offset = active_item.offset
        var unsupported_attribute: Span? = none
        var tracking: Span? = none
        for attr_index in 0u32..offset {
            let attribute = node(parsed, child(parsed, item, attr_index))
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
            if spelling == b"cfg" { continue }
            if !known_attribute(spelling) { throw CheckError(CheckPhase.Attribute, attribute.span, "unknown attribute") }
            if spelling == b"fast_math" && (item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.ModuleDeclaration)) {
                try fast_math_attribute(bytes, parsed, attribute)
                continue
            }
            if spelling == b"derive" { continue }
            if spelling == b"track_caller" {
                if tracking.is_none() { tracking = present(attribute.span) }
                continue
            }
            if item.kind.is(NodeKind.Function) && spelling == b"target_feature" {
                try target_feature_attribute(bytes, parsed, attribute)
                continue
            }
            if item.kind.is(NodeKind.Function) &&
                (spelling == b"test" || spelling == b"bench" || spelling == b"ignore" || spelling == b"should_panic" ||
                 spelling == b"inline" || spelling == b"naked" || spelling == b"cold" || spelling == b"link_section" ||
                 spelling == b"used") {
                continue
            }
            if item.kind.is(NodeKind.MacroInvocation) &&
                nylon_syntax.assembly.candidate(bytes, parsed, item).is_present() &&
                (spelling == b"link_section" || spelling == b"used" || spelling == b"doc" || spelling == b"allow" ||
                 spelling == b"warn" || spelling == b"deny" || spelling == b"forbid" || spelling == b"expect") {
                continue
            }
            if (item.kind.is(NodeKind.Product) || item.kind.is(NodeKind.Enumeration) || item.kind.is(NodeKind.Union)) &&
                (spelling == b"layout" || spelling == b"align" || spelling == b"packed" || spelling == b"nonexhaustive") {
                continue
            }
            if spelling == b"doc" || spelling == b"allow" || spelling == b"warn" || spelling == b"deny" ||
                spelling == b"forbid" || spelling == b"expect" || spelling == b"deprecated" || spelling == b"must_use" {
                continue
            }
            if item.kind.is(NodeKind.Foreign) && (spelling == b"export_name" || spelling == b"link_name" || spelling == b"naked") {
                continue
            }
            if item.kind.is(NodeKind.Extension) && spelling == b"fallback" {
                continue
            }
            if unsupported_attribute.is_none() { unsupported_attribute = present(attribute.span) }
        }
        if let present(span) = unsupported_attribute { throw unsupported_reason(span, CheckReason.UnsupportedItemAttribute) }
        if item.kind.is(NodeKind.Product) && offset > 0u32 {
            try check_packed_pinned_product(bytes, parsed, item, offset)
        }
        if let present(span) = tracking {
            if item.kind.is(NodeKind.Foreign) { throw tracking_requires_native(span) }
            if !item.kind.is(NodeKind.Function) {
                throw CheckError(CheckPhase.Feature, span, "attribute 'track_caller' requires its implementation")
            }
        }
    }
    items
}

fn validate_nested_cfg(read bytes: [u8], read parsed: Parsed, root: NodeId,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target): Unit throws CheckError {
    var pending = List<NodeId>()
    pending.push(root)
    while let present(id) = pending.pop() {
        let item = node(parsed, id)
        if item.kind.is(NodeKind.Attribute) {
            let ident = node(parsed, child(parsed, item, 0u32))
            if read bytes[ident.span.begin as usize..ident.span.end as usize] == b"cfg" {
                let _ = try cfg_attribute(bytes, parsed, item, features, debug_assertions, target)
            }
        } else {
            for i in item.children.begin..item.children.end {
                let child_id = parsed.children[i as usize]
                pending.push(child_id)
            }
        }
    }
}

// The attribute names the seed's expansion accepts (bootstrap/expansion/cfg.cpp knownAttribute).
fn known_attribute(read spelling: [u8]): bool {
    let name = read spelling[..]
    name == b"cfg" || name == b"derive" || name == b"layout" || name == b"align" || name == b"packed" ||
    name == b"export_name" || name == b"link_name" || name == b"link" || name == b"link_section" || name == b"used" ||
    name == b"target_feature" || name == b"naked" || name == b"fast_math" || name == b"pinned" ||
    name == b"nonexhaustive" || name == b"inline" || name == b"cold" || name == b"deprecated" || name == b"must_use" ||
    name == b"track_caller" || name == b"test" || name == b"ignore" || name == b"should_panic" ||
    name == b"global_allocator" || name == b"panic_handler" || name == b"no_std" || name == b"no_main" ||
    name == b"doc" || name == b"allow" || name == b"warn" || name == b"deny" || name == b"forbid" ||
    name == b"expect" || name == b"bench" || name == b"fallback"
}

// @fast_math(relaxation, ...), checked as the seed's floatingPolicy does. Relaxations only permit
// the optimizer to change results, so code generated without them stays correct.
fn fast_math_attribute(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode): Unit throws CheckError {
    var tokens = List<Span>()
    if attribute.children.end - attribute.children.begin == 2u32 {
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        for index in (arguments.tokens.begin + 1u32)..(arguments.tokens.end - 1u32) {
            let token = parsed.tokens[index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            tokens.push(token.span)
        }
    }
    if tokens.is_empty() || tokens.len() % 2usize == 0usize {
        throw CheckError(CheckPhase.Attribute, attribute.span, "fast_math requires a comma-separated list of relaxations")
    }
    var seen = List<List<u8>>()
    for position in 0usize..tokens.len() {
        let span = tokens[position]
        let text = read bytes[span.begin as usize..span.end as usize]
        if position % 2usize == 1usize {
            if text != b"," { throw CheckError(CheckPhase.Attribute, span, "expected ',' between floating relaxations") }
            continue
        }
        for previous in seen.as_slice() {
            if previous.as_slice() == text { throw CheckError(CheckPhase.Attribute, span, "duplicate floating relaxation") }
        }
        seen.push(text.to_vec())
        if text != b"reassociate" && text != b"contract" && text != b"no_nans" && text != b"no_infinities" &&
            text != b"no_signed_zeros" && text != b"reciprocal" && text != b"approximate_functions" {
            throw CheckError(CheckPhase.Attribute, span, "unknown floating relaxation")
        }
    }
}

pub fn recognized_target_feature(read spelling: [u8]): bool {
    let name = read spelling[..]
    name == b"sse" || name == b"sse2" || name == b"sse3" || name == b"ssse3" ||
    name == b"sse4.1" || name == b"sse4.2" || name == b"avx" || name == b"avx2" ||
    name == b"fma" || name == b"aes" || name == b"pclmulqdq" || name == b"popcnt" ||
    name == b"bmi1" || name == b"bmi2" || name == b"lzcnt" || name == b"avx512f" ||
    name == b"avx512bw" || name == b"avx512vl" || name == b"avx512dq" || name == b"avx512cd" ||
    name == b"neon" || name == b"sha2" || name == b"crc" || name == b"lse" ||
    name == b"fp16" || name == b"dotprod" || name == b"rdm"
}

pub fn baseline_target_feature(read spelling: [u8]): bool {
    let name = read spelling[..]
    name == b"sse" || name == b"sse2" || name == b"neon"
}

pub fn function_target_features(read bytes: [u8], read parsed: Parsed, declaration: SyntaxNode): List<List<u8>> {
    var result = List<List<u8>>()
    let count = declaration.children.end - declaration.children.begin
    var offset = 0u32
    while offset < count {
        let attribute = node(parsed, child(parsed, declaration, offset))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == b"target_feature" &&
            attribute.children.end - attribute.children.begin == 2u32 {
            let arguments = node(parsed, child(parsed, attribute, 1u32))
            for index in (arguments.tokens.begin + 1u32)..(arguments.tokens.end - 1u32) {
                let token = parsed.tokens[index as usize]
                if token.kind.is(Kind.Text) && token.span.end - token.span.begin >= 2u32 {
                    result.push(bytes[token.span.begin as usize + 1usize..token.span.end as usize - 1usize].to_vec())
                }
            }
        }
        offset += 1u32
    }
    result
}

pub fn item_keyword_span(read parsed: Parsed, item: SyntaxNode, attribute_count: u32): Span {
    if attribute_count == 0u32 { return item.span }
    let last_attr = node(parsed, child(parsed, item, attribute_count - 1u32))
    var ti = last_attr.tokens.end
    while ti < item.tokens.end {
        let tok = parsed.tokens[ti as usize]
        if !tok.kind.is(Kind.Space) && !tok.kind.is(Kind.Comment) && !tok.kind.is(Kind.Newline) {
            return Span(item.span.source, tok.span.begin, item.span.end)
        }
        ti += 1u32
    }
    item.span
}

fn target_feature_attribute(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode): Unit throws CheckError {
    var tokens = List<u32>()
    if attribute.children.end - attribute.children.begin == 2u32 {
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        for index in (arguments.tokens.begin + 1u32)..(arguments.tokens.end - 1u32) {
            let token = parsed.tokens[index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            tokens.push(index)
        }
    }
    if tokens.is_empty() || tokens.len() % 2usize == 0usize {
        throw CheckError(CheckPhase.Attribute, attribute.span, "target_feature requires a list of recognized feature strings")
    }
    var seen = List<List<u8>>()
    for position in 0usize..tokens.len() {
        let token = parsed.tokens[tokens[position] as usize]
        let text = read bytes[token.span.begin as usize..token.span.end as usize]
        if position % 2usize == 1usize {
            if text != b"," { throw CheckError(CheckPhase.Attribute, token.span, "expected feature separator") }
            continue
        }
        if !token.kind.is(Kind.Text) || token.span.end - token.span.begin < 2u32 {
            throw CheckError(CheckPhase.Feature, token.span, "unknown target feature")
        }
        let feature = read bytes[token.span.begin as usize + 1usize..token.span.end as usize - 1usize]
        if !recognized_target_feature(feature) {
            throw CheckError(CheckPhase.Feature, token.span, "unknown target feature")
        }
        for previous in seen.as_slice() {
            if previous.as_slice() == feature {
                throw CheckError(CheckPhase.Attribute, token.span, "duplicate target feature")
            }
        }
        seen.push(feature.to_vec())
    }
}

fn check_packed_pinned_product(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, offset: u32): Unit throws CheckError {
    var packed = false
    for ai in 0u32..offset {
        let attr = node(parsed, child(parsed, item, ai))
        let ident = node(parsed, child(parsed, attr, 0u32))
        if read bytes[ident.span.begin as usize..ident.span.end as usize] == b"packed" {
            packed = true
            break
        }
    }
    if !packed { return }
    let count = item.children.end - item.children.begin
    if count == 0u32 { return }
    let members = node(parsed, child(parsed, item, count - 1u32))
    if !members.kind.is(NodeKind.Members) { return }
    for pos in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[pos as usize])
        for mi in member.children.begin..member.children.end {
            let ch = node(parsed, parsed.children[mi as usize])
            if !ch.kind.is(NodeKind.Attribute) { break }
            let ident = node(parsed, child(parsed, ch, 0u32))
            if read bytes[ident.span.begin as usize..ident.span.end as usize] == b"pinned" {
                throw CheckError(CheckPhase.Attribute, item_keyword_span(parsed, item, offset),
                    "an unaligned packed field cannot be structurally pinned")
            }
        }
    }
}

fn test_attribute_text(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode,
    panic_attribute: bool): List<u8> throws CheckError {
    if attribute.children.end - attribute.children.begin == 1u32 { return List<u8>() }
    let arguments = node(parsed, child(parsed, attribute, 1u32))
    var text: Span? = none
    for index in (arguments.tokens.begin + 1u32)..(arguments.tokens.end - 1u32) {
        let token = parsed.tokens[index as usize]
        if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
        if text.is_present() || !token.kind.is(Kind.Text) || token.span.end - token.span.begin < 2u32 {
            if panic_attribute {
                throw CheckError(CheckPhase.Attribute, attribute.span, "attribute '@should_panic' takes at most one constant text argument")
            }
            throw CheckError(CheckPhase.Attribute, attribute.span, "attribute '@ignore' takes at most one constant text argument")
        }
        text = present(token.span)
    }
    if let present(span) = text {
        return bytes[span.begin as usize + 1usize..span.end as usize - 1usize].to_vec()
    }
    List<u8>()
}

pub fn prepare_test_functions(mut sources: List<SourceModule>, package_index: usize,
    original_entry_end: u32? = none): List<TestFunction> throws CheckError {
    let replace_main = original_entry_end.is_none()
    let cutoff = original_entry_end.or(0u32)
    var module_names = Map<usize, List<u8>>()
    for owner in 0usize..sources.len() {
        if sources[owner].package_index != package_index { continue }
        var names = sources[owner].modules.keys()
        while let present(spelling) = names.next() {
            let link = sources[owner].modules.get(spelling).or_panic()
            let _ = module_names.insert(link.index, spelling.as_slice().to_vec())
        }
    }
    var selected = List<(usize, List<ActiveItem>)>()
    var tests = List<TestFunction>()
    var test_modules = Set<usize>()
    for owner in 0usize..sources.len() {
        if sources[owner].package_index != package_index { continue }
        let source = source_file(sources, owner)
        let bytes = source.bytes.as_slice()
        let parsed = read source.syntax
        let root = sources[owner].parent.is_none()
        let original = read sources[owner].items
        var items = with_capacity<ActiveItem>(original.len())
        for declaration in original.as_slice() {
            let item = node(parsed, declaration.id)
            if !item.kind.is(NodeKind.Function) || (!root && declaration.offset == 0u32) {
                items.push(declaration)
                continue
            }
            var marker: bool? = none
            var ignored: List<u8>? = none
            var should_panic: List<u8>? = none
            for index in 0u32..declaration.offset {
                let attribute = node(parsed, child(parsed, item, index))
                let identifier = node(parsed, child(parsed, attribute, 0u32)).span
                let spelling = read bytes[identifier.begin as usize..identifier.end as usize]
                if spelling == b"test" || spelling == b"bench" {
                    if marker.is_present() {
                        throw CheckError(CheckPhase.Attribute, attribute.span, "a function is either '@test' or '@bench', once")
                    }
                    marker = present(spelling == b"bench")
                } else if spelling == b"ignore" {
                    ignored = present(try test_attribute_text(bytes, parsed, attribute, false))
                } else if spelling == b"should_panic" {
                    should_panic = present(try test_attribute_text(bytes, parsed, attribute, true))
                }
            }
            var offset = declaration.offset
            while true {
                let part = node(parsed, child(parsed, item, offset))
                if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Modifier) { break }
                offset += 1u32
            }
            let identifier = node(parsed, child(parsed, item, offset))
            let spelling = try name(bytes, parsed, identifier)
            let active = if let present(bench) = marker {
                let parameters = node(parsed, child(parsed, item, offset + 1u32))
                let next = node(parsed, child(parsed, item, offset + 2u32))
                let unit = next.kind.is(NodeKind.Block) || next.kind.is(NodeKind.TypeEffect) ||
                    (next.kind.is(NodeKind.TypeName) && read bytes[next.span.begin as usize..next.span.end as usize] == b"Unit") ||
                    (next.kind.is(NodeKind.TypeTuple) && next.children.begin == next.children.end)
                if !parameters.kind.is(NodeKind.Parameters) || parameters.children.begin != parameters.children.end || (!unit && !bench) {
                    throw CheckError(CheckPhase.Attribute, item.span,
                        "'@test' and '@bench' functions are plain functions without parameters or generics; a '@test' function has no result other than Unit")
                }
                if bench && should_panic.is_present() {
                    throw CheckError(CheckPhase.Attribute, item.span, "'@should_panic' applies to '@test' functions")
                }
                var fallible = false
                for position in (item.children.begin + offset + 2u32)..item.children.end {
                    if node(parsed, parsed.children[position as usize]).kind.is(NodeKind.TypeEffect) { fallible = true; break }
                }
                var path = List<List<u8>>()
                path.push(spelling.as_slice().to_vec())
                var scope = owner
                while let present(parent) = sources[scope].parent {
                    path.push(module_names.get(scope).or_panic().as_slice().to_vec())
                    let _ = test_modules.insert(scope)
                    scope = parent
                }
                path.reverse()
                let ignored_flag = ignored.is_present()
                let panic_flag = should_panic.is_present()
                tests.push(TestFunction(take path, item.span, bench, ignored_flag, panic_flag, fallible,
                    (take ignored).or(List<u8>()), (take should_panic).or(List<u8>())))
                ActiveItem(declaration.id, declaration.offset, true)
            } else {
                if ignored.is_present() || should_panic.is_present() {
                    throw CheckError(CheckPhase.Attribute, item.span, "'@ignore' and '@should_panic' need '@test' or '@bench' on the same function")
                }
                declaration
            }
            if root && spelling.as_slice() == b"main" && (replace_main || item.span.begin < cutoff) { continue }
            items.push(active)
        }
        selected.push((owner, take items))
    }
    for scope in 0usize..sources.len() {
        if !test_modules.contains(scope) { continue }
        let parent_link = sources[scope].parent
        let parent = parent_link.or_panic()
        let spelling = module_names.remove(scope).or_panic()
        let _ = sources[parent].modules.insert(take spelling, ModuleLink(scope, ModuleVisibility.Internal))
    }
    for entry in take selected {
        let (owner, items) = take entry
        sources[owner].items = take items
    }
    tests
}

internal fn cfg_attribute(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode,
    read features: List<String>, debug_assertions: bool, target: nylon_types.target.Target = nylon_types.target.hosted_target()): bool throws CheckError {
    if attribute.children.end - attribute.children.begin != 2u32 {
        throw CheckError(CheckPhase.Attribute, attribute.span, "cfg requires one predicate")
    }
    let arguments = node(parsed, child(parsed, attribute, 1))
    if !arguments.kind.is(NodeKind.TokenTree) {
        throw CheckError(CheckPhase.Attribute, attribute.span, "cfg requires one predicate")
    }
    let tokens = read parsed.tokens.as_slice()[arguments.tokens.begin as usize..arguments.tokens.end as usize]
    try cfg.included(bytes, tokens, features, debug_assertions, attribute.span, target)
}

internal fn module_declaration(read source: SourceFile, item: SyntaxNode, offset: u32): ModuleDeclaration throws CheckError {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let first = node(parsed, child(parsed, item, offset))
    let has_visibility = first.kind.is(NodeKind.Visibility)
    let visibility = if !has_visibility { ModuleVisibility.Private } else {
        let token = parsed.tokens[first.tokens.begin as usize]
        if read bytes[token.span.begin as usize..token.span.end as usize] == b"internal" { ModuleVisibility.Internal }
        else if read bytes[first.span.begin as usize..first.span.end as usize] == b"pub" { ModuleVisibility.Public }
        else { ModuleVisibility.Parent }
    }
    let name_offset = offset + if has_visibility { 1u32 } else { 0u32 }
    let count = item.children.end - item.children.begin
    let body = if count == name_offset + 2u32 {
        let id = child(parsed, item, name_offset + 1u32)
        if !node(parsed, id).kind.is(NodeKind.ModuleBody) { throw unsupported_reason(item.span, CheckReason.UnsupportedModuleDeclaration) }
        present(id)
    } else {
        if count != name_offset + 1u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedModuleDeclaration) }
        none
    }
    let identifier = node(parsed, child(parsed, item, name_offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(item.span, CheckReason.UnsupportedModuleDeclaration) }
    ModuleDeclaration(try name(bytes, parsed, identifier), item.span, visibility, body)
}

pub fn imported_module_candidates(read sources: List<SourceModule>, owner: usize): List<(usize, List<u8>, Span)> {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var result = List<(usize, List<u8>, Span)>()
    for declaration in sources[owner].items.as_slice() {
        let item = node(parsed, declaration.id)
        if !item.kind.is(NodeKind.Import) { continue }
        let first = node(parsed, child(parsed, item, declaration.offset))
        let offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
        if item.children.end - item.children.begin <= offset { continue }
        let path = node(parsed, child(parsed, item, offset))
        if !path.kind.is(NodeKind.ImportPath) || path.children.begin == path.children.end { continue }
        var target = owner
        var pos = 0u32
        let path_len = path.children.end - path.children.begin
        while pos < path_len {
            let seg = node(parsed, child(parsed, path, pos))
            let success(spelling) = take capture name(bytes, parsed, seg) else { break }
            let word = spelling.as_slice()
            if word == b"self" {
                pos += 1u32
                continue
            }
            if word == b"super" {
                let present(parent) = sources[target].parent else { break }
                target = parent
                pos += 1u32
                continue
            }
            if word == b"core" || word == b"alloc" || word == b"std" { break }
            result.push((target, take spelling, seg.span))
            break
        }
    }
    result
}

pub fn module_declarations(read sources: List<SourceModule>, owner: usize): List<ModuleDeclaration> throws CheckError {
    let source = source_file(sources, owner)
    var result = List<ModuleDeclaration>()
    for declaration in sources[owner].items.as_slice() {
        let item = node(source.syntax, declaration.id)
        if item.kind.is(NodeKind.ModuleDeclaration) {
            let nested = try module_declaration(source, item, declaration.offset)
            if let ModuleVisibility.Parent = nested.visibility, sources[owner].parent.is_none() {
                throw CheckError(CheckPhase.Name, nested.span, "'pub parent' needs a parent module; the package root has none")
            }
            result.push(take nested)
        }
    }
    result
}

pub fn refresh_inline_items(mut sources: List<SourceModule>, file: usize, read features: List<String>,
    debug_assertions: bool): Unit throws CheckError {
    var pending = List<usize>()
    let root = file
    pending.push(root)
    while let present(owner) = pending.pop() {
        let declarations = try module_declarations(sources, owner)
        for declaration in take declarations {
            let present(body) = declaration.body else { continue }
            let present(link) = declared_module(sources, owner, declaration.name) else { throw unsupported_reason(declaration.span, CheckReason.UnsupportedInlineModule) }
            if sources[link.index].file != file { throw unsupported_reason(declaration.span, CheckReason.UnsupportedInlineModule) }
            let source = source_file(sources, file)
            let items = try active_items(source.bytes.as_slice(), source.syntax, features, debug_assertions, present(body), sources[owner].target_facts())
            sources[link.index].items = take items
            pending.push(link.index)
        }
    }
}

pub fn library_references(read source: SourceFile, read items: List<ActiveItem>): List<(LibraryRoot, Span)> {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var references = List<(LibraryRoot, Span)>()
    var seen = 0u32
    for declaration in items.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.MacroDefinition) || item.kind.is(NodeKind.ModuleDeclaration) { continue }
        let core_bit = 1u32 << (LibraryRoot.Core as u32)
        if (seen & core_bit) == 0u32 {
            for offset in 0u32..declaration.offset {
                let attribute = node(parsed, child(parsed, item, offset))
                let id = node(parsed, child(parsed, attribute, 0u32)).span
                if read bytes[id.begin as usize..id.end as usize] == b"derive" {
                    references.push((LibraryRoot.Core, id))
                    seen |= core_bit
                    break
                }
            }
        }
        if item.kind.is(NodeKind.Import) {
            let first = node(parsed, child(parsed, item, declaration.offset))
            let offset = declaration.offset + if first.kind.is(NodeKind.Visibility) { 1u32 } else { 0u32 }
            let path = node(parsed, child(parsed, item, offset))
            if !path.kind.is(NodeKind.ImportPath) { continue }
            let head = node(parsed, child(parsed, path, 0))
            let token = parsed.tokens[head.tokens.begin as usize]
            if let present(root) = token_library_root(bytes, token.kind, token.span) {
                let bit = 1u32 << (root as u32)
                if (seen & bit) == 0u32 { references.push((root, head.span)); seen |= bit }
            }
            continue
        }
        let start = if declaration.offset == 0u32 { item.tokens.begin }
            else { node(parsed, child(parsed, item, declaration.offset - 1u32)).tokens.end }
        var previous: LibraryRoot? = none
        var previous_span = item.span
        var dotted = false
        for index in start..item.tokens.end {
            let token = parsed.tokens[index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            let dot = token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"."
            // Owner types (`heap T`, `shared T`, `weak T`, `local shared T`) name alloc products
            // (bootstrap/resolution/load.cpp), so an unqualified owner keyword mounts alloc.
            if !dotted && token.kind.is(Kind.Word) {
                let word = read bytes[token.span.begin as usize..token.span.end as usize]
                let alloc_bit = 1u32 << (LibraryRoot.Alloc as u32)
                if (seen & alloc_bit) == 0u32 && (word == b"heap" || word == b"shared" || word == b"weak" || word == b"local") {
                    references.push((LibraryRoot.Alloc, token.span))
                    seen |= alloc_bit
                }
            }
            if dot {
                if let present(root) = previous {
                    let bit = 1u32 << (root as u32)
                    if (seen & bit) == 0u32 { references.push((root, previous_span)); seen |= bit }
                }
            }
            previous = if dotted { none } else { token_library_root(bytes, token.kind, token.span) }
            previous_span = token.span
            dotted = dot
        }
    }
    references
}

fn token_library_root(read bytes: [u8], kind: Kind, span: Span): LibraryRoot? {
    if kind.is(Kind.Word) {
        library_root(read bytes[span.begin as usize..span.end as usize])
    } else if kind.is(Kind.QuotedWord) {
        library_root(read bytes[span.begin as usize + 1usize..span.end as usize - 1usize])
    } else { none }
}
