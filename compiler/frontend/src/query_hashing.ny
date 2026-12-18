import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import super.{ Declarations, FunctionQueryEntry, InstanceQueryEntry, SourceModule, source_file }
import super.syntax_access.{ child, node }

internal fn qhash_u64(seed: u64, value: u64): u64 {
    var hash = seed
    var remaining = value
    for _ in 0usize..8usize {
        hash = (hash ^ (remaining & 255u64)).wrapping_mul(1099511628211u64)
        remaining = remaining >> 8u64
    }
    hash
}

internal fn qhash_bytes(seed: u64, read bytes: [u8]): u64 {
    var hash = seed
    for b in bytes {
        hash = (hash ^ (b as u64)).wrapping_mul(1099511628211u64)
    }
    hash
}

internal fn clone_spec_key(read key: (usize, bool, usize, List<(usize, usize, usize)>)): (usize, bool, usize, List<(usize, usize, usize)>) {
    (key.0, key.1, key.2, key.3.as_slice().to_vec())
}

internal fn clone_fn_entry(read entry: FunctionQueryEntry): FunctionQueryEntry {
    FunctionQueryEntry(entry.body_hash, entry.eligible, entry.callees.as_slice().to_vec())
}

internal fn clone_inst_entry(read entry: InstanceQueryEntry): InstanceQueryEntry {
    var specs = with_capacity<(usize, bool, usize, List<(usize, usize, usize)>)>(entry.spec_callees.len())
    for item in entry.spec_callees.as_slice() {
        specs.push(clone_spec_key(item))
    }
    InstanceQueryEntry(entry.callees.as_slice().to_vec(), take specs)
}

internal fn is_const_fn_decl(read bytes: [u8], read parsed: Parsed, decl_id: NodeId): bool {
    let decl = node(parsed, decl_id)
    let count = decl.children.end - decl.children.begin
    var offset = 0u32
    while offset < count {
        let part = node(parsed, child(parsed, decl, offset))
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) {
            offset += 1u32
            continue
        }
        if part.kind.is(NodeKind.Modifier) {
            if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { return true }
            offset += 1u32
            continue
        }
        break
    }
    false
}

internal fn has_global_asm_items(read sources: List<SourceModule>): bool {
    for si in 0usize..sources.len() {
        let sf = source_file(sources, si)
        let bytes = sf.bytes.as_slice()
        for item in sources[si].items.as_slice() {
            let n = node(sf.syntax, item.id)
            if n.kind.is(NodeKind.Assembly) { return true }
            if n.kind.is(NodeKind.MacroInvocation) {
                let text = read bytes[n.span.begin as usize..n.span.end as usize]
                if text.len() >= 10usize {
                    var pos = 0usize
                    while pos + 10usize <= text.len() {
                        if read text[pos..pos + 10usize] == b"global_asm" { return true }
                        pos += 1usize
                    }
                }
            }
        }
    }
    false
}

internal fn append_excluded_span(mut map: Map<usize, List<(usize, usize)>>, key: usize, span: (usize, usize)): Unit {
    let s0 = span.0
    let s1 = span.1
    let present(list) = map.get_mut(key + 0usize) else {
        var list = List<(usize, usize)>()
        list.push((s0 + 0usize, s1 + 0usize))
        let _ = map.insert(key + 0usize, take list)
        return
    }
    list.push((s0 + 0usize, s1 + 0usize))
}

internal fn append_reverse_dep(mut map: Map<(usize, usize), List<(usize, usize)>>, key: (usize, usize), caller: (usize, usize)): Unit {
    let k0 = key.0
    let k1 = key.1
    let c0 = caller.0
    let c1 = caller.1
    let present(list) = map.get_mut((k0 + 0usize, k1 + 0usize)) else {
        var list = List<(usize, usize)>()
        list.push((c0 + 0usize, c1 + 0usize))
        let _ = map.insert((k0 + 0usize, k1 + 0usize), take list)
        return
    }
    list.push((c0 + 0usize, c1 + 0usize))
}

