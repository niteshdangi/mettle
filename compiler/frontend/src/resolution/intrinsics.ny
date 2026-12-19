import alloc.vec.List;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, CheckedDefinition, ConstantType, Context, Fact, GenericArgument, NominalType, SourceFile, ValueType,
    byte_input_source, child, has_byte_tail, name, node, require_type, scalar_type };
import super.super.syntax_access.unsupported_reason;
import super.super.types.type_resolution.copy_payload_from_pointee;
import super.super.types.nominal_types.{ annotation_nominal, atomic_scalar, product_pointee };
import super.super.types.layout_queries.{ field_layout, optional_payload_layout, outcome_layout };
import super.super.declaration.declaration_syntax.generic_parameter;
import super.super.generics.generic_bodies.body_helpers.{ generic_type_argument, require_call_safety }
import super.name_lookup.{ constant_target, declared_module, function_target, imported_module, module_target, shadows_library };
import super.super.generics.specialization.call_arguments.{ generic_call_argument }
import super.super.checking.places.{ cell_payload, checked_fact, checked_place, field_value_base, indexed_loan_base, loan_place, ungroup };
import super.super.checking.loans.LoanMode;
import super.super.checking.body_checking.{ check_body, expression };
import super.super.checking.value_checks.is_immutable_static_decl;
import super.super.declaration.constants.eval_nodes.scalar_expression;

internal fn operator_span(read parsed: Parsed, item: SyntaxNode): Span throws CheckError {
    let present(operation) = item.operation else { throw unsupported_reason(item.span, CheckReason.UnsupportedIntrinsic) }
    parsed.tokens[operation as usize].span
}

internal fn unshadowed_core<region r>(read context: Context<region r>, read body: Body, read spelling: List<u8>,
    definition_scope: usize? = none): bool {
    let scope = if let present(scope) = definition_scope { scope } else { context.owner.module_index }
    (definition_scope.is_present() || context.resolve(body, spelling).is_none()) &&
        unshadowed_core_module(context, scope, spelling)
}

internal fn unshadowed_core_module<region r>(read context: Context<region r>, scope: usize, read spelling: List<u8>): bool {
    spelling.as_slice() == b"core" && !context.package_mounts[context.sources[scope].package_index].contains_key(spelling) &&
        (!shadows_library(context.sources, scope, spelling) || core_overlay_keeps_intrinsics(context, scope, spelling)) &&
        imported_module(context.declarations, scope, spelling).is_none()
}

// A local `module core` that only declares non-intrinsic modules (such as `iter` or `ops`) overlays
// those protocols; the library's intrinsic namespaces (`core.ptr`, `core.mem`, ...) stay reachable.
fn core_overlay_keeps_intrinsics<region r>(read context: Context<region r>, scope: usize, read spelling: List<u8>): bool {
    var root = scope
    while let present(parent) = context.sources[root].parent { root = parent }
    let found = if let present(link) = declared_module(context.sources, scope, spelling) {
        present(link)
    } else {
        declared_module(context.sources, root, spelling)
    }
    let present(overlay) = found else { return false }
    let modules = read context.sources[overlay.index].modules
    !modules.contains_key(b"intrinsics".to_vec()) && !modules.contains_key(b"ptr".to_vec()) &&
        !modules.contains_key(b"mem".to_vec()) && !modules.contains_key(b"cell".to_vec()) &&
        !modules.contains_key(b"pin".to_vec()) && !modules.contains_key(b"hint".to_vec()) &&
        !modules.contains_key(b"slice".to_vec()) && !modules.contains_key(b"arch".to_vec()) &&
        !modules.contains_key(b"sync".to_vec()) && !modules.contains_key(b"any".to_vec()) &&
        !modules.contains_key(b"marker".to_vec())
}

internal fn intrinsic_root<region r>(read context: Context<region r>, callee: SyntaxNode, read expected: [u8],
    read family: [u8]): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !callee.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, child(parsed, callee, 0u32))
    if !base.kind.is(NodeKind.Field) { return none }
    let root = node(parsed, child(parsed, base, 0u32))
    if !root.kind.is(NodeKind.Name) { return none }
    let operation = try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))
    if operation.as_slice() != expected { return none }
    let namespace = try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))
    if namespace.as_slice() != family { return none }
    present(try name(bytes, parsed, root))
}

internal fn intrinsic_path<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    read expected: [u8], definition_scope: usize? = none, read family: [u8] = b"intrinsics"): bool throws CheckError {
    let present(root) = take try intrinsic_root(context, callee, expected, family) else { return false }
    unshadowed_core(context, body, root, definition_scope)
}

internal fn atomic_path<region r>(read context: Context<region r>, owner: SyntaxNode, read member: [u8]): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var path = owner
    for index in 0u32..3u32 {
        if !path.kind.is(NodeKind.Field) { return none }
        let part = node(parsed, child(parsed, path, 1u32))
        let present(spelling) = take parsed.tokens[part.tokens.begin as usize].identifier(bytes) else { return none }
        if !(if index == 0u32 { spelling.as_slice() == member }
            else if index == 1u32 { spelling.as_slice() == b"atomic" }
            else { spelling.as_slice() == b"sync" }) { return none }
        path = node(parsed, child(parsed, path, 0u32))
    }
    if !path.kind.is(NodeKind.Name) { return none }
    let root = try name(bytes, parsed, path)
    if !unshadowed_core_module(context, context.owner.module_index, root) || !context.libraries.contains_key(root) { return none }
    present(take root)
}

// True when `path` names `core.ptr.<name>` and `core` is not shadowed.
internal fn core_ptr_fn<region r>(read context: Context<region r>, path: SyntaxNode, read name: [u8]): bool throws CheckError {
    let present(root) = take try intrinsic_root(context, path, name, b"ptr") else { return false }
    unshadowed_core_module(context, context.owner.module_index, root)
}

internal fn atomic_pointer_initializer<region r>(read context: Context<region r>, id: NodeId, expected: Scalar): nylon_types.StaticInitializer throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native atomic static initialization requires AtomicPtr.new with a constant pointer or integer expression")
    if !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !callee.kind.is(NodeKind.Field) || arguments.children.end - arguments.children.begin != 1u32 ||
        (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { throw invalid }
    let owner = node(parsed, child(parsed, callee, 0u32))
    let pointee = if owner.kind.is(NodeKind.GenericApply) {
        if (try atomic_path(context, node(parsed, child(parsed, owner, 0u32)), b"AtomicPtr")).is_none() { throw invalid }
        try atomic_scalar(bytes, parsed, node(parsed, child(parsed, owner, 1u32)))
    } else if (try atomic_path(context, owner, b"AtomicPtr")).is_present() {
        expected
    } else { throw invalid }
    if !pointee.is(expected) {
        throw CheckError(CheckPhase.Type, item.span, "atomic pointer initializer does not match the declared pointee")
    }
    let arg_id = child(parsed, arguments, 0u32)
    let arg = node(parsed, ungroup(parsed, arg_id))
    if arg.kind.is(NodeKind.Call) {
        let null = node(parsed, child(parsed, arg, 0u32))
        let args = node(parsed, child(parsed, arg, 1u32))
        if null.kind.is(NodeKind.GenericApply) {
            let path = node(parsed, child(parsed, null, 0u32))
            let is_null = (try core_ptr_fn(context, path, b"null_mut")) || (try core_ptr_fn(context, path, b"null"))
            if is_null {
                if args.children.end != args.children.begin { throw invalid }
                let actual = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, null, 1u32)))
                if !actual.is(pointee) || !actual.is(expected) {
                    throw CheckError(CheckPhase.Type, arg.span, "atomic pointer initializer does not match the declared pointee")
                }
                return nylon_types.StaticInitializer.AtomicNull(expected)
            }
            let is_wp = (try core_ptr_fn(context, path, b"without_provenance_mut")) || (try core_ptr_fn(context, path, b"without_provenance"))
            if is_wp {
                if args.children.end - args.children.begin != 1u32 { throw invalid }
                let actual = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, null, 1u32)))
                if !actual.is(pointee) || !actual.is(expected) {
                    throw CheckError(CheckPhase.Type, arg.span, "atomic pointer initializer does not match the declared pointee")
                }
                let bits = try scalar_expression(context, child(parsed, args, 0u32), Scalar.Usize)
                if bits == 0u128 { return nylon_types.StaticInitializer.AtomicNull(expected) }
                return nylon_types.StaticInitializer.AtomicAddress(expected, bits)
            }
        }
    }
    if let present(bits) = try atomic_cast_initializer(context, arg, pointee, expected) {
        if bits == 0u128 { return nylon_types.StaticInitializer.AtomicNull(expected) }
        return nylon_types.StaticInitializer.AtomicAddress(expected, bits)
    }
    try atomic_pointer_expression(context, arg_id, expected)
}

