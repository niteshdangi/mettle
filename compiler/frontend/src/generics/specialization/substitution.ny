import alloc.vec.{ List }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, GenericArgument, GenericSignature, GenericType, ProductState, ValueType, child, node, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ signature_type, thin_pointee }
import super.super.super.declaration.declaration_syntax.{ generic_parameter }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.checking.store_support.{ generic_arg_is_text, generic_arg_optional_payload, generic_arg_slice_element }
import super.type_helpers.{ generic_value_argument, generic_value_argument_mut, mutable_generic_type, readonly_generic_type, readonly_generic_type_mut }

internal fn concrete_generic_type(read store: nylon_types.TypeStore, value: GenericType): DataType? {
    if let GenericType.Store(id) = value {
        if store.is_symbolic_generic_type(id) { return none }
        if store.is_text_data(DataType.Store(id)) {
            return store.find_text_data(SliceBacking.Anonymous)
        }
        return present(DataType.Store(id))
    }
    none
}

fn concrete_generic_type_mut(mut store: nylon_types.TypeStore, value: GenericType): DataType? {
    if let GenericType.Store(id) = value {
        if store.is_symbolic_generic_type(id) { return none }
        if store.is_text_data(DataType.Store(id)) {
            return present(store.text_data(SliceBacking.Anonymous))
        }
        return present(DataType.Store(id))
    }
    none
}

pub parent fn substitute_pointer(read store: nylon_types.TypeStore, access: PointerAccess, argument: GenericArgument,
    read layouts: List<List<ProductState>>): DataType? {
    if let present(Pointee.Scalar(element)) = generic_arg_slice_element(store, argument), element.is(Scalar.U8) {
        return present(store.byte_slice_pointer(access))
    }
    if generic_arg_is_text(store, argument) {
        return present(store.byte_slice_pointer(access))
    }
    if let GenericArgument.Store(id) = argument, store.is_pointer(id) {
        if let present(found) = store.find_thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(id))) {
            return present(DataType.Store(found))
        }
        return none
    }
    if let GenericArgument.DirectCallback(_) = argument {
        return present(store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))))
    }
    let GenericArgument.Store(id) = argument else { return none }
    let target = if let present(elem) = store.identity_slice_element(TypeIdentity.Store(id)) {
        elem
    } else if let present(payload) = store.optional_payload_of(DataType.Store(id)) {
        Pointee.from_optional(payload)
    } else {
        store.pointee_form(id)
    }
    if !thin_pointee(store, target, layouts) { return none }
    present(store.thin_pointer(nylon_types.ThinPointer(access, target)))
}

internal fn substitute(read store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 {
                if let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Read) { present(DataType.Store(found)) } else { none }
            } else if mode == 2u8 {
                if let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Mut) { present(DataType.Store(found)) } else { none }
            } else { store.find_array_data(array) }
        },
        GenericType.DirectCallback(slot, _) => match arguments[slot] {
            GenericArgument.Store(_) => generic_value_argument(store, arguments[slot]),
            _ => present(DataType.from_scalar(Scalar.Unit))
        },
        GenericType.Store(tid) => {
            if let present(index) = store.generic_param_slot(tid) {
                generic_value_argument(store, arguments[index])
            } else if let present(index) = store.read_generic_param_slot(tid) {
                readonly_generic_type(store, arguments[index], layouts)
            } else if let present((index, _)) = store.read_slice_generic_param_of(tid) {
                if let GenericArgument.Store(id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(id)) {
                    if let Pointee.Store(inner_id) = pt {
                        store.find_backing_view(SliceBacking.Anonymous, SliceElement.Store(inner_id))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        store.find_backing_view(SliceBacking.Anonymous, se)
                    } else { none }
                } else { none }
            } else if let present(index) = store.mut_generic_param_slot(tid) {
                mutable_generic_type(store, arguments[index], layouts)
            } else if let present((access, index)) = store.pointer_generic_param_of(tid) {
                substitute_pointer(store, access, arguments[index], layouts)
            } else if let present(index) = store.optional_generic_param_slot(tid) {
                let present(v) = generic_value_argument(store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                store.find_optional_data(payload)
            } else {
                concrete_generic_type(store, value)
            }
        },
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument(store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            store.find_outcome_data(OutcomeType(ok, error))
        },
        _ => concrete_generic_type(store, value)
    }
}

