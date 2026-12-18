import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ Scalar }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, ConstantType, Context, Body, Fact, NominalType, ProductDemand, ValueType, child, constant_target, declared_module, expression, name, node, operator_span, require_call_safety, tuple_key_from_values, ungroup, unsupported_reason }
import super.super.store_support.{ require_value_type }
import super.{ ReceiverCall }

fn unsigned_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.I8 | Scalar.U8 => Scalar.U8,
        Scalar.I16 | Scalar.U16 => Scalar.U16,
        Scalar.I32 | Scalar.U32 => Scalar.U32,
        Scalar.I64 | Scalar.U64 => Scalar.U64,
        Scalar.I128 | Scalar.U128 => Scalar.U128,
        Scalar.Isize | Scalar.Usize => Scalar.Usize,
        _ => sc
    }
}

fn signed_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.U8 | Scalar.I8 => Scalar.I8,
        Scalar.U16 | Scalar.I16 => Scalar.I16,
        Scalar.U32 | Scalar.I32 => Scalar.I32,
        Scalar.U64 | Scalar.I64 => Scalar.I64,
        Scalar.U128 | Scalar.I128 => Scalar.I128,
        Scalar.Usize | Scalar.Isize => Scalar.Isize,
        _ => sc
    }
}

fn scalar_method_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"count_zeros" { return present((0u8, 0u32)) }
    if spelling == b"leading_ones" { return present((1u8, 0u32)) }
    if spelling == b"trailing_ones" { return present((2u8, 0u32)) }
    if spelling == b"ilog2" { return present((3u8, 0u32)) }
    if spelling == b"ilog10" { return present((4u8, 0u32)) }
    if spelling == b"is_negative" { return present((5u8, 0u32)) }
    if spelling == b"is_positive" { return present((6u8, 0u32)) }
    if spelling == b"is_power_of_two" { return present((7u8, 0u32)) }
    if spelling == b"signum" { return present((8u8, 0u32)) }
    if spelling == b"abs" { return present((9u8, 0u32)) }
    if spelling == b"saturating_abs" { return present((10u8, 0u32)) }
    if spelling == b"wrapping_abs" { return present((11u8, 0u32)) }
    if spelling == b"saturating_neg" { return present((12u8, 0u32)) }
    if spelling == b"next_power_of_two" { return present((13u8, 0u32)) }
    if spelling == b"unsigned_abs" { return present((14u8, 0u32)) }
    if spelling == b"isolate_lowest_one" { return present((15u8, 0u32)) }
    if spelling == b"isolate_highest_one" { return present((16u8, 0u32)) }
    if spelling == b"checked_neg" { return present((17u8, 0u32)) }
    if spelling == b"checked_abs" { return present((18u8, 0u32)) }
    if spelling == b"checked_next_power_of_two" { return present((19u8, 0u32)) }
    if spelling == b"checked_ilog2" { return present((20u8, 0u32)) }
    if spelling == b"checked_ilog10" { return present((21u8, 0u32)) }
    if spelling == b"wrapping_shl" { return present((22u8, 1u32)) }
    if spelling == b"wrapping_shr" { return present((23u8, 1u32)) }
    if spelling == b"pow" { return present((24u8, 1u32)) }
    if spelling == b"saturating_pow" { return present((25u8, 1u32)) }
    if spelling == b"wrapping_pow" { return present((26u8, 1u32)) }
    if spelling == b"wrapping_div" { return present((27u8, 1u32)) }
    if spelling == b"wrapping_rem" { return present((28u8, 1u32)) }
    if spelling == b"wrapping_div_euclid" { return present((29u8, 1u32)) }
    if spelling == b"wrapping_rem_euclid" { return present((30u8, 1u32)) }
    if spelling == b"saturating_div" { return present((31u8, 1u32)) }
    if spelling == b"abs_diff" { return present((32u8, 1u32)) }
    if spelling == b"div_euclid" { return present((33u8, 1u32)) }
    if spelling == b"rem_euclid" { return present((34u8, 1u32)) }
    if spelling == b"wrapping_add_signed" { return present((35u8, 1u32)) }
    if spelling == b"wrapping_add_unsigned" { return present((36u8, 1u32)) }
    if spelling == b"saturating_add_signed" { return present((37u8, 1u32)) }
    if spelling == b"saturating_add_unsigned" { return present((38u8, 1u32)) }
    if spelling == b"checked_div" { return present((39u8, 1u32)) }
    if spelling == b"checked_rem" { return present((40u8, 1u32)) }
    if spelling == b"checked_div_euclid" { return present((41u8, 1u32)) }
    if spelling == b"checked_rem_euclid" { return present((42u8, 1u32)) }
    if spelling == b"checked_shl" { return present((43u8, 1u32)) }
    if spelling == b"checked_shr" { return present((44u8, 1u32)) }
    if spelling == b"checked_pow" { return present((45u8, 1u32)) }
    if spelling == b"checked_add_signed" { return present((46u8, 1u32)) }
    if spelling == b"checked_add_unsigned" { return present((47u8, 1u32)) }
    if spelling == b"checked_sub_unsigned" { return present((48u8, 1u32)) }
    if spelling == b"checked_ilog" { return present((49u8, 1u32)) }
    if spelling == b"clamp" { return present((50u8, 2u32)) }
    if spelling == b"cast_unsigned" { return present((51u8, 0u32)) }
    if spelling == b"cast_signed" { return present((52u8, 0u32)) }
    if spelling == b"add_unsigned" { return present((53u8, 1u32)) }
    if spelling == b"sub_unsigned" { return present((54u8, 1u32)) }
    if spelling == b"wrapping_sub_unsigned" { return present((55u8, 1u32)) }
    if spelling == b"saturating_sub_unsigned" { return present((56u8, 1u32)) }
    if spelling == b"add_signed" { return present((57u8, 1u32)) }
    if spelling == b"strict_add" { return present((58u8, 1u32)) }
    if spelling == b"strict_sub" { return present((59u8, 1u32)) }
    if spelling == b"strict_mul" { return present((60u8, 1u32)) }
    if spelling == b"strict_div" { return present((61u8, 1u32)) }
    if spelling == b"strict_rem" { return present((62u8, 1u32)) }
    if spelling == b"strict_div_euclid" { return present((63u8, 1u32)) }
    if spelling == b"strict_rem_euclid" { return present((64u8, 1u32)) }
    if spelling == b"strict_neg" { return present((65u8, 0u32)) }
    if spelling == b"strict_abs" { return present((66u8, 0u32)) }
    if spelling == b"strict_shl" { return present((67u8, 1u32)) }
    if spelling == b"strict_shr" { return present((68u8, 1u32)) }
    if spelling == b"strict_pow" { return present((69u8, 1u32)) }
    if spelling == b"strict_add_signed" { return present((70u8, 1u32)) }
    if spelling == b"strict_add_unsigned" { return present((71u8, 1u32)) }
    if spelling == b"strict_sub_unsigned" { return present((72u8, 1u32)) }
    if spelling == b"ilog" { return present((73u8, 1u32)) }
    if spelling == b"midpoint" { return present((74u8, 1u32)) }
    if spelling == b"div_ceil" { return present((75u8, 1u32)) }
    if spelling == b"is_multiple_of" { return present((76u8, 1u32)) }
    if spelling == b"next_multiple_of" { return present((77u8, 1u32)) }
    if spelling == b"checked_next_multiple_of" { return present((78u8, 1u32)) }
    if spelling == b"isqrt" { return present((79u8, 0u32)) }
    if spelling == b"checked_isqrt" { return present((80u8, 0u32)) }
    if spelling == b"is_ascii" { return present((81u8, 0u32)) }
    if spelling == b"is_ascii_whitespace" { return present((82u8, 0u32)) }
    if spelling == b"is_ascii_alphabetic" { return present((83u8, 0u32)) }
    if spelling == b"is_ascii_uppercase" { return present((84u8, 0u32)) }
    if spelling == b"is_ascii_lowercase" { return present((85u8, 0u32)) }
    if spelling == b"is_ascii_digit" { return present((86u8, 0u32)) }
    if spelling == b"is_ascii_alphanumeric" { return present((87u8, 0u32)) }
    if spelling == b"is_ascii_hexdigit" { return present((88u8, 0u32)) }
    if spelling == b"is_ascii_control" { return present((89u8, 0u32)) }
    if spelling == b"is_ascii_graphic" { return present((90u8, 0u32)) }
    if spelling == b"is_ascii_punctuation" { return present((91u8, 0u32)) }
    if spelling == b"to_ascii_uppercase" { return present((92u8, 0u32)) }
    if spelling == b"to_ascii_lowercase" { return present((93u8, 0u32)) }
    if spelling == b"eq_ignore_ascii_case" { return present((94u8, 1u32)) }
    if spelling == b"unchecked_add" { return present((130u8, 1u32)) }
    if spelling == b"unchecked_sub" { return present((131u8, 1u32)) }
    if spelling == b"unchecked_mul" { return present((132u8, 1u32)) }
    if spelling == b"unchecked_neg" { return present((133u8, 0u32)) }
    if spelling == b"unchecked_shl" { return present((134u8, 1u32)) }
    if spelling == b"unchecked_shr" { return present((135u8, 1u32)) }
    if spelling == b"checked_sub_signed" { return present((140u8, 1u32)) }
    if spelling == b"wrapping_sub_signed" { return present((141u8, 1u32)) }
    if spelling == b"saturating_sub_signed" { return present((142u8, 1u32)) }
    if spelling == b"strict_sub_signed" { return present((143u8, 1u32)) }
    if spelling == b"sub_signed" { return present((143u8, 1u32)) }
    if spelling == b"bit_width" { return present((144u8, 0u32)) }
    if spelling == b"unbounded_shl" { return present((145u8, 1u32)) }
    if spelling == b"unbounded_shr" { return present((146u8, 1u32)) }
    if spelling == b"lowest_one" { return present((147u8, 0u32)) }
    if spelling == b"highest_one" { return present((148u8, 0u32)) }
    if spelling == b"checked_signed_diff" { return present((149u8, 1u32)) }
    none
}

