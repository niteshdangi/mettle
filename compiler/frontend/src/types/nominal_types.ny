import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import core.iter.Iterator;
import core.text.Text;
import nylon_foundation.Span;
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking,
    SliceElement };
import super.super.resolution.imports.import_scope;
import super.super.interface_solving.interfaces;
import super.super.{ ActiveItem, AliasId, AliasState, CheckError, CheckPhase, CheckReason, Declarations, ModuleVisibility, NominalType, ProductHeader,
    ProductParameter, ProductState, SourceModule, child, has_byte_tail, name, node, owned_product_value, primitive_scalar, scalar_type,
    source_file, unsupported_reason };
import super.super.generics.applications.all_default_parameters;
import super.super.declaration.declaration_syntax.{ enumeration, item_visibility, scalar_array_annotation, thin_pointer_access };
import super.super.generics.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.resolution.name_lookup.{ declared_module, imported_module, inside_module, shadows_library, visible_at };
import super.super.resolution.intrinsics.operator_span;

internal fn atomic_name(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, read member: [u8]): bool throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 4u32 { return false }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let root = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
    if root.as_slice() != b"core" || mounts.contains_key(root) || shadows_library(sources, owner, root) ||
        !libraries.contains_key(root) { return false }
    (try name(bytes, parsed, node(parsed, child(parsed, annotation, 1u32)))).as_slice() == b"sync" &&
        (try name(bytes, parsed, node(parsed, child(parsed, annotation, 2u32)))).as_slice() == b"atomic" &&
        (try name(bytes, parsed, node(parsed, child(parsed, annotation, 3u32)))).as_slice() == member
}

internal fn atomic_scalar(read bytes: [u8], read parsed: Parsed, arguments: SyntaxNode): Scalar throws CheckError {
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(arguments.span, CheckReason.AtomicTypeArgument) }
    let ty = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if !ty.kind.is(NodeKind.TypeName) || ty.children.end - ty.children.begin != 1u32 { throw unsupported_reason(ty.span, CheckReason.AtomicTypeArgument) }
    let present(scalar) = primitive_scalar(read bytes[ty.span.begin as usize..ty.span.end as usize]) else {
        throw unsupported_reason(ty.span, CheckReason.AtomicTypeArgument)
    }
    if !scalar.has_scalar_storage() { throw unsupported_reason(ty.span, CheckReason.AtomicTypeArgument) }
    scalar
}

internal fn atomic_annotation(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode): Scalar? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    if !(try atomic_name(sources, mounts, libraries, owner, base, b"AtomicPtr")) { return none }
    present(try atomic_scalar(source.bytes.as_slice(), parsed, node(parsed, child(parsed, annotation, 1u32))))
}

internal fn optional_cell_annotation(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, owner: usize, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let bytes = source.bytes.as_slice()
    let core_name = b"core".to_vec()
    if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 3u32 ||
        mounts.contains_key(core_name) || shadows_library(sources, owner, core_name) || !libraries.contains_key(core_name) { return none }
    if (try name(bytes, parsed, node(parsed, child(parsed, base, 0u32)))).as_slice() != b"core" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))).as_slice() != b"cell" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 2u32)))).as_slice() != b"UnsafeCell" { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(arguments.span, CheckReason.OptionalCellTypeArgument) }
    let optional = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if !optional.kind.is(NodeKind.TypeOptional) { return none }
    present(child(parsed, optional, 0u32))
}

internal fn ref_cell_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode): (usize, SyntaxNode)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let base = node(parsed, child(parsed, annotation, 0u32))
    if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 3u32 { return none }
    let root = try name(bytes, parsed, node(parsed, child(parsed, base, 0u32)))
    if root.as_slice() != b"core" || mounts.contains_key(root) || shadows_library(sources, owner, root) ||
        imported_module(declarations, owner, root).is_present() { return none }
    let present(core) = libraries.get(root) else { return none }
    if (try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))).as_slice() != b"cell" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 2u32)))).as_slice() != b"RefCell" { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "storage type requires one payload type")
    }
    present((*core, try generic_type_argument(parsed, child(parsed, arguments, 0u32))))
}

internal fn product_pointee(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode): Pointee throws CheckError {
    // `Poll<(Outcome<u16, u8>)>`: parentheses name the type inside them.
    if annotation.kind.is(NodeKind.TypeGroup) && annotation.children.end - annotation.children.begin == 1u32 {
        let parsed = read source_file(sources, from).syntax
        return try product_pointee(sources, declarations, mounts, libraries, from, self_type,
            node(parsed, child(parsed, annotation, 0u32)))
    }
    if annotation.kind.is(NodeKind.TypeOwner) || annotation.kind.is(NodeKind.TypePinned) {
        // Owner types are allocation-library products (see type_resolution owner_origin).
        if let present(id) = declarations[from].product_applications.get(annotation.span.begin) {
            return Pointee.Product(*id)
        }
    }
    if annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeTuple) {
        if let present(id) = declarations[from].product_applications.get(annotation.span.begin) {
            return Pointee.Product(*id)
        }
        if let present(id) = declarations[from].enum_applications.get(annotation.span.begin) {
            return Pointee.Enumeration(*id)
        }
        if annotation.kind.is(NodeKind.TypeApply) {
            let parsed = read source_file(sources, from).syntax
            let base = node(parsed, child(parsed, annotation, 0u32))
            if base.kind.is(NodeKind.TypeName),
                let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, from, base) {
                if let NominalType.Product(origin) = target,
                    declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                    return Pointee.Product(origin)
                }
                if let NominalType.Enumeration(origin) = target,
                    declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                    return Pointee.Enumeration(origin)
                }
            }
        }
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedNominalApplication)
    }
    if annotation.kind.is(NodeKind.TypeName) {
        if let present(id) = declarations[from].product_applications.get(annotation.span.begin) {
            return Pointee.Product(*id)
        }
        if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts, libraries, from, annotation) {
            return Pointee.Scalar(scalar)
        }
    }
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if annotation.kind.is(NodeKind.TypeProjection) {
        return Pointee.Scalar(try declarations[from].interfaces.scalar_annotation(bytes, parsed, annotation))
    }
    if annotation.kind.is(NodeKind.TypeOptional) && annotation.children.end - annotation.children.begin == 1u32 {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32,
            read bytes[inner.span.begin as usize..inner.span.end as usize] == b"Text" {
            return Pointee.Optional(nylon_types.CopyPayload.Text)
        }
        let target = try product_pointee(sources, declarations, mounts, libraries, from, self_type, inner)
        return match target {
            Pointee.Scalar(s) => Pointee.Optional(nylon_types.CopyPayload.Scalar(s)),
            Pointee.Product(p) => Pointee.Optional(nylon_types.CopyPayload.Product(p)),
            Pointee.Enumeration(e) => Pointee.Optional(nylon_types.CopyPayload.Enumeration(e)),
            Pointee.Store(tid) => Pointee.Optional(nylon_types.CopyPayload.Store(tid)),
            _ => {
                if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
                    return Pointee.Store(*tid)
                }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedOptionalPayload)
            }
        }
    }
    if annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, annotation) {
            return Pointee.Array(arr)
        }
        if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
            return Pointee.Store(*tid)
        }
        return Pointee.Array(try scalar_array_annotation(bytes, parsed, annotation))
    }
    if !annotation.kind.is(NodeKind.TypeName) {
        if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
            return Pointee.Store(*tid)
        }
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedTypeAnnotation)
    }
    let end = annotation.children.end - 1u32
    if end == annotation.children.begin {
        let spelling = read bytes[annotation.span.begin as usize..annotation.span.end as usize]
        if let present(scalar) = primitive_scalar(spelling) { return Pointee.Scalar(scalar) }
        if spelling == b"Never" { return Pointee.Scalar(Scalar.Never) }
        if spelling == b"Self", let present(owner) = self_type { return Pointee.Product(owner) }
    }
    let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, from, annotation) else {
        throw CheckError(CheckPhase.Name, annotation.span, "unresolved or inaccessible type")
    }
    if let NominalType.Alias(id) = target {
        if generic_alias_parameters(sources, declarations, id).is_present() {
            throw CheckError(CheckPhase.Type, annotation.span, "missing generic type argument")
        }
        return match declarations[id.module_index].aliases[id.index].state {
            AliasState.Resolved(pointee) => pointee,
            AliasState.ResolvedBorrow(_, _) => {
                // Reported at the field that stores the alias's view.
                var span = annotation.span
                var found = false
                for item in parsed.nodes.as_slice() {
                    if !item.kind.is(NodeKind.FieldDeclaration) || item.span.begin > annotation.span.begin ||
                        annotation.span.end > item.span.end { continue }
                    if !found || item.span.end - item.span.begin < span.end - span.begin {
                        span = item.span
                        found = true
                    }
                }
                throw CheckError(CheckPhase.Type, span, "nested stored view field requires a declared region source")
            },
            _ => { panic("type alias was not resolved") }
        }
    }
    if let NominalType.Product(origin) = target,
        all_default_parameters(declarations[origin.module_index].products[origin.index].parameters) {
        for idx in 0usize..declarations[origin.module_index].products.len() {
            if let present(app) = declarations[origin.module_index].products[idx].application.as_view(),
                app.origin.is(origin) {
                return Pointee.Product(ProductId(origin.module_index, idx))
            }
        }
    }
    try concrete_nominal(declarations, target, annotation.span)
}

