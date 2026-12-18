import alloc.vec.List
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Body, Fact, FunctionId, GenericArgument, InherentOwner, MutArgument, NominalType, ProductDemand, ValueType, append_usize_decimal, bound_instance_method, checked_place, child, declared_module, default_witness_method, encode_hash_type, finish_expression, has_generic_extension_member, inherent_instance_target, loan_place, name, node, place_argument, specialize_consuming_method, ungroup, unsupported_reason }
import super.super.loans.LoanMode
import super.super.store_support.{ identity_to_value_type, store_product_id, store_unwrap_view }
import super.super.super.interface_solving.interfaces
import super.{ ReceiverCall }
import super.deref_support.{ bind_method_receiver, list_iter_as_slice, raw_receiver_mode }
import super.sort_calls.{ can_inline_sort_closure, check_partition_call, check_resize_with_call, check_retain_call, check_sort_call }
import nylon_types.{ EffectPayload, OutcomeType, Pointee, PointerAccess }
import super.super.super.{ consuming_operand, dependent_product_instance, expression, inherent_method_declaration, ref_cell_payload, specialize_read_call, specialize_typed_call }
import super.super.erasure.{ erased_call, erased_method, erased_owner }
import super.super.store_support.{ identity_to_generic_arg, mode_is_mut, require_value_type, store_value_type }
import super.super.super.types.nominal_types.{ read_product_type }
import super.deref_support.{ deref_projector, deref_receiver_target }