fn scalar_overflowing_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"overflowing_neg" { return present((100u8, 0u32)) }
    if spelling == b"overflowing_abs" { return present((101u8, 0u32)) }
    if spelling == b"overflowing_div" { return present((102u8, 1u32)) }
    if spelling == b"overflowing_rem" { return present((103u8, 1u32)) }
    if spelling == b"overflowing_div_euclid" { return present((104u8, 1u32)) }
    if spelling == b"overflowing_rem_euclid" { return present((105u8, 1u32)) }
    if spelling == b"overflowing_shl" { return present((106u8, 1u32)) }
    if spelling == b"overflowing_shr" { return present((107u8, 1u32)) }
    if spelling == b"overflowing_pow" { return present((108u8, 1u32)) }
    if spelling == b"overflowing_add_signed" { return present((109u8, 1u32)) }
    if spelling == b"overflowing_add_unsigned" { return present((110u8, 1u32)) }
    if spelling == b"overflowing_sub_unsigned" { return present((111u8, 1u32)) }
    if spelling == b"overflowing_sub_signed" { return present((114u8, 1u32)) }
    if spelling == b"carrying_add" { return present((115u8, 2u32)) }
    if spelling == b"borrowing_sub" { return present((116u8, 2u32)) }
    if spelling == b"carrying_mul" { return present((117u8, 2u32)) }
    none
}

