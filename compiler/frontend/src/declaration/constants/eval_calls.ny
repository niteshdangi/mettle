import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, text_literal }
import nylon_types.{ EnumId, Scalar }
import super.super.super.{ source_file, Binding, BodyFacts, CheckError, CheckPhase, Constant, IntegerMethod, SourceModule, child, name, node, primitive_scalar, scalar_type, unsupported }
import super.{ EvalState, EvalValue }
import super.arithmetic.{ evaluated_binary }
import super.eval_expressions.{ extract_type_arg_names, resolve_type_env }
import super.eval_nodes.{ eval_node }
import super.eval_values.{ clone_eval, eval_bits }
import super.lookup.{ find_const_fn, find_enum_variant, find_extend_const_fn, find_non_const_fn, find_product_field_names, resolve_module_step }

fn eval_special_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode,
    read arg_vals: List<EvalValue>, read arg_names: List<List<u8>?>,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue? throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if !path.kind.is(NodeKind.Field) { return none }
    let base_id = child(parsed, path, 0u32)
    let base_node = node(parsed, base_id)
    let mem_node = node(parsed, child(parsed, path, 1u32))
    let msp = read bytes[mem_node.span.begin as usize..mem_node.span.end as usize]
    if base_node.kind.is(NodeKind.Field) {
        let root_sp = read bytes[node(parsed, child(parsed, base_node, 0u32)).span.begin as usize..node(parsed, child(parsed, base_node, 0u32)).span.end as usize]
        let mid_sp = read bytes[node(parsed, child(parsed, base_node, 1u32)).span.begin as usize..node(parsed, child(parsed, base_node, 1u32)).span.end as usize]
        if (root_sp == b"core" || root_sp == b"super") && mid_sp == b"panic" && msp == b"panic" {
            state.panic_direct = true
            throw CheckError(CheckPhase.Constant, item.span, "panic during constant evaluation")
        }
        if root_sp == b"core" && mid_sp == b"hint" {
            if msp == b"assert_unchecked" && arg_vals.len() == 1usize {
                let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
                if bits == 0u128 {
                    throw CheckError(CheckPhase.Constant, item.span, "assert_unchecked precondition is false")
                }
                return present(EvalValue.Bits(Scalar.Unit, 0u128))
            }
            if msp == b"cold_path" {
                return present(EvalValue.Bits(Scalar.Unit, 0u128))
            }
        }
        if root_sp == b"core" && mid_sp == b"ptr" && (msp == b"null" || msp == b"null_mut") && arg_vals.is_empty() {
            return present(EvalValue.NullPtr)
        }
        if root_sp == b"core" && mid_sp == b"slice" && msp == b"data" && arg_vals.len() == 1usize {
            match read arg_vals[0usize] {
                EvalValue.Bytes(bs) => { return present(EvalValue.BytePtr(false, 0usize, bs.as_slice().to_vec())) },
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.BytePtr(false, 0usize, take bs))
                },
                _ => {}
            }
        }
        if root_sp == b"core" && mid_sp == b"cell" && msp == b"new" && arg_vals.len() == 1usize {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
    }
    if base_node.kind.is(NodeKind.GenericApply) {
        let gbase = node(parsed, child(parsed, base_node, 0u32))
        let gleaf = if gbase.kind.is(NodeKind.Field) {
            let gn = node(parsed, child(parsed, gbase, 1u32))
            read bytes[gn.span.begin as usize..gn.span.end as usize]
        } else {
            read bytes[gbase.span.begin as usize..gbase.span.end as usize]
        }
        if gleaf == b"MaybeUninit" && msp == b"uninit" && arg_vals.is_empty() {
            return present(EvalValue.Uninit)
        }
        if gleaf == b"UnsafeCell" && msp == b"new" && arg_vals.len() == 1usize {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
    }
    if base_node.kind.is(NodeKind.Field) && msp == b"uninit" && arg_vals.is_empty() {
        let leaf_node = node(parsed, child(parsed, base_node, 1u32))
        if read bytes[leaf_node.span.begin as usize..leaf_node.span.end as usize] == b"MaybeUninit" {
            return present(EvalValue.Uninit)
        }
    }
    if base_node.kind.is(NodeKind.Field) && msp == b"new" && arg_vals.len() == 1usize {
        let kind_node = node(parsed, child(parsed, base_node, 1u32))
        let kw = read bytes[kind_node.span.begin as usize..kind_node.span.end as usize]
        if kw == b"UnsafeCell" {
            return present(EvalValue.UnsafeCellVal(true, alloc.vec.from_array([clone_eval(read arg_vals[0usize])])))
        }
        let parent_node = node(parsed, child(parsed, base_node, 0u32))
        if parent_node.kind.is(NodeKind.Field),
            read bytes[node(parsed, child(parsed, parent_node, 1u32)).span.begin as usize..node(parsed, child(parsed, parent_node, 1u32)).span.end as usize] == b"atomic",
            let present(sc) = atomic_scalar_from_name(kw) {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            let masked = if sc.is(Scalar.Bool) { (bits != 0u128) as u128 } else { bits & sc.integer_mask() }
            return present(EvalValue.Bits(sc, masked))
        }
    }
    if msp == b"as_mut_ptr" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            let is_init = match read recv { EvalValue.Uninit => false, _ => true }
            return present(EvalValue.SlotPtr(true, is_init))
        }
    }
    if msp == b"assume_init" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let EvalValue.Uninit = recv {
                throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
            }
            return present(clone_eval(read recv))
        }
    }
    if msp == b"into_inner" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let EvalValue.UnsafeCellVal(inited, inner) = recv {
                if !inited || inner.is_empty() {
                    throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                }
                return present(clone_eval(read inner[0usize]))
            }
        }
    }
    if msp == b"replace" && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.NullPtr => {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                },
                EvalValue.SlotPtr(writable, inited) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if !inited {
                        throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                    }
                    return present(clone_eval(read arg_vals[0usize]))
                },
                EvalValue.LocalView(writable, inner) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if !inner.is_empty() { return present(clone_eval(read inner[0usize])) }
                    return present(EvalValue.Unit)
                },
                EvalValue.BytePtr(writable, off, bs) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if off >= bs.len() {
                        throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                    }
                    return present(EvalValue.Bits(Scalar.U8, bs[off] as u128))
                },
                _ => {}
            }
        }
    }
    if msp == b"as_bytes" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.Bytes(take bs))
                },
                EvalValue.Bytes(bs) => { return present(EvalValue.Bytes(bs.as_slice().to_vec())) },
                _ => {}
            }
        }
    }
    if msp == b"len" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.Bytes(bs) => { return present(EvalValue.Bits(Scalar.Usize, bs.len() as u128)) },
                EvalValue.Array(elems) => { return present(EvalValue.Bits(Scalar.Usize, elems.len() as u128)) },
                EvalValue.Text(m, sp) => {
                    var diag = Diagnostics()
                    let s = source_file(sources, m).bytes.as_slice()
                    let bs = text_literal(read s[sp.begin as usize..sp.end as usize], sp, mut diag).or(List<u8>())
                    return present(EvalValue.Bits(Scalar.Usize, bs.len() as u128))
                },
                _ => {}
            }
        }
    }
    if msp == b"add" && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.BytePtr(w, off, bs) => {
                    let (_, delta) = try eval_bits(read arg_vals[0usize], item.span)
                    return present(EvalValue.BytePtr(w, off + (delta as usize), bs.as_slice().to_vec()))
                },
                EvalValue.NullPtr => { return present(EvalValue.NullPtr) },
                _ => {}
            }
        }
    }
    if (msp == b"cast_mut" || msp == b"cast_const" || msp == b"cast") && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            match read recv {
                EvalValue.BytePtr(_, _, _) | EvalValue.LocalView(_, _) | EvalValue.NullPtr | EvalValue.SlotPtr(_, _) => {
                    return present(clone_eval(read recv))
                },
                _ => {}
            }
        }
    }
    if msp == b"wrapping_neg" && arg_vals.is_empty() {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth) {
            if let success((sc, lbits)) = capture eval_bits(read recv, item.span), sc.integer_width() != 0u32 {
                return present(EvalValue.Bits(sc, (0u128.wrapping_sub(lbits)) & sc.integer_mask()))
            }
        }
    }
    if (msp == b"checked_add" || msp == b"checked_sub" || msp == b"checked_mul") && arg_vals.len() == 1usize {
        if let success(recv) = take capture eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, base_id, mut env, mut returning, depth),
            let success((sc, lbits)) = capture eval_bits(read recv, item.span),
            sc.integer_width() != 0u32 {
            let (_, rbits) = try eval_bits(read arg_vals[0usize], item.span)
            let op = if msp == b"checked_add" { b"+" } else if msp == b"checked_sub" { b"-" } else { b"*" }
            return present(match capture evaluated_binary(op, sc, sc, lbits, rbits, item.span, depth) {
                success(res) => EvalValue.Optional(true, alloc.vec.from_array([EvalValue.Bits(sc, res)])),
                failure(_) => EvalValue.Optional(false, List<EvalValue>())
            })
        }
    }
    if (msp == b"from_ref" || msp == b"from_mut") && arg_vals.len() == 1usize,
        try is_ptr_or_nonnull_base(bytes, parsed, base_node) {
        let is_mut = msp == b"from_mut"
        let arg0 = clone_eval(read arg_vals[0usize])
        return present(match take arg0 {
            EvalValue.LocalView(w, inner) => EvalValue.LocalView(w && is_mut, take inner),
            other => other
        })
    }
    if base_node.kind.is(NodeKind.Name) && arg_vals.len() == 1usize {
        let bsp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
        if (bsp == b"f32" || bsp == b"f64") && msp == b"from_bits" {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            return present(EvalValue.Bits(if bsp == b"f32" { Scalar.F32 } else { Scalar.F64 }, bits))
        }
        if let present(sc) = primitive_scalar(bsp), sc.integer_width() != 0u32 && (msp == b"from_be" || msp == b"from_le") {
            let (_, bits) = try eval_bits(read arg_vals[0usize], item.span)
            let masked = bits & sc.integer_mask()
            let out_bits = if msp == b"from_be" {
                let byte_count = (sc.integer_width() / 8u32) as usize
                var swapped = 0u128
                for bi in 0usize..byte_count {
                    let byte_val = (masked >> ((bi * 8usize) as u32)) & 0xffu128
                    swapped = swapped | (byte_val << (((byte_count - 1usize - bi) * 8usize) as u32))
                }
                swapped
            } else { masked }
            return present(EvalValue.Bits(sc, out_bits))
        }
    }
    if base_node.kind.is(NodeKind.Projection) && base_node.children.end - base_node.children.begin >= 2u32 {
        let p_ty_node = node(parsed, child(parsed, base_node, 0u32))
        let p_if_node = node(parsed, child(parsed, base_node, 1u32))
        let raw_ty = read bytes[p_ty_node.span.begin as usize..p_ty_node.span.end as usize]
        let resolved_ty = resolve_type_env(state.type_env, raw_ty)
        let iface_sp = read bytes[p_if_node.span.begin as usize..p_if_node.span.end as usize]
        if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, module_index, resolved_ty.as_slice(), iface_sp, msp) {
            let targs = extract_type_arg_names(bytes, parsed, callee)
            return present(try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth))
        }
    }
    if base_node.kind.is(NodeKind.Name) {
        let base_name = try name(bytes, parsed, base_node)
        let mem_name = try name(bytes, parsed, mem_node)
        if let present(disc) = try find_enum_variant(sources, module_index, base_name.as_slice(), mem_name.as_slice()) {
            var copied_vals = with_capacity<EvalValue>(arg_vals.len())
            for av in arg_vals.as_slice() { copied_vals.push(clone_eval(av)) }
            var all_named = !arg_names.is_empty()
            var unwrapped_names = List<List<u8>>()
            for nm in arg_names.as_slice() {
                if let present(n) = nm.as_view() { unwrapped_names.push(n.as_slice().to_vec()) }
                else { all_named = false; break }
            }
            if all_named && unwrapped_names.len() == copied_vals.len() {
                return present(EvalValue.NamedEnum(module_index, take mem_name, disc, take unwrapped_names, take copied_vals))
            }
            return present(EvalValue.Enum(module_index, take mem_name, disc, take copied_vals))
        }
        let resolved_owner = resolve_type_env(state.type_env, base_name.as_slice())
        if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, module_index, resolved_owner.as_slice(), b"", mem_name.as_slice()) {
            let targs = extract_type_arg_names(bytes, parsed, callee)
            return present(try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth))
        }
    }
    none
}

