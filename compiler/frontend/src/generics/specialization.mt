import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import alloc.vec_deque.Deque;
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import mettle_types.{ DataType, EffectPayload, FieldType, InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar,
    SliceBacking, SliceElement };
import mettle_types.TypeIdentity;
import super.super.types.type_resolution.tuple_key;
import super.super.interface_solving.interfaces;
import super.super.{ BinaryProductDemand, Binding, Body, CallbackBound, CallbackOutput, CheckError, CheckPhase, CheckedPlace, ClosureDemand, Context, Declarations,
    DefaultArguments, DefinitionWork, Fact, Function, FunctionDeclaration, FunctionId, GenericArgument, GenericBounds, GenericSignature, GenericType,
    InherentOwner, MutArgument, NominalType, ProductDemand, ProductState, SourceModule, Specialization, SpecializationArguments, SpecializedEffect,
    TupleComponent, ValueType, child, has_byte_tail, name, node, owned_product_value, primitive_scalar, ref_cell_instance,
    ref_cell_payload, require_type, source_file, take_owned_place, unsupported };
import super.super.types.nominal_types.{ annotation_nominal, inherited_read_contract, product_pointee, read_product_type, signature_type,
    thin_pointee };
import super.super.declaration.declaration_syntax.{ contains_generic_parameter, enumeration, generic_parameter, parameter_default,
    required_parameter_count, thin_pointer_access };
import super.generic_bodies.{ dependent_product_parts, generic_type_argument, require_call_safety };
import super.super.resolution.name_lookup.{ function_target, module_target, same_type_identity, static_method_path };
import super.super.resolution.intrinsics.macro_reference_scope;
import super.obligations.{ dependent_copy_product, dependent_enum_instance, dependent_product_instance,
    require_all_concrete_bounds, require_concrete_bounds, typed_bound_method };
import super.super.checking.places.{ checked_place, ungroup };
import super.super.checking.body_checking.expression;
import super.super.checking.arguments.{ call_argument, call_argument_value, format_argument, optional_cell_argument, place_argument };

internal fn concrete_generic_type(read store: mettle_types.TypeStore, value: GenericType): DataType? {
    match value {
        GenericType.Scalar(scalar) => present(DataType.from_scalar(scalar)),
        GenericType.Product(id) => present(store.product_data(id)),
        GenericType.ReadProduct(id) => present(store.place(Pointee.Product(id), PointerAccess.Read)),
        GenericType.ReadSlice(se) => store.find_backing_view(SliceBacking.Anonymous, se),
        GenericType.MutProduct(id) => present(store.place(Pointee.Product(id), PointerAccess.Mut)),
        GenericType.MutScalar(scalar) => present(store.place(Pointee.Scalar(scalar), PointerAccess.Mut)),
        GenericType.ReadByteProduct(id) => present(store.read_byte_product(id)),
        GenericType.Enumeration(id) => present(store.enumeration_data(id)),
        GenericType.Optional(payload) => store.find_optional_data(payload),
        GenericType.FixedArray(array) => store.find_array_data(array),
        GenericType.ByteSlicePointer(access) => present(store.byte_slice_pointer(access)),
        GenericType.StaticText => store.find_text_data(SliceBacking.Static),
        GenericType.Bytes => store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous),
        GenericType.Store(id) => present(DataType.Store(id)),
        _ => none
    }
}

fn concrete_generic_type_mut(mut store: mettle_types.TypeStore, value: GenericType): DataType? {
    match value {
        GenericType.Optional(payload) => present(store.optional_data(payload)),
        GenericType.FixedArray(array) => present(store.array_data(array)),
        GenericType.ReadSlice(se) => present(store.backing_view(SliceBacking.Anonymous, se)),
        GenericType.StaticText => present(store.text_data(SliceBacking.Static)),
        GenericType.Bytes => present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)),
        _ => concrete_generic_type(store, value)
    }
}

fn substitute_pointer(read store: mettle_types.TypeStore, access: PointerAccess, argument: GenericArgument,
    read layouts: List<List<ProductState>>): DataType? {
    if let GenericArgument.Slice(Pointee.Scalar(element)) = argument, element.is(Scalar.U8) {
        return present(store.byte_slice_pointer(access))
    }
    if let GenericArgument.Text = argument {
        return present(store.byte_slice_pointer(access))
    }
    if let GenericArgument.Store(id) = argument, store.is_pointer(id) {
        if let present(found) = store.find_thin_pointer(mettle_types.ThinPointer(access, Pointee.Store(id))) {
            return present(DataType.Store(found))
        }
        return present(store.thin_pointer(mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.Usize))))
    }
    if let GenericArgument.DirectCallback(_) = argument {
        return present(store.thin_pointer(mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))))
    }
    let target = match argument {
        GenericArgument.Named(t) | GenericArgument.Slice(t) => t,
        GenericArgument.Store(id) => Pointee.Store(id),
        GenericArgument.Optional(_) => {
            let present(dt) = generic_value_argument(store, argument) else { return none }
            let present(payload) = store.optional_payload_of(dt) else { return none }
            Pointee.from_optional(payload)
        },
        _ => { return none }
    }
    if !thin_pointee(target, layouts) { return none }
    present(store.thin_pointer(mettle_types.ThinPointer(access, target)))
}

internal fn substitute(read store: mettle_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = mettle_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 { present(store.place(Pointee.Array(array), PointerAccess.Read)) }
            else if mode == 2u8 { present(store.place(Pointee.Array(array), PointerAccess.Mut)) }
            else { store.find_array_data(array) }
        },
        GenericType.DirectCallback(_, _) => present(DataType.from_scalar(Scalar.Unit)),
        GenericType.Parameter(index) => generic_value_argument(store, arguments[index]),
        GenericType.ReadParameter(index) => readonly_generic_type(store, arguments[index], layouts),
        GenericType.ReadSliceParameter(index, _) => {
            match arguments[index] {
                GenericArgument.Named(pt) => if let present(se) = SliceElement.from_pointee(pt) {
                    store.find_backing_view(SliceBacking.Anonymous, se)
                } else { none },
                GenericArgument.Store(id) => store.find_backing_view(SliceBacking.Anonymous, SliceElement.Store(id)),
                _ => none
            }
        },
        GenericType.MutParameter(index) => mutable_generic_type(store, arguments[index], layouts),
        GenericType.PointerParameter(access, index) => substitute_pointer(store, access, arguments[index], layouts),
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument(store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            store.find_outcome_data(OutcomeType(ok, error))
        },
        GenericType.OptionalParameter(index) => {
            let present(value) = generic_value_argument(store, arguments[index]) else { return none }
            let present(payload) = store.copy_payload(value) else { return none }
            store.find_optional_data(payload)
        },
        _ => concrete_generic_type(store, value)
    }
}

internal fn substitute_value(read store: mettle_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): ValueType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = mettle_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 { present(ValueType.from_data(store, store.place(Pointee.Array(array), PointerAccess.Read))) }
            else if mode == 2u8 { present(ValueType.from_data(store, store.place(Pointee.Array(array), PointerAccess.Mut))) }
            else { present(ValueType.Array(array)) }
        },
        GenericType.Optional(payload) => present(ValueType.Optional(payload)),
        GenericType.FixedArray(array) => present(ValueType.Array(array)),
        GenericType.ReadSlice(se) => present(ValueType.TrackedSlice(se, SliceBacking.Anonymous)),
        GenericType.StaticText => present(ValueType.Text(SliceBacking.Static)),
        GenericType.Bytes => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
        GenericType.ReadSliceParameter(index, _) => {
            match arguments[index] {
                GenericArgument.Named(pt) => if let present(se) = SliceElement.from_pointee(pt) {
                    present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                } else { none },
                GenericArgument.Store(id) => present(ValueType.TrackedSlice(SliceElement.Store(id), SliceBacking.Anonymous)),
                _ => none
            }
        },
        GenericType.Outcome(index, error) => {
            let ok = if let present(v) = generic_value_argument(store, arguments[index]) {
                let present(p) = store.effect_payload(v) else { return none }
                p
            } else if let GenericArgument.Optional(pt) = arguments[index] {
                match pt {
                    Pointee.Scalar(s) => EffectPayload.Optional(mettle_types.CopyPayload.Scalar(s)),
                    Pointee.Product(p) => EffectPayload.Optional(mettle_types.CopyPayload.Product(p)),
                    Pointee.Enumeration(e) => EffectPayload.Optional(mettle_types.CopyPayload.Enumeration(e)),
                    Pointee.Store(id) => EffectPayload.Optional(mettle_types.CopyPayload.Store(id)),
                    Pointee.Optional(cp) => EffectPayload.Optional(cp),
                    _ => { return none }
                }
            } else { return none }
            present(ValueType.Outcome(OutcomeType(ok, error)))
        },
        GenericType.OptionalParameter(index) => {
            let present(v) = generic_value_argument(store, arguments[index]) else { return none }
            let present(payload) = store.copy_payload(v) else { return none }
            present(ValueType.Optional(payload))
        },
        GenericType.Parameter(index) => {
            if let present(dt) = generic_value_argument(store, arguments[index]) {
                present(ValueType.from_data(store, dt))
            } else if let GenericArgument.Optional(pt) = arguments[index] {
                match pt {
                    Pointee.Scalar(s) => present(ValueType.Optional(mettle_types.CopyPayload.Scalar(s))),
                    Pointee.Product(p) => present(ValueType.Optional(mettle_types.CopyPayload.Product(p))),
                    Pointee.Enumeration(e) => present(ValueType.Optional(mettle_types.CopyPayload.Enumeration(e))),
                    Pointee.Store(id) => present(ValueType.Optional(mettle_types.CopyPayload.Store(id))),
                    Pointee.Optional(cp) => present(ValueType.Optional(cp)),
                    _ => none
                }
            } else { none }
        },
        _ => {
            if let present(dt) = substitute(store, value, arguments, layouts) {
                present(ValueType.from_data(store, dt))
            } else { none }
        }
    }
}

fn substitute_mut(mut store: mettle_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = mettle_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            present(if mode == 1u8 { store.place(Pointee.Array(array), PointerAccess.Read) }
                else if mode == 2u8 { store.place(Pointee.Array(array), PointerAccess.Mut) } else { store.array_data(array) })
        },
        GenericType.Parameter(index) => generic_value_argument_mut(mut store, arguments[index]),
        GenericType.ReadParameter(index) => readonly_generic_type_mut(mut store, arguments[index], layouts),
        GenericType.ReadSliceParameter(index, _) => {
            match arguments[index] {
                GenericArgument.Named(pt) => if let present(se) = SliceElement.from_pointee(pt) {
                    present(store.backing_view(SliceBacking.Anonymous, se))
                } else { none },
                GenericArgument.Store(id) => present(store.backing_view(SliceBacking.Anonymous, SliceElement.Store(id))),
                _ => none
            }
        },
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            present(store.outcome_data(OutcomeType(ok, error)))
        },
        GenericType.OptionalParameter(index) => {
            let present(value) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
            let present(payload) = store.copy_payload(value) else { return none }
            present(store.optional_data(payload))
        },
        GenericType.Optional(_) | GenericType.FixedArray(_) | GenericType.ReadSlice(_) | GenericType.StaticText | GenericType.Bytes =>
            concrete_generic_type_mut(mut store, value),
        _ => substitute(store, value, arguments, layouts)
    }
}