internal fn concrete_nominal(read declarations: List<Declarations>, target: NominalType, span: Span): Pointee throws CheckError {
    if let NominalType.Product(id) = target, !declarations[id.module_index].products[id.index].parameters.is_empty() {
        throw unsupported_reason(span, CheckReason.MissingGenericNominalArguments)
    }
    if let NominalType.Enumeration(id) = target {
        let item = read declarations[id.module_index].enumerations[id.index]
        if !item.parameters.is_empty() { throw unsupported_reason(span, CheckReason.MissingGenericNominalArguments) }
    }
    try target.pointee(span)
}

internal fn annotation_nominal(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, annotation: SyntaxNode): NominalType? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let end = annotation.children.end - 1u32
    let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, annotation, end) else {
        throw CheckError(CheckPhase.Name, annotation.span, "unresolved or inaccessible type namespace")
    }
    let identifier = node(parsed, parsed.children[end as usize])
    let spelling = try name(source.bytes.as_slice(), parsed, identifier)
    let accessible = inside_module(sources, from, scope)
    if let present(target) = declarations[scope].type_names.get(spelling) {
        if !visible_at(sources, scope, from, target.visibility(declarations)) {
            throw CheckError(CheckPhase.Name, annotation.span, "type is private")
        }
        return present(*target)
    }
    if let present(imported) = declarations[scope].imports.get(spelling) {
        let binding = *imported
        if let present(target) = binding.nominal {
            if !accessible && !binding.nominal_exported {
                throw CheckError(CheckPhase.Name, annotation.span, "type import is private")
            }
            return present(target)
        }
    }
    if end == annotation.children.begin && spelling.as_slice() == b"Text" {
        return present(NominalType.Text)
    }
    none
}

internal fn byte_slice_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): bool {
    if !annotation.kind.is(NodeKind.TypeSlice) || annotation.children.end - annotation.children.begin != 1u32 { return false }
    let element = node(parsed, child(parsed, annotation, 0u32)).span
    read bytes[element.begin as usize..element.end as usize] == b"u8"
}

internal fn byte_slice_parameter(read store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode, read access: [u8]): DataType? {
    if !byte_slice_annotation(bytes, parsed, annotation) { return none }
    if read access == b"read" { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) }
    if read access == b"mut" { return store.find_mutable_bytes(SliceBacking.Anonymous) }
    none
}

internal fn sourced_borrow(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read mode: [u8]): (SyntaxNode, SyntaxNode)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let view = node(parsed, child(parsed, annotation, 0u32))
    if !view.kind.is(NodeKind.TypeBorrow) || view.children.end - view.children.begin != 1u32 { return none }
    let access = try operator_span(parsed, view)
    if read bytes[access.begin as usize..access.end as usize] != mode { return none }
    present((node(parsed, child(parsed, view, 0u32)), node(parsed, child(parsed, annotation, 1u32))))
}

internal fn static_read_pointee(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): SyntaxNode? throws CheckError {
    let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read") else { return none }
    if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" { present(pointee) } else { none }
}

internal fn field_effect_payload(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode): EffectPayload throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) {
        let borrow_node = if annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32 {
            node(parsed, child(parsed, annotation, 0u32))
        } else { annotation }
        if borrow_node.kind.is(NodeKind.TypeBorrow) && borrow_node.children.end - borrow_node.children.begin == 1u32 {
            let op = try operator_span(parsed, borrow_node)
            let is_mut = read bytes[op.begin as usize..op.end as usize] == b"mut"
            let inner = node(parsed, child(parsed, borrow_node, 0u32))
            if byte_slice_annotation(bytes, parsed, inner) {
                return if is_mut { EffectPayload.ByteSlicePointer(PointerAccess.Mut) } else { EffectPayload.BorrowedBytes }
            }
            if inner.kind.is(NodeKind.TypeSlice) || inner.kind.is(NodeKind.TypeErased) {
                return EffectPayload.ByteSlicePointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
            }
            if inner.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, inner) {
                return if is_mut { EffectPayload.ByteSlicePointer(PointerAccess.Mut) } else { EffectPayload.Value(nylon_types.CopyPayload.Text) }
            }
            if let success(pt) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
                return match pt {
                    Pointee.Product(p) => if is_mut { EffectPayload.Value(nylon_types.CopyPayload.Store(store.place(Pointee.Product(p), PointerAccess.Mut).id())) }
                        else { EffectPayload.Value(nylon_types.CopyPayload.ReadProduct(p)) },
                    Pointee.Enumeration(e) => if is_mut { EffectPayload.Value(nylon_types.CopyPayload.Enumeration(e)) }
                        else if declarations[e.module_index].enumerations[e.index].copyable { EffectPayload.Value(nylon_types.CopyPayload.Enumeration(e)) }
                        else { EffectPayload.Value(nylon_types.CopyPayload.ReadEnumeration(e)) },
                    Pointee.Scalar(s) => EffectPayload.Value(nylon_types.CopyPayload.Scalar(s)),
                    _ => EffectPayload.ByteSlicePointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
                }
            }
            return EffectPayload.ByteSlicePointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
        }
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        let FieldType.Store(tid) =
            try product_field_type(store, sources, declarations, mounts, libraries, from, self_type, annotation) else {
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedPointerField)
        }
        return EffectPayload.Value(nylon_types.CopyPayload.Store(tid))
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        return match try product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
            Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(inner.span, CheckReason.UnsupportedNeverPayload) },
            Pointee.Scalar(scalar) => EffectPayload.Optional(nylon_types.CopyPayload.Scalar(scalar)),
            Pointee.Product(target) => EffectPayload.Optional(nylon_types.CopyPayload.Product(target)),
            Pointee.Enumeration(target) => EffectPayload.Optional(nylon_types.CopyPayload.Enumeration(target)),
            Pointee.Store(tid) => EffectPayload.Optional(nylon_types.CopyPayload.Store(tid)),
            _ => {
                if let present(tid) = declarations[from].typed_annotations.get(inner.span.begin) {
                    return EffectPayload.Optional(nylon_types.CopyPayload.Store(*tid))
                }
                throw unsupported_reason(inner.span, CheckReason.UnsupportedEffectPayload)
            }
        }
    }
    match try product_pointee(sources, declarations, mounts, libraries, from, self_type, annotation) {
        Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedNeverPayload) },
        Pointee.Scalar(scalar) => EffectPayload.Value(nylon_types.CopyPayload.Scalar(scalar)),
        Pointee.Product(target) => EffectPayload.Value(nylon_types.CopyPayload.Product(target)),
        Pointee.Enumeration(target) => EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)),
        Pointee.Store(tid) => EffectPayload.Value(nylon_types.CopyPayload.Store(tid)),
        Pointee.Array(array) => {
            if let present(dt) = store.find_array_data(array) {
                EffectPayload.Value(nylon_types.CopyPayload.Store(dt.id()))
            } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField) }
        },
        other => other.optional_payload().or_panic().as_effect(true)
    }
}

internal fn atomic_scalar_field(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, annotation: SyntaxNode): Scalar? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 4u32 { return none }
    if imported_module(declarations, from, b"core".to_vec()).is_present() { return none }
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let root = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
    if root.as_slice() != b"core" || mounts.contains_key(root) || shadows_library(sources, from, root) ||
        !libraries.contains_key(root) { return none }
    if (try name(bytes, parsed, node(parsed, child(parsed, annotation, 1u32)))).as_slice() != b"sync" ||
        (try name(bytes, parsed, node(parsed, child(parsed, annotation, 2u32)))).as_slice() != b"atomic" { return none }
    let kind = try name(bytes, parsed, node(parsed, child(parsed, annotation, 3u32)))
    let word = kind.as_slice()
    if word == b"AtomicBool" { present(Scalar.Bool) }
    else if word == b"AtomicU8" { present(Scalar.U8) }
    else if word == b"AtomicI8" { present(Scalar.I8) }
    else if word == b"AtomicU16" { present(Scalar.U16) }
    else if word == b"AtomicI16" { present(Scalar.I16) }
    else if word == b"AtomicU32" { present(Scalar.U32) }
    else if word == b"AtomicI32" { present(Scalar.I32) }
    else if word == b"AtomicU64" { present(Scalar.U64) }
    else if word == b"AtomicI64" { present(Scalar.I64) }
    else if word == b"AtomicUsize" { present(Scalar.Usize) }
    else if word == b"AtomicIsize" { present(Scalar.Isize) }
    else if word == b"Ordering" { present(Scalar.I32) }
    else { none }
}

