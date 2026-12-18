import nylon_syntax.{ NodeId, SyntaxNode }
import nylon_types.{ Pointee, PointerAccess, Scalar }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Body, Fact, IntegerMethod, ValueType, child, expression, node, unsupported_reason }
import super.super.store_support.{ require_value_type, store_deref_info, store_enum_id, store_product_id, store_scalar, value_is_non_scalar, value_scalar }
import super.{ ReceiverCall }
import alloc.vec.{ List }
import core.text.{ Text }
import nylon_syntax.{ NodeKind }
import nylon_types.{ DataType, ProductId, SliceBacking, SliceElement }
import super.super.super.{ FunctionId, GenericArgument, InherentOwner, MutArgument, NominalType, ProductDemand, check_pointer_method, declared_module, dependent_product_instance, enumeration, has_generic_extension_member, inherent_method_declaration, loan_place, name, place_argument, pointer_method, require_call_safety, require_type, specialize_typed_call, tuple_key_from_values }
import super.super.super.resolution.intrinsics.{ pointer_pointee, require_pointer_value_type }
import super.super.loans.{ LoanMode }
import super.super.places.{ safe_view_operand }
import super.super.store_support.{ is_mutable_slice_value, slice_element_to_pointee, store_index_info, store_is_bytes, store_is_text, store_unwrap_view, store_value_type, value_is_owned }
import super.super.super.interface_solving.{ interfaces }
import super.deref_support.{ opens_block, typed_witness_method_any }
import super.scalar_receivers.{ check_float_receiver, check_scalar_receiver }
import super.sort_calls.{ can_inline_sort_closure, check_partition_call, check_sort_call }
import super.structural_receivers.{ generic_slice_target, pointer_distance_call, slice_receiver_element }