internal fn generic_tuple_component<region r>(read context: Context<region r>, owner: usize,
    read generic: GenericSignature, component: SyntaxNode): GenericType throws CheckError {
    let source = source_file(context.sources, owner)
    if let present(slot) = try generic_parameter(source.bytes.as_slice(), source.syntax, component, generic.names) {
        if generic.bounds[slot].unsized {
            throw CheckError(CheckPhase.Type, component.span, "tuple component requires a sized type")
        }
        if generic.bounds[slot].callback.is_present() { throw unsupported(component.span) }
        return GenericType.Parameter(slot)
    }
    if component.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, component, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(component.span) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, ok_node, generic.names) {
            let err = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_node, true, false)
            let present(err_payload) = context.types.store.effect_payload(err) else { throw unsupported(err_node.span) }
            return GenericType.Outcome(slot, err_payload)
        }
    }
    let resolved_comp = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false)
    if let present(scalar) = resolved_comp.scalar() { return GenericType.Scalar(scalar) }
    if let present(product) = context.types.store.product_of(resolved_comp) { return GenericType.Product(product) }
    if let present(id) = context.types.store.enumeration_of(resolved_comp) { return GenericType.Enumeration(id) }
    if context.types.store.is_ordering(resolved_comp) || context.types.store.read_atomic_of(resolved_comp).is_present() || context.types.store.byte_slice_pointer_of(resolved_comp).is_present() {
        throw unsupported(component.span)
    }
    let DataType.Store(id) = resolved_comp
    GenericType.Store(id)
}

fn specialize_tuple_result<region r>(read context: Context<region r>, mut body: Body, owner: usize,
    read generic: GenericSignature, id: NodeId, read arguments: [GenericArgument]): DataType throws CheckError {
    let parsed = read source_file(context.sources, owner).syntax
    let tuple = node(parsed, id)
    let count = tuple.children.end - tuple.children.begin
    var components = with_capacity<TupleComponent>(count as usize)
    for index in 0u32..count {
        let component = node(parsed, child(parsed, tuple, index))
        let resolved_vt = if component.kind.is(NodeKind.TypeOutcome) &&
            !(try contains_generic_parameter(source_file(context.sources, owner).bytes.as_slice(), parsed, component, generic.names)) {
            let dt = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false)
            present(ValueType.from_data(context.types.store, dt))
        } else {
            let required = try generic_tuple_component(context, owner, generic, component)
            substitute_value(context.types.store, required, arguments, context.layouts)
        }
        let ty = match resolved_vt {
            present(ValueType.Concrete(scalar)) => TupleComponent.Pointee(Pointee.Scalar(scalar)),
            present(ValueType.Product(product)) => {
                if !context.layouts[product.module_index][product.index].value_eligible &&
                    !owned_product_value(context.declarations, context.layouts, product) {
                    throw unsupported(component.span)
                }
                TupleComponent.Pointee(Pointee.Product(product))
            },
            present(ValueType.Enumeration(id)) => {
                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(component.span) }
                TupleComponent.Pointee(Pointee.Enumeration(id))
            },
            present(ValueType.Outcome(outcome)) => TupleComponent.Outcome(outcome),
            present(ValueType.Optional(payload)) => TupleComponent.Optional(payload),
            present(ValueType.Store(id)) => {
                let dt = DataType.Store(id)
                if context.types.store.is_ordering(dt) || context.types.store.read_atomic_of(dt).is_present() || context.types.store.byte_slice_pointer_of(dt).is_present() {
                    throw unsupported(component.span)
                }
                TupleComponent.Pointee(Pointee.Store(id))
            },
            _ => { throw unsupported(component.span) }
        }
        components.push(ty)
    }
    let key = tuple_key(components.as_slice())
    if let present(product) = context.tuples.get(key) { return context.types.store.product_data(*product) }
    body.product_demand = present(ProductDemand.Tuple(owner, id, take components))
    throw unsupported(tuple.span)
}

fn generic_value_argument(read store: mettle_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.Named(Pointee.Scalar(scalar)) => present(DataType.from_scalar(scalar)),
        GenericArgument.Named(Pointee.Product(id)) => present(store.product_data(id)),
        GenericArgument.Named(Pointee.Enumeration(id)) => present(store.enumeration_data(id)),
        GenericArgument.Optional(ty) => match ty {
            Pointee.Scalar(scalar) => store.find_optional_data(mettle_types.CopyPayload.Scalar(scalar)),
            Pointee.Product(id) => store.find_optional_data(mettle_types.CopyPayload.Product(id)),
            Pointee.Enumeration(id) => store.find_optional_data(mettle_types.CopyPayload.Enumeration(id)),
            Pointee.Store(id) => store.find_optional_data(mettle_types.CopyPayload.Store(id)),
            Pointee.Optional(payload) => store.find_optional_data(payload),
            _ => none
        },
        GenericArgument.Erased(shape) => present(store.erased_data(shape)),
        GenericArgument.Text => store.find_text_data(SliceBacking.Anonymous),
        GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous),
        GenericArgument.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
            store.find_backing_view(SliceBacking.Anonymous, se)
        } else { none },
        GenericArgument.DirectCallback(_) => present(DataType.from_scalar(Scalar.Unit)),
        GenericArgument.Store(id) => present(DataType.Store(id)),
        _ => none
    }
}

fn generic_value_argument_mut(mut store: mettle_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.Text => present(store.text_data(SliceBacking.Anonymous)),
        GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)),
        GenericArgument.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
            present(store.backing_view(SliceBacking.Anonymous, se))
        } else { none },
        GenericArgument.Optional(ty) => match ty {
            Pointee.Scalar(scalar) => present(store.optional_data(mettle_types.CopyPayload.Scalar(scalar))),
            Pointee.Product(id) => present(store.optional_data(mettle_types.CopyPayload.Product(id))),
            Pointee.Enumeration(id) => present(store.optional_data(mettle_types.CopyPayload.Enumeration(id))),
            Pointee.Store(id) => present(store.optional_data(mettle_types.CopyPayload.Store(id))),
            Pointee.Optional(payload) => present(store.optional_data(payload)),
            _ => none
        },
        _ => generic_value_argument(store, argument)
    }
}

fn outcome_success_identity(payload: EffectPayload, span: Span): GenericArgument throws CheckError {
    match payload {
        EffectPayload.Value(inner) => match inner {
            mettle_types.CopyPayload.Scalar(scalar) => GenericArgument.Named(Pointee.Scalar(scalar)),
            mettle_types.CopyPayload.Product(id) => GenericArgument.Named(Pointee.Product(id)),
            mettle_types.CopyPayload.Enumeration(id) => GenericArgument.Named(Pointee.Enumeration(id)),
            mettle_types.CopyPayload.Text => GenericArgument.Text,
            mettle_types.CopyPayload.Store(id) => GenericArgument.Store(id),
            _ => throw unsupported(span)
        },
        EffectPayload.Optional(inner) => match inner {
            mettle_types.CopyPayload.Scalar(scalar) => GenericArgument.Optional(Pointee.Scalar(scalar)),
            mettle_types.CopyPayload.Product(id) => GenericArgument.Optional(Pointee.Product(id)),
            mettle_types.CopyPayload.Enumeration(id) => GenericArgument.Optional(Pointee.Enumeration(id)),
            mettle_types.CopyPayload.Store(id) => GenericArgument.Optional(Pointee.Store(id)),
            mettle_types.CopyPayload.Text => GenericArgument.Optional(Pointee.Optional(mettle_types.CopyPayload.Text)),
            _ => throw unsupported(span)
        },
        EffectPayload.BorrowedBytes => GenericArgument.Slice(Pointee.Scalar(Scalar.U8)),
        EffectPayload.ByteSlicePointer(_) => throw unsupported(span)
    }
}

fn readonly_generic_type(read store: mettle_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    match argument {
        GenericArgument.Erased(shape) => present(store.erased_data(shape)),
        GenericArgument.Text => store.find_text_data(SliceBacking.Anonymous),
        GenericArgument.Slice(pointee) => {
            let present(element) = SliceElement.from_pointee(pointee) else { return none }
            store.find_backing_view(SliceBacking.Anonymous, element)
        },
        GenericArgument.Named(Pointee.Scalar(scalar)) => store.as_read_place(DataType.from_scalar(scalar)),
        GenericArgument.Named(Pointee.Product(id)) => {
            let state = read layouts[id.module_index][id.index]
            if !state.read_eligible && !state.value_eligible && !has_byte_tail(state) && state.layout.is_none() { return none }
            present(read_product_type(store, id, state))
        },
        GenericArgument.Named(Pointee.Enumeration(id)) => present(store.place(Pointee.Enumeration(id), PointerAccess.Read)),
        GenericArgument.Optional(pointee) => match pointee {
            Pointee.Scalar(s) => store.find_optional_data(mettle_types.CopyPayload.Scalar(s)),
            Pointee.Product(p) => store.find_optional_data(mettle_types.CopyPayload.Product(p)),
            Pointee.Enumeration(e) => store.find_optional_data(mettle_types.CopyPayload.Enumeration(e)),
            Pointee.Store(id) => store.find_optional_data(mettle_types.CopyPayload.Store(id)),
            _ => none
        },
        GenericArgument.Store(id) => present(DataType.Store(id)),
        _ => none
    }
}

fn readonly_generic_type_mut(mut store: mettle_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    match argument {
        GenericArgument.Text => present(store.text_data(SliceBacking.Anonymous)),
        GenericArgument.Slice(pointee) => {
            let present(element) = SliceElement.from_pointee(pointee) else { return none }
            present(store.backing_view(SliceBacking.Anonymous, element))
        },
        GenericArgument.Optional(pointee) => match pointee {
            Pointee.Scalar(s) => present(store.optional_data(mettle_types.CopyPayload.Scalar(s))),
            Pointee.Product(p) => present(store.optional_data(mettle_types.CopyPayload.Product(p))),
            Pointee.Enumeration(e) => present(store.optional_data(mettle_types.CopyPayload.Enumeration(e))),
            Pointee.Store(id) => present(store.optional_data(mettle_types.CopyPayload.Store(id))),
            _ => none
        },
        _ => readonly_generic_type(store, argument, layouts)
    }
}