internal fn product_field_type(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode, allow_non_copy: bool = false): FieldType throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if byte_slice_annotation(bytes, parsed, annotation) { return store.find_field_byte_tail().or_panic() }
    if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts, libraries, from, annotation) {
        if let present(owner) = self_type, declarations[owner.module_index].products[owner.index].copyable {
            let decl_span = node(source_file(sources, owner.module_index).syntax,
                declarations[owner.module_index].products[owner.index].declaration).span
            throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
        }
        return FieldType.Store(DataType.from_scalar(scalar).id())
    }
    if annotation.kind.is(NodeKind.TypeApply),
        (try atomic_annotation(sources, mounts, libraries, from, annotation)).is_present() {
        return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
    }
    if annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, annotation),
            let present(dt) = store.find_array_data(arr) {
            return FieldType.Store(dt.id())
        }
        if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
            return FieldType.Store(*tid)
        }
        let _ = try scalar_array_annotation(bytes, parsed, annotation)
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField)
    }
    if annotation.kind.is(NodeKind.TypeCallable) {
        if let present(id) = declarations[from].callable_types.get(annotation.span.begin) {
            return FieldType.Store(store.callable_data(*id).id())
        }
        return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
    }
    if annotation.kind.is(NodeKind.TypeOutcome) {
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(annotation.span, CheckReason.InvalidOutcomeArguments) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        let ok = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, ok_node)
        let err = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, err_node)
        if let present(dt) = store.find_outcome_data(OutcomeType(ok, err)) {
            return FieldType.Store(dt.id())
        }
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedOutcomeType)
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        var inner = node(parsed, child(parsed, annotation, 0u32))
        while inner.kind.is(NodeKind.TypeGroup) { inner = node(parsed, child(parsed, inner, 0u32)) }
        if inner.kind.is(NodeKind.TypeSources) && inner.children.end - inner.children.begin == 2u32 {
            let sourced = node(parsed, child(parsed, inner, 0u32))
            if !sourced.kind.is(NodeKind.TypeBorrow) && !sourced.kind.is(NodeKind.TypeSlice) && !sourced.kind.is(NodeKind.TypeErased),
                let success(Pointee.Product(target)) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, sourced) {
                let owner_copy = if allow_non_copy { false }
                    else if let present(owner) = self_type { declarations[owner.module_index].products[owner.index].copyable }
                    else { true }
                let header = read declarations[target.module_index].products[target.index]
                if !(owner_copy && !header.copyable) && !header.c_layout,
                    let present(dt) = store.find_optional_data(nylon_types.CopyPayload.Product(target)) {
                    return FieldType.Store(dt.id())
                }
            }
        }
        if inner.kind.is(NodeKind.TypeSources) || inner.kind.is(NodeKind.TypeBorrow) {
            return FieldType.Store(store.byte_slice_pointer(PointerAccess.Read).id())
        }
        if inner.kind.is(NodeKind.TypePointer) {
            let access = try thin_pointer_access(bytes, parsed, inner)
            return store.field_thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8)))
        }
        if inner.kind.is(NodeKind.TypeCallable) {
            return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        }
        let owner_copy = if allow_non_copy { false }
            else if let present(owner) = self_type { declarations[owner.module_index].products[owner.index].copyable }
            else { true }
        let payload = match try product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
            Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(inner.span, CheckReason.UnsupportedNeverPayload) },
            Pointee.Scalar(scalar) => nylon_types.CopyPayload.Scalar(scalar),
            Pointee.Product(target) => {
                let header = read declarations[target.module_index].products[target.index]
                if owner_copy && !header.copyable { throw CheckError(CheckPhase.Type, inner.span, "Optional field payload is not Copy") }
                if header.c_layout { throw unsupported_reason(inner.span, CheckReason.UnsupportedCLayoutOptionalPayload) }
                nylon_types.CopyPayload.Product(target)
            },
            Pointee.Enumeration(target) => {
                let header = read declarations[target.module_index].enumerations[target.index]
                if owner_copy && !header.copyable { throw CheckError(CheckPhase.Type, inner.span, "Optional field payload is not Copy") }
                nylon_types.CopyPayload.Enumeration(target)
            },
            Pointee.Store(tid) => nylon_types.CopyPayload.Store(tid),
            _ => {
                if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
                    return FieldType.Store(*tid)
                }
                throw unsupported_reason(inner.span, CheckReason.UnsupportedOptionalField)
            }
        }
        if let present(dt) = store.find_optional_data(payload) {
            return FieldType.Store(dt.id())
        }
        throw unsupported_reason(inner.span, CheckReason.UnsupportedOptionalField)
    }
    if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut") {
        let present(owner) = self_type else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField) }
        let header = read declarations[owner.module_index].products[owner.index]
        let present(binder) = header.regions.get(try name(bytes, parsed, origin)) else {
            throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
        }
        if header.copyable {
            throw CheckError(CheckPhase.Type, annotation.span, "a Copy product cannot store an exclusive view")
        }
        if byte_slice_annotation(bytes, parsed, pointee) && header.regions.len() == 1usize &&
            !header.c_layout && header.members.children.end - header.members.children.begin == 1u32 {
            return store.find_field_mutable_region_bytes().or_panic()
        }
        if pointee.kind.is(NodeKind.TypeErased),
            header.regions.len() == 1usize && !header.c_layout,
            let present(found_sink) = declarations[from].type_names.get(b"Sink".to_vec()),
            let NominalType.Product(sink_id) = *found_sink {
            if let present(ft) = store.find_field_erased_mut_write(sink_id, *binder) { return ft }
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField)
        }
        if pointee.kind.is(NodeKind.TypeSlice) || pointee.kind.is(NodeKind.TypeErased) {
            return FieldType.Store(store.byte_slice_pointer(PointerAccess.Mut).id())
        }
        if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts, libraries, from, pointee) {
            return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(scalar)))
        }
        if pointee.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
            return FieldType.Store(store.byte_slice_pointer(PointerAccess.Mut).id())
        }
        // A region-only application of a declared product (`mut Formatter<region s> from b`) views that product.
        var region_applied = false
        if pointee.kind.is(NodeKind.TypeApply),
            let success(Pointee.Product(_)) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee) {
            region_applied = true
        }
        if pointee.kind.is(NodeKind.TypeApply) && !region_applied,
            declarations[from].product_applications.get(pointee.span.begin).is_none() &&
            declarations[from].enum_applications.get(pointee.span.begin).is_none() {
            return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
        }
        let target = try product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee)
        let sole = try sole_view_region(sources, declarations, owner)
        let sole_match = if let present(view) = sole { view == *binder } else { false }
        if let Pointee.Product(product) = target, (header.regions.len() == 1usize || sole_match) && !header.c_layout {
            let slot = if sole_match { 0usize } else { *binder }
            if let present(ft) = store.find_field_region_product(product, slot, PointerAccess.Mut) { return ft }
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField)
        }
        return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, target))
    }
    if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read") {
        if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
            if byte_slice_annotation(bytes, parsed, pointee) {
                return store.find_field_slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static).or_panic()
            }
            if pointee.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
                return FieldType.Store(store.find_text_data(SliceBacking.Static).or_panic().id())
            }
        } else if let present(owner) = self_type {
            let header = read declarations[owner.module_index].products[owner.index]
            let region_name = try name(bytes, parsed, origin)
            let present(binder) = header.regions.get(region_name) else {
                throw CheckError(CheckPhase.Region, annotation.span, "unknown region or view source")
            }
            if pointee.kind.is(NodeKind.TypeSlice) {
                let element = node(parsed, child(parsed, pointee, 0u32))
                let elem_pt = try product_pointee(sources, declarations, mounts, libraries, from, self_type, element)
                if let present(ft) = store.find_field_slice(elem_pt, SliceBacking.Parameter(*binder)) { return ft }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField)
            }
            if pointee.kind.is(NodeKind.TypeErased) {
                return FieldType.Store(store.byte_slice_pointer(PointerAccess.Read).id())
            }
            if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts, libraries, from, pointee) {
                return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(scalar)))
            }
            if pointee.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
                if let present(dt) = store.find_text_data(SliceBacking.Parameter(*binder)) {
                    return FieldType.Store(dt.id())
                }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField)
            }
            let resolved = try product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee)
            let read_sole = try sole_view_region(sources, declarations, owner)
            let read_slot = if let present(view) = read_sole { if view == *binder { 0usize } else { *binder } } else { *binder }
            if let Pointee.Product(target) = resolved {
                if let present(ft) = store.find_field_region_product(target, read_slot, PointerAccess.Read) { return ft }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionField)
            }
            return store.field_thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, resolved))
        }
    }
    if !annotation.kind.is(NodeKind.TypePointer) {
        if annotation.kind.is(NodeKind.TypeApply),
            declarations[from].product_applications.get(annotation.span.begin).is_none() &&
            declarations[from].enum_applications.get(annotation.span.begin).is_none() {
            let base = node(parsed, child(parsed, annotation, 0u32))
            if base.kind.is(NodeKind.TypeName),
                let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, from, base) {
                if let NominalType.Product(origin) = target,
                    declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                    return FieldType.Store(store.product_data(origin).id())
                }
                if let NominalType.Enumeration(origin) = target,
                    declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                    return FieldType.Store(store.enumeration_data(origin).id())
                }
            }
        }
        return match try product_pointee(sources, declarations, mounts, libraries, from, self_type, annotation) {
            Pointee.Scalar(scalar) => FieldType.Store(DataType.from_scalar(scalar).id()),
            Pointee.Product(target) => FieldType.Store(store.product_data(target).id()),
            Pointee.Enumeration(target) => FieldType.Store(store.enumeration_data(target).id()),
            Pointee.Array(array) => {
                if let present(dt) = store.find_array_data(array) {
                    FieldType.Store(dt.id())
                } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField) }
            },
            Pointee.Store(tid) => FieldType.Store(tid),
            other => {
                if let present(dt) = store.find_optional_data(other.optional_payload().or_panic()) {
                    FieldType.Store(dt.id())
                } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedOptionalField) }
            }
        }
    }
    let present(index) = annotation.operation else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedFieldType) }
    let operation = parsed.tokens[index as usize]
    let access = if read bytes[operation.span.begin as usize..operation.span.end as usize] == b"mut" {
        PointerAccess.Mut
    } else { PointerAccess.Read }
    let pointee = node(parsed, child(parsed, annotation, 0u32))
    if pointee.kind.is(NodeKind.TypeSlice) || pointee.kind.is(NodeKind.TypeErased) {
        return FieldType.Store(store.byte_slice_pointer(access).id())
    }
    if pointee.kind.is(NodeKind.TypePointer) {
        if let present(tid) = declarations[from].typed_annotations.get(annotation.span.begin) {
            return FieldType.Store(*tid)
        }
        return store.field_thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.Usize)))
    }
    if pointee.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, pointee) {
            return store.field_thin_pointer(nylon_types.ThinPointer(access, Pointee.Array(arr)))
        }
        if let present(tid) = declarations[from].typed_annotations.get(pointee.span.begin) {
            return store.field_thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(*tid)))
        }
        return store.field_thin_pointer(nylon_types.ThinPointer(access, Pointee.Array(try scalar_array_annotation(bytes, parsed, pointee))))
    }
    if pointee.kind.is(NodeKind.TypeName),
        let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
        return FieldType.Store(store.byte_slice_pointer(access).id())
    }
    store.field_thin_pointer(nylon_types.ThinPointer(access, try product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee)))
}

