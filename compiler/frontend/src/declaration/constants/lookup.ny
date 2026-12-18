import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ Scalar }
import super.super.super.{ source_file, CheckError, CheckReason, Constant, SourceModule, child, integer_type, name, node, unsupported_reason }
import super.super.super.types.nominal_types.layout_representation
import super.super.declaration_syntax.enum_discriminant
import super.{ EvalValue }

fn find_const_fn_in_scope(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Function) { continue }
        var offset = decl.offset
        let count = item.children.end - item.children.begin
        var is_const = false
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) { offset += 1u32; continue }
            if part.kind.is(NodeKind.Modifier) {
                if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                offset += 1u32
                continue
            }
            break
        }
        if !is_const || offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == fn_name {
            return present((scope, item))
        }
    }
    none
}

pub parent fn find_const_fn(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    if let present(found) = try find_const_fn_in_scope(sources, scope, fn_name) { return present(found) }
    if let present((target, spelling)) = try find_imported_name(sources, scope, fn_name, NodeKind.Function, 0usize) {
        return try find_const_fn_in_scope(sources, target, spelling.as_slice())
    }
    none
}

fn find_local_const(read sources: List<SourceModule>, read declarations: List<Constant>, scope: usize, read spelling: [u8]): usize? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var target_init: u32? = none
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Constant) { continue }
        let first = node(parsed, child(parsed, item, decl.offset))
        let offset = decl.offset + (first.kind.is(NodeKind.Visibility) as u32)
        if item.children.end - item.children.begin >= offset + 3u32 {
            let id_node = node(parsed, child(parsed, item, offset))
            if let success(sp) = capture name(bytes, parsed, id_node), sp.as_slice() == spelling {
                target_init = present(child(parsed, item, offset + 2u32).index)
                break
            }
        }
    }
    let present(init_index) = target_init else { return none }
    for pos in 0usize..declarations.len() {
        if declarations[pos].module_index == scope && declarations[pos].initializer.index == init_index {
            return present(pos)
        }
    }
    none
}

pub parent fn find_const_in_scope(read sources: List<SourceModule>, read declarations: List<Constant>, scope: usize, read spelling: [u8]): usize? throws CheckError {
    if let present(found) = try find_local_const(sources, declarations, scope, spelling) { return present(found) }
    if let present((target, actual)) = try find_imported_name(sources, scope, spelling, NodeKind.Constant, 0usize) {
        return try find_local_const(sources, declarations, target, actual.as_slice())
    }
    none
}

fn find_non_const_fn_in_scope(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): bool throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Function) { continue }
        var offset = decl.offset
        let count = item.children.end - item.children.begin
        var is_const = false
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) { offset += 1u32; continue }
            if part.kind.is(NodeKind.Modifier) {
                if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                offset += 1u32
                continue
            }
            break
        }
        if is_const || offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = take capture name(bytes, parsed, id_node),
            sp.as_slice() == fn_name {
            return true
        }
    }
    false
}

pub parent fn find_non_const_fn(read sources: List<SourceModule>, scope: usize, read fn_name: [u8]): bool throws CheckError {
    if try find_non_const_fn_in_scope(sources, scope, fn_name) { return true }
    if let present((target, spelling)) = try find_imported_name(sources, scope, fn_name, NodeKind.Function, 0usize) {
        return try find_non_const_fn_in_scope(sources, target, spelling.as_slice())
    }
    false
}