// A float receiver a required constant can evaluate: a float literal (grouped or negated), a float
// constant, or an associated constant of `f32` or `f64` such as `f64.NAN`.
pub parent fn constant_float_receiver<region r>(read context: Context<region r>, read body: Body, operand_id: NodeId): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var current = node(parsed, ungroup(parsed, operand_id))
    while current.kind.is(NodeKind.Unary) && current.children.end - current.children.begin == 1u32 {
        let operation = try operator_span(parsed, current)
        if read bytes[operation.begin as usize..operation.end as usize] != b"-" { return false }
        current = node(parsed, ungroup(parsed, child(parsed, current, 0u32)))
    }
    if current.kind.is(NodeKind.Floating) { return true }
    if current.kind.is(NodeKind.Field) && current.children.end - current.children.begin == 2u32 {
        let owner = node(parsed, child(parsed, current, 0u32))
        if !owner.kind.is(NodeKind.Name) { return false }
        let owner_spelling = read bytes[owner.span.begin as usize..owner.span.end as usize]
        return owner_spelling == b"f32" || owner_spelling == b"f64"
    }
    if !current.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, current)
    if context.resolve(body, spelling).is_present() { return false }
    if let present(constant) = try constant_target(context, context.owner.module_index, spelling, current.span),
        let ConstantType.Scalar(scalar) = context.constants[constant].ty {
        return scalar.is_float()
    }
    false
}