// `expr as *T`: checks the pointee and evaluates the integer operand; absent for other casts.
fn atomic_cast_initializer<region r>(read context: Context<region r>, arg: SyntaxNode, pointee: Scalar,
    expected: Scalar): u128? throws CheckError {
    if !arg.kind.is(NodeKind.Cast) { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let target_ann = node(parsed, child(parsed, arg, 1u32))
    if !target_ann.kind.is(NodeKind.TypePointer) { return none }
    let actual = try scalar_type(bytes, node(parsed, child(parsed, target_ann, 0u32)))
    if !actual.is(pointee) || !actual.is(expected) {
        throw CheckError(CheckPhase.Type, arg.span, "atomic pointer initializer does not match the declared pointee")
    }
    present(try scalar_expression(context, child(parsed, arg, 0u32), Scalar.Usize))
}

// Any other initializer: a mutable or read pointer expression, else an integer address.
fn atomic_pointer_expression<region r>(read context: Context<region r>, arg_id: NodeId, expected: Scalar): nylon_types.StaticInitializer throws CheckError {
    let span = node(context.source.syntax, arg_id).span
    let parsed = read context.source.syntax
    let arg = node(parsed, ungroup(parsed, arg_id))
    if arg.kind.is(NodeKind.Call) {
        let callee = node(parsed, child(parsed, arg, 0u32))
        let from_ref = try core_ptr_fn(context, callee, b"from_ref")
        let from_mut = try core_ptr_fn(context, callee, b"from_mut")
        if from_ref || from_mut {
            let args = node(parsed, child(parsed, arg, 1u32))
            if args.children.end - args.children.begin == 1u32 {
                let target = node(parsed, ungroup(parsed, child(parsed, args, 0u32)))
                if target.kind.is(NodeKind.Name),
                    let present(index) = try constant_target(context, context.owner.module_index, try name(context.source.bytes.as_slice(), parsed, target), target.span),
                    let ConstantType.StaticScalar(sc, slot) = context.constants[index].ty,
                    sc.is(expected) && context.constants[index].is_static {
                    if from_mut && (!context.constants[index].mutable || is_immutable_static_decl(context, context.constants[index])) {
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot borrow immutable static storage as mutable", CheckReason.MutableStaticBorrow)
                    }
                    return nylon_types.StaticInitializer.AtomicRelocation(expected, slot)
                }
            }
            throw CheckError(CheckPhase.Feature, span, "atomic static pointer relocation requires a named scalar static")
        }
    }
    let ptr_expected = ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(expected))))
    match capture check_body(context, arg_id, ptr_expected, true, true) {
        success(_) => { throw CheckError(CheckPhase.Feature, span, "atomic static pointer relocation is not implemented") },
        failure(_) => {}
    }
    let read_ptr_expected = ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(expected))))
    match capture check_body(context, arg_id, read_ptr_expected, true, true) {
        success(_) => { throw CheckError(CheckPhase.Feature, span, "atomic static pointer relocation is not implemented") },
        failure(_) => {}
    }
    let bits = try scalar_expression(context, arg_id, Scalar.Usize)
    if bits == 0u128 { nylon_types.StaticInitializer.AtomicNull(expected) }
    else { nylon_types.StaticInitializer.AtomicAddress(expected, bits) }
}

internal fn unsafe_cell_new_call<region r>(read context: Context<region r>, callee: SyntaxNode): bool throws CheckError {
    if !callee.kind.is(NodeKind.Field) { return false }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { return false }
    var owner = node(parsed, child(parsed, callee, 0u32))
    if owner.kind.is(NodeKind.GenericApply) {
        owner = node(parsed, child(parsed, owner, 0u32))
    }
    if owner.kind.is(NodeKind.Field) {
        let present(root) = take try intrinsic_root(context, owner, b"UnsafeCell", b"cell") else { return false }
        return unshadowed_core_module(context, context.owner.module_index, root)
    }
    if owner.kind.is(NodeKind.Name),
        let present(imported) = context.declarations[context.owner.module_index].imports.get(try name(bytes, parsed, owner)),
        let present(NominalType.Product(prod)) = imported.nominal {
        return context.declarations[prod.module_index].products[prod.index].name.as_slice() == b"UnsafeCell" &&
            context.libraries.get(b"core".to_vec()).is_present()
    }
    false
}

internal fn empty_cell_initializer<region r>(read context: Context<region r>, id: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native optional cell initialization requires UnsafeCell.new with a constant initializer")
    let core_name = b"core".to_vec()
    if !unshadowed_core_module(context, context.owner.module_index, core_name) || !context.libraries.contains_key(core_name) ||
        !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !(try unsafe_cell_new_call(context, callee)) || arguments.children.end - arguments.children.begin != 1u32 { throw invalid }
    let arg_id = child(parsed, arguments, 0u32)
    let arg = node(parsed, ungroup(parsed, arg_id))
    if arg.kind.is(NodeKind.None) { return }
    var cell_payload_id: ProductId? = none
    for constant in context.constants {
        if constant.module_index == context.owner.module_index && constant.initializer.index == id.index,
            let ConstantType.StaticOptionalCell(annotation, _) = constant.ty {
            cell_payload_id = present(try cell_payload(context, context.owner.module_index, annotation))
            break
        }
    }
    if let present(payload_id) = cell_payload_id {
        let opt_ty = ValueType.Optional(nylon_types.CopyPayload.Product(payload_id))
        let _ = try check_body(context, arg_id, opt_ty, true, false)
    } else if arg.kind.is(NodeKind.Present) {
        let _ = try check_body(context, child(parsed, arg, 0u32), ValueType.Concrete(Scalar.Unit), true, false)
    } else {
        throw invalid
    }
}

internal fn type_query<region r>(read context: Context<region r>, callee: SyntaxNode): (List<u8>, bool)? throws CheckError {
    let identity = try intrinsic_root(context, callee, b"type_id", b"intrinsics")
    if identity.is_present() { return present(((take identity).or_panic(), true)) }
    let present(root) = take try intrinsic_root(context, callee, b"type_name", b"intrinsics") else { return none }
    present((take root, false))
}

internal fn macro_reference_scope(read source: SourceFile, offset: u32): usize? {
    let references = read source.macro_references
    let position = references.partition_point(fn(read entry: (u32, usize)): bool { entry.0 < offset })
    if position < references.len() && references[position].0 == offset { present(references[position].1) } else { none }
}

internal fn caller_location<region r>(read context: Context<region r>, callee: SyntaxNode,
    arguments: SyntaxNode, scope: usize): ProductId throws CheckError {
    let parsed = read context.source.syntax
    let invalid = CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    let type_argument = CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    let generics = node(parsed, child(parsed, callee, 1u32))
    if generics.children.end - generics.children.begin != 1u32 { throw type_argument }
    let argument = node(parsed, child(parsed, generics, 0u32))
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 {
        throw type_argument
    }
    if arguments.children.begin != arguments.children.end { throw invalid }
    let annotation = node(parsed, child(parsed, argument, 0u32))
    let target = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
        scope, none, annotation)
    let Pointee.Product(id) = target else { throw invalid }
    let state = read context.layouts[id.module_index][id.index]
    if !state.value_eligible || state.fields.len() != 3usize { throw invalid }
    let present((Pointee.Scalar(Scalar.U8), SliceBacking.Static)) = context.types.store.field_slice_of(state.fields[0usize].field_type) else { throw invalid }
    let ft1 = state.fields[1usize].field_type.id()
    if !DataType.Store(ft1).is_scalar(Scalar.U64) { throw invalid }
    let ft2 = state.fields[2usize].field_type.id()
    if !DataType.Store(ft2).is_scalar(Scalar.U64) { throw invalid }
    id
}

internal fn pointer_method<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    path: SyntaxNode): Binding? throws CheckError {
    let parsed = read context.source.syntax
    if !path.kind.is(NodeKind.Field) { return none }
    let span = node(parsed, child(parsed, path, 1u32)).span
    let spelling = read context.source.bytes.as_slice()[span.begin as usize..span.end as usize]
    let generic = callee.kind.is(NodeKind.GenericApply)
    let base_id = child(parsed, path, 0u32)
    let method = if generic && spelling == b"cast" { Binding.PointerCast }
        else if !generic && (spelling == b"cast_mut" || spelling == b"cast_const") {
            if let present(fact) = checked_fact(body, ungroup(parsed, base_id)) {
                if let present(ValueType.RawBytePointer(_, _)) = fact.scalar {
                    Binding.PointerCast
                } else { return none }
            } else { return none }
        }
        else if !generic && spelling == b"add" { Binding.PointerAdd }
        else if !generic && spelling == b"read_unaligned" { Binding.PointerReadUnaligned }
        else { return none }
    // A local whose type is a product (`NonNull<T>`) calls its own method, not the raw-pointer intrinsic.
    let base_node = node(parsed, ungroup(parsed, base_id))
    if base_node.kind.is(NodeKind.Name),
        let present(found) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, base_node)) {
        let product_base = match found.scalar {
            present(ValueType.Product(_) | ValueType.ReadProduct(_)) => true,
            present(ValueType.Store(tid)) => context.types.store.product_of(DataType.Store(tid)).is_present(),
            _ => false
        }
        if product_base { return none }
    }
    if try field_value_base(context, body, node(parsed, base_id)) { present(method) }
    else { none }
}

