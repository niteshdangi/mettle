import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, EnumId, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import super.super.super.interface_solving.interfaces
import super.super.super.{ Body, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Declarations, FunctionDeclaration, FunctionId, GenericArgument, GenericSignature, GenericType, NominalType, ProductState, SourceModule, Specialization, SpecializationArguments, SpecializedEffect, ValueType, child, name, node, primitive_scalar, require_type, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ inherited_read_contract, read_product_type }
import super.super.super.declaration.declaration_syntax.{ required_parameter_count }
import super.super.generic_bodies.body_helpers.{ dependent_product_parts, generic_type_argument }
import super.super.super.resolution.name_lookup.{ same_type_identity }
import super.super.obligations.{ typed_bound_method }
import super.super.super.checking.body_checking.expression
import super.super.super.checking.arguments.{ call_argument_value, place_argument }
import super.super.super.checking.store_support.{ store_scalar }

internal fn specialize_read_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, capturing: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    let decl_bytes = source_file(context.sources, declaration.module_index).bytes.as_slice()
    if supplied > signature.parameters.len() ||
        (supplied < signature.parameters.len() && supplied < required_parameter_count(decl_parsed, decl_header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var read_types = List<DataType>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let span = node(parsed, argument).span
        match signature.parameters[index] {
            GenericType.ReadInterface(bound) => {
                let param_mut = if index < decl_header.parameters.len(),
                    let present(op) = node(decl_parsed, decl_header.parameters[index]).operation {
                    let sp = decl_parsed.tokens[op as usize].span
                    read decl_bytes[sp.begin as usize..sp.end as usize] == b"mut"
                } else { false }
                if let success(present(value)) = capture place_argument(context, mut body, argument, reachable && completes, !param_mut) {
                    let product = if let ValueType.Product(product) = value { present(product) }
                        else if let ValueType.ReadProduct(product) = value { present(product) }
                        else if let ValueType.ReadByteProduct(product) = value { present(product) }
                        else if let ValueType.Store(tid) = value {
                            let dt = DataType.Store(tid)
                            if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                            else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                            else { context.types.store.product_of(dt) }
                        }
                        else { none }
                    if let present(product) = product {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() || (if let ValueType.Store(tid) = value { context.types.store.is_text_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            // A bare interface taken by value keeps its Sized requirement.
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() || (if let ValueType.Store(tid) = value { context.types.store.is_byte_view_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericInterfaceArgument) }
                } else {
                    let val = try expression(context, mut body, argument, reachable && completes, true)
                    let present(value) = val else { completes = false; continue }
                    let prod_opt = match value {
                        ValueType.Product(p) => present(p),
                        ValueType.ReadProduct(p) => present(p),
                        ValueType.ReadByteProduct(p) => present(p),
                        ValueType.Store(tid) => {
                            let dt = DataType.Store(tid)
                            if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                            else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                            else { context.types.store.product_of(dt) }
                        },
                        _ => none
                    }
                    if let present(product) = prod_opt {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() || (if let ValueType.Store(tid) = value { context.types.store.is_text_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            // A bare interface taken by value keeps its Sized requirement.
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() || (if let ValueType.Store(tid) = value { context.types.store.is_byte_view_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericInterfaceArgument) }
                }
            },
            GenericType.Store(tid) => {
                let dt = DataType.Store(tid)
                let store = read context.types.store
                if let present(scalar) = store_scalar(tid) {
                    let expected = ValueType.Concrete(scalar)
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
                    if !scalar.is(Scalar.Unit) { try require_type(store, mut body, actual, expected, span) }
                    completes = completes && actual.is_present()
                } else if let present(payload) = store.optional_payload_of(dt) {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Optional(payload))) && completes
                } else if let present((SliceElement.Byte, _)) = store.tracked_slice_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                } else if store.read_product_place(dt).is_present() || store.read_byte_product_of(dt).is_present() {
                    let actual = try place_argument(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                } else if let present(p) = store.product_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Product(p)))
                    completes = completes && actual.is_present()
                } else if store.tracked_slice_of(dt).is_present() {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, none, false, false, true)
                    completes = completes && actual.is_present()
                } else if let present(e) = store.enumeration_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Enumeration(e)))
                    completes = completes && actual.is_present()
                } else {
                    let actual = try expression(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                }
            },
            _ => {
                let actual = try expression(context, mut body, argument, reachable && completes, true)
                completes = completes && actual.is_present()
            }
        }
    }
    let (result_data, result_value): (DataType?, ValueType) = match signature.result {
        GenericType.Store(id) => { let dt = DataType.Store(id); (present(dt), ValueType.from_result(context.types.store, dt)) },
        _ => { let dt = DataType.from_scalar(Scalar.Unit); (present(dt), ValueType.from_result(context.types.store, dt)) }
    }
    let error_data = if let present(err) = signature.error {
        if let GenericType.Store(id) = err {
            let dt = DataType.Store(id)
            if context.types.store.product_of(dt).is_present() || context.types.store.enumeration_of(dt).is_present() || dt.scalar().is_present() {
                present(dt)
            } else { none }
        } else { none }
    } else { none }
    let (effect, out_value) = if let present(err_ty) = error_data {
        if !body.propagating {
            throw CheckError(CheckPhase.Effects, arguments.span, "throwing call requires try or capture")
        }
        if capturing {
            let ok_p = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
            let err_p = if let present(p) = context.types.store.effect_payload(err_ty) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
            let outcome = OutcomeType(ok_p, err_p)
            (SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            try body.add_effect(err_ty, arguments.span)
            (SpecializedEffect.Propagate(err_ty), result_value)
        }
    } else {
        (SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration, SpecializationArguments.ReadProducts(take read_types), effect))
    if completes { present(out_value) } else { none }
}