internal fn ensure_field_type(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, raw_annotation: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var annotation = raw_annotation
    while annotation.kind.is(NodeKind.TypeGroup) { annotation = node(parsed, child(parsed, annotation, 0u32)) }
    if annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, annotation) {
            let _ = store.array_data(arr)
        }
    } else if annotation.kind.is(NodeKind.TypeOutcome) {
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if arguments.children.end - arguments.children.begin == 2u32 {
            let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
            try ensure_field_type(mut store, sources, declarations, mounts, libraries, from, self_type, ok_node)
            try ensure_field_type(mut store, sources, declarations, mounts, libraries, from, self_type, err_node)
            let ok = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, ok_node)
            let err = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, err_node)
            let _ = store.outcome_data(OutcomeType(ok, err))
        }
    } else if annotation.kind.is(NodeKind.TypeOptional) {
        var inner = node(parsed, child(parsed, annotation, 0u32))
        while inner.kind.is(NodeKind.TypeGroup) { inner = node(parsed, child(parsed, inner, 0u32)) }
        try ensure_field_type(mut store, sources, declarations, mounts, libraries, from, self_type, inner)
        if inner.kind.is(NodeKind.TypeOutcome) {
            let arguments = node(parsed, child(parsed, inner, 1u32))
            if arguments.children.end - arguments.children.begin == 2u32 {
                let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
                let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
                let ok = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, ok_node)
                let err = try field_effect_payload(store, sources, declarations, mounts, libraries, from, self_type, err_node)
                let out_dt = store.outcome_data(OutcomeType(ok, err))
                let _ = store.optional_data(nylon_types.CopyPayload.Store(out_dt.id()))
            }
        } else if let success(pt) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
            if let Pointee.Store(tid) = pt { let _ = store.optional_data(nylon_types.CopyPayload.Store(tid)) }
            else if let Pointee.Optional(cp) = pt {
                let inner_opt = store.optional_data(cp)
                let _ = store.optional_data(nylon_types.CopyPayload.Store(inner_opt.id()))
            } else if let Pointee.Array(arr) = pt {
                let arr_dt = store.array_data(arr)
                let _ = store.optional_data(nylon_types.CopyPayload.Store(arr_dt.id()))
            }
        }
    } else if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut"),
        let present(owner) = self_type {
        let header = read declarations[owner.module_index].products[owner.index]
        if let present(binder) = header.regions.get(try name(bytes, parsed, origin)) {
            let sole = try sole_view_region(sources, declarations, owner)
            let sole_match = if let present(view) = sole { view == *binder } else { false }
            let slot = if sole_match { 0usize } else { *binder }
            if pointee.kind.is(NodeKind.TypeErased), header.regions.len() == 1usize && !header.c_layout,
                let present(found_sink) = declarations[from].type_names.get(b"Sink".to_vec()),
                let NominalType.Product(sink_id) = *found_sink {
                let _ = store.field_erased_mut_write(sink_id, *binder)
            } else if let success(Pointee.Product(product)) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee),
                (header.regions.len() == 1usize || sole_match) && !header.c_layout {
                let _ = store.field_region_product(product, slot, PointerAccess.Mut)
            }
        }
    } else if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read"),
        read bytes[origin.span.begin as usize..origin.span.end as usize] != b"static",
        let present(owner) = self_type {
        let header = read declarations[owner.module_index].products[owner.index]
        if let present(binder) = header.regions.get(try name(bytes, parsed, origin)) {
            if pointee.kind.is(NodeKind.TypeSlice) {
                let element = node(parsed, child(parsed, pointee, 0u32))
                if let success(elem_pt) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, element) {
                    let _ = store.field_slice(elem_pt, SliceBacking.Parameter(*binder))
                }
            } else if pointee.kind.is(NodeKind.TypeName),
                let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
                let _ = store.text_data(SliceBacking.Parameter(*binder))
            } else if let success(Pointee.Product(target)) = capture product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee) {
                let read_sole = try sole_view_region(sources, declarations, owner)
                let read_slot = if let present(view) = read_sole { if view == *binder { 0usize } else { *binder } } else { *binder }
                let _ = store.field_region_product(target, read_slot, PointerAccess.Read)
            }
        }
    }
}

internal fn layout_representation(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): Span? throws CheckError {
    var representation: Span? = none
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"layout" { continue }
        if representation.is_present() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'layout'")
        }
        if attribute.children.end - attribute.children.begin != 2u32 {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        if !arguments.kind.is(NodeKind.TokenTree) { throw unsupported_reason(attribute.span, CheckReason.InvalidLayoutRepresentation) }
        for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
            let token = parsed.tokens[token_index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            if representation.is_present() { throw unsupported_reason(token.span, CheckReason.InvalidLayoutRepresentation) }
            representation = present(token.span)
        }
        if representation.is_none() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
    }
    representation
}

