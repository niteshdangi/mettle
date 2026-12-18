import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeKind, Parsed, SyntaxNode }
import nylon_types.{ EnumId }
import super.super.super.interface_solving.interfaces
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, Declarations, FunctionHeader, GenericBounds, GenericCapture, NominalType, GenericLocal, GenericLoop, GenericMoves, GenericSignature, GenericType, SourceModule, child, name, node, ProductDemand, scalar_type, source_file }
import super.super.super.types.nominal_types.{ annotation_nominal, product_member }
import super.super.super.declaration.declaration_syntax.{ contains_generic_parameter, parameter_annotation }
import super.super.obligations.{ generic_obligations, has_resolved_obligations }
import super.super.specialization.substitution.{ generic_tuple_component }
import super.body_helpers.{ require_generic_type }
import super.generic_values.{ check_generic_value }
import super.signatures.{ gt_scalar }

fn generic_precheck_fallback(reason: CheckReason): bool {
    if reason.is(CheckReason.Unsupported) || reason.is(CheckReason.GenericPrecheck) ||
        reason.is(CheckReason.GenericArrayDemand) || reason.is(CheckReason.GenericOutcomeDemand) ||
        reason.is(CheckReason.GenericProductDemand) || reason.is(CheckReason.GenericEnumerationDemand) ||
        reason.is(CheckReason.GenericMethodDemand) || reason.is(CheckReason.GenericApplicationDemand) ||
        reason.is(CheckReason.TupleDemand) || reason.is(CheckReason.GenericWitnessDemand) ||
        reason.is(CheckReason.UnsupportedGenericArgument) || reason.is(CheckReason.UnsupportedGenericArray) ||
        reason.is(CheckReason.UnsupportedGenericAssignment) || reason.is(CheckReason.UnsupportedGenericBinary) ||
        reason.is(CheckReason.UnsupportedGenericBinding) || reason.is(CheckReason.UnsupportedGenericBody) ||
        reason.is(CheckReason.UnsupportedGenericCall) || reason.is(CheckReason.UnsupportedGenericCallable) ||
        reason.is(CheckReason.UnsupportedGenericCapture) || reason.is(CheckReason.UnsupportedGenericCast) ||
        reason.is(CheckReason.UnsupportedGenericConstArray) || reason.is(CheckReason.UnsupportedGenericConstant) ||
        reason.is(CheckReason.UnsupportedGenericConstructorField) || reason.is(CheckReason.UnsupportedGenericControlFlow) ||
        reason.is(CheckReason.UnsupportedGenericEffectPayload) || reason.is(CheckReason.UnsupportedGenericEnumVariant) ||
        reason.is(CheckReason.UnsupportedGenericFailure) || reason.is(CheckReason.UnsupportedGenericField) ||
        reason.is(CheckReason.UnsupportedGenericFor) ||
        reason.is(CheckReason.UnsupportedGenericIndex) || reason.is(CheckReason.UnsupportedGenericInterfaceArgument) ||
        reason.is(CheckReason.UnsupportedGenericLetElse) ||
        reason.is(CheckReason.UnsupportedGenericLoop) || reason.is(CheckReason.UnsupportedGenericMethod) ||
        reason.is(CheckReason.UnsupportedGenericObligation) || reason.is(CheckReason.UnsupportedGenericOptional) ||
        reason.is(CheckReason.UnsupportedGenericPattern) || reason.is(CheckReason.UnsupportedGenericPatternPayload) ||
        reason.is(CheckReason.UnsupportedGenericProduct) || reason.is(CheckReason.UnsupportedGenericProjection) ||
        reason.is(CheckReason.UnsupportedGenericRemap) || reason.is(CheckReason.UnsupportedGenericResult) ||
        reason.is(CheckReason.UnsupportedGenericSliceArgument) || reason.is(CheckReason.UnsupportedGenericSliceElement) ||
        reason.is(CheckReason.UnsupportedGenericTuple) || reason.is(CheckReason.UnsupportedGenericTypeArgument) ||
        reason.is(CheckReason.UnsupportedGenericUnary) || reason.is(CheckReason.UnsupportedGenericValue) ||
        reason.is(CheckReason.UnsupportedGenericView) { return true }
    false
}

