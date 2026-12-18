import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_syntax.{ NodeKind }
import nylon_types.{ DataType, Pointee, Scalar }
import super.interface_solving.interfaces
import super.types.nominal_types.{ annotation_nominal }
import super.{ CheckError, CheckPhase, Declarations, NominalType, SourceModule, source_file }
import super.syntax_access.{ node }

// Port of the seed's opaque-result check: the hidden type a `some I` body yields must implement I.
internal fn check_opaque_results(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let syntax = read source_file(sources, owner).syntax
        for index in 0usize..declarations[owner].functions.len() {
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            let annotation = node(syntax, header.result)
            if !annotation.kind.is(NodeKind.TypeOpaque) || annotation.children.end == annotation.children.begin { continue }
            let target = if let present(scalar) = declarations[owner].functions[index].result.scalar() {
                if scalar.is(Scalar.Unit) { continue }
                interfaces.Target.Scalar(scalar)
            } else if let present((id, _)) = store.product_place(declarations[owner].functions[index].result) {
                interfaces.Target.Product(id)
            } else if let present(id) = store.product_of(declarations[owner].functions[index].result) {
                interfaces.Target.Product(id)
            } else if let present(id) = store.enumeration_of(declarations[owner].functions[index].result) {
                interfaces.Target.Enumeration(id)
            } else { continue }
            let hidden = match target {
                interfaces.Target.Scalar(scalar) => DataType.from_scalar(scalar).id(),
                interfaces.Target.Product(id) => store.product_id_type(id).or_panic(),
                interfaces.Target.Enumeration(id) => store.enumeration_id_type(id).or_panic()
            }
            let bytes = source_file(sources, owner).bytes.as_slice()
            // Every interface bound of `some A + B` must hold; marker bounds carry no witness.
            for position in annotation.children.begin..annotation.children.end {
                let bound = node(syntax, syntax.children[position as usize])
                let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if spelling == b"Copy" {
                    if !store.is_copy(hidden) {
                        throw CheckError(CheckPhase.Type, bound.span, "hidden type does not satisfy the opaque Copy bound")
                    }
                    continue
                }
                if spelling == b"Unpin" {
                    if !store.is_unpin(hidden) {
                        throw CheckError(CheckPhase.Type, bound.span, "hidden type does not satisfy the opaque Unpin bound")
                    }
                    continue
                }
                if spelling == b"Sized" || spelling == b"Transferable" || spelling == b"Shareable" { continue }
                let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
                    mounts[sources[owner].package_index], libraries, owner, bound) else { continue }
                try declarations[contract.module_index].interfaces.require_instance(contract.index, target, Map<usize, Pointee>(), bound.span)
            }
        }
    }
}