internal fn enum_layout(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): (bool, Span?, bool) throws CheckError {
    var seen = false
    var c = false
    var tag: Span? = none
    var transparent = false
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        if !attribute.kind.is(NodeKind.Attribute) { continue }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"layout" { continue }
        if seen { throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'layout'") }
        seen = true
        if attribute.children.end - attribute.children.begin != 2u32 {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        if !arguments.kind.is(NodeKind.TokenTree) { throw unsupported_reason(attribute.span, CheckReason.InvalidLayoutRepresentation) }
        var representations = 0usize
        var separator = false
        for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
            let token = parsed.tokens[token_index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            let word = read bytes[token.span.begin as usize..token.span.end as usize]
            if word == b"," {
                if separator || representations == 0usize { throw CheckError(CheckPhase.Attribute, token.span, "expected a representation separator") }
                separator = true
                continue
            }
            if representations != 0usize && !separator { throw CheckError(CheckPhase.Attribute, token.span, "expected a representation separator") }
            separator = false
            representations += 1usize
            if word == b"C" {
                if c { throw CheckError(CheckPhase.Attribute, token.span, "duplicate layout representation") }
                c = true
            } else if word == b"transparent" {
                if transparent { throw CheckError(CheckPhase.Attribute, token.span, "duplicate layout representation") }
                transparent = true
            } else if super.super.integers.integer_type(word).is_present() {
                if tag.is_present() { throw CheckError(CheckPhase.Attribute, token.span, "an enum cannot have multiple integer representations") }
                tag = present(token.span)
            } else { throw unsupported_reason(token.span, CheckReason.UnsupportedEnumRepresentation) }
        }
        if representations == 0usize || separator {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
        if transparent && representations != 1usize {
            throw CheckError(CheckPhase.Attribute, attribute.span, "transparent layout cannot combine with another representation")
        }
    }
    (c, tag, transparent)
}

// The generic parameter list of a generic alias (`alias Cow<region r, T> = Storage<region r, [T]>`):
// present when the alias declares a type parameter. Its type arguments are substituted where the
// alias is applied; an alias with region parameters alone is not generic.
internal fn alias_type_parameters(read parsed: Parsed, declaration: SyntaxNode): SyntaxNode? {
    for position in declaration.children.begin..declaration.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if !part.kind.is(NodeKind.GenericParameters) { continue }
        for at in part.children.begin..part.children.end {
            if node(parsed, parsed.children[at as usize]).operation.is_none() { return present(part) }
        }
        return none
    }
    none
}

// The generic parameter list of alias `id` when it is a generic alias.
internal fn generic_alias_parameters(read sources: List<SourceModule>, read declarations: List<Declarations>, id: AliasId): SyntaxNode? {
    let parsed = read source_file(sources, id.module_index).syntax
    alias_type_parameters(parsed, node(parsed, declarations[id.module_index].aliases[id.index].declaration))
}

// An alias's generic parameters: region parameters, and type parameters with bounds only (no
// defaults); at least one type parameter.
internal fn require_alias_parameters(read bytes: [u8], read parsed: Parsed, parameters: SyntaxNode, span: Span): Unit throws CheckError {
    var type_count = 0usize
    var names = List<List<u8>>()
    for position in parameters.children.begin..parameters.children.end {
        let parameter = node(parsed, parsed.children[position as usize])
        if parameter.children.end == parameter.children.begin { throw unsupported_reason(parameter.span, CheckReason.InvalidGenericAliasParameters) }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
        for prior in names.as_slice() {
            if prior.as_slice() == spelling.as_slice() {
                throw CheckError(CheckPhase.Name, parameter.span, "duplicate type parameter")
            }
        }
        names.push(take spelling)
        if parameter.operation.is_present() {
            let operation = try operator_span(parsed, parameter)
            if read bytes[operation.begin as usize..operation.end as usize] != b"region" ||
                parameter.children.end - parameter.children.begin != 1u32 {
                throw unsupported_reason(parameter.span, CheckReason.InvalidGenericAliasParameters)
            }
            continue
        }
        for at in parameter.children.begin + 1u32..parameter.children.end {
            if !node(parsed, parsed.children[at as usize]).kind.is(NodeKind.Bounds) { throw unsupported_reason(parameter.span, CheckReason.InvalidGenericAliasParameters) }
        }
        type_count += 1usize
    }
    if type_count == 0usize { throw unsupported_reason(span, CheckReason.InvalidGenericAliasParameters) }
}

internal fn nominal_header(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, start: u32,
    has_parent: bool): (u32, ModuleVisibility, bool) throws CheckError {
    let first = node(parsed, child(parsed, item, start))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    var offset = start + (first.kind.is(NodeKind.Visibility) as u32)
    let modifier = node(parsed, child(parsed, item, offset))
    let copyable = modifier.kind.is(NodeKind.Modifier) &&
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"copy"
    if copyable { offset += 1u32 }
    (offset, visibility, copyable)
}

internal fn product_header(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool): ProductHeader throws CheckError {
    let item = node(parsed, declaration.id)
    let c_layout = if let present(span) = try layout_representation(bytes, parsed, item, declaration.offset) {
        let word = read bytes[span.begin as usize..span.end as usize]
        if word == b"C" { true }
        else if word == b"transparent" { false }
        else { throw unsupported_reason(span, CheckReason.InvalidLayoutRepresentation) }
    } else { false }
    let (offset, visibility, copyable) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
    let identifier = node(parsed, child(parsed, item, offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(item.span, CheckReason.InvalidNominalDeclaration) }
    var regions = Map<List<u8>, usize>()
    var type_parameters = List<ProductParameter>()
    var member_index = offset + 1u32
    if item.children.end - item.children.begin > member_index {
        let parameters = node(parsed, child(parsed, item, member_index))
        if parameters.kind.is(NodeKind.GenericParameters) {
            if c_layout { throw unsupported_reason(parameters.span, CheckReason.UnsupportedNominalLayout) }
            for position in parameters.children.begin..parameters.children.end {
                let parameter = node(parsed, parsed.children[position as usize])
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                if parameter.operation.is_present() {
                    let operation = try operator_span(parsed, parameter)
                    let word = read bytes[operation.begin as usize..operation.end as usize]
                    if word == b"region" {
                        if parameter.children.end - parameter.children.begin != 1u32 {
                            throw unsupported_reason(parameter.span, CheckReason.InvalidNominalParameters)
                        }
                        let index = regions.len()
                        if regions.insert(take spelling, index).is_present() {
                            throw CheckError(CheckPhase.Region, parameter.span, "duplicate region parameter")
                        }
                    } else if word == b"const" {
                        let count = parameter.children.end - parameter.children.begin
                        if count < 2u32 || count > 3u32 { throw unsupported_reason(parameter.span, CheckReason.InvalidNominalParameters) }
                        let _ = try scalar_type(bytes, node(parsed, child(parsed, parameter, 1u32)))
                    } else { throw unsupported_reason(parameter.span, CheckReason.InvalidNominalParameters) }
                } else {
                    for prior in type_parameters.as_slice() {
                        if prior.name.as_slice() == spelling.as_slice() {
                            throw CheckError(CheckPhase.Name, parameter.span, "duplicate type parameter")
                        }
                    }
                    var bound: SyntaxNode? = none
                    var default_type: SyntaxNode? = none
                    for child_index in parameter.children.begin + 1u32..parameter.children.end {
                        let part = node(parsed, parsed.children[child_index as usize])
                        if part.kind.is(NodeKind.Bounds) { bound = present(part) }
                        else if part.kind.is(NodeKind.DefaultType) { default_type = present(node(parsed, child(parsed, part, 0u32))) }
                        else { throw unsupported_reason(part.span, CheckReason.InvalidNominalParameters) }
                    }
                    var unsized = false
                    if let present(bounds) = bound {
                        for at in bounds.children.begin..bounds.children.end {
                            let span = node(parsed, parsed.children[at as usize]).span
                            if read bytes[span.begin as usize..span.end as usize] == b"unsized" { unsized = true }
                        }
                    }
                    type_parameters.push(ProductParameter(take spelling, bound, default_type, unsized))
                }
            }
            member_index += 1u32
        }
    }
    if item.children.end - item.children.begin > member_index &&
        node(parsed, child(parsed, item, member_index)).kind.is(NodeKind.Constraints) {
        member_index += 1u32
    }
    if item.children.end - item.children.begin != member_index + 1u32 { throw unsupported_reason(item.span, CheckReason.InvalidNominalDeclaration) }
    let members = node(parsed, child(parsed, item, member_index))
    if !members.kind.is(NodeKind.Members) { throw unsupported_reason(members.span, CheckReason.InvalidNominalDeclaration) }
    if item.kind.is(NodeKind.Union) && members.children.begin == members.children.end {
        throw CheckError(CheckPhase.Type, item.span, "union must contain at least one field")
    }
    var destructor: NodeId? = none
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Destructor) { continue }
        if copyable { throw CheckError(CheckPhase.Type, item.span, "a type with a destructor cannot be Copy") }
        if destructor.is_present() { throw CheckError(CheckPhase.Name, member.span, "duplicate destructor") }
        destructor = present(id)
    }
    ProductHeader(declaration.id, try name(bytes, parsed, identifier), members, take regions, take type_parameters,
        destructor, none, c_layout, copyable, visibility, none, none, 0u8)
}

internal fn product_member(read bytes: [u8], read parsed: Parsed, field: SyntaxNode): (List<u8>, SyntaxNode, bool) throws CheckError {
    if !field.kind.is(NodeKind.FieldDeclaration) { throw unsupported_reason(field.span, CheckReason.InvalidProductField) }
    var offset = 0u32
    let total = field.children.end - field.children.begin
    while offset < total && node(parsed, child(parsed, field, offset)).kind.is(NodeKind.Attribute) {
        offset += 1u32
    }
    if offset >= total { throw unsupported_reason(field.span, CheckReason.InvalidProductField) }
    let first = node(parsed, child(parsed, field, offset))
    let exported = first.kind.is(NodeKind.Visibility)
    let name_index = offset + (exported as u32)
    let identifier = node(parsed, child(parsed, field, name_index))
    if !identifier.kind.is(NodeKind.Name) || total != name_index + 2u32 {
        throw unsupported_reason(field.span, CheckReason.InvalidProductField)
    }
    (try name(bytes, parsed, identifier), node(parsed, child(parsed, field, name_index + 1u32)), exported)
}

// The one region named by every stored view of a multi-region product without a destructor, when
// those views are product views (`read X from b`, `mut X from b`) and its other fields are plain
// values: `DebugStruct<region s, region b>` stores `mut Formatter<region s> from b`, and the viewed
// formatter carries `s` itself. Such a product is a region product of that region, laid out like a
// single-region one (its views use region slot 0), and its type takes the backing of that argument.
internal fn sole_view_region(read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: ProductId): usize? throws CheckError {
    let header = read declarations[owner.module_index].products[owner.index]
    if header.regions.len() < 2usize || header.c_layout || header.copyable || header.destructor.is_present() ||
        !header.parameters.is_empty() || !header.members.kind.is(NodeKind.Members) { return none }
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var found: usize? = none
    for index in header.members.children.begin..header.members.children.end {
        let field = node(parsed, parsed.children[index as usize])
        if !field.kind.is(NodeKind.FieldDeclaration) { continue }
        let (_, annotation, _) = try product_member(bytes, parsed, field)
        var viewed = try sourced_borrow(bytes, parsed, annotation, b"mut")
        if viewed.is_none() { viewed = try sourced_borrow(bytes, parsed, annotation, b"read") }
        if let present((pointee, origin)) = viewed {
            if pointee.kind.is(NodeKind.TypeSlice) || pointee.kind.is(NodeKind.TypeErased) { return none }
            let present(binder) = header.regions.get(try name(bytes, parsed, origin)) else { return none }
            if let present(seen) = found, seen != *binder { return none }
            found = present(*binder)
        } else if !annotation.kind.is(NodeKind.TypeName) && !annotation.kind.is(NodeKind.TypeArray) {
            return none
        }
    }
    found
}