internal fn check_pointer_method<region r>(read context: Context<region r>, mut body: Body,
    method: Binding, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode,
    base: ValueType?, reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let count = arguments.children.end - arguments.children.begin
    let adds = if let Binding.PointerAdd = method { true } else { false }
    let casts = if let Binding.PointerCast = method { true } else { false }
    if count != (if adds { 1u32 } else { 0u32 }) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let pointer = if let present(value) = base {
        let pointer = match value {
            ValueType.Store(tid) => {
                let present(pointer) = context.types.store.thin_pointer_parts(tid) else { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
                if !casts && !adds, let Pointee.Store(inner_tid) = pointer.pointee,
                    context.types.store.is_pointer(inner_tid) {
                    nylon_types.ThinPointer(pointer.access, Pointee.Scalar(Scalar.Usize))
                } else {
                    pointer
                }
            },
            ValueType.DoublePointer(access, _) => nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.Usize)),
            ValueType.ErasedPointer(access, _) => {
                if !casts { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
                nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            },
            ValueType.ByteSlicePointer(access) => {
                if !casts && !adds { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
                nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            },
            ValueType.RawBytePointer(_, _) => {
                if !casts && !adds { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
                nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8))
            },
            _ => { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
        }
        if !casts && !adds {
            let present(scalar) = pointer.scalar() else { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
            if !scalar.has_scalar_storage() { throw unsupported_reason(path.span, CheckReason.UnsupportedPointerMethod) }
        }
        present(pointer)
    } else { none }
    if !casts && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
    }
    if adds {
        let index = child(parsed, arguments, 0u32)
        let offset = try expression(context, mut body, index, reachable && base.is_present())
        try require_type(context.types.store, mut body, offset, ValueType.Concrete(Scalar.Usize), node(parsed, index).span)
        if offset.is_none() { return none }
    }
    if casts && !callee.kind.is(NodeKind.GenericApply) {
        let present(pointer) = pointer else { return none }
        let mspan = node(parsed, child(parsed, path, 1u32)).span
        let mspell = read context.source.bytes.as_slice()[mspan.begin as usize..mspan.end as usize]
        let new_access = if mspell == b"cast_mut" { PointerAccess.Mut } else { PointerAccess.Read }
        return present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(new_access, pointer.pointee))))
    }
    let target = if casts {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, callee.span, "pointer cast requires exactly one type argument")
        }
        let argument = node(parsed, child(parsed, types, 0u32))
        if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
            argument.children.end - argument.children.begin != 1u32 {
            throw unsupported_reason(argument.span, CheckReason.UnsupportedPointerCastTarget)
        }
        let inner = node(parsed, child(parsed, argument, 0u32))
        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32,
            let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let success(sp) = take capture name(context.source.bytes.as_slice(), parsed, node(parsed, child(parsed, inner, 0u32))),
            let present(ident) = subs.get(sp) {
            let ident_val = *ident
            let store = read context.types.store
            if let present(cp) = store.identity_optional_payload(ident_val) {
                present(Pointee.from_optional(cp))
            } else if let present(pt) = store.identity_slice_element(ident_val) {
                present(pt)
            } else if let present(pt) = store.identity_pointee(ident_val) {
                present(pt)
            } else if ident_val.is_unknown() || store.identity_is_erased(ident_val) || store.identity_is_text(ident_val) {
                present(Pointee.Scalar(Scalar.U8))
            } else {
                present(Pointee.Store(ident_val.id()))
            }
        } else if inner.kind.is(NodeKind.TypeApply) || !context.type_arguments.is_empty() && inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 && {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if let present(gs) = scope.function_headers[origin].generics.as_view(),
                let success(present(_)) = capture generic_parameter(context.source.bytes.as_slice(), parsed, inner, gs.names) { true } else { false }
        } {
            let resolved_arg = try generic_call_argument(context, inner)
            let store = read context.types.store
            if let GenericArgument.Store(tid) = resolved_arg {
                let ident = TypeIdentity.Store(tid)
                if let present(cp) = store.identity_optional_payload(ident) {
                    present(Pointee.from_optional(cp))
                } else if let present(pt) = store.identity_slice_element(ident) {
                    present(pt)
                } else if let present(pt) = store.identity_pointee(ident) {
                    present(pt)
                } else if ident.is_unknown() || store.identity_is_erased(ident) || store.identity_is_text(ident) {
                    present(Pointee.Scalar(Scalar.U8))
                } else {
                    present(Pointee.Store(tid))
                }
            } else { present(Pointee.Scalar(Scalar.U8)) }
        } else if let success(scalar) = capture scalar_type(context.source.bytes.as_slice(), inner), scalar.has_scalar_storage() {
            present(Pointee.Scalar(scalar))
        } else if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, inner) {
            present(pt)
        } else { throw unsupported_reason(argument.span, CheckReason.UnsupportedPointerCastTarget) }
    } else { none }
    let present(pointer) = pointer else { return none }
    if let present(pt) = target {
        let resolved_pt = if let Pointee.Store(tid) = pt,
            context.types.store.find_thin_pointer(nylon_types.ThinPointer(pointer.access, pt)).is_none() {
            if context.types.store.is_pointer(tid) { Pointee.Scalar(Scalar.Usize) }
            else { Pointee.Scalar(Scalar.U8) }
        } else {
            pt
        }
        present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(pointer.access, resolved_pt))))
    }
    else if adds {
        if let present(ValueType.RawBytePointer(_, _)) = base {
            present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)))))
        } else { base }
    }
    else { present(ValueType.Concrete(pointer.scalar().or_panic())) }
}

internal fn pointer_pointee(read store: nylon_types.TypeStore, value: ValueType, require_mut: bool, span: Span): ValueType throws CheckError {
    match value {
        ValueType.Store(tid) => {
            if !store.is_pointer(tid) {
                throw CheckError(CheckPhase.Type, span, "expected a raw pointer")
            }
            let ptr = read store.pointer(tid)
            if require_mut, let nylon_types.store.records.ParameterMode.Read = ptr.mode {
                throw CheckError(CheckPhase.Type, span, "invalid primitive operation or operand types")
            }
            if let present(thin) = store.thin_pointer_parts(tid) {
                ValueType.from_data(store, store.pointee_value_type(thin.pointee))
            } else {
                ValueType.Store(ptr.payload)
            }
        },
        ValueType.DoublePointer(acc, inner) => {
            if require_mut, let PointerAccess.Read = acc {
                throw CheckError(CheckPhase.Type, span, "invalid primitive operation or operand types")
            }
            ValueType.Store(store.thin_pointer_id(inner))
        },
        ValueType.ByteSlicePointer(acc) => {
            if require_mut, let PointerAccess.Read = acc {
                throw CheckError(CheckPhase.Type, span, "invalid primitive operation or operand types")
            }
            ValueType.Concrete(Scalar.U8)
        },
        ValueType.RawBytePointer(_, _) => {
            if require_mut {
                throw CheckError(CheckPhase.Type, span, "invalid primitive operation or operand types")
            }
            ValueType.Concrete(Scalar.U8)
        },
        _ => throw CheckError(CheckPhase.Type, span, "expected a raw pointer")
    }
}

internal fn require_pointer_value_type(read store: nylon_types.TypeStore, mut body: Body, actual: ValueType?, expected: ValueType, span: Span): Unit throws CheckError {
    if let ValueType.Concrete(Scalar.Usize) = expected, let present(act) = actual {
        match act {
            ValueType.Store(tid) => {
                if store.is_pointer(tid) { return }
            },
            ValueType.DoublePointer(_, _) | ValueType.Callable(_) => { return },
            _ => {}
        }
    }
    try require_type(store, mut body, actual, expected, span)
}

