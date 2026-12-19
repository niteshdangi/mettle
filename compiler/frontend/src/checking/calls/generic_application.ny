import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionId, GenericArgument, NominalType, ProductDemand, ValueType }
import super.super.super.{ call_argument, caller_location, checked_type_identity, child, declared_module, expression, function_target, has_generic_extension_member, intrinsic_path, macro_reference_scope, module_target, name, named_type_identity, node, object_layout, product_pointee, source_file, specialize_call, specialize_typed_call, static_method_path, type_query, type_query_annotation, unshadowed_core, unsupported_reason, value_field_type, visible_nominal }
import super.super.super.types.nominal_types.{ byte_slice_annotation, product_field_type }
import super.super.super.declaration.declaration_syntax.{ generic_parameter }
import super.super.patterns.branch_joining.{ coerce_placeholder_value }
import super.super.store_support.{ identity_to_value_type, require_value_type, store_product_id, store_unwrap_view, store_value_type }
import super.super.super.interface_solving.interfaces
import super.{ DirectCallTarget }
import super.direct_calls.{ is_const_function }
import super.target_resolution.{ resolve_direct_target }
import super.super.super.error_reporting.{ unsupported_constant_expression }

fn layout_operand_type<region r>(read context: Context<region r>, annotation: SyntaxNode): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var ann = annotation
    while ann.kind.is(NodeKind.TypeGroup) { ann = node(parsed, child(parsed, ann, 0u32)) }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, ann, 0u32)))
        if !context.type_arguments.is_empty() && context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if origin < scope.function_headers.len(),
                let present(signature) = scope.function_headers[origin].generics.as_view(),
                let present(ti) = try generic_parameter(bytes, parsed, ann, signature.names) {
                return if let GenericArgument.Store(tid) = context.type_arguments[ti] {
                    if context.types.store.identity_is_text(TypeIdentity.Store(tid)) {
                        present(ValueType.Text(SliceBacking.Anonymous))
                    } else {
                        identity_to_value_type(context, TypeIdentity.Store(tid))
                    }
                } else { none }
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            if context.types.store.identity_is_text(*ident) { return present(ValueType.Text(SliceBacking.Anonymous)) }
            return super.super.store_support.identity_to_value_type(context, *ident)
        }
    }
    if ann.kind.is(NodeKind.TypeSlice) && ann.children.end - ann.children.begin == 1u32 {
        if byte_slice_annotation(bytes, parsed, ann) { return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
        if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, node(parsed, child(parsed, ann, 0u32))),
            let present(se) = SliceElement.from_pointee(pt) {
            return present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
        }
        return none
    }
    if let success(ft) = capture product_field_type(context.types.store, context.sources, context.declarations, context.mounts,
        context.libraries, context.owner.module_index, none, ann) {
        let store = read context.types.store
        let id = ft.id()
        let dt = DataType.Store(id)
        if let present(s) = dt.scalar() { return present(ValueType.Concrete(s)) }
        if let present(p) = store.product_of(dt) { return present(ValueType.Product(p)) }
        if let present(e) = store.enumeration_of(dt) { return present(ValueType.Enumeration(e)) }
        if let present(a) = store.array_of(dt) { return present(ValueType.Array(a)) }
        if let present(cp) = store.optional_payload_of(dt) { return present(ValueType.Optional(cp)) }
        if store.is_text_data(dt) { return present(ValueType.Text(SliceBacking.Anonymous)) }
        if let present((pt, backing)) = store.field_slice_of(ft) {
            if let Pointee.Scalar(Scalar.U8) = pt {
                if let SliceBacking.Static | SliceBacking.Parameter(_) = backing {
                    return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
                }
            }
            if let SliceBacking.Parameter(_) = backing, let present(se) = SliceElement.from_pointee(pt) {
                return present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
            }
            return none
        }
        if let present(acc) = store.byte_slice_pointer_of(dt) { return present(ValueType.ByteSlicePointer(acc)) }
        if !store.is_byte_tail_field(ft) && !store.is_mutable_region_bytes_field(ft) &&
            store.field_region_product_of(ft).is_none() && store.field_erased_mut_write_of(ft).is_none() &&
            store.field_erased_pointer_of(ft).is_none() && store.outcome_of(dt).is_none() && !store.is_callable(id) {
            return present(store_value_type(context, id))
        }
        return none
    }
    none
}

