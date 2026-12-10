import alloc.vec.List;
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import mettle_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import mettle_types.TypeIdentity;
import super.super.{ Binding, Body, CheckError, CheckPhase, Context, Fact, GenericArgument, NominalType, SourceFile, ValueType,
    byte_input_source, child, has_byte_tail, name, node, require_type, scalar_type, unsupported };
import super.super.types.type_resolution.copy_payload_from_pointee;
import super.super.types.nominal_types.{ annotation_nominal, atomic_scalar, product_pointee };
import super.super.declaration.declaration_syntax.generic_parameter;
import super.super.generics.generic_bodies.{ generic_type_argument, require_call_safety };
import super.name_lookup.{ declared_module, imported_module, module_target, shadows_library };
import super.super.generics.specialization.generic_call_argument;
import super.super.checking.places.{ field_value_base, ungroup };
import super.super.checking.body_checking.expression;

internal fn operator_span(read parsed: Parsed, item: SyntaxNode): Span throws CheckError {
    let present(operation) = item.operation else { throw unsupported(item.span) }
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
        !shadows_library(context.sources, scope, spelling) &&
        imported_module(context.declarations, scope, spelling).is_none()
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

internal fn atomic_null_initializer<region r>(read context: Context<region r>, id: NodeId, expected: Scalar): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native atomic static initialization requires AtomicPtr.new with typed null_mut")
    if !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !callee.kind.is(NodeKind.Field) || arguments.children.end - arguments.children.begin != 1u32 ||
        (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { throw invalid }
    let owner = node(parsed, child(parsed, callee, 0u32))
    if !owner.kind.is(NodeKind.GenericApply) ||
        (try atomic_path(context, node(parsed, child(parsed, owner, 0u32)), b"AtomicPtr")).is_none() { throw invalid }
    let pointee = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, owner, 1u32)))
    let arg = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
    if !arg.kind.is(NodeKind.Call) { throw invalid }
    let null = node(parsed, child(parsed, arg, 0u32))
    let args = node(parsed, child(parsed, arg, 1u32))
    if !null.kind.is(NodeKind.GenericApply) || args.children.end != args.children.begin { throw invalid }
    let path = node(parsed, child(parsed, null, 0u32))
    let present(root) = take try intrinsic_root(context, path, b"null_mut", b"ptr") else { throw invalid }
    if !unshadowed_core_module(context, context.owner.module_index, root) { throw invalid }
    let actual = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, null, 1u32)))
    if !actual.is(pointee) || !actual.is(expected) {
        throw CheckError(CheckPhase.Type, arg.span, "atomic pointer initializer does not match the declared pointee")
    }
}

internal fn empty_cell_initializer<region r>(read context: Context<region r>, id: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native optional cell initialization requires UnsafeCell.new(none)")
    let core_name = b"core".to_vec()
    if !unshadowed_core_module(context, context.owner.module_index, core_name) || !context.libraries.contains_key(core_name) ||
        !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !callee.kind.is(NodeKind.Field) || read bytes[callee.span.begin as usize..callee.span.end as usize] != b"core.cell.UnsafeCell.new" ||
        arguments.children.end - arguments.children.begin != 1u32 { throw invalid }
    if !node(parsed, ungroup(parsed, child(parsed, arguments, 0u32))).kind.is(NodeKind.None) { throw invalid }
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
    let FieldType.StaticBytes = state.fields[0usize].field_type else { throw invalid }
    let FieldType.Scalar(Scalar.U64) = state.fields[1usize].field_type else { throw invalid }
    let FieldType.Scalar(Scalar.U64) = state.fields[2usize].field_type else { throw invalid }
    id
}