fn pointer_module_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, arguments: SyntaxNode, scope: usize?, reachable: bool,
    expected: ValueType?, byte_view: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let is_ptr_write = try intrinsic_path(context, body, path, b"write", scope, b"ptr")
    let is_ptr_read = try intrinsic_path(context, body, path, b"read", scope, b"ptr")
    let is_ptr_read_volatile = try intrinsic_path(context, body, path, b"read_volatile", scope, b"ptr")
    let is_ptr_replace = try intrinsic_path(context, body, path, b"replace", scope, b"ptr")
    let is_ptr_swap = try intrinsic_path(context, body, path, b"swap", scope, b"ptr")
    let is_ptr_copy_ov = try intrinsic_path(context, body, path, b"copy", scope, b"ptr")
    let is_ptr_copy_no = try intrinsic_path(context, body, path, b"copy_nonoverlapping", scope, b"ptr")
    let is_ptr_write_bytes = try intrinsic_path(context, body, path, b"write_bytes", scope, b"ptr")
    let is_ptr_drop = try intrinsic_path(context, body, path, b"drop_in_place", scope, b"ptr")
    let is_mem_forget = try intrinsic_path(context, body, path, b"forget", scope, b"mem")
    let is_mem_drop = try intrinsic_path(context, body, path, b"drop", scope, b"mem")
    let is_hint_cold = (try intrinsic_path(context, body, path, b"cold_path", scope, b"hint")) ||
        (try intrinsic_path(context, body, path, b"spin_loop", scope, b"hint"))
    if is_hint_cold && arguments.children.begin == arguments.children.end {
        let res = present(ValueType.Concrete(Scalar.Unit))
        body.record(id, Fact(res, none, none))
        return true
    }
    let member = node(parsed, child(parsed, path, 1u32)).span
    let spelling = read bytes[member.begin as usize..member.end as usize]
    let writable_slice = spelling == b"from_raw_parts_mut"
    let is_from_raw = (try intrinsic_path(context, body, path, b"from_raw_parts", scope, b"slice")) ||
        (try intrinsic_path(context, body, path, b"from_raw_parts_mut", scope, b"slice")) ||
        {
            if (spelling == b"from_raw_parts" || writable_slice),
                let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(slice_mod) = declared_module(context.sources, *core_root, b"slice".to_vec()),
                let success(m_idx) = capture module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span) {
                m_idx == slice_mod.index
            } else { false }
        }
    if is_ptr_write && arguments.children.end - arguments.children.begin == 2u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let p_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let pv = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        let expected_val = if let present(pa) = pv {
            present(try pointer_pointee(context.types.store, pa, true, node(parsed, p_id).span))
        } else { none }
        let vv = try expression(context, mut body, v_id, reachable && pv.is_present(), false, false, expected_val, false, false, true)
        if let present(exp_v) = expected_val {
            try require_pointer_value_type(context.types.store, mut body, vv, exp_v, node(parsed, v_id).span)
        }
        let res = if vv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(6u8, 0u8, p_id, v_id, NodeId(0u32))), none))
        return true
    }
    if (is_ptr_copy_ov || is_ptr_copy_no) && arguments.children.end - arguments.children.begin == 3u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let s_id = child(parsed, arguments, 0u32)
        let d_id = child(parsed, arguments, 1u32)
        let c_id = child(parsed, arguments, 2u32)
        let sv = try expression(context, mut body, s_id, reachable, false, false, none, false, false, true)
        let src_elem = if let present(sa) = sv {
            present(try pointer_pointee(context.types.store, sa, false, node(parsed, s_id).span))
        } else { none }
        let dv = try expression(context, mut body, d_id, reachable && sv.is_present(), false, false, none, false, false, true)
        if let present(da) = dv {
            // The seed reports a read-only destination at the whole call.
            let dst_elem = try pointer_pointee(context.types.store, da, true, node(parsed, id).span)
            if let present(se) = src_elem {
                try require_type(context.types.store, mut body, present(se), dst_elem, node(parsed, d_id).span)
            }
        }
        let cv = try expression(context, mut body, c_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
        try require_type(context.types.store, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
        let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(7u8, is_ptr_copy_ov as u8, s_id, d_id, c_id)), none))
        return true
    }
    if is_ptr_drop && arguments.children.end - arguments.children.begin == 1u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let p_id = child(parsed, arguments, 0u32)
        let pv = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        if let present(pa) = pv {
            if !(if let ValueType.ErasedPointer(PointerAccess.Mut, _) = pa { true } else { false }) {
                let _ = try pointer_pointee(context.types.store, pa, true, node(parsed, p_id).span)
            }
        }
        let res = if pv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(19u8, 0u8, p_id, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_ptr_write_bytes && arguments.children.end - arguments.children.begin == 3u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let d_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let c_id = child(parsed, arguments, 2u32)
        let dv = try expression(context, mut body, d_id, reachable, false, false, none, false, false, true)
        if let present(da) = dv {
            let _ = try pointer_pointee(context.types.store, da, true, node(parsed, d_id).span)
        }
        let vv = try expression(context, mut body, v_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.U8)))
        try require_type(context.types.store, mut body, vv, ValueType.Concrete(Scalar.U8), node(parsed, v_id).span)
        let cv = try expression(context, mut body, c_id, reachable && vv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
        try require_type(context.types.store, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
        let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(7u8, 2u8, d_id, v_id, c_id)), none))
        return true
    }
    if is_mem_forget && arguments.children.end - arguments.children.begin == 1u32 {
        let a0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
        let res = if av.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(20u8, 1u8, a0, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_mem_drop && arguments.children.end - arguments.children.begin == 1u32 {
        let a0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
        let res = if av.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(20u8, 2u8, a0, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_ptr_swap && arguments.children.end - arguments.children.begin == 2u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let a_id = child(parsed, arguments, 0u32)
        let b_id = child(parsed, arguments, 1u32)
        let av = try expression(context, mut body, a_id, reachable, false, false, none, false, false, true)
        let a_elem = if let present(aa) = av {
            present(try pointer_pointee(context.types.store, aa, true, node(parsed, a_id).span))
        } else { none }
        let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, av, false, false, true)
        if let present(ba) = bv {
            let b_elem = try pointer_pointee(context.types.store, ba, true, node(parsed, b_id).span)
            if let present(ae) = a_elem {
                try require_type(context.types.store, mut body, present(b_elem), ae, node(parsed, b_id).span)
            }
        }
        let res = if bv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(40u8, 0u8, a_id, b_id, NodeId(0u32))), none))
        return true
    }
    if is_ptr_replace && arguments.children.end - arguments.children.begin == 2u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let p_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let p_val = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        let expected_val = if let present(pa) = p_val {
            present(try pointer_pointee(context.types.store, pa, true, node(parsed, p_id).span))
        } else { none }
        let v_val = try expression(context, mut body, v_id, reachable && p_val.is_present(), false, false, expected_val, false, false, true)
        if let present(exp_v) = expected_val {
            try require_pointer_value_type(context.types.store, mut body, v_val, exp_v, node(parsed, v_id).span)
        }
        let res = if v_val.is_present() {
            if expected_val.is_present() { expected_val } else { v_val }
        } else { none }
        body.record(id, Fact(res, present(Binding.Ext(30u8, 0u8, p_id, v_id, NodeId(0u32))), none))
        return true
    }
    if is_from_raw && arguments.children.end - arguments.children.begin == 2u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let p_id = child(parsed, arguments, 0u32)
        let l_id = child(parsed, arguments, 1u32)
        let p_val = try expression(context, mut body, p_id, reachable)
        if let present(pa) = p_val {
            let _ = try pointer_pointee(context.types.store, pa, writable_slice, node(parsed, p_id).span)
        }
        let l_val = try expression(context, mut body, l_id, reachable && p_val.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
        try require_type(context.types.store, mut body, l_val, ValueType.Concrete(Scalar.Usize), node(parsed, l_id).span)
        let res = if !l_val.is_present() { none }
            else if writable_slice, let present(ValueType.Store(tid)) = p_val,
                let present(pointer) = context.types.store.thin_pointer_parts(tid),
                let Pointee.Scalar(Scalar.U8) = pointer.pointee {
                present(ValueType.MutableBytes(SliceBacking.Anonymous))
            }
            else if byte_view { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
            else if let present(ValueType.ByteSlicePointer(acc)) = expected { present(ValueType.ByteSlicePointer(acc)) }
            else if let present(exp) = expected, exp.is_bytes() { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
            else if let present(exp) = expected, let present((se, _)) = exp.slice() {
                present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
            } else if let present(ValueType.Store(tid)) = p_val,
                let present(pt) = context.types.store.thin_pointer_parts(tid),
                let present(se) = SliceElement.from_pointee(pt.pointee) {
                present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
            } else { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
        body.record(id, Fact(res, present(Binding.Ext(8u8, 0u8, p_id, l_id, NodeId(0u32))), none))
        return true
    }
    if (is_ptr_read || is_ptr_read_volatile) && arguments.children.end - arguments.children.begin == 1u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let arg_id = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg_id, reachable, false, false, none, false, false, true)
        if let present(pa) = av {
            let _ = try pointer_pointee(context.types.store, pa, false, node(parsed, arg_id).span)
        }
        let res = match av {
            present(ValueType.DoublePointer(_, inner)) => present(ValueType.Store(context.types.store.thin_pointer_id(inner))),
            present(ValueType.Store(tid)) => if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                present(match thin.pointee {
                    Pointee.Scalar(s) => ValueType.Concrete(s),
                    Pointee.Product(p) => ValueType.Product(p),
                    Pointee.Enumeration(e) => ValueType.Enumeration(e),
                    other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
                })
            } else { present(ValueType.Store(tid)) },
            other => other
        }
        let read_flag: u8 = if is_ptr_read_volatile { 1u8 } else { 0u8 }
        body.record(id, Fact(res, present(Binding.Ext(5u8, read_flag, arg_id, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_ptr_drop || is_mem_forget || is_mem_drop || is_ptr_write || is_ptr_copy_ov || is_ptr_copy_no ||
        is_ptr_write_bytes || is_ptr_swap || is_ptr_replace || is_ptr_read || is_ptr_read_volatile || is_from_raw {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    false
}

fn is_core_arch_path(read bytes: [u8], read parsed: Parsed, path: SyntaxNode): bool throws CheckError {
    if !path.kind.is(NodeKind.Field) { return false }
    let arch_node = node(parsed, child(parsed, path, 0u32))
    if !arch_node.kind.is(NodeKind.Field) { return false }
    let core_arch = node(parsed, child(parsed, arch_node, 0u32))
    if !core_arch.kind.is(NodeKind.Field) { return false }
    let root = node(parsed, child(parsed, core_arch, 0u32))
    if !root.kind.is(NodeKind.Name) { return false }
    (try name(bytes, parsed, root)).as_slice() == b"core" &&
        (try name(bytes, parsed, node(parsed, child(parsed, core_arch, 1u32)))).as_slice() == b"arch"
}

fn arch_vector_kind(ty: ValueType): u8 {
    if let ValueType.Array(arr) = ty {
        if arr.element.is(Scalar.F32) && arr.count == 4usize { return 1u8 }
        if arr.element.is(Scalar.I32) && arr.count == 4usize { return 2u8 }
        if arr.element.is(Scalar.F64) && arr.count == 2usize { return 3u8 }
        if arr.element.is(Scalar.F32) && arr.count == 8usize { return 4u8 }
        if arr.element.is(Scalar.I32) && arr.count == 8usize { return 5u8 }
        if arr.element.is(Scalar.F64) && arr.count == 4usize { return 6u8 }
    }
    0u8
}

fn arch_vector_mismatch(exp: u8, act: u8): read Text from static {
    match (exp, act) {
        (1u8, 2u8) => "expected __m128, found __m128i",
        (1u8, 3u8) => "expected __m128, found __m128d",
        (1u8, 4u8) => "expected __m128, found __m256",
        (1u8, 5u8) => "expected __m128, found __m256i",
        (1u8, 6u8) => "expected __m128, found __m256d",
        (2u8, 1u8) => "expected __m128i, found __m128",
        (2u8, 3u8) => "expected __m128i, found __m128d",
        (2u8, 4u8) => "expected __m128i, found __m256",
        (2u8, 5u8) => "expected __m128i, found __m256i",
        (2u8, 6u8) => "expected __m128i, found __m256d",
        (3u8, 1u8) => "expected __m128d, found __m128",
        (3u8, 2u8) => "expected __m128d, found __m128i",
        (4u8, 5u8) => "expected __m256, found __m256i",
        (4u8, 1u8) => "expected __m256, found __m128",
        (5u8, 4u8) => "expected __m256i, found __m256",
        (5u8, 2u8) => "expected __m256i, found __m128i",
        _ => "vector operand type does not match target operation"
    }
}

fn require_arch_arg<region r>(read context: Context<region r>, mut body: Body, arg_id: NodeId,
    expected_ty: ValueType, reachable: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let arg_span = node(parsed, arg_id).span
    let actual = try expression(context, mut body, arg_id, reachable, false, false, present(expected_ty))
    let present(act_ty) = actual else { return false }
    let exp_kind = arch_vector_kind(expected_ty)
    let act_kind = arch_vector_kind(act_ty)
    if exp_kind != 0u8 && act_kind != 0u8 && exp_kind != act_kind {
        throw CheckError(CheckPhase.Type, arg_span, arch_vector_mismatch(exp_kind, act_kind))
    }
    try require_type(context.types.store, mut body, actual, expected_ty, arg_span)
    true
}

fn check_arch_intrinsic<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, arguments: SyntaxNode, reachable: bool, scope: usize?): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !(try is_core_arch_path(bytes, parsed, path)) { return false }
    let arch_node = node(parsed, child(parsed, path, 0u32))
    let core_arch = node(parsed, child(parsed, arch_node, 0u32))
    let root_name = try name(bytes, parsed, node(parsed, child(parsed, core_arch, 0u32)))
    if !unshadowed_core(context, body, root_name, scope) || !context.libraries.contains_key(root_name) { return false }
    let arch = try name(bytes, parsed, node(parsed, child(parsed, arch_node, 1u32)))
    let op = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
    let arch_word = arch.as_slice()
    let op_word = op.as_slice()
    if arch_word == b"aarch64" {
        if op_word == b"vdupq_n_s32" || op_word == b"vdupq_n_f32" || op_word == b"vdup_n_s32" ||
            op_word == b"vdupq_n_s64" || op_word == b"vaddq_s32" || op_word == b"vaddq_f32" ||
            op_word == b"vsubq_s32" || op_word == b"vmulq_s32" || op_word == b"vld1q_s32" ||
            op_word == b"vst1q_s32" || op_word == b"vgetq_lane_s32" || op_word == b"vget_lane_s32" ||
            op_word == b"vsetq_lane_s32" {
            throw CheckError(CheckPhase.Feature, path.span, "architecture operation is unavailable on this target")
        }
        throw CheckError(CheckPhase.Feature, path.span, "unsupported architecture operation in the initial target inventory")
    }
    if arch_word == b"x86_64" {
        let m128 = ValueType.Array(nylon_types.ScalarArray(Scalar.F32, 4usize))
        let m128i = ValueType.Array(nylon_types.ScalarArray(Scalar.I32, 4usize))
        let m256 = ValueType.Array(nylon_types.ScalarArray(Scalar.F32, 8usize))
        let m256i = ValueType.Array(nylon_types.ScalarArray(Scalar.I32, 8usize))
        let arg_count = arguments.children.end - arguments.children.begin
        var handled = true
        var result_ty: ValueType = ValueType.Concrete(Scalar.Unit)
        if op_word == b"_mm_set1_ps" || op_word == b"_mm_set1_epi32" || op_word == b"_mm_set1_epi64x" ||
            op_word == b"_mm256_set1_ps" || op_word == b"_mm256_set1_epi32" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 1u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            let elem_sc = if op_word == b"_mm_set1_ps" || op_word == b"_mm256_set1_ps" { Scalar.F32 }
                else if op_word == b"_mm_set1_epi64x" { Scalar.I64 } else { Scalar.I32 }
            let _ = try require_arch_arg(context, mut body, child(parsed, arguments, 0u32), ValueType.Concrete(elem_sc), reachable)
            result_ty = if op_word == b"_mm_set1_ps" { m128 }
                else if op_word == b"_mm256_set1_ps" { m256 }
                else if op_word == b"_mm256_set1_epi32" { m256i } else { m128i }
        } else if op_word == b"_mm_set_epi32" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 4u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            for idx in 0u32..4u32 {
                let _ = try require_arch_arg(context, mut body, child(parsed, arguments, idx), ValueType.Concrete(Scalar.I32), reachable)
            }
            result_ty = m128i
        } else if op_word == b"_mm_setzero_ps" || op_word == b"_mm_setzero_si128" ||
            op_word == b"_mm256_setzero_ps" || op_word == b"_mm256_setzero_si256" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 0u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            result_ty = if op_word == b"_mm_setzero_ps" { m128 }
                else if op_word == b"_mm256_setzero_ps" { m256 }
                else if op_word == b"_mm256_setzero_si256" { m256i } else { m128i }
        } else if op_word == b"_mm_add_ps" || op_word == b"_mm_sub_ps" || op_word == b"_mm_mul_ps" ||
            op_word == b"_mm_add_epi32" || op_word == b"_mm_sub_epi32" ||
            op_word == b"_mm_and_si128" || op_word == b"_mm_or_si128" || op_word == b"_mm_xor_si128" ||
            op_word == b"_mm256_add_ps" || op_word == b"_mm256_mul_ps" || op_word == b"_mm256_add_epi32" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 2u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            let vec_ty = if op_word == b"_mm_add_ps" || op_word == b"_mm_sub_ps" || op_word == b"_mm_mul_ps" { m128 }
                else if op_word == b"_mm256_add_ps" || op_word == b"_mm256_mul_ps" { m256 }
                else if op_word == b"_mm256_add_epi32" { m256i } else { m128i }
            let _ = try require_arch_arg(context, mut body, child(parsed, arguments, 0u32), vec_ty, reachable)
            let _ = try require_arch_arg(context, mut body, child(parsed, arguments, 1u32), vec_ty, reachable)
            result_ty = vec_ty
        } else if op_word == b"_mm_loadu_ps" || op_word == b"_mm_loadu_si128" || op_word == b"_mm256_loadu_ps" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 1u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            let _ = try expression(context, mut body, child(parsed, arguments, 0u32), reachable)
            result_ty = if op_word == b"_mm_loadu_ps" { m128 }
                else if op_word == b"_mm256_loadu_ps" { m256 } else { m128i }
        } else if op_word == b"_mm_storeu_ps" || op_word == b"_mm_storeu_si128" || op_word == b"_mm256_storeu_ps" {
            if !body.unsafe_context { throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function") }
            if arg_count != 2u32 { throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters") }
            let _ = try expression(context, mut body, child(parsed, arguments, 0u32), reachable)
            let vec_ty = if op_word == b"_mm_storeu_ps" { m128 }
                else if op_word == b"_mm256_storeu_ps" { m256 } else { m128i }
            let _ = try require_arch_arg(context, mut body, child(parsed, arguments, 1u32), vec_ty, reachable)
            result_ty = ValueType.Concrete(Scalar.Unit)
        } else {
            handled = false
        }
        if handled {
            body.record(id, Fact(present(result_ty), none, none))
            return true
        }
        throw CheckError(CheckPhase.Feature, path.span, "unsupported architecture operation in the initial target inventory")
    }
    false
}