internal fn substitute_value(read store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): ValueType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 {
                let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Read) else { return none }
                present(ValueType.from_data(store, DataType.Store(found)))
            } else if mode == 2u8 {
                let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Mut) else { return none }
                present(ValueType.from_data(store, DataType.Store(found)))
            } else { present(ValueType.Array(array)) }
        },
        GenericType.Store(id) => {
            if let present((index, _)) = store.read_slice_generic_param_of(id) {
                if let GenericArgument.Store(arg_id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(arg_id)) {
                    if let Pointee.Store(inner_id) = pt {
                        present(ValueType.TrackedSlice(SliceElement.Store(inner_id), SliceBacking.Anonymous))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                    } else { none }
                } else { none }
            } else if let present(index) = store.optional_generic_param_slot(id) {
                let present(v) = generic_value_argument(store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                present(ValueType.Optional(payload))
            } else if let present(index) = store.generic_param_slot(id) {
                if let present(dt) = generic_value_argument(store, arguments[index]) {
                    present(ValueType.from_data(store, dt))
                } else if let present(cp) = generic_arg_optional_payload(store, arguments[index]) {
                    present(ValueType.Optional(cp))
                } else { none }
            } else if store.is_symbolic_generic_type(id) {
                if let present(dt) = substitute(store, value, arguments, layouts) {
                    present(ValueType.from_data(store, dt))
                } else { none }
            } else {
                let dt = DataType.Store(id)
                if store.is_text_data(dt) { present(ValueType.Text(SliceBacking.Static)) }
                else { present(ValueType.from_data(store, dt)) }
            }
        },
        GenericType.Outcome(index, error) => {
            let ok = if let present(v) = generic_value_argument(store, arguments[index]) {
                let present(p) = store.effect_payload(v) else { return none }
                p
            } else if let present(cp) = generic_arg_optional_payload(store, arguments[index]) {
                EffectPayload.Optional(cp)
            } else { return none }
            present(ValueType.Outcome(OutcomeType(ok, error)))
        },
        _ => {
            if let present(dt) = substitute(store, value, arguments, layouts) {
                present(ValueType.from_data(store, dt))
            } else { none }
        }
    }
}

pub parent fn substitute_mut(mut store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            present(if mode == 1u8 { store.ensure_place(Pointee.Array(array), PointerAccess.Read) }
                else if mode == 2u8 { store.ensure_place(Pointee.Array(array), PointerAccess.Mut) } else { store.array_data(array) })
        },
        GenericType.Store(tid) => {
            if let present(index) = store.generic_param_slot(tid) {
                generic_value_argument_mut(mut store, arguments[index])
            } else if let present(index) = store.read_generic_param_slot(tid) {
                readonly_generic_type_mut(mut store, arguments[index], layouts)
            } else if let present((index, _)) = store.read_slice_generic_param_of(tid) {
                if let GenericArgument.Store(id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(id)) {
                    if let Pointee.Store(inner_id) = pt {
                        present(store.backing_view(SliceBacking.Anonymous, SliceElement.Store(inner_id)))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        present(store.backing_view(SliceBacking.Anonymous, se))
                    } else { none }
                } else { none }
            } else if let present(index) = store.optional_generic_param_slot(tid) {
                let present(v) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                present(store.optional_data(payload))
            } else {
                substitute(store, value, arguments, layouts)
            }
        },
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            present(store.outcome_data(OutcomeType(ok, error)))
        },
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
        if generic.bounds[slot].callback.is_present() { throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent) }
        return GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
    }
    if component.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, component, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, ok_node, generic.names) {
            let err = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_node, true, false)
            let present(err_payload) = context.types.store.effect_payload(err) else { throw unsupported_reason(err_node.span, CheckReason.UnsupportedGenericOutcome) }
            return GenericType.Outcome(slot, err_payload)
        }
    }
    if component.kind.is(NodeKind.TypeApply),
        let success(dp) = capture super.super.obligations.dependent_product_type(context.sources, context.declarations,
            context.package_mounts, context.libraries, owner, generic, component, true) {
        return dp
    }
    let resolved_comp = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false)
    if context.types.store.is_ordering(resolved_comp) || context.types.store.read_atomic_of(resolved_comp).is_present() || context.types.store.byte_slice_pointer_of(resolved_comp).is_present() {
        throw unsupported_reason(component.span, CheckReason.UnsupportedGenericTupleComponent)
    }
    GenericType.Store(resolved_comp.id())
}