internal fn append_spec_rev_dep(mut map: Map<(usize, bool, usize, List<(usize, usize, usize)>), List<(usize, bool, usize, List<(usize, usize, usize)>)>>,
    read key: (usize, bool, usize, List<(usize, usize, usize)>),
    take caller: (usize, bool, usize, List<(usize, usize, usize)>)): Unit {
    let present(list) = map.get_mut(key) else {
        var list = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
        list.push(take caller)
        let _ = map.insert(clone_spec_key(key), take list)
        return
    }
    list.push(take caller)
}

internal fn span_less(a: (usize, usize), b: (usize, usize)): bool {
    a.0 < b.0 || (a.0 == b.0 && a.1 < b.1)
}

internal fn sift_down_spans(mut spans: List<(usize, usize)>, start: usize, end: usize): Unit {
    var root = start
    while root * 2usize + 1usize < end {
        let left = root * 2usize + 1usize
        var swap_idx = root
        if span_less(spans[swap_idx], spans[left]) {
            swap_idx = left
        }
        let right = left + 1usize
        if right < end && span_less(spans[swap_idx], spans[right]) {
            swap_idx = right
        }
        if swap_idx == root { return }
        let tmp = spans[root]
        spans[root] = spans[swap_idx]
        spans[swap_idx] = tmp
        root = swap_idx
    }
}

internal fn sort_spans_heapsort(mut spans: List<(usize, usize)>): Unit {
    let n = spans.len()
    if n < 2usize { return }
    var start = n / 2usize
    while start > 0usize {
        start -= 1usize
        sift_down_spans(mut spans, start, n)
    }
    var end = n
    while end > 1usize {
        end -= 1usize
        let tmp = spans[0usize]
        spans[0usize] = spans[end]
        spans[end] = tmp
        sift_down_spans(mut spans, 0usize, end)
    }
}