internal fn check_template_field(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: ProductId,
    annotation: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    if annotation.kind.is(NodeKind.TypePointer) || annotation.kind.is(NodeKind.TypeOptional) ||
        annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeGroup) ||
        annotation.kind.is(NodeKind.TypePinned) || annotation.kind.is(NodeKind.TypeBorrow) ||
        annotation.kind.is(NodeKind.TypeOwner) {
        try check_template_field(sources, declarations, mounts, libraries, owner, node(parsed, child(parsed, annotation, 0u32)))
    } else if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeArray) {
        try check_template_field(sources, declarations, mounts, libraries, owner, node(parsed, child(parsed, annotation, 0u32)))
    } else if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOutcome) {
        for pos in annotation.children.begin..annotation.children.end {
            let child_node = node(parsed, parsed.children[pos as usize])
            if child_node.kind.is(NodeKind.TypeArguments) {
                for a in child_node.children.begin..child_node.children.end {
                    let actual = try generic_type_argument(parsed, parsed.children[a as usize])
                    try check_template_field(sources, declarations, mounts, libraries, owner, actual)
                }
            } else if !child_node.kind.is(NodeKind.TypeName) {
                try check_template_field(sources, declarations, mounts, libraries, owner, child_node)
            }
        }
    } else if annotation.kind.is(NodeKind.TypeCallable) || annotation.kind.is(NodeKind.TypeErased) ||
        annotation.kind.is(NodeKind.TypeProjection) {
        return
    } else if annotation.kind.is(NodeKind.TypeApply) {
        let actuals = node(parsed, child(parsed, annotation, 1u32))
        for position in actuals.children.begin..actuals.children.end {
            let arg = node(parsed, parsed.children[position as usize])
            if arg.kind.is(NodeKind.TypeRegionArgument) { continue }
            if arg.kind.is(NodeKind.TypeArgument), arg.children.end > arg.children.begin {
                let last = node(parsed, child(parsed, arg, arg.children.end - arg.children.begin - 1u32))
                if last.kind.is(NodeKind.Integer) || last.kind.is(NodeKind.Name) { continue }
                try check_template_field(sources, declarations, mounts, libraries, owner, last)
            }
        }
    } else {
        if annotation.kind.is(NodeKind.TypeName) && annotation.children.end > annotation.children.begin {
            let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, annotation, 0u32)))
            for parameter in declarations[owner.module_index].products[owner.index].parameters.as_slice() {
                if parameter.name.as_slice() == spelling.as_slice() { return }
            }
        }
        if (try atomic_scalar_field(sources, declarations, mounts, libraries, owner.module_index, annotation)).is_present() {
            return
        }
        if annotation.kind.is(NodeKind.TypeName) {
            if read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" { return }
            if let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, owner.module_index, annotation) { return }
        }
        let _ = try product_pointee(sources, declarations, mounts, libraries, owner.module_index, none, annotation)
    }
}

internal fn read_product_type(read store: nylon_types.TypeStore, id: ProductId, read state: ProductState): DataType {
    if has_byte_tail(store, state) { store.read_byte_product(id) } else { store.place(Pointee.Product(id), PointerAccess.Read) }
}

internal fn canonical_format_message(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, span: Span): ProductId throws CheckError {
    let invalid = CheckError(CheckPhase.Signature, span, "a 'format' parameter must have type core.fmt.Message")
    if !annotation.kind.is(NodeKind.TypeName) { throw invalid }
    let present(NominalType.Product(product)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, annotation) else { throw invalid }
    let present(core) = libraries.get(b"core".to_vec()) else { throw invalid }
    let present(fmt) = declared_module(sources, *core, b"fmt".to_vec()) else { throw invalid }
    if fmt.index != product.module_index ||
        declarations[fmt.index].products[product.index].name.as_slice() != b"Message" { throw invalid }
    product
}

fn resolve_region_product_backing(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, binder: NodeId?, source: usize?, exclusive: bool,
    receiver_source: bool): (ProductId, SliceBacking)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let file = source_file(sources, owner)
    let parsed = read file.syntax
    let bytes = file.bytes.as_slice()
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    let count = arguments.children.end - arguments.children.begin
    if count == 0u32 { return none }
    // A product with several regions whose views all come from one region (`DebugStruct<region s, region b>`)
    // is backed by the argument for that region; the others only reach nested applications.
    var chosen = 0u32
    if count == 1u32 {
        let single = node(parsed, child(parsed, arguments, 0u32))
        if !single.kind.is(NodeKind.TypeRegionArgument) || single.children.end - single.children.begin != 1u32 { return none }
    } else {
        if exclusive { return none }
        for position in 0u32..count {
            let each = node(parsed, child(parsed, arguments, position))
            if !each.kind.is(NodeKind.TypeRegionArgument) || each.children.end - each.children.begin != 1u32 { return none }
        }
    }
    let base = node(parsed, child(parsed, annotation, 0u32))
    let present(NominalType.Product(product)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, base) else { return none }
    if count > 1u32 {
        let declared = declarations[product.module_index].products[product.index].regions.len()
        if declared != count as usize { return none }
        let present(view) = try sole_view_region(sources, declarations, product) else { return none }
        chosen = view as u32
    }
    let actual = node(parsed, child(parsed, arguments, chosen))
    if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 { return none }
    let state = read layouts[product.module_index][product.index]
    if exclusive {
        if state.fields.len() != 1usize { return none }
        if !store.is_mutable_region_bytes_field(state.fields[0usize].field_type) { return none }
    } else if state.region_field.is_none() {
        return none
    }
    let origin = node(parsed, child(parsed, actual, 0u32))
    let spelling = read bytes[origin.span.begin as usize..origin.span.end as usize]
    let backing = if spelling == b"static" {
        SliceBacking.Static
    } else if receiver_source && spelling == b"self" {
        SliceBacking.Parameter(0usize)
    } else if let present(binder_id) = binder, let present(index) = source,
        (try name(bytes, parsed, origin)).as_slice() == (try name(bytes, parsed, node(parsed, binder_id))).as_slice() {
        SliceBacking.Parameter(index)
    } else {
        throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
    }
    if exclusive {
        let SliceBacking.Parameter(_) = backing else { throw unsupported_reason(origin.span, CheckReason.UnsupportedRegionBacking) }
        return present((product, SliceBacking.Anonymous))
    }
    present((product, backing))
}

internal fn region_product_type(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, binder: NodeId?, source: usize?, exclusive: bool = false,
    receiver_source: bool = false): DataType? throws CheckError {
    let present((product, backing)) = try resolve_region_product_backing(store, sources, declarations, layouts,
        mounts, libraries, owner, annotation, binder, source, exclusive, receiver_source) else { return none }
    if exclusive { return store.find_exclusive_byte_descriptor(product, backing) }
    store.find_region_product(product, backing)
}

internal fn region_product_type_mut(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, binder: NodeId?, source: usize?, exclusive: bool = false,
    receiver_source: bool = false): DataType? throws CheckError {
    let present((product, backing)) = try resolve_region_product_backing(store, sources, declarations, layouts,
        mounts, libraries, owner, annotation, binder, source, exclusive, receiver_source) else { return none }
    if exclusive { return present(store.exclusive_byte_descriptor(product, backing)) }
    present(store.region_product(product, backing))
}

internal fn thin_pointee(read store: nylon_types.TypeStore, target: Pointee, read layouts: List<List<ProductState>>): bool {
    match target {
        Pointee.Scalar(_) => true,
        Pointee.Product(id) => {
            let state = read layouts[id.module_index][id.index]
            state.layout.is_present() && !has_byte_tail(store, state)
        },
        _ => true
    }
}

fn find_anon_slice(read store: nylon_types.TypeStore, se: SliceElement): DataType? {
    if let present(dt) = store.find_backing_view(SliceBacking.Anonymous, se) { return present(dt) }
    if let SliceElement.Optional(cp) = se, let present(DataType.Store(opt_tid)) = store.find_optional_data(cp) {
        return store.find_backing_view(SliceBacking.Anonymous, SliceElement.Store(opt_tid))
    }
    none
}

internal fn read_optional_data(read store: nylon_types.TypeStore, read declarations: List<Declarations>,
    module_index: usize, span: Span, payload: nylon_types.CopyPayload): DataType throws CheckError {
    if let present(dt) = store.find_optional_data(payload) { return dt }
    if let present(tid) = declarations[module_index].typed_annotations.get(span.begin) { return DataType.Store(*tid) }
    throw unsupported_reason(span, CheckReason.UnsupportedOptionalType)
}