fn mutable_generic_type(read store: mettle_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    if let GenericArgument.Store(id) = argument { return present(DataType.Store(id)) }
    let GenericArgument.Named(Pointee.Product(id)) = argument else { return none }
    let state = read layouts[id.module_index][id.index]
    if (!state.value_eligible && state.layout.is_none()) || has_byte_tail(state) { return none }
    present(store.place(Pointee.Product(id), PointerAccess.Mut))
}

fn readonly_generic_identity(mut body: Body, value: ValueType): GenericArgument? {
    if let ValueType.Erased(shape) = value { return present(GenericArgument.Erased(shape)) }
    if value.is_text() { return present(GenericArgument.Text) }
    if let present((element, backing)) = value.slice() {
        if let SliceBacking.Temporary(_) = backing { return none }
        return match element {
            SliceElement.Byte => present(GenericArgument.Slice(Pointee.Scalar(Scalar.U8))),
            SliceElement.Scalar(s) => present(GenericArgument.Slice(Pointee.Scalar(s))),
            SliceElement.Product(id) => present(GenericArgument.Slice(Pointee.Product(id))),
            SliceElement.Enumeration(id) => present(GenericArgument.Slice(Pointee.Enumeration(id))),
            SliceElement.Store(id) => present(GenericArgument.Slice(Pointee.Store(id))),
            SliceElement.Optional(_) | SliceElement.Text => none
        }
    }
    match value {
        ValueType.Product(id) | ValueType.ReadProduct(id) | ValueType.ReadByteProduct(id) =>
            present(GenericArgument.Named(Pointee.Product(id))),
        ValueType.Enumeration(id) => present(GenericArgument.Named(Pointee.Enumeration(id))),
        ValueType.Optional(cp) => match cp {
            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
            mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) => present(GenericArgument.Optional(Pointee.Product(p))),
            mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) => present(GenericArgument.Optional(Pointee.Enumeration(e))),
            mettle_types.CopyPayload.Store(id) => present(GenericArgument.Optional(Pointee.Store(id))),
            mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Callable(_) | mettle_types.CopyPayload.Erased(_) => none
        },
        ValueType.ByteSlicePointer(_) => present(GenericArgument.Slice(Pointee.Scalar(Scalar.U8))),
        ValueType.Store(id) => present(GenericArgument.Store(id)),
        ValueType.Concrete(_) | ValueType.Integer(_) =>
            present(GenericArgument.Named(Pointee.Scalar(body.integers.known(value).or(Scalar.I32)))),
        _ => none
    }
}

internal fn require_generic_bounds(read bounds: GenericBounds, unsized: bool, is_static: bool, span: Span): Unit throws CheckError {
    if unsized && !bounds.unsized {
        throw CheckError(CheckPhase.Type, span, "generic type argument must be sized")
    }
    if bounds.static_bound.is_present() && !is_static {
        throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy Static")
    }
}

internal fn generic_call_argument<region r>(read context: Context<region r>, annotation: SyntaxNode): GenericArgument throws CheckError {
    let owner = context.owner.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !context.type_arguments.is_empty() {
        let scope = read context.declarations[owner]
        let origin = scope.parameter_owners[context.owner.index]
        if origin < scope.function_headers.len(),
            let present(signature) = scope.function_headers[origin].generics.as_view(),
            let present(index) = try generic_parameter(bytes, parsed, annotation, signature.names) {
            return context.type_arguments[index]
        }
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
        let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index) {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if let present(ident) = subs.get(sp) {
            return match *ident {
                TypeIdentity.Named(pt) => GenericArgument.Named(pt),
                TypeIdentity.Optional(pt) => GenericArgument.Optional(pt),
                TypeIdentity.Slice(pt) => GenericArgument.Slice(pt),
                TypeIdentity.ErasedView(shape) => GenericArgument.Erased(shape),
                TypeIdentity.Store(id) => GenericArgument.Store(id),
                TypeIdentity.Text => GenericArgument.Text,
                _ => GenericArgument.Named(Pointee.Scalar(Scalar.U8))
            }
        }
    }
    if annotation.kind.is(NodeKind.TypeApply),
        context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
        let has_subs = context.declarations[owner].member_substitutions.contains_key(context.owner.index)
        let has_targs = !context.type_arguments.is_empty()
        if has_subs || has_targs {
            let head = node(parsed, child(parsed, annotation, 0u32))
            if let success(present(NominalType.Product(target))) = capture annotation_nominal(context.sources, context.declarations,
                context.mounts, context.libraries, owner, head) {
                let args_node = node(parsed, child(parsed, annotation, 1u32))
                var wanted = List<TypeIdentity>()
                var all_ok = true
                for ai in args_node.children.begin..args_node.children.end {
                    let targ = node(parsed, parsed.children[ai as usize])
                    let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
                        node(parsed, child(parsed, targ, 0u32))
                    } else { targ }
                    var resolved_ti: TypeIdentity? = none
                    if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32,
                        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, inner, 0u32))) {
                        if let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                            let present(ti) = subs.get(sp) {
                            resolved_ti = present(*ti)
                        } else if has_targs {
                            let hdr_idx = context.declarations[owner].parameter_owners[context.owner.index]
                            if let present(gsig) = context.declarations[owner].function_headers[hdr_idx].generics.as_view() {
                                for ni in 0usize..gsig.names.len() {
                                    if gsig.names[ni].as_slice() == sp.as_slice() && ni < context.type_arguments.len() {
                                        resolved_ti = present(match context.type_arguments[ni] {
                                            GenericArgument.Named(pt) => TypeIdentity.Named(pt),
                                            GenericArgument.Optional(pt) => TypeIdentity.Optional(pt),
                                            GenericArgument.Slice(pt) => TypeIdentity.Slice(pt),
                                            GenericArgument.Erased(shape) => TypeIdentity.ErasedView(shape),
                                            GenericArgument.Store(id) => TypeIdentity.Store(id),
                                            GenericArgument.Text => TypeIdentity.Text,
                                            _ => TypeIdentity.Named(Pointee.Scalar(Scalar.U8))
                                        })
                                        break
                                    }
                                }
                            }
                        }
                    }
                    if let present(ti) = resolved_ti { wanted.push(ti) }
                    else if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, inner) {
                        wanted.push(TypeIdentity.Named(pt))
                    } else { all_ok = false; break }
                }
                if all_ok {
                    let candidates = read context.declarations[target.module_index].products
                    for ci in 0usize..candidates.len() {
                        if let present(app) = candidates[ci].application.as_view(),
                            app.origin.is(target) && app.arguments.len() >= wanted.len() {
                            var eq = true
                            for pi in 0usize..wanted.len() {
                                if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                            }
                            if eq { return GenericArgument.Named(Pointee.Product(ProductId(target.module_index, ci))) }
                        }
                    }
                }
            }
            return GenericArgument.Named(Pointee.Scalar(Scalar.U8))
        }
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        let acc = try thin_pointer_access(bytes, parsed, annotation)
        let inner = node(parsed, child(parsed, annotation, 0u32))
        if inner.kind.is(NodeKind.TypePointer) {
            return GenericArgument.Store(context.types.store.thin_pointer_id(mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.Usize))))
        }
        if inner.kind.is(NodeKind.TypeSlice) || inner.kind.is(NodeKind.TypeErased) {
            return GenericArgument.Store(context.types.store.thin_pointer_id(mettle_types.ThinPointer(acc, Pointee.Scalar(Scalar.U8))))
        }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, inner)
        return GenericArgument.Store(context.types.store.thin_pointer_id(mettle_types.ThinPointer(acc, pt)))
    }
    if annotation.kind.is(NodeKind.TypeSlice) && annotation.children.end - annotation.children.begin == 1u32 {
        let element = node(parsed, child(parsed, annotation, 0u32))
        let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, element)
        if let Pointee.Product(id) = pointee, has_byte_tail(context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, element.span, "slice element must be sized")
        }
        return GenericArgument.Slice(pointee)
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        match try generic_call_argument(context, inner) {
            GenericArgument.Named(pointee) => {
                if let Pointee.Product(id) = pointee, has_byte_tail(context.layouts[id.module_index][id.index]) {
                    throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
                }
                return GenericArgument.Optional(pointee)
            },
            GenericArgument.Store(id) => {
                if mettle_types.store.layout.object_layout(context.types.store, id).is_none() {
                    throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
                }
                return GenericArgument.Optional(Pointee.Store(id))
            },
            GenericArgument.Erased(_) | GenericArgument.Slice(_) | GenericArgument.Text => {
                throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
            },
            _ => { throw unsupported(inner.span) }
        }
    }
    if annotation.kind.is(NodeKind.TypeGroup) {
        return try generic_call_argument(context, node(parsed, child(parsed, annotation, 0u32)))
    }
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) {
        return GenericArgument.Store(context.types.store.thin_pointer_id(mettle_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8))))
    }
    if annotation.kind.is(NodeKind.TypeName) {
        if annotation.children.end - annotation.children.begin == 1u32,
            let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            return GenericArgument.Named(Pointee.Scalar(scalar))
        }
        if let present(NominalType.Text) = try annotation_nominal(context.sources, context.declarations, context.mounts,
            context.libraries, owner, annotation) { return GenericArgument.Text }
    }
    if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
        context.libraries, owner, none, annotation) {
        return GenericArgument.Named(pt)
    }
    if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
        return GenericArgument.Store(*tid)
    }
    GenericArgument.Named(try product_pointee(context.sources, context.declarations, context.mounts,
        context.libraries, owner, none, annotation))
}

internal fn type_query_annotation(read parsed: Parsed, callee: SyntaxNode, arguments: SyntaxNode): SyntaxNode throws CheckError {
    let types = node(parsed, child(parsed, callee, 1u32))
    if types.children.end - types.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    }
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    try generic_type_argument(parsed, child(parsed, types, 0u32))
}

internal fn named_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let present(identity) = (try generic_call_argument(context, annotation)).identity() else { throw unsupported(annotation.span) }
    identity
}

internal fn checked_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let identity = try named_type_identity(context, annotation)
    let eligible = match identity {
        TypeIdentity.Named(Pointee.Product(id)) | TypeIdentity.Slice(Pointee.Product(id)) => {
            let layout = read context.layouts[id.module_index][id.index]
            layout.value_eligible || layout.region_field.is_present() || has_byte_tail(layout)
        },
        TypeIdentity.Named(Pointee.Enumeration(id)) | TypeIdentity.Slice(Pointee.Enumeration(id)) => {
            let nominal = read context.declarations[id.module_index].enumerations[id.index]
            nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
        },
        _ => true
    }
    if !eligible { throw unsupported(annotation.span) }
    identity
}