// `Type.member(...)` naming a type rather than a module: a body-less interface method and a
// destructor cannot be called through the type name.
pub parent fn require_callable_type_member<region r>(read context: Context<region r>, read body: Body, scope: usize,
    callee: SyntaxNode): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    let member = node(parsed, child(parsed, callee, 1u32))
    if !base.kind.is(NodeKind.Name) || !member.kind.is(NodeKind.Name) { return }
    let base_name = try name(bytes, parsed, base)
    if context.resolve(body, base_name).is_present() || declared_module(context.sources, scope, base_name).is_present() { return }
    let present(nominal) = context.declarations[scope].type_names.get(base_name) else { return }
    let member_name = try name(bytes, parsed, member)
    match *nominal {
        NominalType.Interface(contract) => {
            let defined = source_file(context.sources, contract.module_index)
            let table = read context.declarations[contract.module_index].interfaces
            for method in table.method_declarations(contract.index) {
                let shape = try interfaces.method_shape(defined.bytes.as_slice(), defined.syntax, node(defined.syntax, method))
                if shape.name == member_name && shape.body.is_none() {
                    throw CheckError(CheckPhase.Type, callee.span,
                        "an interface method without a body cannot be called through the interface name; call it as a method or as 'T.(Interface).method'")
                }
            }
        },
        NominalType.Product(product) => {
            if member_name.as_slice() == b"drop" && context.declarations[product.module_index].products[product.index].destructor.is_present() {
                throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
            }
        },
        _ => {}
    }
}

fn resolve_scope_module<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode, span: Span,
    start_scope: usize): usize throws CheckError {
    if start_scope == context.owner.module_index {
        return try module_target(context, body, base, span)
    }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var components = List<SyntaxNode>()
    var head = base
    while head.kind.is(NodeKind.Field) {
        components.push(node(parsed, child(parsed, head, 1u32)))
        head = node(parsed, child(parsed, head, 0u32))
    }
    if !head.kind.is(NodeKind.Name) { throw unsupported_reason(span, CheckReason.UnsupportedCallShape) }
    components.push(head)
    components.reverse()
    var scope = start_scope
    var first = 0usize
    let first_name = try name(bytes, parsed, components[0usize])
    let raw = read bytes[components[0usize].span.begin as usize..components[0usize].span.end as usize]
    var relative = raw == b"self" || raw == b"super"
    if let present(lib) = context.libraries.get(first_name) {
        scope = *lib
        first = 1usize
        relative = false
    } else if raw == b"self" {
        first = 1usize
    }
    for i in first..components.len() {
        let comp = components[i]
        let craw = read bytes[comp.span.begin as usize..comp.span.end as usize]
        if relative && craw == b"super" {
            let present(parent) = context.sources[scope].parent else {
                throw CheckError(CheckPhase.Name, span, "'super' escapes the package root")
            }
            scope = parent
            continue
        }
        relative = false
        let cname = try name(bytes, parsed, comp)
        if let present(link) = declared_module(context.sources, scope, cname) {
            scope = link.index
        } else if let present(imp) = context.declarations[scope].imports.get(cname), let present(idx) = imp.namespace {
            scope = idx
        } else {
            throw CheckError(CheckPhase.Name, span, "unresolved module")
        }
    }
    scope
}

