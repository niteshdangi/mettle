import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ Scalar }
import super.super.super.{ ActiveItem, CheckError, CheckPhase, Declarations, Enumeration, NominalType, SourceModule, annotation_nominal, child, declared_module, generic_type_argument, name, node, primitive_scalar, source_file }
import super.super.interfaces
import super.{ CoherenceBound, CoherenceImpl, CoherenceMatch, CoherenceTerm }

fn coherence_add_bound_node(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    bound: SyntaxNode, mut out: List<CoherenceBound>): Unit {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let head = if bound.kind.is(NodeKind.TypeApply) && bound.children.end > bound.children.begin {
        node(parsed, child(parsed, bound, 0u32))
    } else { bound }
    if !head.kind.is(NodeKind.TypeName) || head.children.end == head.children.begin { return }
    let seg_count = head.children.end - head.children.begin
    let last_seg = node(parsed, child(parsed, head, seg_count - 1u32))
    let last_raw = read bytes[last_seg.span.begin as usize..last_seg.span.end as usize]
    if last_raw == b"FunctionPointer" {
        out.push(CoherenceBound.FunctionPointer)
        return
    }
    if last_raw == b"Copy" {
        out.push(CoherenceBound.Copy)
        return
    }
    if last_raw == b"Send" || last_raw == b"Shareable" || last_raw == b"Unpin" || last_raw == b"Sized" {
        return
    }
    if let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(
        sources, declarations, mounts, libraries, owner, head) {
        var argument: usize? = none
        if bound.kind.is(NodeKind.TypeApply) && bound.children.end - bound.children.begin >= 2u32 {
            let applied = node(parsed, child(parsed, bound, 1u32))
            for pos in applied.children.begin..applied.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
                if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                    argument = present(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
                }
                break
            }
        }
        out.push(CoherenceBound.Interface(iface_id.module_index, iface_id.index, argument))
    }
}

fn coherence_add_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    item: SyntaxNode, mut out: List<CoherenceBound>): Unit {
    let parsed = read source_file(sources, owner).syntax
    if item.kind.is(NodeKind.Bounds) {
        for pos in item.children.begin..item.children.end {
            coherence_add_bound_node(sources, declarations, mounts, libraries, owner, params, mut arena,
                node(parsed, parsed.children[pos as usize]), mut out)
        }
        return
    }
    coherence_add_bound_node(sources, declarations, mounts, libraries, owner, params, mut arena, item, mut out)
}

fn coherence_var_bounds_ok(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>, vid: usize, mut visited: List<(usize, usize, usize)>): CoherenceMatch {
    if var_bounds[vid].is_empty() { return CoherenceMatch.Proven }
    let present(raw_tid) = subst[vid] else { return CoherenceMatch.Proven }
    let tid = coherence_deref(arena, subst, raw_tid)
    match read arena[tid] {
        CoherenceTerm.Var(_) => { return CoherenceMatch.Proven },
        _ => {}
    }
    var outcome = CoherenceMatch.Proven
    for bound in var_bounds[vid].as_slice() {
        match bound {
            CoherenceBound.FunctionPointer => {
                match read arena[tid] {
                    CoherenceTerm.Callable(_, _, _) => {},
                    _ => { return CoherenceMatch.Disproven }
                }
            },
            CoherenceBound.Copy => {
                match read arena[tid] {
                    CoherenceTerm.Product(pm, pi, _) => {
                        if !declarations[pm].products[pi].copyable { return CoherenceMatch.Disproven }
                    },
                    CoherenceTerm.Enum(em, ei, _) => {
                        if !declarations[em].enumerations[ei].copyable { return CoherenceMatch.Disproven }
                    },
                    CoherenceTerm.Slice(_) => { return CoherenceMatch.Disproven },
                    CoherenceTerm.Borrow(is_mut, _) => {
                        if is_mut != 0u8 { return CoherenceMatch.Disproven }
                    },
                    _ => {}
                }
            },
            CoherenceBound.Interface(bm, bi, argument) => {
                match read arena[tid] {
                    CoherenceTerm.Product(_, _, _) | CoherenceTerm.Enum(_, _, _) => {
                        match coherence_term_implements(declarations, arena, subst, var_bounds, by_contract, bm, bi, tid, argument, mut visited) {
                            CoherenceMatch.Proven => {},
                            CoherenceMatch.Recursive => {
                                if let CoherenceMatch.Proven = outcome { outcome = CoherenceMatch.Recursive }
                            },
                            CoherenceMatch.DepthLimit => { return CoherenceMatch.DepthLimit },
                            CoherenceMatch.Disproven => { return CoherenceMatch.Disproven }
                        }
                    },
                    _ => {}
                }
            }
        }
    }
    outcome
}