fn local_product_field_names(read sources: List<SourceModule>, scope: usize, read prod_name: [u8]): (List<List<u8>>, (usize, NodeId)?)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Product) { continue }
        let count = item.children.end - item.children.begin
        var offset = decl.offset
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) || part.kind.is(NodeKind.Modifier) { offset += 1u32 } else { break }
        }
        if offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == prod_name {
            var fields = List<List<u8>>()
            var drop_info: (usize, NodeId)? = none
            var fi = offset + 1u32
            if fi < count && node(parsed, child(parsed, item, fi)).kind.is(NodeKind.GenericParameters) { fi += 1u32 }
            if fi < count {
                let members = node(parsed, child(parsed, item, fi))
                if members.kind.is(NodeKind.Members) {
                    for mi in members.children.begin..members.children.end {
                        let fn_node = node(parsed, parsed.children[mi as usize])
                        if fn_node.kind.is(NodeKind.FieldDeclaration) {
                            var f_off = 0u32
                            let f_cnt = fn_node.children.end - fn_node.children.begin
                            while f_off < f_cnt {
                                let field_part = node(parsed, child(parsed, fn_node, f_off))
                                if !field_part.kind.is(NodeKind.Visibility) && !field_part.kind.is(NodeKind.Attribute) { break }
                                f_off += 1u32
                            }
                            if f_off < f_cnt {
                                fields.push(try name(bytes, parsed, node(parsed, child(parsed, fn_node, f_off))))
                            }
                        } else if fn_node.kind.is(NodeKind.Destructor) && fn_node.children.end > fn_node.children.begin {
                            let body_id = parsed.children[(fn_node.children.end - 1u32) as usize]
                            drop_info = present((scope, body_id))
                        }
                    }
                }
            }
            return present((take fields, drop_info))
        }
    }
    none
}

pub parent fn find_product_field_names(read sources: List<SourceModule>, scope: usize, read prod_name: [u8]): (List<List<u8>>, (usize, NodeId)?)? throws CheckError {
    match take try local_product_field_names(sources, scope, prod_name) {
        present(found) => { return present(take found) },
        none => {}
    }
    if let present((target, spelling)) = try find_imported_name(sources, scope, prod_name, NodeKind.Product, 0usize) {
        return try local_product_field_names(sources, target, spelling.as_slice())
    }
    none
}

fn local_declaration_name(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind): bool throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for declaration in sources[scope].items.as_slice() {
        let item = node(parsed, declaration.id)
        if !item.kind.is(kind) { continue }
        var offset = declaration.offset
        let count = item.children.end - item.children.begin
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Modifier) &&
                !part.kind.is(NodeKind.Attribute) { break }
            offset += 1u32
        }
        if offset < count && (try name(bytes, parsed, node(parsed, child(parsed, item, offset)))).as_slice() == spelling { return true }
    }
    false
}

fn import_path_scope(read sources: List<SourceModule>, scope: usize, read parsed: Parsed, read bytes: [u8],
    path: SyntaxNode, end: u32): usize? throws CheckError {
    var current = scope
    for position in path.children.begin..end {
        let segment = node(parsed, parsed.children[position as usize])
        let spelling = try name(bytes, parsed, segment)
        if position == path.children.begin && spelling.as_slice() == b"main" {
            while let present(parent) = sources[current].parent { current = parent }
            continue
        }
        let present(next) = resolve_module_step(sources, current, spelling.as_slice()) else { return none }
        current = next
    }
    present(current)
}

fn imported_selector(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind,
    depth: usize): (usize, List<u8>)? throws CheckError {
    if try local_declaration_name(sources, scope, spelling, kind) { return present((scope, spelling.to_vec())) }
    if depth < 16usize { return try find_imported_name(sources, scope, spelling, kind, depth + 1usize) }
    none
}