internal fn signature_type(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    module_index: usize, annotation: SyntaxNode, permits_aggregate: bool, result: bool,
    implicit_read: bool = false, allow_owned: bool = false): DataType throws CheckError {
    let source = source_file(sources, module_index)
    let bytes = source.bytes.as_slice()
    if (try atomic_name(sources, mounts, libraries, module_index, annotation, b"Ordering")) &&
        imported_module(declarations, module_index, b"core".to_vec()).is_none() {
        return store.ordering_data()
    }
    if let present(shape) = erased_view(declarations, source.syntax, module_index, annotation) {
        return store.erased_data(shape)
    }
    // `some I` results hide a concrete type inferred from the body (main.ny infer_results).
    if result && annotation.kind.is(NodeKind.TypeOpaque) { return DataType.from_scalar(Scalar.Unit) }
    if annotation.kind.is(NodeKind.TypeCallable) {
        if let present(id) = declarations[module_index].callable_types.get(annotation.span.begin) {
            let ty = store.callable_data(*id)
            if permits_aggregate || store.is_c_value(ty) { return ty }
        }
        if !permits_aggregate { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCallableType) }
        return store.thin_pointer(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeOptional) {
        var syntax = node(source.syntax, child(source.syntax, annotation, 0u32))
        while syntax.kind.is(NodeKind.TypeGroup) { syntax = node(source.syntax, child(source.syntax, syntax, 0u32)) }
        if syntax.kind.is(NodeKind.TypeSources) || syntax.kind.is(NodeKind.TypeBorrow) {
            // Keep the view mode in an optional iterator item. A scalar
            // payload alone would lose both indirection and exclusivity.
            let view = if syntax.kind.is(NodeKind.TypeSources) {
                node(source.syntax, child(source.syntax, syntax, 0u32))
            } else { syntax }
            if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32,
                let payload = node(source.syntax, child(source.syntax, view, 0u32)),
                payload.kind.is(NodeKind.TypeName),
                primitive_scalar(read bytes[payload.span.begin as usize..payload.span.end as usize]).is_present(),
                let present(tid) = declarations[module_index].typed_annotations.get(view.span.begin),
                let present(optional) = store.find_optional_data(nylon_types.CopyPayload.Store(*tid)) {
                return optional
            }
            let inner = try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index, syntax, true, false, true, true)
            let payload = if let present((id, product_access)) = store.product_place(inner) {
                    // `(mut V from a)?` keeps the exclusive place.
                    if let PointerAccess.Mut = product_access { nylon_types.CopyPayload.Store(inner.id()) }
                    else { nylon_types.CopyPayload.ReadProduct(id) }
                } else if let present((id, place_access)) = store.enumeration_place(inner), let PointerAccess.Read = place_access { if declarations[id.module_index].enumerations[id.index].copyable { nylon_types.CopyPayload.Enumeration(id) }
                    else { nylon_types.CopyPayload.ReadEnumeration(id) } } else if let present(s) = inner.scalar() { nylon_types.CopyPayload.Scalar(s) } else if let present(id) = store.product_of(inner) { nylon_types.CopyPayload.Product(id) } else if let present(id) = store.enumeration_of(inner) { nylon_types.CopyPayload.Enumeration(id) } else if let present(id) = store.read_byte_product_of(inner) { nylon_types.CopyPayload.Product(id) } else if let present(shape) = store.erased_of(inner) { nylon_types.CopyPayload.Erased(shape) } else if store.is_text_data(inner) { nylon_types.CopyPayload.Text } else { return store.byte_slice_pointer(PointerAccess.Read) }
            return try read_optional_data(store, declarations, module_index, annotation.span, payload)
        }
        if syntax.kind.is(NodeKind.TypeErased) {
            if let present(shape) = erased_view(declarations, source.syntax, module_index, syntax) {
                return try read_optional_data(store, declarations, module_index, annotation.span, nylon_types.CopyPayload.Erased(shape))
            }
            return store.byte_slice_pointer(PointerAccess.Read)
        }
        if syntax.kind.is(NodeKind.TypeOptional) || syntax.kind.is(NodeKind.TypeOutcome) || syntax.kind.is(NodeKind.TypeTuple) {
            if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) {
                return DataType.Store(*tid)
            }
            let inner_dt = try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index, syntax, true, false, false, allow_owned)
            return try read_optional_data(store, declarations, module_index, annotation.span, nylon_types.CopyPayload.Store(inner_dt.id()))
        }
        let inner = try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index, syntax, true, false, false, allow_owned)
        if let present(payload) = store.copy_payload(inner) { return try read_optional_data(store, declarations, module_index, annotation.span, payload) }
        // An optional raw pointer (`ptr<mut u8>?`) is the optional of that pointer type, the same
        // type a generic `T?` result over the pointer names (`Deque<ptr<mut u8>>.pop_front()`).
        if store.is_thin_pointer(inner) {
            if let present(optional) = store.find_optional_data(nylon_types.CopyPayload.Store(inner.id())) { return optional }
            if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) { return DataType.Store(*tid) }
        }
        return store.byte_slice_pointer(PointerAccess.Read)
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(annotation.span, CheckReason.InvalidOutcomeArguments) }
        let ok_syntax = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_syntax = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if ok_syntax.kind.is(NodeKind.TypeOutcome) || err_syntax.kind.is(NodeKind.TypeOutcome) {
            if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) {
                return DataType.Store(*tid)
            }
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedNestedOutcome)
        }
        let ok = try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index, ok_syntax, true, false, false, allow_owned)
        let err = try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index, err_syntax, true, false, false, allow_owned)
        let ok_payload = if let present(p) = store.effect_payload(ok) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.U64)) }
        let err_payload = if let present(p) = store.effect_payload(err) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.U64)) }
        if let present(dt) = store.find_outcome_data(OutcomeType(ok_payload, err_payload)) { return dt }
        if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) { return DataType.Store(*tid) }
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedOutcomeType)
    }
    if annotation.kind.is(NodeKind.TypeGroup) {
        return try signature_type(store, sources, declarations, layouts, mounts, libraries, module_index,
            node(source.syntax, child(source.syntax, annotation, 0u32)), permits_aggregate, result, implicit_read, allow_owned)
    }
    if annotation.kind.is(NodeKind.TypeName) &&
        read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" {
        return DataType.from_scalar(Scalar.Never)
    }
    if permits_aggregate, let present(pointee) = try static_read_pointee(bytes, source.syntax, annotation) {
        if byte_slice_annotation(bytes, source.syntax, pointee) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Static).or_panic() }
        if pointee.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, pointee) {
            return store.find_text_data(SliceBacking.Static).or_panic()
        }
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32 {
        let view = node(source.syntax, child(source.syntax, annotation, 0u32))
        if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32 {
            let access = try operator_span(source.syntax, view)
            let is_mut = read bytes[access.begin as usize..access.end as usize] == b"mut"
            let inner = node(source.syntax, child(source.syntax, view, 0u32))
            if inner.kind.is(NodeKind.TypeSlice) {
                if !is_mut && byte_slice_annotation(bytes, source.syntax, inner) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic() }
                if !is_mut && inner.children.end - inner.children.begin == 1u32 {
                    let elem = node(source.syntax, child(source.syntax, inner, 0u32))
                    if let success(resolved) = capture signature_type(store, sources, declarations, layouts, mounts, libraries,
                        module_index, elem, true, false, false, true),
                        let present(se) = store.slice_element_from_data(resolved),
                        let present(dt) = find_anon_slice(store, se) {
                        return dt
                    }
                }
                return store.byte_slice_pointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
            }
            if inner.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, inner) {
                return if is_mut { store.byte_slice_pointer(PointerAccess.Mut) } else { store.find_text_data(SliceBacking.Anonymous).or_panic() }
            }
            if let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
                if has_byte_tail(store, layouts[id.module_index][id.index]) { return store.read_byte_product(id) }
                return if is_mut { store.place(Pointee.Product(id), PointerAccess.Mut) } else { store.place(Pointee.Product(id), PointerAccess.Read) }
            }
            if let success(Pointee.Scalar(s)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
                return if is_mut { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) }
            }
            if let success(Pointee.Enumeration(e)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
                return if is_mut { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) }
            }
            return store.byte_slice_pointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
        }
        let origin = node(source.syntax, child(source.syntax, annotation, 1u32))
        if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
            if byte_slice_annotation(bytes, source.syntax, view) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Static).or_panic() }
            if view.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, view) {
                return store.find_text_data(SliceBacking.Static).or_panic()
            }
        }
        if implicit_read {
            if byte_slice_annotation(bytes, source.syntax, view) {
                return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic()
            }
            if view.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, view) {
                return store.find_text_data(SliceBacking.Anonymous).or_panic()
            }
            if let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, view) {
                if has_byte_tail(store, layouts[id.module_index][id.index]) { return store.read_byte_product(id) }
                return store.place(Pointee.Product(id), PointerAccess.Read)
            }
            if let success(Pointee.Scalar(s)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, view) {
                return store.place(Pointee.Scalar(s), PointerAccess.Read)
            }
            if let success(Pointee.Enumeration(e)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, view) {
                return store.place(Pointee.Enumeration(e), PointerAccess.Read)
            }
        }
        if !implicit_read {
            if let success(resolved) = capture signature_type(store, sources, declarations, layouts, mounts, libraries,
                module_index, view, permits_aggregate, result, false, allow_owned) {
                return resolved
            }
        }
        return store.byte_slice_pointer(PointerAccess.Read)
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeApply),
        declarations[module_index].product_applications.get(annotation.span.begin).is_none() &&
        declarations[module_index].enum_applications.get(annotation.span.begin).is_none() {
        let base = node(source.syntax, child(source.syntax, annotation, 0u32))
        if base.kind.is(NodeKind.TypeName),
            let present(NominalType.Enumeration(origin)) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, base) {
            return store.enumeration_data(origin)
        }
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeBorrow) && annotation.children.end - annotation.children.begin == 1u32 {
        let access = try operator_span(source.syntax, annotation)
        let is_mut = read bytes[access.begin as usize..access.end as usize] == b"mut"
        let inner = node(source.syntax, child(source.syntax, annotation, 0u32))
        if inner.kind.is(NodeKind.TypeSlice) {
            if !is_mut && byte_slice_annotation(bytes, source.syntax, inner) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic() }
            // `mut [T]` of a non-byte element is the tracked `[T]` slice that `mut xs: [T]` parameters use.
            if inner.children.end - inner.children.begin == 1u32 {
                let elem = node(source.syntax, child(source.syntax, inner, 0u32))
                if let success(resolved) = capture signature_type(store, sources, declarations, layouts, mounts, libraries,
                    module_index, elem, true, false, false, true),
                    !is_mut || !resolved.is_scalar(Scalar.U8),
                    let present(se) = store.slice_element_from_data(resolved),
                    let present(dt) = find_anon_slice(store, se) {
                    return dt
                }
            }
            return store.byte_slice_pointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
        }
        if inner.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, inner) {
            return if is_mut { store.byte_slice_pointer(PointerAccess.Mut) } else { store.find_text_data(SliceBacking.Anonymous).or_panic() }
        }
        if let success(Pointee.Product(id)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
            if has_byte_tail(store, layouts[id.module_index][id.index]) { return store.read_byte_product(id) }
            return if is_mut { store.place(Pointee.Product(id), PointerAccess.Mut) } else { store.place(Pointee.Product(id), PointerAccess.Read) }
        }
        if let success(Pointee.Scalar(s)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
            return if is_mut { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) }
        }
        if let success(Pointee.Enumeration(e)) = capture product_pointee(sources, declarations, mounts, libraries, module_index, none, inner) {
            return if is_mut { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) }
        }
        return store.byte_slice_pointer(if is_mut { PointerAccess.Mut } else { PointerAccess.Read })
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        let parsed = read source.syntax
        let access = try thin_pointer_access(bytes, parsed, annotation)
        let pointee = node(parsed, child(parsed, annotation, 0u32))
        if pointee.kind.is(NodeKind.TypeSlice) {
            if byte_slice_annotation(bytes, parsed, pointee) { return store.byte_slice_pointer(access) }
            if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) {
                return DataType.Store(*tid)
            }
            return store.byte_slice_pointer(access)
        }
        if pointee.kind.is(NodeKind.TypeErased) {
            if let present(shape) = erased_view(declarations, parsed, module_index, pointee) {
                return store.erased_data(shape)
            }
            return store.byte_slice_pointer(access)
        }
        if pointee.kind.is(NodeKind.TypePointer) {
            return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.Usize)))
        }
        if pointee.kind.is(NodeKind.TypeCallable) {
            return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8)))
        }
        if pointee.kind.is(NodeKind.TypeArray) {
            if let success(arr) = capture scalar_array_annotation(bytes, source.syntax, pointee) {
                return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Array(arr)))
            }
            if let present(tid) = declarations[module_index].typed_annotations.get(pointee.span.begin) {
                return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(*tid)))
            }
            return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Array(try scalar_array_annotation(bytes, source.syntax, pointee))))
        }
        if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts, libraries, module_index, pointee) {
            return store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(scalar)))
        }
        if pointee.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, pointee) {
            return store.byte_slice_pointer(access)
        }
        let target = if pointee.kind.is(NodeKind.TypeName) &&
            read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Never" {
            Pointee.Scalar(Scalar.Never)
        } else if pointee.kind.is(NodeKind.TypeOptional) {
            let inner_dt = try signature_type(store, sources, declarations, layouts, mounts, libraries,
                module_index, pointee, true, false, false, true)
            if let present(payload) = store.optional_payload_of(inner_dt) {
                Pointee.from_optional(payload)
            } else if let DataType.Store(tid) = inner_dt {
                Pointee.Store(tid)
            } else { throw unsupported_reason(pointee.span, CheckReason.UnsupportedPointerPointee) }
        } else { try product_pointee(sources, declarations, mounts, libraries, module_index, none, pointee) }
        if !thin_pointee(store, target, layouts) { throw unsupported_reason(pointee.span, CheckReason.UnsupportedPointerPointee) }
        return store.thin_pointer(nylon_types.ThinPointer(access, target))
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, source.syntax, annotation) {
            if let present(dt) = store.find_array_data(arr) { return dt }
            if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) { return DataType.Store(*tid) }
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField)
        }
        if let present(tid) = declarations[module_index].typed_annotations.get(annotation.span.begin) {
            return DataType.Store(*tid)
        }
        let _ = try scalar_array_annotation(bytes, source.syntax, annotation)
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField)
    }
    if permits_aggregate && implicit_read && annotation.kind.is(NodeKind.TypeName),
        let present(NominalType.Interface(_)) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, annotation) {
        return store.byte_slice_pointer(PointerAccess.Read)
    }
    if annotation.kind.is(NodeKind.TypeName),
        let present(NominalType.Alias(id)) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, annotation),
        let AliasState.ResolvedBorrow(access, pointee) = declarations[id.module_index].aliases[id.index].state {
        return match pointee {
            Pointee.Scalar(s) => if let PointerAccess.Mut = access { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) },
            Pointee.Product(p) => {
                if has_byte_tail(store, layouts[p.module_index][p.index]) { store.read_byte_product(p) }
                else if let PointerAccess.Mut = access { store.place(Pointee.Product(p), PointerAccess.Mut) }
                else { store.place(Pointee.Product(p), PointerAccess.Read) }
            },
            Pointee.Enumeration(e) => if let PointerAccess.Mut = access { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) },
            _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedBorrowedAlias) }
        }
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeBorrow) && annotation.children.end - annotation.children.begin == 1u32 {
        let access = try thin_pointer_access(bytes, source.syntax, annotation)
        let inner = node(source.syntax, child(source.syntax, annotation, 0u32))
        if inner.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, inner) {
            return if let PointerAccess.Mut = access { store.byte_slice_pointer(PointerAccess.Mut) } else { store.find_text_data(SliceBacking.Anonymous).or_panic() }
        }
        let target = try product_pointee(sources, declarations, mounts, libraries, module_index, none, inner)
        return match target {
            Pointee.Scalar(s) => if let PointerAccess.Mut = access { store.place(Pointee.Scalar(s), PointerAccess.Mut) } else { store.place(Pointee.Scalar(s), PointerAccess.Read) },
            Pointee.Product(p) => {
                if has_byte_tail(store, layouts[p.module_index][p.index]) { store.read_byte_product(p) }
                else if let PointerAccess.Mut = access { store.place(Pointee.Product(p), PointerAccess.Mut) }
                else { store.place(Pointee.Product(p), PointerAccess.Read) }
            },
            Pointee.Enumeration(e) => if let PointerAccess.Mut = access { store.enumeration_data(e) } else { store.place(Pointee.Enumeration(e), PointerAccess.Read) },
            _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedBorrowPointee) }
        }
    }
    let target = try product_pointee(sources, declarations, mounts, libraries, module_index, none, annotation)
    match target {
        Pointee.Scalar(scalar) => DataType.from_scalar(scalar),
        Pointee.Product(id) => {
            let c_layout = declarations[id.module_index].products[id.index].c_layout
            if has_byte_tail(store, layouts[id.module_index][id.index]) {
                if implicit_read { return store.read_byte_product(id) }
                throw CheckError(CheckPhase.Type, annotation.span, "unsized product requires a readonly view")
            }
            if (!permits_aggregate && !c_layout) || (!c_layout && !layouts[id.module_index][id.index].value_eligible &&
                !layouts[id.module_index][id.index].read_eligible &&
                !(allow_owned && (owned_product_value(store, declarations, layouts, id) || layouts[id.module_index][id.index].layout.is_present()))) {
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedProductSignature)
            }
            store.product_data(id)
        },
        Pointee.Enumeration(id) => {
            let enumeration = read declarations[id.module_index].enumerations[id.index]
            let data = store.enumeration_data(id)
            if enumeration.variants.is_empty() ||
                (!permits_aggregate && !store.is_c_value(data)) ||
                (!enumeration.copyable && !(allow_owned && (enumeration.value_eligible || enumeration.payload_layout.is_present())) &&
                    !store.is_c_value(data)) {
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumerationSignature)
            }
            data
        },
        other => store.pointee_value_type(other)
    }
}

