import alloc.hash_map.Map
import alloc.vec.{ List }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ Pointee, Scalar }
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import super.super.super.types.type_resolution.{ copy_payload_copyable_resolved, store_type_copyable_resolved }
import super.super.super.interface_solving.interfaces
import super.super.super.{ Declarations, Enumeration, NominalType, SourceModule, child, node, source_file }
import super.super.super.types.nominal_types.{ annotation_nominal }

pub parent fn meets_copy_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, binder: SyntaxNode, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for pos in binder.children.begin..binder.children.end {
        let parameter = node(parsed, parsed.children[pos as usize])
        if parameter.children.end - parameter.children.begin < 2u32 { continue }
        let identifier = node(parsed, child(parsed, parameter, 0u32))
        let present(argument) = substitutions.get(bytes[identifier.span.begin as usize..identifier.span.end as usize].to_vec()) else { continue }
        let copyable = if let present(cp) = store.identity_optional_payload(*argument) {
            copy_payload_copyable_resolved(declarations, store, cp)
        } else if let present(pt) = store.identity_pointee(*argument) {
            match pt {
                Pointee.Scalar(_) | Pointee.Array(_) => true,
                Pointee.Product(p) => declarations[p.module_index].products[p.index].copyable,
                Pointee.Enumeration(e) => declarations[e.module_index].enumerations[e.index].copyable,
                Pointee.Optional(cp) => copy_payload_copyable_resolved(declarations, store, cp),
                Pointee.Store(tid) => store_type_copyable_resolved(declarations, store, tid)
            }
        } else {
            let tid = (*argument).id()
            !tid.is_unknown() && store_type_copyable_resolved(declarations, store, tid)
        }
        if copyable { continue }
        for at in (parameter.children.begin + 1u32)..parameter.children.end {
            let bounds = node(parsed, parsed.children[at as usize])
            if !bounds.kind.is(NodeKind.Bounds) { continue }
            for slot in bounds.children.begin..bounds.children.end {
                let bound = node(parsed, parsed.children[slot as usize]).span
                if read bytes[bound.begin as usize..bound.end as usize] == b"Copy" { return false }
            }
        }
    }
    true
}

// Whether some extension makes an array or slice target implement `contract`: arrays and slices reach
// interfaces only through extensions such as `extend<T, const N: usize> [T; N] implements Iterable`.
fn array_target_implements(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId): bool {
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for generic in 0usize..2usize {
            let count = if generic == 0usize { declarations[owner].generic_extensions.len() } else { declarations[owner].nominal_implementations.len() }
            for at in 0usize..count {
                let extension = if generic == 0usize { declarations[owner].generic_extensions[at] } else { declarations[owner].nominal_implementations[at] }
                let item = node(parsed, extension.id)
                if !item.kind.is(NodeKind.Extension) { continue }
                let binder_slots = if generic == 0usize { 1u32 } else { 0u32 }
                let target_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32) + binder_slots
                let total = item.children.end - item.children.begin
                if total < target_offset + 3u32 { continue }
                let target = node(parsed, child(parsed, item, target_offset))
                // A blanket extension (`extend<T: Clone> T implements ToOwned`) may reach arrays as well.
                var blanket = false
                if generic == 0usize && target.kind.is(NodeKind.TypeName) && target.children.end - target.children.begin == 1u32 {
                    let target_name = read bytes[target.span.begin as usize..target.span.end as usize]
                    let binder = node(parsed, child(parsed, item, target_offset - 1u32))
                    for gp in binder.children.begin..binder.children.end {
                        let parameter = node(parsed, parsed.children[gp as usize])
                        if parameter.children.end == parameter.children.begin { continue }
                        let identifier = node(parsed, child(parsed, parameter, 0u32))
                        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == target_name { blanket = true }
                    }
                }
                if !blanket && !target.kind.is(NodeKind.TypeArray) && !target.kind.is(NodeKind.TypeSlice) { continue }
                let implemented = node(parsed, child(parsed, item, target_offset + 1u32))
                let head = if implemented.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, implemented, 0u32)) } else { implemented }
                if !head.kind.is(NodeKind.TypeName) { continue }
                if let success(present(NominalType.Interface(found))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head),
                    found.module_index == contract.module_index && found.index == contract.index { return true }
            }
        }
    }
    false
}

// An array or slice argument meets an interface bound only through an array or slice extension, so
// `extend<I: Iterator + unsized, A: Allocator> Heap<I, A> implements Iterator` is no `next` for `Heap<[i32; 2]>`.
// Bounds on interfaces without methods (markers such as `Unpin`) are left to the other checks.
pub parent fn meets_array_interface_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, binder: SyntaxNode, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    for pos in binder.children.begin..binder.children.end {
        let parameter = node(parsed, parsed.children[pos as usize])
        if parameter.children.end - parameter.children.begin < 2u32 { continue }
        let identifier = node(parsed, child(parsed, parameter, 0u32))
        let present(argument) = substitutions.get(bytes[identifier.span.begin as usize..identifier.span.end as usize].to_vec()) else { continue }
        let tid = (*argument).id()
        if tid.is_unknown() { continue }
        if store.array_parts(tid).is_none() && !store.is_slice(tid) { continue }
        for at in (parameter.children.begin + 1u32)..parameter.children.end {
            let bounds = node(parsed, parsed.children[at as usize])
            if !bounds.kind.is(NodeKind.Bounds) { continue }
            for slot in bounds.children.begin..bounds.children.end {
                let bound = node(parsed, parsed.children[slot as usize])
                let head = if bound.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                if declarations[contract.module_index].interfaces.method_declarations(contract.index).is_empty() { continue }
                if !array_target_implements(sources, declarations, mounts, libraries, contract) { return false }
            }
        }
    }
    true
}