pub parent fn check_non_nominal_receiver<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, member: SyntaxNode,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, reachable: bool, integer_method: IntegerMethod?,
    empty: bool, view_measure: bool, integer_bytes: bool): ReceiverCall throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
    if !body.required_constant, let present(method) = try pointer_method(context, body, callee, path) {
        let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
        body.record(id, Fact(result, present(method), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && (spelling == b"split_at" || spelling == b"split_at_mut") &&
        arguments.children.end - arguments.children.begin == 1u32,
        let present(actual) = input,
        (actual.is_bytes() || actual.is_text() ||
            (if let ValueType.Array(a) = actual { a.element.is(Scalar.U8) } else { false }) ||
            (if let ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) | ValueType.ByteArray(_) = actual { true } else { false }) ||
            (if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || store_is_text(context, inner) ||
                (if let present((elem_tid, _)) = context.types.store.array_parts(inner) {
                    if let present(Scalar.U8) = store_scalar(elem_tid) { true } else { false }
                } else { false })
            } else { false })) {
        let mid_id = child(parsed, arguments, 0u32)
        let mid_v = try expression(context, mut body, mid_id, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
        try require_type(context.types.store, mut body, mid_v, ValueType.Concrete(Scalar.Usize), node(parsed, mid_id).span)
        let is_mut = spelling == b"split_at_mut"
        let is_arr = match actual {
            ValueType.Array(_) => true,
            ValueType.Store(tid) => context.types.store.is_array(store_unwrap_view(context, tid).0),
            _ => false
        }
        let is_txt = match actual {
            ValueType.Store(tid) => store_is_text(context, store_unwrap_view(context, tid).0),
            _ => actual.is_text()
        }
        if is_mut && is_arr, let present(place) = placed.as_view() {
            try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        }
        let split_flags: u8 = if is_mut && is_arr && placed.is_present() { 2u8 } else { is_mut as u8 }
        let comp = if is_mut { ValueType.ByteSlicePointer(PointerAccess.Mut) } else if is_txt { ValueType.Text(SliceBacking.Static) } else { ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) }
        if let present(key) = tuple_key_from_values(context.types.store, [comp, comp]),
            let present(tuple_id) = context.tuples.get(key) {
            let res = present(ValueType.Product(*tuple_id))
            let raw_ptr_recv = if let ValueType.ByteSlicePointer(_) = actual { true } else { false }
            if !raw_ptr_recv || (try safe_view_operand(context, body, receiver_id)) {
                let _ = body.safe_view_nodes.insert(id.index + 0u32)
            }
            body.record(id, Fact(res, present(Binding.Ext(33u8, split_flags, receiver_id, mid_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id, alloc.vec.from_array([comp, comp]), item.span))
        throw unsupported_reason(item.span, CheckReason.TupleDemand)
    }
    if !body.required_constant && spelling == b"bytes" && arguments.children.begin == arguments.children.end,
        let present(actual) = input,
        (actual.is_bytes() || (if let ValueType.Store(tid) = actual { store_is_bytes(context, store_unwrap_view(context, tid).0) } else { false })) {
        body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(input)
    }
    if !body.required_constant && spelling == b"clone" && arguments.children.begin == arguments.children.end,
        let present(actual) = input, !value_is_owned(context, input) {
        body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(input)
    }
    if !body.required_constant && spelling == b"as_path",
        let present(actual) = input,
        (actual.is_text() || actual.is_bytes() ||
            (if let ValueType.ByteSlicePointer(_) = actual { true } else { false }) ||
            (if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_text(context, inner) || store_is_bytes(context, inner)
            } else { false })),
        arguments.children.begin == arguments.children.end,
        let present(std_root) = context.libraries.get(b"std".to_vec()),
        let present(path_mod) = declared_module(context.sources, *std_root, b"path".to_vec()) {
        let is_txt = if let ValueType.Store(tid) = actual { store_is_text(context, store_unwrap_view(context, tid).0) } else { actual.is_text() }
        let fn_name = if is_txt { b"path_from_text".to_vec() } else { b"path".to_vec() }
        if let present(fd) = context.declarations[path_mod.index].names.get(fn_name),
            let present(fi) = context.declarations[path_mod.index].definition_ids[*fd] {
            let target = FunctionId(path_mod.index, fi)
            let sig = read context.declarations[path_mod.index].functions[fi]
            let result = present(ValueType.from_result(context.types.store, sig.result))
            body.record(id, Fact(result, present(Binding.ValueReceiverCall(target)), none))
            return ReceiverCall.Checked(result)
        }
    }
    if !body.required_constant && spelling == b"as_bytes",
        let present(actual) = input,
        (actual.is_text() || (if let ValueType.Store(tid) = actual { store_is_text(context, store_unwrap_view(context, tid).0) } else { false })) {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, item.span, "Text.as_bytes takes no arguments")
        }
        let result = if let ValueType.Store(_) = actual {
            present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
        } else {
            let backing = actual.text_backing().or_panic()
            present(ValueType.TrackedSlice(SliceElement.Byte, backing))
        }
        body.record(id, Fact(result, present(Binding.TextBytes(receiver_id)), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && spelling == b"to_vec",
        let present(actual) = input, arguments.children.begin == arguments.children.end {
        let elem_arg = if actual.is_bytes() { present(GenericArgument.Store(nylon_types.store.records.TypeId.u8())) }
            else if let present((se, _)) = actual.slice() {
                if let SliceElement.Optional(cp) = se {
                    if let present(dt) = context.types.store.find_optional_data(cp) { present(GenericArgument.Store(dt.id())) } else { none }
                } else if let present(pt) = slice_element_to_pointee(se),
                    let present(id) = context.types.store.find_identity_named(pt) {
                    present(GenericArgument.Store(id.id()))
                } else { none }
            } else if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                if store_is_bytes(context, inner) { present(GenericArgument.Store(nylon_types.store.records.TypeId.u8())) }
                else if let present((elem_tid, _, _)) = store_index_info(context, inner) {
                    present(GenericArgument.Store(elem_tid))
                } else { none }
            } else { none }
        // Owned elements are cloned one by one through the element's own clone method.
        var owned_element = false
        var clone_fn: FunctionId? = none
        let owned_elem_prod: ProductId? = if let present((SliceElement.Product(p), _)) = actual.slice(),
            context.owns_value(present(ValueType.Product(p))) { present(p) }
            else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0),
                let present(p) = store_product_id(context, elem_tid),
                !context.types.store.is_copy(elem_tid) { present(p) }
            else { none }
        if let present(p) = owned_elem_prod {
            owned_element = true
            if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, b"clone".to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                clone_fn = present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, p, b"clone".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(p, b"clone".to_vec(), callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            }
        }
        if let present(arg) = elem_arg, !owned_element || clone_fn.is_present(),
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
            let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
            let present(found_list) = context.declarations[vec_mod.index].type_names.get(b"List".to_vec()),
            let NominalType.Product(list_origin) = *found_list {
            let present(list_inst) = dependent_product_instance(context.declarations, list_origin, arg) else {
                body.product_demand = present(ProductDemand.UnaryDefault(list_origin, arg, callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericApplicationDemand)
            }
            let init_binding = if let present(push_d) = context.declarations[list_inst.module_index].inherent_methods.get((0u8, list_inst.index, b"push".to_vec())),
                let present(push_idx) = context.declarations[push_d.module_index].definition_ids[push_d.index] {
                let push_fn = FunctionId(push_d.module_index, push_idx)
                if let present(clone) = clone_fn { present(Binding.ClonedToVec(push_fn, clone, receiver_id)) }
                else { present(Binding.ToVec(push_fn, receiver_id)) }
            } else {
                body.product_demand = present(ProductDemand.GenericMethod(list_inst, b"push".to_vec(), callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            }
            let result = present(ValueType.Product(list_inst))
            body.record(id, Fact(result, init_binding, none))
            return ReceiverCall.Checked(result)
        }
    }
    if !body.required_constant && spelling == b"hash" && arguments.children.end - arguments.children.begin == 1u32,
        let present(actual) = input,
        actual.is_bytes() || actual.is_text() || actual.slice().is_present() ||
        (match actual {
            ValueType.Concrete(_) | ValueType.Integer(_) | ValueType.Enumeration(_) => true,
            ValueType.Store(tid) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || store_is_text(context, inner) ||
                    store_index_info(context, inner).is_present() ||
                    store_scalar(inner).is_present() || store_enum_id(context, inner).is_present()
            },
            _ => false
        }) {
        let a0 = child(parsed, arguments, 0u32)
        let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 }
        let h_vt = try place_argument(context, mut body, a0, reachable, false)
        let h_prod_opt = match h_vt {
            present(ValueType.Product(p)) => present(p),
            present(ValueType.ReadProduct(p)) => present(p),
            present(ValueType.Store(tid)) => store_product_id(context, store_unwrap_view(context, tid).0),
            _ => none
        }
        if let present(h_prod) = h_prod_opt {
            // Compound values (bytes, text, slices, enums) go through `write(bytes)`;
            // a scalar calls the writer of its own width, as its library impl does.
            let is_compound = actual.is_bytes() || actual.is_text() || actual.slice().is_present() ||
                (match actual {
                    ValueType.Enumeration(_) => true,
                    ValueType.Store(tid) => {
                        let (inner, _, _) = store_unwrap_view(context, tid)
                        store_is_bytes(context, inner) || store_is_text(context, inner) ||
                            store_index_info(context, inner).is_present() || store_enum_id(context, inner).is_present()
                    },
                    _ => false
                })
            let wname = if is_compound { b"write".to_vec() }
                else {
                    let sc = value_scalar(context, mut body, actual).or(Scalar.I32)
                    match sc {
                        Scalar.U8 | Scalar.Bool => b"write_u8".to_vec(),
                        Scalar.U16 => b"write_u16".to_vec(),
                        Scalar.U32 | Scalar.Char => b"write_u32".to_vec(),
                        Scalar.U64 => b"write_u64".to_vec(),
                        Scalar.U128 => b"write_u128".to_vec(),
                        Scalar.Usize => b"write_usize".to_vec(),
                        Scalar.I8 => b"write_i8".to_vec(),
                        Scalar.I16 => b"write_i16".to_vec(),
                        Scalar.I32 => b"write_i32".to_vec(),
                        Scalar.I64 => b"write_i64".to_vec(),
                        Scalar.I128 => b"write_i128".to_vec(),
                        Scalar.Isize => b"write_isize".to_vec(),
                        _ => b"write_u64".to_vec()
                    }
                }
            let hash_mod = if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(hm) = declared_module(context.sources, *core_root, b"hash".to_vec()) { present(hm.index) } else { none }
            let wf = if let present(d) = context.declarations[h_prod.module_index].inherent_methods.get((0u8, h_prod.index, wname.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[context.owner.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else if let present(hmi) = hash_mod,
                let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[hmi].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[h_prod.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else { none }
            if let present(target_fn) = wf {
                let res = present(ValueType.Concrete(Scalar.Unit))
                body.record(id, Fact(res, present(Binding.HashWrite(target_fn, receiver_id, a0_inner)), none))
                return ReceiverCall.Checked(res)
            }
        }
    }
    if !body.required_constant, let present(actual) = input,
        actual.is_bytes() || actual.is_text() || actual.slice_element(context.types.store).is_present() ||
        (if let ValueType.Array(_) | ValueType.ByteSlicePointer(_) = actual { true } else { false }) ||
        (if let ValueType.Store(tid) = actual {
            let (inner, _, _) = store_unwrap_view(context, tid)
            store_is_bytes(context, inner) || store_is_text(context, inner) || store_index_info(context, inner).is_present()
        } else { false }) {
        let actual_is_text = if let ValueType.Store(tid) = actual {
            store_is_text(context, store_unwrap_view(context, tid).0)
        } else { actual.is_text() }
        let actual_is_bytes = if let ValueType.Store(tid) = actual {
            store_is_bytes(context, store_unwrap_view(context, tid).0)
        } else { actual.is_bytes() }
        if (spelling == b"as_ptr" || spelling == b"as_mut_ptr") && arguments.children.begin == arguments.children.end {
            let acc = if spelling == b"as_mut_ptr" { PointerAccess.Mut } else { PointerAccess.Read }
            if spelling == b"as_mut_ptr" {
                let mut_ok = match actual {
                    ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut) => true,
                    ValueType.Array(_) => if let present(place) = placed.as_view() {
                        place.target.writable && !place.read_only
                    } else { false },
                    ValueType.TrackedSlice(_, _) => is_mutable_slice_value(context, body, receiver_id, actual),
                    ValueType.Store(tid) => {
                        if let present((_, _, is_mut)) = store_index_info(context, tid) {
                            if is_mut { true }
                            else if context.types.store.is_array(tid), let present(place) = placed.as_view() {
                                place.target.writable && !place.read_only
                            } else { false }
                        } else { false }
                    },
                    _ => false
                }
                if !mut_ok {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "as_mut_ptr requires a mutable receiver")
                }
            }
            let pt = if let present((se, _)) = actual.slice() {
                match se {
                    SliceElement.Byte => Pointee.Scalar(Scalar.U8),
                    SliceElement.Scalar(s) => Pointee.Scalar(s),
                    SliceElement.Product(p) => Pointee.Product(p),
                    SliceElement.Enumeration(e) => Pointee.Enumeration(e),
                    SliceElement.Optional(cp) => Pointee.from_optional(cp),
                    SliceElement.Store(id) => Pointee.Store(id),
                    SliceElement.Text => { throw unsupported_reason(callee.span, CheckReason.UnsupportedSliceElement) }
                }
            } else if let ValueType.Array(a) = actual { Pointee.Scalar(a.element) }
            else if actual_is_text || actual_is_bytes ||
                (if let ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) = actual { true } else { false }) {
                Pointee.Scalar(Scalar.U8)
            } else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                if let present(s) = store_scalar(elem_tid) { Pointee.Scalar(s) }
                else if let present(p) = store_product_id(context, elem_tid) { Pointee.Product(p) }
                else if let present(e) = store_enum_id(context, elem_tid) { Pointee.Enumeration(e) }
                else { Pointee.Store(elem_tid) }
            } else { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape) }
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt))))
            body.record(id, Fact(res, present(Binding.Ext(18u8, 2u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"as_bytes" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"as_slice" && arguments.children.begin == arguments.children.end {
            let res = match actual {
                ValueType.ByteArray(_) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)),
                ValueType.Array(a) => if a.element.is(Scalar.U8) { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) } else { present(actual) },
                ValueType.Store(tid) => {
                    if let present((elem_tid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0),
                        let present(Scalar.U8) = store_scalar(elem_tid) {
                        present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static))
                    } else { present(actual) }
                },
                _ => present(actual)
            }
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (spelling == b"starts_with" || spelling == b"ends_with" || spelling == b"contains" ||
            spelling == b"find" || spelling == b"rfind") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let is_contains = spelling == b"contains"
            let av = if is_contains {
                try expression(context, mut body, arg0, reachable, !actual_is_text, false, none, false, false, false, true)
            } else {
                try expression(context, mut body, arg0, reachable, !actual_is_text)
            }
            let arg_span = node(parsed, arg0).span
            let is_byte_recv = actual_is_bytes ||
                (match actual {
                    ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                    ValueType.Array(a) => a.element.is(Scalar.U8),
                    ValueType.Store(tid) => if let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0),
                        let present(Scalar.U8) = store_scalar(elem_tid) { true } else { false },
                    _ => false
                })
            if let present(arg_vt) = av {
                if actual_is_text {
                    let arg_is_txt = if let ValueType.Store(atid) = arg_vt { store_is_text(context, store_unwrap_view(context, atid).0) } else { arg_vt.is_text() }
                    let arg_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, arg_vt) { true } else { false }
                    if !arg_is_txt && !arg_is_char {
                        throw CheckError(CheckPhase.Type, arg_span, "text search operand must be Text or char")
                    }
                } else if is_byte_recv {
                    let byte_slice_arg = arg_vt.is_bytes() ||
                        (match arg_vt {
                            ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                            ValueType.Array(a) => a.element.is(Scalar.U8),
                            ValueType.Store(atid) => {
                                let (ainner, _, _) = store_unwrap_view(context, atid)
                                store_is_bytes(context, ainner) ||
                                (if let present((ae, _, _)) = store_index_info(context, ainner),
                                    let present(Scalar.U8) = store_scalar(ae) { true } else { false })
                            },
                            _ => false
                        })
                    if !byte_slice_arg {
                        try require_value_type(context, mut body, av, ValueType.Concrete(Scalar.U8), arg_span)
                    }
                } else if let present((se, _)) = actual.slice() {
                    let elem_vt = ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() { se.is(arg_se) }
                        else if let ValueType.Array(a) = arg_vt { context.types.store.slice_element_value_type(se).is_scalar(a.element) }
                        else if let ValueType.Store(atid) = arg_vt,
                            let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0) {
                            if let success(_) = capture require_value_type(context, mut body, present(store_value_type(context, ae)), elem_vt, arg_span) { true } else { false }
                        } else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else if let ValueType.Array(recv_arr) = actual {
                    let elem_vt = ValueType.Concrete(recv_arr.element)
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() { context.types.store.slice_element_value_type(arg_se).is_scalar(recv_arr.element) }
                        else if let ValueType.Array(a) = arg_vt { a.element.is(recv_arr.element) }
                        else if let ValueType.Store(atid) = arg_vt,
                            let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0),
                            let present(sc) = store_scalar(ae) { sc.is(recv_arr.element) }
                        else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else if let ValueType.Store(tid) = actual,
                    let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                    let elem_vt = store_value_type(context, elem_tid)
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() {
                        if let success(_) = capture require_value_type(context, mut body, present(ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(arg_se))), elem_vt, arg_span) { true } else { false }
                    } else if let ValueType.Array(a) = arg_vt {
                        if let success(_) = capture require_value_type(context, mut body, present(ValueType.Concrete(a.element)), elem_vt, arg_span) { true } else { false }
                    } else if let ValueType.Store(atid) = arg_vt,
                        let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0) {
                        if let success(_) = capture require_value_type(context, mut body, present(store_value_type(context, ae)), elem_vt, arg_span) { true } else { false }
                    } else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else {
                    throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverMethod)
                }
            }
            if spelling == b"find" || spelling == b"rfind" {
                let res = if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(Scalar.Usize))) } else { none }
                let f_flag = if spelling == b"find" { 3u8 } else { 5u8 }
                body.record(id, Fact(res, present(Binding.Ext(34u8, f_flag, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
            let flags = if spelling == b"starts_with" { 0u8 } else if spelling == b"ends_with" { 1u8 } else { 2u8 }
            let res = if av.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(34u8, flags, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"strip_prefix" && (actual_is_text || actual_is_bytes) && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, !actual_is_text)
            let arg_span = node(parsed, arg0).span
            let res = if actual_is_text {
                if let present(arg_vt) = av {
                    let arg_is_txt = if let ValueType.Store(atid) = arg_vt { store_is_text(context, store_unwrap_view(context, atid).0) } else { arg_vt.is_text() }
                    let arg_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, arg_vt) { true } else { false }
                    if !arg_is_txt && !arg_is_char {
                        throw CheckError(CheckPhase.Type, arg_span, "text strip_prefix requires a Text or char prefix")
                    }
                }
                if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Text)) } else { none }
            } else {
                if let present(arg_vt) = av {
                    let bytes_ok = arg_vt.is_bytes() ||
                        (match arg_vt {
                            ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                            ValueType.Array(a) => a.element.is(Scalar.U8),
                            ValueType.Store(atid) => {
                                let (ainner, _, _) = store_unwrap_view(context, atid)
                                store_is_bytes(context, ainner) ||
                                (if let present((ae, _, _)) = store_index_info(context, ainner),
                                    let present(Scalar.U8) = store_scalar(ae) { true } else { false })
                            },
                            _ => false
                        })
                    if !bytes_ok {
                        throw CheckError(CheckPhase.Type, arg_span, "byte slice strip_prefix requires a byte slice prefix")
                    }
                }
                if av.is_present() { present(ValueType.ByteSlicePointer(PointerAccess.Read)) } else { none }
            }
            body.record(id, Fact(res, present(Binding.Ext(34u8, 4u8, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"copy_from_slice" && arguments.children.end - arguments.children.begin == 1u32 {
            let dest_elem: ValueType = match actual {
                ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut) => ValueType.Concrete(Scalar.U8),
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => {
                    let present(place) = placed.as_view() else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.Concrete(Scalar.U8)
                },
                ValueType.Array(a) => {
                    let present(place) = placed.as_view() else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.Concrete(a.element)
                },
                ValueType.TrackedSlice(se, _) => {
                    if let SliceElement.Text = se {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if let SliceElement.Byte = se {
                        let present(place) = placed.as_view() else {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                        if !place.target.writable || place.read_only {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                    } else if let present(place) = placed.as_view(), place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))
                },
                ValueType.Store(tid) => {
                    let present((elem_tid, _, is_mut)) = store_index_info(context, tid) else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !is_mut {
                        let present(place) = placed.as_view() else {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                        if !place.target.writable || place.read_only {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                    }
                    store_value_type(context, elem_tid)
                },
                _ => throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
            }
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, true)
            if let present(src_vt) = av {
                let arg_span = node(parsed, arg0).span
                if let present(src_elem) = src_vt.slice_element(context.types.store) {
                    try require_value_type(context, mut body, present(src_elem), dest_elem, arg_span)
                } else if let ValueType.Array(sa) = src_vt {
                    try require_value_type(context, mut body, present(ValueType.Concrete(sa.element)), dest_elem, arg_span)
                } else if let ValueType.ByteSlicePointer(_) = src_vt {
                    try require_value_type(context, mut body, present(ValueType.Concrete(Scalar.U8)), dest_elem, arg_span)
                } else if let ValueType.Store(stid) = src_vt,
                    let present((se_tid, _, _)) = store_index_info(context, store_unwrap_view(context, stid).0) {
                    try require_value_type(context, mut body, present(store_value_type(context, se_tid)), dest_elem, arg_span)
                } else {
                    throw CheckError(CheckPhase.Type, arg_span, "copy_from_slice source must be a slice or array with matching element type")
                }
            }
            let res = if av.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"trim_matches" && actual_is_text && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(Scalar.Char)))
            try require_value_type(context, mut body, av, ValueType.Concrete(Scalar.Char), node(parsed, arg0).span)
            let res = if av.is_present() { present(ValueType.Text(SliceBacking.Anonymous)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(38u8, 0u8, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"cmp" && (actual_is_text || actual_is_bytes) && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, !actual_is_text)
            if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
                let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
                let NominalType.Enumeration(ord_id) = *found {
                let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
                body.record(id, Fact(res, present(Binding.Ext(37u8, 1u8, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if spelling == b"next", let ValueType.TrackedSlice(SliceElement.Text, _) = actual {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let res = present(ValueType.Optional(nylon_types.CopyPayload.Text))
            body.record(id, Fact(res, present(Binding.TextIterNext(receiver_id)), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"windows",
            (match actual {
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, _) => true,
                ValueType.Store(tid) => store_is_bytes(context, store_unwrap_view(context, tid).0),
                _ => false
            }) {
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let width = child(parsed, arguments, 0u32)
            let expected = ValueType.Concrete(Scalar.Usize)
            let found = try expression(context, mut body, width, reachable, false, false, present(expected))
            try require_value_type(context, mut body, found, expected, node(parsed, width).span)
            let res = if found.is_present() { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) } else { none }
            body.record(id, Fact(res, present(Binding.ByteWindows(receiver_id, width)), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"chars" && actual_is_text {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let res = present(ValueType.Text(SliceBacking.Anonymous))
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if actual_is_text && (spelling == b"split" || spelling == b"lines" || spelling == b"split_ascii_whitespace"),
            let present(core) = context.libraries.get(b"core".to_vec()),
            let present(text_module) = declared_module(context.sources, *core, b"text".to_vec()),
            let present(nominal) = context.declarations[text_module.index].type_names.get(b"TextParts".to_vec()),
            let NominalType.Product(parts) = *nominal {
            let splitting = spelling == b"split"
            let count = if splitting { 1u32 } else { 0u32 }
            if arguments.children.end - arguments.children.begin != count {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let mut_kind = if splitting { 0u8 } else if spelling == b"lines" { 2u8 } else { 1u8 }
            let arg = if splitting { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
            var backing = if let ValueType.Text(SliceBacking.Static) = actual { SliceBacking.Static } else if let ValueType.Text(SliceBacking.Parameter(i)) = actual { SliceBacking.Parameter(i) } else { SliceBacking.Anonymous }
            if splitting {
                let input = try expression(context, mut body, arg, reachable)
                let present(value) = input else { return ReceiverCall.Checked(none) }
                let val_is_txt = if let ValueType.Store(vtid) = value { store_is_text(context, store_unwrap_view(context, vtid).0) } else { value.is_text() }
                let val_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, value) { true } else { false }
                if val_is_txt {
                    let actual_backing = if let ValueType.Text(SliceBacking.Static) = value { SliceBacking.Static }
                        else if let ValueType.Text(SliceBacking.Parameter(i)) = value { SliceBacking.Parameter(i) } else { SliceBacking.Anonymous }
                    let present(common) = backing.common(actual_backing) else { throw unsupported_reason(item.span, CheckReason.UnsupportedSliceElement) }
                    backing = common
                } else if !val_is_char {
                    throw CheckError(CheckPhase.Type, node(parsed, arg).span, "split pattern must be Text or char")
                }
            }
            let result = present(ValueType.RegionProduct(parts, backing))
            body.record(id, Fact(result, present(Binding.TextSplit(mut_kind, receiver_id, arg)), none))
            return ReceiverCall.Checked(result)
        }
        if spelling == b"split_once" && actual_is_text {
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable)
            if let present(v) = av {
                let v_is_txt = if let ValueType.Store(vtid) = v { store_is_text(context, store_unwrap_view(context, vtid).0) } else { v.is_text() }
                let v_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, v) { true } else { false }
                if !v_is_txt && !v_is_char {
                    throw CheckError(CheckPhase.Type, node(parsed, arg0).span, "split pattern must be Text or char")
                }
            }
            let comp = ValueType.Text(SliceBacking.Static)
            let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [comp, comp]),
                let present(tid) = context.tuples.get(key) {
                *tid
            } else {
                body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                    alloc.vec.from_array([comp, comp]), item.span))
                throw unsupported_reason(item.span, CheckReason.TupleDemand)
            }
            let res = if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Product(tuple_id))) } else { none }
            body.record(id, Fact(res, present(Binding.TextSplit(3u8, receiver_id, arg0)), none))
            return ReceiverCall.Checked(res)
        }
        // Only a direct `for x in xs.iter() {` walks the slice itself; a bound or chained iterator
        // (`xs.iter().rev()`, `var it = xs.iter()`) is the library's `SliceIter`.
        if spelling == b"iter" && opens_block(bytes, item.span) {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            body.record(id, Fact(present(actual), none, none))
            return ReceiverCall.Checked(present(actual))
        }
        if spelling == b"is_ascii" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"partition_point" {
            if let present((element, _)) = actual.slice() {
                return try check_partition_call(context, mut body, id, arguments, element, none, reachable)
            } else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                let se = if let present(s) = store_scalar(elem_tid) {
                    if s.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(s) }
                } else if let present(p) = store_product_id(context, elem_tid) { SliceElement.Product(p) }
                else if let present(e) = store_enum_id(context, elem_tid) { SliceElement.Enumeration(e) }
                else { SliceElement.Store(elem_tid) }
                return try check_partition_call(context, mut body, id, arguments, se, none, reachable)
            }
        }
        if (spelling == b"sort_by" || spelling == b"sort_unstable_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key") && arguments.children.end - arguments.children.begin == 1u32 &&
            can_inline_sort_closure(context, child(parsed, arguments, 0u32), spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key") {
            let is_mut_slice = is_mutable_slice_value(context, body, receiver_id, actual)
            if !is_mut_slice {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "sort requires a mutable slice")
            }
            let known_elem: Pointee? = match actual {
                ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => present(Pointee.Scalar(Scalar.U8)),
                ValueType.Store(tid) => {
                    let dt = DataType.Store(tid)
                    if context.types.store.mutable_bytes_of(dt).is_present() || context.types.store.byte_slice_pointer_of(dt).is_present() {
                        present(Pointee.Scalar(Scalar.U8))
                    } else if let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                        if let present(s) = store_scalar(elem_tid) { present(Pointee.Scalar(s)) }
                        else if let present(p) = store_product_id(context, elem_tid) { present(Pointee.Product(p)) }
                        else if let present(e) = store_enum_id(context, elem_tid) { present(Pointee.Enumeration(e)) }
                        else { present(Pointee.Store(elem_tid)) }
                    } else { none }
                },
                _ => if let present((se, _)) = actual.slice() {
                    match se {
                        SliceElement.Byte => present(Pointee.Scalar(Scalar.U8)),
                        SliceElement.Scalar(s) => present(Pointee.Scalar(s)),
                        SliceElement.Product(p) => present(Pointee.Product(p)),
                        SliceElement.Enumeration(e) => present(Pointee.Enumeration(e)),
                        SliceElement.Store(tid) => present(Pointee.Store(tid)),
                        _ => none
                    }
                } else { none }
            }
            return ReceiverCall.Checked(try check_sort_call(context, mut body, id, child(parsed, arguments, 0u32), known_elem, none,
                spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key",
                spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key", reachable,
                spelling == b"sort_by_cached_key"))
        }
    }
    if view_measure {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, item.span, "slice len requires no arguments")
        }
        if let present(ValueType.Array(array)) = input {
            let result = present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
            let value = if empty { (array.count == 0usize) as u128 } else { array.count as u128 }
            body.record(id, Fact(result, none, present(value)))
            return ReceiverCall.Checked(result)
        }
        if let present(ValueType.Store(tid)) = input,
            let present((_, count)) = context.types.store.array_parts(store_unwrap_view(context, tid).0) {
            let result = present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
            let value = if empty { (count == 0u64) as u128 } else { count as u128 }
            body.record(id, Fact(result, none, present(value)))
            return ReceiverCall.Checked(result)
        }
        if let present(actual) = input {
            let measurable = match actual {
                ValueType.Store(tid) => {
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    store_is_text(context, inner) || store_is_bytes(context, inner) || store_index_info(context, inner).is_present() ||
                        context.types.store.is_slice(inner) || context.types.store.tracked_slice_of(DataType.Store(inner)).is_present()
                },
                ValueType.ByteSlicePointer(_) => true,
                _ => actual.is_text() || actual.slice_element(context.types.store).is_present()
            }
            if !measurable { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape) }
        }
        let result = if input.is_present() {
            present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
        } else { none }
        body.record(id, Fact(result, present(Binding.SliceLength(empty)), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant, let present(ValueType.DoublePointer(dp_acc, inner_pt)) = input {
        let ptr_name = try name(bytes, parsed, member)
        let ptr_sp = ptr_name.as_slice()
        if (ptr_sp == b"cast_const" || ptr_sp == b"cast_mut") && arguments.children.begin == arguments.children.end {
            let acc = if ptr_sp == b"cast_const" { PointerAccess.Read } else { PointerAccess.Mut }
            let res = present(ValueType.DoublePointer(acc, inner_pt))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"is_null" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, present(Binding.Ext(2u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"addr" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Usize))
            body.record(id, Fact(res, present(Binding.Ext(1u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"offset_from" || ptr_sp == b"byte_offset_from" || ptr_sp == b"offset_from_unsigned" ||
            ptr_sp == b"byte_offset_from_unsigned") && arguments.children.end - arguments.children.begin == 1u32 {
            if let present(distance) = try pointer_distance_call(context, mut body, id, callee, arguments, receiver_id, input,
                ptr_sp, reachable) {
                return distance
            }
        }
        if (ptr_sp == b"sub" || ptr_sp == b"offset" || ptr_sp == b"wrapping_add" ||
            ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let off_id = child(parsed, arguments, 0u32)
            let is_sub = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub"
            let is_wrapping = ptr_sp == b"wrapping_add" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset"
            let is_unsigned = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_add"
            let expected_off = ValueType.Concrete(if is_unsigned { Scalar.Usize } else { Scalar.Isize })
            let off_val = try expression(context, mut body, off_id, reachable, false, false, present(expected_off))
            try require_type(context.types.store, mut body, off_val, expected_off, node(parsed, off_id).span)
            let _ = dp_acc
            let res = if off_val.is_present() { input } else { none }
            let ext_flags: u8 = (if is_sub { 1u8 } else { 0u8 }) | (if is_wrapping { 2u8 } else { 0u8 })
            body.record(id, Fact(res, present(Binding.Ext(4u8, ext_flags, receiver_id, off_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"read" || ptr_sp == b"read_volatile") && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, item.span)
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(inner_pt)))
            let read_flag: u8 = if ptr_sp == b"read_volatile" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(5u8, read_flag, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"write" || ptr_sp == b"write_volatile") && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let exp_val = try pointer_pointee(context.types.store, ValueType.DoublePointer(dp_acc, inner_pt), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(exp_val), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, vv, exp_val, node(parsed, v_id).span)
            let res = if vv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            let write_flag: u8 = if ptr_sp == b"write_volatile" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(6u8, write_flag, receiver_id, v_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
    }
    let raw_ptr_opt: nylon_types.ThinPointer? = match input {
        present(ValueType.Store(tid)) => {
            if let present((elem_tid, true, is_mut)) = store_deref_info(context, tid) {
                let acc = if is_mut { PointerAccess.Mut } else { PointerAccess.Read }
                let pointee = if let present(s) = store_scalar(elem_tid) { Pointee.Scalar(s) }
                    else if let present(p) = store_product_id(context, elem_tid) { Pointee.Product(p) }
                    else if let present(e) = store_enum_id(context, elem_tid) { Pointee.Enumeration(e) }
                    else { Pointee.Store(elem_tid) }
                present(nylon_types.ThinPointer(acc, pointee))
            } else { none }
        },
        _ => none
    }
    if !body.required_constant, let present(pt) = raw_ptr_opt {
        let ptr_name = try name(bytes, parsed, member)
        let ptr_sp = ptr_name.as_slice()
        if ptr_sp == b"write" && arguments.children.end - arguments.children.begin == 1u32 {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
            }
            if let PointerAccess.Read = pt.access {
                throw CheckError(CheckPhase.Type, receiver_node.span, "invalid primitive operation or operand types")
            }
            let val_id = child(parsed, arguments, 0u32)
            let expected = ValueType.from_data(context.types.store, context.types.store.pointee_value_type(pt.pointee))
            let actual = try expression(context, mut body, val_id, reachable, false, false, present(expected), false, false, true)
            try require_value_type(context, mut body, actual, expected, node(parsed, val_id).span)
            let res = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(6u8, 0u8, receiver_id, val_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"write_volatile" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let expected = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let val_id = child(parsed, arguments, 0u32)
            let actual = try expression(context, mut body, val_id, reachable, false, false, present(expected), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, actual, expected, node(parsed, val_id).span)
            let res = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(6u8, 1u8, receiver_id, val_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"as_ref_unchecked" || ptr_sp == b"as_mut_unchecked") && arguments.children.begin == arguments.children.end {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
            }
            let is_mut = ptr_sp == b"as_mut_unchecked"
            if is_mut, let PointerAccess.Read = pt.access {
                throw CheckError(CheckPhase.Type, receiver_node.span, "pointer operation requires a mutable pointer")
            }
            let res: ValueType? = match pt.pointee {
                Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                Pointee.Product(p) => present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                Pointee.Store(elem_tid) => present(store_value_type(context, elem_tid)),
                other => present(ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other)))
            }
            body.record(id, Fact(res, present(Binding.Ext(5u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"read" && arguments.children.begin == arguments.children.end {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
            }
            let res = present(match pt.pointee {
                Pointee.Store(elem_tid) => store_value_type(context, elem_tid),
                other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
            })
            body.record(id, Fact(res, present(Binding.Ext(5u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"cast_const" || ptr_sp == b"cast_mut") && arguments.children.begin == arguments.children.end {
            let acc = if ptr_sp == b"cast_const" { PointerAccess.Read } else { PointerAccess.Mut }
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt.pointee))))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"is_null" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, present(Binding.Ext(2u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"addr" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Usize))
            body.record(id, Fact(res, present(Binding.Ext(1u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"offset_from" || ptr_sp == b"byte_offset_from" || ptr_sp == b"offset_from_unsigned" ||
            ptr_sp == b"byte_offset_from_unsigned") && arguments.children.end - arguments.children.begin == 1u32 {
            if let present(distance) = try pointer_distance_call(context, mut body, id, callee, arguments, receiver_id, input,
                ptr_sp, reachable) {
                return distance
            }
        }
        if (ptr_sp == b"sub" || ptr_sp == b"offset" || ptr_sp == b"wrapping_add" ||
            ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let off_id = child(parsed, arguments, 0u32)
            let is_sub = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub"
            let is_wrapping = ptr_sp == b"wrapping_add" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset"
            let is_unsigned = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_add"
            let expected_off = ValueType.Concrete(if is_unsigned { Scalar.Usize } else { Scalar.Isize })
            let off_val = try expression(context, mut body, off_id, reachable, false, false, present(expected_off))
            try require_value_type(context, mut body, off_val, expected_off, node(parsed, off_id).span)
            let res = if off_val.is_present() { input } else { none }
            let ext_flags: u8 = (if is_sub { 1u8 } else { 0u8 }) | (if is_wrapping { 2u8 } else { 0u8 })
            body.record(id, Fact(res, present(Binding.Ext(4u8, ext_flags, receiver_id, off_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"read_volatile" && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), false, receiver_node.span)
            let res = present(match pt.pointee {
                Pointee.Scalar(s) => ValueType.Concrete(s),
                Pointee.Product(p) => ValueType.Product(p),
                Pointee.Enumeration(e) => ValueType.Enumeration(e),
                Pointee.Store(elem_tid) => store_value_type(context, elem_tid),
                other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
            })
            body.record(id, Fact(res, present(Binding.Ext(5u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"replace" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let exp_val = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(exp_val), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, vv, exp_val, node(parsed, v_id).span)
            let res = if vv.is_present() { present(exp_val) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(30u8, 0u8, receiver_id, v_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"drop_in_place" && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let res = present(ValueType.Concrete(Scalar.Unit))
            body.record(id, Fact(res, present(Binding.Ext(19u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"write_bytes" && arguments.children.end - arguments.children.begin == 2u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let c_id = child(parsed, arguments, 1u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(ValueType.Concrete(Scalar.U8)))
            try require_value_type(context, mut body, vv, ValueType.Concrete(Scalar.U8), node(parsed, v_id).span)
            let cv = try expression(context, mut body, c_id, reachable && vv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_value_type(context, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
            let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(7u8, 2u8, receiver_id, v_id, c_id)), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"copy_to" || ptr_sp == b"copy_to_nonoverlapping") && arguments.children.end - arguments.children.begin == 2u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let src_elem = try pointer_pointee(context.types.store, input.or_panic(), false, receiver_node.span)
            let d_id = child(parsed, arguments, 0u32)
            let c_id = child(parsed, arguments, 1u32)
            let dv = try expression(context, mut body, d_id, reachable, false, false, none, false, false, true)
            if let present(da) = dv {
                let dst_elem = if let ValueType.Store(dtid) = da,
                    let present((el_tid, true, is_mut)) = store_deref_info(context, dtid) {
                    if !is_mut { throw CheckError(CheckPhase.Type, node(parsed, d_id).span, "invalid primitive operation or operand types") }
                    store_value_type(context, el_tid)
                } else { try pointer_pointee(context.types.store, da, true, node(parsed, d_id).span) }
                try require_value_type(context, mut body, present(src_elem), dst_elem, node(parsed, d_id).span)
            }
            let cv = try expression(context, mut body, c_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_value_type(context, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
            let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            let ov_flag: u8 = if ptr_sp == b"copy_to" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(7u8, ov_flag, receiver_id, d_id, c_id)), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"swap" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let present(input_val) = input else { return ReceiverCall.Checked(none) }
            let a_elem = try pointer_pointee(context.types.store, input_val, true, receiver_node.span)
            let b_id = child(parsed, arguments, 0u32)
            let bv = try expression(context, mut body, b_id, reachable, false, false, present(input_val), false, false, true)
            if let present(ba) = bv {
                let b_elem = if let ValueType.Store(btid) = ba,
                    let present((el_tid, true, is_mut)) = store_deref_info(context, btid) {
                    if !is_mut { throw CheckError(CheckPhase.Type, node(parsed, b_id).span, "invalid primitive operation or operand types") }
                    store_value_type(context, el_tid)
                } else { try pointer_pointee(context.types.store, ba, true, node(parsed, b_id).span) }
                try require_value_type(context, mut body, present(b_elem), a_elem, node(parsed, b_id).span)
            }
            let res = if bv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(40u8, 0u8, receiver_id, b_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
    }
    if spelling == b"to_int_unchecked" {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
        }
        if arguments.children.begin != arguments.children.end || !callee.kind.is(NodeKind.GenericApply) {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let is_float = if let present(v) = input, let present(sc) = value_scalar(context, mut body, v) { sc.is_float() } else { false }
        if !is_float {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let gargs = node(parsed, child(parsed, callee, 1u32))
        if gargs.children.end - gargs.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let targ = try super.super.super.generic_type_argument(parsed, child(parsed, gargs, 0u32))
        let dt_res = capture super.super.super.types.nominal_types.signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            context.mounts, context.libraries, context.owner.module_index, targ, true, true, false, false)
        let success(dt) = dt_res else {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let target_sc_opt = dt.scalar()
        let present(target_sc) = target_sc_opt else {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        if target_sc.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let res = present(ValueType.Concrete(target_sc))
        body.record(id, Fact(res, present(Binding.NumericCast(receiver_id)), none))
        return ReceiverCall.Checked(res)
    }
    if (spelling == b"make_ascii_lowercase" || spelling == b"make_ascii_uppercase") &&
        arguments.children.begin == arguments.children.end && !body.required_constant,
        let present(val) = input, !value_is_non_scalar(context, val),
        value_scalar(context, mut body, val).or(Scalar.I32).is(Scalar.U8),
        let present(place) = placed.as_view() {
        try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        let res = present(ValueType.Concrete(Scalar.Unit))
        body.record(id, Fact(res, present(Binding.AsciiCase(spelling == b"make_ascii_uppercase", receiver_id)), none))
        return ReceiverCall.Checked(res)
    }
    if !body.required_constant, let present(val) = input, !value_is_non_scalar(context, val),
        let sc = value_scalar(context, mut body, val).or(Scalar.I32), sc.integer_width() != 0u32 && integer_method.is_none() {
        if let present(result) = try check_scalar_receiver(context, mut body, id, receiver_id, arguments, member.span, sc, reachable) {
            return result
        }
    }
    if let present(val) = input, let present(sc) = value_scalar(context, mut body, val), sc.is_float() {
        if let present(result) = try check_float_receiver(context, mut body, id, receiver_id, arguments, member.span, sc, reachable) {
            return result
        }
    }
    if integer_bytes {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let result = if let present(value) = input {
            let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
            if value_is_non_scalar(context, value) || scalar.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
            }
            try require_value_type(context, mut body, input, ValueType.Concrete(scalar), receiver_node.span)
            present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)))
        } else { none }
        body.record(id, Fact(result, present(Binding.IntegerBigEndianBytes), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && (spelling == b"write_str" || spelling == b"write_char" ||
        spelling == b"write_all" || spelling == b"write_some" || spelling == b"flush") && body.propagating,
        let present(val) = input,
        (match val {
            ValueType.Concrete(Scalar.U8) => true,
            ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) => true,
            ValueType.Store(tid) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || (if let present(Scalar.U8) = store_scalar(inner) { true } else { false })
            },
            _ => false
        }) {
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let av = try expression(context, mut body, parsed.children[ai as usize], reachable && completes, false, false, none, false, false, true)
            completes = completes && av.is_present()
        }
        if let present(decl_err) = context.declared_error() {
            try body.add_effect(decl_err, item.span)
        }
        let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, none, none))
        return ReceiverCall.Checked(res)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
        let present(value) = input, let present(element) = slice_receiver_element(context, value),
        let present(declaration) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true),
        let present(signature) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view() {
        // A slice method with its own generic parameters (`binary_search_by<F>`, `chunk_by<F>`): the
        // slice view is the instance's receiver, and the call specializes like a generic function call.
        let writes = if let present(recv) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
            let interfaces.Receiver.Mut = recv.access { true } else { false }
        let writable_array = writes && (if let ValueType.Array(_) = value { true } else { false }) &&
            (if let present(place) = placed.as_view() { place.target.writable } else { false })
        if writes && !writable_array && !is_mutable_slice_value(context, body, receiver_id, value) {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
        }
        if let present(place) = placed.as_view() {
            let mode = if writes { LoanMode.Exclusive } else { LoanMode.Shared }
            try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, mode, true, writes && !writable_array)
        }
        let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
        let checked = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
            reachable, false, false, none)
        body.record(id, Fact(checked, none, none))
        return ReceiverCall.Checked(checked)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
        let present(value) = input, let present(element) = slice_receiver_element(context, value),
        let present(target) = try generic_slice_target(context, mut body, callee, member, receiver_node, receiver_id, value, element) {
        return ReceiverCall.Resolve(present(target), true)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(), let present(value) = input {
        let typed_target = if let present(scalar) = value_scalar(context, mut body, value) { present(interfaces.Target.Scalar(scalar)) }
            else if let ValueType.Enumeration(enumeration) = value { present(interfaces.Target.Enumeration(enumeration)) }
            else if let ValueType.Store(tid) = value, let present(enumeration) = store_enum_id(context, store_unwrap_view(context, tid).0) {
                present(interfaces.Target.Enumeration(enumeration))
            } else { none }
        if let present(lookup) = typed_target, let present(target) = try typed_witness_method_any(context, lookup, member) {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Shared)
            } else {
                let receiver_index = receiver_id.index
                let _ = body.mutable_arguments.insert(receiver_index, MutArgument.Temporary(receiver_id))
            }
            return ReceiverCall.Resolve(present(target), false)
        }
    }
    let present(method) = integer_method else { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverMethod) }
    let scalar = if let present(value) = input {
        if value_is_non_scalar(context, value) { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape) }
        let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
        if scalar.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
        }
        if method.operand_type(scalar).is_present() {
            try require_value_type(context, mut body, input, ValueType.Concrete(scalar), receiver_node.span)
        }
        scalar
    } else { Scalar.I32 }
    let operand = method.operand_type(scalar)
    if arguments.children.end - arguments.children.begin != operand.is_present() as u32 {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    let completes = if let present(operand_type) = operand {
        let rhs = child(parsed, arguments, 0u32)
        let right = try expression(context, mut body, rhs, reachable && input.is_present())
        if input.is_present() {
            try require_value_type(context, mut body, right, ValueType.Concrete(operand_type), node(parsed, rhs).span)
        }
        right.is_present()
    } else { true }
    let result = if input.is_present() && completes {
        present(ValueType.Concrete(method.result_type(scalar)))
    } else { none }
    body.record(id, Fact(result, present(Binding.IntegerMethod(method)), none))
    ReceiverCall.Checked(result)
}
