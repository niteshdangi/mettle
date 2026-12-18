import alloc.vec.{ with_capacity }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, GenericType, InherentOwner, ProductDemand, ValueType }
import super.super.super.{ checked_place, child, constructor_target, declared_module, dependent_product_instance, expression, finish_expression, function_target, generic_type_argument, has_generic_extension_member, inherent_method_declaration, module_target, name, node, operator_span, require_call_safety, static_method_path, ungroup, unsupported_reason }
import super.super.super.declaration.declaration_syntax.{ const_array_count }
import super.super.places.{ field_value_base }
import super.super.store_support.{ slice_element_to_pointee, store_product_id, store_scalar, store_unwrap_view }
import super.argument_checks.{ check_direct_arguments }
import super.generic_inference.{ generic_arg_from_value, infer_generic_call }

// Owner construction (`heap x`, `shared x`, `local shared x`, `pinned heap x`): the seed parser
// desugars it to a call of the alloc constructor (bootstrap/syntax/parser/expressions.cpp), so it
// is checked as that generic call. The node is shaped [owner keywords, Arguments(operand)].
internal fn owner_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let keywords = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    let words = read bytes[keywords.span.begin as usize..keywords.span.end as usize]
    if owner_word(words, b"weak") {
        // The syntax already carries the receiver as the only argument.
        let operand = child(parsed, arguments, 0u32)
        let (is_place, operand_scalar) = if let present(place) = try checked_place(context, mut body, operand) {
            (true, place.target.scalar)
        } else {
            (false, try expression(context, mut body, operand, reachable))
        }
        let product_opt = match operand_scalar {
            present(ValueType.Product(product) | ValueType.ReadProduct(product)) => present(product),
            present(ValueType.Store(tid)) => store_product_id(context, tid),
            _ => none
        }
        let present(product) = product_opt else {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() else {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let origin = read context.declarations[app.origin.module_index].products[app.origin.index]
        let present(root) = context.libraries.get(b"alloc".to_vec()) else { throw unsupported_reason(keywords.span, CheckReason.MissingOwnerLibrary) }
        let is_local = origin.name.as_slice() == b"LocalShared"
        let module_name = if is_local { b"rc".to_vec() } else { b"arc".to_vec() }
        let present(owner) = declared_module(context.sources, *root, take module_name) else { throw unsupported_reason(keywords.span, CheckReason.MissingOwnerModule) }
        if owner.index != app.origin.module_index || (!is_local && origin.name.as_slice() != b"Shared") {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let present(decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"downgrade".to_vec())) else {
            body.product_demand = present(ProductDemand.GenericMethod(product, b"downgrade".to_vec(), keywords.span))
            throw unsupported_reason(keywords.span, CheckReason.GenericMethodDemand)
        }
        let present(index) = context.declarations[decl.module_index].definition_ids[decl.index] else { throw unsupported_reason(keywords.span, CheckReason.MissingOwnerMethod) }
        let target = FunctionId(decl.module_index, index)
        if !is_place {
            let signature = read context.declarations[target.module_index].functions[target.index]
            try require_call_safety(signature.unsafe_call, body.unsafe_context, keywords.span)
            return finish_expression(mut body, id, present(ValueType.from_result(context.types.store, signature.result)), present(Binding.Function(target)), false)
        }
        let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments, 0usize, false,
            reachable, false, false, item.span)
        return finish_expression(mut body, id, result, present(call), false)
    }
    let module_name = if owner_word(words, b"heap") { b"boxed".to_vec() }
        else if owner_word(words, b"local") { b"rc".to_vec() } else { b"arc".to_vec() }
    let function_name = if owner_word(words, b"pinned") { b"pin".to_vec() } else { b"new".to_vec() }
    let present(root) = context.libraries.get(b"alloc".to_vec()) else {
        throw CheckError(CheckPhase.Name, keywords.span, "owner types require the alloc library")
    }
    let present(found_module) = declared_module(context.sources, *root, take module_name) else {
        throw CheckError(CheckPhase.Name, keywords.span, "owner types require the alloc library")
    }
    let declaration = try function_target(context, found_module.index, function_name, keywords.span)
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(signature) = header.generics.as_view() else { throw unsupported_reason(item.span, CheckReason.MissingOwnerSignature) }
    let value = try infer_generic_call(context, mut body, id, declaration, signature, arguments, reachable,
        false, false, expected_value)
    body.record(id, Fact(value, none, none))
    value
}