internal fn bound_instance_method<region r>(read context: Context<region r>, read base: CheckedPlace, product: ProductId,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || !base.path.fields.is_empty() { return none }
    let owner = context.owner.module_index
    let scope = read context.declarations[owner]
    let origin = scope.parameter_owners[context.owner.index]
    if origin >= scope.function_headers.len() { return none }
    let header = read scope.function_headers[origin]
    let present(signature) = header.generics.as_view() else { return none }
    let param_slot = if header.method_receiver.is_present() {
        if root.index == 0usize { return none } else { root.index - 1usize }
    } else { root.index }
    if param_slot >= signature.parameters.len() { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let method = try name(bytes, parsed, member)
    let parameter = signature.parameters[param_slot]
    if let GenericType.Store(p_tid) = parameter,
        let present(index) = context.types.store.mut_generic_param_slot(p_tid),
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span) {
        let table = read context.declarations[contract.module_index].interfaces
        let witness = try table.read_instance(contract.index, product, member.span)
        return table.witness_method(witness, method)
    }
    // A `read value: T` (or by-value) parameter calls the method of the bound that declares it, even when the
    // concrete type has another interface method of the same name (`Debug.fmt` beside `Display.fmt`).
    let shared_slot = if let GenericType.Store(p_tid) = parameter {
        if let present(i) = context.types.store.read_generic_param_slot(p_tid) { present(i) }
        else { context.types.store.generic_param_slot(p_tid) }
    } else { none }
    if let present(index) = shared_slot,
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span),
        let success(witness) = capture context.declarations[contract.module_index].interfaces.read_instance(contract.index, product, member.span),
        let present(target) = context.declarations[contract.module_index].interfaces.witness_method(witness, method) {
        return present(target)
    }
    let GenericType.ReadInterface(bound) = parameter else { return none }
    let bound_table = read context.declarations[bound.module_index].interfaces
    if let success(witness) = capture bound_table.read_instance(bound.index, product, member.span),
        let present(target) = bound_table.witness_method(witness, method) {
        return present(target)
    }
    let declared = try inherited_read_contract(context.declarations, bound, method, member.span)
    let table = read context.declarations[declared.module_index].interfaces
    let instance = try table.read_instance(declared.index, product, member.span)
    present(table.read_method(instance, method))
}