internal fn compute_library_digests(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Map<List<u8>, u64> {
    var file_hashes = Map<usize, u64>()
    var digests = Map<List<u8>, u64>()
    for lib_name in libraries.keys() {
        let present(root_ref) = libraries.get(lib_name) else { continue }
        let root_idx = *root_ref
        if root_idx >= sources.len() { continue }
        let pkg = sources[root_idx].package_index
        var h = 14695981039346656037u64
        h = qhash_bytes(h, lib_name.as_slice())
        h = qhash_u64(h, root_idx as u64)
        h = qhash_u64(h, pkg as u64)
        if pkg < mounts.len() {
            let m = read mounts[pkg]
            var m_acc = 0u64
            for mk in m.keys() {
                if let present(mv) = m.get(mk) {
                    let eh = qhash_u64(qhash_bytes(14695981039346656037u64, mk.as_slice()), (*mv) as u64)
                    m_acc = m_acc ^ eh
                }
            }
            h = qhash_u64(h, m.len() as u64)
            h = qhash_u64(h, m_acc)
        }
        for si in 0usize..sources.len() {
            if sources[si].package_index != pkg { continue }
            let fidx = sources[si].file
            let fh = if let present(existing) = file_hashes.get(fidx + 0usize) {
                *existing
            } else {
                let computed = qhash_bytes(14695981039346656037u64, source_file(sources, si).bytes.as_slice())
                let _ = file_hashes.insert(fidx + 0usize, computed + 0u64)
                computed + 0u64
            }
            h = qhash_u64(h, si as u64)
            h = qhash_u64(h, (fidx + 0usize) as u64)
            h = qhash_u64(h, fh)
            let parent_idx = if let present(pv) = sources[si].parent { pv } else { 0usize }
            h = qhash_u64(h, parent_idx as u64)
            h = qhash_u64(h, sources[si].items.len() as u64)
        }
        let _ = digests.insert(lib_name.as_slice().to_vec(), h)
    }
    digests
}

internal fn compute_decl_fingerprint(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>, read library_packages: Set<usize>,
    read declarations: List<Declarations>, read cur_lib_digests: Map<List<u8>, u64>,
    read eligible_concrete: Set<(usize, usize)>, config_fingerprint: u64): u64 {
    var h = 14695981039346656037u64
    h = qhash_u64(h, config_fingerprint)
    h = qhash_u64(h, if executable { 1u64 } else { 0u64 })
    h = qhash_u64(h, sources.len() as u64)
    var lib_acc = 0u64
    for lk in cur_lib_digests.keys() {
        if let present(lh) = cur_lib_digests.get(lk) {
            let eh = qhash_u64(qhash_bytes(14695981039346656037u64, lk.as_slice()), *lh)
            lib_acc = lib_acc ^ eh
        }
    }
    h = qhash_u64(h, cur_lib_digests.len() as u64)
    h = qhash_u64(h, lib_acc)
    h = qhash_u64(h, mounts.len() as u64)
    for mi in 0usize..mounts.len() {
        let m = read mounts[mi]
        var m_acc = 0u64
        for mk in m.keys() {
            if let present(mv) = m.get(mk) {
                let eh = qhash_u64(qhash_bytes(14695981039346656037u64, mk.as_slice()), (*mv) as u64)
                m_acc = m_acc ^ eh
            }
        }
        h = qhash_u64(h, m.len() as u64)
        h = qhash_u64(h, m_acc)
    }
    // Collect eligible non-library function body spans per physical file so edits inside eligible
    // function bodies do not perturb the declaration-context fingerprint, while every byte outside
    // those bodies (declarations, signatures, types, imports, constants, generic templates, etc.)
    // is hashed verbatim.
    var excluded_by_file = Map<usize, List<(usize, usize)>>()
    for owner in 0usize..sources.len() {
        let is_lib = library_packages.contains(sources[owner].package_index)
        let sf = source_file(sources, owner)
        h = qhash_u64(h, sources[owner].package_index as u64)
        h = qhash_u64(h, sources[owner].file as u64)
        let owner_parent = if let present(pv) = sources[owner].parent { pv } else { 0usize }
        h = qhash_u64(h, owner_parent as u64)
        h = qhash_u64(h, sources[owner].items.len() as u64)
        h = qhash_u64(h, declarations[owner].products.len() as u64)
        h = qhash_u64(h, declarations[owner].enumerations.len() as u64)
        h = qhash_u64(h, declarations[owner].functions.len() as u64)
        h = qhash_u64(h, declarations[owner].async_functions.len() as u64)
        for fi in 0usize..declarations[owner].functions.len() {
            let f = read declarations[owner].functions[fi]
            h = qhash_u64(h, f.parameters.len() as u64)
            for pty in f.parameters.as_slice() {
                h = qhash_u64(h, pty.id().index as u64)
            }
            h = qhash_u64(h, f.result.id().index as u64)
            if let present(ety) = f.error {
                h = qhash_u64(h, 1u64)
                h = qhash_u64(h, ety.id().index as u64)
            } else {
                h = qhash_u64(h, 0u64)
            }
            h = qhash_u64(h, if f.unsafe_call { 1u64 } else { 0u64 })
            h = qhash_u64(h, if f.is_c_import() { 1u64 } else { 0u64 })
            if !is_lib && eligible_concrete.contains((owner, fi)) {
                let bspan = node(sf.syntax, f.body).span
                let b = bspan.begin as usize
                let e = bspan.end as usize
                if b < e && e <= sf.bytes.len() {
                    let fidx = sources[owner].file
                    append_excluded_span(mut excluded_by_file, fidx + 0usize, (b, e))
                }
            }
        }
    }
    var hashed_files = Set<usize>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        let fidx = sources[owner].file
        if !hashed_files.insert(fidx + 0usize) { continue }
        let bytes = source_file(sources, owner).bytes.as_slice()
        h = qhash_u64(h, (fidx + 0usize) as u64)
        var spans = if let present(list) = excluded_by_file.get(fidx + 0usize) { list.as_slice().to_vec() } else { List<(usize, usize)>() }
        sort_spans_heapsort(mut spans)
        var cursor = 0usize
        for sp in spans.as_slice() {
            let b = sp.0
            let e = sp.1
            if b >= cursor && e <= bytes.len() {
                h = qhash_bytes(h, read bytes[cursor..b])
                h = qhash_u64(h, 254u64)
                cursor = e
            }
        }
        if cursor <= bytes.len() {
            h = qhash_bytes(h, read bytes[cursor..bytes.len()])
        }
        h = qhash_u64(h, 255u64)
    }
    h
}
