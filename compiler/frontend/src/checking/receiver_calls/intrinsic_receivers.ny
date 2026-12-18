import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Body, Fact, FunctionId, ProductDemand, ValueType, checked_fact, checked_place, child, declared_module, enumeration, expression, has_generic_extension_member, loan_place, name, node, require_type, ungroup, unsupported_reason }
import super.super.loans.LoanMode
import super.super.places.{ indexed_loan_base }
import super.super.store_support.{ require_value_type, store_product_id, store_unwrap_view, store_value_type, value_is_owned, value_scalar }
import super.{ ReceiverCall }
import super.structural_receivers.{ scalar_atomic_mask_op }

pub parent fn check_intrinsic_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    base: NodeId, operand: NodeId, read placed: CheckedPlace?, 
    receiver_id: NodeId, receiver_span: Span, member_span: Span, input: ValueType?,
    arguments: SyntaxNode, explicit: LoanMode?, atomic_method: bool, reachable: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let spelling = read bytes[member_span.begin as usize..member_span.end as usize]
    if let present(ValueType.AtomicPlace(pointee)) = input {
        if spelling == b"store" || spelling == b"swap" || spelling == b"fetch_and" || spelling == b"fetch_or" || spelling == b"fetch_xor" {
            if let present(LoanMode.Exclusive) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_span, "atomic storage requires shared access")
            }
            if arguments.children.end - arguments.children.begin != 2u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let pointer = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(pointee))
            let value_type = if spelling == b"store" || spelling == b"swap" { ValueType.Store(context.types.store.thin_pointer_id(pointer)) }
                else { ValueType.Concrete(Scalar.Usize) }
            let value_id = child(parsed, arguments, 0u32)
            let value = try expression(context, mut body, value_id, reachable, false, false, present(value_type))
            try require_type(context.types.store, mut body, value, value_type, node(parsed, value_id).span)
            let order_id = child(parsed, arguments, 1u32)
            let order = try expression(context, mut body, order_id, reachable && value.is_present(), false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order, ValueType.AtomicOrdering, node(parsed, order_id).span)
            if spelling == b"store", let present(fact) = checked_fact(body, ungroup(parsed, order_id)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Acquire | nylon_types.AtomicOrdering.AcqRel)) = fact.binding {
                throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic store")
            }
            let flag = if spelling == b"store" { 1u8 } else if spelling == b"swap" { 2u8 }
                else if spelling == b"fetch_and" { 3u8 } else if spelling == b"fetch_or" { 4u8 } else { 5u8 }
            let result = if value.is_present() && order.is_present() {
                if flag == 1u8 { present(ValueType.Concrete(Scalar.Unit)) } else { present(ValueType.Store(context.types.store.thin_pointer_id(pointer))) }
            } else { none }
            body.record(id, Fact(result, present(Binding.AtomicPointerOp(flag, ungroup(parsed, receiver_id))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling != b"load" && spelling != b"compare_exchange" && spelling != b"compare_exchange_weak" { throw unsupported_reason(member_span, CheckReason.UnsupportedReceiverMethod) }
        if let present(LoanMode.Exclusive) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_span, "atomic storage requires shared access")
        }
        let exchange = spelling == b"compare_exchange" || spelling == b"compare_exchange_weak"
        let count = if exchange { 4u32 } else { 1u32 }
        if arguments.children.end - arguments.children.begin != count {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let pointer = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(pointee))
        var completes = true
        for index in 0u32..count {
            let operand = child(parsed, arguments, index)
            let span = node(parsed, operand).span
            let expected = if exchange && index < 2u32 { ValueType.Store(context.types.store.thin_pointer_id(pointer)) } else { ValueType.AtomicOrdering }
            let actual = try expression(context, mut body, operand, reachable && completes, false, false, present(expected))
            try require_type(context.types.store, mut body, actual, expected, span)
            if (!exchange || index == 3u32), let present(fact) = checked_fact(body, ungroup(parsed, operand)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = fact.binding {
                let message = if exchange { "invalid failure ordering for compare-exchange" } else { "invalid ordering for atomic load" }
                throw CheckError(CheckPhase.Type, span, message)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes {
            if exchange {
                let payload = context.types.store.effect_thin_pointer(pointer)
                present(ValueType.Outcome(OutcomeType(payload, payload)))
            } else { present(ValueType.Store(context.types.store.thin_pointer_id(pointer))) }
        } else { none }
        let operand = ungroup(parsed, receiver_id)
        let binding = if exchange { Binding.AtomicCompareExchange(operand) } else { Binding.AtomicLoad(operand) }
        body.record(id, Fact(result, present(binding), none))
        return present(ReceiverCall.Checked(result))
    }
    let atomic_sc: Scalar? = if atomic_method, let present(in_val) = input {
        if let present(sc) = value_scalar(context, mut body, in_val),
            (sc.is(Scalar.Bool) || (sc.integer_width() != 0u32 && sc.integer_width() <= 64u32)) {
            present(sc)
        } else {
            let atomic_prod = match in_val {
                ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
                ValueType.Store(tid) => store_product_id(context, store_unwrap_view(context, tid).0),
                _ => none
            }
            if let present(p) = atomic_prod,
                let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(sync_mod) = declared_module(context.sources, *core_root, b"sync".to_vec()),
                let present(atomic_mod) = declared_module(context.sources, sync_mod.index, b"atomic".to_vec()),
                p.module_index == atomic_mod.index {
                let pname = context.declarations[p.module_index].products[p.index].name.as_slice()
                if pname == b"AtomicBool" { present(Scalar.Bool) }
                else if pname == b"AtomicI8" { present(Scalar.I8) }
                else if pname == b"AtomicU8" { present(Scalar.U8) }
                else if pname == b"AtomicI16" { present(Scalar.I16) }
                else if pname == b"AtomicU16" { present(Scalar.U16) }
                else if pname == b"AtomicI32" { present(Scalar.I32) }
                else if pname == b"AtomicU32" { present(Scalar.U32) }
                else if pname == b"AtomicI64" { present(Scalar.I64) }
                else if pname == b"AtomicU64" { present(Scalar.U64) }
                else if pname == b"AtomicIsize" { present(Scalar.Isize) }
                else if pname == b"AtomicUsize" { present(Scalar.Usize) }
                else { none }
            } else { none }
        }
    } else { none }
    if let present(sc) = atomic_sc {
        let arg_count = arguments.children.end - arguments.children.begin
        let operand = ungroup(parsed, receiver_id)
        if let present(place) = placed.as_view() {
            if place.path.root.parameter {
                let _ = body.addressed_parameters.insert(place.path.root.index + 0usize)
            } else {
                let _ = body.addressed_locals.insert(place.path.root.index + 0usize)
            }
        } else if let present(rf) = checked_fact(body, operand) {
            match rf.binding {
                present(Binding.Local(slot)) => { let _ = body.addressed_locals.insert(slot + 0usize) },
                present(Binding.Parameter(idx)) => { let _ = body.addressed_parameters.insert(idx + 0usize) },
                _ => {}
            }
        }
        // Only a boolean atomic has a logical complement.
        if spelling == b"fetch_not" && !sc.is(Scalar.Bool) {
            throw CheckError(CheckPhase.Type, node(parsed, id).span, "invalid primitive operation or operand types")
        }
        if spelling == b"as_ptr" && arg_count == 0u32 {
            let pointer = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc))
            let result = present(ValueType.Store(context.types.store.thin_pointer_id(pointer)))
            body.record(id, Fact(result, present(Binding.Ext(55u8, 17u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"fetch_not" {
            if arg_count != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let order_id = child(parsed, arguments, 0u32)
            let order_val = try expression(context, mut body, order_id, reachable, false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            let result = if order_val.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 16u8, operand, order_id, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"load" {
            if arg_count != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let order_id = child(parsed, arguments, 0u32)
            let order_val = try expression(context, mut body, order_id, reachable, false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            if let present(of) = checked_fact(body, ungroup(parsed, order_id)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic load")
            }
            let result = if order_val.is_present() { present(ValueType.Concrete(sc)) } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 0u8, operand, order_id, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"store" || spelling == b"fetch_add" || spelling == b"fetch_sub" || spelling == b"swap" ||
            scalar_atomic_mask_op(spelling).is_present() {
            if arg_count != 2u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let val_id = child(parsed, arguments, 0u32)
            let order_id = child(parsed, arguments, 1u32)
            let val_actual = try expression(context, mut body, val_id, reachable, false, false, present(ValueType.Concrete(sc)))
            try require_value_type(context, mut body, val_actual, ValueType.Concrete(sc), node(parsed, val_id).span)
            let order_val = try expression(context, mut body, order_id, reachable && val_actual.is_present(), false, false, present(ValueType.AtomicOrdering))
            try require_value_type(context, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            if spelling == b"store", let present(of) = checked_fact(body, ungroup(parsed, order_id)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Acquire | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic store")
            }
            let op_flag: u8 = if spelling == b"store" { 1u8 }
                else if spelling == b"fetch_add" { 2u8 }
                else if spelling == b"fetch_sub" { 3u8 }
                else if let present(op) = scalar_atomic_mask_op(spelling) { op }
                else { 4u8 }
            let result = if val_actual.is_present() && order_val.is_present() {
                present(ValueType.Concrete(if op_flag == 1u8 { Scalar.Unit } else { sc }))
            } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, op_flag, operand, val_id, order_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"compare_exchange" || spelling == b"compare_exchange_weak" {
            if arg_count != 4u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            var completes = true
            for index in 0u32..4u32 {
                let arg_id = child(parsed, arguments, index)
                let arg_span = node(parsed, arg_id).span
                let expected = if index < 2u32 { ValueType.Concrete(sc) } else { ValueType.AtomicOrdering }
                let actual = try expression(context, mut body, arg_id, reachable && completes, false, false, present(expected))
                try require_type(context.types.store, mut body, actual, expected, arg_span)
                if index == 3u32, let present(of) = checked_fact(body, ungroup(parsed, arg_id)),
                    let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                    throw CheckError(CheckPhase.Type, arg_span, "invalid failure ordering for compare-exchange")
                }
                completes = completes && actual.is_present()
            }
            let result = if completes {
                let payload = EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc))
                present(ValueType.Outcome(OutcomeType(payload, payload)))
            } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 5u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    // `or_panic("message")` unwraps like `or_panic()`; the message only names the failure.
    if spelling == b"or_panic" && arguments.children.end - arguments.children.begin == 1u32 {
        let unwrap_payload: (ValueType, bool)? = match input {
            present(ValueType.Optional(payload)) =>
                present((ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload)), true)),
            present(ValueType.Outcome(outcome)) =>
                present((ValueType.from_data(context.types.store, context.types.store.effect_value_type(outcome.ok)), false)),
            present(ValueType.Store(tid)) => {
                let (inner_tid, _, _) = store_unwrap_view(context, tid)
                if let present(pay_tid) = context.types.store.optional_payload(inner_tid) {
                    present((store_value_type(context, pay_tid), true))
                } else if let present((ok_tid, _)) = context.types.store.outcome_parts(inner_tid) {
                    present((store_value_type(context, ok_tid), false))
                } else { none }
            },
            _ => none
        }
        if let present((unwrapped, is_optional)) = unwrap_payload {
            let message_id = child(parsed, arguments, 0u32)
            let message = try expression(context, mut body, message_id, reachable, false, false, none)
            let result = if message.is_present() { present(unwrapped) } else { none }
            let unwrap = if is_optional { Binding.OptionalUnwrap(receiver_id) } else { Binding.OutcomeUnwrap(receiver_id) }
            body.record(id, Fact(result, present(unwrap), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    if let present(ValueType.Optional(payload)) = input {
        if arguments.children.begin == arguments.children.end {
            if spelling == b"is_present" || spelling == b"is_none" {
                let result = present(ValueType.Concrete(Scalar.Bool))
                let rnode = node(parsed, ungroup(parsed, receiver_id))
                let check_bind = if rnode.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(pp) = payload,
                    !context.declarations[pp.module_index].products[pp.index].copyable,
                    let present(rf) = checked_fact(body, ungroup(parsed, receiver_id)),
                    let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
                    present(Binding.Ext(28u8, (spelling == b"is_present") as u8, child(parsed, rnode, 0u32), receiver_id, NodeId(member as u32)))
                } else {
                    // Testing the tag of an owned optional field reads it in place, as `read x.field` does.
                    if rnode.kind.is(NodeKind.Field) && value_is_owned(context, input) {
                        let _ = try expression(context, mut body, receiver_id, reachable, false, false, none, false, false, true)
                    }
                    present(Binding.OptionalCheck(receiver_id, spelling == b"is_present"))
                }
                body.record(id, Fact(result, check_bind, none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"clone" {
                if !value_is_owned(context, input) {
                    body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(input))
                }
                if let nylon_types.CopyPayload.Product(pp) = payload {
                    if let present(d) = context.declarations[pp.module_index].inherent_methods.get((0u8, pp.index, b"clone".to_vec())),
                        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                        let clone_fn = FunctionId(d.module_index, fi)
                        body.record(id, Fact(input, present(Binding.OptionalClone(receiver_id, clone_fn)), none))
                        return present(ReceiverCall.Checked(input))
                    } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                        context.libraries, pp, b"clone".to_vec(), false) {
                        body.product_demand = present(ProductDemand.GenericMethod(pp, b"clone".to_vec(), receiver_span))
                        throw unsupported_reason(receiver_span, CheckReason.GenericMethodDemand)
                    }
                }
            }
            if spelling == b"or_panic" {
                let result = present(ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload)))
                body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
                if let present(place) = placed.as_view() {
                    if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                }
                let result = present(ValueType.Optional(payload))
                body.record(id, Fact(result, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"as_view" || spelling == b"as_mut" {
                if spelling == b"as_mut" {
                    if let nylon_types.CopyPayload.ReadProduct(_) | nylon_types.CopyPayload.ReadEnumeration(_) = payload {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                    } else {
                        var cur = ungroup(parsed, receiver_id)
                        while node(parsed, cur).kind.is(NodeKind.Field) || node(parsed, cur).kind.is(NodeKind.Group) {
                            cur = child(parsed, node(parsed, cur), 0u32)
                        }
                        let cn = node(parsed, cur)
                        if cn.kind.is(NodeKind.Index) {
                            let lender = indexed_loan_base(parsed, cur)
                            if let present(cplace) = try checked_place(context, mut body, lender) {
                                try loan_place(mut body, cplace, base, lender, receiver_span, reachable, LoanMode.Exclusive, false)
                            }
                        } else if !cn.kind.is(NodeKind.Unary) {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                    }
                }
                let view = if spelling == b"as_view" && context.owns_value(input), let nylon_types.CopyPayload.Product(product) = payload {
                    present(product)
                } else { none }
                let rnode = node(parsed, ungroup(parsed, receiver_id))
                // An owned optional enum in a list element is viewed in place.
                let enum_view = if spelling == b"as_view" && context.owns_value(input),
                    let nylon_types.CopyPayload.Enumeration(enumeration) = payload,
                    rnode.kind.is(NodeKind.Index) { present(enumeration) } else { none }
                let result = present(ValueType.Optional(if let present(product) = view {
                    nylon_types.CopyPayload.ReadProduct(product)
                } else if let present(enumeration) = enum_view {
                    nylon_types.CopyPayload.ReadEnumeration(enumeration)
                } else { payload }))
                let bind = if enum_view.is_present() {
                    present(Binding.Ext(27u8, 1u8, ungroup(parsed, receiver_id), NodeId(0u32), NodeId(0u32)))
                } else if rnode.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(_) = payload,
                    let present(rf) = checked_fact(body, ungroup(parsed, receiver_id)),
                    let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
                    present(Binding.OptionalFieldCell(member, child(parsed, rnode, 0u32), receiver_id))
                } else if rnode.kind.is(NodeKind.Index),
                    let nylon_types.CopyPayload.Product(_) = payload {
                    present(Binding.Ext(27u8, 0u8, ungroup(parsed, receiver_id), NodeId(0u32), NodeId(0u32)))
                } else if view.is_present() {
                    present(Binding.Ext(15u8, 5u8, receiver_id, NodeId(0u32), NodeId(0u32)))
                } else {
                    present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32)))
                }
                body.record(id, Fact(result, bind, none))
                return present(ReceiverCall.Checked(result))
            }
        }
        if spelling == b"or" && arguments.children.end - arguments.children.begin == 1u32 {
            let expected_val = ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload))
            let default_id = child(parsed, arguments, 0u32)
            let arg = try expression(context, mut body, default_id, reachable, false, false, present(expected_val))
            try require_value_type(context, mut body, arg, expected_val, node(parsed, default_id).span)
            let result = if arg.is_present() { present(expected_val) } else { none }
            body.record(id, Fact(result, present(Binding.OptionalOr(receiver_id, default_id)), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    if let present(ValueType.Store(tid)) = input {
        let (inner_tid, is_view, is_mut_view) = store_unwrap_view(context, tid)
        if let present(pay_tid) = context.types.store.optional_payload(inner_tid) {
            let pay_val = store_value_type(context, pay_tid)
            if arguments.children.begin == arguments.children.end {
                if spelling == b"is_present" || spelling == b"is_none" {
                    let result = present(ValueType.Concrete(Scalar.Bool))
                    body.record(id, Fact(result, present(Binding.OptionalCheck(receiver_id, spelling == b"is_present")), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"clone" {
                    if !value_is_owned(context, present(ValueType.Store(inner_tid))) {
                        let res = present(ValueType.Store(inner_tid))
                        body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                        return present(ReceiverCall.Checked(res))
                    }
                    if let present(pp) = store_product_id(context, pay_tid) {
                        if let present(d) = context.declarations[pp.module_index].inherent_methods.get((0u8, pp.index, b"clone".to_vec())),
                            let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                            let clone_fn = FunctionId(d.module_index, fi)
                            let res = present(ValueType.Store(inner_tid))
                            body.record(id, Fact(res, present(Binding.OptionalClone(receiver_id, clone_fn)), none))
                            return present(ReceiverCall.Checked(res))
                        } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                            context.libraries, pp, b"clone".to_vec(), false) {
                            body.product_demand = present(ProductDemand.GenericMethod(pp, b"clone".to_vec(), receiver_span))
                            throw unsupported_reason(receiver_span, CheckReason.GenericMethodDemand)
                        }
                    }
                }
                if spelling == b"or_panic" {
                    let result = present(pay_val)
                    body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
                    if is_view && !is_mut_view {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    if let present(place) = placed.as_view() {
                        if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                        try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                    }
                    let result = present(ValueType.Store(inner_tid))
                    body.record(id, Fact(result, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"as_view" || spelling == b"as_mut" {
                    if spelling == b"as_mut" {
                        if is_view && !is_mut_view {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                        if let present(place) = placed.as_view() {
                            try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                        }
                    }
                    let result = present(ValueType.Store(inner_tid))
                    body.record(id, Fact(result, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(result))
                }
            }
            if spelling == b"or" && arguments.children.end - arguments.children.begin == 1u32 {
                let default_id = child(parsed, arguments, 0u32)
                let arg = try expression(context, mut body, default_id, reachable, false, false, present(pay_val))
                try require_value_type(context, mut body, arg, pay_val, node(parsed, default_id).span)
                let result = if arg.is_present() { present(pay_val) } else { none }
                body.record(id, Fact(result, present(Binding.OptionalOr(receiver_id, default_id)), none))
                return present(ReceiverCall.Checked(result))
            }
        } else if let present((ok_tid, _)) = context.types.store.outcome_parts(inner_tid),
            arguments.children.begin == arguments.children.end {
            if spelling == b"or_panic" {
                let result = present(store_value_type(context, ok_tid))
                body.record(id, Fact(result, present(Binding.OutcomeUnwrap(receiver_id)), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"is_success" || spelling == b"is_failure" {
                let result = present(ValueType.Concrete(Scalar.Bool))
                body.record(id, Fact(result, present(Binding.OutcomeCheck(receiver_id, spelling == b"is_success")), none))
                return present(ReceiverCall.Checked(result))
            }
        }
    }
    if let present(ValueType.ByteSlicePointer(bsp_acc)) = input,
        arguments.children.begin == arguments.children.end {
        if spelling == b"is_present" || spelling == b"is_none" {
            let result = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(result, present(Binding.OptionalCheck(receiver_id, spelling == b"is_present")), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"or_panic" {
            let result = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
            body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
            if let present(place) = placed.as_view() {
                if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
            }
            body.record(id, Fact(input, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(input))
        }
        if spelling == b"as_view" || spelling == b"as_mut" {
            if spelling == b"as_mut" {
                if let PointerAccess.Read = bsp_acc {
                    throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                }
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                }
            }
            body.record(id, Fact(input, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(input))
        }
    }
    if let present(ValueType.Outcome(outcome)) = input,
        arguments.children.begin == arguments.children.end {
        if spelling == b"or_panic" {
            let result = present(ValueType.from_data(context.types.store, context.types.store.effect_value_type(outcome.ok)))
            body.record(id, Fact(result, present(Binding.OutcomeUnwrap(receiver_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"is_success" || spelling == b"is_failure" {
            let result = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(result, present(Binding.OutcomeCheck(receiver_id, spelling == b"is_success")), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    none
}