internal fn default_witness_method<region r>(read context: Context<region r>, read base: CheckedPlace,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || root.index != 0usize || !base.path.fields.is_empty() { return none }
    let owner = context.owner
    let present(binding) = context.declarations[owner.module_index].interface_defaults.get(owner.index) else { return none }
    let (definition, witness) = *binding
    let method = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    let present(target) = context.declarations[definition.module_index].interfaces.witness_method(witness, method) else {
        if let present(contracts) = context.declarations[definition.module_index].interfaces.typed_methods(definition.index),
            contracts.contains_key(method) { return none }
        if context.declarations[definition.module_index].interfaces.abstract_methods(definition.index).contains_key(method) {
            return none
        }
        // A super-interface method the witness does not carry (a generic implementation's own method):
        // resolve it like any other receiver call on `Self`.
        if ancestor_declares_method(context.declarations, definition, method) { return none }
        throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
    }
    present(target)
}

fn ancestor_declares_method(read declarations: List<Declarations>, definition: interfaces.InterfaceId,
    read method: List<u8>): bool {
    var queue = List<(usize, usize)>()
    for edge in declarations[definition.module_index].interfaces.parents(definition.index) {
        queue.push((edge.contract.module_index, edge.contract.index))
    }
    var seen = Set<(usize, usize)>()
    var cursor = 0usize
    while cursor < queue.len() {
        let (pm, pi) = queue[cursor]
        cursor += 1usize
        if !seen.insert((pm, pi)) { continue }
        let table = read declarations[pm].interfaces
        if let present(contracts) = table.typed_methods(pi), contracts.contains_key(method) { return true }
        if table.abstract_methods(pi).contains_key(method) || table.read_contract(pi, method).is_present() { return true }
        for edge in table.parents(pi) {
            queue.push((edge.contract.module_index, edge.contract.index))
        }
    }
    false
}