fn owner_word(read words: [u8], read word: [u8]): bool {
    if words.len() < word.len() { return false }
    for start in 0usize..words.len() - word.len() + 1usize {
        if read words[start..start + word.len()] != word { continue }
        let before = start == 0usize || words[start - 1usize] == b' ' || words[start - 1usize] == b'\t' || words[start - 1usize] == b'\n'
        let end = start + word.len()
        let after = end == words.len() || words[end] == b' ' || words[end] == b'\t' || words[end] == b'\n'
        if before && after { return true }
    }
    false
}

pub parent fn call_backing_for_value(read store: nylon_types.TypeStore, formal: DataType, actual: ValueType): SliceBacking? {
    if let present((id, _)) = store.product_place(formal) {
        match actual {
            ValueType.Product(found) | ValueType.ReadProduct(found) | ValueType.ReadByteProduct(found) | ValueType.MutReceiverResult(found) => {
                if id.is(found) { return present(SliceBacking.Anonymous) }
            },
            ValueType.RegionProduct(found, backing) => {
                if id.is(found) { return present(backing) }
            },
            ValueType.Store(tid) => {
                if let present(found) = store.product_of(DataType.Store(tid)), id.is(found) {
                    return present(SliceBacking.Anonymous)
                }
                if let present((found, backing)) = store.region_product_of(DataType.Store(tid)), id.is(found) {
                    return present(backing)
                }
            },
            _ => {}
        }
    }
    if let present(SliceBacking.Parameter(_)) = store.text_backing_of(formal) {
        if let ValueType.Store(tid) = actual { return store.text_backing_of(DataType.Store(tid)) }
        return actual.text_backing()
    }
    if let present((id, _)) = store.region_product_of(formal) {
        if let ValueType.RegionProduct(found, backing) = actual {
            return if id.is(found) { present(backing) } else { none }
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.region_product_of(DataType.Store(tid)) {
            return if id.is(found) { present(backing) } else { none }
        }
        return none
    }
    if let present((id, _)) = store.exclusive_byte_descriptor_of(formal) {
        if let ValueType.ExclusiveByteDescriptor(found, backing) = actual {
            return if id.is(found) { present(backing) } else { none }
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.exclusive_byte_descriptor_of(DataType.Store(tid)) {
            return if id.is(found) { present(backing) } else { none }
        }
        return none
    }
    if store.mutable_bytes_of(formal).is_present() {
        if let ValueType.MutableBytes(backing) = actual { return present(backing) }
        if let ValueType.Store(tid) = actual, let present(backing) = store.mutable_bytes_of(DataType.Store(tid)) {
            return present(backing)
        }
        return none
    }
    if let present((element, _)) = store.tracked_slice_of(formal) {
        if let present((found, backing)) = actual.slice(), element.is(found) {
            return present(backing)
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.tracked_slice_of(DataType.Store(tid)), element.is(found) {
            return present(backing)
        }
        return none
    }
    // A by-value (`take`) receiver of a regional product: its formal is the plain product, and
    // the result's region comes from the actual value's own backing.
    if let present(id) = store.product_of(formal) {
        match actual {
            ValueType.Product(found) => {
                if id.is(found) { return present(SliceBacking.Anonymous) }
            },
            ValueType.RegionProduct(found, backing) => {
                if id.is(found) { return present(backing) }
            },
            ValueType.Store(tid) => {
                if let present(found) = store.product_of(DataType.Store(tid)), id.is(found) {
                    return present(SliceBacking.Anonymous)
                }
                if let present((found, backing)) = store.region_product_of(DataType.Store(tid)), id.is(found) {
                    return present(backing)
                }
            },
            _ => {}
        }
    }
    none
}

pub parent fn static_method_or_infer<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, expected_value: ValueType?): FunctionDeclaration? throws CheckError {
    match capture static_method_path(context, mut body, callee, expected_value) {
        success(found) => found,
        failure(err) => {
            if body.product_demand.is_none(), let CheckPhase.Feature = err.phase,
                callee.kind.is(NodeKind.Field), arguments.children.end > arguments.children.begin,
                let present(inferred) = try infer_generic_static_method(context, mut body, callee, arguments) {
                return present(inferred)
            }
            throw err
        }
    }
}

fn infer_generic_static_method<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode): FunctionDeclaration? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    if try field_value_base(context, body, base) { return none }
    let (owner_scope, owner_node) = if base.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span),
            node(parsed, child(parsed, base, 1u32)))
    } else { (context.owner.module_index, base) }
    let present(origin) = try constructor_target(context, owner_scope, try name(bytes, parsed, owner_node), owner_node.span) else { return none }
    let pdecl = read context.declarations[origin.module_index].products[origin.index]
    if pdecl.parameters.len() != 1usize || pdecl.application.is_present() { return none }
    let member = node(parsed, child(parsed, callee, 1u32))
    let member_sp = try name(bytes, parsed, member)
    let argc = arguments.children.end - arguments.children.begin
    let arg_idx: u32 = if argc == 1u32 { 0u32 }
        else if argc == 2u32 && member_sp.as_slice() == b"with_capacity" { 1u32 }
        else { return none }
    let arg_id = child(parsed, arguments, arg_idx)
    let present(arg_val) = try peek_static_arg_value(context, mut body, arg_id) else { return none }
    // `NonNull.new(pointer)`: the type argument is the pointee of the pointer argument.
    let non_null = context.declarations[origin.module_index].products[origin.index].name.as_slice() == b"NonNull"
    let stored_pointer = if let ValueType.Store(tid) = arg_val { context.types.store.pointer_of(DataType.Store(tid)) } else { none }
    let identity = if let ValueType.DoublePointer(_, thin) = arg_val, non_null {
        let present(pointee) = context.types.store.find_identity_named(thin.pointee) else { return none }
        GenericArgument.Store(pointee.id())
    } else if let present(thin) = stored_pointer, non_null {
        // `NonNull.new(values.as_mut_ptr())`: a raw pointer typed by the store names its pointee the same way.
        let present(pointee) = context.types.store.find_identity_named(thin.pointee) else { return none }
        GenericArgument.Store(pointee.id())
    } else {
        let present(plain) = generic_arg_from_value(context, mut body, arg_val) else { return none }
        plain
    }
    let present(actual) = dependent_product_instance(context.declarations, origin, identity) else {
        body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, callee.span))
        throw unsupported_reason(callee.span, CheckReason.GenericProductDemand)
    }
    if let present(found) = try inherent_method_declaration(context, InherentOwner.Product(actual), member, false) {
        return present(found)
    }
    if has_generic_extension_member(context.types.store, context.sources, context.declarations,
        context.package_mounts, context.libraries, actual, member_sp.as_slice().to_vec(), false) {
        body.product_demand = present(ProductDemand.GenericMethod(actual, take member_sp, callee.span))
        throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
    }
    none
}