pub parent fn check_nominal_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee: SyntaxNode, arguments: SyntaxNode, member: SyntaxNode, base: NodeId,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, product: ProductId, sized: bool, explicit: LoanMode?, reachable: bool,
    capturing: bool, byte_view: bool): ReceiverCall throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
    let raw_receiver = raw_receiver_mode(context, input)
    if let present(access) = raw_receiver,
        let present(declaration) = try inherent_method_declaration(context, InherentOwner.Product(product), member, true) {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, receiver_node.span, "operation requires an unsafe block or unsafe function")
        }
        if !mode_is_mut(access),
            let present(method_receiver) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
            let interfaces.Receiver.Mut = method_receiver.access {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
        if let present(method_receiver) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
            let interfaces.Receiver.Take = method_receiver.access {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
        }
        if let present(method_receiver) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
            let interfaces.Receiver.Mut = method_receiver.access, let present(LoanMode.Shared) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
    }
    if spelling == b"partition_point",
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(element) = SliceElement.from_pointee(pointee),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let part_res = try check_partition_call(context, mut body, id, arguments, element, present(product), reachable)
        return part_res
    }
    if (spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by" || spelling == b"sort_unstable_by_key") && arguments.children.end - arguments.children.begin == 1u32,
        can_inline_sort_closure(context, child(parsed, arguments, 0u32), spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key"),
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let sort_res = try check_sort_call(context, mut body, id, child(parsed, arguments, 0u32), present(pointee), present(product),
            spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key",
            spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key", reachable,
            spelling == b"sort_by_cached_key")
        return ReceiverCall.Checked(sort_res)
    }
    if (spelling == b"retain" || spelling == b"retain_mut") && arguments.children.end - arguments.children.begin == 1u32,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        let present(deq_mod) = declared_module(context.sources, *alloc_root, b"vec_deque".to_vec()),
        (vec_mod.index == application.origin.module_index &&
            context.declarations[vec_mod.index].products[application.origin.index].name.as_slice() == b"List") ||
        (deq_mod.index == application.origin.module_index &&
            context.declarations[deq_mod.index].products[application.origin.index].name.as_slice() == b"Deque") {
        let is_deque = deq_mod.index == application.origin.module_index
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let ret_res = try check_retain_call(context, mut body, id, child(parsed, arguments, 0u32), pointee, product,
            spelling == b"retain_mut", is_deque, reachable)
        return ReceiverCall.Checked(ret_res)
    }
    if spelling == b"resize_with" && arguments.children.end - arguments.children.begin == 2u32,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vec_mod.index == application.origin.module_index,
        context.declarations[vec_mod.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let rw_res = try check_resize_with_call(context, mut body, id, callee.span,
            child(parsed, arguments, 0u32), child(parsed, arguments, 1u32), pointee, product, reachable)
        return ReceiverCall.Checked(rw_res)
    }
    if spelling == b"as_mut_slice" && arguments.children.begin == arguments.children.end,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(element) = SliceElement.from_pointee(pointee),
        !(if let SliceElement.Byte = element { true } else { false }),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.owner.module_index != vector.index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let res = present(ValueType.TrackedSlice(element, SliceBacking.Anonymous))
        let _ = body.mut_slice_nodes.insert(id.index + 0u32)
        body.record(id, Fact(res, present(Binding.Ext(39u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(res)
    }
    var value_receiver = false
    if let present(place) = placed.as_view(), place.path.root.parameter && place.path.root.index == 0usize &&
        place.path.fields.is_empty(),
        let present(binding) = context.declarations[context.owner.module_index].interface_defaults.get(context.owner.index) {
        let definition = binding.0
        let witness = binding.1
        let inherent_target = try inherent_instance_target(context, InherentOwner.Product(product), member)
        let no_inherent = inherent_target.is_none()
        if context.declarations[definition.module_index].interfaces.abstract_methods(definition.index).contains_key(spelling.to_vec()) &&
            context.declarations[definition.module_index].interfaces.witness_method(witness, spelling.to_vec()).is_none() &&
            no_inherent &&
            has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false) {
            body.product_demand = present(ProductDemand.GenericMethod(product, spelling.to_vec(), callee.span))
            throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
        }
    }
    let bound = if let present(place) = placed.as_view() {
        if let present(target) = try default_witness_method(context, place, member) { present(target) }
        else { try bound_instance_method(context, place, product, member) }
    } else { none }
    let returned_view = if let present(place) = placed.as_view() {
        !place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index)
    } else { false }
    let inherent = if bound.is_none() {
        if let present(info) = context.declarations[product.module_index].coroutines.get(product.index),
            spelling == b"poll" {
            present(info.0)
        } else if spelling == b"iter" && arguments.children.begin == arguments.children.end && callee.kind.is(NodeKind.Field),
            let present(view) = try list_iter_as_slice(context, mut body, product, callee.span) {
            present(view)
        } else if spelling == b"hash_one" && arguments.children.end - arguments.children.begin == 1u32,
            let present(mangled) = take {
                let a0 = child(parsed, arguments, 0u32)
                let a0n = node(parsed, a0)
                if a0n.kind.is(NodeKind.Name),
                    let success(a0sp) = take capture name(bytes, parsed, a0n),
                    let present(a0res) = context.resolve(body, a0sp),
                    let present(a0vt) = a0res.scalar {
                    encode_hash_type(a0vt)
                } else if !context.type_arguments.is_empty() {
                    let ga0 = context.type_arguments[0usize]
                    let vt0 = if let GenericArgument.Store(tid) = ga0 {
                        identity_to_value_type(context, TypeIdentity.Store(tid))
                    } else { none }
                    if let present(v) = vt0 { encode_hash_type(v) } else { none }
                } else { none }
            } {
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, mangled.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else {
                body.product_demand = present(ProductDemand.GenericMethod(product, mangled.as_slice().to_vec(), callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            }
        } else if spelling == b"hash" && arguments.children.end - arguments.children.begin == 1u32,
            let a0 = child(parsed, arguments, 0u32),
            let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 },
            let a0n = node(parsed, a0_inner), a0n.kind.is(NodeKind.Name),
            let success(a0sp) = take capture name(bytes, parsed, a0n),
            let present(a0res) = context.resolve(body, a0sp),
            let present(h_prod) = match a0res.scalar {
                present(ValueType.Product(p)) => present(p),
                present(ValueType.ReadProduct(p)) => present(p),
                present(ValueType.Store(tid)) => store_product_id(context, store_unwrap_view(context, tid).0),
                _ => none
            } {
            var hm = b"hash$p$".to_vec()
            append_usize_decimal(mut hm, h_prod.module_index)
            hm.push(b'_')
            append_usize_decimal(mut hm, h_prod.index)
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, hm.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, b"hash".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take hm, callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            } else {
                // Structural hashing feeds every field through `write(bytes)` so each
                // scalar keeps its own width, exactly as the library `Hash` impls do.
                let wname = b"write".to_vec()
                let hash_mod = if let present(core_root) = context.libraries.get(b"core".to_vec()),
                    let present(hm_mod) = declared_module(context.sources, *core_root, b"hash".to_vec()) { present(hm_mod.index) } else { none }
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
                    let _ = try place_argument(context, mut body, a0, reachable, false)
                    let res = present(ValueType.Concrete(Scalar.Unit))
                    body.record(id, Fact(res, present(Binding.HashWrite(target_fn, receiver_id, a0_inner)), none))
                    return ReceiverCall.Checked(res)
                }
                try inherent_instance_target(context, InherentOwner.Product(product), member)
            }
        } else if spelling == b"write_to" && arguments.children.end - arguments.children.begin == 1u32,
            let a0 = ungroup(parsed, child(parsed, arguments, 0u32)),
            let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 },
            let present(w_prod) = {
                let a0n = node(parsed, ungroup(parsed, a0_inner))
                let w_val = if a0n.kind.is(NodeKind.Name),
                    let success(a0sp) = take capture name(bytes, parsed, a0n),
                    let present(a0res) = context.resolve(body, a0sp) {
                    a0res.scalar
                } else if let success(present(pl)) = take capture checked_place(context, mut body, a0_inner) {
                    pl.target.scalar
                } else { none }
                match w_val {
                    present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _)) => present(p),
                    present(ValueType.Store(tid)) => {
                        let (inner, _, _) = store_unwrap_view(context, tid)
                        if let present(p) = store_product_id(context, inner) { present(p) }
                        else if let present((pt_tid, _)) = context.types.store.pointee_of(inner) { store_product_id(context, pt_tid) }
                        else { none }
                    },
                    _ => none
                }
            } {
            var wm = b"write_to$p$".to_vec()
            append_usize_decimal(mut wm, w_prod.module_index)
            wm.push(b'_')
            append_usize_decimal(mut wm, w_prod.index)
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, wm.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, b"write_to".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take wm, callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            } else {
                try inherent_instance_target(context, InherentOwner.Product(product), member)
            }
        } else { try inherent_instance_target(context, InherentOwner.Product(product), member) }
    } else { bound }
    let regional_witness = if inherent.is_none() &&
        (spelling == b"fill_buf" && context.declarations[product.module_index].products[product.index].name.as_slice() == b"SliceReader" ||
        spelling == b"next" &&
        context.declarations[product.module_index].products[product.index].name.as_slice() == b"TextParts"),
        let present(root) = context.libraries.get(if spelling == b"next" { b"core".to_vec() } else { b"std".to_vec() }),
        let present(defining_module) = declared_module(context.sources, *root, if spelling == b"next" { b"iter".to_vec() } else { b"io".to_vec() }),
        let present(nominal) = context.declarations[defining_module.index].type_names.get(if spelling == b"next" { b"Iterator".to_vec() } else { b"BufRead".to_vec() }),
        let NominalType.Interface(contract) = *nominal {
        let table = read context.declarations[contract.module_index].interfaces
        let success(instance) = capture table.read_instance(contract.index, product, callee.span) else {
            body.product_demand = present(ProductDemand.RegionalWitness(contract, product, callee.span))
            throw unsupported_reason(callee.span, CheckReason.GenericWitnessDemand)
        }
        let present(next) = table.witness_method(instance, spelling.to_vec()) else { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverMethod) }
        present(interfaces.InstanceMethod.Concrete(next))
    } else { none }
    let witness: (usize, interfaces.InstanceMethod)? = if let present(rw) = regional_witness {
        present((context.owner.module_index, rw))
    } else if inherent.is_none() {
        let mname = try name(bytes, parsed, member)
        let w0 = try context.declarations[context.owner.module_index].interfaces.safe_instance_method(
            product, mname.as_slice().to_vec(), member.span, !returned_view)
        if let present(w0_m) = w0 { present((context.owner.module_index, w0_m)) }
        else if product.module_index != context.owner.module_index,
            let present(w1) = try context.declarations[product.module_index].interfaces.safe_instance_method(
                product, mname.as_slice().to_vec(), member.span, !returned_view) {
            present((product.module_index, w1))
        } else {
            var found_w: (usize, interfaces.InstanceMethod)? = none
            for mod_i in 0usize..context.declarations.len() {
                if mod_i == context.owner.module_index || mod_i == product.module_index { continue }
                if let present(wm) = try context.declarations[mod_i].interfaces.safe_instance_method(
                    product, mname.as_slice().to_vec(), member.span, !returned_view) {
                    if found_w.is_present() {
                        throw CheckError(CheckPhase.Type, member.span, "receiver method is ambiguous across interfaces")
                    }
                    found_w = present((mod_i, wm))
                }
            }
            found_w
        }
    } else { none }
    if let present((witness_mod, interfaces.InstanceMethod.Generic(declaration, definition, instance_index))) = witness {
        if raw_receiver.is_present() {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, receiver_node.span, "operation requires an unsafe block or unsafe function")
            }
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
        }
        if explicit.is_present() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverAccess) }
        let result = try specialize_consuming_method(context, mut body, id, declaration,
            interfaces.InterfaceId(witness_mod, definition), instance_index,
            product, base, placed.is_none(), arguments, reachable)
        return ReceiverCall.Checked(finish_expression(mut body, id, result, none, byte_view))
    }
    let selected = if let present((_, interfaces.InstanceMethod.Concrete(target))) = witness {
        present(target)
    } else { inherent }
    let present(target) = selected else {
        if let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, true),
            let present(gen) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view(),
            gen.implicit_read, !body.required_constant {
            let reads = if let present(mr) = context.declarations[decl.module_index].function_headers[decl.index].method_receiver {
                match mr.access { interfaces.Receiver.Mut => false, _ => true }
            } else { true }
            if raw_receiver.is_present() {
                // The pointer lends its pointee directly; the binding that holds it need not be writable.
                let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
                    explicit, reachable, if reads { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) }
                        else { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) })
            } else if let present(place) = placed.as_view() {
                let mode = explicit.or(if reads { LoanMode.Shared } else { LoanMode.Reserved })
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, mode)
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
            let value = try specialize_read_call(context, mut body, NodeId(id.index), decl, gen,
                arguments, reachable, capturing)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        }
        if !body.required_constant,
            let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, true),
            context.declarations[decl.module_index].definition_ids[decl.index].is_none(),
            let present(gen) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view(),
            !gen.implicit_read,
            let present(mr) = context.declarations[decl.module_index].function_headers[decl.index].method_receiver {
            // A method with its own generic parameters (`Builder.spawn<T, F>`): bind the receiver as the
            // instance's `self` parameter, then specialize the call as a generic function call.
            let self_type = match mr.access {
                interfaces.Receiver.Mut => context.types.store.place(Pointee.Product(product), PointerAccess.Mut),
                interfaces.Receiver.Take => context.types.store.product_data(product),
                _ => read_product_type(context.types.store, product, context.layouts[product.module_index][product.index])
            }
            let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
                explicit, reachable, self_type)
            let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
            let value = try specialize_typed_call(context, mut body, NodeId(id.index), decl, gen, types, arguments,
                reachable, capturing, false, none)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        }
        if spelling == b"drop" && context.declarations[product.module_index].products[product.index].destructor.is_present() {
            throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
        }
        if arguments.children.begin == arguments.children.end &&
            ref_cell_payload(context.types.store, context.declarations, context.layouts, product).is_present() {
            if spelling == b"try_borrow_unguarded" {
                try super.super.super.require_call_safety(true, body.unsafe_context, callee.span)
            } else if spelling == b"get_mut", let present(place) = placed.as_view(), !place.target.writable {
                throw CheckError(CheckPhase.Ownership, callee.span, "mut view requires a mutable place")
            }
        }
        // `RefCell.get_mut` reaches the payload through an exclusive loan of the cell itself, so
        // it conflicts with every live guard; the lowering projects the payload like `RefMut.get_mut`.
        if spelling == b"get_mut" && arguments.children.begin == arguments.children.end,
            !has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false),
            let present(cell_pt) = ref_cell_payload(context.types.store, context.declarations, context.layouts, product) {
            let cell_res = match cell_pt {
                Pointee.Product(p) => present(ValueType.Product(p)),
                Pointee.Scalar(s) => present(ValueType.ScalarView(s, true)),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                _ => none
            }
            if cell_res.is_present() {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                body.record(id, Fact(cell_res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(cell_res)
            }
        }
        if (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow") &&
            arguments.children.begin == arguments.children.end,
            let present(pt) = ref_cell_payload(context.types.store, context.declarations, context.layouts, product),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()) {
            let is_try = spelling == b"try_borrow_mut" || spelling == b"try_borrow"
            let is_mut = spelling == b"borrow_mut" || spelling == b"try_borrow_mut"
            let guard_name = if is_mut { b"RefMut".to_vec() } else { b"Ref".to_vec() }
            if let present(found_guard) = context.declarations[cell_mod.index].type_names.get(guard_name),
                let NominalType.Product(guard_origin) = *found_guard,
                let present(guard_id) = context.types.store.find_identity_named(pt) {
                let elem_ga = GenericArgument.Store(guard_id.id())
                let present(guard_prod) = dependent_product_instance(context.declarations, guard_origin, elem_ga) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(guard_origin, elem_ga, callee.span))
                    throw unsupported_reason(callee.span, CheckReason.GenericApplicationDemand)
                }
                if is_try {
                    let err_name = if is_mut { b"BorrowMutError".to_vec() } else { b"BorrowError".to_vec() }
                    if let present(found_err) = context.declarations[cell_mod.index].type_names.get(err_name),
                        let NominalType.Product(err_prod) = *found_err {
                        if let present(place) = placed.as_view() {
                            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                        }
                        let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Product(guard_prod)), EffectPayload.Value(nylon_types.CopyPayload.Product(err_prod)))
                        let res = present(ValueType.Outcome(outcome))
                        body.record(id, Fact(res, present(Binding.Ext(36u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                        return ReceiverCall.Checked(res)
                    }
                } else {
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                    }
                    let res = present(ValueType.Product(guard_prod))
                    body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(res)
                }
            }
        }
        if (spelling == b"get" && arguments.children.begin == arguments.children.end ||
            (spelling == b"set" || spelling == b"replace") && arguments.children.end - arguments.children.begin == 1u32),
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Cell" {
            let arg0 = app.arguments[0usize]
            let store = read context.types.store
            let elem_vt_opt: ValueType? = if let present(cp) = store.identity_optional_payload(arg0) {
                present(ValueType.Optional(cp))
            } else if let present(pt) = store.identity_pointee(arg0) {
                match pt {
                    Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                    Pointee.Product(p) =>
                        if spelling != b"get" || context.declarations[p.module_index].products[p.index].copyable {
                            present(ValueType.Product(p))
                        } else { none },
                    Pointee.Enumeration(e) =>
                        if spelling != b"get" || context.declarations[e.module_index].enumerations[e.index].copyable {
                            present(ValueType.Enumeration(e))
                        } else { none },
                    Pointee.Store(tid) =>
                        if spelling != b"get" || store.is_copy(tid) {
                            present(store_value_type(context, tid))
                        } else { none },
                    _ => none
                }
            } else { none }
            // `Cell.get` copies the payload out, so it exists only for `Copy` payloads.
            if elem_vt_opt.is_none() && spelling == b"get",
                let present(pt) = store.identity_pointee(arg0) {
                let owned_payload = match pt {
                    Pointee.Product(_) | Pointee.Enumeration(_) => true,
                    _ => false
                }
                if owned_payload {
                    throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                }
            }
            if let present(elem_vt) = elem_vt_opt {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                if spelling == b"get" {
                    body.record(id, Fact(present(elem_vt), present(Binding.Ext(15u8, 7u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(present(elem_vt))
                }
                let val_arg = child(parsed, arguments, 0u32)
                let av = try consuming_operand(context, mut body, val_arg, reachable, present(elem_vt))
                try require_value_type(context, mut body, av, elem_vt, node(parsed, val_arg).span)
                let flag = if spelling == b"set" { 8u8 } else { 9u8 }
                let res = if spelling == b"set" { present(ValueType.Concrete(Scalar.Unit)) } else { present(elem_vt) }
                body.record(id, Fact(res, present(Binding.Ext(15u8, flag, receiver_id, val_arg, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        // `MaybeUninit<T>.write(value)` initializes the payload and lends it mutably.
        if spelling == b"write" && arguments.children.end - arguments.children.begin == 1u32,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            app.arguments.len() == 1usize,
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit",
            let present(payload) = context.types.store.identity_pointee(app.arguments[0usize]) {
            let slot_type: ValueType? = match payload {
                Pointee.Scalar(sc) => present(ValueType.Concrete(sc)),
                Pointee.Product(p) => present(ValueType.Product(p)),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                _ => none
            }
            let view: ValueType? = match payload {
                Pointee.Scalar(sc) => present(ValueType.ScalarView(sc, true)),
                Pointee.Product(p) => present(ValueType.Product(p)),
                _ => none
            }
            if let present(expected_slot) = slot_type, let present(res) = view {
                if let present(place) = placed.as_view() {
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let val_arg = child(parsed, arguments, 0u32)
                let av = try consuming_operand(context, mut body, val_arg, reachable, present(expected_slot))
                try require_value_type(context, mut body, av, expected_slot, node(parsed, val_arg).span)
                body.record(id, Fact(present(res), present(Binding.Ext(15u8, 10u8, receiver_id, val_arg, NodeId(0u32))), none))
                return ReceiverCall.Checked(present(res))
            }
        }
        if (spelling == b"as_ptr" || spelling == b"as_mut_ptr" || spelling == b"assume_init" || spelling == b"assume_init_read") &&
            arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit" {
            let arg0 = app.arguments[0usize]
            if spelling == b"as_ptr" || spelling == b"as_mut_ptr" {
                if let present(pt) = context.types.store.identity_pointee(arg0) {
                    let is_mut = spelling == b"as_mut_ptr"
                    if let present(place) = placed.as_view() {
                        if is_mut && (!place.target.writable || place.read_only) {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                        }
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                            if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                    } else {
                        let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                    }
                    let acc = if is_mut { PointerAccess.Mut } else { PointerAccess.Read }
                    let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt))))
                    body.record(id, Fact(res, present(Binding.Ext(18u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(res)
                }
            } else {
                if !body.unsafe_context {
                    throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
                }
                let store = read context.types.store
                let elem_vt_opt: ValueType? = if let present(cp) = store.identity_optional_payload(arg0) {
                    present(ValueType.Optional(cp))
                } else if let present(pt) = store.identity_pointee(arg0) {
                    match pt {
                        Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                        Pointee.Product(p) =>
                            if context.declarations[p.module_index].products[p.index].copyable { present(ValueType.Product(p)) } else { none },
                        Pointee.Enumeration(e) =>
                            if context.declarations[e.module_index].enumerations[e.index].copyable { present(ValueType.Enumeration(e)) } else { none },
                        Pointee.Store(tid) =>
                            if store.is_copy(tid) { present(store_value_type(context, tid)) } else { none },
                        _ => none
                    }
                } else { none }
                if let present(elem_vt) = elem_vt_opt {
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                    } else {
                        let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                    }
                    body.record(id, Fact(present(elem_vt), present(Binding.Ext(15u8, 7u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(present(elem_vt))
                }
            }
        }
        // `UnsafeCell.get_ref` forms an ordinary shared view of the shared-mutable payload: unsafe.
        // `get_mut` borrows the cell itself exclusively, so its view of the payload is safe.
        if spelling == b"get_ref" && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"UnsafeCell" {
            try super.super.super.require_call_safety(true, body.unsafe_context, callee.span)
        }
        // `UnsafeCell.get` and `Cell.as_ptr` both address the offset-zero payload as `ptr<mut T>`.
        if (spelling == b"get" || spelling == b"as_ptr") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            (spelling == b"get" && context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"UnsafeCell" ||
                spelling == b"as_ptr" && context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Cell") {
            if let present(pt) = context.types.store.identity_pointee(app.arguments[0usize]) {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, pt))))
                body.record(id, Fact(res, present(Binding.Ext(18u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow" ||
            spelling == b"get_mut" || spelling == b"get_ref") &&
            arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index {
            let origin_name = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice()
            let arg0 = app.arguments[0usize]
            if origin_name == b"RefCell" &&
                (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow") {
                let is_try = spelling == b"try_borrow_mut" || spelling == b"try_borrow"
                let is_mut = spelling == b"borrow_mut" || spelling == b"try_borrow_mut"
                let guard_name = if is_mut { b"RefMut".to_vec() } else { b"Ref".to_vec() }
                if let present(found_guard) = context.declarations[cell_mod.index].type_names.get(guard_name),
                    let NominalType.Product(guard_origin) = *found_guard {
                    let ga = if context.types.store.identity_erased_shape(arg0).is_present() { none } else {
                        identity_to_generic_arg(context, arg0)
                    }
                    if let present(elem_ga) = ga {
                        let present(guard_prod) = dependent_product_instance(context.declarations, guard_origin, elem_ga) else {
                            body.product_demand = present(ProductDemand.UnaryDefault(guard_origin, elem_ga, callee.span))
                            throw unsupported_reason(callee.span, CheckReason.GenericApplicationDemand)
                        }
                        if is_try {
                            let err_name = if is_mut { b"BorrowMutError".to_vec() } else { b"BorrowError".to_vec() }
                            if let present(found_err) = context.declarations[cell_mod.index].type_names.get(err_name),
                                let NominalType.Product(err_prod) = *found_err {
                                if let present(place) = placed.as_view() {
                                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                                }
                                let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Product(guard_prod)), EffectPayload.Value(nylon_types.CopyPayload.Product(err_prod)))
                                let res = present(ValueType.Outcome(outcome))
                                body.record(id, Fact(res, present(Binding.Ext(36u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                                return ReceiverCall.Checked(res)
                            }
                        } else {
                            if let present(place) = placed.as_view() {
                                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                            }
                            let res = present(ValueType.Product(guard_prod))
                            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                            return ReceiverCall.Checked(res)
                        }
                    }
                }
            }
            if (origin_name == b"RefMut" || origin_name == b"Ref") && (spelling == b"get_mut" || spelling == b"get_ref") {
                if origin_name == b"Ref" && spelling == b"get_mut" {
                    throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                }
                let is_mut = spelling == b"get_mut"
                if let present(place) = placed.as_view() {
                    if is_mut && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                        if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                }
                let inner_res = if let present(pt) = context.types.store.identity_pointee(arg0) {
                    match pt {
                        Pointee.Product(p) =>
                            present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                        Pointee.Scalar(s) => present(ValueType.ScalarView(s, is_mut)),
                        Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                        Pointee.Store(tid) => present(store_value_type(context, tid)),
                        _ => none
                    }
                } else { none }
                if inner_res.is_present() {
                    body.record(id, Fact(inner_res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(inner_res)
                }
            }
        }
        if spelling == b"as_mut" && arguments.children.begin == arguments.children.end {
            if let present(place) = placed.as_view() {
                if !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
            }
            let res = present(ValueType.Product(product))
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"get_unchecked_mut" && arguments.children.begin == arguments.children.end {
            try super.super.super.require_call_safety(true, body.unsafe_context, callee.span)
            if let present(place) = placed.as_view() {
                if !place.target.writable && !place.path.root.parameter {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                if place.target.writable {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive, false)
                }
            }
            let res = present(ValueType.Product(product))
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        // `ManuallyDrop<T>` shares `T`'s storage: its views are views of the payload.
        if (spelling == b"get_mut" || spelling == b"get_ref") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            app.arguments.len() == 1usize,
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"ManuallyDrop",
            let present(payload) = context.types.store.identity_pointee(app.arguments[0usize]) {
            let is_mut = spelling == b"get_mut"
            let view: ValueType? = match payload {
                Pointee.Product(p) => present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                Pointee.Scalar(sc) => present(ValueType.ScalarView(sc, is_mut)),
                _ => none
            }
            if let present(res) = view {
                if let present(place) = placed.as_view() {
                    if is_mut && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                        if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                }
                body.record(id, Fact(present(res), present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(present(res))
            }
        }
        // A pinned owner (`core.pin.pin`) is natively its payload: `get_ref` views the payload and
        // `get_mut` lends it mutably, which only an Unpin payload permits.
        if (spelling == b"get_mut" || spelling == b"get_ref") && arguments.children.begin == arguments.children.end &&
            !has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false) {
            let is_mut = spelling == b"get_mut"
            if is_mut && super.super.super.generics.obligations.unpin_denied_product(context, product) {
                throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
            }
            if is_mut && super.super.super.generics.obligations.unpin_condition_unsatisfied(context, product, 0usize) {
                throw CheckError(CheckPhase.Type, callee.span, "unsatisfied Unpin condition")
            }
            if let present(place) = placed.as_view() {
                if is_mut && !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                    if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
            }
            let res = present(if is_mut { ValueType.Product(product) } else { ValueType.ReadProduct(product) })
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (spelling == b"last" || spelling == b"first") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty() {
            let opt_cp = if let present(pt) = context.types.store.identity_pointee(app.arguments[0usize]) {
                match pt {
                    Pointee.Scalar(s) => present(nylon_types.CopyPayload.Scalar(s)),
                    Pointee.Product(p) =>
                        present(if context.declarations[p.module_index].products[p.index].copyable {
                            nylon_types.CopyPayload.Product(p)
                        } else {
                            nylon_types.CopyPayload.ReadProduct(p)
                        }),
                    Pointee.Enumeration(e) =>
                        present(if context.declarations[e.module_index].enumerations[e.index].copyable {
                            nylon_types.CopyPayload.Enumeration(e)
                        } else {
                            nylon_types.CopyPayload.ReadEnumeration(e)
                        }),
                    Pointee.Store(tid) => present(nylon_types.CopyPayload.Store(tid)),
                    _ => none
                }
            } else { none }
            if let present(cp) = opt_cp {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let res = present(ValueType.Optional(cp))
                body.record(id, Fact(res, none, none))
                return ReceiverCall.Checked(res)
            }
        }
        // A generic `implements Ord` extension (e.g. `List<T>: Ord`) is materialized below; the
        // structural compare is only for products without a `cmp` of their own.
        if spelling == b"cmp" && arguments.children.end - arguments.children.begin == 1u32 &&
            (!sized || !has_generic_extension_member(context.types.store, context.sources, context.declarations,
                context.package_mounts, context.libraries, product, b"cmp".to_vec(), false)) {
            let arg0 = child(parsed, arguments, 0u32)
            let exp_arg = if !sized { ValueType.ReadByteProduct(product) } else { ValueType.ReadProduct(product) }
            let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
            if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
                let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
                let NominalType.Enumeration(ord_id) = *found {
                let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
                let cmp_flag = if !sized { 1u8 } else { 2u8 }
                body.record(id, Fact(res, present(Binding.Ext(37u8, cmp_flag, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, product, try name(bytes, parsed, member), false) {
            let method_name = try name(bytes, parsed, member)
            body.product_demand = present(ProductDemand.GenericMethod(product, take method_name, callee.span))
            throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
        }
        if (spelling == b"drop" || spelling == b"`drop`") &&
            context.declarations[product.module_index].products[product.index].destructor.is_present() {
            throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
        }
        if let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, false),
            context.declarations[decl.module_index].function_headers[decl.index].method_receiver.is_none() {
            throw CheckError(CheckPhase.Type, callee.span, "static associated function requires a type-qualified call")
        }
        if !body.required_constant && !returned_view && erased_owner(context, product),
            let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
            let present(shape) = context.types.store.identity_erased_shape(application.arguments[0usize]),
            let present((owner, slot, _)) = erased_method(context, shape, try name(bytes, parsed, member)) {
            let mutable = context.declarations[0usize].erased_shapes[owner].methods[slot].mutable
            let method_name = if mutable { b"deref_mut".to_vec() } else { b"deref".to_vec() }
            let present(projector) = try deref_projector(context, mut body, product, method_name, member.span) else {
                if mutable { throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut") }
                throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverMethod)
            }
            if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape) }
            let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
            let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
                explicit, reachable, projector_self)
            let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
            body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
            return ReceiverCall.Checked(try erased_call(context, mut body, id, base, member, arguments, reachable, shape, true))
        }
        if !returned_view,
            let present(projected) = try deref_receiver_target(context, mut body, callee, member, base, receiver_node,
                receiver_id, operand, placed, input, product, sized, explicit, reachable) {
            return ReceiverCall.Resolve(present(projected), false)
        }
        throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverMethod)
    }
    let function = read context.declarations[target.module_index].functions[target.index]
    if let present(access) = raw_receiver {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, receiver_node.span, "operation requires an unsafe block or unsafe function")
        }
        if !mode_is_mut(access) && !function.parameters.is_empty(),
            context.types.store.mut_product_place(function.parameters[0usize]).is_present() {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
        if !function.parameters.is_empty() && context.types.store.mut_product_place(function.parameters[0usize]).is_present(),
            let present(LoanMode.Shared) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
    }
    if returned_view && (function.result_source.is_present() || context.types.store.is_receiver_borrow(function.result) ||
        context.types.store.region_parameter_of(function.result).is_present() ||
        (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(function.result) { true } else { false })) {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape)
    }
    let input_type = function.parameters[0usize]
    if try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
        explicit, reachable, input_type) {
        value_receiver = true
    }
    ReceiverCall.Resolve(present(target), value_receiver)
}