internal fn scalar_witness_method<region r>(read context: Context<region r>, scalar: Scalar, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(base) = place.as_view(), let present(target) = try default_witness_method(context, base, member) {
        return present(target)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.scalar_instance_method(
        scalar, method_name, member.span) {
        return present(found)
    }
    for entry in context.declarations[context.owner.module_index].imports {
        if let present(imported_mod) = entry.value.namespace {
            if let present(found) = try context.declarations[imported_mod].interfaces.scalar_instance_method(
                scalar, method_name, member.span) {
                return present(found)
            }
        }
        if let present(decl) = entry.value.nominal {
            let mod_idx = match decl {
                NominalType.Interface(id) => present(id.module_index),
                _ => none
            }
            if let present(idx) = mod_idx {
                if let present(found) = try context.declarations[idx].interfaces.scalar_instance_method(
                    scalar, method_name, member.span) {
                    return present(found)
                }
            }
        }
    }
    for lib in context.libraries {
        let lib_pkg = context.sources[lib.value].package_index
        for module_index in 0usize..context.declarations.len() {
            if context.sources[module_index].package_index != lib_pkg { continue }
            if let present(found) = try context.declarations[module_index].interfaces.scalar_instance_method(
                scalar, method_name, member.span) {
                return present(found)
            }
        }
    }
    none
}

internal fn enum_witness_method<region r>(read context: Context<region r>, target: EnumId, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(base) = place.as_view(), let present(found) = try default_witness_method(context, base, member) {
        return present(found)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.enum_instance_method(
        target, method_name, member.span) {
        return present(found)
    }
    for entry in context.declarations[context.owner.module_index].imports {
        if let present(imported_mod) = entry.value.namespace {
            if let present(found) = try context.declarations[imported_mod].interfaces.enum_instance_method(
                target, method_name, member.span) {
                return present(found)
            }
        }
        if let present(decl) = entry.value.nominal {
            let mod_idx = match decl {
                NominalType.Interface(id) => present(id.module_index),
                _ => none
            }
            if let present(idx) = mod_idx {
                if let present(found) = try context.declarations[idx].interfaces.enum_instance_method(
                    target, method_name, member.span) {
                    return present(found)
                }
            }
        }
    }
    for lib in context.libraries {
        let lib_pkg = context.sources[lib.value].package_index
        for module_index in 0usize..context.declarations.len() {
            if context.sources[module_index].package_index != lib_pkg { continue }
            if let present(found) = try context.declarations[module_index].interfaces.enum_instance_method(
                target, method_name, member.span) {
                return present(found)
            }
        }
    }
    none
}

// A by-value generic parameter (`take x: R`, `x: R`, `take h: Holder<R>`) whose substituted type
// is a region product (`SliceReader<region r>`, or a region-free application that stores one).
pub parent fn by_value_generic_parameter(read store: nylon_types.TypeStore, value: GenericType, owned: bool): bool {
    if let GenericType.Store(tid) = value {
        if store.generic_param_slot(tid).is_present() { return true }
        return owned && tid.same(nylon_types.store.records.TypeId.unit())
    }
    owned && dependent_product_parts(value).is_present()
}

// Such a parameter carries its region as its own backing, like a format message parameter.
internal fn regional_by_value(mut store: nylon_types.TypeStore, read layouts: List<List<ProductState>>, value: DataType, slot: usize): DataType? {
    let present(product) = store.product_of(value) else { return none }
    if layouts[product.module_index][product.index].region_field.is_none() { return none }
    present(store.region_product(product, SliceBacking.Parameter(slot)))
}

// A specialized free function whose result is a region product views its one by-value region-product
// parameter (`regional_by_value`), so the call's result takes that argument's backing.
internal fn regional_generic_result<region r>(read context: Context<region r>, read body: Body,
    read generic: GenericSignature, arguments: SyntaxNode, result: DataType, span: Span): ValueType? throws CheckError {
    let present(product) = context.types.store.product_of(result) else { return none }
    if context.layouts[product.module_index][product.index].region_field.is_none() { return none }
    let parsed = read context.source.syntax
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    var count = 0usize
    var found = SliceBacking.Anonymous
    for index in 0usize..supplied {
        if index >= generic.parameters.len() { break }
        let owned = index < generic.takes.len() && generic.takes[index]
        if !by_value_generic_parameter(context.types.store, generic.parameters[index], owned) { continue }
        let argument = child(parsed, arguments, index as u32)
        if let present(fact) = body.expressions[argument.index as usize - body.first],
            let present(ValueType.RegionProduct(_, backing)) = fact.scalar {
            count += 1usize
            found = backing
        }
    }
    if count != 1usize { return none }
    if let SliceBacking.Temporary(_) = found { throw unsupported_reason(span, CheckReason.UnsupportedGenericRegionResult) }
    present(ValueType.RegionProduct(product, found))
}

pub parent fn value_to_data(mut store: nylon_types.TypeStore, value: ValueType): DataType {
    match value {
        ValueType.Concrete(scalar) => DataType.from_scalar(scalar),
        ValueType.Product(id) => store.product_data(id),
        ValueType.ReadProduct(id) => store.place(Pointee.Product(id), PointerAccess.Read),
        ValueType.MutReceiverResult(id) => store.place(Pointee.Product(id), PointerAccess.Mut),
        ValueType.ReadByteProduct(id) => store.read_byte_product(id),
        ValueType.Enumeration(id) => store.enumeration_data(id),
        ValueType.Optional(payload) => store.optional_data(payload),
        ValueType.Outcome(outcome) => store.outcome_data(outcome),
        ValueType.Array(array) => store.array_data(array),
        ValueType.Store(tid) => DataType.Store(tid),
        ValueType.ByteSlicePointer(acc) => store.byte_slice_pointer(acc),
        ValueType.DoublePointer(access, inner) => {
            let inner_id = store.thin_pointer(inner).id()
            let mode = if let PointerAccess.Mut = access { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
            DataType.Store(store.pointer_type(inner_id, mode))
        },
        ValueType.Text(SliceBacking.Temporary(_)) => store.text_data(SliceBacking.Anonymous),
        ValueType.Text(b) => store.text_data(b),
        ValueType.TrackedSlice(se, b) => store.backing_view(b, se),
        ValueType.MutableBytes(b) => store.mutable_bytes(b),
        ValueType.RegionProduct(id, b) => store.region_product(id, b),
        ValueType.ExclusiveByteDescriptor(id, b) => store.exclusive_byte_descriptor(id, b),
        ValueType.ScalarView(sc, m) => store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read }),
        ValueType.AtomicPlace(sc) => store.read_atomic_pointer(sc),
        ValueType.AtomicOrdering => store.ordering_data(),
        ValueType.VaList => store.va_list_data(),
        ValueType.Callable(id) => store.callable_data(id),
        ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape) => store.erased_data(shape),
        ValueType.RawBytePointer(id, _) => store.raw_byte_pointer(id),
        _ => panic("unsupported specialization result value")
    }
}