internal fn check_generic_body<region r>(read context: Context<region r>, read header: FunctionHeader, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>): ProductDemand? throws CheckError {
    if header.method_receiver.is_present() { return none }
    for key in 0usize..signature.names.len() {
        let present(parameter) = signature.const_parameters.get(key) else { continue }
        if let present(initializer) = parameter.default_value {
            // Defaults that name parameters are evaluated only once their call arguments are known.
            if !(try contains_generic_parameter(context.source.bytes.as_slice(), context.source.syntax,
                node(context.source.syntax, initializer), signature.names)) {
                let _ = try super.super.super.declaration.constants.eval_nodes.scalar_expression(context, initializer, parameter.scalar)
            }
        }
    }
    if let GenericType.TupleResult(result) = signature.result {
        let parsed = read context.source.syntax
        let tuple = node(parsed, result)
        for position in tuple.children.begin..tuple.children.end {
            let _ = try generic_tuple_component(context, context.owner.module_index, signature,
                node(parsed, parsed.children[position as usize]))
        }
    }
    var moved = GenericMoves(with_capacity<bool>(signature.parameters.len()), List<GenericLocal>(), header.unsafe_call,
        List<List<usize>>(), none, List<GenericLoop>(), List<GenericCapture>())
    for _ in 0usize..signature.parameters.len() { moved.slots.push(false) }
    let expected = gt_scalar(signature.result)
    let actual = match take capture check_generic_value(context, signature, parameters, mut moved, header.body, true, false, expected) {
        success(value) => value,
        failure(error) => {
            let demand = core.mem.replace(mut moved.product_demand, none)
            if demand.is_present() { return take demand }
            // The generic pre-check covers only part of the language; a construct it cannot model yet
            // is still checked in full on each specialization, so it must not reject the program.
            if generic_precheck_fallback(error.reason) { return none }
            throw error
        }
    }
    let skip_unit_apply_result = if let GenericType.Store(rtid) = signature.result,
        rtid.same(nylon_types.store.records.TypeId.unit()),
        node(context.source.syntax, header.result).kind.is(NodeKind.TypeApply) { true } else { false }
    if !skip_unit_apply_result {
        try require_generic_type(context.types.store, actual, signature.result, node(context.source.syntax, header.body).span)
    }
    none
}

pub parent fn all_marker_obligations(read declarations: List<Declarations>, read bound: GenericBounds): bool {
    if !has_resolved_obligations(bound) { return true }
    for ob in generic_obligations(bound) {
        let nm = declarations[ob.contract.module_index].interfaces.declaration_name(ob.contract.index)
        let is_marker = nm == b"Unpin" || nm == b"UnwindSafe" || nm == b"RefUnwindSafe" ||
            nm == b"Transferable" || nm == b"Shareable" || nm == b"Freeze" || nm == b"Copy" || nm == b"Thin"
        if !is_marker { return false }
    }
    true
}

pub parent fn require_generic_marker_bounds(read required: GenericBounds, read supplied: GenericBounds, span: Span): Unit throws CheckError {
    if required.transferable && !supplied.transferable {
        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Transferable'")
    }
    if required.shareable && !supplied.shareable {
        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Shareable'")
    }
    if required.unpin && !supplied.unpin {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
    }
    if required.freeze && !supplied.freeze {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
    }
    if required.thin && !supplied.thin {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin")
    }
}

fn tokens_contain_word(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, read word: [u8]): bool {
    for ti in item.tokens.begin..item.tokens.end {
        let sp = parsed.tokens[ti as usize].span
        if read bytes[sp.begin as usize..sp.end as usize] == word { return true }
    }
    false
}