internal fn byte_pointer_intrinsic<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool,
    expected: ValueType? = none, byte_view: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let member = if path.kind.is(NodeKind.Field) { node(parsed, child(parsed, path, 1u32)).span } else { path.span }
    let bytes = context.source.bytes.as_slice()
    let quoted = path.kind.is(NodeKind.Field) && member.end - member.begin >= 2u32 &&
        bytes[member.begin as usize] == b'`' && bytes[(member.end - 1u32) as usize] == b'`'
    let trim = quoted as usize
    let spelling = read bytes[(member.begin as usize + trim)..(member.end as usize - trim)]
    if path.kind.is(NodeKind.Field) {
        if try is_core_arch_path(bytes, parsed, path) {
            let scope = macro_reference_scope(context.source, path.span.begin)
            return try check_arch_intrinsic(context, mut body, id, path, arguments, reachable, scope)
        }
        if spelling != b"from_ref" && spelling != b"from_mut" && spelling != b"replace" && spelling != b"transmute" &&
            spelling != b"without_provenance" && spelling != b"without_provenance_mut" && spelling != b"write" &&
            spelling != b"read" && spelling != b"read_volatile" && spelling != b"swap" && spelling != b"copy" &&
            spelling != b"copy_nonoverlapping" && spelling != b"write_bytes" && spelling != b"drop_in_place" &&
            spelling != b"forget" && spelling != b"drop" && spelling != b"from_raw_parts" &&
            spelling != b"from_raw_parts_mut" && spelling != b"assert_unchecked" &&
            spelling != b"unreachable_unchecked" && spelling != b"transmute_copy" &&
            spelling != b"data" && spelling != b"fence" && spelling != b"new" &&
            spelling != b"new_unchecked" && spelling != b"cold_path" && spelling != b"spin_loop" && spelling != b"compiler_fence" { return false }
    } else if !callee.kind.is(NodeKind.Name) ||
        (spelling != b"min" && spelling != b"max" && spelling != b"slice_ptr" && spelling != b"slice_ptr_mut") {
        return false
    }
    try check_byte_pointer_intrinsic(context, mut body, id, callee, path, arguments, reachable, expected, byte_view)
}