internal fn float_method_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"is_nan" { return present((0u8, 0u32)) }
    if spelling == b"is_infinite" { return present((1u8, 0u32)) }
    if spelling == b"is_finite" { return present((2u8, 0u32)) }
    if spelling == b"is_subnormal" { return present((3u8, 0u32)) }
    if spelling == b"is_normal" { return present((4u8, 0u32)) }
    if spelling == b"is_sign_negative" { return present((5u8, 0u32)) }
    if spelling == b"is_sign_positive" { return present((6u8, 0u32)) }
    if spelling == b"abs" { return present((7u8, 0u32)) }
    if spelling == b"sqrt" { return present((8u8, 0u32)) }
    if spelling == b"floor" { return present((9u8, 0u32)) }
    if spelling == b"ceil" { return present((10u8, 0u32)) }
    if spelling == b"trunc" { return present((11u8, 0u32)) }
    if spelling == b"round" { return present((12u8, 0u32)) }
    if spelling == b"round_ties_even" { return present((13u8, 0u32)) }
    if spelling == b"sin" { return present((14u8, 0u32)) }
    if spelling == b"cos" { return present((15u8, 0u32)) }
    if spelling == b"exp" { return present((16u8, 0u32)) }
    if spelling == b"exp2" { return present((17u8, 0u32)) }
    if spelling == b"ln" { return present((18u8, 0u32)) }
    if spelling == b"log2" { return present((19u8, 0u32)) }
    if spelling == b"log10" { return present((20u8, 0u32)) }
    if spelling == b"tan" { return present((21u8, 0u32)) }
    if spelling == b"asin" { return present((22u8, 0u32)) }
    if spelling == b"acos" { return present((23u8, 0u32)) }
    if spelling == b"atan" { return present((24u8, 0u32)) }
    if spelling == b"sinh" { return present((25u8, 0u32)) }
    if spelling == b"cosh" { return present((26u8, 0u32)) }
    if spelling == b"tanh" { return present((27u8, 0u32)) }
    if spelling == b"asinh" { return present((28u8, 0u32)) }
    if spelling == b"acosh" { return present((29u8, 0u32)) }
    if spelling == b"atanh" { return present((30u8, 0u32)) }
    if spelling == b"exp_m1" { return present((31u8, 0u32)) }
    if spelling == b"ln_1p" { return present((32u8, 0u32)) }
    if spelling == b"cbrt" { return present((33u8, 0u32)) }
    if spelling == b"fract" { return present((34u8, 0u32)) }
    if spelling == b"recip" { return present((35u8, 0u32)) }
    if spelling == b"signum" { return present((36u8, 0u32)) }
    if spelling == b"to_degrees" { return present((37u8, 0u32)) }
    if spelling == b"to_radians" { return present((38u8, 0u32)) }
    if spelling == b"next_up" { return present((39u8, 0u32)) }
    if spelling == b"next_down" { return present((40u8, 0u32)) }
    if spelling == b"copysign" { return present((41u8, 1u32)) }
    if spelling == b"powf" { return present((42u8, 1u32)) }
    if spelling == b"log" { return present((43u8, 1u32)) }
    if spelling == b"atan2" { return present((44u8, 1u32)) }
    if spelling == b"hypot" { return present((45u8, 1u32)) }
    if spelling == b"min" { return present((46u8, 1u32)) }
    if spelling == b"max" { return present((47u8, 1u32)) }
    if spelling == b"div_euclid" { return present((48u8, 1u32)) }
    if spelling == b"rem_euclid" { return present((49u8, 1u32)) }
    if spelling == b"midpoint" { return present((50u8, 1u32)) }
    if spelling == b"powi" { return present((51u8, 1u32)) }
    if spelling == b"clamp" { return present((52u8, 2u32)) }
    if spelling == b"clone" { return present((56u8, 0u32)) }
    if spelling == b"algebraic_add" { return present((60u8, 1u32)) }
    if spelling == b"algebraic_sub" { return present((61u8, 1u32)) }
    if spelling == b"algebraic_mul" { return present((62u8, 1u32)) }
    if spelling == b"algebraic_div" { return present((63u8, 1u32)) }
    if spelling == b"algebraic_rem" { return present((64u8, 1u32)) }
    none
}