// Const fn bodies are interpreted from syntax, without the checked bindings of a declaration initializer.
fn find_imported_name(read sources: List<SourceModule>, scope: usize, read spelling: [u8], kind: NodeKind,
    depth: usize): (usize, List<u8>)? throws CheckError {
    if depth >= 16usize { return none }
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for declaration in sources[scope].items.as_slice() {
        let item = node(parsed, declaration.id)
        if !item.kind.is(NodeKind.Import) { continue }
        let first = node(parsed, child(parsed, item, declaration.offset))
        let offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
        let path = node(parsed, child(parsed, item, offset))
        let count = item.children.end - item.children.begin
        let selection = if count > offset + 1u32 {
            present(node(parsed, child(parsed, item, offset + 1u32)))
        } else { none }
        if let present(group) = selection, group.kind.is(NodeKind.ImportGroup) {
            let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, path.children.end) else { continue }
            for position in group.children.begin..group.children.end {
                let entry = node(parsed, parsed.children[position as usize])
                let original = try name(bytes, parsed, node(parsed, child(parsed, entry, 0u32)))
                let import_alias = if entry.children.end - entry.children.begin == 2u32 {
                    try name(bytes, parsed, node(parsed, child(parsed, node(parsed, child(parsed, entry, 1u32)), 0u32)))
                } else { original.as_slice().to_vec() }
                if import_alias.as_slice() == spelling {
                    match take try imported_selector(sources, target, original.as_slice(), kind, depth) {
                        present(found) => { return present(take found) },
                        none => {}
                    }
                }
            }
            continue
        }
        if let present(glob) = selection, glob.kind.is(NodeKind.ImportGlob) {
            let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, path.children.end) else { continue }
            match take try imported_selector(sources, target, spelling, kind, depth) {
                present(found) => { return present(take found) },
                none => {}
            }
            continue
        }
        if path.children.begin == path.children.end { continue }
        let end = path.children.end - 1u32
        let present(target) = try import_path_scope(sources, scope, parsed, bytes, path, end) else { continue }
        let original = try name(bytes, parsed, node(parsed, parsed.children[end as usize]))
        let import_alias = if let present(renamed) = selection {
            try name(bytes, parsed, node(parsed, child(parsed, renamed, 0u32)))
        } else { original.as_slice().to_vec() }
        if import_alias.as_slice() == spelling {
            match take try imported_selector(sources, target, original.as_slice(), kind, depth) {
                present(found) => { return present(take found) },
                none => {}
            }
        }
    }
    none
}

pub parent fn find_enum_variant(read sources: List<SourceModule>, scope: usize, read enum_name: [u8], read var_name: [u8]): u128? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let item = node(parsed, decl.id)
        if !item.kind.is(NodeKind.Enumeration) { continue }
        let count = item.children.end - item.children.begin
        var offset = decl.offset
        while offset < count {
            let part = node(parsed, child(parsed, item, offset))
            if part.kind.is(NodeKind.Visibility) || part.kind.is(NodeKind.Modifier) { offset += 1u32 } else { break }
        }
        if offset >= count { continue }
        let id_node = node(parsed, child(parsed, item, offset))
        if id_node.kind.is(NodeKind.Name),
            let success(sp) = capture name(bytes, parsed, id_node),
            sp.as_slice() == enum_name {
            let explicit = try layout_representation(bytes, parsed, item, decl.offset)
            let tag = if let present(span) = explicit {
                let present(t) = integer_type(read bytes[span.begin as usize..span.end as usize]) else { throw unsupported_reason(span, CheckReason.UnsupportedIntegerLiteral) }
                t
            } else { Scalar.I32 }
            let mask = tag.integer_mask()
            let maximum = if tag.is_signed() { mask >> 1u32 } else { mask }
            var vi = offset + 1u32
            if vi < count && node(parsed, child(parsed, item, vi)).kind.is(NodeKind.GenericParameters) { vi += 1u32 }
            var ordinal = 0u128
            while vi < count {
                let vnode = node(parsed, child(parsed, item, vi))
                if vnode.kind.is(NodeKind.VariantDeclaration) {
                    let vcount = vnode.children.end - vnode.children.begin
                    if vcount >= 2u32 {
                        let last = node(parsed, child(parsed, vnode, vcount - 1u32))
                        if last.kind.is(NodeKind.DefaultValue), last.children.end > last.children.begin {
                            let disc_node = node(parsed, child(parsed, last, 0u32))
                            ordinal = try enum_discriminant(bytes, parsed, disc_node, tag, maximum, mask)
                        }
                    }
                    let v_id = node(parsed, child(parsed, vnode, 0u32))
                    if let success(vsp) = capture name(bytes, parsed, v_id), vsp.as_slice() == var_name {
                        return present(ordinal)
                    }
                    ordinal = (ordinal + 1u128) & mask
                }
                vi += 1u32
            }
        }
    }
    none
}