// Whether the method `method` declared in the body of product `origin` has its own generic
// parameters; none when the body declares no such method.
fn declared_method_generics<region r>(read context: Context<region r>, origin: ProductId, read method: [u8]): bool? {
    // Methods of the product, wherever declared, are its inherent methods: their own declaration
    // says whether they bind generic parameters (`fn make<U>()`), separate from the owner's.
    let wanted = read method[0usize..method.len()]
    if let present(found) = context.declarations[origin.module_index].inherent_methods.get((0u8, origin.index, wanted.to_vec())) {
        let declaration = *found
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        let declared = source_file(context.sources, declaration.module_index)
        let declared_syntax = read declared.syntax
        let function = node(declared_syntax, header.declaration)
        if !function.kind.is(NodeKind.Function) { return none }
        for part in function.children.begin..function.children.end {
            let piece = node(declared_syntax, declared_syntax.children[part as usize])
            if piece.kind.is(NodeKind.GenericParameters) { return present(true) }
            if piece.kind.is(NodeKind.Parameters) { break }
        }
        return present(false)
    }
    let members = context.declarations[origin.module_index].products[origin.index].members
    if !members.kind.is(NodeKind.Members) { return none }
    let source = source_file(context.sources, origin.module_index)
    let syntax = read source.syntax
    let text = source.bytes.as_slice()
    for position in members.children.begin..members.children.end {
        let member = node(syntax, syntax.children[position as usize])
        if !member.kind.is(NodeKind.Function) { continue }
        var matched = false
        var generic = false
        for part in member.children.begin..member.children.end {
            let piece = node(syntax, syntax.children[part as usize])
            if !matched && piece.kind.is(NodeKind.Name) {
                if read text[piece.span.begin as usize..piece.span.end as usize] != wanted { break }
                matched = true
            } else if matched && piece.kind.is(NodeKind.GenericParameters) { generic = true }
        }
        if matched { return present(generic) }
    }
    none
}