pub parent fn check_float_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    receiver_id: NodeId, arguments: SyntaxNode, member: nylon_foundation.Span, sc: Scalar,
    reachable: bool): ReceiverCall? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.begin as usize..member.end as usize]
    let argc = arguments.children.end - arguments.children.begin
    if spelling == b"to_bits" && argc == 0u32 {
        let res = present(ValueType.Concrete(if sc.is(Scalar.F32) { Scalar.U32 } else { Scalar.U64 }))
        body.record(id, Fact(res, present(Binding.Ext(29u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"mul_add" && argc == 2u32 {
        let a_id = child(parsed, arguments, 0u32)
        let b_id = child(parsed, arguments, 1u32)
        let exp = present(ValueType.Concrete(sc))
        let av = try expression(context, mut body, a_id, reachable, false, false, exp)
        if av.is_present() { try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, a_id).span) }
        let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, exp)
        if bv.is_present() { try require_value_type(context, mut body, bv, ValueType.Concrete(sc), node(parsed, b_id).span) }
        let res = if av.is_present() && bv.is_present() { exp } else { none }
        body.record(id, Fact(res, present(Binding.Ext(43u8, 0u8, receiver_id, a_id, b_id)), none))
        return present(ReceiverCall.Checked(res))
    }
    if (spelling == b"to_be_bytes" || spelling == b"to_le_bytes" || spelling == b"to_ne_bytes") && argc == 0u32 {
        let byte_len = (sc.float_width() / 8u32) as usize
        let res = present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, byte_len)))
        let op: u8 = if spelling == b"to_be_bytes" { 112u8 } else { 113u8 }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"classify" && argc == 0u32 {
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(float_mod) = declared_module(context.sources, *core_root, b"float".to_vec()),
            let present(found) = context.declarations[float_mod.index].type_names.get(b"FpCategory".to_vec()),
            let NominalType.Enumeration(cat_id) = *found {
            let res = present(ValueType.Enumeration(cat_id))
            body.record(id, Fact(res, present(Binding.Ext(44u8, 53u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    if spelling == b"total_cmp" && argc == 1u32 {
        let arg0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(sc)))
        try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, arg0).span)
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
            let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
            let NominalType.Enumeration(ord_id) = *found {
            let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(44u8, 54u8, receiver_id, arg0, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    if spelling == b"sin_cos" && argc == 0u32 {
        let c0 = ValueType.Concrete(sc)
        let c1 = ValueType.Concrete(sc)
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported_reason(member, CheckReason.TupleDemand)
        }
        let res = present(ValueType.Product(tuple_id))
        body.record(id, Fact(res, present(Binding.Ext(44u8, 55u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = float_method_opcode(spelling) {
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc = if op == 51u8 { Scalar.I32 } else { sc }
        let exp_arg = ValueType.Concrete(exp_arg_sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res: ValueType? = if !completes { none }
            else if op <= 6u8 { present(ValueType.Concrete(Scalar.Bool)) }
            else { present(ValueType.Concrete(sc)) }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.Ext(44u8, op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    none
}

pub parent fn check_scalar_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    receiver_id: NodeId, arguments: SyntaxNode, member: nylon_foundation.Span, sc: Scalar,
    reachable: bool): ReceiverCall? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.begin as usize..member.end as usize]
    let argc = arguments.children.end - arguments.children.begin
    if (spelling == b"to_le_bytes" || spelling == b"to_ne_bytes") && argc == 0u32 {
        let res = present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, (sc.integer_width() / 8u32) as usize)))
        body.record(id, Fact(res, present(Binding.ScalarMethod(113u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = scalar_method_opcode(spelling) {
        if op >= 81u8 && op <= 94u8 && !sc.is(Scalar.U8) {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 51u8 || (op >= 53u8 && op <= 56u8) || op == 66u8 || op == 71u8 || op == 72u8) && !sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 52u8 || op == 57u8 || op == 70u8 || (op >= 75u8 && op <= 78u8) || (op >= 140u8 && op <= 143u8) || op == 149u8) && sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op >= 130u8 && op <= 135u8) || (op >= 140u8 && op <= 149u8) {
            if sc.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
            }
        }
        if op >= 130u8 && op <= 135u8 {
            // Unsafe contract: the exact result fits (add/sub/mul/neg) or the count is below the width (shl/shr).
            try require_call_safety(true, body.unsafe_context, member)
        }
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc: Scalar = if op == 134u8 || op == 135u8 || op == 145u8 || op == 146u8 || op == 22u8 || op == 23u8 || op == 24u8 || op == 25u8 || op == 26u8 ||
            op == 43u8 || op == 44u8 || op == 45u8 || op == 67u8 || op == 68u8 || op == 69u8 { Scalar.U32 }
            else if op == 35u8 || op == 37u8 || op == 46u8 || op == 57u8 || op == 70u8 || (op >= 140u8 && op <= 143u8) { signed_counterpart(sc) }
            else if op == 36u8 || op == 38u8 || op == 47u8 || op == 48u8 ||
                (op >= 53u8 && op <= 56u8) || op == 71u8 || op == 72u8 { unsigned_counterpart(sc) }
            else { sc }
        let exp_arg = ValueType.Concrete(exp_arg_sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res: ValueType? = if !completes { none }
            else if op <= 4u8 || op == 73u8 || op == 144u8 { present(ValueType.Concrete(Scalar.U32)) }
            else if (op >= 5u8 && op <= 7u8) || op == 76u8 || (op >= 81u8 && op <= 91u8) || op == 94u8 {
                present(ValueType.Concrete(Scalar.Bool))
            }
            else if op == 14u8 || op == 32u8 || op == 51u8 { present(ValueType.Concrete(unsigned_counterpart(sc))) }
            else if op == 52u8 { present(ValueType.Concrete(signed_counterpart(sc))) }
            else if op == 20u8 || op == 21u8 || op == 49u8 || op == 147u8 || op == 148u8 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(Scalar.U32))) }
            else if op == 149u8 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(signed_counterpart(sc)))) }
            else if (op >= 17u8 && op <= 19u8) || (op >= 39u8 && op <= 48u8) || op == 78u8 || op == 80u8 || op == 140u8 {
                present(ValueType.Optional(nylon_types.CopyPayload.Scalar(sc)))
            }
            else { present(ValueType.Concrete(sc)) }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"carrying_mul_add" {
        if sc.is_signed() { throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type") }
        if argc != 3u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let digit = ValueType.Concrete(sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(digit))
            try require_value_type(context, mut body, av, digit, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [digit, digit]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([digit, digit]), member))
            throw unsupported_reason(member, CheckReason.TupleDemand)
        }
        let res = if completes { present(ValueType.Product(tuple_id)) } else { none }
        body.record(id, Fact(res, present(Binding.ScalarMulAdd(receiver_id, child(parsed, arguments, 0u32),
            child(parsed, arguments, 1u32), child(parsed, arguments, 2u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = scalar_overflowing_opcode(spelling) {
        if (op == 101u8 || op == 110u8 || op == 111u8) && !sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 109u8 || op == 114u8 || (op >= 115u8 && op <= 117u8)) && sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc: Scalar = if op == 106u8 || op == 107u8 || op == 108u8 { Scalar.U32 }
            else if op == 109u8 || op == 114u8 { signed_counterpart(sc) }
            else if op == 110u8 || op == 111u8 { unsigned_counterpart(sc) }
            else { sc }
        var completes = true
        if expected_argc >= 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let exp_arg = ValueType.Concrete(exp_arg_sc)
            let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg0).span)
            completes = av.is_present()
        }
        if expected_argc >= 2u32 {
            // The second digit of carry/borrow arithmetic: a flag for add/sub, a digit for the product.
            let arg1 = child(parsed, arguments, 1u32)
            let exp_second = if op == 117u8 { ValueType.Concrete(sc) } else { ValueType.Concrete(Scalar.Bool) }
            let bv = try expression(context, mut body, arg1, reachable && completes, false, false, present(exp_second))
            try require_value_type(context, mut body, bv, exp_second, node(parsed, arg1).span)
            completes = completes && bv.is_present()
        }
        let c0 = ValueType.Concrete(sc)
        let c1 = if op == 117u8 { ValueType.Concrete(sc) } else { ValueType.Concrete(Scalar.Bool) }
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported_reason(member, CheckReason.TupleDemand)
        }
        let res = if completes { present(ValueType.Product(tuple_id)) } else { none }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    let ovf_1 = argc == 1u32 && (spelling == b"overflowing_add" || spelling == b"overflowing_sub" || spelling == b"overflowing_mul")
    if ovf_1 {
        let arg0 = child(parsed, arguments, 0u32)
        let exp_arg = ValueType.Concrete(sc)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
        try require_value_type(context, mut body, av, exp_arg, node(parsed, arg0).span)
        let c0 = ValueType.Concrete(sc)
        let c1 = ValueType.Concrete(Scalar.Bool)
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported_reason(member, CheckReason.TupleDemand)
        }
        let res = if av.is_present() { present(ValueType.Product(tuple_id)) } else { none }
        let kind: u8 = if spelling == b"overflowing_add" { 9u8 } else if spelling == b"overflowing_sub" { 10u8 } else { 11u8 }
        body.record(id, Fact(res, present(Binding.Ext(kind, 1u8, receiver_id, arg0, NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    let u32_0 = argc == 0u32 && (spelling == b"count_ones" || spelling == b"leading_zeros")
    let self_0 = argc == 0u32 && (spelling == b"reverse_bits" || spelling == b"swap_bytes" ||
        spelling == b"to_be" || spelling == b"to_le" || spelling == b"wrapping_neg" || spelling == b"clone")
    let self_1 = argc == 1u32 && (spelling == b"rotate_left" ||
        spelling == b"saturating_add" || spelling == b"saturating_sub" || spelling == b"saturating_mul" ||
        spelling == b"min" || spelling == b"max")
    let opt_1 = argc == 1u32 && (spelling == b"checked_add" || spelling == b"checked_sub" || spelling == b"checked_mul")
    if u32_0 || self_0 || self_1 || opt_1 {
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let exp_arg = if spelling == b"rotate_left" { ValueType.Concrete(Scalar.U32) } else { ValueType.Concrete(sc) }
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res = if !completes { none }
            else if u32_0 { present(ValueType.Concrete(Scalar.U32)) }
            else if opt_1 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(sc))) }
            else { present(ValueType.Concrete(sc)) }
        let op_bind = if argc == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            if spelling == b"checked_add" { present(Binding.Ext(9u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"checked_sub" { present(Binding.Ext(10u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"checked_mul" { present(Binding.Ext(11u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_add" { present(Binding.Ext(12u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_sub" { present(Binding.Ext(13u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_mul" { present(Binding.Ext(14u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"rotate_left" { present(Binding.Ext(16u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else { none }
        } else {
            if spelling == b"count_ones" { present(Binding.Ext(15u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"leading_zeros" { present(Binding.Ext(15u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"swap_bytes" || spelling == b"to_be" { present(Binding.Ext(15u8, 2u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"reverse_bits" { present(Binding.Ext(15u8, 3u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"to_le" || spelling == b"clone" { present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else { none }
        }
        body.record(id, Fact(res, op_bind, none))
        return present(ReceiverCall.Checked(res))
    }
    if argc == 1u32 && spelling == b"cmp" {
        let arg0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(sc)))
        try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, arg0).span)
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
            let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
            let NominalType.Enumeration(ord_id) = *found {
            let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(37u8, 0u8, receiver_id, arg0, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    none
}