fn check_byte_pointer_intrinsic<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool,
    expected: ValueType?, byte_view: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let scope = macro_reference_scope(context.source, path.span.begin)
    let from_view = callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"from_ref", scope, b"ptr"))
    let from_mut = callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"from_mut", scope, b"ptr"))
    let mem_replace = callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"replace", scope, b"mem"))
    let transmute = callee.kind.is(NodeKind.GenericApply) && (try intrinsic_path(context, body, path, b"transmute", scope, b"mem"))
    if callee.kind.is(NodeKind.Field), (try atomic_path(context, path, b"fence")).is_present() ||
        (try atomic_path(context, path, b"compiler_fence")).is_present() {
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let order_id = child(parsed, arguments, 0u32)
        let order_val = try expression(context, mut body, order_id, reachable, false, false, present(ValueType.AtomicOrdering))
        try require_type(context.types.store, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
        if let present(of) = checked_fact(body, ungroup(parsed, order_id)),
            let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Relaxed)) = of.binding {
            throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic fence")
        }
        let res = if order_val.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(54u8, 0u8, order_id, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if callee.kind.is(NodeKind.Field) {
        let member_node = node(parsed, child(parsed, path, 1u32))
        let member_name = try name(bytes, parsed, member_node)
        let member_word = member_name.as_slice()
        if member_word == b"new" || member_word == b"new_unchecked" {
            let owner = node(parsed, child(parsed, path, 0u32))
            var is_pin = false
            if owner.kind.is(NodeKind.Field),
                let present(root) = take try intrinsic_root(context, owner, b"Pin", b"pin"),
                unshadowed_core(context, body, root, scope) {
                is_pin = true
            } else if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(pin_mod) = declared_module(context.sources, *core_root, b"pin".to_vec()),
                let present(pin_sub) = declared_module(context.sources, pin_mod.index, b"Pin".to_vec()),
                let success(owner_mod) = capture module_target(context, body, owner, path.span),
                owner_mod == pin_sub.index {
                is_pin = true
            }
            if is_pin {
                if member_word == b"new_unchecked" {
                    try require_call_safety(true, body.unsafe_context, path.span)
                }
                if arguments.children.end - arguments.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
                }
                let argument = child(parsed, arguments, 0u32)
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                    throw CheckError(CheckPhase.Type, node(parsed, argument).span, "intrinsic calls do not accept named arguments")
                }
                // `mut (*packet).future` pins the value where it is, so it is a place, not a move.
                let value = try expression(context, mut body, argument, reachable, true, false, expected, false, false, true)
                body.record(id, Fact(value, present(Binding.BlackBox(argument)), none))
                return true
            }
        }
        if member_word == b"new" {
            let owner = node(parsed, child(parsed, path, 0u32))
            if owner.kind.is(NodeKind.GenericApply) {
                let inner_owner = node(parsed, child(parsed, owner, 0u32))
                if (try atomic_path(context, inner_owner, b"AtomicPtr")).is_present() {
                    if arguments.children.end - arguments.children.begin != 1u32 {
                        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
                    }
                    let val_id = child(parsed, arguments, 0u32)
                    let val = try expression(context, mut body, val_id, reachable)
                    let res = if val.is_present() { present(ValueType.AtomicPlace(Scalar.Usize)) } else { none }
                    body.record(id, Fact(res, present(Binding.Ext(54u8, 1u8, val_id, NodeId(0u32), NodeId(0u32))), none))
                    return true
                }
            }
            if owner.kind.is(NodeKind.Field) {
                let kind_word = try name(bytes, parsed, node(parsed, child(parsed, owner, 1u32)))
                let kw = kind_word.as_slice()
                if (kw == b"AtomicU128" || kw == b"AtomicI128") &&
                    (try atomic_path(context, owner, kw)).is_present() {
                    throw CheckError(CheckPhase.Feature, path.span,
                        "atomic width is not provided as a target-supported lock-free alias")
                }
                let atomic_sc: Scalar? = if kw == b"AtomicBool" { present(Scalar.Bool) }
                    else if kw == b"AtomicU8" { present(Scalar.U8) }
                    else if kw == b"AtomicI8" { present(Scalar.I8) }
                    else if kw == b"AtomicU16" { present(Scalar.U16) }
                    else if kw == b"AtomicI16" { present(Scalar.I16) }
                    else if kw == b"AtomicU32" { present(Scalar.U32) }
                    else if kw == b"AtomicI32" { present(Scalar.I32) }
                    else if kw == b"AtomicU64" { present(Scalar.U64) }
                    else if kw == b"AtomicI64" { present(Scalar.I64) }
                    else if kw == b"AtomicUsize" { present(Scalar.Usize) }
                    else if kw == b"AtomicIsize" { present(Scalar.Isize) }
                    else { none }
                if let present(sc) = atomic_sc, (try atomic_path(context, owner, kind_word.as_slice())).is_present() {
                    if arguments.children.end - arguments.children.begin != 1u32 {
                        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
                    }
                    let val_id = child(parsed, arguments, 0u32)
                    let val = try expression(context, mut body, val_id, reachable, false, false, present(ValueType.Concrete(sc)))
                    try require_type(context.types.store, mut body, val, ValueType.Concrete(sc), node(parsed, val_id).span)
                    let res = if val.is_present() { present(ValueType.Concrete(sc)) } else { none }
                    body.record(id, Fact(res, present(Binding.Ext(54u8, 1u8, val_id, NodeId(0u32), NodeId(0u32))), none))
                    return true
                }
            }
        }
    }
    if callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"unreachable_unchecked", scope, b"hint")) {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
        }
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, arguments.span, "unreachable_unchecked takes no arguments")
        }
        if body.required_constant {
            throw CheckError(CheckPhase.Constant, path.span, "undefined behavior in constant expression")
        }
        body.record(id, Fact(none, present(Binding.Abort), none))
        return true
    }
    if callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"assert_unchecked", scope, b"hint")) {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let cond_id = child(parsed, arguments, 0u32)
        let cond = try expression(context, mut body, cond_id, reachable, false, false, present(ValueType.Concrete(Scalar.Bool)))
        try require_type(context.types.store, mut body, cond, ValueType.Concrete(Scalar.Bool), node(parsed, cond_id).span)
        if body.required_constant {
            let inner = node(parsed, ungroup(parsed, cond_id))
            if inner.kind.is(NodeKind.Boolean) && bytes[inner.span.begin as usize] == b'f' {
                throw CheckError(CheckPhase.Constant, path.span, "undefined behavior in constant expression")
            }
        }
        let res = if cond.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(91u8, 0u8, cond_id, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"data", scope, b"slice")) {
        // A raw `ptr<read u8>` result goes through the library function, as it did before this intrinsic.
        if let present(ValueType.Store(etid)) = expected,
            let present(expected_pointer) = context.types.store.thin_pointer_parts(etid),
            let Pointee.Scalar(Scalar.U8) = expected_pointer.pointee, let PointerAccess.Read = expected_pointer.access {
            return false
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let slice_id = child(parsed, arguments, 0u32)
        let slice_val = try expression(context, mut body, slice_id, reachable, true, false, none, false, false, true)
        if let present(actual) = slice_val {
            if actual.is_byte_view() || (if let ValueType.ByteArray(_) = actual { true } else { false }) {
                let origin = try byte_input_source(bytes, parsed, body, slice_id)
                let res = present(ValueType.RawBytePointer(none, origin))
                body.record(id, Fact(res, present(Binding.ByteFromRef(slice_id)), none))
                return true
            }
            if let ValueType.MutableBytes(_) = actual {
                let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))))
                body.record(id, Fact(res, present(Binding.Ext(18u8, 0u8, slice_id, NodeId(0u32), NodeId(0u32))), none))
                return true
            }
            let pt = match actual {
                ValueType.TrackedSlice(SliceElement.Scalar(s), _) => present(Pointee.Scalar(s)),
                ValueType.TrackedSlice(SliceElement.Product(p), _) => present(Pointee.Product(p)),
                ValueType.TrackedSlice(SliceElement.Enumeration(e), _) => present(Pointee.Enumeration(e)),
                _ => none
            }
            if let present(pointee) = pt {
                let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, pointee))))
                body.record(id, Fact(res, present(Binding.Ext(18u8, 0u8, slice_id, NodeId(0u32), NodeId(0u32))), none))
                return true
            }
        }
        throw unsupported_reason(node(parsed, slice_id).span, CheckReason.UnsupportedIntrinsicOperand)
    }
    if callee.kind.is(NodeKind.GenericApply) && (try intrinsic_path(context, body, path, b"transmute_copy", scope, b"mem")) {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 { throw unsupported_reason(types.span, CheckReason.UnsupportedIntrinsicTarget) }
        let target_node = try generic_type_argument(parsed, child(parsed, types, 0u32))
        let target_dt = try super.super.types.nominal_types.signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            context.mounts, context.libraries, context.owner.module_index, target_node, true, true, false, false)
        let operand = child(parsed, arguments, 0u32)
        let value = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
        if let present(src_vt) = value, let present(target_sc) = target_dt.scalar() {
            let target_size = target_sc.hosted_layout().size
            let src_size: u64 = match src_vt {
                ValueType.Concrete(sc) => sc.hosted_layout().size,
                ValueType.Integer(_) => 4u64,
                ValueType.Product(p) | ValueType.ReadProduct(p) =>
                    if let present(lo) = context.layouts[p.module_index][p.index].layout.as_view() { lo.size } else { target_size },
                _ => target_size
            }
            if target_size > src_size {
                throw CheckError(CheckPhase.Constant, node(parsed, id).span, "transmute_copy destination is larger than source")
            }
        }
        let res = if value.is_present() { present(ValueType.from_data(context.types.store, target_dt)) } else { none }
        body.record(id, Fact(res, none, none))
        return true
    }
    if from_mut {
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let operand = child(parsed, arguments, 0u32)
        let outer = node(parsed, ungroup(parsed, operand))
        let has_mut = outer.kind.is(NodeKind.Unary) && outer.span.end - outer.span.begin >= 3u32 &&
            read bytes[outer.span.begin as usize..outer.span.begin as usize + 3usize] == b"mut"
        let inner = if has_mut { child(parsed, outer, 0u32) } else { operand }
        let inner_span = node(parsed, inner).span
        let target = node(parsed, ungroup(parsed, inner))
        if target.kind.is(NodeKind.Name), context.resolve(body, try name(bytes, parsed, target)).is_none(),
            let present(index) = try constant_target(context, context.owner.module_index, try name(bytes, parsed, target), target.span),
            let ConstantType.StaticScalar(sc, _) = context.constants[index].ty, context.constants[index].is_static {
            if !context.constants[index].mutable || is_immutable_static_decl(context, context.constants[index]) {
                throw CheckError(CheckPhase.Ownership, target.span, "cannot borrow immutable static storage as mutable", CheckReason.MutableStaticBorrow)
            }
            let value = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
            let res = if value.is_present() {
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc)))))
            } else { none }
            body.record(id, Fact(res, present(Binding.Ext(18u8, 1u8, inner, NodeId(0u32), NodeId(0u32))), none))
            return true
        }
        var from_mut_indexed = false
        if let present(place) = try checked_place(context, mut body, inner) {
            try loan_place(mut body, place, inner, inner, inner_span, reachable, LoanMode.Exclusive)
        } else {
            var root = ungroup(parsed, inner)
            while node(parsed, root).kind.is(NodeKind.Field) || node(parsed, root).kind.is(NodeKind.Group) {
                root = child(parsed, node(parsed, root), 0u32)
            }
            let rn = node(parsed, root)
            if rn.kind.is(NodeKind.Index) {
                let lender = indexed_loan_base(parsed, root)
                if let present(cplace) = try checked_place(context, mut body, lender) {
                    try loan_place(mut body, cplace, inner, lender, inner_span, reachable, LoanMode.Exclusive)
                    from_mut_indexed = true
                }
            } else if !rn.kind.is(NodeKind.Unary) && !rn.kind.is(NodeKind.Call) {
                // Naming the operand comes first: a mutable static outside unsafe is an unsafe error.
                if rn.kind.is(NodeKind.Name) {
                    let _ = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
                }
                throw CheckError(CheckPhase.Ownership, inner_span, "from_mut requires a mutable place")
            }
        }
        let value = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
        let result = match value {
            present(ValueType.Concrete(s)) => present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(s))))),
            present(ValueType.Integer(iv)) => {
                let sc = if let present(ValueType.Store(etid)) = expected,
                    let present(ep) = context.types.store.thin_pointer_parts(etid),
                    let Pointee.Scalar(es) = ep.pointee { es }
                    else { body.integers.known(ValueType.Integer(iv)).or(Scalar.I32) }
                try require_type(context.types.store, mut body, present(ValueType.Integer(iv)), ValueType.Concrete(sc), inner_span)
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc)))))
            },
            present(ValueType.Product(p) | ValueType.MutReceiverResult(p) | ValueType.RegionProduct(p, _)) =>
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Product(p))))),
            present(ValueType.ReadProduct(p)) =>
                if from_mut_indexed { present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Product(p))))) }
                else { throw CheckError(CheckPhase.Ownership, inner_span, "from_mut requires a mutable place") },
            present(ValueType.Enumeration(e)) => present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Enumeration(e))))),
            present(ValueType.Array(a)) => {
                let pt = if let present(ValueType.Store(etid)) = expected,
                    let present(ep) = context.types.store.thin_pointer_parts(etid),
                    let Pointee.Scalar(_) = ep.pointee {
                    Pointee.Scalar(a.element)
                } else if context.types.store.find_thin_pointer(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Array(a))).is_present() {
                    Pointee.Array(a)
                } else {
                    Pointee.Scalar(a.element)
                }
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, pt))))
            },
            present(ValueType.Optional(cp)) => {
                let ptr_tid = context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.from_optional(cp)))
                present(ValueType.Store(ptr_tid))
            },
            present(ValueType.Store(tid)) => {
                let inner_tid = if context.types.store.is_view(tid) {
                    let v = read context.types.store.view(tid)
                    if !from_mut_indexed, let nylon_types.store.records.ParameterMode.Read = v.mode {
                        throw CheckError(CheckPhase.Ownership, inner_span, "from_mut requires a mutable place")
                    }
                    v.payload
                } else {
                    tid
                }
                let ptr_tid = context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Store(inner_tid)))
                present(ValueType.Store(ptr_tid))
            },
            present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) =>
                present(ValueType.ByteSlicePointer(PointerAccess.Mut)),
            present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteSlicePointer(PointerAccess.Read)) =>
                throw CheckError(CheckPhase.Ownership, inner_span, "from_mut cannot create a mutable slice pointer from a read-only view"),
            present(ValueType.ReadByteProduct(_)) =>
                throw CheckError(CheckPhase.Ownership, inner_span, "from_mut requires a mutable place"),
            none => none,
            _ => throw unsupported_reason(inner_span, CheckReason.UnsupportedIntrinsicOperand)
        }
        body.record(id, Fact(result, present(Binding.Ext(18u8, 1u8, inner, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if mem_replace {
        if arguments.children.end - arguments.children.begin != 2u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let dest_arg = child(parsed, arguments, 0u32)
        let outer = node(parsed, ungroup(parsed, dest_arg))
        let has_mut = outer.kind.is(NodeKind.Unary) && outer.span.end - outer.span.begin >= 3u32 &&
            read bytes[outer.span.begin as usize..outer.span.begin as usize + 3usize] == b"mut"
        let inner = if has_mut { child(parsed, outer, 0u32) } else { dest_arg }
        let dest_span = node(parsed, inner).span
        var replace_indexed = false
        if let present(place) = try checked_place(context, mut body, inner) {
            try loan_place(mut body, place, inner, inner, dest_span, reachable, LoanMode.Exclusive)
        } else {
            var root = ungroup(parsed, inner)
            while node(parsed, root).kind.is(NodeKind.Field) || node(parsed, root).kind.is(NodeKind.Group) {
                root = child(parsed, node(parsed, root), 0u32)
            }
            let rn = node(parsed, root)
            if rn.kind.is(NodeKind.Index) {
                let lender = indexed_loan_base(parsed, root)
                if let present(cplace) = try checked_place(context, mut body, lender) {
                    try loan_place(mut body, cplace, inner, lender, dest_span, reachable, LoanMode.Exclusive)
                    replace_indexed = true
                }
            } else if !rn.kind.is(NodeKind.Unary) && !rn.kind.is(NodeKind.Call) {
                throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
            }
        }
        let dest_val = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
        if let present(actual_dest) = dest_val {
            match actual_dest {
                ValueType.ReadProduct(_) => {
                    if !replace_indexed {
                        throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
                    }
                },
                ValueType.ReadByteProduct(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => {
                    throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
                },
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.Text(SliceBacking.Static) | ValueType.Text(SliceBacking.Anonymous) => {
                    throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
                },
                ValueType.Text(SliceBacking.Parameter(_)) | ValueType.ByteArray(_) | ValueType.ConstantArray(_) => {
                    throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
                },
                ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) | ValueType.ByteSlicePointer(PointerAccess.Read) => {
                    throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
                },
                _ => {}
            }
            let inner_node = node(parsed, ungroup(parsed, inner))
            if inner_node.kind.is(NodeKind.Call), !(if let ValueType.MutReceiverResult(_) = actual_dest { true } else { false }) {
                throw CheckError(CheckPhase.Ownership, dest_span, "mem.replace requires a mutable place")
            }
        }
        let owned_dest = match dest_val {
            present(ValueType.MutReceiverResult(p) | ValueType.ReadProduct(p)) => present(ValueType.Product(p)),
            present(other) => present(other),
            none => none
        }
        let val_id = child(parsed, arguments, 1u32)
        let src_val = try expression(context, mut body, val_id, reachable && owned_dest.is_present(), false, false, owned_dest)
        if let present(exp_dest) = owned_dest {
            try require_type(context.types.store, mut body, src_val, exp_dest, node(parsed, val_id).span)
        }
        let result = if src_val.is_present() { owned_dest } else { none }
        body.record(id, Fact(result, present(Binding.Ext(30u8, 1u8, inner, val_id, NodeId(0u32))), none))
        return true
    }
    if callee.kind.is(NodeKind.GenericApply) {
        let is_wp = try intrinsic_path(context, body, path, b"without_provenance", scope, b"ptr")
        let is_wpm = try intrinsic_path(context, body, path, b"without_provenance_mut", scope, b"ptr")
        if (is_wp || is_wpm) && arguments.children.end - arguments.children.begin == 1u32 {
            let arg_id = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg_id, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_type(context.types.store, mut body, av, ValueType.Concrete(Scalar.Usize), node(parsed, arg_id).span)
            let types = node(parsed, child(parsed, callee, 1u32))
            if types.children.end - types.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, types.span, "without_provenance requires exactly one type argument")
            }
            let ann = try generic_type_argument(parsed, child(parsed, types, 0u32))
            let ga = try generic_call_argument(context, ann)
            let acc = if is_wpm { PointerAccess.Mut } else { PointerAccess.Read }
            let GenericArgument.Store(tid) = ga else { throw unsupported_reason(ann.span, CheckReason.UnsupportedPointerCreation) }
            let pt = if let present(cp) = context.types.store.optional_payload_of(DataType.Store(tid)) {
                Pointee.from_optional(cp)
            } else if let present(p) = context.types.store.identity_pointee(TypeIdentity.Store(tid)) {
                if let Pointee.Store(inner_tid) = p {
                    let candidate = Pointee.Store(inner_tid)
                    if context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, candidate)).is_present() {
                        candidate
                    } else if context.types.store.is_pointer(inner_tid) {
                        Pointee.Scalar(Scalar.Usize)
                    } else {
                        throw unsupported_reason(ann.span, CheckReason.UnsupportedPointerCreation)
                    }
                } else { p }
            } else { throw unsupported_reason(ann.span, CheckReason.UnsupportedPointerCreation) }
            let res = if av.is_present() {
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt))))
            } else { none }
            body.record(id, Fact(res, present(Binding.Ext(0u8, 0u8, arg_id, NodeId(0u32), NodeId(0u32))), none))
            return true
        }
    }
    if callee.kind.is(NodeKind.Field) &&
        (try pointer_module_call(context, mut body, id, path, arguments, scope, reachable, expected, byte_view)) {
        return true
    }
    if callee.kind.is(NodeKind.Name) && arguments.children.end - arguments.children.begin == 2u32 {
        let csp = read bytes[callee.span.begin as usize..callee.span.end as usize]
        let is_minmax = csp == b"min" || csp == b"max"
        let is_slice_ptr = csp == b"slice_ptr" || csp == b"slice_ptr_mut"
        if (is_slice_ptr || (is_minmax &&
            context.resolve(body, csp.to_vec()).is_none() &&
            (capture function_target(context, context.owner.module_index, csp.to_vec(), callee.span)).is_failure())) {
            if csp == b"min" || csp == b"max" {
                let a_id = child(parsed, arguments, 0u32)
                let b_id = child(parsed, arguments, 1u32)
                let av = try expression(context, mut body, a_id, reachable, false, false, expected)
                let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, av)
                if let present(a_actual) = av {
                    try require_type(context.types.store, mut body, bv, a_actual, node(parsed, b_id).span)
                }
                let res = if bv.is_present() { av } else { none }
                let op_flag = if csp == b"min" { 0u8 } else { 1u8 }
                body.record(id, Fact(res, present(Binding.Ext(23u8, op_flag, a_id, b_id, NodeId(0u32))), none))
                return true
            }
            let p_id = child(parsed, arguments, 0u32)
            let l_id = child(parsed, arguments, 1u32)
            let p_val = try expression(context, mut body, p_id, reachable)
            let l_val = try expression(context, mut body, l_id, reachable && p_val.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_type(context.types.store, mut body, l_val, ValueType.Concrete(Scalar.Usize), node(parsed, l_id).span)
            let acc = if csp == b"slice_ptr_mut" { PointerAccess.Mut } else { PointerAccess.Read }
            let res = if !l_val.is_present() { none }
                else if csp == b"slice_ptr" {
                    let fn_res = context.declarations[context.owner.module_index].functions[context.owner.index].result
                    if let present((se, _)) = context.types.store.slice_of(fn_res) {
                        present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                    } else if let present(ValueType.Store(tid)) = p_val,
                        let present(pt) = context.types.store.thin_pointer_parts(tid),
                        let present(se) = SliceElement.from_pointee(pt.pointee) {
                        present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                    } else { present(ValueType.ByteSlicePointer(acc)) }
                } else if csp == b"slice_ptr_mut", let present(ValueType.Store(tid)) = p_val,
                    let present(pt) = context.types.store.thin_pointer_parts(tid),
                    let Pointee.Scalar(Scalar.U8) = pt.pointee {
                    present(ValueType.MutableBytes(SliceBacking.Anonymous))
                } else { present(ValueType.ByteSlicePointer(acc)) }
            body.record(id, Fact(res, present(Binding.Ext(8u8, 0u8, p_id, l_id, NodeId(0u32))), none))
            return true
        }
    }
    if !from_view && !transmute { return false }
    if transmute && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
    }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
    }
    let operand = child(parsed, arguments, 0u32)
    if from_view {
        let value = try expression(context, mut body, operand, reachable, true, false, none, false, false, true)
        let origin = try byte_input_source(bytes, parsed, body, operand)
        if let present(actual) = value {
            if !actual.is_byte_view() {
                let pt = match actual {
                    ValueType.Concrete(s) => present(Pointee.Scalar(s)),
                    ValueType.Integer(_) => present(Pointee.Scalar(body.integers.known(actual).or(Scalar.I32))),
                    ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) => present(Pointee.Product(p)),
                    ValueType.Enumeration(e) => present(Pointee.Enumeration(e)),
                    ValueType.Optional(cp) => present(Pointee.from_optional(cp)),
                    ValueType.Array(arr) => present(Pointee.Scalar(arr.element)),
                    ValueType.TrackedSlice(SliceElement.Scalar(s), _) => present(Pointee.Scalar(s)),
                    ValueType.TrackedSlice(SliceElement.Product(p), _) => present(Pointee.Product(p)),
                    ValueType.TrackedSlice(SliceElement.Enumeration(e), _) => present(Pointee.Enumeration(e)),
                    ValueType.Store(tid) => {
                        let inner = if context.types.store.is_view(tid) {
                            context.types.store.view(tid).payload
                        } else {
                            tid
                        }
                        let _ = context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Store(inner)))
                        present(Pointee.Store(inner))
                    },
                    _ => none
                }
                if let present(pointee) = pt {
                    let result = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, pointee))))
                    body.record(id, Fact(result, present(Binding.Ext(18u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                    return true
                }
                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedIntrinsicOperand)
            }
        }
        let result = if value.is_present() { present(ValueType.RawBytePointer(none, origin)) } else { none }
        body.record(id, Fact(result, present(Binding.ByteFromRef(operand)), none))
    } else {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 { throw unsupported_reason(types.span, CheckReason.UnsupportedIntrinsicTarget) }
        let pointer = try generic_type_argument(parsed, child(parsed, types, 0u32))
        if pointer.kind.is(NodeKind.TypeName) {
            let target_pt = try product_pointee(context.sources, context.declarations, context.mounts,
                context.libraries, context.owner.module_index, none, pointer)
            if let Pointee.Scalar(s) = target_pt {
                let value = try expression(context, mut body, operand, reachable)
                if let present(src_vt) = value {
                    let target_size = s.hosted_layout().size
                    let src_size: u64 = match src_vt {
                        ValueType.Concrete(sc) => sc.hosted_layout().size,
                        ValueType.Integer(_) => {
                            let sc = body.integers.known(src_vt).or(Scalar.I32)
                            try require_type(context.types.store, mut body, value, ValueType.Concrete(sc), node(parsed, operand).span)
                            sc.hosted_layout().size
                        },
                        ValueType.DoublePointer(_, _) | ValueType.Callable(_) => 8u64,
                        ValueType.ByteSlicePointer(_) | ValueType.Text(_) => 16u64,
                        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.MutableBytes(_) => 16u64,
                        ValueType.TrackedSlice(_, _) => 16u64,
                        ValueType.Array(a) => {
                            let present(lay) = a.hosted_layout() else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteLayout) }
                            lay.size
                        },
                        ValueType.Product(p) | ValueType.ReadProduct(p) => {
                            let present(lay) = context.layouts[p.module_index][p.index].layout else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteLayout) }
                            lay.size
                        },
                        ValueType.Enumeration(e) => {
                            let en = read context.declarations[e.module_index].enumerations[e.index]
                            if !en.has_payloads { en.representation.hosted_layout().size }
                            else if let present(lay) = en.payload_layout { lay.size }
                            else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteLayout) }
                        },
                        ValueType.Optional(cp) => {
                            let lay = try optional_payload_layout(context.layouts, context.declarations, context.types.store, cp, node(parsed, operand).span)
                            lay.size
                        },
                        ValueType.Outcome(oc) => {
                            let lay = try outcome_layout(context.layouts, context.declarations, context.types.store, oc, node(parsed, operand).span)
                            lay.size
                        },
                        ValueType.Store(tid) => {
                            let present(sl) = nylon_types.store.layout.object_layout(context.types.store, tid) else {
                                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteLayout)
                            }
                            sl.size
                        },
                        _ => throw CheckError(CheckPhase.Type, node(parsed, id).span, "invalid primitive operation or operand types")
                    }
                    if src_size != target_size {
                        throw CheckError(CheckPhase.Type, node(parsed, id).span, "invalid primitive operation or operand types")
                    }
                }
                let result = if value.is_present() { present(ValueType.Concrete(s)) } else { none }
                body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                return true
            }
            let Pointee.Product(product) = target_pt else { throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget) }
            let parts = read context.layouts[product.module_index][product.index]
            if !parts.value_eligible || parts.fields.len() != 2usize { throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget) }
            let present(first_ptr) = context.types.store.field_pointer_of(parts.fields[0usize].field_type) else {
                throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget)
            }
            let Pointee.Scalar(Scalar.U8) = first_ptr.pointee else {
                throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget)
            }
            let access = first_ptr.access
            let pft1 = parts.fields[1usize].field_type.id()
            if !DataType.Store(pft1).is_scalar(Scalar.Usize) { throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget) }
            let value = try expression(context, mut body, operand, reachable)
            // Chained tests: the reference compiler cannot lower these nested patterns inside a tuple match.
            let valid = !value.is_present() || match access {
                PointerAccess.Mut => if let present(ValueType.ByteSlicePointer(PointerAccess.Mut) | ValueType.MutableBytes(_)) = value { true } else { false },
                PointerAccess.Read => if let present(ValueType.RawBytePointer(none, _) | ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) = value { true } else { false }
            }
            if !valid { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteOperand) }
            let result = if value.is_present() { present(ValueType.Product(product)) } else { none }
            body.record(id, Fact(result, present(Binding.ByteParts(operand, product)), none))
            return true
        }
        if !pointer.kind.is(NodeKind.TypePointer) || pointer.children.end - pointer.children.begin != 1u32 {
            throw unsupported_reason(pointer.span, CheckReason.UnsupportedTransmuteTarget)
        }
        let access = try operator_span(parsed, pointer)
        let acc_sp = read bytes[access.begin as usize..access.end as usize]
        let inner = node(parsed, child(parsed, pointer, 0u32))
        let is_text_or_slice = inner.kind.is(NodeKind.TypeSlice) ||
            (inner.kind.is(NodeKind.TypeName) && {
                if let present(NominalType.Text) = try annotation_nominal(context.sources, context.declarations,
                    context.mounts, context.libraries, context.owner.module_index, inner) { true } else { false }
            })
        if is_text_or_slice {
            let acc = if acc_sp == b"mut" { PointerAccess.Mut } else { PointerAccess.Read }
            let value = try expression(context, mut body, operand, reachable)
            let result = if value.is_present() { present(ValueType.ByteSlicePointer(acc)) } else { none }
            body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return true
        }
        if acc_sp != b"read" && acc_sp != b"mut" { throw unsupported_reason(access, CheckReason.UnsupportedTransmuteTarget) }
        let acc = if acc_sp == b"mut" { PointerAccess.Mut } else { PointerAccess.Read }
        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
            let leaf = node(parsed, child(parsed, inner, 0u32))
            if leaf.kind.is(NodeKind.Name) {
                let leaf_sp = read bytes[leaf.span.begin as usize..leaf.span.end as usize]
                if let present(sc) = super.super.primitive_scalar(leaf_sp) {
                    let value = try expression(context, mut body, operand, reachable)
                    let result = if value.is_present() {
                        present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, Pointee.Scalar(sc)))))
                    } else { none }
                    let kind: u8 = if let present(ValueType.Concrete(src_sc)) = value, src_sc.integer_width() != 0u32 { 0u8 } else { 3u8 }
                    body.record(id, Fact(result, present(Binding.Ext(kind, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                    return true
                }
            }
        }
        let Pointee.Product(product) = try product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, inner) else { throw unsupported_reason(inner.span, CheckReason.UnsupportedTransmuteTarget) }
        if !has_byte_tail(context.types.store, context.layouts[product.module_index][product.index]) {
            let value = try expression(context, mut body, operand, reachable)
            let result = if value.is_present() {
                present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, Pointee.Product(product)))))
            } else { none }
            let kind: u8 = if let present(ValueType.Concrete(src_sc)) = value, src_sc.integer_width() != 0u32 { 0u8 } else { 3u8 }
            body.record(id, Fact(result, present(Binding.Ext(kind, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return true
        }
        let value = try expression(context, mut body, operand, reachable)
        let result = match value {
            present(ValueType.RawBytePointer(none, origin)) => present(ValueType.RawBytePointer(present(product), origin)),
            present(ValueType.ByteSlicePointer(PointerAccess.Mut)) =>
                if let PointerAccess.Mut = acc { present(ValueType.RawBytePointer(present(product), none)) }
                else { present(ValueType.RawBytePointer(present(product), none)) },
            present(ValueType.Store(tid)) => {
                if context.types.store.is_pointer(tid) {
                    throw CheckError(CheckPhase.Type, pointer.span, "thin pointer cannot supply byte-tail metadata")
                }
                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteOperand)
            },
            none => none,
            _ => { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTransmuteOperand) }
        }
        body.record(id, Fact(result, present(Binding.ByteTransmute(operand, product)), none))
    }
    true
}