fn find_extend_const_fn_in_module(read sources: List<SourceModule>, scope: usize,
    read type_name: [u8], read iface_name: [u8], read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for decl in sources[scope].items.as_slice() {
        let ext = node(parsed, decl.id)
        if !ext.kind.is(NodeKind.Extension) || ext.children.end <= ext.children.begin { continue }
        let ext_cnt = ext.children.end - ext.children.begin
        var t_off = decl.offset
        if t_off < ext_cnt && node(parsed, child(parsed, ext, t_off)).kind.is(NodeKind.GenericParameters) {
            t_off += 1u32
        }
        if t_off + 1u32 >= ext_cnt { continue }
        let ext_target = node(parsed, child(parsed, ext, t_off))
        let target_head = if (ext_target.kind.is(NodeKind.TypeApply) || ext_target.kind.is(NodeKind.GenericApply)) &&
            ext_target.children.end > ext_target.children.begin {
            node(parsed, child(parsed, ext_target, 0u32))
        } else { ext_target }
        let target_sp = read bytes[target_head.span.begin as usize..target_head.span.end as usize]
        if target_sp != type_name { continue }
        if iface_name.len() != 0usize {
            if t_off + 2u32 >= ext_cnt { continue }
            let iface_node = node(parsed, child(parsed, ext, t_off + 1u32))
            let iface_head = if (iface_node.kind.is(NodeKind.TypeApply) || iface_node.kind.is(NodeKind.GenericApply)) &&
                iface_node.children.end > iface_node.children.begin {
                node(parsed, child(parsed, iface_node, 0u32))
            } else { iface_node }
            let iface_sp = read bytes[iface_head.span.begin as usize..iface_head.span.end as usize]
            if iface_sp != iface_name { continue }
        }
        let members = node(parsed, parsed.children[(ext.children.end - 1u32) as usize])
        for mp in members.children.begin..members.children.end {
            let mnode = node(parsed, parsed.children[mp as usize])
            if !mnode.kind.is(NodeKind.Function) { continue }
            let mcnt = mnode.children.end - mnode.children.begin
            var mo = 0u32
            var is_const = false
            while mo < mcnt {
                let part = node(parsed, child(parsed, mnode, mo))
                if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { mo += 1u32; continue }
                if part.kind.is(NodeKind.Modifier) {
                    if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { is_const = true }
                    mo += 1u32
                    continue
                }
                break
            }
            if !is_const || mo >= mcnt { continue }
            let id_node = node(parsed, child(parsed, mnode, mo))
            if id_node.kind.is(NodeKind.Name),
                let success(sp) = capture name(bytes, parsed, id_node),
                sp.as_slice() == fn_name {
                return present((scope, mnode))
            }
        }
    }
    none
}

pub parent fn find_extend_const_fn(read sources: List<SourceModule>, scope: usize,
    read type_name: [u8], read iface_name: [u8], read fn_name: [u8]): (usize, SyntaxNode)? throws CheckError {
    if let present(found) = try find_extend_const_fn_in_module(sources, scope, type_name, iface_name, fn_name) {
        return present(found)
    }
    for m in 0usize..sources.len() {
        if m == scope { continue }
        if let present(found) = try find_extend_const_fn_in_module(sources, m, type_name, iface_name, fn_name) {
            return present(found)
        }
    }
    none
}

pub parent fn resolve_module_step(read sources: List<SourceModule>, scope: usize, read seg: [u8]): usize? {
    if read seg == b"self" { return present(scope) }
    if read seg == b"super" { return sources[scope].parent }
    if let present(link) = sources[scope].modules.get(seg.to_vec()) { return present((*link).index) }
    let probe: List<u8>? = if read seg == b"core" { present(b"panic".to_vec()) }
        else if read seg == b"std" { present(b"time".to_vec()) }
        else if read seg == b"alloc" { present(b"vec".to_vec()) }
        else { none }
    if let present(sub) = probe {
        for i in 0usize..sources.len() {
            if sources[i].parent.is_none() && sources[i].modules.contains_key(sub) {
                return present(i)
            }
        }
    }
    none
}

pub parent fn resolve_env(read env: List<(List<u8>, EvalValue)>, read spelling: [u8]): usize? {
    var i = env.len()
    while i > 0usize {
        i -= 1usize
        if env[i].0.as_slice() == spelling { return present(i) }
    }
    none
}