fn peek_static_arg_value<region r>(read context: Context<region r>, mut body: Body, expr_id: NodeId): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var inner_id = ungroup(parsed, expr_id)
    let outer = node(parsed, inner_id)
    if outer.kind.is(NodeKind.Unary), let success(op) = capture operator_span(parsed, outer) {
        let op_bytes = read bytes[op.begin as usize..op.end as usize]
        if op_bytes == b"take" || op_bytes == b"read" || op_bytes == b"mut" {
            inner_id = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    let item = node(parsed, inner_id)
    if item.kind.is(NodeKind.Name), let success(sp) = capture name(bytes, parsed, item) {
        if let present(loc) = context.resolve(body, sp) {
            return loc.scalar
        }
    }
    if item.kind.is(NodeKind.Call) {
        let sub_callee = node(parsed, child(parsed, item, 0u32))
        let sub_args = node(parsed, child(parsed, item, 1u32))
        if sub_callee.kind.is(NodeKind.GenericApply) {
            let sub_base = node(parsed, child(parsed, sub_callee, 0u32))
            let sub_targs = node(parsed, child(parsed, sub_callee, 1u32))
            let (gmod_i, gid_node) = if sub_base.kind.is(NodeKind.Field),
                let success(mi) = capture module_target(context, body, node(parsed, child(parsed, sub_base, 0u32)), sub_base.span) {
                (mi, node(parsed, child(parsed, sub_base, 1u32)))
            } else if sub_base.kind.is(NodeKind.Name) {
                (context.owner.module_index, sub_base)
            } else { return none }
            if let success(sp) = capture name(bytes, parsed, gid_node) {
                if let success(decl) = capture function_target(context, gmod_i, sp.as_slice().to_vec(), gid_node.span) {
                    if let present(sig) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view() {
                        if let GenericType.DependentProduct(origin, slot) = sig.result {
                            if (slot as u32) < sub_targs.children.end - sub_targs.children.begin {
                                let targ_node = try generic_type_argument(parsed, child(parsed, sub_targs, slot as u32))
                                let identity = try super.super.super.generics.specialization.call_arguments.generic_call_argument(context, targ_node)
                                if let present(prod) = dependent_product_instance(context.declarations, origin, identity) {
                                    return present(ValueType.Product(prod))
                                }
                                body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, item.span))
                                throw unsupported_reason(item.span, CheckReason.GenericProductDemand)
                            }
                        }
                    }
                }
                if let success(present(origin)) = capture constructor_target(context, gmod_i, sp.as_slice().to_vec(), gid_node.span) {
                    if sub_targs.children.end - sub_targs.children.begin == 1u32 &&
                        !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                        let targ_node = try generic_type_argument(parsed, child(parsed, sub_targs, 0u32))
                        let identity = try super.super.super.generics.specialization.call_arguments.generic_call_argument(context, targ_node)
                        if let present(prod) = dependent_product_instance(context.declarations, origin, identity) {
                            return present(ValueType.Product(prod))
                        }
                        body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, item.span))
                        throw unsupported_reason(item.span, CheckReason.GenericProductDemand)
                    }
                }
            }
            return none
        }
        // `values.as_mut_ptr()` / `values.as_ptr()` on a local array, slice or list: a raw pointer to its elements.
        if sub_callee.kind.is(NodeKind.Field) && sub_args.children.begin == sub_args.children.end,
            let success(method) = capture name(bytes, parsed, node(parsed, child(parsed, sub_callee, 1u32))),
            method.as_slice() == b"as_mut_ptr" || method.as_slice() == b"as_ptr" {
            let owner_node = node(parsed, ungroup(parsed, child(parsed, sub_callee, 0u32)))
            if owner_node.kind.is(NodeKind.Name), let success(owner_name) = capture name(bytes, parsed, owner_node),
                let present(bound_local) = context.resolve(body, owner_name), let present(owner_value) = bound_local.scalar {
                let element: Pointee? = match owner_value {
                    ValueType.Array(array) => present(Pointee.Scalar(array.element)),
                    ValueType.TrackedSlice(slice_element, _) => slice_element_to_pointee(slice_element),
                    ValueType.Product(p) | ValueType.ReadProduct(p) =>
                        if let present(app) = context.declarations[p.module_index].products[p.index].application.as_view(),
                            !app.arguments.is_empty() { context.types.store.identity_pointee(app.arguments[0usize]) } else { none },
                    _ => none
                }
                if let present(pointee) = element {
                    let access = if method.as_slice() == b"as_mut_ptr" { PointerAccess.Mut } else { PointerAccess.Read }
                    return present(ValueType.DoublePointer(access, nylon_types.ThinPointer(access, pointee)))
                }
            }
        }
        if sub_callee.kind.is(NodeKind.Field) {
            if let success(present(decl)) = capture static_method_or_infer(context, mut body, sub_callee, sub_args, none),
                let present(idx) = context.declarations[decl.module_index].definition_ids[decl.index] {
                return present(ValueType.from_result(context.types.store, context.declarations[decl.module_index].functions[idx].result))
            }
            if body.product_demand.is_present() { throw unsupported_reason(item.span, CheckReason.GenericMethodDemand) }
        }
        let (mod_i, id_node) = if sub_callee.kind.is(NodeKind.Field),
            let success(mi) = capture module_target(context, body, node(parsed, child(parsed, sub_callee, 0u32)), sub_callee.span) {
            (mi, node(parsed, child(parsed, sub_callee, 1u32)))
        } else if sub_callee.kind.is(NodeKind.Name) {
            (context.owner.module_index, sub_callee)
        } else { return none }
        if let success(sp) = capture name(bytes, parsed, id_node) {
            if let success(present(prod)) = capture constructor_target(context, mod_i, sp.as_slice().to_vec(), id_node.span),
                context.declarations[prod.module_index].products[prod.index].parameters.is_empty() {
                return present(ValueType.Product(prod))
            }
            if let success(decl) = capture function_target(context, mod_i, sp.as_slice().to_vec(), id_node.span),
                let present(idx) = context.declarations[decl.module_index].definition_ids[decl.index] {
                return present(ValueType.from_result(context.types.store, context.declarations[decl.module_index].functions[idx].result))
            }
        }
        return none
    }
    if item.kind.is(NodeKind.Integer) {
        let raw = read bytes[item.span.begin as usize..item.span.end as usize]
        return present(ValueType.Concrete(literal_suffix_scalar(raw)))
    }
    if item.kind.is(NodeKind.Repeat) || item.kind.is(NodeKind.Array) {
        let repeat = item.kind.is(NodeKind.Repeat)
        let count = if repeat {
            let count_node = node(parsed, child(parsed, item, 1u32))
            if let success(c) = capture super.super.super.const_array_count(context, context.owner.module_index, count_node) { c } else { return none }
        } else { (item.children.end - item.children.begin) as usize }
        if count == 0usize { return none }
        let elem = node(parsed, child(parsed, item, 0u32))
        if elem.kind.is(NodeKind.Integer) {
            let raw = read bytes[elem.span.begin as usize..elem.span.end as usize]
            let sc = literal_suffix_scalar(raw)
            return present(ValueType.Array(nylon_types.ScalarArray(sc, count)))
        }
    }
    none
}