fn check_pin_new_calls_in_method(read bytes: [u8], read parsed: Parsed, body: SyntaxNode,
    read param_types: Map<List<u8>, List<u8>>, read parent_params: Set<List<u8>>,
    read parent_unpin: Set<List<u8>>, read local_unpin: Set<List<u8>>): Unit throws CheckError {
    var stack = List<SyntaxNode>()
    stack.push(body)
    while !stack.is_empty() {
        let cur = stack.pop().or_panic()
        if cur.kind.is(NodeKind.Call) && cur.children.end - cur.children.begin >= 2u32 {
            let callee = node(parsed, child(parsed, cur, 0u32))
            let args = node(parsed, child(parsed, cur, 1u32))
            if callee.kind.is(NodeKind.Field) && callee.children.end - callee.children.begin == 2u32 {
                let method_node = node(parsed, child(parsed, callee, 1u32))
                if let success(mname) = take capture name(bytes, parsed, method_node) {
                    if mname.as_slice() == b"new" {
                        let base = node(parsed, child(parsed, callee, 0u32))
                        let base_is_pin = if base.kind.is(NodeKind.Name) {
                            if let success(bn) = take capture name(bytes, parsed, base) { bn.as_slice() == b"Pin" } else { false }
                        } else if base.kind.is(NodeKind.Field) && base.children.end - base.children.begin == 2u32 {
                            if let success(bn) = take capture name(bytes, parsed, node(parsed, child(parsed, base, 1u32))) {
                                bn.as_slice() == b"Pin"
                            } else { false }
                        } else { false }
                        if base_is_pin && args.children.end - args.children.begin == 1u32 {
                            var arg_node = node(parsed, child(parsed, args, 0u32))
                            while (arg_node.kind.is(NodeKind.Group) || arg_node.kind.is(NodeKind.Unary)) &&
                                arg_node.children.end > arg_node.children.begin {
                                arg_node = node(parsed, child(parsed, arg_node, 0u32))
                            }
                            if arg_node.kind.is(NodeKind.Name) {
                                if let success(aname) = take capture name(bytes, parsed, arg_node) {
                                    if let present(ty_name) = param_types.get(aname) {
                                        if parent_params.contains(ty_name.as_slice().to_vec()) &&
                                            !parent_unpin.contains(ty_name.as_slice().to_vec()) &&
                                            !local_unpin.contains(ty_name.as_slice().to_vec()) {
                                            throw CheckError(CheckPhase.Type, cur.span, "invalid primitive operation or operand types")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        for ci in cur.children.begin..cur.children.end {
            stack.push(node(parsed, parsed.children[ci as usize]))
        }
    }
}

fn check_generic_ext_match_return(read sources: List<SourceModule>, read declarations: List<Declarations>,
    scope_idx: usize, read bytes: [u8], read parsed: Parsed, body: SyntaxNode,
    read field_enums: Map<List<u8>, (EnumId, List<List<u8>>)>,
    read ext_params: Set<List<u8>>, read ret_name: [u8]): Unit throws CheckError {
    var stack = List<SyntaxNode>()
    stack.push(body)
    while !stack.is_empty() {
        let cur = stack.pop().or_panic()
        if cur.kind.is(NodeKind.Match) && cur.children.end > cur.children.begin {
            let scrut = node(parsed, child(parsed, cur, 0u32))
            if scrut.kind.is(NodeKind.Field) && scrut.children.end - scrut.children.begin == 2u32 {
                let sbase = node(parsed, child(parsed, scrut, 0u32))
                let sfield = node(parsed, child(parsed, scrut, 1u32))
                if sbase.kind.is(NodeKind.Name) {
                    if let success(bn) = take capture name(bytes, parsed, sbase) {
                        if bn.as_slice() == b"self" {
                            if let success(fnm) = take capture name(bytes, parsed, sfield) {
                                if let present(entry) = field_enums.get(fnm) {
                                    let enum_id = entry.0
                                    let enum_decl = read declarations[enum_id.module_index].enumerations[enum_id.index]
                                    let enum_src = source_file(sources, enum_id.module_index)
                                    let enum_parsed = read enum_src.syntax
                                    let enum_bytes = enum_src.bytes.as_slice()
                                    for ai in (cur.children.begin + 1u32)..cur.children.end {
                                        let arm = node(parsed, parsed.children[ai as usize])
                                        if !arm.kind.is(NodeKind.Arm) || arm.children.end - arm.children.begin < 2u32 { continue }
                                        let pat = node(parsed, child(parsed, arm, 0u32))
                                        let arm_expr_raw = node(parsed, parsed.children[(arm.children.end - 1u32) as usize])
                                        var arm_expr = arm_expr_raw
                                        while arm_expr.kind.is(NodeKind.Group) && arm_expr.children.end > arm_expr.children.begin {
                                            arm_expr = node(parsed, child(parsed, arm_expr, 0u32))
                                        }
                                        if !arm_expr.kind.is(NodeKind.Name) { continue }
                                        if !pat.kind.is(NodeKind.PatternVariant) || pat.children.end <= pat.children.begin { continue }
                                        let vpath = node(parsed, child(parsed, pat, 0u32))
                                        let vname_node = if vpath.kind.is(NodeKind.Field) && vpath.children.end - vpath.children.begin == 2u32 {
                                            node(parsed, child(parsed, vpath, 1u32))
                                        } else { vpath }
                                        let success(vname) = take capture name(bytes, parsed, vname_node) else { continue }
                                        let present(vidx) = enum_decl.variant_indices.get(vname) else { continue }
                                        let variant = read enum_decl.variants[*vidx]
                                        let success(expr_name) = take capture name(bytes, parsed, arm_expr) else { continue }
                                        let pat_payload_count = (pat.children.end - pat.children.begin - 1u32) as usize
                                        let var_payload_count = (variant.fields.end - variant.fields.begin) as usize
                                        if pat_payload_count != var_payload_count { continue }
                                        for pi in 0usize..pat_payload_count {
                                            let pnode = node(parsed, parsed.children[(pat.children.begin + 1u32 + pi as u32) as usize])
                                            if !pnode.kind.is(NodeKind.Name) { continue }
                                            let success(pname) = take capture name(bytes, parsed, pnode) else { continue }
                                            if pname.as_slice() != expr_name.as_slice() { continue }
                                            let field_ann = node(enum_parsed, enum_parsed.children[(variant.fields.begin + pi as u32) as usize])
                                            if field_ann.kind.is(NodeKind.TypeName) && field_ann.children.end - field_ann.children.begin == 1u32 {
                                                let success(raw_ty) = take capture name(enum_bytes, enum_parsed, node(enum_parsed, child(enum_parsed, field_ann, 0u32))) else { continue }
                                                var sub_ty = raw_ty
                                                for epi in 0usize..enum_decl.parameters.len() {
                                                    if epi < entry.1.len() && enum_decl.parameters[epi].name.as_slice() == sub_ty.as_slice() {
                                                        sub_ty = entry.1[epi].as_slice().to_vec()
                                                        break
                                                    }
                                                }
                                                if ext_params.contains(sub_ty.as_slice().to_vec()) && sub_ty.as_slice() != ret_name {
                                                    throw CheckError(CheckPhase.Type, arm.span, "return value does not match the function return type")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        for ci in cur.children.begin..cur.children.end {
            stack.push(node(parsed, parsed.children[ci as usize]))
        }
    }
}

internal fn check_generic_product_and_extension_methods(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for scope_idx in 0usize..sources.len() {
        if sources[scope_idx].package_index != sources[0usize].package_index { continue }
        let source = source_file(sources, scope_idx)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[scope_idx].package_index]
        // Part A: inherent generic extensions matching generic enum fields against scalar return types.
        for ei in 0usize..declarations[scope_idx].generic_extensions.len() {
            let ext_node = node(parsed, declarations[scope_idx].generic_extensions[ei].id)
            if tokens_contain_word(bytes, parsed, ext_node, b"implements") { continue }
            var ext_params = Set<List<u8>>()
            var target_apply: SyntaxNode? = none
            var ext_body: SyntaxNode? = none
            for ci in ext_node.children.begin..ext_node.children.end {
                let ch = node(parsed, parsed.children[ci as usize])
                if ch.kind.is(NodeKind.GenericParameters) {
                    for gi in ch.children.begin..ch.children.end {
                        let gp = node(parsed, parsed.children[gi as usize])
                        if gp.children.end > gp.children.begin {
                            if let success(gname) = take capture name(bytes, parsed, node(parsed, child(parsed, gp, 0u32))) {
                                let _ = ext_params.insert(gname.as_slice().to_vec())
                            }
                        }
                    }
                } else if target_apply.is_none() && ch.kind.is(NodeKind.TypeApply) {
                    target_apply = present(ch)
                } else if ch.kind.is(NodeKind.Block) || ch.kind.is(NodeKind.Members) {
                    ext_body = present(ch)
                }
            }
            let present(tapp) = target_apply else { continue }
            if tapp.children.end - tapp.children.begin < 2u32 { continue }
            let thead = node(parsed, child(parsed, tapp, 0u32))
            let targs = node(parsed, child(parsed, tapp, 1u32))
            let success(present(NominalType.Product(prod_id))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, scope_idx, thead) else { continue }
            let prod = read declarations[prod_id.module_index].products[prod_id.index]
            var prod_param_map = Map<List<u8>, List<u8>>()
            var arg_idx = 0usize
            for tai in targs.children.begin..targs.children.end {
                let targ = node(parsed, parsed.children[tai as usize])
                if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
                let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
                    node(parsed, child(parsed, targ, 0u32))
                } else { targ }
                if arg_idx < prod.parameters.len() && inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                    if let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, inner, 0u32))) {
                        let _ = prod_param_map.insert(prod.parameters[arg_idx].name.as_slice().to_vec(), aname.as_slice().to_vec())
                    }
                }
                arg_idx += 1usize
            }
            let prod_src = source_file(sources, prod_id.module_index)
            let prod_parsed = read prod_src.syntax
            let prod_bytes = prod_src.bytes.as_slice()
            let prod_mounts = read mounts[sources[prod_id.module_index].package_index]
            var field_enums = Map<List<u8>, (EnumId, List<List<u8>>)>()
            for fi in prod.members.children.begin..prod.members.children.end {
                let fnode = node(prod_parsed, prod_parsed.children[fi as usize])
                if fnode.kind.is(NodeKind.Function) || fnode.kind.is(NodeKind.Destructor) { continue }
                let success((fname, fann, _)) = take capture product_member(prod_bytes, prod_parsed, fnode) else { continue }
                if !fann.kind.is(NodeKind.TypeApply) || fann.children.end - fann.children.begin < 2u32 { continue }
                let fhead = node(prod_parsed, child(prod_parsed, fann, 0u32))
                let fargs = node(prod_parsed, child(prod_parsed, fann, 1u32))
                let success(present(NominalType.Enumeration(enum_id))) = capture annotation_nominal(sources, declarations,
                    prod_mounts, libraries, prod_id.module_index, fhead) else { continue }
                var sub_args = List<List<u8>>()
                for fai in fargs.children.begin..fargs.children.end {
                    let fa = node(prod_parsed, prod_parsed.children[fai as usize])
                    if fa.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let fi_inner = if fa.kind.is(NodeKind.TypeArgument) && fa.children.end - fa.children.begin == 1u32 {
                        node(prod_parsed, child(prod_parsed, fa, 0u32))
                    } else { fa }
                    if fi_inner.kind.is(NodeKind.TypeName) && fi_inner.children.end - fi_inner.children.begin == 1u32 {
                        if let success(raw) = take capture name(prod_bytes, prod_parsed, node(prod_parsed, child(prod_parsed, fi_inner, 0u32))) {
                            if let present(mapped) = prod_param_map.get(raw) { sub_args.push(mapped.as_slice().to_vec()) }
                            else { sub_args.push(raw.as_slice().to_vec()) }
                        }
                    }
                }
                let _ = field_enums.insert(take fname, (enum_id, take sub_args))
            }
            if field_enums.is_empty() { continue }
            let members_parent = if let present(eb) = ext_body { eb } else { ext_node }
            for mi in members_parent.children.begin..members_parent.children.end {
                let fn_node = node(parsed, parsed.children[mi as usize])
                if !fn_node.kind.is(NodeKind.Function) { continue }
                var ret_scalar_name = List<u8>()
                var fn_body: SyntaxNode? = none
                for fci in fn_node.children.begin..fn_node.children.end {
                    let fch = node(parsed, parsed.children[fci as usize])
                    if fch.kind.is(NodeKind.TypeName) && fch.children.end - fch.children.begin == 1u32 {
                        if let success(_) = capture scalar_type(bytes, fch) {
                            if let success(rnm) = take capture name(bytes, parsed, node(parsed, child(parsed, fch, 0u32))) {
                                ret_scalar_name = rnm.as_slice().to_vec()
                            }
                        }
                    } else if fch.kind.is(NodeKind.Block) {
                        fn_body = present(fch)
                    }
                }
                if !ret_scalar_name.is_empty() {
                    if let present(fb) = fn_body {
                        try check_generic_ext_match_return(sources, declarations, scope_idx, bytes, parsed, fb,
                            field_enums, ext_params, ret_scalar_name.as_slice())
                    }
                }
            }
        }
        // Part B: generic product member methods — method-local `where T = U` with `U: Unpin`
        // must not leak `Unpin` to sibling methods on the same generic product.
        for pi in 0usize..declarations[scope_idx].products.len() {
            let prod = read declarations[scope_idx].products[pi]
            if prod.parameters.is_empty() || prod.application.is_present() { continue }
            var parent_params = Set<List<u8>>()
            var parent_unpin = Set<List<u8>>()
            for gi in 0usize..prod.parameters.len() {
                let pname = prod.parameters[gi].name.as_slice().to_vec()
                let _ = parent_params.insert(pname.as_slice().to_vec())
                if let present(bnode_id) = prod.parameters[gi].bound {
                    if tokens_contain_word(bytes, parsed, bnode_id, b"Unpin") {
                        let _ = parent_unpin.insert(take pname)
                    }
                }
            }
            for mi in prod.members.children.begin..prod.members.children.end {
                let member = node(parsed, parsed.children[mi as usize])
                if !member.kind.is(NodeKind.Function) { continue }
                var method_unpin = Set<List<u8>>()
                var local_unpin = Set<List<u8>>()
                var param_types = Map<List<u8>, List<u8>>()
                var mbody: SyntaxNode? = none
                for mci in member.children.begin..member.children.end {
                    let mch = node(parsed, parsed.children[mci as usize])
                    if mch.kind.is(NodeKind.GenericParameters) {
                        for gi in mch.children.begin..mch.children.end {
                            let gp = node(parsed, parsed.children[gi as usize])
                            if gp.children.end > gp.children.begin && tokens_contain_word(bytes, parsed, gp, b"Unpin") {
                                if let success(gn) = take capture name(bytes, parsed, node(parsed, child(parsed, gp, 0u32))) {
                                    let _ = method_unpin.insert(gn.as_slice().to_vec())
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Parameters) {
                        for ppi in mch.children.begin..mch.children.end {
                            let pnode = node(parsed, parsed.children[ppi as usize])
                            let poff = parameter_annotation(parsed, pnode)
                            if poff > 0u32 && (pnode.children.end - pnode.children.begin) > poff {
                                let pnm_node = node(parsed, child(parsed, pnode, 0u32))
                                let pty_node = node(parsed, child(parsed, pnode, poff))
                                if pty_node.kind.is(NodeKind.TypeName) && pty_node.children.end - pty_node.children.begin == 1u32 {
                                    if let success(pnm) = take capture name(bytes, parsed, pnm_node) {
                                        if let success(ptyn) = take capture name(bytes, parsed, node(parsed, child(parsed, pty_node, 0u32))) {
                                            let _ = param_types.insert(pnm.as_slice().to_vec(), ptyn.as_slice().to_vec())
                                        }
                                    }
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Constraints) {
                        for wi in mch.children.begin..mch.children.end {
                            let wpred = node(parsed, parsed.children[wi as usize])
                            if wpred.children.end - wpred.children.begin == 2u32 && tokens_contain_word(bytes, parsed, wpred, b"=") {
                                let lhs = node(parsed, child(parsed, wpred, 0u32))
                                let rhs = node(parsed, child(parsed, wpred, 1u32))
                                if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 &&
                                    rhs.kind.is(NodeKind.TypeName) && rhs.children.end - rhs.children.begin == 1u32 {
                                    if let success(ln) = take capture name(bytes, parsed, node(parsed, child(parsed, lhs, 0u32))) {
                                        if let success(rn) = take capture name(bytes, parsed, node(parsed, child(parsed, rhs, 0u32))) {
                                            if method_unpin.contains(rn.as_slice().to_vec()) {
                                                let _ = local_unpin.insert(ln.as_slice().to_vec())
                                            } else if method_unpin.contains(ln.as_slice().to_vec()) {
                                                let _ = local_unpin.insert(rn.as_slice().to_vec())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Block) {
                        mbody = present(mch)
                    }
                }
                if let present(mb) = mbody {
                    try check_pin_new_calls_in_method(bytes, parsed, mb, param_types, parent_params, parent_unpin, local_unpin)
                }
            }
        }
    }
}