pub parent fn generic_application_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool, 
    capturing: bool, projecting: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let definition_scope = macro_reference_scope(context.source, path.span.begin)
    let va_scope = if let present(d) = definition_scope { d } else { context.owner.module_index }
    let va_target_opt: ProductId? = if path.kind.is(NodeKind.Name),
        let success(sp) = take capture name(bytes, parsed, path),
        let success(present(NominalType.Product(t))) = capture visible_nominal(context, va_scope, sp, path.span) {
        present(t)
    } else if path.kind.is(NodeKind.Field),
        let success(m_idx) = capture module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span),
        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, path, 1u32))),
        let success(present(NominalType.Product(t))) = capture visible_nominal(context, m_idx, sp, path.span) {
        present(t)
    } else { none }
    if let present(va_target) = va_target_opt {
        let va_prod = read context.declarations[va_target.module_index].products[va_target.index]
        if va_prod.name.as_slice() == b"VaList",
            let present(core_idx) = context.libraries.get(b"core".to_vec()),
            let present(ffi_link) = declared_module(context.sources, *core_idx, b"ffi".to_vec()),
            va_target.module_index == ffi_link.index {
            throw CheckError(CheckPhase.Type, item.span, "VaList construction requires a compiler-owned variadic frame")
        }
    }
    if !body.required_constant && try intrinsic_path(context, body, path, b"caller_location", definition_scope) {
        let scope = if let present(definition) = definition_scope { definition } else { context.owner.module_index }
        let target = try caller_location(context, callee, arguments, scope)
        let result = present(ValueType.Product(target))
        body.record(id, Fact(result, present(Binding.CallerLocation(target)), none))
        return result
    }
    if try intrinsic_path(context, body, path, b"variant_ordinal", definition_scope) {
        // The enum tag of a value widened to `usize`; 0 for a type that is not an enum.
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let argument = child(parsed, arguments, 0u32)
        let value = try expression(context, mut body, argument, reachable, false, false, none, false, false, true)
        if value.is_none() { return none }
        let result = present(ValueType.Concrete(Scalar.Usize))
        body.record(id, Fact(result, present(Binding.Ext(90u8, 0u8, argument, NodeId(0u32), NodeId(0u32))), none))
        return result
    }
    if let present((root, identity)) = take try type_query(context, path), unshadowed_core(context, body, root, definition_scope) {
        let ty = try type_query_annotation(parsed, callee, arguments)
        let (value, binding) = if identity {
            (ValueType.Concrete(Scalar.U64), Binding.TypeIdentity(try checked_type_identity(context, ty)))
        } else {
            if body.required_constant { throw unsupported_reason(callee.span, CheckReason.UnsupportedRequiredConstant) }
            let target = try named_type_identity(context, ty)
            if let present(product) = context.types.store.product_of(DataType.Store(target.id())) {
                let header = read context.declarations[product.module_index].products[product.index]
                if header.application.is_present() || (header.members.kind.is(NodeKind.TypeTuple) &&
                    !context.layouts[product.module_index][product.index].value_eligible) { throw unsupported_reason(ty.span, CheckReason.UnsupportedCallTypeName) }
            } else if let present(Pointee.Product(product)) = context.types.store.identity_slice_element(target) {
                let header = read context.declarations[product.module_index].products[product.index]
                if header.application.is_present() || (header.members.kind.is(NodeKind.TypeTuple) &&
                    !context.layouts[product.module_index][product.index].value_eligible) { throw unsupported_reason(ty.span, CheckReason.UnsupportedCallTypeName) }
            }
            (ValueType.Text(SliceBacking.Static), Binding.TypeName(target))
        }
        let result = present(value)
        body.record(id, Fact(result, present(binding), none))
        return result
    }
    if let present(bits) = try object_layout(context, body, callee, arguments) {
        if arguments.children.end - arguments.children.begin == 1u32 {
            let op_name = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
            let is_align = op_name.as_slice() == b"align_of_val"
            let operand_id = child(parsed, arguments, 0u32)
            let generics = node(parsed, child(parsed, callee, 1u32))
            let arg_node = node(parsed, child(parsed, generics, 0u32))
            let ann = node(parsed, child(parsed, arg_node, 0u32))
            let expected_op = try layout_operand_type(context, ann)
            let operand_val = try expression(context, mut body, operand_id, reachable, false, false, expected_op, false, false, true)
            if let present(exp_vt) = expected_op, operand_val.is_present() {
                try require_value_type(context, mut body, operand_val, exp_vt, node(parsed, operand_id).span)
            }
            let value = if operand_val.is_present() { present(ValueType.Concrete(Scalar.Usize)) } else { none }
            let is_erased = match operand_val {
                present(ValueType.Erased(_)) => true,
                present(ValueType.Store(tid)) => context.types.store.is_erased(store_unwrap_view(context, tid).0),
                _ => false
            }
            let constant = if is_erased { none } else { present(bits as u128) }
            body.record(id, Fact(value, present(Binding.SizeOfVal(if is_align { 1u8 } else { 0u8 }, operand_id)), constant))
            return value
        }
        if bits == 0xfffffffffffffffe_u64 || bits == 0xfffffffffffffffd_u64 {
            let owned = bits == 0xfffffffffffffffe_u64
            let value = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(value, present(Binding.Ext(21u8, owned as u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
            return value
        }
        let value = present(ValueType.Concrete(Scalar.Usize))
        body.record(id, Fact(value, none, present(bits as u128)))
        return value
    }
    let types = node(parsed, child(parsed, callee, 1u32))
    let ref_scope = if let present(scope) = definition_scope { scope } else { context.owner.module_index }
    // Type arguments on a static method that declares no generic parameters of its own: the
    // owner's parameters are not the method's (the seed's explicit argument count check).
    if path.kind.is(NodeKind.Field) && node(parsed, child(parsed, path, 0u32)).kind.is(NodeKind.Name) {
        var type_arguments = 0u32
        for position in types.children.begin..types.children.end {
            if !node(parsed, parsed.children[position as usize]).kind.is(NodeKind.TypeRegionArgument) { type_arguments += 1u32 }
        }
        let base = node(parsed, child(parsed, path, 0u32))
        if type_arguments != 0u32, let success(owner_name) = take capture name(bytes, parsed, base),
            context.resolve(body, owner_name).is_none(),
            let success(present(NominalType.Product(origin))) = take capture visible_nominal(context, ref_scope, owner_name, path.span),
            let success(method_name) = take capture name(bytes, parsed, node(parsed, child(parsed, path, 1u32))),
            let present(false) = declared_method_generics(context, origin, method_name.as_slice()) {
            throw CheckError(CheckPhase.Type, item.span, "excess explicit generic arguments")
        }
    }
    let generic_product_origin = {
        var m_idx = ref_scope
        var id_node = path
        var ok = true
        if path.kind.is(NodeKind.Field) {
            match capture resolve_scope_module(context, body, node(parsed, child(parsed, path, 0u32)), path.span, ref_scope) {
                success(m) => { m_idx = m; id_node = node(parsed, child(parsed, path, 1u32)) },
                failure(_) => { ok = false }
            }
        } else if !path.kind.is(NodeKind.Name) { ok = false }
        if ok, let success(sp) = take capture name(bytes, parsed, id_node),
            let success(present(NominalType.Product(origin))) = capture visible_nominal(context, m_idx, sp, path.span),
            !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() ||
                !context.declarations[origin.module_index].products[origin.index].regions.is_empty() {
            present(origin)
        } else { none }
    }
    if let present(origin) = generic_product_origin,
        context.declarations[origin.module_index].products[origin.index].parameters.is_empty(),
        context.declarations[origin.module_index].constructors.get(origin.index).is_none(),
        context.layouts[origin.module_index][origin.index].region_field.is_present() {
        // `P<region s>(..)` over a product generic only over regions: the generated constructor
        // tracks the backing of its regional fields exactly as the unapplied `P(..)` does.
        let checked = match try resolve_direct_target(context, mut body, item, id, path, arguments,
            reachable, expected_value, capturing, projecting) {
            DirectCallTarget.Resolved(_) => { throw unsupported_reason(callee.span, CheckReason.UnsupportedCallTarget) },
            DirectCallTarget.Checked(result) => result
        }
        return checked
    }
    if let present(origin) = generic_product_origin {
        let scope = ref_scope
        let exp_prod = match expected_value {
            present(ValueType.Product(ep)) => present(ep),
            present(ValueType.Store(tid)) => store_product_id(context, tid),
            _ => none
        }
        let expected_matching = if let present(ep) = exp_prod,
            let present(app) = context.declarations[ep.module_index].products[ep.index].application.as_view(),
            app.origin.is(origin) { present(ep) } else { none }
        let product = if context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
            origin
        } else if let present(ep) = expected_matching { ep } else {
            let present(product_ref) = context.declarations[context.owner.module_index].product_applications.get(callee.span.begin) else {
                body.product_demand = present(ProductDemand.GenericApplyProduct(scope, child(parsed, item, 0u32), callee.span))
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
            }
            *product_ref
        }
        if let present(ctor_decl) = context.declarations[product.module_index].constructors.get(product.index) {
            let present(fn_idx) = context.declarations[ctor_decl.module_index].definition_ids[ctor_decl.index] else {
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallTarget)
            }
            let target = FunctionId(ctor_decl.module_index, fn_idx)
            let signature = read context.declarations[target.module_index].functions[target.index]
            let supplied = (arguments.children.end - arguments.children.begin) as usize
            if supplied != signature.parameters.len() {
                let bname = context.declarations[origin.module_index].products[origin.index].name.as_slice()
                body.detail = alloc.string.from_text("no constructor of '")
                body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                body.detail.push_str("' accepts this argument shape")
                throw CheckError(CheckPhase.Type, item.span, "no constructor accepts this argument shape")
            }
            var completes = true
            for pos in 0usize..supplied {
                let arg = child(parsed, arguments, pos as u32)
                completes = (try call_argument(context, mut body, arg, reachable && completes, signature.parameters[pos])) && completes
            }
            let result = if completes { present(ValueType.Product(product)) } else { none }
            body.record(id, Fact(result, present(Binding.Function(target)), none))
            return result
        }
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, product, b"".to_vec(), true) {
            body.product_demand = present(ProductDemand.GenericConstructor(product, callee.span))
            throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
        }
        let state = read context.layouts[product.module_index][product.index]
        let supplied = (arguments.children.end - arguments.children.begin) as usize
        let header = read context.declarations[product.module_index].products[product.index]
        let union_type = node(source_file(context.sources, product.module_index).syntax, header.declaration).kind.is(NodeKind.Union)
        if union_type && supplied != 1usize {
            throw CheckError(CheckPhase.Type, item.span, "union constructor requires exactly one named field")
        }
        if !union_type && supplied != state.fields.len() {
            throw CheckError(CheckPhase.Type, item.span, "product constructor argument count does not match its fields")
        }
        var completes = true
        for pos in 0usize..supplied {
            let raw = child(parsed, arguments, pos as u32)
            var field = pos
            var arg = raw
            if node(parsed, raw).kind.is(NodeKind.NamedArgument) && node(parsed, raw).children.end - node(parsed, raw).children.begin == 2u32 {
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, node(parsed, raw), 0u32)))
                field = state.fields.len()
                for candidate in 0usize..state.fields.len() {
                    if state.fields[candidate].name.as_slice() == spelling.as_slice() { field = candidate; break }
                }
                if field == state.fields.len() { throw CheckError(CheckPhase.Name, node(parsed, raw).span, "unknown field", CheckReason.UnknownField) }
                arg = child(parsed, node(parsed, raw), 1u32)
            } else if union_type {
                throw CheckError(CheckPhase.Type, node(parsed, raw).span, "union constructor requires exactly one named field")
            }
            let expected = try value_field_type(context.types.store, state.fields[field].field_type, node(parsed, arg).span)
            let actual = try expression(context, mut body, arg, reachable && completes, expected.is_byte_view(), false, present(expected))
            if !coerce_placeholder_value(context, mut body, arg, actual, expected) {
                try require_value_type(context, mut body, actual, expected, node(parsed, arg).span)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes { present(ValueType.Product(product)) } else { none }
        body.record(id, Fact(result, present(Binding.Construct(product)), none))
        return result
    }
    if body.required_constant || (definition_scope.is_present() && ref_scope != context.owner.module_index) {
        let declaration = if let present(method) = try static_method_path(context, mut body, path) { method } else {
            var module_index = ref_scope
            var identifier = path
            if path.kind.is(NodeKind.Field) {
                module_index = try resolve_scope_module(context, body, node(parsed, child(parsed, path, 0u32)), path.span, ref_scope)
                identifier = node(parsed, child(parsed, path, 1u32))
            } else if !path.kind.is(NodeKind.Name) { throw unsupported_reason(path.span, CheckReason.UnsupportedCallShape) }
            let spelling = try name(bytes, parsed, identifier)
            if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
                throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
            }
            try function_target(context, module_index, spelling, path.span)
        }
        if body.required_constant && !is_const_function(context, declaration) {
            throw unsupported_constant_expression(callee.span)
        }
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        let present(generic) = header.generics.as_view() else {
            throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
        }
        if generic.implicit_read { throw unsupported_reason(types.span, CheckReason.UnsupportedCallTarget) }
        let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, generic, present(types),
            arguments, reachable, capturing, projecting, expected_value)
        body.record(id, Fact(value, none, none))
        return value
    }
    let value = try specialize_call(context, mut body, NodeId(id.index), path, types, arguments, reachable, capturing, projecting, expected_value)
    body.record(id, Fact(value, none, none))
    return value
}