// The existing application a parameter annotation written over the generic parameters
// (`Slot<T>`, nested as in `Shared<Slot<T>>`) names at one instance.
pub parent fn unit_parameter_product(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, owner: usize, read names: List<List<u8>>,
    read arguments: [GenericArgument], target: SyntaxNode): ProductId? {
    if !target.kind.is(NodeKind.TypeApply) { return none }
    let decl_src = source_file(sources, owner)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let head = node(decl_parsed, child(decl_parsed, target, 0u32))
    let head_name_node: SyntaxNode? = if head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32 {
        present(node(decl_parsed, child(decl_parsed, head, 0u32)))
    } else if head.kind.is(NodeKind.Name) {
        present(head)
    } else { none }
    let present(hn) = head_name_node else { return none }
    let success(sp) = take capture name(decl_bytes, decl_parsed, hn) else { return none }
    var origin_opt: ProductId? = none
    if let present(found) = declarations[owner].type_names.get(sp), let NominalType.Product(p) = *found {
        origin_opt = present(p)
    } else if let present(imp) = declarations[owner].imports.get(sp), let present(NominalType.Product(p)) = imp.nominal {
        origin_opt = present(p)
    }
    let present(origin) = origin_opt else { return none }
    let res_args = node(decl_parsed, child(decl_parsed, target, 1u32))
    var wanted = List<TypeIdentity>()
    for pos in res_args.children.begin..res_args.children.end {
        let raw = node(decl_parsed, decl_parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else { return none }
        var resolved_ti: TypeIdentity? = none
        if arg_ann.kind.is(NodeKind.TypeApply) {
            if let present(inner) = unit_parameter_product(store, sources, declarations, owner, names, arguments, arg_ann) {
                resolved_ti = present(TypeIdentity.Store(store.product_data(inner).id()))
            }
        } else if arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
            let success(asp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
            for ni in 0usize..names.len() {
                if names[ni].as_slice() == asp.as_slice() && ni < arguments.len() {
                    resolved_ti = arguments[ni].find_identity(store)
                    break
                }
            }
            if resolved_ti.is_none(), let present(sc) = primitive_scalar(asp.as_slice()) {
                resolved_ti = store.find_identity_named(Pointee.Scalar(sc))
            }
            if resolved_ti.is_none(), let present(found) = declarations[owner].type_names.get(asp) {
                match *found {
                    NominalType.Product(p) => { resolved_ti = store.find_identity_named(Pointee.Product(p)) },
                    NominalType.Enumeration(e) => { resolved_ti = store.find_identity_named(Pointee.Enumeration(e)) },
                    _ => {}
                }
            }
        }
        let present(ti) = resolved_ti else { return none }
        wanted.push(ti)
    }
    if wanted.is_empty() { return none }
    let candidates = read declarations[origin.module_index].products
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() >= wanted.len() {
            var eq = true
            for wi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
            }
            if eq { return present(ProductId(origin.module_index, ci)) }
        }
    }
    none
}