internal fn static_argument<region r>(read context: Context<region r>, value: GenericArgument): bool {
    var pending = List<Pointee>()
    match take value {
        GenericArgument.Named(value) => pending.push(take value),
        GenericArgument.Optional(value) => pending.push(take value),
        GenericArgument.Slice(value) => pending.push(take value),
        GenericArgument.Erased(_) => { return false },
        GenericArgument.Store(id) => { return !context.types.store.contains_views(id, true) },
        GenericArgument.Text | GenericArgument.DirectCallback(_) | GenericArgument.Constant(_, _) => { return true }
    }
    var seen = Set<(usize, usize, usize)>()
    while let present(value) = pending.pop() {
        if !seen.insert(value.identity_key()) { continue }
        match value {
            Pointee.Optional(mettle_types.CopyPayload.Product(id)) => pending.push(Pointee.Product(id)),
            Pointee.Optional(mettle_types.CopyPayload.Enumeration(id)) => pending.push(Pointee.Enumeration(id)),
            Pointee.Optional(mettle_types.CopyPayload.ReadProduct(_)) => { return false },
            Pointee.Optional(mettle_types.CopyPayload.Store(id)) => {
                if context.types.store.contains_views(id, true) { return false }
            },
            Pointee.Scalar(_) => {},
            Pointee.Product(id) => {
                let header = read context.declarations[id.module_index].products[id.index]
                if !header.regions.is_empty() { return false }
                for field in context.layouts[id.module_index][id.index].fields.as_slice() {
                    match field.field_type {
                        FieldType.Product(id) | FieldType.Optional(mettle_types.CopyPayload.Product(id)) =>
                            pending.push(Pointee.Product(id)),
                        FieldType.Enumeration(id) | FieldType.Optional(mettle_types.CopyPayload.Enumeration(id)) =>
                            pending.push(Pointee.Enumeration(id)),
                        FieldType.Slice(_, SliceBacking.Parameter(_)) | FieldType.Text(SliceBacking.Parameter(_)) | FieldType.RegionProduct(_, _, PointerAccess.Read) | FieldType.MutableRegionBytes => { return false },
                        _ => {}
                    }
                }
            },
            Pointee.Enumeration(id) => {
                for variant in context.declarations[id.module_index].enumerations[id.index].variants.as_slice() {
                    for ty in variant.types.as_slice() {
                        if let present(id) = context.types.store.product_of(ty) {
                            pending.push(Pointee.Product(id))
                        } else if let present(id) = context.types.store.enumeration_of(ty) {
                            pending.push(Pointee.Enumeration(id))
                        } else if let present(payload) = context.types.store.optional_payload_of(ty) {
                            match payload {
                                mettle_types.CopyPayload.Product(id) =>
                                    pending.push(Pointee.Product(id)),
                                mettle_types.CopyPayload.Enumeration(id) =>
                                    pending.push(Pointee.Enumeration(id)),
                                _ => {}
                            }
                        }
                    }
                }
            },
            _ => {}
        }
    }
    true
}

fn consuming_place(read parsed: Parsed, read body: Body, argument: NodeId): bool {
    var id = argument
    loop {
        let item = node(parsed, id)
        if let present(fact) = body.expressions[id.index as usize - body.first] {
            match fact.binding {
                present(Binding.Local(_)) | present(Binding.Parameter(_)) => { return true },
                present(Binding.Constant(_)) => { return false },
                _ => {}
            }
        }
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index)) {
            return false
        }
        id = child(parsed, item, 0u32)
    }
}

internal fn specialize_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, types: SyntaxNode, arguments: SyntaxNode, reachable: bool, mark: usize, capturing: bool,
    projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let declaration = if let present(method) = try static_method_path(context, body, path) { method } else {
        var module_index = context.owner.module_index
        var identifier = path
        if path.kind.is(NodeKind.Field) {
            module_index = try module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span)
            identifier = node(parsed, child(parsed, path, 1u32))
        } else if !path.kind.is(NodeKind.Name) { throw unsupported(path.span) }
        let spelling = try name(bytes, parsed, identifier)
        if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
            throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
        }
        try function_target(context, module_index, spelling, path.span)
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(generic) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
    }
    if generic.implicit_read { throw unsupported(types.span) }
    try specialize_typed_call(context, mut body, id, declaration, generic, present(types), arguments, reachable, mark, capturing, projecting, expected_value)
}

fn direct_callback_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    decl_module: usize, bound: CallbackBound): FunctionId throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = ungroup(parsed, id)
    let item = node(parsed, operand)
    let owner = context.owner.module_index
    let taking = bound.taking
    let bound_inputs = node(source_file(context.sources, decl_module).syntax, bound.inputs)
    let expected_arity = (bound_inputs.children.end - bound_inputs.children.begin) as usize
    if item.kind.is(NodeKind.Closure) {
        let scope = read context.declarations[owner]
        if let present(target) = scope.closure_bodies.get((context.owner.index, operand.index)) { return *target }
        let arity = item.children.end - item.children.begin
        if arity < 3u32 || arity > 5u32 { throw unsupported(item.span) }
        let has_mode = node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier)
        let offset = has_mode as u32
        if has_mode {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            let mode_sp = read bytes[mode.begin as usize..mode.end as usize]
            if mode_sp == b"take" && !taking {
                throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
            }
            if mode_sp != b"take" && mode_sp != b"mut" && mode_sp != b"read" && mode_sp != b"unsafe" {
                throw unsupported(mode)
            }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) {
            throw unsupported(item.span)
        }
        if (parameters.children.end - parameters.children.begin) as usize != expected_arity {
            throw CheckError(CheckPhase.Type, parameters.span, "callable parameter count does not match its bound")
        }
        let root_pos = arity - 1u32
        let root = child(parsed, item, root_pos).index
        if !node(parsed, NodeId(root)).kind.is(NodeKind.Block) { throw unsupported(item.span) }
        var closure_locals = Set<List<u8>>()
        for ppos in parameters.children.begin..parameters.children.end {
            let pnode = node(parsed, parsed.children[ppos as usize])
            if pnode.children.end > pnode.children.begin {
                match take capture name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32))) {
                    success(pname) => { let _ = closure_locals.insert(take pname) },
                    failure(_) => {}
                }
            }
        }
        var pending = List<NodeId>()
        pending.push(NodeId(root))
        while let present(current) = pending.pop() {
            let part = node(parsed, current)
            if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
                let pat = node(parsed, child(parsed, part, 0u32))
                if pat.kind.is(NodeKind.Name) {
                    match take capture name(bytes, parsed, pat) {
                        success(lname) => { let _ = closure_locals.insert(take lname) },
                        failure(_) => {}
                    }
                }
                pending.push(child(parsed, part, 1u32))
                continue
            }
            if part.kind.is(NodeKind.Field) && part.children.end - part.children.begin >= 1u32 {
                pending.push(child(parsed, part, 0u32))
                continue
            }
            if part.kind.is(NodeKind.Name),
                let success(spelling) = take capture name(bytes, parsed, part),
                !closure_locals.contains(spelling),
                let present(captured) = context.resolve(body, spelling) {
                if taking && context.owns_value(captured.scalar) {
                    let _ = try take_owned_place(context, mut body, current, current, true, true)
                }
            }
            for position in part.children.begin..part.children.end {
                let nested = parsed.children[position as usize]
                pending.push(nested)
            }
        }
        let annotation_id = child(parsed, item, offset + 1u32)
        let annotation = node(parsed, annotation_id)
        if annotation.kind.is(NodeKind.TypeApply) &&
            context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
            body.product_demand = present(ProductDemand.GenericApplyProduct(owner, annotation_id, annotation.span))
            throw unsupported(annotation.span)
        }
        let result = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
            context.libraries, owner, annotation, true, true, false, true)
        if let present(_) = context.types.store.pointer_of(result) {} else if result.scalar().is_present() {} else if context.types.store.product_of(result).is_present() || context.types.store.enumeration_of(result).is_present() {} else if context.types.store.optional_payload_of(result).is_present() {} else if let present(SliceBacking.Static | SliceBacking.Anonymous) = context.types.store.text_backing_of(result) {} else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(result) {} else { throw unsupported(annotation.span) }
        body.closure_demand = present(ClosureDemand(operand, NodeId(root), result, none))
        throw unsupported(item.span)
    }
    if !item.kind.is(NodeKind.Name) { throw unsupported(item.span) }
    let spelling = try name(bytes, parsed, item)
    if context.resolve(body, spelling).is_present() { throw unsupported(item.span) }
    let scope = macro_reference_scope(context.source, item.span.begin).or(owner)
    let declaration = try function_target(context, scope, spelling, item.span)
    let functions = read context.declarations[declaration.module_index]
    let present(index) = functions.definition_ids[declaration.index] else { throw unsupported(item.span) }
    let target = read functions.functions[index]
    if target.parameters.len() != expected_arity {
        throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
    }
    try require_call_safety(target.unsafe_call, body.unsafe_context, item.span)
    if target.c_symbol.is_present() || target.track_caller {
        throw unsupported(item.span)
    }
    FunctionId(declaration.module_index, index)
}