internal fn pointer_method<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    path: SyntaxNode): Binding? throws CheckError {
    let parsed = read context.source.syntax
    if !path.kind.is(NodeKind.Field) { return none }
    let span = node(parsed, child(parsed, path, 1u32)).span
    let spelling = read context.source.bytes.as_slice()[span.begin as usize..span.end as usize]
    let generic = callee.kind.is(NodeKind.GenericApply)
    let method = if generic && spelling == b"cast" { Binding.PointerCast }
        else if !generic && spelling == b"add" { Binding.PointerAdd }
        else if !generic && spelling == b"read_unaligned" { Binding.PointerReadUnaligned }
        else { return none }
    if try field_value_base(context, body, node(parsed, child(parsed, path, 0u32))) { present(method) }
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
            ValueType.Pointer(pointer) => pointer,
            ValueType.DoublePointer(access, _) => mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.Usize)),
            ValueType.ByteSlicePointer(access) => {
                if !casts && !adds { throw unsupported(path.span) }
                mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))
            },
            _ => { throw unsupported(path.span) }
        }
        if !casts && !adds {
            let present(scalar) = pointer.scalar() else { throw unsupported(path.span) }
            if !scalar.has_scalar_storage() { throw unsupported(path.span) }
        }
        present(pointer)
    } else { none }
    if !casts && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
    }
    if adds {
        let index = child(parsed, arguments, 0u32)
        let offset = try expression(context, mut body, index, reachable && base.is_present())
        try require_type(mut body, offset, ValueType.Concrete(Scalar.Usize), node(parsed, index).span)
        if offset.is_none() { return none }
    }
    let target = if casts {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, callee.span, "pointer cast requires exactly one type argument")
        }
        let argument = node(parsed, child(parsed, types, 0u32))
        if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
            argument.children.end - argument.children.begin != 1u32 {
            throw unsupported(argument.span)
        }
        let inner = node(parsed, child(parsed, argument, 0u32))
        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32,
            let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let success(sp) = take capture name(context.source.bytes.as_slice(), parsed, node(parsed, child(parsed, inner, 0u32))),
            let present(ident) = subs.get(sp) {
            let ident_val = *ident
            match ident_val {
                TypeIdentity.Named(pt) => present(pt),
                TypeIdentity.Optional(pt) => present(Pointee.from_optional(try copy_payload_from_pointee(pt, inner.span))),
                TypeIdentity.Pointer(_, _) => present(Pointee.Scalar(Scalar.Usize)),
                TypeIdentity.Slice(pt) => present(pt),
                _ => present(Pointee.Scalar(Scalar.U8))
            }
        } else if inner.kind.is(NodeKind.TypeApply) || !context.type_arguments.is_empty() && inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 && {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if let present(gs) = scope.function_headers[origin].generics.as_view(),
                let success(present(_)) = capture generic_parameter(context.source.bytes.as_slice(), parsed, inner, gs.names) { true } else { false }
        } {
            let resolved_arg = try generic_call_argument(context, inner)
            match resolved_arg {
                GenericArgument.Named(pt) => present(pt),
                GenericArgument.Optional(pt) => present(Pointee.from_optional(try copy_payload_from_pointee(pt, inner.span))),
                GenericArgument.Pointer(_, _) => present(Pointee.Scalar(Scalar.Usize)),
                GenericArgument.Slice(pt) => present(pt),
                _ => present(Pointee.Scalar(Scalar.U8))
            }
        } else if let success(scalar) = capture scalar_type(context.source.bytes.as_slice(), inner), scalar.has_scalar_storage() {
            present(Pointee.Scalar(scalar))
        } else if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, inner) {
            present(pt)
        } else { throw unsupported(argument.span) }
    } else { none }
    let present(pointer) = pointer else { return none }
    if let present(pt) = target { present(ValueType.Pointer(mettle_types.ThinPointer(pointer.access, pt))) }
    else if adds { base }
    else { present(ValueType.Concrete(pointer.scalar().or_panic())) }
}