fn coherence_term_implements(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>,
    bm: usize, bi: usize, target_tid: usize, argument: usize?, mut visited: List<(usize, usize, usize)>): CoherenceMatch {
    for seen in visited.as_slice() {
        if seen.0 == bm && seen.1 == bi && seen.2 == target_tid { return CoherenceMatch.Recursive }
    }
    if visited.len() >= 64usize { return CoherenceMatch.DepthLimit }
    visited.push((bm, bi, target_tid))
    let present(bucket) = by_contract.get((bm, bi)) else {
        let _ = visited.pop()
        return CoherenceMatch.Disproven
    }
    var saw_depth_limit = false
    for imp in bucket.as_slice() {
        if imp.terms.is_empty() { continue }
        var check_subst = with_capacity<usize?>(subst.len())
        for s in subst.as_slice() { check_subst.push(s) }
        var aliased = false
        for v in imp.var_begin..imp.var_end {
            if coherence_occurs(arena, subst, v, target_tid) {
                aliased = true
                break
            }
            check_subst[v] = none
        }
        if aliased {
            let _ = visited.pop()
            return CoherenceMatch.Recursive
        }
        if !coherence_unify(arena, mut check_subst, imp.terms[0], target_tid) { continue }
        if let present(wanted) = argument, imp.terms.len() >= 2usize,
            !coherence_unify(arena, mut check_subst, imp.terms[1], wanted) { continue }
        var imp_status = CoherenceMatch.Proven
        for v in imp.var_begin..imp.var_end {
            match coherence_var_bounds_ok(declarations, arena, check_subst, var_bounds, by_contract, v, mut visited) {
                CoherenceMatch.Proven => {},
                CoherenceMatch.Recursive => {
                    if let CoherenceMatch.Proven = imp_status { imp_status = CoherenceMatch.Recursive }
                },
                CoherenceMatch.DepthLimit => {
                    imp_status = CoherenceMatch.DepthLimit
                    break
                },
                CoherenceMatch.Disproven => {
                    imp_status = CoherenceMatch.Disproven
                    break
                }
            }
        }
        match imp_status {
            CoherenceMatch.Proven | CoherenceMatch.Recursive => {
                let _ = visited.pop()
                return imp_status
            },
            CoherenceMatch.DepthLimit => { saw_depth_limit = true },
            CoherenceMatch.Disproven => {}
        }
    }
    let _ = visited.pop()
    if saw_depth_limit { CoherenceMatch.DepthLimit } else { CoherenceMatch.Disproven }
}

fn coherence_bounds_satisfied(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>): CoherenceMatch {
    var visited = List<(usize, usize, usize)>()
    var status = CoherenceMatch.Proven
    for vid in 0usize..var_bounds.len() {
        match coherence_var_bounds_ok(declarations, arena, subst, var_bounds, by_contract, vid, mut visited) {
            CoherenceMatch.Proven => {},
            CoherenceMatch.Recursive => {
                if let CoherenceMatch.Proven = status { status = CoherenceMatch.Recursive }
            },
            CoherenceMatch.DepthLimit => { status = CoherenceMatch.DepthLimit },
            CoherenceMatch.Disproven => { return CoherenceMatch.Disproven }
        }
    }
    status
}

fn extension_has_fallback(read bytes: [u8], read parsed: nylon_syntax.Parsed, extension: ActiveItem): bool {
    let item = node(parsed, extension.id)
    for i in 0u32..extension.offset {
        let attr = node(parsed, child(parsed, item, i))
        if !attr.kind.is(NodeKind.Attribute) || attr.children.end == attr.children.begin { continue }
        let head = node(parsed, child(parsed, attr, 0u32))
        if read bytes[head.span.begin as usize..head.span.end as usize] == b"fallback" { return true }
    }
    false
}

