import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ Pointee, ProductId, Scalar }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, GenericArgument, NominalType, ProductDemand, ValueType }
import super.super.super.{ child, consuming_operand, declared_module, dependent_product_instance, name, node, owned_product_value, ref_cell_new_root, ref_cell_payload, require_type, unshadowed_core, unsupported_reason, value_field_type, visible_nominal }
import super.super.store_support.{ require_value_type, store_enum_id, store_product_id, store_scalar, value_type_to_store_id }
import super.super.super.resolution.intrinsics.intrinsic_root

pub parent fn ref_cell_constructor<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, id: NodeId, reachable: bool, expected: ValueType?): bool throws CheckError {
    let parsed = read context.source.syntax
    let present(root) = take try ref_cell_new_root(context, callee) else { return false }
    if !unshadowed_core(context, body, root) { return false }
    let present(mounted) = context.libraries.get(root) else { return false }
    let core = *mounted
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let expected_cell = match expected {
        present(ValueType.Product(cell)) => present(cell),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    let expected_payload = if let present(cell) = expected_cell, cell.module_index == core,
        ref_cell_payload(context.types.store, context.declarations, context.layouts, cell).is_present() {
        let fields = read context.layouts[core][cell.index].fields
        present(try value_field_type(context.types.store, fields[1usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_value_type(context, mut body, actual, ty, span) }
    let payload = match value {
        ValueType.Product(product) => Pointee.Product(product),
        ValueType.Enumeration(enumeration) => Pointee.Enumeration(enumeration),
        ValueType.Concrete(scalar) => Pointee.Scalar(scalar),
        ValueType.Optional(opt) => Pointee.from_optional(opt),
        ValueType.Integer(_) => {
            let scalar = body.integers.known(value).or(Scalar.I32)
            try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
            Pointee.Scalar(scalar)
        },
        ValueType.Store(tid) => {
            if let present(sc) = store_scalar(tid) { Pointee.Scalar(sc) }
            else if let present(p) = store_product_id(context, tid) { Pointee.Product(p) }
            else if let present(e) = store_enum_id(context, tid) { Pointee.Enumeration(e) }
            else if context.types.store.array_parts(tid).is_present() { context.types.store.pointee_form(tid) }
            else { Pointee.Store(tid) }
        },
        ValueType.Array(array) => Pointee.Array(array),
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedCallConstructorType) }
    }
    let present(cell) = context.declarations[core].ref_cells.get(payload.identity_key()) else {
        body.product_demand = present(ProductDemand.RefCell(core, payload, span))
        throw unsupported_reason(span, CheckReason.UnsupportedCallMaterialization)
    }
    if !owned_product_value(context.types.store, context.declarations, context.layouts, *cell) { throw unsupported_reason(span, CheckReason.UnsupportedCallConstructorType) }
    body.record(id, Fact(present(ValueType.Product(*cell)), present(Binding.ConstructRefCell(*cell)), none))
    true
}

fn builtin_wrapper_origin<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode): ProductId? throws CheckError {
    let parsed = read context.source.syntax
    if !callee.kind.is(NodeKind.Field) { return none }
    let bytes = context.source.bytes.as_slice()
    if (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { return none }
    let owner = node(parsed, child(parsed, callee, 0u32))
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    if let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()) {
        if let present(root) = take try intrinsic_root(context, owner, b"Cell", b"cell"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[cell_mod.index].type_names.get(b"Cell".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
        if let present(root) = take try intrinsic_root(context, owner, b"UnsafeCell", b"cell"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[cell_mod.index].type_names.get(b"UnsafeCell".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
    }
    if let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()) {
        if let present(root) = take try intrinsic_root(context, owner, b"MaybeUninit", b"mem"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[mem_mod.index].type_names.get(b"MaybeUninit".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
        if let present(root) = take try intrinsic_root(context, owner, b"ManuallyDrop", b"mem"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[mem_mod.index].type_names.get(b"ManuallyDrop".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
    }
    if owner.kind.is(NodeKind.Name),
        let present(NominalType.Product(origin)) = try visible_nominal(context, context.owner.module_index, try name(bytes, parsed, owner), owner.span) {
        let oname = context.declarations[origin.module_index].products[origin.index].name.as_slice()
        if let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            origin.module_index == cell_mod.index && (oname == b"Cell" || oname == b"UnsafeCell") {
            return present(origin)
        }
        if let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            origin.module_index == mem_mod.index && (oname == b"MaybeUninit" || oname == b"ManuallyDrop") {
            return present(origin)
        }
    }
    none
}

pub parent fn builtin_cell_constructor<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, id: NodeId, reachable: bool, expected: ValueType?): bool throws CheckError {
    let parsed = read context.source.syntax
    let present(origin) = try builtin_wrapper_origin(context, body, callee) else { return false }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let expected_prod = match expected {
        present(ValueType.Product(p)) => present(p),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    let matched_expected = if let present(p) = expected_prod,
        let present(app) = context.declarations[p.module_index].products[p.index].application.as_view(),
        app.origin.is(origin), !context.layouts[p.module_index][p.index].fields.is_empty() {
        present(p)
    } else { none }
    let expected_payload = if let present(p) = matched_expected {
        let fields = read context.layouts[p.module_index][p.index].fields
        present(try value_field_type(context.types.store, fields[0usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_value_type(context, mut body, actual, ty, span) }
    if let ValueType.Integer(_) = value {
        let scalar = body.integers.known(value).or(Scalar.I32)
        try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
    }
    let prod = if let present(p) = matched_expected { p } else {
        let present(tid) = value_type_to_store_id(context.types.store, body.integers, value) else { throw unsupported_reason(span, CheckReason.UnsupportedCallConstructorType) }
        let ga = GenericArgument.Store(tid)
        let present(found) = dependent_product_instance(context.declarations, origin, ga) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, ga, span))
            throw unsupported_reason(span, CheckReason.UnsupportedCallMaterialization)
        }
        found
    }
    body.record(id, Fact(present(ValueType.Product(prod)), present(Binding.Construct(prod)), none))
    true
}