internal fn specialize_typed_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read generic: GenericSignature, types: SyntaxNode?, arguments: SyntaxNode,
    reachable: bool, mark: usize, capturing: bool, projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    try require_call_safety(header.unsafe_call, body.unsafe_context, node(parsed, id).span)
    let owner_slot = if let GenericType.DependentProduct(_, slot) = generic.result, types.is_none() {
        present(slot)
    } else { none }
    var type_arg_nodes = List<NodeId>()
    var region_arg_nodes = List<NodeId>()
    if let present(list) = types {
        for pos in list.children.begin..list.children.end {
            let child_id = parsed.children[pos as usize]
            if node(parsed, child_id).kind.is(NodeKind.TypeRegionArgument) {
                region_arg_nodes.push(child_id)
            } else {
                type_arg_nodes.push(child_id)
            }
        }
        if region_arg_nodes.len() > generic.regions.len() {
            throw CheckError(CheckPhase.Region, list.span, "excess explicit region arguments")
        }
        if type_arg_nodes.len() > generic.names.len() {
            throw CheckError(CheckPhase.Type, list.span, "excess explicit generic arguments")
        }
    }
    var inferred = with_capacity<GenericArgument?>(generic.names.len())
    for index in 0usize..generic.names.len() {
        if index < type_arg_nodes.len() {
            let raw = node(parsed, type_arg_nodes[index])
            if raw.kind.is(NodeKind.TypeArgument), raw.children.end - raw.children.begin == 1u32 {
                let annotation = node(parsed, child(parsed, raw, 0u32))
                if read context.source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"_" {
                    inferred.push(none)
                    continue
                }
            }
            if let present(parameter) = generic.const_parameters.get(index) {
                let value_id = try super.generic_bodies.constant_argument(parsed, type_arg_nodes[index])
                let bits = try super.super.declaration.constants.scalar_expression(context, value_id, parameter.scalar)
                inferred.push(present(GenericArgument.Constant(parameter.scalar, bits)))
                continue
            }
            let annotation = try generic_type_argument(parsed, type_arg_nodes[index])
            if generic.bounds[index].callback.is_present() { throw unsupported(annotation.span) }
            let actual = try generic_call_argument(context, annotation)
            try require_concrete_bounds(context, generic.bounds[index], actual, annotation.span)
            inferred.push(present(actual))
        } else { inferred.push(none) }
    }
    if let present(expected) = expected_value {
        try super.super.checking.calls.infer_from_expected_result(context, mut body, declaration, generic, expected, mut inferred)
    }
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    if supplied > generic.parameters.len() ||
        (supplied < generic.parameters.len() && supplied < required_parameter_count(decl_parsed, header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var region_backings = Map<usize, SliceBacking>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let parameter = generic.parameters[index]
        let span = node(parsed, argument).span
        let static_slot = match parameter {
            GenericType.Parameter(slot) | GenericType.DirectCallback(slot, _) => present(slot),
            _ => none
        }
        if let present(slot) = static_slot, generic.bounds[slot].static_bound.is_present() {
            let source = node(parsed, ungroup(parsed, argument))
            if source.kind.is(NodeKind.Name),
                let present(found) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, source)),
                let present(ValueType.Closure(closure)) = found.scalar,
                let present(info) = body.expressions[closure.index as usize - body.first],
                let present(Binding.Closure(_, true, _)) = info.binding {
                throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
            }
        }
        if let GenericType.ConstArray(element, slot, mode) = parameter {
            let expected = if let present(GenericArgument.Constant(_, count)) = inferred[slot], count <= usize.MAX as u128 {
                present(ValueType.Array(mettle_types.ScalarArray(element, count as usize)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected,
                false, false, true)
            if let present(value) = actual {
                let count = match value {
                    ValueType.Array(array) => {
                        if !array.element.is(element) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        array.count
                    },
                    ValueType.ByteArray(count) => {
                        if !element.is(Scalar.U8) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        count
                    },
                    _ => { throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type") }
                }
                let scalar = generic.const_parameters.get(slot).or_panic().scalar
                let maximum = if scalar.is_signed() { scalar.integer_mask() >> 1u32 } else { scalar.integer_mask() }
                if count as u128 > maximum {
                    throw CheckError(CheckPhase.Type, span, "inferred array length is outside the const parameter type range")
                }
                let identity = GenericArgument.Constant(scalar, count as u128)
                if let present(previous) = inferred[slot], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
                inferred[slot] = present(identity)
                let array = mettle_types.ScalarArray(element, count)
                if mode == 1u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Read)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else if mode == 2u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Mut)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Array(array))) && completes
                }
            } else { completes = false }
            continue
        }
        if let GenericType.RefCellParameter(owner, slot) = parameter {
            let (source, cell) = try optional_cell_argument(context, body, argument)
            let present(payload) = ref_cell_payload(context.declarations, context.layouts, cell) else {
                throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type")
            }
            if cell.module_index != owner { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
            let identity = GenericArgument.Named(payload)
            if let present(previous) = inferred[slot] {
                if previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
            } else {
                try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                inferred[slot] = present(identity)
            }
            body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, cell)), none))
            continue
        }
        if let GenericType.DirectCallback(slot, bound) = parameter {
            let target = try direct_callback_argument(context, mut body, argument, declaration.module_index, bound)
            let result = context.declarations[target.module_index].functions[target.index].result
            let identity = if let present(scalar) = result.scalar() { GenericArgument.Named(Pointee.Scalar(scalar)) } else if let present(product) = context.types.store.product_of(result) { GenericArgument.Named(Pointee.Product(product)) } else if let present(enum_id) = context.types.store.enumeration_of(result) { GenericArgument.Named(Pointee.Enumeration(enum_id)) } else if context.types.store.is_ordering(result) || context.types.store.read_atomic_of(result).is_present() || context.types.store.byte_slice_pointer_of(result).is_present() { throw unsupported(span) } else if let present(shape) = context.types.store.erased_of(result) { GenericArgument.Erased(shape) } else if let present(cp) = context.types.store.optional_payload_of(result) {
                match cp {
                    mettle_types.CopyPayload.Scalar(s) => GenericArgument.Optional(Pointee.Scalar(s)),
                    mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) => GenericArgument.Optional(Pointee.Product(p)),
                    mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) => GenericArgument.Optional(Pointee.Enumeration(e)),
                    _ => GenericArgument.Named(Pointee.Scalar(Scalar.Unit))
                }
            } else if context.types.store.is_text_data(result) {
                GenericArgument.Text
            } else if let present((SliceElement.Byte, SliceBacking.Anonymous | SliceBacking.Static)) = context.types.store.tracked_slice_of(result) {
                GenericArgument.Slice(Pointee.Scalar(Scalar.U8))
            } else if context.types.store.tracked_slice_of(result).is_present() ||
                context.types.store.mutable_bytes_of(result).is_present() ||
                context.types.store.region_product_of(result).is_present() ||
                context.types.store.exclusive_byte_descriptor_of(result).is_present() {
                throw unsupported(span)
            } else {
                let DataType.Store(id) = result
                GenericArgument.Store(id)
            }
            if let CallbackOutput.Parameter(output) = bound.output {
                if let present(previous) = inferred[output], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the generic type argument")
                }
                try require_concrete_bounds(context, generic.bounds[output], identity, span)
                inferred[output] = present(identity)
            } else if let CallbackOutput.Scalar(scalar) = bound.output, !result.is_scalar(scalar) {
                throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
            } else if let CallbackOutput.Deferred(output_id) = bound.output {
                let decl_src = source_file(context.sources, declaration.module_index)
                let decl_mounts = read context.package_mounts[context.sources[declaration.module_index].package_index]
                let expected_cb = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    decl_mounts, context.libraries, declaration.module_index, node(decl_src.syntax, output_id), true, true, false, true)
                if !result.is(expected_cb) {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
                }
            }
            let callback = GenericArgument.DirectCallback(target)
            if let present(previous) = inferred[slot], previous.key() != callback.key() {
                throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
            }
            inferred[slot] = present(callback)
            body.record(argument, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.DirectCallbackArgument), none))
            continue
        }
        if let GenericType.ReadSliceParameter(slot, region_slot) = parameter {
            let expected_dt = if let present(actual_arg) = inferred[slot] {
                let elem_opt = match actual_arg {
                    GenericArgument.Named(pt) => SliceElement.from_pointee(pt),
                    _ => none
                }
                if let present(se) = elem_opt {
                    context.types.store.find_backing_view(SliceBacking.Anonymous, se)
                } else { none }
            } else { none }
            if let present(view) = expected_dt {
                completes = (try call_argument(context, mut body, argument, reachable && completes, view, true)) && completes
                if let present(fact) = body.expressions[argument.index as usize - body.first],
                    let present(val) = fact.scalar, let present((_, b)) = val.slice() {
                    let _ = region_backings.insert(region_slot, b)
                }
            } else {
                let actual = try expression(context, mut body, argument, reachable && completes, true, false, none, false, false, true)
                if let present(value) = actual {
                    let (identity, backing) = if let present((se, b)) = value.slice() {
                        let pt = match se {
                            SliceElement.Byte => Pointee.Scalar(Scalar.U8),
                            SliceElement.Scalar(s) => Pointee.Scalar(s),
                            SliceElement.Product(p) => Pointee.Product(p),
                            SliceElement.Enumeration(e) => Pointee.Enumeration(e),
                            _ => { throw unsupported(span) }
                        }
                        (GenericArgument.Named(pt), b)
                    } else if let ValueType.MutableBytes(b) = value {
                        (GenericArgument.Named(Pointee.Scalar(Scalar.U8)), b)
                    } else if let ValueType.Array(arr) = value {
                        (GenericArgument.Named(Pointee.Scalar(arr.element)), SliceBacking.Anonymous)
                    } else {
                        throw CheckError(CheckPhase.Type, span, "argument does not match the slice parameter type")
                    }
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                    let _ = region_backings.insert(region_slot, backing)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.FormatMessage(product) = parameter {
            let view = if let present(v) = context.types.store.find_region_product(product, SliceBacking.Parameter(index)) { v }
                else { context.types.store.find_region_product(product, SliceBacking.Anonymous).or_panic() }
            if let present(value) = try format_argument(context, mut body, argument, view) {
                let ValueType.RegionProduct(found, _) = value else { throw unsupported(span) }
                if !product.is(found) {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
            } else { completes = false }
            continue
        }
        if let GenericType.MutDependentProduct(origin, slot) = parameter {
            let actual = try place_argument(context, mut body, argument, reachable && completes, false)
            if let present(value) = actual {
                let ValueType.Product(product) = value else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let present(application) = context.declarations[product.module_index].products[product.index].application.as_view() else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                if !application.origin.is(origin) || application.arguments.len() != 1usize {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let identity = match application.arguments[0usize] {
                    TypeIdentity.Named(pointee) => GenericArgument.Named(pointee),
                    TypeIdentity.Optional(pointee) => GenericArgument.Optional(pointee),
                    TypeIdentity.Slice(pointee) => GenericArgument.Slice(pointee),
                    TypeIdentity.Store(id) => GenericArgument.Store(id),
                    TypeIdentity.ErasedView(shape) => GenericArgument.Erased(shape),
                    TypeIdentity.Text => GenericArgument.Text,
                    _ => { throw unsupported(span) }
                }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            if let present(identity) = inferred[slot],
                dependent_product_instance(context.declarations, origin, identity).is_none() {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, span))
                throw unsupported(span)
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.MutParameter(slot) = parameter {
            if let present(identity) = inferred[slot] {
                let present(view) = mutable_generic_type(context.types.store, identity, context.layouts) else { throw unsupported(span) }
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
            } else {
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
                let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                if let present(value) = actual {
                    let product = match value {
                        ValueType.Product(p) | ValueType.ReadProduct(p) => p,
                        _ => { throw unsupported(span) }
                    }
                    let identity = GenericArgument.Named(Pointee.Product(product))
                    if mutable_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported(span) }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.PointerParameter(access, slot) = parameter, (owner_slot == present(slot) || inferred[slot].is_none()) {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let ValueType.Store(tid) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                let present(pointer) = context.types.store.thin_pointer_parts(tid) else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if owner_slot == present(slot), let Pointee.Scalar(_) | Pointee.Enumeration(_) = pointer.pointee {
                    throw CheckError(CheckPhase.Type, span, "dependent owner inference requires a nominal product pointer")
                }
                if pointer.access as u32 != access as u32 {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !thin_pointee(pointer.pointee, context.layouts) { throw unsupported(span) }
                let identity = if let Pointee.Store(inner) = pointer.pointee { GenericArgument.Store(inner) } else { GenericArgument.Named(pointer.pointee) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let direct = match parameter {
            GenericType.DependentProduct(origin, slot) => {
                if inferred[slot].is_none() {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    if let present(ValueType.Product(prod)) = actual,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin) {
                        let ti = if app.arguments.len() > 1usize { app.arguments[app.arguments.len() - 1usize] } else { app.arguments[0usize] }
                        let identity = match ti {
                            TypeIdentity.Named(pt) => GenericArgument.Named(pt),
                            TypeIdentity.Optional(pt) => GenericArgument.Optional(pt),
                            TypeIdentity.Slice(pt) => GenericArgument.Slice(pt),
                            TypeIdentity.Store(id) => GenericArgument.Store(id),
                            TypeIdentity.ErasedView(shape) => GenericArgument.Erased(shape),
                            TypeIdentity.Text => GenericArgument.Text,
                            _ => GenericArgument.Named(Pointee.Scalar(Scalar.U8))
                        }
                        inferred[slot] = present(identity)
                    }
                    completes = completes && actual.is_present()
                    continue
                }
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, actual, span))
                    throw unsupported(span)
                }
                if !owned_product_value(context.declarations, context.layouts, product) &&
                    context.layouts[product.module_index][product.index].layout.is_none() {
                    throw unsupported(span)
                }
                present(context.types.store.product_data(product))
            },
            GenericType.DependentEnumeration(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual, span))
                    throw unsupported(span)
                }
                present(context.types.store.enumeration_data(enumeration))
            },
            GenericType.CopyProductParameter(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                present(context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual, span)))
            },
            GenericType.PointerParameter(access, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(concrete) = substitute_pointer(context.types.store, access, actual, context.layouts) else { throw unsupported(span) }
                present(concrete)
            },
            GenericType.Parameter(slot) => match inferred[slot] {
                present(GenericArgument.Named(Pointee.Product(product))) => {
                    let is_copy = context.declarations[product.module_index].products[product.index].copyable &&
                        context.layouts[product.module_index][product.index].value_eligible
                    if !is_copy && !owned_product_value(context.declarations, context.layouts, product) {
                        throw unsupported(span)
                    }
                    present(context.types.store.product_data(product))
                },
                present(GenericArgument.Named(Pointee.Enumeration(id))) => {
                    let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                    if (!enumeration.copyable || !enumeration.value_eligible) &&
                        !(!enumeration.copyable && enumeration.payload_layout.is_present()) {
                        throw unsupported(span)
                    }
                    present(context.types.store.enumeration_data(id))
                },
                present(other) => generic_value_argument(context.types.store, other),
                none => none
            },
            GenericType.StaticText => context.types.store.find_text_data(SliceBacking.Anonymous),
            GenericType.Scalar(_) => none,
            _ => concrete_generic_type(context.types.store, parameter)
        }
        if let present(concrete) = direct {
            completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
            continue
        }
        if let GenericType.Outcome(slot, err) = parameter {
            let expected = if let present(identity) = inferred[slot] {
                let present(value) = generic_value_argument(context.types.store, identity) else { throw unsupported(span) }
                let present(ok) = context.types.store.effect_payload(value) else { throw unsupported(span) }
                present(ValueType.Outcome(OutcomeType(ok, err)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected)
            if let present(value) = actual {
                let ValueType.Outcome(outcome) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !context.types.store.effect_value_type(outcome.err).is(context.types.store.effect_value_type(err)) {
                    throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                }
                let identity = try outcome_success_identity(outcome.ok, span)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.ReadParameter(slot) = parameter {
            let expected = if let present(ty) = inferred[slot] {
                let present(view) = readonly_generic_type(context.types.store, ty, context.layouts) else { throw unsupported(span) }
                if let present((scalar, access)) = context.types.store.scalar_place(view), let PointerAccess.Read = access { present(ValueType.Concrete(scalar)) } else { none }
            } else { none }
            let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, expected)
            if let present(value) = actual {
                let present(identity) = readonly_generic_identity(mut body, value) else { throw unsupported(span) }
                if readonly_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported(span) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let GenericArgument.Named(Pointee.Scalar(scalar)) = identity {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Parameter(slot) = parameter {
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let identity = match value {
                    ValueType.Concrete(s) => GenericArgument.Named(Pointee.Scalar(s)),
                    ValueType.Integer(_) => GenericArgument.Named(Pointee.Scalar(body.integers.known(value).or(Scalar.I32))),
                    ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) => GenericArgument.Named(Pointee.Product(p)),
                    ValueType.RegionProduct(p, _) | ValueType.MutReceiverResult(p) => GenericArgument.Named(Pointee.Product(p)),
                    ValueType.Enumeration(e) => GenericArgument.Named(Pointee.Enumeration(e)),
                    ValueType.Optional(cp) => match cp {
                        mettle_types.CopyPayload.Scalar(s) => GenericArgument.Optional(Pointee.Scalar(s)),
                        mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) => GenericArgument.Optional(Pointee.Product(p)),
                        mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) => GenericArgument.Optional(Pointee.Enumeration(e)),
                        mettle_types.CopyPayload.Text => GenericArgument.Optional(Pointee.Optional(mettle_types.CopyPayload.Text)),
                        mettle_types.CopyPayload.Store(id) => GenericArgument.Optional(Pointee.Store(id)),
                        _ => { throw unsupported(span) }
                    },
                    ValueType.Erased(shape) => GenericArgument.Erased(shape),
                    ValueType.Text(_) => GenericArgument.Text,
                    ValueType.TrackedSlice(se, _) => match se {
                        SliceElement.Byte => GenericArgument.Slice(Pointee.Scalar(Scalar.U8)),
                        SliceElement.Scalar(s) => GenericArgument.Slice(Pointee.Scalar(s)),
                        SliceElement.Product(p) => GenericArgument.Slice(Pointee.Product(p)),
                        SliceElement.Enumeration(e) => GenericArgument.Slice(Pointee.Enumeration(e)),
                        SliceElement.Store(id) => GenericArgument.Slice(Pointee.Store(id)),
                        _ => { throw unsupported(span) }
                    },
                    ValueType.Store(id) => GenericArgument.Store(id),
                    _ => { throw unsupported(span) }
                }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let GenericArgument.Named(Pointee.Scalar(scalar)) = identity {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
                if generic.takes[index] && context.owns_value(actual) && consuming_place(parsed, body, argument) {
                    if let present(fact) = body.expressions[argument.index as usize - body.first] {
                        let already_taken = match fact.binding {
                            present(Binding.TakeOwned(_, _)) | present(Binding.TakeProductField(_, _, _, _)) => true,
                            _ => false
                        }
                        if !already_taken {
                            let _ = try take_owned_place(context, mut body, argument, argument, reachable && completes, true)
                        }
                    }
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let expected = match parameter {
            GenericType.Scalar(scalar) => scalar,
            _ => { throw unsupported(span) }
        }
        let actual = try expression(context, mut body, argument, reachable && completes)
        if let present(value) = actual {
            if !body.integers.unify(value, ValueType.Concrete(expected)) {
                throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
            }
            if generic.takes[index] && consuming_place(parsed, body, argument) {
                if let present(place) = try checked_place(context, mut body, argument),
                    let Binding.Local(slot) = place.target.binding {
                    let _ = body.taken_places.insert((false, slot))
                }
            }
        }
        completes = completes && actual.is_present()
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    for i in 0usize..inferred.len() {
        let argument = inferred[i]
        if let present(actual) = argument {
            actual_types.push(actual)
        } else if let present(parameter) = generic.const_parameters.get(i), let present(initializer) = parameter.default_value {
            let owner = declaration.module_index
            let empty = List<GenericArgument>()
            let definition = Context(source_file(context.sources, owner), context.sources, FunctionId(owner, declaration.index), context.declarations,
                context.layouts, context.constants, read context.package_mounts[context.sources[owner].package_index],
                context.package_mounts, context.libraries, empty.as_slice(), context.tuples, context.types)
            let bits = try super.super.declaration.constants.scalar_expression(definition, initializer, parameter.scalar)
            actual_types.push(GenericArgument.Constant(parameter.scalar, bits))
        } else {
            throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic type argument")
        }
    }
    try super.obligations.check_thread_bounds(context, generic, actual_types, node(parsed, id).span)
    try require_all_concrete_bounds(context, generic, actual_types, arguments.span)
    var result_source: usize? = none
    let (result_data, result_value): (DataType?, ValueType) = if let GenericType.ReadRefCell(slot, source) = generic.result {
        let returning_read = if let present(ValueType.ReadProduct(_)) = expected_value { true } else { false }
        if !projecting && !returning_read { throw unsupported(node(parsed, id).span) }
        let GenericType.RefCellParameter(owner, _) = generic.parameters[source] else { throw unsupported(arguments.span) }
        let present(cell) = ref_cell_instance(context.declarations, owner, actual_types[slot]) else { throw unsupported(arguments.span) }
        result_source = present(source)
        let dt = context.types.store.place(Pointee.Product(cell), PointerAccess.Read)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentProduct(origin, slot) = generic.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        if !owned_product_value(context.declarations, context.layouts, product) &&
            context.layouts[product.module_index][product.index].layout.is_none() { throw unsupported(arguments.span) }
        let dt = context.types.store.product_data(product)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.CopyProductParameter(origin, slot) = generic.result {
        let dt = context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentEnumeration(origin, slot) = generic.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        let dt = context.types.store.enumeration_data(enumeration)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.ReadSliceParameter(slot, region_slot) = generic.result {
        let GenericArgument.Named(pt) = actual_types[slot] else { throw unsupported(arguments.span) }
        let present(se) = SliceElement.from_pointee(pt) else { throw unsupported(arguments.span) }
        let backing = if let present(b) = region_backings.get(region_slot) { *b } else { SliceBacking.Anonymous }
        (context.types.store.find_backing_view(backing, se), ValueType.TrackedSlice(se, backing))
    } else if let GenericType.TupleResult(id) = generic.result {
        let dt = try specialize_tuple_result(context, mut body, declaration.module_index, generic, id, actual_types.as_slice())
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.Scalar(Scalar.Unit) = generic.result {
        let decl_src = source_file(context.sources, declaration.module_index)
        let decl_parsed = read decl_src.syntax
        let decl_bytes = decl_src.bytes.as_slice()
        let res_node = node(decl_parsed, header.result)
        var found_res: DataType? = none
        var missing_origin: ProductId? = none
        var missing_wanted = List<TypeIdentity>()
        if res_node.kind.is(NodeKind.TypeApply) {
            let head = node(decl_parsed, child(decl_parsed, res_node, 0u32))
            let decl_mounts = read context.package_mounts[context.sources[declaration.module_index].package_index]
            if let success(present(NominalType.Product(origin))) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, declaration.module_index, head) {
                let res_args = node(decl_parsed, child(decl_parsed, res_node, 1u32))
                var wanted = List<TypeIdentity>()
                var all_ok = true
                for pos in res_args.children.begin..res_args.children.end {
                    let raw = node(decl_parsed, decl_parsed.children[pos as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else { all_ok = false; break }
                    var resolved_ti: TypeIdentity? = none
                    if arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
                        let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                        for ni in 0usize..generic.names.len() {
                            if generic.names[ni].as_slice() == sp.as_slice() && ni < actual_types.len() {
                                resolved_ti = actual_types[ni].identity()
                                if resolved_ti.is_none(), let GenericArgument.Optional(op) = actual_types[ni] {
                                    resolved_ti = present(TypeIdentity.Optional(op))
                                }
                                break
                            }
                        }
                    }
                    if let present(ti) = resolved_ti { wanted.push(ti) } else { all_ok = false; break }
                }
                if all_ok && !wanted.is_empty() {
                    let candidates = read context.declarations[origin.module_index].products
                    for ci in 0usize..candidates.len() {
                        if let present(app) = candidates[ci].application.as_view(),
                            app.origin.is(origin) && app.arguments.len() >= wanted.len() {
                            var eq = true
                            for wi in 0usize..wanted.len() {
                                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
                            }
                            if eq { found_res = present(context.types.store.product_data(ProductId(origin.module_index, ci))); break }
                        }
                    }
                    if found_res.is_none() {
                        missing_origin = present(origin)
                        missing_wanted = take wanted
                    }
                }
            }
        }
        if let present(resolved) = found_res { (present(resolved), ValueType.from_result(context.types.store, resolved)) }
        else if let present(origin) = missing_origin {
            let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
            if missing_wanted.len() == 1usize {
                var trailing_defaults = origin_params.len() >= 1usize
                for pi in 1usize..origin_params.len() {
                    if origin_params[pi].default_type.is_none() { trailing_defaults = false; break }
                }
                if trailing_defaults {
                    let demand_arg = match missing_wanted[0usize] {
                        TypeIdentity.Named(pt) => GenericArgument.Named(pt),
                        TypeIdentity.Optional(pt) => GenericArgument.Optional(pt),
                        TypeIdentity.Slice(pt) => GenericArgument.Slice(pt),
                        TypeIdentity.Store(id) => GenericArgument.Store(id),
                        TypeIdentity.ErasedView(shape) => GenericArgument.Erased(shape),
                        TypeIdentity.Text => GenericArgument.Text,
                        _ => GenericArgument.Named(Pointee.Scalar(Scalar.U8))
                    }
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, demand_arg, arguments.span))
                    throw unsupported(arguments.span)
                }
            } else if missing_wanted.len() == 2usize && origin_params.len() == 2usize,
                let TypeIdentity.Named(Pointee.Product(p1)) = missing_wanted[0usize],
                let TypeIdentity.Named(Pointee.Product(p2)) = missing_wanted[1usize] {
                body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, p1, p2, arguments.span)))
                throw unsupported(arguments.span)
            }
            let dt = if let present(ValueType.Product(exp)) = expected_value,
                context.declarations[exp.module_index].products[exp.index].application.is_present() {
                context.types.store.product_data(exp)
            } else { DataType.from_scalar(Scalar.Unit) }
            (present(dt), ValueType.from_result(context.types.store, dt))
        } else if let present(ValueType.Product(exp)) = expected_value,
            context.declarations[exp.module_index].products[exp.index].application.is_present() {
            let dt = context.types.store.product_data(exp)
            (present(dt), ValueType.from_result(context.types.store, dt))
        } else {
            let dt = DataType.from_scalar(Scalar.Unit)
            (present(dt), ValueType.from_result(context.types.store, dt))
        }
    } else if let present(substituted) = substitute(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        let dt = if let present(product) = context.types.store.product_of(substituted),
            context.layouts[product.module_index][product.index].region_field.is_present(),
            !generic.parameters.is_empty(),
            (if let GenericType.MutParameter(_) = generic.parameters[0usize] { true } else { false }) {
            context.types.store.find_region_product(product, SliceBacking.Parameter(0usize))
        } else {
            present(substituted)
        }
        let vt = if let present(dt_val) = dt,
            let present((rp, SliceBacking.Parameter(src_param))) = context.types.store.region_product_of(dt_val),
            src_param < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, src_param as u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(rp, caller_backing)
        } else if dt.is_none(), let present(product) = context.types.store.product_of(substituted),
            0usize < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, 0u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(product, caller_backing)
        } else {
            let copied = dt
            ValueType.from_result(context.types.store, copied.or_panic())
        }
        (dt, vt)
    } else if let present(sub_vt) = substitute_value(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        (none, sub_vt)
    } else {
        throw unsupported(arguments.span)
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, arguments.span) }
    body.exclusive_loans.release_to(mark)
    let span = node(parsed, id).span
    let result_never = if let present(dt) = result_data { dt.is_scalar(Scalar.Never) } else { false }
    let result_eff_ok = if let present(dt) = result_data { context.types.store.is_effect_success(dt) }
        else { if let ValueType.Optional(_) = result_value { true } else { false } }
    let (error, effect, value) = if let present(abstract) = generic.error {
        let error = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(err_prod) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported(span)
            }
            if !owned_product_value(context.declarations, context.layouts, err_prod) &&
                context.layouts[err_prod.module_index][err_prod.index].layout.is_none() {
                throw unsupported(span)
            }
            context.types.store.product_data(err_prod)
        } else {
            let present(resolved) = substitute(context.types.store, abstract, actual_types.as_slice(), context.layouts) else { throw unsupported(span) }
            resolved
        }
        if context.types.store.effect_payload(error).is_none() || !result_eff_ok {
            throw unsupported(span)
        }
        if capturing {
            let ok = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else if result_never { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = context.types.store.effect_payload(error) { p }
                else { throw unsupported(span) }
            let outcome = OutcomeType(ok, err)
            (present(error), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(error, span)
            (present(error), SpecializedEffect.Propagate(error), result_value)
        }
    } else {
        (none, SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result_data, error, result_source, present(result_value)), effect))
    if completes && (!result_never || capturing) { present(value) } else { none }
}

internal fn specialize_read_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, mark: usize, capturing: bool = false): ValueType? throws CheckError {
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
                        else { none }
                    if let present(product) = product {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() {
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() {
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported(span) }
                } else {
                    let val = try expression(context, mut body, argument, reachable && completes, true)
                    let present(value) = val else { completes = false; continue }
                    let prod_opt = match value {
                        ValueType.Product(p) => present(p),
                        ValueType.ReadProduct(p) => present(p),
                        ValueType.ReadByteProduct(p) => present(p),
                        _ => none
                    }
                    if let present(product) = prod_opt {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() {
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() {
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported(span) }
                }
            },
            GenericType.Scalar(scalar) => {
                let expected = ValueType.Concrete(scalar)
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
                if !scalar.is(Scalar.Unit) { try require_type(context.types.store, mut body, actual, expected, span) }
                completes = completes && actual.is_present()
            },
            GenericType.Optional(payload) => {
                completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Optional(payload))) && completes
            },
            GenericType.Bytes => {
                let actual = try expression(context, mut body, argument, reachable && completes, true)
                completes = completes && actual.is_present()
            },
            GenericType.ReadProduct(p) | GenericType.ReadByteProduct(p) => {
                let actual = try place_argument(context, mut body, argument, reachable && completes, true)
                completes = completes && actual.is_present()
            },
            GenericType.Product(p) => {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Product(p)))
                completes = completes && actual.is_present()
            },
            GenericType.ReadSlice(_) => {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, none, false, false, true)
                completes = completes && actual.is_present()
            },
            GenericType.Enumeration(e) => {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Enumeration(e)))
                completes = completes && actual.is_present()
            },
            _ => {
                let actual = try expression(context, mut body, argument, reachable && completes, true)
                completes = completes && actual.is_present()
            }
        }
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, arguments.span) }
    body.exclusive_loans.release_to(mark)
    let (result_data, result_value): (DataType?, ValueType) = match signature.result {
        GenericType.Scalar(s) => { let dt = DataType.from_scalar(s); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.Product(p) => { let dt = context.types.store.product_data(p); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.ReadProduct(p) => { let dt = context.types.store.place(Pointee.Product(p), PointerAccess.Read); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.ReadByteProduct(p) => { let dt = context.types.store.read_byte_product(p); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.Enumeration(e) => { let dt = context.types.store.enumeration_data(e); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.Optional(payload) => (context.types.store.find_optional_data(payload), ValueType.Optional(payload)),
        GenericType.Store(id) => { let dt = DataType.Store(id); (present(dt), ValueType.from_result(context.types.store, dt)) },
        GenericType.ByteSlicePointer(acc) => { let dt = context.types.store.byte_slice_pointer(acc); (present(dt), ValueType.from_result(context.types.store, dt)) },
        _ => { let dt = DataType.from_scalar(Scalar.Unit); (present(dt), ValueType.from_result(context.types.store, dt)) }
    }
    let error_data = if let present(err) = signature.error {
        match err {
            GenericType.Product(p) => present(context.types.store.product_data(p)),
            GenericType.Enumeration(e) => present(context.types.store.enumeration_data(e)),
            GenericType.Scalar(s) => present(DataType.from_scalar(s)),
            _ => none
        }
    } else { none }
    let (effect, out_value) = if let present(err_ty) = error_data {
        if !body.propagating {
            throw CheckError(CheckPhase.Effects, arguments.span, "throwing call requires try or capture")
        }
        if capturing {
            let ok_p = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Unit)) }
            let err_p = if let present(p) = context.types.store.effect_payload(err_ty) { p } else { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Unit)) }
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
    if let GenericType.MutParameter(index) = parameter,
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span) {
        let table = read context.declarations[contract.module_index].interfaces
        let witness = try table.read_instance(contract.index, product, member.span)
        return table.witness_method(witness, method)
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
        throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
    }
    present(target)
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

fn value_to_data(mut store: mettle_types.TypeStore, value: ValueType): DataType {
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
        ValueType.Text(SliceBacking.Temporary(_)) => store.text_data(SliceBacking.Anonymous),
        ValueType.Text(b) => store.text_data(b),
        ValueType.TrackedSlice(se, b) => store.backing_view(b, se),
        ValueType.MutableBytes(b) => store.mutable_bytes(b),
        ValueType.RegionProduct(id, b) => store.region_product(id, b),
        ValueType.ExclusiveByteDescriptor(id, b) => store.exclusive_byte_descriptor(id, b),
        ValueType.ScalarView(sc, m) => store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read }),
        ValueType.AtomicPlace(sc) => store.read_atomic_pointer(sc),
        ValueType.AtomicOrdering => store.ordering_data(),
        ValueType.Callable(id) => store.callable_data(id),
        ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape) => store.erased_data(shape),
        ValueType.RawBytePointer(id, _) => store.raw_byte_pointer(id),
        _ => panic("unsupported specialization result value")
    }
}