fn coherence_lower(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    annotation: SyntaxNode): usize {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var cur = annotation
    while cur.kind.is(NodeKind.TypeGroup) || cur.kind.is(NodeKind.TypeSources) {
        if cur.children.end == cur.children.begin { break }
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.TypeName) {
        if cur.children.end - cur.children.begin == 1u32 {
            let raw = read bytes[cur.span.begin as usize..cur.span.end as usize]
            if let present(found) = params.get(raw.to_vec()) { return *found }
            if raw == b"Never" {
                let id = arena.len()
                arena.push(CoherenceTerm.Scalar(Scalar.Never))
                return id
            }
            if let present(s) = primitive_scalar(raw) {
                let id = arena.len()
                arena.push(CoherenceTerm.Scalar(s))
                return id
            }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, cur) {
            match nom {
                NominalType.Product(p) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Product(p.module_index, p.index, List<usize>()))
                    return id
                },
                NominalType.Enumeration(e) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Enum(e.module_index, e.index, List<usize>()))
                    return id
                },
                NominalType.Text => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Text)
                    return id
                },
                _ => {}
            }
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeApply) && cur.children.end - cur.children.begin >= 2u32 {
        let head = node(parsed, child(parsed, cur, 0u32))
        let args_node = node(parsed, child(parsed, cur, 1u32))
        var args = List<usize>()
        for pos in args_node.children.begin..args_node.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                args.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
            } else {
                // A constant argument (`Key<18446744073709551616>`) distinguishes implementations by its value.
                args.push(arena.len())
                arena.push(CoherenceTerm.Opaque(bytes[raw.span.begin as usize..raw.span.end as usize].to_vec()))
            }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, head) {
            match nom {
                NominalType.Product(p) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Product(p.module_index, p.index, take args))
                    return id
                },
                NominalType.Enumeration(e) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Enum(e.module_index, e.index, take args))
                    return id
                },
                _ => {}
            }
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeCallable) {
        let count = cur.children.end - cur.children.begin
        let off = if count > 0u32 && (node(parsed, child(parsed, cur, 0u32)).kind.is(NodeKind.TypeModifier) ||
            node(parsed, child(parsed, cur, 0u32)).kind.is(NodeKind.Modifier)) { 1u32 } else { 0u32 }
        if count >= off + 2u32 {
            let list = node(parsed, child(parsed, cur, off))
            var pterms = List<usize>()
            if list.kind.is(NodeKind.TypeParameters) {
                for pos in list.children.begin..list.children.end {
                    let param = node(parsed, parsed.children[pos as usize])
                    let pcount = param.children.end - param.children.begin
                    if pcount > 0u32 {
                        let ptype = node(parsed, child(parsed, param, pcount - 1u32))
                        pterms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, ptype))
                    }
                }
            }
            let rnode = node(parsed, child(parsed, cur, off + 1u32))
            let rterm = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, rnode)
            let id = arena.len()
            arena.push(CoherenceTerm.Callable(if off > 0u32 { 1u8 } else { 0u8 }, take pterms, rterm))
            return id
        }
    }
    if cur.kind.is(NodeKind.TypeTuple) {
        var elems = List<usize>()
        for pos in cur.children.begin..cur.children.end {
            elems.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
                node(parsed, parsed.children[pos as usize])))
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Tuple(take elems))
        return id
    }
    if cur.kind.is(NodeKind.TypeSlice) && cur.children.end > cur.children.begin {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        arena.push(CoherenceTerm.Slice(inner))
        return id
    }
    if cur.kind.is(NodeKind.TypeArray) && cur.children.end - cur.children.begin >= 2u32 {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let len_node = node(parsed, child(parsed, cur, 1u32))
        let id = arena.len()
        arena.push(CoherenceTerm.Array(inner, bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeOptional) && cur.children.end > cur.children.begin {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        arena.push(CoherenceTerm.Optional(inner))
        return id
    }
    if (cur.kind.is(NodeKind.TypePointer) || cur.kind.is(NodeKind.TypeBorrow)) && cur.children.end > cur.children.begin {
        let raw = read bytes[cur.span.begin as usize..cur.span.end as usize]
        let is_mut: u8 = if raw.len() >= 3usize && raw[0usize] == b'm' && raw[1usize] == b'u' && raw[2usize] == b't' { 1u8 } else { 0u8 }
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        if cur.kind.is(NodeKind.TypePointer) { arena.push(CoherenceTerm.Pointer(is_mut, inner)) }
        else { arena.push(CoherenceTerm.Borrow(is_mut, inner)) }
        return id
    }
    let id = arena.len()
    arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
    id
}

fn coherence_deref(read arena: List<CoherenceTerm>, read subst: List<usize?>, start: usize): usize {
    var cur = start
    for _ in 0usize..64usize {
        match read arena[cur] {
            CoherenceTerm.Var(v) => {
                if v < subst.len(), let present(next) = subst[v] { cur = next } else { break }
            },
            _ => { break }
        }
    }
    cur
}

fn coherence_occurs(read arena: List<CoherenceTerm>, read subst: List<usize?>, target: usize, term: usize): bool {
    let cur = coherence_deref(arena, subst, term)
    match read arena[cur] {
        CoherenceTerm.Var(v) => v == target,
        CoherenceTerm.Product(_, _, args) => {
            for a in args.as_slice() {
                if coherence_occurs(arena, subst, target, a) { return true }
            }
            false
        },
        CoherenceTerm.Enum(_, _, args) => {
            for a in args.as_slice() {
                if coherence_occurs(arena, subst, target, a) { return true }
            }
            false
        },
        CoherenceTerm.Callable(_, params, ret) => {
            for p in params.as_slice() {
                if coherence_occurs(arena, subst, target, p) { return true }
            }
            coherence_occurs(arena, subst, target, ret)
        },
        CoherenceTerm.Tuple(elems) => {
            for e in elems.as_slice() {
                if coherence_occurs(arena, subst, target, e) { return true }
            }
            false
        },
        CoherenceTerm.Slice(inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Array(inner, _) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Optional(inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Pointer(_, inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Borrow(_, inner) => coherence_occurs(arena, subst, target, inner),
        _ => false
    }
}

fn coherence_unify(read arena: List<CoherenceTerm>, mut subst: List<usize?>, left: usize, right: usize): bool {
    let a = coherence_deref(arena, subst, left)
    let b = coherence_deref(arena, subst, right)
    if a == b { return true }
    match read arena[a] {
        CoherenceTerm.Var(v) => {
            if coherence_occurs(arena, subst, v, b) { return false }
            subst[v] = present(b)
            return true
        },
        _ => {}
    }
    match read arena[b] {
        CoherenceTerm.Var(v) => {
            if coherence_occurs(arena, subst, v, a) { return false }
            subst[v] = present(a)
            return true
        },
        _ => {}
    }
    match read arena[a] {
        CoherenceTerm.Scalar(x) => {
            match read arena[b] {
                CoherenceTerm.Scalar(y) => x.is(y),
                _ => false
            }
        },
        CoherenceTerm.Text => {
            match read arena[b] {
                CoherenceTerm.Text => true,
                _ => false
            }
        },
        CoherenceTerm.Product(m1, i1, args1) => {
            match read arena[b] {
                CoherenceTerm.Product(m2, i2, args2) => {
                    if m1 != m2 || i1 != i2 || args1.len() != args2.len() { return false }
                    for idx in 0usize..args1.len() {
                        if !coherence_unify(arena, mut subst, args1[idx], args2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Enum(m1, i1, args1) => {
            match read arena[b] {
                CoherenceTerm.Enum(m2, i2, args2) => {
                    if m1 != m2 || i1 != i2 || args1.len() != args2.len() { return false }
                    for idx in 0usize..args1.len() {
                        if !coherence_unify(arena, mut subst, args1[idx], args2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Callable(f1, p1, r1) => {
            match read arena[b] {
                CoherenceTerm.Callable(f2, p2, r2) => {
                    if f1 != f2 || p1.len() != p2.len() { return false }
                    for idx in 0usize..p1.len() {
                        if !coherence_unify(arena, mut subst, p1[idx], p2[idx]) { return false }
                    }
                    coherence_unify(arena, mut subst, r1, r2)
                },
                _ => false
            }
        },
        CoherenceTerm.Tuple(e1) => {
            match read arena[b] {
                CoherenceTerm.Tuple(e2) => {
                    if e1.len() != e2.len() { return false }
                    for idx in 0usize..e1.len() {
                        if !coherence_unify(arena, mut subst, e1[idx], e2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Slice(x) => {
            match read arena[b] {
                CoherenceTerm.Slice(y) => coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Array(x, l1) => {
            match read arena[b] {
                CoherenceTerm.Array(y, l2) => {
                    if l1.as_slice() != l2.as_slice() { return false }
                    coherence_unify(arena, mut subst, x, y)
                },
                _ => false
            }
        },
        CoherenceTerm.Optional(x) => {
            match read arena[b] {
                CoherenceTerm.Optional(y) => coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Pointer(m1, x) => {
            match read arena[b] {
                CoherenceTerm.Pointer(m2, y) => m1 == m2 && coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Borrow(m1, x) => {
            match read arena[b] {
                CoherenceTerm.Borrow(m2, y) => m1 == m2 && coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Opaque(x) => {
            match read arena[b] {
                CoherenceTerm.Opaque(y) => x.as_slice() == y.as_slice(),
                _ => false
            }
        },
        _ => false
    }
}

fn collect_coherence_impl(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, is_library: bool, extension: ActiveItem, is_generic: bool,
    clone_iface: (usize, usize)?, mut arena: List<CoherenceTerm>, mut var_bounds: List<List<CoherenceBound>>,
    mut next_var: usize, mut by_contract: Map<(usize, usize), List<CoherenceImpl>>): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, extension.id)
    if item.kind.is(NodeKind.NegativeExtension) { return }
    if extension_has_fallback(bytes, parsed, extension) { return }
    let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
    let total = item.children.end - item.children.begin
    let mut_off = extension.offset + (marked_unsafe as u32)
    let var_begin = next_var
    var params = Map<List<u8>, usize>()
    let target_offset = if is_generic {
        if mut_off >= total { return }
        let gp = node(parsed, child(parsed, item, mut_off))
        if gp.kind.is(NodeKind.GenericParameters) {
            for pos in gp.children.begin..gp.children.end {
                let param = node(parsed, parsed.children[pos as usize])
                let pcount = param.children.end - param.children.begin
                if pcount == 0u32 { continue }
                if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                    let vid = next_var
                    next_var += 1usize
                    let tid = arena.len()
                    arena.push(CoherenceTerm.Var(vid))
                    let _ = params.insert(pname.as_slice().to_vec(), tid)
                    var bounds = List<CoherenceBound>()
                    for bpos in 1u32..pcount {
                        coherence_add_bounds(sources, declarations, mounts, libraries, owner, params, mut arena,
                            node(parsed, child(parsed, param, bpos)), mut bounds)
                    }
                    var_bounds.push(take bounds)
                }
            }
            mut_off + 1u32
        } else { mut_off }
    } else { mut_off }
    if total < target_offset + 3u32 { return }
    let target_node = node(parsed, child(parsed, item, target_offset))
    let contract_node = node(parsed, child(parsed, item, target_offset + 1u32))
    let c_head = if contract_node.kind.is(NodeKind.TypeApply) {
        node(parsed, child(parsed, contract_node, 0u32))
    } else { contract_node }
    if !c_head.kind.is(NodeKind.TypeName) { return }
    let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(
        sources, declarations, mounts, libraries, owner, c_head) else { return }
    if let present((cm, ci)) = clone_iface, iface_id.module_index == cm && iface_id.index == ci {
        var unwrapped = target_node
        while unwrapped.kind.is(NodeKind.TypeGroup) && unwrapped.children.end > unwrapped.children.begin {
            unwrapped = node(parsed, child(parsed, unwrapped, 0u32))
        }
        if unwrapped.kind.is(NodeKind.TypeCallable) {
            throw CheckError(CheckPhase.Type, item.span, "overlapping implementations cannot be selected by order")
        }
    }
    if target_offset + 3u32 < total {
        let maybe_clause = node(parsed, child(parsed, item, target_offset + 2u32))
        if maybe_clause.kind.is(NodeKind.Constraints) {
            for pos in maybe_clause.children.begin..maybe_clause.children.end {
                let entry = node(parsed, parsed.children[pos as usize])
                if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
                let lhs = node(parsed, child(parsed, entry, 0u32))
                let rhs = node(parsed, child(parsed, entry, 1u32))
                if rhs.kind.is(NodeKind.Bounds) {
                    if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 {
                        let lname = bytes[lhs.span.begin as usize..lhs.span.end as usize].to_vec()
                        if let present(tid) = params.get(lname) {
                            let target_tid = *tid
                            var variable: usize? = none
                            match read arena[target_tid] {
                                CoherenceTerm.Var(vid) => { variable = present(vid) },
                                _ => {}
                            }
                            if let present(vid) = variable {
                                coherence_add_bounds(sources, declarations, mounts, libraries, owner, params, mut arena, rhs,
                                    mut var_bounds[vid])
                            }
                        }
                    }
                    continue
                }
                if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 {
                    let lname = bytes[lhs.span.begin as usize..lhs.span.end as usize].to_vec()
                    if params.contains_key(lname) {
                        let rhs_term = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, rhs)
                        let _ = params.insert(take lname, rhs_term)
                    }
                }
            }
        }
    }
    var terms = List<usize>()
    terms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, target_node))
    if contract_node.kind.is(NodeKind.TypeApply) && contract_node.children.end - contract_node.children.begin >= 2u32 {
        let c_args = node(parsed, child(parsed, contract_node, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                terms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
            }
        }
    }
    let key = (iface_id.module_index, iface_id.index)
    let entry = CoherenceImpl(owner, item.span, is_library, var_begin, next_var, take terms)
    let present(bucket) = by_contract.get_mut(key) else {
        var bucket = List<CoherenceImpl>()
        bucket.push(take entry)
        let _ = by_contract.insert(key, take bucket)
        return
    }
    bucket.push(take entry)
}

internal fn check_implementation_coherence(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var library_packages = Set<usize>()
    for pkg_name in [b"core".to_vec(), b"alloc".to_vec(), b"std".to_vec()] {
        if let present(root) = libraries.get(pkg_name) {
            let _ = library_packages.insert(sources[*root].package_index)
        }
    }
    let clone_iface: (usize, usize)? = if let present(core) = libraries.get(b"core".to_vec()),
        let present(clone_mod) = declared_module(sources, *core, b"clone".to_vec()),
        let present(found) = declarations[clone_mod.index].type_names.get(b"Clone".to_vec()),
        let NominalType.Interface(cid) = *found {
        present((cid.module_index, cid.index))
    } else { none }
    var arena = List<CoherenceTerm>()
    var var_bounds = List<List<CoherenceBound>>()
    var next_var = 0usize
    var by_contract = Map<(usize, usize), List<CoherenceImpl>>()
    for owner in 0usize..sources.len() {
        let package_index = sources[owner].package_index
        let is_lib = library_packages.contains(package_index)
        let module_mounts = read mounts[package_index]
        for index in 0usize..declarations[owner].nominal_implementations.len() {
            try collect_coherence_impl(sources, declarations, module_mounts, libraries, owner, is_lib,
                declarations[owner].nominal_implementations[index], false, clone_iface, mut arena, mut var_bounds,
                mut next_var, mut by_contract)
        }
        for index in 0usize..declarations[owner].generic_extensions.len() {
            try collect_coherence_impl(sources, declarations, module_mounts, libraries, owner, is_lib,
                declarations[owner].generic_extensions[index], true, clone_iface, mut arena, mut var_bounds,
                mut next_var, mut by_contract)
        }
    }
    for key in by_contract.keys() {
        let present(bucket) = by_contract.get(key) else { continue }
        if bucket.len() < 2usize { continue }
        for i in 0usize..bucket.len() {
            for j in (i + 1usize)..bucket.len() {
                let a = read bucket[i]
                let b = read bucket[j]
                if a.is_library && b.is_library { continue }
                if a.terms.len() != b.terms.len() { continue }
                var subst = with_capacity<usize?>(next_var)
                for _ in 0usize..next_var { subst.push(none) }
                var unified = true
                for k in 0usize..a.terms.len() {
                    if !coherence_unify(arena, mut subst, a.terms[k], b.terms[k]) {
                        unified = false
                        break
                    }
                }
                if unified {
                    let bound_status = coherence_bounds_satisfied(declarations, arena, subst, var_bounds, by_contract)
                    let report = if a.is_library { b.span }
                        else if b.is_library { a.span }
                        else if a.span.source == b.span.source {
                            if b.span.begin >= a.span.begin { b.span } else { a.span }
                        } else if b.owner > a.owner { b.span } else { a.span }
                    match bound_status {
                        CoherenceMatch.Proven | CoherenceMatch.Recursive =>
                            throw CheckError(CheckPhase.Type, report, "overlapping implementations cannot be selected by order"),
                        CoherenceMatch.DepthLimit =>
                            throw CheckError(CheckPhase.Type, report, "coherence check exceeded recursion depth limit"),
                        CoherenceMatch.Disproven => {}
                    }
                }
            }
        }
    }
}