// The message for a float method (receiver_calls.scalar_receivers.float_method_opcode) that constant evaluation
// does not compute.
fn unavailable_float_method(op: u8): read Text from static {
    if op == 0u8 {
        "call to non-const or unavailable float method 'is_nan'"
    } else if op == 1u8 {
        "call to non-const or unavailable float method 'is_infinite'"
    } else if op == 2u8 {
        "call to non-const or unavailable float method 'is_finite'"
    } else if op == 3u8 {
        "call to non-const or unavailable float method 'is_subnormal'"
    } else if op == 4u8 {
        "call to non-const or unavailable float method 'is_normal'"
    } else if op == 5u8 {
        "call to non-const or unavailable float method 'is_sign_negative'"
    } else if op == 6u8 {
        "call to non-const or unavailable float method 'is_sign_positive'"
    } else if op == 7u8 {
        "call to non-const or unavailable float method 'abs'"
    } else if op == 8u8 {
        "call to non-const or unavailable float method 'sqrt'"
    } else if op == 9u8 {
        "call to non-const or unavailable float method 'floor'"
    } else if op == 10u8 {
        "call to non-const or unavailable float method 'ceil'"
    } else if op == 11u8 {
        "call to non-const or unavailable float method 'trunc'"
    } else if op == 12u8 {
        "call to non-const or unavailable float method 'round'"
    } else if op == 13u8 {
        "call to non-const or unavailable float method 'round_ties_even'"
    } else if op == 14u8 {
        "call to non-const or unavailable float method 'sin'"
    } else if op == 15u8 {
        "call to non-const or unavailable float method 'cos'"
    } else if op == 16u8 {
        "call to non-const or unavailable float method 'exp'"
    } else if op == 17u8 {
        "call to non-const or unavailable float method 'exp2'"
    } else if op == 18u8 {
        "call to non-const or unavailable float method 'ln'"
    } else if op == 19u8 {
        "call to non-const or unavailable float method 'log2'"
    } else if op == 20u8 {
        "call to non-const or unavailable float method 'log10'"
    } else if op == 21u8 {
        "call to non-const or unavailable float method 'tan'"
    } else if op == 22u8 {
        "call to non-const or unavailable float method 'asin'"
    } else if op == 23u8 {
        "call to non-const or unavailable float method 'acos'"
    } else if op == 24u8 {
        "call to non-const or unavailable float method 'atan'"
    } else if op == 25u8 {
        "call to non-const or unavailable float method 'sinh'"
    } else if op == 26u8 {
        "call to non-const or unavailable float method 'cosh'"
    } else if op == 27u8 {
        "call to non-const or unavailable float method 'tanh'"
    } else if op == 28u8 {
        "call to non-const or unavailable float method 'asinh'"
    } else if op == 29u8 {
        "call to non-const or unavailable float method 'acosh'"
    } else if op == 30u8 {
        "call to non-const or unavailable float method 'atanh'"
    } else if op == 31u8 {
        "call to non-const or unavailable float method 'exp_m1'"
    } else if op == 32u8 {
        "call to non-const or unavailable float method 'ln_1p'"
    } else if op == 33u8 {
        "call to non-const or unavailable float method 'cbrt'"
    } else if op == 34u8 {
        "call to non-const or unavailable float method 'fract'"
    } else if op == 35u8 {
        "call to non-const or unavailable float method 'recip'"
    } else if op == 36u8 {
        "call to non-const or unavailable float method 'signum'"
    } else if op == 37u8 {
        "call to non-const or unavailable float method 'to_degrees'"
    } else if op == 38u8 {
        "call to non-const or unavailable float method 'to_radians'"
    } else if op == 39u8 {
        "call to non-const or unavailable float method 'next_up'"
    } else if op == 40u8 {
        "call to non-const or unavailable float method 'next_down'"
    } else if op == 41u8 {
        "call to non-const or unavailable float method 'copysign'"
    } else if op == 42u8 {
        "call to non-const or unavailable float method 'powf'"
    } else if op == 43u8 {
        "call to non-const or unavailable float method 'log'"
    } else if op == 44u8 {
        "call to non-const or unavailable float method 'atan2'"
    } else if op == 45u8 {
        "call to non-const or unavailable float method 'hypot'"
    } else if op == 46u8 {
        "call to non-const or unavailable float method 'min'"
    } else if op == 47u8 {
        "call to non-const or unavailable float method 'max'"
    } else if op == 48u8 {
        "call to non-const or unavailable float method 'div_euclid'"
    } else if op == 49u8 {
        "call to non-const or unavailable float method 'rem_euclid'"
    } else if op == 50u8 {
        "call to non-const or unavailable float method 'midpoint'"
    } else if op == 51u8 {
        "call to non-const or unavailable float method 'powi'"
    } else {
        "call to non-const or unavailable float method"
    }
}