internal fn intern_specialization(mut store: mettle_types.TypeStore, take request: Specialization, read sources: List<SourceModule>,
    read layouts: List<List<ProductState>>, mut declarations: List<Declarations>,
    mut instances: Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>,
    mut pending: Deque<DefinitionWork>): FunctionId throws CheckError {
    let owner = request.declaration.module_index
    let declaration = request.declaration.index
    let (explicit, read_types, result, error, result_source) = match take request.arguments {
        SpecializationArguments.Explicit(values, result_dt, error, source, result_vt) => {
            let res_dt = if let present(dt) = result_dt { dt } else { value_to_data(mut store, result_vt.or_panic()) }
            (take values, List<DataType>(), res_dt, error, source)
        },
        SpecializationArguments.ReadProducts(values) => {
            let gen = declarations[owner].function_headers[declaration].generics.as_view().or_panic()
            let res_ty = match gen.result {
                GenericType.Scalar(s) => DataType.from_scalar(s),
                GenericType.Product(p) => store.product_data(p),
                GenericType.ReadProduct(p) => store.place(Pointee.Product(p), PointerAccess.Read),
                GenericType.ReadByteProduct(p) => store.read_byte_product(p),
                GenericType.Enumeration(e) => store.enumeration_data(e),
                GenericType.Optional(payload) => store.optional_data(payload),
                GenericType.Store(id) => DataType.Store(id),
                GenericType.ByteSlicePointer(acc) => store.byte_slice_pointer(acc),
                _ => DataType.from_scalar(Scalar.Unit)
            }
            let err_ty = if let present(err) = gen.error {
                match err {
                    GenericType.Product(p) => present(store.product_data(p)),
                    GenericType.Enumeration(e) => present(store.enumeration_data(e)),
                    GenericType.Scalar(s) => present(DataType.from_scalar(s)),
                    _ => none
                }
            } else { none }
            (List<GenericArgument>(), take values, res_ty, err_ty, none)
        },
        SpecializationArguments.ConsumingMethod(body, self_type, other_type, result, definition, instance, locals) => {
            let types = alloc.vec.from_array([Pointee.Product(self_type).identity_key(), Pointee.Product(other_type).identity_key()])
            let key = (owner, true, declaration, take types)
            if let present(existing) = instances.get(key) { return *existing }
            let index = declarations[owner].functions.len()
            let parameter_owner = declarations[owner].parameters.len()
            declarations[owner].parameter_owners.push(parameter_owner)
            declarations[owner].parameters.push(take locals)
            let parameters = alloc.vec.from_array([store.product_data(self_type), store.product_data(other_type)])
            declarations[owner].functions.push(Function(NodeId(declaration as u32), body, store.product_data(result),
                take parameters, false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
            let default_index = index
            let _ = declarations[owner].interface_defaults.insert(take default_index, (definition, instance))
            let _ = instances.insert(take key, FunctionId(owner, index))
            pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
            return FunctionId(owner, index)
        }
    }
    var types = with_capacity<(usize, usize, usize)>(explicit.len() + read_types.len())
    for argument in explicit.as_slice() {
        types.push(argument.key())
    }
    for dt in read_types.as_slice() {
        let dk = if let present((p, place_access)) = store.product_place(dt), let PointerAccess.Read = place_access { Pointee.Product(p).identity_key() } else if let present(p) = store.product_of(dt) { Pointee.Product(p).identity_key() } else if let present(p) = store.read_byte_product_of(dt) { Pointee.Product(p).identity_key() } else if let present(SliceBacking.Anonymous | SliceBacking.Static) = store.text_backing_of(dt) { (991usize, 0usize, 0usize) } else if let present((SliceElement.Byte, SliceBacking.Anonymous | SliceBacking.Static)) = store.tracked_slice_of(dt) { (992usize, 0usize, 0usize) } else { (993usize, 0usize, 0usize) }
        types.push(dk)
    }
    let key = (owner, false, declaration, take types)
    if let present(existing) = instances.get(key) { return *existing }
    let (function, helpers) = {
        let header = read declarations[owner].function_headers[declaration]
        let signature = header.generics.as_view().or_panic()
        let arguments = explicit.as_slice()
        var parameters = with_capacity<DataType>(signature.parameters.len() + (header.method_receiver.is_present() as usize))
        if let present(mr) = header.method_receiver, let InherentOwner.Product(self_prod) = mr.owner {
            let recv = match mr.access {
                interfaces.Receiver.Mut => store.place(Pointee.Product(self_prod), PointerAccess.Mut),
                interfaces.Receiver.Take => store.product_data(self_prod),
                _ => read_product_type(store, self_prod, layouts[self_prod.module_index][self_prod.index])
            }
            parameters.push(recv)
        }
        var format_parameters = List<usize>()
        var product_index = 0usize
        for value in signature.parameters.as_slice() {
            if let GenericType.ReadInterface(_) = value {
                let rt = read_types[product_index]
                parameters.push(rt)
                product_index += 1usize
            } else if let GenericType.ReadProduct(p) = value {
                parameters.push(store.place(Pointee.Product(p), PointerAccess.Read))
            } else if let GenericType.MutProduct(p) = value {
                parameters.push(store.place(Pointee.Product(p), PointerAccess.Mut))
            } else if let GenericType.MutDependentProduct(origin, slot) = value {
                let product = dependent_product_instance(declarations, origin, arguments[slot]).or_panic()
                parameters.push(store.place(Pointee.Product(product), PointerAccess.Mut))
            } else if let GenericType.ReadByteProduct(p) = value {
                parameters.push(store.read_byte_product(p))
            } else if let GenericType.Bytes = value {
                parameters.push(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous))
            } else if let GenericType.ReadSlice(se) = value {
                parameters.push(store.backing_view(SliceBacking.Anonymous, se))
            } else if let GenericType.StaticText = value {
                parameters.push(store.text_data(SliceBacking.Anonymous))
            } else if let GenericType.ReadParameter(slot) = value {
                let present(rt) = readonly_generic_type_mut(mut store, arguments[slot], layouts) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(rt)
            } else if let GenericType.ReadSliceParameter(slot, _) = value {
                let GenericArgument.Named(pt) = arguments[slot] else { throw unsupported(Span(0, 0, 0)) }
                let present(se) = SliceElement.from_pointee(pt) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(store.backing_view(SliceBacking.Parameter(parameters.len()), se))
            } else if let GenericType.RefCellParameter(core, slot) = value {
                let present(rc) = ref_cell_instance(declarations, core, arguments[slot]) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(store.optional_cell(rc, PointerAccess.Read))
            } else if let GenericType.FormatMessage(product) = value {
                format_parameters.push(parameters.len())
                let slot = parameters.len()
                parameters.push(store.region_product(product, SliceBacking.Parameter(slot)))
            } else if let present((origin, slot)) = dependent_product_parts(value) {
                if let present(prod) = dependent_product_instance(declarations, origin, arguments[slot]) {
                    parameters.push(store.product_data(prod))
                } else {
                    var found_prod: ProductId? = none
                    let target_key = arguments[slot].key()
                    for pi in 0usize..declarations[origin.module_index].products.len() {
                        if let present(app) = declarations[origin.module_index].products[pi].application.as_view(),
                            app.origin.is(origin), !app.arguments.is_empty() {
                            let last_arg = app.arguments[app.arguments.len() - 1usize]
                            let last_key = match last_arg {
                                TypeIdentity.Named(pt) => GenericArgument.Named(pt).key(),
                                TypeIdentity.Optional(pt) => GenericArgument.Optional(pt).key(),
                                TypeIdentity.Slice(pt) => GenericArgument.Slice(pt).key(),
                                TypeIdentity.Store(id) => GenericArgument.Store(id).key(),
                                TypeIdentity.ErasedView(shape) => GenericArgument.Erased(shape).key(),
                                TypeIdentity.Text => GenericArgument.Text.key(),
                                _ => (0usize, 0usize, 0usize)
                            }
                            if last_key == target_key {
                                found_prod = present(ProductId(origin.module_index, pi))
                                break
                            }
                        }
                    }
                    if let present(prod) = found_prod { parameters.push(store.product_data(prod)) }
                    else { throw unsupported(Span(0, 0, 0)) }
                }
            } else {
                let present(sub_ty) = substitute_mut(mut store, value, arguments, layouts) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(sub_ty)
            }
        }
        let parsed = read source_file(sources, owner).syntax
        let required = required_parameter_count(parsed, header.parameters)
        let offset = parameters.len() - signature.parameters.len()
        var helpers = List<Function>()
        for position in required..header.parameters.len() {
            let default_node = parameter_default(parsed, node(parsed, header.parameters[position])).or_panic()
            let data_type = parameters[position + offset]
            let result = if data_type.scalar().is_present() || store.optional_payload_of(data_type).is_present() { data_type }
                else if let present(SliceBacking.Anonymous) = store.text_backing_of(data_type) { store.text_data(SliceBacking.Static) }
                else if let present(SliceBacking.Static) = store.text_backing_of(data_type) { data_type }
                else { throw unsupported(node(parsed, default_node).span) }
            helpers.push(Function(default_node, default_node, result, List<DataType>(), false, 0usize,
                InlineHint.Default, false, false, none, none, none, none, List<usize>()))
        }
        let defaults = if helpers.is_empty() { none }
            else { present(DefaultArguments(required + offset, declarations[owner].functions.len() + 1usize)) }
        (Function(header.declaration, header.body, result, take parameters, false, 0usize,
            header.inline_hint, header.unsafe_call, false, none, error, defaults, result_source, take format_parameters), take helpers)
    }
    let index = declarations[owner].functions.len()
    declarations[owner].parameter_owners.push(declaration)
    declarations[owner].functions.push(take function)
    let _ = instances.insert(take key, FunctionId(owner, index))
    pending.push_back(DefinitionWork(FunctionId(owner, index), take explicit))
    for helper in take helpers {
        let helper_index = declarations[owner].functions.len()
        let parameter_owner = declarations[owner].parameter_owners[index]
        declarations[owner].parameter_owners.push(parameter_owner)
        declarations[owner].functions.push(take helper)
        pending.push_back(DefinitionWork(FunctionId(owner, helper_index), List<GenericArgument>()))
    }
    FunctionId(owner, index)
}