pub fn receiver_borrow_payload(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let lifetime = node(parsed, child(parsed, annotation, 1u32)).span
    if read bytes[lifetime.begin as usize..lifetime.end as usize] != b"self" { return none }
    try single_read_payload(bytes, parsed, annotation)
}

internal fn single_read_payload(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let view = node(parsed, child(parsed, annotation, 0u32))
    if !view.kind.is(NodeKind.TypeBorrow) || view.children.end - view.children.begin != 1u32 { return none }
    let access = try operator_span(parsed, view)
    if read bytes[access.begin as usize..access.end as usize] != b"read" { return none }
    present(child(parsed, view, 0u32))
}

internal fn receiver_borrow_product(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, product: ProductId?, inner: SyntaxNode): ProductId throws CheckError {
    let Pointee.Product(id) = try product_pointee(sources, declarations, mounts, libraries, owner, product, inner) else {
        throw unsupported_reason(inner.span, CheckReason.UnsupportedReceiverProduct)
    }
    let target = read layouts[id.module_index][id.index]
    if target.layout.is_none() && !has_byte_tail(store, target) { throw unsupported_reason(inner.span, CheckReason.UnsupportedReceiverProduct) }
    id
}

internal fn inherited_read_contract(read declarations: List<Declarations>, bound: interfaces.InterfaceId,
    read method: List<u8>, span: Span): interfaces.InterfaceId throws CheckError {
    if declarations[bound.module_index].interfaces.read_contract(bound.index, method).is_present() { return bound }
    var pending = List<interfaces.InterfaceId>()
    for parent in declarations[bound.module_index].interfaces.parents(bound.index) { pending.push(parent.contract) }
    var visited = Set<(usize, usize)>()
    var selected: interfaces.InterfaceId? = none
    while let present(parent) = pending.pop() {
        if !visited.insert((parent.module_index, parent.index)) { continue }
        let table = read declarations[parent.module_index].interfaces
        if table.read_contract(parent.index, method).is_present() {
            if selected.is_present() {
                throw CheckError(CheckPhase.Type, span, "method is ambiguous across superinterfaces")
            }
            selected = present(parent)
        } else {
            for ancestor in table.parents(parent.index) { pending.push(ancestor.contract) }
        }
    }
    let present(result) = selected else {
        throw CheckError(CheckPhase.Type, span, "method is not declared by the interface bound")
    }
    result
}

// A view of an erased value (`any I`, `read any I`, `mut any I from r`, grouped): its erased shape.
// Owner forms (`heap any I`, ...) are library products and are not views.
internal fn erased_view(read declarations: List<Declarations>, read parsed: Parsed, module_index: usize, annotation: SyntaxNode): usize? {
    var current = annotation
    loop {
        if current.kind.is(NodeKind.TypeErased) {
            if let present(shape) = declarations[module_index].erased_types.get(current.span.begin) { return present(*shape) }
            return none
        }
        if (current.kind.is(NodeKind.TypeBorrow) || current.kind.is(NodeKind.TypeSources) || current.kind.is(NodeKind.TypeGroup)) &&
            current.children.end > current.children.begin {
            current = node(parsed, child(parsed, current, 0u32))
            continue
        }
        return none
    }
}