fn pointer_module_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, arguments: SyntaxNode, scope: usize?, reachable: bool,
    expected: ValueType?, byte_view: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let is_ptr_write = try intrinsic_path(context, body, path, b"write", scope, b"ptr")
    let is_ptr_read = (try intrinsic_path(context, body, path, b"read", scope, b"ptr")) ||
        (try intrinsic_path(context, body, path, b"read_volatile", scope, b"ptr"))
    let is_ptr_replace = try intrinsic_path(context, body, path, b"replace", scope, b"ptr")
    let is_ptr_swap = try intrinsic_path(context, body, path, b"swap", scope, b"ptr")
    let is_ptr_copy_ov = try intrinsic_path(context, body, path, b"copy", scope, b"ptr")
    let is_ptr_copy_no = try intrinsic_path(context, body, path, b"copy_nonoverlapping", scope, b"ptr")
    let is_ptr_write_bytes = try intrinsic_path(context, body, path, b"write_bytes", scope, b"ptr")
    let is_ptr_drop = try intrinsic_path(context, body, path, b"drop_in_place", scope, b"ptr")
    let is_mem_forget = try intrinsic_path(context, body, path, b"forget", scope, b"mem")
    let is_mem_drop = try intrinsic_path(context, body, path, b"drop", scope, b"mem")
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
        let p_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let pv = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        let vv = try expression(context, mut body, v_id, reachable && pv.is_present(), false, false, none, false, false, true)
        let res = if vv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(6u8, 0u8, p_id, v_id, NodeId(0u32))), none))
        return true
    }
    if (is_ptr_copy_ov || is_ptr_copy_no) && arguments.children.end - arguments.children.begin == 3u32 {
        let s_id = child(parsed, arguments, 0u32)
        let d_id = child(parsed, arguments, 1u32)
        let c_id = child(parsed, arguments, 2u32)
        let sv = try expression(context, mut body, s_id, reachable, false, false, none, false, false, true)
        let dv = try expression(context, mut body, d_id, reachable && sv.is_present(), false, false, none, false, false, true)
        let cv = try expression(context, mut body, c_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
        let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(7u8, is_ptr_copy_ov as u8, s_id, d_id, c_id)), none))
        return true
    }
    if is_ptr_drop && arguments.children.end - arguments.children.begin == 1u32 {
        let p_id = child(parsed, arguments, 0u32)
        let pv = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        let res = if pv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(19u8, 0u8, p_id, NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_ptr_write_bytes && arguments.children.end - arguments.children.begin == 3u32 {
        let d_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let c_id = child(parsed, arguments, 2u32)
        let dv = try expression(context, mut body, d_id, reachable, false, false, none, false, false, true)
        let vv = try expression(context, mut body, v_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.U8)))
        let cv = try expression(context, mut body, c_id, reachable && vv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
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
        let a_id = child(parsed, arguments, 0u32)
        let b_id = child(parsed, arguments, 1u32)
        let av = try expression(context, mut body, a_id, reachable, false, false, none, false, false, true)
        let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, none, false, false, true)
        let res = if bv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(40u8, 0u8, a_id, b_id, NodeId(0u32))), none))
        return true
    }
    if is_ptr_drop || is_mem_forget {
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let av = try expression(context, mut body, parsed.children[ai as usize], reachable && completes, false, false, none, false, false, true)
            completes = completes && av.is_present()
        }
        let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
        return true
    }
    if is_ptr_replace && arguments.children.end - arguments.children.begin == 2u32 {
        let p_id = child(parsed, arguments, 0u32)
        let v_id = child(parsed, arguments, 1u32)
        let p_val = try expression(context, mut body, p_id, reachable, false, false, none, false, false, true)
        let v_val = try expression(context, mut body, v_id, reachable && p_val.is_present(), false, false, none, false, false, true)
        let res = if v_val.is_present() { v_val } else { none }
        body.record(id, Fact(res, present(Binding.Ext(30u8, 0u8, p_id, v_id, NodeId(0u32))), none))
        return true
    }
    if is_from_raw && arguments.children.end - arguments.children.begin == 2u32 {
        try require_call_safety(true, body.unsafe_context, path.span)
        let p_id = child(parsed, arguments, 0u32)
        let l_id = child(parsed, arguments, 1u32)
        let p_val = try expression(context, mut body, p_id, reachable)
        let l_val = try expression(context, mut body, l_id, reachable && p_val.is_present())
        let res = if !l_val.is_present() { none }
            else if writable_slice, let present(ValueType.Pointer(pointer)) = p_val,
                let Pointee.Scalar(Scalar.U8) = pointer.pointee {
                if let PointerAccess.Read = pointer.access {
                    throw CheckError(CheckPhase.Type, node(parsed, p_id).span, "mutable slice requires a mutable pointer")
                }
                present(ValueType.MutableBytes(SliceBacking.Anonymous))
            }
            else if byte_view { present(ValueType.BorrowedBytes) }
            else if let present(ValueType.ByteSlicePointer(acc)) = expected { present(ValueType.ByteSlicePointer(acc)) }
            else if let present(exp) = expected, exp.is_bytes() { present(ValueType.BorrowedBytes) }
            else if let present(exp) = expected, let present((se, _)) = exp.slice() {
                present(ValueType.from_data(SliceBacking.Anonymous.view(se)))
            } else if let present(ValueType.Pointer(pt)) = p_val, let present(se) = SliceElement.from_pointee(pt.pointee) {
                present(ValueType.from_data(SliceBacking.Anonymous.view(se)))
            } else { present(ValueType.BorrowedBytes) }
        body.record(id, Fact(res, present(Binding.Ext(8u8, 0u8, p_id, l_id, NodeId(0u32))), none))
        return true
    }
    if is_ptr_read && arguments.children.end - arguments.children.begin == 1u32 {
        let arg_id = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg_id, reachable, false, false, none, false, false, true)
        let res = match av {
            present(ValueType.DoublePointer(_, inner)) => present(ValueType.Pointer(inner)),
            present(ValueType.Pointer(thin)) => present(match thin.pointee {
                Pointee.Scalar(s) => ValueType.Concrete(s),
                Pointee.Product(p) => ValueType.Product(p),
                Pointee.Enumeration(e) => ValueType.Enumeration(e),
                other => ValueType.from_data(other.value_type())
            }),
            other => other
        }
        body.record(id, Fact(res, present(Binding.Ext(5u8, 0u8, arg_id, NodeId(0u32), NodeId(0u32))), none))
        return true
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
        if spelling != b"from_ref" && spelling != b"from_mut" && spelling != b"replace" && spelling != b"transmute" &&
            spelling != b"without_provenance" && spelling != b"without_provenance_mut" && spelling != b"write" &&
            spelling != b"read" && spelling != b"read_volatile" && spelling != b"swap" && spelling != b"copy" &&
            spelling != b"copy_nonoverlapping" && spelling != b"write_bytes" && spelling != b"drop_in_place" &&
            spelling != b"forget" && spelling != b"drop" && spelling != b"from_raw_parts" &&
            spelling != b"from_raw_parts_mut" { return false }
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
    if from_mut {
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let operand = child(parsed, arguments, 0u32)
        let outer = node(parsed, ungroup(parsed, operand))
        let inner = if outer.kind.is(NodeKind.Unary) && read bytes[outer.span.begin as usize..outer.span.begin as usize + 3usize] == b"mut" {
            child(parsed, outer, 0u32)
        } else { operand }
        let value = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
        let result = match value {
            present(ValueType.Concrete(s)) => present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(s)))),
            present(ValueType.Integer(iv)) => {
                let sc = if let present(ValueType.Pointer(ep)) = expected, let Pointee.Scalar(es) = ep.pointee { es }
                    else { body.integers.known(ValueType.Integer(iv)).or(Scalar.I32) }
                try require_type(mut body, present(ValueType.Integer(iv)), ValueType.Concrete(sc), node(parsed, inner).span)
                present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc))))
            },
            present(ValueType.Product(p) | ValueType.ReadProduct(p)) => present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Product(p)))),
            present(ValueType.Enumeration(e)) => present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Enumeration(e)))),
            present(ValueType.Array(a)) => present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(a.element)))),
            present(ValueType.MutableBytes(_) | ValueType.BorrowedBytes | ValueType.StaticBytes) => present(ValueType.ByteSlicePointer(PointerAccess.Mut)),
            none => none,
            _ => present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(Scalar.U8))))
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
        let inner = if outer.kind.is(NodeKind.Unary) && read bytes[outer.span.begin as usize..outer.span.begin as usize + 3usize] == b"mut" {
            child(parsed, outer, 0u32)
        } else { dest_arg }
        let dest_val = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
        let owned_dest = match dest_val {
            present(ValueType.ReadProduct(p)) => present(ValueType.Product(p)),
            present(other) => present(other),
            none => none
        }
        let val_id = child(parsed, arguments, 1u32)
        let src_val = try expression(context, mut body, val_id, reachable && owned_dest.is_present(), false, false, owned_dest)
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
            let types = node(parsed, child(parsed, callee, 1u32))
            let pt = if types.children.end - types.children.begin == 1u32,
                let success(ga) = capture generic_call_argument(context, try generic_type_argument(parsed, child(parsed, types, 0u32))),
                let GenericArgument.Named(p) = ga { p }
                else if let DataType.Pointer(ep) = context.declarations[context.owner.module_index].functions[context.owner.index].result { ep.pointee }
                else { Pointee.Scalar(Scalar.U8) }
            let acc = if is_wpm { PointerAccess.Mut } else { PointerAccess.Read }
            let res = if av.is_present() { present(ValueType.Pointer(mettle_types.ThinPointer(acc, pt))) } else { none }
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
        if csp == b"min" || csp == b"max" {
            let a_id = child(parsed, arguments, 0u32)
            let b_id = child(parsed, arguments, 1u32)
            let av = try expression(context, mut body, a_id, reachable, false, false, expected)
            let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, av)
            let res = if bv.is_present() { av } else { none }
            let op_flag = if csp == b"min" { 0u8 } else { 1u8 }
            body.record(id, Fact(res, present(Binding.Ext(23u8, op_flag, a_id, b_id, NodeId(0u32))), none))
            return true
        }
        if csp == b"slice_ptr" || csp == b"slice_ptr_mut" {
            let p_id = child(parsed, arguments, 0u32)
            let l_id = child(parsed, arguments, 1u32)
            let p_val = try expression(context, mut body, p_id, reachable)
            let l_val = try expression(context, mut body, l_id, reachable && p_val.is_present())
            let acc = if csp == b"slice_ptr_mut" { PointerAccess.Mut } else { PointerAccess.Read }
            let res = if !l_val.is_present() { none }
                else if csp == b"slice_ptr" {
                    let fn_res = context.declarations[context.owner.module_index].functions[context.owner.index].result
                    if let present((se, _)) = fn_res.slice() {
                        present(ValueType.from_data(SliceBacking.Anonymous.view(se)))
                    } else if let present(ValueType.Pointer(pt)) = p_val,
                        let present(se) = SliceElement.from_pointee(pt.pointee) {
                        present(ValueType.from_data(SliceBacking.Anonymous.view(se)))
                    } else { present(ValueType.ByteSlicePointer(acc)) }
                } else if csp == b"slice_ptr_mut", let present(ValueType.Pointer(pt)) = p_val,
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
                    ValueType.Product(p) | ValueType.ReadProduct(p) => present(Pointee.Product(p)),
                    ValueType.Enumeration(e) => present(Pointee.Enumeration(e)),
                    _ => none
                }
                if let present(pointee) = pt {
                    let result = present(ValueType.Pointer(mettle_types.ThinPointer(PointerAccess.Read, pointee)))
                    body.record(id, Fact(result, present(Binding.Ext(18u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                    return true
                }
                throw unsupported(node(parsed, operand).span)
            }
        }
        let result = if value.is_present() { present(ValueType.RawBytePointer(none, origin)) } else { none }
        body.record(id, Fact(result, present(Binding.ByteFromRef(operand)), none))
    } else {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 { throw unsupported(types.span) }
        let pointer = try generic_type_argument(parsed, child(parsed, types, 0u32))
        if pointer.kind.is(NodeKind.TypeName) {
            let target_pt = try product_pointee(context.sources, context.declarations, context.mounts,
                context.libraries, context.owner.module_index, none, pointer)
            if let Pointee.Scalar(s) = target_pt {
                let value = try expression(context, mut body, operand, reachable)
                let result = if value.is_present() { present(ValueType.Concrete(s)) } else { none }
                body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                return true
            }
            let Pointee.Product(product) = target_pt else { throw unsupported(pointer.span) }
            let parts = read context.layouts[product.module_index][product.index]
            if !parts.value_eligible || parts.fields.len() != 2usize { throw unsupported(pointer.span) }
            let FieldType.ThinPointer(access, Pointee.Scalar(Scalar.U8)) = parts.fields[0usize].field_type else {
                throw unsupported(pointer.span)
            }
            let FieldType.Scalar(Scalar.Usize) = parts.fields[1usize].field_type else { throw unsupported(pointer.span) }
            let value = try expression(context, mut body, operand, reachable)
            let valid = match (access, value) {
                (_, none) => true,
                (PointerAccess.Mut, present(ValueType.ByteSlicePointer(PointerAccess.Mut) | ValueType.MutableBytes(_))) => true,
                (PointerAccess.Read, present(ValueType.RawBytePointer(none, _) | ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) | ValueType.BorrowedBytes | ValueType.StaticBytes)) => true,
                _ => false
            }
            if !valid { throw unsupported(node(parsed, operand).span) }
            let result = if value.is_present() { present(ValueType.Product(product)) } else { none }
            body.record(id, Fact(result, present(Binding.ByteParts(operand, product)), none))
            return true
        }
        if !pointer.kind.is(NodeKind.TypePointer) || pointer.children.end - pointer.children.begin != 1u32 {
            throw unsupported(pointer.span)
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
        if acc_sp != b"read" { throw unsupported(access) }
        let Pointee.Product(product) = try product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, inner) else { throw unsupported(inner.span) }
        if !has_byte_tail(context.layouts[product.module_index][product.index]) { throw unsupported(inner.span) }
        let value = try expression(context, mut body, operand, reachable)
        let result = match value {
            present(ValueType.RawBytePointer(none, origin)) => present(ValueType.RawBytePointer(present(product), origin)),
            present(ValueType.Pointer(_)) => {
                throw CheckError(CheckPhase.Type, pointer.span, "thin pointer cannot supply byte-tail metadata")
            },
            none => none,
            _ => { throw unsupported(node(parsed, operand).span) }
        }
        body.record(id, Fact(result, present(Binding.ByteTransmute(operand, product)), none))
    }
    true
}