// The scalar an integer literal names by its suffix; `i32` without one.
fn literal_suffix_scalar(read raw: [u8]): Scalar {
    let len = raw.len()
    if len >= 2usize && read raw[len - 2usize..len] == b"u8" { Scalar.U8 }
    else if len >= 2usize && read raw[len - 2usize..len] == b"i8" { Scalar.I8 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u16" { Scalar.U16 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"i16" { Scalar.I16 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u32" { Scalar.U32 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u64" { Scalar.U64 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"i64" { Scalar.I64 }
    else if len >= 5usize && read raw[len - 5usize..len] == b"usize" { Scalar.Usize }
    else if len >= 5usize && read raw[len - 5usize..len] == b"isize" { Scalar.Isize }
    else { Scalar.I32 }
}

// `T.(AsRef<[E]>).as_ref(value)` and `T.(Borrow<[E]>).borrow(value)` over an array or slice `T` view the
// operand as a slice, as `value.as_slice()` does (`extend<T, const N: usize> [T; N] implements AsRef<[T]>`).
pub parent fn array_view_witness_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, arguments: SyntaxNode,
    inner: nylon_types.TypeId, read method: [u8], reachable: bool): (bool, ValueType?) throws CheckError {
    if arguments.children.end - arguments.children.begin != 1u32 { return (false, none) }
    let spelled = read method[0usize..method.len()]
    if spelled != b"as_ref" && spelled != b"borrow" { return (false, none) }
    if context.types.store.array_parts(inner).is_none() && !context.types.store.is_slice(inner) { return (false, none) }
    let parsed = read context.source.syntax
    let a0 = child(parsed, arguments, 0u32)
    let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
    let byte_view = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static))
    let res = match av {
        present(ValueType.ByteArray(_)) => byte_view,
        present(ValueType.Array(a)) => if a.element.is(Scalar.U8) { byte_view } else { av },
        present(ValueType.Store(tid)) => {
            if let present((elem_tid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0),
                let present(Scalar.U8) = store_scalar(elem_tid) { byte_view } else { av }
        },
        _ => av
    }
    body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
    (true, res)
}