pub parent fn eval_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if let present(fact) = fact_opt {
        if let present(Binding.Abort) = fact.binding {
            throw CheckError(CheckPhase.Constant, item.span, "unreachable_unchecked reached during constant evaluation")
        }
        if let present(Binding.IntegerMethod(method)) = fact.binding {
            let recv_id = child(parsed, callee, 0u32)
            let recv = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, recv_id, mut env, mut returning, depth)
            let (scalar, left) = try eval_bits(read recv, item.span)
            if let IntegerMethod.TrailingZeros = method {
                return EvalValue.Bits(Scalar.U32, (if left == 0u128 { scalar.integer_width() } else { left.trailing_zeros() }) as u128)
            }
            let arg = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, arguments, 0u32), mut env, mut returning, depth)
            let (_, bits) = try eval_bits(read arg, item.span)
            let value = match method {
                IntegerMethod.WrappingAdd => left.wrapping_add(bits),
                IntegerMethod.WrappingSub => left.wrapping_sub(bits),
                IntegerMethod.WrappingMul => left.wrapping_mul(bits),
                IntegerMethod.RotateRight => {
                    let width = scalar.integer_width()
                    let count = bits as u32 % width
                    if count == 0u32 { left } else { (left >> count) | (left << (width - count)) }
                },
                IntegerMethod.TrailingZeros => 0u128
            }
            return EvalValue.Bits(scalar, value & scalar.integer_mask())
        }
        // A float method on a float receiver (receiver_calls.scalar_receivers.float_method_opcode): `clamp` and
        // `clone` evaluate; any other is not available in a constant.
        if let present(Binding.Ext(44u8, op, recv_id, low_id, high_id)) = fact.binding {
            let recv = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, recv_id, mut env, mut returning, depth)
            let (scalar, value) = try eval_bits(read recv, item.span)
            if scalar.is_float() {
                if op == 56u8 { return EvalValue.Bits(scalar, value) }
                if op != 52u8 { throw CheckError(CheckPhase.Constant, item.span, unavailable_float_method(op)) }
                let low_value = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, low_id, mut env, mut returning, depth)
                let (_, low) = try eval_bits(read low_value, item.span)
                let high_value = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, high_id, mut env, mut returning, depth)
                let (_, high) = try eval_bits(read high_value, item.span)
                let single = scalar.is(Scalar.F32)
                let ordered = if single { f32.from_bits(low as u32) <= f32.from_bits(high as u32) }
                    else { f64.from_bits(low as u64) <= f64.from_bits(high as u64) }
                if !ordered {
                    throw CheckError(CheckPhase.Constant, item.span, "clamp bounds require non-NaN min <= max")
                }
                let below = if single { f32.from_bits(value as u32) < f32.from_bits(low as u32) }
                    else { f64.from_bits(value as u64) < f64.from_bits(low as u64) }
                let above = if single { f32.from_bits(value as u32) > f32.from_bits(high as u32) }
                    else { f64.from_bits(value as u64) > f64.from_bits(high as u64) }
                let clamped = if below { low } else if above { high } else { value }
                return EvalValue.Bits(scalar, clamped)
            }
        }
    }
    var arg_vals = with_capacity<EvalValue>((arguments.children.end - arguments.children.begin) as usize)
    var arg_names = with_capacity<List<u8>?>((arguments.children.end - arguments.children.begin) as usize)
    for ai in arguments.children.begin..arguments.children.end {
        let raw_arg = parsed.children[ai as usize]
        let arg_node = node(parsed, raw_arg)
        let expr_id = if arg_node.kind.is(NodeKind.NamedArgument) {
            arg_names.push(present(try name(bytes, parsed, node(parsed, child(parsed, arg_node, 0u32)))))
            child(parsed, arg_node, 1u32)
        } else {
            arg_names.push(none)
            raw_arg
        }
        arg_vals.push(try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, expr_id, mut env, mut returning, depth))
    }
    let path = if callee.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, callee, 0u32)) } else { callee }
    if path.kind.is(NodeKind.Field) {
        let special_opt = try eval_special_call(sources, declarations, bodies, mut state,
            const_index, module_index, item, callee, path, arguments, read arg_vals, read arg_names, mut env, mut returning, depth)
        match take special_opt {
            present(special) => { return take special },
            none => {}
        }
    }
    var target_scope = module_index
    var fn_leaf = path
    if path.kind.is(NodeKind.Field) {
        var mods = List<List<u8>>()
        var cur = node(parsed, child(parsed, path, 0u32))
        while cur.kind.is(NodeKind.Field) {
            mods.push(try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if cur.kind.is(NodeKind.Name) {
            mods.push(try name(bytes, parsed, cur))
            mods.reverse()
            var sc = module_index
            var mod_ok = true
            for seg in mods.as_slice() {
                if let present(next_sc) = resolve_module_step(sources, sc, seg.as_slice()) { sc = next_sc }
                else { mod_ok = false; break }
            }
            if mod_ok {
                target_scope = sc
                fn_leaf = node(parsed, child(parsed, path, 1u32))
            } else if mods.len() >= 2usize {
                var sc2 = module_index
                var ok2 = true
                for mi in 0usize..(mods.len() - 1usize) {
                    if let present(next_sc) = resolve_module_step(sources, sc2, mods[mi].as_slice()) { sc2 = next_sc }
                    else { ok2 = false; break }
                }
                if ok2 {
                    let owner_name = read mods[mods.len() - 1usize]
                    let mem_name = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
                    if let present((fn_mod, fn_node)) = try find_extend_const_fn(sources, sc2, owner_name.as_slice(), b"", mem_name.as_slice()) {
                        let targs = extract_type_arg_names(bytes, parsed, callee)
                        return try eval_const_fn_call(sources, declarations, bodies, mut state,
                            fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
                    }
                }
            }
        }
    }
    if fn_leaf.kind.is(NodeKind.Name) {
        let target_name = try name(bytes, parsed, fn_leaf)
        let targs = extract_type_arg_names(bytes, parsed, callee)
        if let present((fn_mod, fn_node)) = try find_const_fn(sources, target_scope, target_name.as_slice()) {
            return try eval_const_fn_call(sources, declarations, bodies, mut state,
                fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
        }
        if let present(fact) = fact_opt {
            let fact_mod: usize? = match fact.binding {
                present(Binding.Function(fid)) => present(fid.module_index),
                present(Binding.ValueReceiverCall(fid)) => present(fid.module_index),
                present(Binding.ThrowingCall(fid, _, _)) => present(fid.module_index),
                _ => none
            }
            if let present(fm) = fact_mod, fm != target_scope {
                if let present((fn_mod, fn_node)) = try find_const_fn(sources, fm, target_name.as_slice()) {
                    return try eval_const_fn_call(sources, declarations, bodies, mut state,
                        fn_mod, fn_node, read arg_vals, read arg_names, read targs, item.span, mut returning, depth)
                }
            }
        }
        if try find_non_const_fn(sources, target_scope, target_name.as_slice()) {
            throw CheckError(CheckPhase.Constant, item.span, "call to non-const function in a constant expression")
        }
        match take try find_product_field_names(sources, target_scope, target_name.as_slice()) {
            present((field_names, drop_info)) => {
                return try eval_product_ctor(take field_names, take arg_vals, read arg_names, drop_info, item.span)
            },
            none => {}
        }
    }
    if let present(fact) = fact_opt, let present(Binding.Construct(_)) = fact.binding {
        return EvalValue.Product(List<List<u8>>(), take arg_vals, none)
    }
    if let present(fact) = fact_opt, let present(Binding.ConstructVariant(ord)) = fact.binding {
        let m = if let present(eid) = fact.enumeration { eid.module_index } else { module_index }
        let vn = if path.kind.is(NodeKind.Field) { try name(bytes, parsed, node(parsed, child(parsed, path, 1u32))) } else { List<u8>() }
        return EvalValue.Enum(m, take vn, ord as u128, take arg_vals)
    }
    throw CheckError(CheckPhase.Feature, item.span, "unsupported call in native required constant")
}

fn atomic_scalar_from_name(read word: [u8]): Scalar? {
    if read word == b"AtomicBool" { present(Scalar.Bool) }
    else if read word == b"AtomicU8" { present(Scalar.U8) }
    else if read word == b"AtomicI8" { present(Scalar.I8) }
    else if read word == b"AtomicU16" { present(Scalar.U16) }
    else if read word == b"AtomicI16" { present(Scalar.I16) }
    else if read word == b"AtomicU32" { present(Scalar.U32) }
    else if read word == b"AtomicI32" { present(Scalar.I32) }
    else if read word == b"AtomicU64" { present(Scalar.U64) }
    else if read word == b"AtomicI64" { present(Scalar.I64) }
    else if read word == b"AtomicUsize" { present(Scalar.Usize) }
    else if read word == b"AtomicIsize" { present(Scalar.Isize) }
    else { none }
}

fn is_ptr_or_nonnull_base(read bytes: [u8], read parsed: Parsed, base_node: SyntaxNode): bool throws CheckError {
    var cur = base_node
    if cur.kind.is(NodeKind.GenericApply) {
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.Name) {
        return (try name(bytes, parsed, cur)).as_slice() == b"NonNull"
    }
    if cur.kind.is(NodeKind.Field) {
        let leaf = (try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
        if leaf.as_slice() == b"NonNull" { return true }
        if leaf.as_slice() == b"ptr" {
            let parent = node(parsed, child(parsed, cur, 0u32))
            if parent.kind.is(NodeKind.Name) && (try name(bytes, parsed, parent)).as_slice() == b"core" {
                return true
            }
        }
    }
    false
}

fn eval_const_fn_call(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, fn_mod: usize, fn_node: SyntaxNode,
    read arg_vals: List<EvalValue>, read arg_names: List<List<u8>?>,
    read type_args: List<List<u8>>,
    call_span: Span, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    if depth >= 16usize {
        throw CheckError(CheckPhase.Limit, call_span, "const fn call depth limit exceeded")
    }
    let fn_src = source_file(sources, fn_mod)
    let fn_parsed = read fn_src.syntax
    let fn_bytes = fn_src.bytes.as_slice()
    let fn_cnt = fn_node.children.end - fn_node.children.begin
    var off = 0u32
    while off < fn_cnt {
        let p = node(fn_parsed, child(fn_parsed, fn_node, off))
        if p.kind.is(NodeKind.Attribute) || p.kind.is(NodeKind.Visibility) || p.kind.is(NodeKind.Modifier) { off += 1u32 } else { break }
    }
    off += 1u32
    let saved_type_env = state.type_env.len()
    if off < fn_cnt && node(fn_parsed, child(fn_parsed, fn_node, off)).kind.is(NodeKind.GenericParameters) {
        let gparams = node(fn_parsed, child(fn_parsed, fn_node, off))
        var ti = 0usize
        for gi in gparams.children.begin..gparams.children.end {
            let gp = node(fn_parsed, fn_parsed.children[gi as usize])
            if ti < type_args.len() && gp.children.end > gp.children.begin {
                let gname_node = node(fn_parsed, child(fn_parsed, gp, 0u32))
                let gname = read fn_bytes[gname_node.span.begin as usize..gname_node.span.end as usize]
                state.type_env.push((gname.to_vec(), type_args[ti].as_slice().to_vec()))
            }
            ti += 1usize
        }
        off += 1u32
    }
    let params_node = node(fn_parsed, child(fn_parsed, fn_node, off))
    let body_id = child(fn_parsed, fn_node, fn_cnt - 1u32)
    var fn_env = List<(List<u8>, EvalValue)>()
    var ai = 0usize
    for pi in params_node.children.begin..params_node.children.end {
        let pnode = node(fn_parsed, fn_parsed.children[pi as usize])
        let pname = try name(fn_bytes, fn_parsed, node(fn_parsed, child(fn_parsed, pnode, 0u32)))
        var matched_idx: usize? = none
        for j in 0usize..arg_names.len() {
            if let present(nm) = arg_names[j].as_view(), nm.as_slice() == pname.as_slice() {
                matched_idx = present(j)
                break
            }
        }
        if matched_idx.is_none() && ai < arg_vals.len() && arg_names[ai].is_none() {
            matched_idx = present(ai)
        }
        let raw_val: EvalValue? = if let present(idx) = matched_idx {
            present(clone_eval(read arg_vals[idx]))
        } else {
            let pcount = pnode.children.end - pnode.children.begin
            if pcount >= 2u32, node(fn_parsed, child(fn_parsed, pnode, pcount - 1u32)).kind.is(NodeKind.DefaultValue) {
                var def_ret = List<EvalValue>()
                present(try eval_node(sources, declarations, bodies, mut state,
                    none, fn_mod, child(fn_parsed, pnode, pcount - 1u32), mut fn_env, mut def_ret, depth + 1usize))
            } else { none }
        }
        match take raw_val {
            present(rv) => {
                var bound_val = take rv
                if pnode.children.end - pnode.children.begin >= 2u32,
                    let success(ps) = capture scalar_type(fn_bytes, node(fn_parsed, child(fn_parsed, pnode, 1u32))) {
                    match read bound_val {
                        EvalValue.OpenInt(b) => { bound_val = EvalValue.Bits(ps, b & ps.integer_mask()) },
                        EvalValue.Bits(s, b) => {
                            if s.is(Scalar.I128) || s.is(Scalar.U128) {
                                bound_val = EvalValue.Bits(ps, b & ps.integer_mask())
                            }
                        },
                        _ => {}
                    }
                }
                fn_env.push((take pname, take bound_val))
            },
            none => {}
        }
        ai += 1usize
    }
    var fn_ret = List<EvalValue>()
    let body_res = match take capture eval_node(sources, declarations, bodies, mut state,
        none, fn_mod, body_id, mut fn_env, mut fn_ret, depth + 1usize) {
        success(v) => take v,
        failure(err) => {
            while state.type_env.len() > saved_type_env { let _ = state.type_env.pop() }
            if state.panic_direct {
                state.panic_direct = false
                throw CheckError(err.phase, call_span, err.message)
            }
            throw err
        }
    }
    while state.type_env.len() > saved_type_env { let _ = state.type_env.pop() }
    if fn_ret.len() == 2usize {
        returning.clear()
        returning.push(EvalValue.Unit)
        returning.push(fn_ret.pop().or_panic())
        return EvalValue.Unit
    }
    match take fn_ret.pop() {
        present(ret_v) => { return take ret_v },
        none => {}
    }
    body_res
}

fn eval_product_ctor(take field_names: List<List<u8>>, take arg_vals: List<EvalValue>,
    read arg_names: List<List<u8>?>, drop_info: (usize, NodeId)?, call_span: Span): EvalValue throws CheckError {
    var has_named = false
    for nm in arg_names.as_slice() { if nm.is_present() { has_named = true; break } }
    if !has_named {
        return EvalValue.Product(take field_names, take arg_vals, drop_info)
    }
    var ordered = with_capacity<EvalValue>(field_names.len())
    for fi in 0usize..field_names.len() {
        var found_idx: usize? = none
        for j in 0usize..arg_names.len() {
            if let present(nm) = arg_names[j].as_view(), nm.as_slice() == field_names[fi].as_slice() {
                found_idx = present(j)
                break
            }
        }
        if found_idx.is_none() && fi < arg_vals.len() && arg_names[fi].is_none() {
            found_idx = present(fi)
        }
        if let present(idx) = found_idx { ordered.push(clone_eval(read arg_vals[idx])) }
        else { throw CheckError(CheckPhase.Type, call_span, "missing product field in constant constructor") }
    }
    EvalValue.Product(take field_names, take ordered, drop_info)
}

pub parent fn eval_enum_variant_fact(read sources: List<SourceModule>, module_index: usize, item: SyntaxNode,
    fact_enum: EnumId?, bits: u128): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let m = if let present(eid) = fact_enum { eid.module_index } else { module_index }
    let var_name = if item.kind.is(NodeKind.Field) {
        try name(bytes, parsed, node(parsed, child(parsed, item, 1u32)))
    } else { List<u8>() }
    EvalValue.Enum(m, take var_name, bits, List<EvalValue>())
}
