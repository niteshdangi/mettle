import alloc.string.{ String, new }
import nylon_foundation.Span
import nylon_ir.{ Arithmetic, Bitwise, Block, Comparison, ExtOp, Function, FunctionId, Operation, Program, Shift, enumeration, product }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, ScalarArray }
import super.{ CallerArguments, EmitError, OverflowChecks, Value, append_arithmetic, append_array_copy, append_assembly, append_assembly_type, append_compare, append_data_type, append_enum_type, append_format, append_guard, append_hex_u64, append_variant_type, append_identity_symbol, append_operands, append_product_to_fat_ptr, append_product_type, append_result_type, append_shift, append_value, array_byte_size, atomic_scalar_bits, check_product_to_fat_ptr, data_scalar, is_bool_type, is_llvm_fat_ptr_slot, is_llvm_fat_ptr_type, is_llvm_ptr_slot, is_llvm_ptr_type, is_unit_type, llvm_float_name, llvm_type, lookup_function, needs_place_deref, needs_place_spill, product_field_type, require_product_field_type, returns_construction, slot_data_type, slot_is_i32, storage_type, store_array_count, store_scalar, underlying_place_value, value_at }
import super.calls.{ append_array_stores, append_call, append_erased_call, append_indirect_call }
import super.cleanup.{ append_drop_address, append_root_drop, variadic_cursor_root }

fn append_ext_op(mut out: String, read program: Program, read function: Function, read block: Block, block_id: usize,
    base: usize, index: usize, op: ExtOp, span: Span): Unit throws EmitError {
    let k = op.kind
    let parameters = read function.parameters
    if k == 3u8 || k == 23u8 || k == 24u8 { return }
    if k == 90u8 {
        // The variant tag, widened to `usize`.
        let present(id) = program.types.enumeration_of(op.decode_type()) else { throw EmitError.InvalidIr(span) }
        let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(span) }
        let value = value_at(program, block, block_id, base, op.a)
        let deref = is_llvm_ptr_slot(program, function, block, op.a)
        var width = 32u32
        if item.variants.is_empty() {
            let present(tag) = item.representation.tag() else { throw EmitError.InvalidIr(span) }
            width = tag.integer_width()
        }
        if deref {
            append_format(mut out, f"  %enum.ord.{index} = load i{width}, ptr ")
            append_value(mut out, value)
            out.push('\n')
        } else if item.variants.is_empty() {
            append_format(mut out, f"  %enum.ord.{index} = add i{width} 0, ")
            append_value(mut out, value)
            out.push('\n')
        } else {
            append_format(mut out, f"  %enum.ord.{index} = extractvalue ")
            append_enum_type(mut out, id)
            out.push_str(" ")
            append_value(mut out, value)
            out.push_str(", 0\n")
        }
        if width < 64u32 { append_format(mut out, f"  %v{index} = zext i{width} %enum.ord.{index} to i64\n") }
        else if width == 64u32 { append_format(mut out, f"  %v{index} = add i64 0, %enum.ord.{index}\n") }
        else { append_format(mut out, f"  %v{index} = trunc i{width} %enum.ord.{index} to i64\n") }
        return
    }
    if k == 50u8 {
        if !function.owned.is_empty(), let present(symbol) = function.c_symbol.as_view(), symbol.variadic { return }
        out.push_str("  call void @llvm.va_start.p0(ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(")\n")
        return
    }
    if k == 51u8 {
        append_format(mut out, f"  %v{index} = va_arg ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(", ")
        append_data_type(mut out, program, op.decode_type())
        out.push('\n')
        return
    }
    if k == 52u8 {
        out.push_str("  call void @llvm.va_copy.p0(ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        out.push_str(")\n")
        return
    }
    if k == 53u8 {
        out.push_str("  call void @llvm.va_end.p0(ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(")\n")
        return
    }
    if k == 54u8 {
        out.push_str("  call void @nylon.atomic.fence(i32 ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(")\n")
        return
    }
    if k == 55u8 {
        let present(bits) = atomic_scalar_bits(op.scalar) else { throw EmitError.InvalidIr(span) }
        let is_bool = op.scalar.is(Scalar.Bool)
        if is_bool {
            append_format(mut out, f"  %a{index}.z = zext i1 ")
            append_value(mut out, value_at(program, block, block_id, base, op.b))
            out.push_str(" to i8\n")
        }
        if op.flags == 1u8 {
            append_format(mut out, f"  call void @nylon.atomic.store.i{bits}(ptr ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", i{bits} ")
            if is_bool { append_format(mut out, f"%a{index}.z") } else { append_value(mut out, value_at(program, block, block_id, base, op.b)) }
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, op.c))
            out.push_str(")\n")
        } else {
            let rmw_name = if op.flags == 2u8 { "add" } else if op.flags == 3u8 { "sub" } else if op.flags == 4u8 { "xchg" }
                else if op.flags == 10u8 { "and" } else if op.flags == 11u8 { "or" } else if op.flags == 12u8 { "xor" }
                else if op.flags == 13u8 { "nand" }
                else if op.flags == 14u8 { if op.scalar.is_signed() { "max" } else { "umax" } }
                else { if op.scalar.is_signed() { "min" } else { "umin" } }
            if is_bool { append_format(mut out, f"  %a{index}.r = call i{bits} @nylon.atomic.rmw.{rmw_name}.i{bits}(ptr ") }
            else { append_format(mut out, f"  %v{index} = call i{bits} @nylon.atomic.rmw.{rmw_name}.i{bits}(ptr ") }
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", i{bits} ")
            if is_bool { append_format(mut out, f"%a{index}.z") } else { append_value(mut out, value_at(program, block, block_id, base, op.b)) }
            out.push_str(", i32 ")
            append_value(mut out, value_at(program, block, block_id, base, op.c))
            out.push_str(")\n")
            if is_bool {
                append_format(mut out, f"  %v{index} = trunc i8 %a{index}.r to i1\n")
            }
        }
        return
    }
    if k == 26u8 {
        let cell_val = value_at(program, block, block_id, base, op.a)
        append_format(mut out, f"  %optcell.tag.{index} = load i32, ptr ")
        append_value(mut out, cell_val)
        append_format(mut out, f"\n  %optcell.ok.{index} = icmp eq i32 %optcell.tag.{index}, 1\n  %optcell.ptr.{index} = getelementptr {{ i32, ")
        if op.flags == 1u8 {
            append_enum_type(mut out, EnumId(op.b, op.c))
        } else {
            append_product_type(mut out, ProductId(op.b, op.c))
        }
        out.push_str(" }, ptr ")
        append_value(mut out, cell_val)
        append_format(mut out, f", i32 0, i32 1\n  %optcell.sel.{index} = select i1 %optcell.ok.{index}, ptr %optcell.ptr.{index}, ptr null\n  %optcell.t0.{index} = insertvalue {{ i32, ptr }} zeroinitializer, i32 %optcell.tag.{index}, 0\n  %v{index} = insertvalue {{ i32, ptr }} %optcell.t0.{index}, ptr %optcell.sel.{index}, 1\n")
        return
    }
    if k == 25u8 {
        if is_llvm_ptr_slot(program, function, block, op.a) {
            append_format(mut out, f"  %asptr.deref.{index} = load {{ ptr, i64 }}, ptr ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f"\n  %v{index} = extractvalue {{ ptr, i64 }} %asptr.deref.{index}, 0\n")
        } else {
            append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            out.push_str(", 0\n")
        }
        return
    }
    if k == 0u8 {
        append_format(mut out, f"  %v{index} = inttoptr i64 ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(" to ptr\n")
        return
    }
    if k == 1u8 {
        append_format(mut out, f"  %v{index} = ptrtoint ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(" to i64\n")
        return
    }
    if k == 2u8 {
        append_format(mut out, f"  %v{index} = icmp eq ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        out.push_str(", null\n")
        return
    }
    if k == 4u8 {
        let elem_ty = op.decode_type()
        let idx_sc = if let present(sc) = data_scalar(slot_data_type(program, function, block, op.b)) {
            if sc.integer_width() != 0u32 { sc } else { Scalar.Usize }
        } else { Scalar.Usize }
        let idx_ty = llvm_type(idx_sc)
        let inbounds = if op.flags == 0u8 { " inbounds" } else { "" }
        append_format(mut out, f"  %v{index} = getelementptr{inbounds} ")
        if is_bool_type(elem_ty) || is_unit_type(elem_ty) { out.push_str("i8") }
        else { append_data_type(mut out, program, elem_ty) }
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", {idx_ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        out.push('\n')
        return
    }
    if k == 5u8 {
        let ty = op.decode_type()
        if !is_unit_type(ty) {
            let vol = if op.flags == 1u8 { " volatile" } else { "" }
            if !is_llvm_ptr_slot(program, function, block, op.a) && is_llvm_fat_ptr_type(program, ty) &&
                is_llvm_fat_ptr_slot(program, function, block, op.a) {
                append_format(mut out, f"  %v{index} = select i1 true, ")
                append_data_type(mut out, program, ty)
                out.push_str(" ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                out.push_str(", ")
                append_data_type(mut out, program, ty)
                out.push_str(" zeroinitializer\n")
            } else if is_bool_type(ty) {
                append_format(mut out, f"  %pread{index} = load{vol} i8, ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                append_format(mut out, f"\n  %v{index} = trunc i8 %pread{index} to i1\n")
            } else {
                append_format(mut out, f"  %v{index} = load{vol} ")
                append_data_type(mut out, program, ty)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                out.push('\n')
            }
        }
        return
    }
    if k == 6u8 {
        let ty = op.decode_type()
        let vol = if (op.flags & 1u8) != 0u8 { " volatile" } else { "" }
        if !is_unit_type(ty) {
            if is_bool_type(ty) {
                let deref = needs_place_deref(program, function, block, ty, op.b)
                if deref {
                    append_format(mut out, f"  %pw.deref.{index} = load i1, ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, op.b))
                    out.push('\n')
                }
                append_format(mut out, f"  %pwrite{index} = zext i1 ")
                if deref { append_format(mut out, f"%pw.deref.{index}") }
                else { append_value(mut out, value_at(program, block, block_id, base, op.b)) }
                append_format(mut out, f" to i8\n  store{vol} i8 %pwrite{index}, ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                out.push('\n')
            } else {
                let deref = needs_place_deref(program, function, block, ty, op.b)
                if deref {
                    append_format(mut out, f"  %pw.deref.{index} = load ")
                    append_data_type(mut out, program, ty)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, op.b))
                    out.push('\n')
                }
                append_format(mut out, f"  store{vol} ")
                append_data_type(mut out, program, ty)
                out.push_str(" ")
                if deref { append_format(mut out, f"%pw.deref.{index}") }
                else { append_value(mut out, value_at(program, block, block_id, base, op.b)) }
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                out.push('\n')
            }
        }
        return
    }
    if k == 42u8 {
        let present(src_sc) = data_scalar(slot_data_type(program, function, block, op.a)) else { throw EmitError.InvalidIr(span) }
        let res_ty = op.decode_type()
        let present(dst_payload) = program.types.optional_payload_of(res_ty) else { throw EmitError.InvalidIr(span) }
        let present(dst_sc) = data_scalar(program.types.copy_value_type(dst_payload)) else { throw EmitError.InvalidIr(span) }
        let dst_w = dst_sc.integer_width()
        let src_ty = llvm_type(src_sc)
        let dst_ty = llvm_type(dst_sc)
        if src_sc.is_float() {
            let src_name = llvm_float_name(src_sc)
            let kind = if dst_sc.is_signed() { "si" } else { "ui" }
            append_format(mut out, f"  %cc.tr.{index} = call {src_ty} @llvm.trunc.{src_name}({src_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            out.push_str(")\n")
            let lo_bits = if dst_sc.is_signed() {
                (1u64 << 63u64) | ((1023u64 + (dst_w - 1u32) as u64) << 52u64)
            } else { 0u64 }
            let hi_exp = if dst_sc.is_signed() { dst_w - 1u32 } else { dst_w }
            let hi_bits = if src_sc.is(Scalar.F32) && hi_exp >= 128u32 {
                0x7ff0000000000000u64
            } else {
                (1023u64 + hi_exp as u64) << 52u64
            }
            append_format(mut out, f"  %cc.lo.{index} = fcmp oge {src_ty} %cc.tr.{index}, ")
            append_hex_u64(mut out, lo_bits)
            out.push('\n')
            append_format(mut out, f"  %cc.hi.{index} = fcmp olt {src_ty} %cc.tr.{index}, ")
            append_hex_u64(mut out, hi_bits)
            out.push('\n')
            append_format(mut out, f"  %cc.ok.{index} = and i1 %cc.lo.{index}, %cc.hi.{index}\n")
            append_format(mut out, f"  %cc.cast.{index} = call {dst_ty} @llvm.fpto{kind}.sat.{dst_ty}.{src_name}({src_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            out.push_str(")\n")
            append_format(mut out, f"  %cc.tag.{index} = select i1 %cc.ok.{index}, i32 1, i32 0\n")
            append_format(mut out, f"  %cc.p.{index} = insertvalue {{ i32, {dst_ty} }} zeroinitializer, i32 %cc.tag.{index}, 0\n")
            append_format(mut out, f"  %v{index} = insertvalue {{ i32, {dst_ty} }} %cc.p.{index}, {dst_ty} %cc.cast.{index}, 1\n")
            return
        }
        let src_w = src_sc.integer_width()
        let ext_w = if src_w > dst_w { src_w + 1u32 } else { dst_w + 1u32 }
        let ext_op = if src_sc.is_signed() { "sext" } else { "zext" }
        append_format(mut out, f"  %cc.ext.{index} = {ext_op} {src_ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f" to i{ext_w}\n")
        if dst_sc.is_signed() {
            if dst_w == 128u32 {
                append_format(mut out, f"  %cc.lo.{index} = icmp sge i{ext_w} %cc.ext.{index}, -170141183460469231731687303715884105728\n")
                append_format(mut out, f"  %cc.hi.{index} = icmp sle i{ext_w} %cc.ext.{index}, 170141183460469231731687303715884105727\n")
            } else {
                let half = 1u128 << (dst_w - 1u32)
                let hi = half - 1u128
                append_format(mut out, f"  %cc.lo.{index} = icmp sge i{ext_w} %cc.ext.{index}, -{half}\n")
                append_format(mut out, f"  %cc.hi.{index} = icmp sle i{ext_w} %cc.ext.{index}, {hi}\n")
            }
        } else {
            append_format(mut out, f"  %cc.lo.{index} = icmp sge i{ext_w} %cc.ext.{index}, 0\n")
            if dst_w == 128u32 {
                append_format(mut out, f"  %cc.hi.{index} = icmp sle i{ext_w} %cc.ext.{index}, 340282366920938463463374607431768211455\n")
            } else {
                let hi = (1u128 << dst_w) - 1u128
                append_format(mut out, f"  %cc.hi.{index} = icmp sle i{ext_w} %cc.ext.{index}, {hi}\n")
            }
        }
        append_format(mut out, f"  %cc.ok.{index} = and i1 %cc.lo.{index}, %cc.hi.{index}\n")
        if src_w > dst_w {
            append_format(mut out, f"  %cc.cast.{index} = trunc {src_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f" to {dst_ty}\n")
        } else if src_w < dst_w {
            append_format(mut out, f"  %cc.cast.{index} = {ext_op} {src_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f" to {dst_ty}\n")
        } else {
            append_format(mut out, f"  %cc.cast.{index} = select i1 true, {dst_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", {dst_ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            out.push('\n')
        }
        append_format(mut out, f"  %cc.tag.{index} = select i1 %cc.ok.{index}, i32 1, i32 0\n")
        append_format(mut out, f"  %cc.p.{index} = insertvalue {{ i32, {dst_ty} }} zeroinitializer, i32 %cc.tag.{index}, 0\n")
        append_format(mut out, f"  %v{index} = insertvalue {{ i32, {dst_ty} }} %cc.p.{index}, {dst_ty} %cc.cast.{index}, 1\n")
        return
    }
    if k == 43u8 {
        let present(sc) = data_scalar(op.decode_type()) else { throw EmitError.InvalidIr(span) }
        let ty = llvm_type(sc)
        let name = llvm_float_name(sc)
        append_format(mut out, f"  %v{index} = call {ty} @llvm.fma.{name}({ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.c))
        out.push_str(")\n")
        return
    }
    if k == 44u8 {
        let present(sc) = data_scalar(slot_data_type(program, function, block, op.a)) else { throw EmitError.InvalidIr(span) }
        let is_f32 = sc.is(Scalar.F32)
        let ty = llvm_type(sc)
        let fn_suffix = llvm_float_name(sc)
        let ity = if is_f32 { "i32" } else { "i64" }
        let f = op.flags
        let va = value_at(program, block, block_id, base, op.a)
        if f <= 6u8 {
            let exp_mask: u64 = if is_f32 { 2139095040u64 } else { 9218868437227405312u64 }
            let frac_mask: u64 = if is_f32 { 8388607u64 } else { 4503599627370495u64 }
            let sign_mask: u64 = if is_f32 { 2147483648u64 } else { 9223372036854775808u64 }
            append_format(mut out, f"  %fp.b.{index} = bitcast {ty} ")
            append_value(mut out, va)
            append_format(mut out, f" to {ity}\n")
            if f == 5u8 || f == 6u8 {
                append_format(mut out, f"  %fp.s.{index} = and {ity} %fp.b.{index}, {sign_mask}\n")
                let pred = if f == 5u8 { "ne" } else { "eq" }
                append_format(mut out, f"  %v{index} = icmp {pred} {ity} %fp.s.{index}, 0\n")
                return
            }
            append_format(mut out, f"  %fp.e.{index} = and {ity} %fp.b.{index}, {exp_mask}\n")
            append_format(mut out, f"  %fp.sp.{index} = icmp eq {ity} %fp.e.{index}, {exp_mask}\n")
            if f == 2u8 {
                append_format(mut out, f"  %v{index} = xor i1 %fp.sp.{index}, true\n")
                return
            }
            if f == 0u8 || f == 1u8 {
                append_format(mut out, f"  %fp.f.{index} = and {ity} %fp.b.{index}, {frac_mask}\n")
                let pred = if f == 0u8 { "ne" } else { "eq" }
                append_format(mut out, f"  %fp.fc.{index} = icmp {pred} {ity} %fp.f.{index}, 0\n")
                append_format(mut out, f"  %v{index} = and i1 %fp.sp.{index}, %fp.fc.{index}\n")
                return
            }
            if f == 3u8 {
                append_format(mut out, f"  %fp.ez.{index} = icmp eq {ity} %fp.e.{index}, 0\n")
                append_format(mut out, f"  %fp.f.{index} = and {ity} %fp.b.{index}, {frac_mask}\n")
                append_format(mut out, f"  %fp.fnz.{index} = icmp ne {ity} %fp.f.{index}, 0\n")
                append_format(mut out, f"  %v{index} = and i1 %fp.ez.{index}, %fp.fnz.{index}\n")
                return
            }
            append_format(mut out, f"  %fp.enz.{index} = icmp ne {ity} %fp.e.{index}, 0\n")
            append_format(mut out, f"  %fp.nsp.{index} = xor i1 %fp.sp.{index}, true\n")
            append_format(mut out, f"  %v{index} = and i1 %fp.enz.{index}, %fp.nsp.{index}\n")
            return
        }
        if f >= 7u8 && f <= 20u8 {
            let iname = match f {
                7u8 => "fabs",
                8u8 => "sqrt",
                9u8 => "floor",
                10u8 => "ceil",
                11u8 => "trunc",
                12u8 => "round",
                13u8 => "roundeven",
                14u8 => "sin",
                15u8 => "cos",
                16u8 => "exp",
                17u8 => "exp2",
                18u8 => "log",
                19u8 => "log2",
                _ => "log10"
            }
            append_format(mut out, f"  %v{index} = call {ty} @llvm.{iname}.{fn_suffix}({ty} ")
            append_value(mut out, va)
            out.push_str(")\n")
            return
        }
        if f >= 21u8 && f <= 33u8 {
            let cname = match f {
                21u8 => "tan",
                22u8 => "asin",
                23u8 => "acos",
                24u8 => "atan",
                25u8 => "sinh",
                26u8 => "cosh",
                27u8 => "tanh",
                28u8 => "asinh",
                29u8 => "acosh",
                30u8 => "atanh",
                31u8 => "expm1",
                32u8 => "log1p",
                _ => "cbrt"
            }
            let sfx = if is_f32 { "f" } else { "" }
            append_format(mut out, f"  %v{index} = call {ty} @{cname}{sfx}({ty} ")
            append_value(mut out, va)
            out.push_str(")\n")
            return
        }
        if f == 34u8 {
            append_format(mut out, f"  %fp.tr.{index} = call {ty} @llvm.trunc.{fn_suffix}({ty} ")
            append_value(mut out, va)
            append_format(mut out, f")\n  %v{index} = fsub {ty} ")
            append_value(mut out, va)
            append_format(mut out, f", %fp.tr.{index}\n")
            return
        }
        if f == 35u8 {
            append_format(mut out, f"  %v{index} = fdiv {ty} 1.0, ")
            append_value(mut out, va)
            out.push('\n')
            return
        }
        if f == 36u8 {
            append_format(mut out, f"  %fp.nan.{index} = fcmp uno {ty} ")
            append_value(mut out, va)
            out.push_str(", ")
            append_value(mut out, va)
            append_format(mut out, f"\n  %fp.cs.{index} = call {ty} @llvm.copysign.{fn_suffix}({ty} 1.0, {ty} ")
            append_value(mut out, va)
            append_format(mut out, f")\n  %v{index} = select i1 %fp.nan.{index}, {ty} ")
            append_value(mut out, va)
            append_format(mut out, f", {ty} %fp.cs.{index}\n")
            return
        }
        if f == 37u8 || f == 38u8 {
            if is_f32 {
                let bits: u64 = if f == 37u8 { 0x42652ee1u64 } else { 0x3c8efa35u64 }
                append_format(mut out, f"  %fp.fac.{index} = bitcast i32 {bits} to float\n")
            } else {
                let bits: u64 = if f == 37u8 { 0x404ca5dc1a63c1f8u64 } else { 0x3f91df46a2529d39u64 }
                append_format(mut out, f"  %fp.fac.{index} = bitcast i64 {bits} to double\n")
            }
            append_format(mut out, f"  %v{index} = fmul {ty} ")
            append_value(mut out, va)
            append_format(mut out, f", %fp.fac.{index}\n")
            return
        }
        if f == 39u8 || f == 40u8 {
            let up = f == 39u8
            let sign_mask: u64 = if is_f32 { 2147483648u64 } else { 9223372036854775808u64 }
            let exp_mask: u64 = if is_f32 { 2139095040u64 } else { 9218868437227405312u64 }
            let zero_bits: u64 = if up { 1u64 } else { sign_mask | 1u64 }
            append_format(mut out, f"  %nu.b.{index} = bitcast {ty} ")
            append_value(mut out, va)
            append_format(mut out, f" to {ity}\n  %nu.sm.{index} = and {ity} %nu.b.{index}, {sign_mask}\n")
            append_format(mut out, f"  %nu.neg.{index} = icmp ne {ity} %nu.sm.{index}, 0\n")
            append_format(mut out, f"  %nu.pos.{index} = xor i1 %nu.neg.{index}, true\n")
            append_format(mut out, f"  %nu.z.{index} = fcmp oeq {ty} ")
            append_value(mut out, va)
            append_format(mut out, f", 0.0\n  %nu.em.{index} = and {ity} %nu.b.{index}, {exp_mask}\n")
            append_format(mut out, f"  %nu.sp.{index} = icmp eq {ity} %nu.em.{index}, {exp_mask}\n")
            append_format(mut out, f"  %nu.nan.{index} = fcmp uno {ty} ")
            append_value(mut out, va)
            out.push_str(", ")
            append_value(mut out, va)
            let inf_dir = if up { "pos" } else { "neg" }
            let dec_dir = if up { "neg" } else { "pos" }
            append_format(mut out, f"\n  %nu.inf.{index} = and i1 %nu.sp.{index}, %nu.{inf_dir}.{index}\n")
            append_format(mut out, f"  %nu.unch.{index} = or i1 %nu.nan.{index}, %nu.inf.{index}\n")
            append_format(mut out, f"  %nu.dec.{index} = sub {ity} %nu.b.{index}, 1\n")
            append_format(mut out, f"  %nu.inc.{index} = add {ity} %nu.b.{index}, 1\n")
            append_format(mut out, f"  %nu.step.{index} = select i1 %nu.{dec_dir}.{index}, {ity} %nu.dec.{index}, {ity} %nu.inc.{index}\n")
            append_format(mut out, f"  %nu.zsel.{index} = select i1 %nu.z.{index}, {ity} {zero_bits}, {ity} %nu.step.{index}\n")
            append_format(mut out, f"  %nu.res.{index} = select i1 %nu.unch.{index}, {ity} %nu.b.{index}, {ity} %nu.zsel.{index}\n")
            append_format(mut out, f"  %v{index} = bitcast {ity} %nu.res.{index} to {ty}\n")
            return
        }
        let vb = value_at(program, block, block_id, base, op.b)
        if f == 41u8 || f == 42u8 || f == 46u8 || f == 47u8 {
            let iname = if f == 41u8 { "copysign" } else if f == 42u8 { "pow" } else if f == 46u8 { "minnum" } else { "maxnum" }
            append_format(mut out, f"  %v{index} = call {ty} @llvm.{iname}.{fn_suffix}({ty} ")
            append_value(mut out, va)
            append_format(mut out, f", {ty} ")
            append_value(mut out, vb)
            out.push_str(")\n")
            return
        }
        if f == 43u8 {
            append_format(mut out, f"  %lg.n.{index} = call {ty} @llvm.log.{fn_suffix}({ty} ")
            append_value(mut out, va)
            append_format(mut out, f")\n  %lg.d.{index} = call {ty} @llvm.log.{fn_suffix}({ty} ")
            append_value(mut out, vb)
            append_format(mut out, f")\n  %v{index} = fdiv {ty} %lg.n.{index}, %lg.d.{index}\n")
            return
        }
        if f == 44u8 || f == 45u8 {
            let cname = if f == 44u8 { "atan2" } else { "hypot" }
            let sfx = if is_f32 { "f" } else { "" }
            append_format(mut out, f"  %v{index} = call {ty} @{cname}{sfx}({ty} ")
            append_value(mut out, va)
            append_format(mut out, f", {ty} ")
            append_value(mut out, vb)
            out.push_str(")\n")
            return
        }
        if f == 48u8 || f == 49u8 {
            append_format(mut out, f"  %eu.r.{index} = frem {ty} ")
            append_value(mut out, va)
            out.push_str(", ")
            append_value(mut out, vb)
            append_format(mut out, f"\n  %eu.neg.{index} = fcmp olt {ty} %eu.r.{index}, 0.0\n")
            if f == 48u8 {
                append_format(mut out, f"  %eu.div.{index} = fdiv {ty} ")
                append_value(mut out, va)
                out.push_str(", ")
                append_value(mut out, vb)
                append_format(mut out, f"\n  %eu.q.{index} = call {ty} @llvm.trunc.{fn_suffix}({ty} %eu.div.{index})\n")
                append_format(mut out, f"  %eu.bp.{index} = fcmp ogt {ty} ")
                append_value(mut out, vb)
                append_format(mut out, f", 0.0\n  %eu.qm.{index} = fsub {ty} %eu.q.{index}, 1.0\n")
                append_format(mut out, f"  %eu.qp.{index} = fadd {ty} %eu.q.{index}, 1.0\n")
                append_format(mut out, f"  %eu.adj.{index} = select i1 %eu.bp.{index}, {ty} %eu.qm.{index}, {ty} %eu.qp.{index}\n")
                append_format(mut out, f"  %v{index} = select i1 %eu.neg.{index}, {ty} %eu.adj.{index}, {ty} %eu.q.{index}\n")
                return
            }
            append_format(mut out, f"  %eu.mag.{index} = call {ty} @llvm.fabs.{fn_suffix}({ty} ")
            append_value(mut out, vb)
            append_format(mut out, f")\n  %eu.adj.{index} = fadd {ty} %eu.r.{index}, %eu.mag.{index}\n")
            append_format(mut out, f"  %eu.r1.{index} = select i1 %eu.neg.{index}, {ty} %eu.adj.{index}, {ty} %eu.r.{index}\n")
            append_format(mut out, f"  %eu.ge.{index} = fcmp oge {ty} %eu.r1.{index}, %eu.mag.{index}\n")
            append_format(mut out, f"  %eu.r2.{index} = select i1 %eu.ge.{index}, {ty} 0.0, {ty} %eu.r1.{index}\n")
            append_format(mut out, f"  %eu.ez.{index} = fcmp oeq {ty} %eu.r2.{index}, 0.0\n")
            append_format(mut out, f"  %v{index} = select i1 %eu.ez.{index}, {ty} 0.0, {ty} %eu.r2.{index}\n")
            return
        }
        if f == 50u8 {
            if is_f32 {
                append_format(mut out, f"  %mp.a.{index} = fpext float ")
                append_value(mut out, va)
                append_format(mut out, f" to double\n  %mp.b.{index} = fpext float ")
                append_value(mut out, vb)
                append_format(mut out, f" to double\n  %mp.s.{index} = fadd double %mp.a.{index}, %mp.b.{index}\n")
                append_format(mut out, f"  %mp.h.{index} = fdiv double %mp.s.{index}, 2.0\n")
                append_format(mut out, f"  %v{index} = fptrunc double %mp.h.{index} to float\n")
                return
            }
            append_format(mut out, f"  %mp.lo.{index} = bitcast i64 9007199254740992 to double\n")
            append_format(mut out, f"  %mp.hi.{index} = bitcast i64 9214364837600034815 to double\n")
            append_format(mut out, f"  %mp.aa.{index} = call double @llvm.fabs.f64(double ")
            append_value(mut out, va)
            append_format(mut out, f")\n  %mp.ab.{index} = call double @llvm.fabs.f64(double ")
            append_value(mut out, vb)
            append_format(mut out, f")\n  %mp.ha.{index} = fdiv double ")
            append_value(mut out, va)
            append_format(mut out, f", 2.0\n  %mp.hb.{index} = fdiv double ")
            append_value(mut out, vb)
            append_format(mut out, f", 2.0\n  %mp.sa.{index} = fcmp ole double %mp.aa.{index}, %mp.hi.{index}\n")
            append_format(mut out, f"  %mp.sb.{index} = fcmp ole double %mp.ab.{index}, %mp.hi.{index}\n")
            append_format(mut out, f"  %mp.sm.{index} = and i1 %mp.sa.{index}, %mp.sb.{index}\n")
            append_format(mut out, f"  %mp.r0.{index} = fadd double %mp.ha.{index}, %mp.hb.{index}\n")
            append_format(mut out, f"  %mp.bl.{index} = fcmp olt double %mp.ab.{index}, %mp.lo.{index}\n")
            append_format(mut out, f"  %mp.r1a.{index} = fadd double %mp.ha.{index}, ")
            append_value(mut out, vb)
            append_format(mut out, f"\n  %mp.r1.{index} = select i1 %mp.bl.{index}, double %mp.r1a.{index}, double %mp.r0.{index}\n")
            append_format(mut out, f"  %mp.al.{index} = fcmp olt double %mp.aa.{index}, %mp.lo.{index}\n")
            append_format(mut out, f"  %mp.r2a.{index} = fadd double ")
            append_value(mut out, va)
            append_format(mut out, f", %mp.hb.{index}\n  %mp.r2.{index} = select i1 %mp.al.{index}, double %mp.r2a.{index}, double %mp.r1.{index}\n")
            append_format(mut out, f"  %mp.sum.{index} = fadd double ")
            append_value(mut out, va)
            out.push_str(", ")
            append_value(mut out, vb)
            append_format(mut out, f"\n  %mp.dir.{index} = fdiv double %mp.sum.{index}, 2.0\n")
            append_format(mut out, f"  %v{index} = select i1 %mp.sm.{index}, double %mp.dir.{index}, double %mp.r2.{index}\n")
            return
        }
        if f == 51u8 {
            append_format(mut out, f"  %v{index} = call {ty} @llvm.powi.{fn_suffix}.i32({ty} ")
            append_value(mut out, va)
            out.push_str(", i32 ")
            append_value(mut out, vb)
            out.push_str(")\n")
            return
        }
        let vc = value_at(program, block, block_id, base, op.c)
        append_format(mut out, f"  %cl.lt.{index} = fcmp olt {ty} ")
        append_value(mut out, va)
        out.push_str(", ")
        append_value(mut out, vb)
        append_format(mut out, f"\n  %cl.lo.{index} = select i1 %cl.lt.{index}, {ty} ")
        append_value(mut out, vb)
        append_format(mut out, f", {ty} ")
        append_value(mut out, va)
        append_format(mut out, f"\n  %cl.gt.{index} = fcmp ogt {ty} %cl.lo.{index}, ")
        append_value(mut out, vc)
        append_format(mut out, f"\n  %v{index} = select i1 %cl.gt.{index}, {ty} ")
        append_value(mut out, vc)
        append_format(mut out, f", {ty} %cl.lo.{index}\n")
        return
    }
    if k == 45u8 {
        let present(sc) = data_scalar(op.decode_type()) else { throw EmitError.InvalidIr(span) }
        let is_float = sc.is_float()
        let width = if is_float { sc.float_width() } else { sc.integer_width() }
        let ity = if width == 8u32 { "i8" } else if width == 16u32 { "i16" } else if width == 32u32 { "i32" } else if width == 64u32 { "i64" } else { "i128" }
        let swap = op.flags == 0u8 && width > 8u32
        let arr_val = value_at(program, block, block_id, base, op.a)
        if !swap && !is_float {
            append_format(mut out, f"  %v{index} = load {ity}, ptr ")
            append_value(mut out, arr_val)
            out.push_str(", align 1\n")
            return
        }
        append_format(mut out, f"  %fb.raw.{index} = load {ity}, ptr ")
        append_value(mut out, arr_val)
        out.push_str(", align 1\n")
        if swap && !is_float {
            append_format(mut out, f"  %v{index} = call {ity} @llvm.bswap.{ity}({ity} %fb.raw.{index})\n")
            return
        }
        let fty = llvm_type(sc)
        if swap {
            append_format(mut out, f"  %fb.sw.{index} = call {ity} @llvm.bswap.{ity}({ity} %fb.raw.{index})\n")
            append_format(mut out, f"  %v{index} = bitcast {ity} %fb.sw.{index} to {fty}\n")
            return
        }
        append_format(mut out, f"  %v{index} = bitcast {ity} %fb.raw.{index} to {fty}\n")
        return
    }
    if k == 7u8 {
        let elem_ty = op.decode_type()
        if !is_unit_type(elem_ty) {
            append_format(mut out, f"  %pcopy.end.{index} = getelementptr ")
            if is_bool_type(elem_ty) { out.push_str("i8") }
            else { append_data_type(mut out, program, elem_ty) }
            out.push_str(", ptr null, i64 ")
            append_value(mut out, value_at(program, block, block_id, base, op.c))
            if op.flags == 2u8 {
                append_format(mut out, f"\n  %pcopy.bytes.{index} = ptrtoint ptr %pcopy.end.{index} to i64\n  call void @llvm.memset.p0.i64(ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                out.push_str(", i8 ")
                append_value(mut out, value_at(program, block, block_id, base, op.b))
                append_format(mut out, f", i64 %pcopy.bytes.{index}, i1 false)\n")
            } else {
                append_format(mut out, f"\n  %pcopy.bytes.{index} = ptrtoint ptr %pcopy.end.{index} to i64\n  call void @llvm.")
                if op.flags != 0u8 { out.push_str("memmove") } else { out.push_str("memcpy") }
                out.push_str(".p0.p0.i64(ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.b))
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.a))
                append_format(mut out, f", i64 %pcopy.bytes.{index}, i1 false)\n")
            }
        }
        return
    }
    if k == 8u8 {
        append_format(mut out, f"  %ms.p.{index} = insertvalue {{ ptr, i64 }} undef, ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", 0\n  %v{index} = insertvalue {{ ptr, i64 }} %ms.p.{index}, i64 ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        out.push_str(", 1\n")
        return
    }
    let scalar = op.scalar
    let ty = llvm_type(scalar)
    if k >= 9u8 && k <= 11u8 {
        if op.flags == 1u8 {
            let res_ty = op.decode_type()
            let ovf_sc = if let present(pid) = program.types.product_of(res_ty) {
                let present(prod) = nylon_ir.nominal_product(program, pid) else { throw EmitError.InvalidIr(span) }
                let present(sc) = data_scalar(prod.fields[0usize]) else { throw EmitError.InvalidIr(span) }
                sc
            } else {
                let tid = res_ty.id()
                if !program.types.contains(tid) || !program.types.is_product(tid) || program.types.product(tid).fields.is_empty() {
                    throw EmitError.InvalidIr(span)
                }
                let present(sc) = store_scalar(program.types.product(tid).fields[0usize].ty) else { throw EmitError.InvalidIr(span) }
                sc
            }
            let oty = llvm_type(ovf_sc)
            let osign = if ovf_sc.is_signed() { "s" } else { "u" }
            let oname = if k == 9u8 { "add" } else if k == 10u8 { "sub" } else { "mul" }
            append_format(mut out, f"  %ovf.r.{index} = call {{ {oty}, i1 }} @llvm.{osign}{oname}.with.overflow.{oty}({oty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", {oty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.b))
            append_format(mut out, f")\n  %ovf.v.{index} = extractvalue {{ {oty}, i1 }} %ovf.r.{index}, 0\n  %ovf.o.{index} = extractvalue {{ {oty}, i1 }} %ovf.r.{index}, 1\n  %ovf.p.{index} = insertvalue ")
            append_data_type(mut out, program, res_ty)
            append_format(mut out, f" zeroinitializer, {oty} %ovf.v.{index}, 0\n  %v{index} = insertvalue ")
            append_data_type(mut out, program, res_ty)
            append_format(mut out, f" %ovf.p.{index}, i1 %ovf.o.{index}, 1\n")
            return
        }
        let sign = if scalar.is_signed() { "s" } else { "u" }
        let name = if k == 9u8 { "add" } else if k == 10u8 { "sub" } else { "mul" }
        append_format(mut out, f"  %chk.r.{index} = call {{ {ty}, i1 }} @llvm.{sign}{name}.with.overflow.{ty}({ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        append_format(mut out, f")\n  %chk.v.{index} = extractvalue {{ {ty}, i1 }} %chk.r.{index}, 0\n  %chk.o.{index} = extractvalue {{ {ty}, i1 }} %chk.r.{index}, 1\n  %chk.t.{index} = select i1 %chk.o.{index}, i32 0, i32 1\n  %chk.p.{index} = insertvalue {{ i32, {ty} }} zeroinitializer, i32 %chk.t.{index}, 0\n  %v{index} = insertvalue {{ i32, {ty} }} %chk.p.{index}, {ty} %chk.v.{index}, 1\n")
        return
    }
    if k >= 12u8 && k <= 14u8 {
        if scalar.is_signed() && (k == 12u8 || k == 13u8) {
            let name = if k == 12u8 { "sadd.sat" } else { "ssub.sat" }
            append_format(mut out, f"  %v{index} = call {ty} @llvm.{name}.{ty}({ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", {ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.b))
            out.push_str(")\n")
            return
        }
        let sign = if scalar.is_signed() { "s" } else { "u" }
        let name = if k == 12u8 { "add" } else if k == 13u8 { "sub" } else { "mul" }
        let max_val = scalar.integer_mask() >> (scalar.is_signed() as u32)
        append_format(mut out, f"  %sat.r.{index} = call {{ {ty}, i1 }} @llvm.{sign}{name}.with.overflow.{ty}({ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", {ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        append_format(mut out, f")\n  %sat.v.{index} = extractvalue {{ {ty}, i1 }} %sat.r.{index}, 0\n  %sat.o.{index} = extractvalue {{ {ty}, i1 }} %sat.r.{index}, 1\n")
        if k == 14u8 && scalar.is_signed() {
            let min_val = 1u128 << (scalar.integer_width() - 1u32)
            append_format(mut out, f"  %sat.xor.{index} = xor {ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", ")
            append_value(mut out, value_at(program, block, block_id, base, op.b))
            append_format(mut out, f"\n  %sat.neg.{index} = icmp slt {ty} %sat.xor.{index}, 0\n  %sat.bound.{index} = select i1 %sat.neg.{index}, {ty} {min_val}, {ty} {max_val}\n  %v{index} = select i1 %sat.o.{index}, {ty} %sat.bound.{index}, {ty} %sat.v.{index}\n")
        } else {
            let sat_val = if k == 13u8 { 0u128 } else { max_val }
            append_format(mut out, f"  %v{index} = select i1 %sat.o.{index}, {ty} {sat_val}, {ty} %sat.v.{index}\n")
        }
        return
    }
    let width = scalar.integer_width()
    if k == 16u8 {
        let value = value_at(program, block, block_id, base, op.a)
        let amount = value_at(program, block, block_id, base, op.b)
        if width != 32u32 {
            let opcode = if width < 32u32 { "trunc" } else { "zext" }
            append_format(mut out, f"  %rotl{index} = {opcode} i32 ")
            append_value(mut out, amount)
            append_format(mut out, f" to {ty}\n")
        }
        append_format(mut out, f"  %v{index} = call {ty} @llvm.fshl.{ty}({ty} ")
        append_value(mut out, value)
        append_format(mut out, f", {ty} ")
        append_value(mut out, value)
        append_format(mut out, f", {ty} ")
        if width == 32u32 { append_value(mut out, amount) }
        else { append_format(mut out, f"%rotl{index}") }
        out.push_str(")\n")
        return
    }
    if k == 17u8 {
        let prod_id = ProductId(op.mod_idx, op.type_idx)
        let member = op.c
        let field_ty = try require_product_field_type(program, prod_id, member, span)
        if !is_unit_type(field_ty) {
            let deref = needs_place_deref(program, function, block, field_ty, op.b)
            if deref {
                append_format(mut out, f"  %sfield.deref.{index} = load ")
                append_data_type(mut out, program, field_ty)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, op.b))
                out.push('\n')
            }
            append_format(mut out, f"  %sfield{index} = getelementptr ")
            append_product_type(mut out, prod_id)
            out.push_str(", ptr ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", i32 0, i32 {member}\n  store ")
            append_data_type(mut out, program, field_ty)
            out.push_str(" ")
            if deref { append_format(mut out, f"%sfield.deref.{index}") }
            else { append_value(mut out, value_at(program, block, block_id, base, op.b)) }
            append_format(mut out, f", ptr %sfield{index}\n")
        }
        return
    }
    if k == 22u8 {
        let present(src_sc) = data_scalar(slot_data_type(program, function, block, op.a)) else {
            throw EmitError.InvalidIr(span)
        }
        if !src_sc.has_scalar_storage() || !op.scalar.has_scalar_storage() ||
            src_sc.hosted_layout().size != op.scalar.hosted_layout().size {
            throw EmitError.InvalidIr(span)
        }
        let src_ty = llvm_type(src_sc)
        let dst_ty = llvm_type(op.scalar)
        let val = value_at(program, block, block_id, base, op.a)
        if src_sc.is(Scalar.Bool) && !op.scalar.is(Scalar.Bool) {
            append_format(mut out, f"  %v{index} = zext i1 ")
            append_value(mut out, val)
            append_format(mut out, f" to {dst_ty}\n")
        } else if !src_sc.is(Scalar.Bool) && op.scalar.is(Scalar.Bool) {
            append_format(mut out, f"  %v{index} = trunc {src_ty} ")
            append_value(mut out, val)
            out.push_str(" to i1\n")
        } else if src_ty == dst_ty {
            append_format(mut out, f"  %v{index} = select i1 true, {dst_ty} ")
            append_value(mut out, val)
            append_format(mut out, f", {dst_ty} ")
            append_value(mut out, val)
            out.push('\n')
        } else {
            append_format(mut out, f"  %v{index} = bitcast {src_ty} ")
            append_value(mut out, val)
            append_format(mut out, f" to {dst_ty}\n")
        }
        return
    }
    if k == 21u8 {
        let elem_prod = ProductId(op.mod_idx, op.type_idx)
        if is_llvm_ptr_slot(program, function, block, op.a) {
            append_format(mut out, f"  %sptr.deref.{index} = load {{ ptr, i64 }}, ptr ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f"\n  %sptr{index} = extractvalue {{ ptr, i64 }} %sptr.deref.{index}, 0\n  %v{index} = getelementptr ")
        } else {
            append_format(mut out, f"  %sptr{index} = extractvalue {{ ptr, i64 }} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            append_format(mut out, f", 0\n  %v{index} = getelementptr ")
        }
        if op.flags == 1u8 {
            out.push_str("{ i32, ")
            append_product_type(mut out, elem_prod)
            out.push_str(" }")
        } else {
            append_product_type(mut out, elem_prod)
        }
        out.push_str(", ptr %sptr")
        append_format(mut out, f"{index}")
        let idx21_sc = if let present(sc) = data_scalar(slot_data_type(program, function, block, op.b)) {
            if sc.integer_width() != 0u32 { sc } else { Scalar.Usize }
        } else { Scalar.Usize }
        let idx21_ty = llvm_type(idx21_sc)
        append_format(mut out, f", {idx21_ty} ")
        append_value(mut out, value_at(program, block, block_id, base, op.b))
        out.push_str("\n")
        return
    }
    if k == 20u8 {
        let owner_prod = ProductId(op.b, op.c)
        let member = op.flags as usize
        append_format(mut out, f"  %v{index} = getelementptr ")
        append_product_type(mut out, owner_prod)
        out.push_str(", ptr ")
        append_value(mut out, value_at(program, block, block_id, base, op.a))
        append_format(mut out, f", i32 0, i32 {member}\n")
        return
    }
    if k == 19u8 {
        let target_ty = op.decode_type()
        if nylon_ir.is_owned(program, target_ty) {
            if let present((_, place_access)) = program.types.product_place(target_ty), let PointerAccess.Mut = place_access {
                    out.push_str("  call void ")
                    append_drop_address(mut out, program, target_ty, false)
                    out.push_str("(ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                } else if let present(payload) = program.types.optional_payload_of(target_ty) {
                    match payload {
                        nylon_types.CopyPayload.Product(pid) => {
                            let owner = pid.module_index
                            let idx = pid.index
                            append_format(mut out, f"  call void @nylon.drop.opt.product.{owner}.{idx}(ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, op.a))
                            out.push_str(", i32 0)\n")
                        },
                        nylon_types.CopyPayload.Enumeration(eid) => {
                            let owner = eid.module_index
                            let idx = eid.index
                            append_format(mut out, f"  call void @nylon.drop.opt.enum.{owner}.{idx}(ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, op.a))
                            out.push_str(", i32 0)\n")
                        },
                        nylon_types.CopyPayload.Store(tid) => {
                            let idx = tid.index
                            append_format(mut out, f"  call void @nylon.drop.opt.store.0.{idx}(ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, op.a))
                            out.push_str(", i32 0)\n")
                        },
                        _ => { throw EmitError.InvalidIr(span) }
                    }
                } else if let present(outcome) = program.types.outcome_of(target_ty) {
                    let (ok_t, ok_a, ok_b) = outcome.ok.identity_key()
                    let (err_t, err_a, err_b) = outcome.err.identity_key()
                    append_format(mut out, f"  call void @nylon.drop.outcome.{ok_t}.{ok_a}.{ok_b}.{err_t}.{err_a}.{err_b}(ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                } else if let DataType.Store(_) = target_ty {
                    out.push_str("  call void ")
                    append_drop_address(mut out, program, target_ty, false)
                    out.push_str("(ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, op.a))
                    out.push_str(", i32 0)\n")
                } else { throw EmitError.InvalidIr(span) }
        }
        return
    }
    if k == 15u8 {
        if op.flags == 2u8 && width == 8u32 {
            append_format(mut out, f"  %v{index} = or i8 ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            out.push_str(", 0\n")
        } else {
            let is_u32 = op.flags == 0u8 || op.flags == 1u8
            if is_u32 && width != 32u32 { append_format(mut out, f"  %iu{index}") }
            else { append_format(mut out, f"  %v{index}") }
            let intr = if op.flags == 0u8 { "ctpop" } else if op.flags == 1u8 { "ctlz" } else if op.flags == 2u8 { "bswap" } else { "bitreverse" }
            append_format(mut out, f" = call {ty} @llvm.{intr}.{ty}({ty} ")
            append_value(mut out, value_at(program, block, block_id, base, op.a))
            if op.flags == 1u8 { out.push_str(", i1 false") }
            out.push_str(")\n")
            if is_u32 && width != 32u32 {
                let opcode = if width < 32u32 { "zext" } else { "trunc" }
                append_format(mut out, f"  %v{index} = {opcode} {ty} %iu{index} to i32\n")
            }
        }
    }
}

pub parent fn append_instructions<region r>(mut out: String, mut allocas: String, read program: Program, function: FunctionId, read signature: Function,
    read block: Block, block_id: usize, base: usize, checks: OverflowChecks,
    mut callers: CallerArguments<region r>): Unit throws EmitError {
    let result = signature.result
    let tracking = signature.track_caller
    for offset in 0usize..block.instructions.len() {
        let index = base + offset
        let instruction = read block.instructions[offset]
        match read instruction.operation {
            Operation.Integer(_, _) | Operation.Boolean(_) | Operation.Unit | Operation.Parameter(_) => {},
            Operation.EnumVariant(id, ordinal) => {
                let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                if item.variants.is_empty() {
                    let present(tag) = item.representation.tag() else { throw EmitError.InvalidIr(instruction.span) }
                    let tag_ty = llvm_type(tag)
                    append_format(mut out, f"  %v{index} = add {tag_ty} 0, {ordinal}\n")
                } else {
                    append_format(mut out, f"  %v{index} = insertvalue ")
                    append_enum_type(mut out, id)
                    append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                }
            },
            Operation.StaticAddress(_) | Operation.AtomicOrder(_) | Operation.ProjectOptionalCell(_) => {},
            Operation.ReplaceOptionalCell(id, pointer, source) => {
                let owner = id.module_index
                let member = id.index
                append_format(mut out, f"  call void @nylon.cell.replace.{owner}.{member}(ptr ")
                append_value(mut out, value_at(program, block, block_id, base, pointer))
                append_format(mut out, f", ptr %root{source}, ptr %live{source})\n")
            },
            Operation.AtomicLoad(address, order) => {
                if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, signature, block, address)) {
                        let present(bits) = atomic_scalar_bits(sc) else { throw EmitError.InvalidIr(instruction.span) }
                        if sc.is(Scalar.Bool) {
                            append_format(mut out, f"  %a{index}.r = call i8 @nylon.atomic.load.i8(ptr ")
                        } else {
                            append_format(mut out, f"  %v{index} = call i{bits} @nylon.atomic.load.i{bits}(ptr ")
                        }
                        append_value(mut out, value_at(program, block, block_id, base, address))
                        out.push_str(", i32 ")
                        append_value(mut out, value_at(program, block, block_id, base, order))
                        out.push_str(")\n")
                        if sc.is(Scalar.Bool) {
                            append_format(mut out, f"  %v{index} = trunc i8 %a{index}.r to i1\n")
                        }
                    } else { match slot_data_type(program, signature, block, address) {
                    _ => {
                        append_format(mut out, f"  %v{index} = call ptr @nylon.atomic.load(ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, address))
                        out.push_str(", i32 ")
                        append_value(mut out, value_at(program, block, block_id, base, order))
                        out.push_str(")\n")
                    },
                } }
            },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => {
                if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, signature, block, address)) {
                        let present(bits) = atomic_scalar_bits(sc) else { throw EmitError.InvalidIr(instruction.span) }
                        if sc.is(Scalar.Bool) {
                            append_format(mut out, f"  %a{index}.e = zext i1 ")
                            append_value(mut out, value_at(program, block, block_id, base, expected))
                            append_format(mut out, f" to i8\n  %a{index}.d = zext i1 ")
                            append_value(mut out, value_at(program, block, block_id, base, desired))
                            append_format(mut out, f" to i8\n  %a{index}.r = call {{ i1, i8, i8 }} @nylon.atomic.cmpxchg.i8(ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, address))
                            append_format(mut out, f", i8 %a{index}.e, i8 %a{index}.d, i32 ")
                            append_value(mut out, value_at(program, block, block_id, base, success_order))
                            out.push_str(", i32 ")
                            append_value(mut out, value_at(program, block, block_id, base, failure_order))
                            append_format(mut out, f")\n  %a{index}.t = extractvalue {{ i1, i8, i8 }} %a{index}.r, 0\n")
                            append_format(mut out, f"  %a{index}.v8 = extractvalue {{ i1, i8, i8 }} %a{index}.r, 1\n")
                            append_format(mut out, f"  %a{index}.v = trunc i8 %a{index}.v8 to i1\n")
                            append_format(mut out, f"  %a{index}.o0 = insertvalue {{ i1, i1, i1 }} poison, i1 %a{index}.t, 0\n")
                            append_format(mut out, f"  %a{index}.o1 = insertvalue {{ i1, i1, i1 }} %a{index}.o0, i1 %a{index}.v, 1\n")
                            append_format(mut out, f"  %v{index} = insertvalue {{ i1, i1, i1 }} %a{index}.o1, i1 %a{index}.v, 2\n")
                        } else {
                            append_format(mut out, f"  %v{index} = call {{ i1, i{bits}, i{bits} }} @nylon.atomic.cmpxchg.i{bits}(ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, address))
                            append_format(mut out, f", i{bits} ")
                            append_value(mut out, value_at(program, block, block_id, base, expected))
                            append_format(mut out, f", i{bits} ")
                            append_value(mut out, value_at(program, block, block_id, base, desired))
                            out.push_str(", i32 ")
                            append_value(mut out, value_at(program, block, block_id, base, success_order))
                            out.push_str(", i32 ")
                            append_value(mut out, value_at(program, block, block_id, base, failure_order))
                            out.push_str(")\n")
                        }
                    } else { match slot_data_type(program, signature, block, address) {
                    _ => {
                        append_format(mut out, f"  %v{index} = call {{ i1, ptr, ptr }} @nylon.atomic.compare_exchange(ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, address))
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, expected))
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, desired))
                        out.push_str(", i32 ")
                        append_value(mut out, value_at(program, block, block_id, base, success_order))
                        out.push_str(", i32 ")
                        append_value(mut out, value_at(program, block, block_id, base, failure_order))
                        out.push_str(")\n")
                    },
                } }
            },
            Operation.TypeIdentity(identity) => {
                append_format(mut out, f"  %v{index} = ptrtoint ptr ")
                append_identity_symbol(mut out, identity)
                out.push_str(" to i64\n")
            },
            Operation.ProjectByteTail(_, _) | Operation.ByteFromRef(_) | Operation.ByteTransmute(_, _) | Operation.ByteReborrow(_, _) => {},
            Operation.LocalStorage(value, initial) => {
                if let present(array) = program.types.array_of(value) {
                    append_array_copy(mut out, Value.Register(index), value_at(program, block, block_id, base, initial),
                        try array_byte_size(array, instruction.span))
                    continue
                }
                let deref = needs_place_deref(program, signature, block, value, initial)
                if deref {
                    append_format(mut out, f"  %local.deref.{index} = load ")
                    append_data_type(mut out, program, value)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, initial))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                if deref { append_format(mut out, f"%local.deref.{index}") }
                else { append_value(mut out, value_at(program, block, block_id, base, initial)) }
                append_format(mut out, f", ptr %v{index}\n")
            },
            Operation.LoadStorage(place) => {
                let value = storage_type(program, signature, block, place)
                if let present(array) = program.types.array_of(value) {
                    append_array_copy(mut out, Value.Register(index), value_at(program, block, block_id, base, place),
                        try array_byte_size(array, instruction.span))
                    continue
                }
                if !is_llvm_ptr_slot(program, signature, block, place) {
                    append_format(mut out, f"  %v{index} = select i1 true, ")
                    append_data_type(mut out, program, value)
                    out.push_str(" ")
                    append_value(mut out, value_at(program, block, block_id, base, place))
                    out.push_str(", ")
                    append_data_type(mut out, program, value)
                    out.push_str(" zeroinitializer\n")
                    continue
                }
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, value)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.StoreStorage(place, operand) => {
                let value = storage_type(program, signature, block, place)
                if let present(array) = program.types.array_of(value) {
                    append_array_copy(mut out, value_at(program, block, block_id, base, place), value_at(program, block, block_id, base, operand),
                        try array_byte_size(array, instruction.span))
                    continue
                }
                let deref = needs_place_deref(program, signature, block, value, operand)
                if deref {
                    append_format(mut out, f"  %store.deref.{index} = load ")
                    append_data_type(mut out, program, value)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, value)
                out.push_str(" ")
                if deref { append_format(mut out, f"%store.deref.{index}") }
                else { append_value(mut out, value_at(program, block, block_id, base, operand)) }
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, place))
                out.push_str("\n")
            },
            Operation.InitOwned(root, operand) => {
                if root >= signature.owned.len() { throw EmitError.InvalidIr(instruction.span) }
                // The C wrapper initialized this root with va_start; the body must not overwrite it.
                if block_id == 0usize, let present(cursor) = variadic_cursor_root(signature), cursor == root { continue }
                let root_ty = signature.owned[root].value_type
                let deref = needs_place_deref(program, signature, block, root_ty, operand)
                let cap_target: FunctionId? = if operand >= block.parameters.len() && operand - block.parameters.len() < block.instructions.len() {
                    match read block.instructions[operand - block.parameters.len()].operation {
                        Operation.CaptureCall(target, _) => present(target),
                        _ => none
                    }
                } else { none }
                if !deref, let present(out_ty) = program.types.outcome_of(root_ty), is_llvm_ptr_type(program, program.types.effect_value_type(out_ty.ok)),
                    let present(target) = cap_target,
                    let present(callee) = lookup_function(program, target), let present(err_ty) = callee.error,
                    is_llvm_fat_ptr_type(program, callee.result) {
                    let src = value_at(program, block, block_id, base, operand)
                    append_format(mut out, f"  %init.tag.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 0\n  %init.ok.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 1\n  %init.err.{index} = extractvalue ")
                    append_result_type(mut out, program, callee.result, present(err_ty))
                    out.push_str(" ")
                    append_value(mut out, src)
                    append_format(mut out, f", 2\n")
                    append_format(mut allocas, f"  %init.box.{index} = alloca ")
                    append_data_type(mut allocas, program, callee.result)
                    allocas.push_str("\n")
                    out.push_str("  store ")
                    append_data_type(mut out, program, callee.result)
                    append_format(mut out, f" %init.ok.{index}, ptr %init.box.{index}\n  %init.o0.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" zeroinitializer, i1 %init.tag.{index}, 0\n  %init.o1.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o0.{index}, ptr %init.box.{index}, 1\n  %init.o2.{index} = insertvalue ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o1.{index}, ")
                    append_data_type(mut out, program, program.types.effect_value_type(out_ty.err))
                    append_format(mut out, f" %init.err.{index}, 2\n  store ")
                    append_data_type(mut out, program, root_ty)
                    append_format(mut out, f" %init.o2.{index}, ptr %root{root}\n  store i1 true, ptr %live{root}\n")
                    continue
                }
                if deref {
                    append_format(mut out, f"  %init.deref.{index} = load ")
                    append_data_type(mut out, program, root_ty)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push('\n')
                }
                out.push_str("  store ")
                append_data_type(mut out, program, root_ty)
                out.push_str(" ")
                if deref { append_format(mut out, f"%init.deref.{index}") }
                else { append_value(mut out, value_at(program, block, block_id, base, operand)) }
                append_format(mut out, f", ptr %root{root}\n  store i1 true, ptr %live{root}\n")
            },
            Operation.MoveOwned(root) => {
                if root >= signature.owned.len() { throw EmitError.InvalidIr(instruction.span) }
                append_format(mut out, f"  %v{index} = load ")
                append_data_type(mut out, program, signature.owned[root].value_type)
                append_format(mut out, f", ptr %root{root}\n  store i1 false, ptr %live{root}\n")
            },
            Operation.BorrowOwned(_, _) => {},
            Operation.DropOwned(root) => {
                if root >= signature.owned.len() { throw EmitError.InvalidIr(instruction.span) }
                append_root_drop(mut out, program, function, signature.owned[root].value_type, root, false)
            },
            Operation.StoreOptionalField(id, member, place, operand) => {
                let ty = try require_product_field_type(program, id, member, instruction.span)
                let present(payload) = program.types.optional_payload_of(ty) else { throw EmitError.InvalidIr(instruction.span) }
                append_format(mut out, f"  %opt.dst.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n")
                if let present(value) = operand {
                    let inner = program.types.copy_value_type(payload)
                    if !is_unit_type(inner) {
                        let deref = needs_place_deref(program, signature, block, inner, value)
                        if deref {
                            append_format(mut out, f"  %opt.val.{index} = load ")
                            append_data_type(mut out, program, inner)
                            out.push_str(", ptr ")
                            append_value(mut out, value_at(program, block, block_id, base, value))
                            out.push('\n')
                        }
                        append_format(mut out, f"  %opt.pay.{index} = getelementptr ")
                        append_data_type(mut out, program, ty)
                        append_format(mut out, f", ptr %opt.dst.{index}, i32 0, i32 1\n  store ")
                        append_data_type(mut out, program, inner)
                        out.push_str(" ")
                        if deref { append_format(mut out, f"%opt.val.{index}") }
                        else { append_value(mut out, value_at(program, block, block_id, base, value)) }
                        append_format(mut out, f", ptr %opt.pay.{index}\n")
                    }
                    append_format(mut out, f"  store i32 1, ptr %opt.dst.{index}\n")
                } else {
                    append_format(mut out, f"  store i32 0, ptr %opt.dst.{index}\n")
                }
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let ty = try require_product_field_type(program, id, member, instruction.span)
                append_format(mut out, f"  %opt.ref.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = getelementptr ")
                append_data_type(mut out, program, ty)
                append_format(mut out, f", ptr %opt.ref.{index}, i32 0, i32 1\n")
            },
            Operation.DropOptionalField(id, member, place) => {
                let owner = id.module_index
                let p_index = id.index
                let ty = try require_product_field_type(program, id, member, instruction.span)
                append_format(mut out, f"  %opt.drop.{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, place))
                append_format(mut out, f", i32 0, i32 {member}\n")
                if nylon_ir.is_owned(program, ty) {
                    append_format(mut out, f"  call void @nylon.drop.product.field.{owner}.{p_index}.{member}(ptr %opt.drop.{index}, i32 0)\n")
                }
                append_format(mut out, f"  store i32 0, ptr %opt.drop.{index}\n")
            },
            Operation.OwnedOptionalPresent(root) => {
                append_format(mut out, f"  %owned.tag.{index} = load i32, ptr %root{root}\n  %v{index} = icmp eq i32 %owned.tag.{index}, 1\n")
            },
            Operation.SplitOwned(id, source, fields) => {
                let present(item) = nylon_ir.nominal_product(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                append_format(mut out, f"  store i1 false, ptr %live{source}\n")
                let limit = if fields.len() < item.fields.len() { fields.len() } else { item.fields.len() }
                for member in 0usize..limit {
                    let present(destination) = fields[member] else { continue }
                    append_format(mut out, f"  %split.{index}.{member}.src = getelementptr ")
                    append_product_type(mut out, id)
                    append_format(mut out, f", ptr %root{source}, i32 0, i32 {member}\n  %split.{index}.{member}.val = load ")
                    append_data_type(mut out, program, item.fields[member])
                    append_format(mut out, f", ptr %split.{index}.{member}.src\n  store ")
                    append_data_type(mut out, program, item.fields[member])
                    append_format(mut out, f" %split.{index}.{member}.val, ptr %root{destination}\n  store i1 true, ptr %live{destination}\n")
                }
            },
            Operation.ProjectStorage(id, member, operand) => {
                append_format(mut out, f"  %v{index} = getelementptr ")
                append_product_type(mut out, id)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, operand))
                append_format(mut out, f", i32 0, i32 {member}\n")
            },
            Operation.ProjectOptionalField(_, owner_prod, member, base_slot) => {
                let present(owner_item) = nylon_ir.nominal_product(program, owner_prod) else {
                    throw EmitError.InvalidIr(instruction.span)
                }
                if member >= owner_item.fields.len() { throw EmitError.InvalidIr(instruction.span) }
                append_format(mut out, f"  %v{index} = getelementptr ")
                append_product_type(mut out, owner_prod)
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, base_slot))
                append_format(mut out, f", i32 0, i32 {member}\n")
            },
            Operation.LoadField(id, member, operand) => {
                let field_ty = try require_product_field_type(program, id, member, instruction.span)
                if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                } else if nylon_ir.is_owned(program, field_ty) {
                    append_format(mut out, f"  %v{index} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n")
                } else {
                    append_format(mut out, f"  %field{index}.{member} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n")
                    if let present(array) = program.types.array_of(field_ty) {
                        append_array_copy(mut out, Value.Register(index), Value.FieldAddress(index, member), try array_byte_size(array, instruction.span))
                    } else {
                        append_format(mut out, f"  %v{index} = load ")
                        append_data_type(mut out, program, field_ty)
                        append_format(mut out, f", ptr %field{index}.{member}\n")
                    }
                }
            },
            Operation.BlackBox(ty, operand) => {
                let value = value_at(program, block, block_id, base, operand)
                let unit = is_unit_type(ty)
                if let present(array) = program.types.array_of(ty) {
                    append_array_copy(mut out, Value.Register(index), value, try array_byte_size(array, instruction.span))
                } else if !unit {
                    let deref = needs_place_deref(program, signature, block, ty, operand)
                    if deref {
                        append_format(mut out, f"  %bb.deref.{index} = load ")
                        append_data_type(mut out, program, ty)
                        out.push_str(", ptr ")
                        append_value(mut out, value)
                        out.push('\n')
                    }
                    out.push_str("  store ")
                    append_data_type(mut out, program, ty)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%bb.deref.{index}") }
                    else { append_value(mut out, value) }
                    append_format(mut out, f", ptr %v{index}\n")
                }
                append_format(mut out, f"  call void asm sideeffect \"\", \"r,~{{memory}}\"(ptr %v{index}) nounwind\n")
                if program.types.array_of(ty).is_present() {} else if !unit {
                    append_format(mut out, f"  %boxed{index} = load ")
                    append_data_type(mut out, program, ty)
                    append_format(mut out, f", ptr %v{index}\n")
                }
            },
            Operation.InlineAssembly(assembly) => append_assembly(mut out, program, block, block_id, base, index, assembly),
            Operation.AssemblyOutput(source, output) => {
                if source < block.parameters.len() || source - block.parameters.len() >= block.instructions.len() {
                    throw EmitError.InvalidIr(instruction.span)
                }
                let assembly = source - block.parameters.len()
                match read block.instructions[assembly].operation {
                    Operation.InlineAssembly(operation) => {
                        if operation.outputs.len() != 1usize {
                            let aggregate = base + assembly
                            append_format(mut out, f"  %v{index} = extractvalue ")
                            append_assembly_type(mut out, operation)
                            append_format(mut out, f" %v{aggregate}, {output}\n")
                        }
                    },
                    _ => { throw EmitError.InvalidIr(instruction.span) }
                }
            },
            Operation.StaticView(bytes, _) => {
                let module_index = function.module_index
                let function_index = function.index
                let length = bytes.len()
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} {{ ptr @nylon.bytes.{module_index}.{function_index}.{index}, i64 0 }}, i64 {length}, 1\n")
            },
            Operation.StaticArrayIndex(array, subscript, scalar) => {
                if array >= program.static_arrays.len() { throw EmitError.InvalidIr(instruction.span) }
                let operand = value_at(program, block, block_id, base, subscript)
                let offset = if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %subscript{index} = sext i32 ")
                    append_value(mut out, operand)
                    out.push_str(" to i64\n")
                    Value.Subscript(index)
                } else { operand }
                let data = read program.static_arrays[array]
                let length = data.values.len()
                append_format(mut out, f"  %bad{index} = icmp uge i64 ")
                append_value(mut out, offset)
                append_format(mut out, f", {length}\n")
                append_guard(mut out, index, "bounds")
                let ty = llvm_type(data.element)
                append_format(mut out, f"  %element{index} = getelementptr inbounds [{length} x {ty}], ptr @nylon.array.{array}, i64 0, i64 ")
                append_value(mut out, offset)
                append_format(mut out, f"\n  %v{index} = load {ty}, ptr %element{index}\n")
            },
            Operation.StaticArrayView(array) => {
                if array >= program.static_arrays.len() { throw EmitError.InvalidIr(instruction.span) }
                let length = program.static_arrays[array].values.len()
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} {{ ptr @nylon.array.{array}, i64 0 }}, i64 {length}, 1\n")
            },
            Operation.ConstructArray(array, operands) => {
                let ty = llvm_type(array.element)
                for position in 0usize..operands.len() {
                    append_format(mut out, f"  %array{index}.{position} = getelementptr inbounds {ty}, ptr %v{index}, i64 {position}\n  store {ty} ")
                    append_value(mut out, value_at(program, block, block_id, base, operands[position]))
                    append_format(mut out, f", ptr %array{index}.{position}\n")
                }
            },
            Operation.IntegerBigEndianBytes(scalar, operand) => {
                let value = value_at(program, block, block_id, base, operand)
                let count = (scalar.integer_width() / 8u32) as usize
                if count == 1usize {
                    out.push_str("  store i8 ")
                    append_value(mut out, value)
                    append_format(mut out, f", ptr %v{index}, align 1\n")
                } else {
                    let ty = llvm_type(scalar)
                    append_format(mut out, f"  %endian{index} = bitcast {ty} ")
                    append_value(mut out, value)
                    append_format(mut out, f" to <{count} x i8>\n  %bytes{index} = shufflevector <{count} x i8> %endian{index}, <{count} x i8> poison, <{count} x i32> <")
                    for position in 0usize..count {
                        if position != 0usize { out.push_str(", ") }
                        let lane = count - 1usize - position
                        append_format(mut out, f"i32 {lane}")
                    }
                    append_format(mut out, f">\n  store <{count} x i8> %bytes{index}, ptr %v{index}, align 1\n")
                }
            },
            Operation.RepeatArray(array, operand) => {
                if array.count != 0usize {
                    let count = array.count
                    let id = array.element as u32
                    let ty = llvm_type(array.element)
                    append_format(mut out, f"  call void @nylon.array.fill.{id}(ptr %v{index}, i64 {count}, {ty} ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push_str(")\n")
                }
            },
            Operation.IndexArray(array, operand, subscript, scalar) => {
                let subscript = value_at(program, block, block_id, base, subscript)
                let offset = if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %subscript{index} = sext i32 ")
                    append_value(mut out, subscript)
                    out.push_str(" to i64\n")
                    Value.Subscript(index)
                } else { subscript }
                let count = array.count
                append_format(mut out, f"  %bad{index} = icmp uge i64 ")
                append_value(mut out, offset)
                append_format(mut out, f", {count}\n")
                append_guard(mut out, index, "bounds")
                append_format(mut out, f"  %v{index} = getelementptr inbounds ")
                append_data_type(mut out, program, program.types.find_array_data(array).or_panic())
                out.push_str(", ptr ")
                append_value(mut out, value_at(program, block, block_id, base, operand))
                out.push_str(", i64 0, i64 ")
                append_value(mut out, offset)
                out.push_str("\n")
            },
            Operation.SliceLength(operand) => {
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_count: usize? = if let present((arr, _)) = program.types.array_place(op_ty) { present(arr.count) }
                    else if let present(arr) = program.types.array_of(op_ty) { present(arr.count) }
                    else { store_array_count(program, op_ty) }
                if let present(count) = arr_count {
                    append_format(mut out, f"  %v{index} = add i64 0, {count}\n")
                } else if is_llvm_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %slen.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f"\n  %v{index} = extractvalue {{ ptr, i64 }} %slen.deref.{index}, 1\n")
                } else {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push_str(", 1\n")
                }
            },
            Operation.TextBytes(_) | Operation.ByteSliceReborrow(_, _, _, _) | Operation.ByteSliceToRaw(_, _) | Operation.RawToByteSlice(_) => {},
            Operation.ByteArrayView(_, count, operand, _, _) => {
                append_format(mut out, f"  %array.bytes{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr ")
                append_value(mut out, value_at(program, block, block_id, base, operand))
                append_format(mut out, f", 0\n  %v{index} = insertvalue {{ ptr, i64 }} %array.bytes{index}, i64 {count}, 1\n")
            },
            Operation.ByteParts(product, operand) => {
                let raw_desc = value_at(program, block, block_id, base, operand)
                let deref = is_llvm_ptr_slot(program, signature, block, operand)
                if deref {
                    append_format(mut out, f"  %bparts.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, raw_desc)
                    out.push('\n')
                }
                append_format(mut out, f"  %byte.data{index} = extractvalue {{ ptr, i64 }} ")
                if deref { append_format(mut out, f"%bparts.deref.{index}") } else { append_value(mut out, raw_desc) }
                append_format(mut out, f", 0\n  %byte.len{index} = extractvalue {{ ptr, i64 }} ")
                if deref { append_format(mut out, f"%bparts.deref.{index}") } else { append_value(mut out, raw_desc) }
                append_format(mut out, f", 1\n  %byte.parts{index} = insertvalue ")
                append_product_type(mut out, product)
                append_format(mut out, f" zeroinitializer, ptr %byte.data{index}, 0\n  %v{index} = insertvalue ")
                append_product_type(mut out, product)
                append_format(mut out, f" %byte.parts{index}, i64 %byte.len{index}, 1\n")
            },
            Operation.SliceIndex(operand, subscript, scalar, element, writable) => {
                let by_address = writable || program.types.is_read_place(element) ||
                    (if let present((_, PointerAccess.Mut)) = program.types.optional_cell_of(element) { true } else { false })
                let stored = if let present((product, PointerAccess.Mut)) = program.types.optional_cell_of(element) {
                    program.types.find_optional_data(nylon_types.CopyPayload.Product(product)).or_panic()
                } else { program.types.stored_type(element).or(element) }
                let raw_bytes = value_at(program, block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_info: (DataType, usize, bool)? = if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Mut = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Read = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present(arr) = program.types.array_of(op_ty) {
                    present((op_ty, arr.count, is_llvm_ptr_slot(program, signature, block, operand)))
                } else if let present(count) = store_array_count(program, op_ty) {
                    present((op_ty, count, is_llvm_ptr_slot(program, signature, block, operand)))
                } else { none }
                let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
                if let present((arr_ty, _, is_place)) = arr_info {
                    if !is_place {
                        append_format(mut allocas, f"  %sidx.arr.{index} = alloca ")
                        append_data_type(mut allocas, program, arr_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, arr_ty)
                        out.push_str(" ")
                        append_value(mut out, raw_bytes)
                        append_format(mut out, f", ptr %sidx.arr.{index}\n")
                    }
                } else if deref {
                    append_format(mut out, f"  %sidx.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, raw_bytes)
                    out.push('\n')
                }
                let subscript = value_at(program, block, block_id, base, subscript)
                let offset = if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %subscript{index} = sext i32 ")
                    append_value(mut out, subscript)
                    out.push_str(" to i64\n")
                    Value.Subscript(index)
                } else { subscript }
                if let present((_, count, _)) = arr_info {
                    append_format(mut out, f"  %length{index} = add i64 0, {count}")
                } else {
                    append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
                    if deref { append_format(mut out, f"%sidx.deref.{index}") } else { append_value(mut out, raw_bytes) }
                    out.push_str(", 1")
                }
                if scalar.is(Scalar.I32) { append_format(mut out, f"\n  %outside{index} = icmp uge i64 ") }
                else { append_format(mut out, f"\n  %bad{index} = icmp uge i64 ") }
                append_value(mut out, offset)
                append_format(mut out, f", %length{index}\n")
                if scalar.is(Scalar.I32) {
                    append_format(mut out, f"  %negative{index} = icmp slt i64 %subscript{index}, 0\n")
                    append_format(mut out, f"  %bad{index} = or i1 %negative{index}, %outside{index}\n")
                }
                append_guard(mut out, index, "bounds")
                if let present((_, _, is_place)) = arr_info {
                    if by_address { append_format(mut out, f"  %v{index} = getelementptr inbounds ") }
                    else { append_format(mut out, f"  %element{index} = getelementptr inbounds ") }
                    append_data_type(mut out, program, stored)
                    out.push_str(", ptr ")
                    if is_place { append_value(mut out, raw_bytes) } else { append_format(mut out, f"%sidx.arr.{index}") }
                    out.push_str(", i64 ")
                    append_value(mut out, offset)
                    out.push_str("\n")
                } else {
                    append_format(mut out, f"  %bytes{index} = extractvalue {{ ptr, i64 }} ")
                    if deref { append_format(mut out, f"%sidx.deref.{index}") } else { append_value(mut out, raw_bytes) }
                    if by_address { append_format(mut out, f", 0\n  %v{index} = getelementptr inbounds ") }
                    else { append_format(mut out, f", 0\n  %element{index} = getelementptr inbounds ") }
                    append_data_type(mut out, program, stored)
                    append_format(mut out, f", ptr %bytes{index}, i64 ")
                    append_value(mut out, offset)
                    out.push_str("\n")
                }
                if !by_address {
                    append_format(mut out, f"  %v{index} = load ")
                    append_data_type(mut out, program, stored)
                    append_format(mut out, f", ptr %element{index}\n")
                }
            },
            Operation.SliceRange(operand, lower, upper, inclusive, element) => {
                let raw_bytes = value_at(program, block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let arr_info: (DataType, usize, bool)? = if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Mut = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present((arr, place_access)) = program.types.array_place(op_ty), let PointerAccess.Read = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count, true)) } else if let present(arr) = program.types.array_of(op_ty) {
                    present((op_ty, arr.count, is_llvm_ptr_slot(program, signature, block, operand)))
                } else if let present(count) = store_array_count(program, op_ty) {
                    present((op_ty, count, is_llvm_ptr_slot(program, signature, block, operand)))
                } else { none }
                let deref = arr_info.is_none() && is_llvm_ptr_slot(program, signature, block, operand)
                if let present((arr_ty, _, is_place)) = arr_info {
                    if !is_place {
                        append_format(mut allocas, f"  %srng.arr.{index} = alloca ")
                        append_data_type(mut allocas, program, arr_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, arr_ty)
                        out.push_str(" ")
                        append_value(mut out, raw_bytes)
                        append_format(mut out, f", ptr %srng.arr.{index}\n")
                    }
                } else if deref {
                    append_format(mut out, f"  %srng.deref.{index} = load {{ ptr, i64 }}, ptr ")
                    append_value(mut out, raw_bytes)
                    out.push('\n')
                }
                let start = value_at(program, block, block_id, base, lower)
                let end = if let present(bound) = upper {
                    let limit = value_at(program, block, block_id, base, bound)
                    if let present((_, count, _)) = arr_info {
                        append_format(mut out, f"  %length{index} = add i64 0, {count}\n  %outside{index} = icmp ")
                    } else {
                        append_format(mut out, f"  %length{index} = extractvalue {{ ptr, i64 }} ")
                        if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
                        append_format(mut out, f", 1\n  %outside{index} = icmp ")
                    }
                    if inclusive { out.push_str("uge i64 ") }
                    else { out.push_str("ugt i64 ") }
                    append_value(mut out, limit)
                    append_format(mut out, f", %length{index}\n")
                    if inclusive {
                        append_format(mut out, f"  %end{index} = add i64 ")
                        append_value(mut out, limit)
                        out.push_str(", 1\n")
                        Value.SliceEnd(index)
                    } else { limit }
                } else {
                    if let present((_, count, _)) = arr_info {
                        append_format(mut out, f"  %end{index} = add i64 0, {count}\n")
                    } else {
                        append_format(mut out, f"  %end{index} = extractvalue {{ ptr, i64 }} ")
                        if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
                        out.push_str(", 1\n")
                    }
                    Value.SliceEnd(index)
                }
                if upper.is_present() { append_format(mut out, f"  %reversed{index} = icmp ugt i64 ") }
                else { append_format(mut out, f"  %bad{index} = icmp ugt i64 ") }
                append_operands(mut out, start, end)
                out.push_str("\n")
                if upper.is_present() {
                    append_format(mut out, f"  %bad{index} = or i1 %outside{index}, %reversed{index}\n")
                }
                append_guard(mut out, index, "bounds")
                append_format(mut out, f"  %size{index} = sub i64 ")
                append_operands(mut out, end, start)
                if let present((_, _, is_place)) = arr_info {
                    append_format(mut out, f"\n  %slice{index} = getelementptr ")
                    append_data_type(mut out, program, element)
                    out.push_str(", ptr ")
                    if is_place { append_value(mut out, raw_bytes) } else { append_format(mut out, f"%srng.arr.{index}") }
                    out.push_str(", i64 ")
                    append_value(mut out, start)
                } else {
                    append_format(mut out, f"\n  %bytes{index} = extractvalue {{ ptr, i64 }} ")
                    if deref { append_format(mut out, f"%srng.deref.{index}") } else { append_value(mut out, raw_bytes) }
                    append_format(mut out, f", 0\n  %slice{index} = getelementptr ")
                    append_data_type(mut out, program, element)
                    append_format(mut out, f", ptr %bytes{index}, i64 ")
                    append_value(mut out, start)
                }
                append_format(mut out, f"\n  %view{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %slice{index}, 0\n")
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %view{index}, i64 %size{index}, 1\n")
            },
            Operation.Arithmetic(operation, scalar, left, right) => {
                append_arithmetic(mut out, index, operation, scalar,
                    value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right), checks)
            },
            Operation.WrappingSub(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Subtract, scalar,
                    value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.WrappingAdd(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Add, scalar,
                    value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.WrappingMul(scalar, left, right) => {
                append_arithmetic(mut out, index, Arithmetic.Multiply, scalar,
                    value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right), OverflowChecks.Off)
            },
            Operation.RotateRight(scalar, operand, count) => {
                let width = scalar.integer_width()
                let ty = llvm_type(scalar)
                let value = value_at(program, block, block_id, base, operand)
                let amount = value_at(program, block, block_id, base, count)
                if width != 32u32 {
                    let opcode = if width < 32u32 { "trunc" } else { "zext" }
                    append_format(mut out, f"  %rotate{index} = {opcode} i32 ")
                    append_value(mut out, amount)
                    append_format(mut out, f" to {ty}\n")
                }
                append_format(mut out, f"  %v{index} = call {ty} @llvm.fshr.{ty}({ty} ")
                append_value(mut out, value)
                append_format(mut out, f", {ty} ")
                append_value(mut out, value)
                append_format(mut out, f", {ty} ")
                if width == 32u32 { append_value(mut out, amount) }
                else { append_format(mut out, f"%rotate{index}") }
                out.push_str(")\n")
            },
            Operation.TrailingZeros(scalar, operand) => {
                let width = scalar.integer_width()
                let ty = llvm_type(scalar)
                if width == 32u32 { append_format(mut out, f"  %v{index}") }
                else { append_format(mut out, f"  %cttz{index}") }
                append_format(mut out, f" = call {ty} @llvm.cttz.{ty}({ty} ")
                append_value(mut out, value_at(program, block, block_id, base, operand))
                out.push_str(", i1 false)\n")
                if width != 32u32 {
                    let opcode = if width < 32u32 { "zext" } else { "trunc" }
                    append_format(mut out, f"  %v{index} = {opcode} {ty} %cttz{index} to i32\n")
                }
            },
            Operation.Bitwise(operation, scalar, left, right) => {
                let opcode = match operation {
                    Bitwise.And => "and", Bitwise.Or => "or", Bitwise.Xor => "xor"
                }
                let ty = llvm_type(scalar)
                append_format(mut out, f"  %v{index} = {opcode} {ty} ")
                append_operands(mut out, value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right))
                out.push_str("\n")
            },
            Operation.Shift(shift, scalar, count, left, right) => {
                append_shift(mut out, index, shift, scalar, count,
                    value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right), checks)
            },
            Operation.Float(scalar, bits) => {
                if scalar.is(Scalar.F32) {
                    append_format(mut out, f"  %v{index} = bitcast i32 {bits} to float\n")
                } else {
                    append_format(mut out, f"  %v{index} = bitcast i64 {bits} to double\n")
                }
            },
            Operation.Negate(scalar, operand) => {
                let ty = llvm_type(scalar)
                append_format(mut out, f"  %v{index} = fneg {ty} ")
                append_value(mut out, value_at(program, block, block_id, base, operand))
                out.push('\n')
            },
            Operation.Cast(source, target, operand) => {
                var effective_source = source
                var cast_value = value_at(program, block, block_id, base, operand)
                let op_ty = slot_data_type(program, signature, block, operand)
                let enum_id: EnumId? = if let present((eid, place_access)) = program.types.enumeration_place(op_ty), let PointerAccess.Read = place_access { present(eid) } else { program.types.enumeration_of(op_ty) }
                if let present(eid) = enum_id, let present(item) = enumeration(program, eid), !item.variants.is_empty() {
                    if is_llvm_ptr_slot(program, signature, block, operand) {
                        append_format(mut out, f"  %coerce.{index}.0 = load i32, ptr ")
                        append_value(mut out, cast_value)
                        out.push('\n')
                    } else {
                        append_format(mut out, f"  %coerce.{index}.0 = extractvalue ")
                        append_enum_type(mut out, eid)
                        out.push_str(" ")
                        append_value(mut out, cast_value)
                        out.push_str(", 0\n")
                    }
                    effective_source = Scalar.I32
                    cast_value = Value.Coerced(index, 0u8)
                } else if is_llvm_ptr_slot(program, signature, block, operand) {
                    let from_ty = llvm_type(source)
                    append_format(mut out, f"  %coerce.{index}.0 = load {from_ty}, ptr ")
                    append_value(mut out, cast_value)
                    out.push('\n')
                    cast_value = Value.Coerced(index, 0u8)
                }
                let from = llvm_type(effective_source)
                let to = llvm_type(target)
                if effective_source.is_float() && !target.is_float() {
                    let kind = if target.is_signed() { "si" } else { "ui" }
                    let src = llvm_float_name(effective_source)
                    append_format(mut out, f"  %v{index} = call {to} @llvm.fpto{kind}.sat.{to}.{src}({from} ")
                    append_value(mut out, cast_value)
                    out.push_str(")\n")
                } else {
                    let opcode = if effective_source.is_float() && target.is_float() {
                        if effective_source.float_width() < target.float_width() { "fpext" }
                        else if effective_source.float_width() > target.float_width() { "fptrunc" }
                        else { "bitcast" }
                    } else if target.is_float() {
                        if effective_source.is_signed() { "sitofp" } else { "uitofp" }
                    } else if effective_source.numeric_storage_width() > target.numeric_storage_width() { "trunc" }
                        else if effective_source.numeric_storage_width() == target.numeric_storage_width() { "bitcast" }
                        else if effective_source.is_signed() { "sext" } else { "zext" }
                    append_format(mut out, f"  %v{index} = {opcode} {from} ")
                    append_value(mut out, cast_value)
                    append_format(mut out, f" to {to}\n")
                }
            },
            Operation.PointerAdd(scalar, pointer, offset) => {
                let ty = if scalar.is(Scalar.Bool) { "i8" } else { llvm_type(scalar) }
                append_format(mut out, f"  %v{index} = getelementptr inbounds {ty}, ptr ")
                append_value(mut out, value_at(program, block, block_id, base, pointer))
                out.push_str(", i64 ")
                append_value(mut out, value_at(program, block, block_id, base, offset))
                out.push('\n')
            },
            Operation.PointerCast(_, operand) => {
                if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push_str(", 0\n")
                } else {
                    append_format(mut out, f"  %v{index} = bitcast ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push_str(" to ptr\n")
                }
            },
            Operation.NullPointer(_) => {},
            Operation.PointerEqual(equal, left, right) => {
                let predicate = if equal { "eq" } else { "ne" }
                append_format(mut out, f"  %v{index} = icmp {predicate} ptr ")
                append_operands(mut out, value_at(program, block, block_id, base, left), value_at(program, block, block_id, base, right))
                out.push_str("\n")
            },
            Operation.PointerReadUnaligned(scalar, operand) => {
                if scalar.is(Scalar.Bool) {
                    append_format(mut out, f"  %loaded{index} = load i8, ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", align 1\n  %v{index} = trunc i8 %loaded{index} to i1\n")
                } else {
                    let ty = llvm_type(scalar)
                    append_format(mut out, f"  %v{index} = load {ty}, ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    out.push_str(", align 1\n")
                }
            },
            Operation.Compare(comparison, scalar, left, right) => {
                if !scalar.is(Scalar.Unit) {
                    let ty = llvm_type(scalar)
                    var left_val = value_at(program, block, block_id, base, left)
                    if is_llvm_fat_ptr_slot(program, signature, block, left) {
                        append_format(mut out, f"  %cmp.p.{index}.0 = extractvalue {{ ptr, i64 }} ")
                        append_value(mut out, left_val)
                        append_format(mut out, f", 0\n  %coerce.{index}.0 = load {ty}, ptr %cmp.p.{index}.0\n")
                        left_val = Value.Coerced(index, 0u8)
                    } else if is_llvm_ptr_slot(program, signature, block, left) {
                        append_format(mut out, f"  %coerce.{index}.0 = load {ty}, ptr ")
                        append_value(mut out, left_val)
                        out.push('\n')
                        left_val = Value.Coerced(index, 0u8)
                    }
                    var right_val = value_at(program, block, block_id, base, right)
                    if is_llvm_fat_ptr_slot(program, signature, block, right) {
                        append_format(mut out, f"  %cmp.p.{index}.1 = extractvalue {{ ptr, i64 }} ")
                        append_value(mut out, right_val)
                        append_format(mut out, f", 0\n  %coerce.{index}.1 = load {ty}, ptr %cmp.p.{index}.1\n")
                        right_val = Value.Coerced(index, 1u8)
                    } else if is_llvm_ptr_slot(program, signature, block, right) {
                        append_format(mut out, f"  %coerce.{index}.1 = load {ty}, ptr ")
                        append_value(mut out, right_val)
                        out.push('\n')
                        right_val = Value.Coerced(index, 1u8)
                    }
                    append_compare(mut out, index, comparison, scalar, left_val, right_val)
                }
            },
            Operation.EnumTest(id, bits, operand) => {
                let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                let value = value_at(program, block, block_id, base, operand)
                let deref = is_llvm_ptr_slot(program, signature, block, operand)
                if item.variants.is_empty() {
                    let present(tag_sc) = item.representation.tag() else { throw EmitError.InvalidIr(instruction.span) }
                    if deref {
                        let tag_ty = llvm_type(tag_sc)
                        append_format(mut out, f"  %enum.tag.{index} = load {tag_ty}, ptr ")
                        append_value(mut out, value)
                        append_format(mut out, f"\n  %v{index} = icmp eq {tag_ty} %enum.tag.{index}, {bits}\n")
                    } else {
                        append_compare(mut out, index, Comparison.Equal, tag_sc, value, Value.Integer(bits))
                    }
                } else {
                    if deref {
                        append_format(mut out, f"  %enum.tag.{index} = load i32, ptr ")
                        append_value(mut out, value)
                        out.push('\n')
                    } else {
                        append_format(mut out, f"  %enum.tag.{index} = extractvalue ")
                        append_enum_type(mut out, id)
                        out.push_str(" ")
                        append_value(mut out, value)
                        out.push_str(", 0\n")
                    }
                    append_format(mut out, f"  %v{index} = icmp eq i32 %enum.tag.{index}, {bits}\n")
                }
            },
            Operation.ConstructVariant(id, ordinal, arguments) => {
                let present(item) = enumeration(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                if ordinal >= item.variants.len() { throw EmitError.InvalidIr(instruction.span) }
                let variant = read item.variants[ordinal]
                let limit = if arguments.len() < variant.types.len() { arguments.len() } else { variant.types.len() }
                if limit == 0usize {
                    append_format(mut out, f"  %v{index} = insertvalue ")
                    append_enum_type(mut out, id)
                    append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                } else {
                append_format(mut out, f"  %variant.init.{index}.0 = insertvalue ")
                append_variant_type(mut out, id, ordinal)
                append_format(mut out, f" zeroinitializer, i32 {ordinal}, 0\n")
                for member in 0usize..limit {
                    let ty = variant.types[member]
                    let arg_slot = arguments[member]
                    let deref = needs_place_deref(program, signature, block, ty, arg_slot)
                    let spill = !deref && needs_place_spill(program, signature, block, ty, arg_slot)
                    let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, ty, arg_slot, instruction.span) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %v.deref.{index}.{member} = load ")
                        append_data_type(mut out, program, ty)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, arg_slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, arg_slot)
                        append_format(mut allocas, f"  %v.spill.{index}.{member} = alloca ")
                        append_data_type(mut allocas, program, actual_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(program, block, block_id, base, arg_slot))
                        append_format(mut out, f", ptr %v.spill.{index}.{member}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"v.fat.{index}.{member}")
                        append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, arg_slot), tag.as_text())
                    }
                    let next = member + 1usize
                    let position = member + 2usize
                    append_format(mut out, f"  %variant.init.{index}.{next} = insertvalue ")
                    append_variant_type(mut out, id, ordinal)
                    append_format(mut out, f" %variant.init.{index}.{member}, ")
                    append_data_type(mut out, program, ty)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%v.deref.{index}.{member}") }
                    else if let present(pv) = place_val { append_value(mut out, pv) }
                    else if spill { append_format(mut out, f"%v.spill.{index}.{member}") }
                    else if fat.is_present() { append_format(mut out, f"%v.fat.{index}.{member}") }
                    else {
                        let value = if is_unit_type(ty) { Value.ZeroInitializer }
                            else { value_at(program, block, block_id, base, arg_slot) }
                        append_value(mut out, value)
                    }
                    append_format(mut out, f", {position}\n")
                }
                // Write the variant over a zeroed enum in the function's scratch slot, read the enum back.
                let owner = id.module_index
                let item_index = id.index
                out.push_str("  store ")
                append_enum_type(mut out, id)
                append_format(mut out, f" zeroinitializer, ptr %enum.tmp.{owner}.{item_index}\n  store ")
                append_variant_type(mut out, id, ordinal)
                append_format(mut out, f" %variant.init.{index}.{limit}, ptr %enum.tmp.{owner}.{item_index}\n  %v{index} = load ")
                append_enum_type(mut out, id)
                append_format(mut out, f", ptr %enum.tmp.{owner}.{item_index}\n")
                }
            },
            Operation.IndirectCall(target, id, arguments, _) => {
                if id >= program.callables.len() { throw EmitError.InvalidIr(instruction.span) }
                try append_indirect_call(mut out, mut allocas, program, signature, block, block_id, base, target, id, arguments, present(index), instruction.span)
            },
            Operation.FunctionAddress(_, _) => {},
            Operation.EraseView(_, place) => {
                let module_index = function.module_index
                let function_index = function.index
                let data = value_at(program, block, block_id, base, place)
                if is_llvm_fat_ptr_type(program, slot_data_type(program, signature, block, place)) {
                    out.push_str("  %erase.data.")
                    append_format(mut out, f"{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, data)
                    append_format(mut out, f", 0\n  %erase.half.{index} = insertvalue {{ ptr, ptr }} undef, ptr %erase.data.{index}, 0\n")
                } else {
                    append_format(mut out, f"  %erase.half.{index} = insertvalue {{ ptr, ptr }} undef, ptr ")
                    append_value(mut out, data)
                    out.push_str(", 0\n")
                }
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, ptr }} %erase.half.{index}, ptr @nylon.erased.{module_index}.{function_index}.{index}, 1\n")
            },
            Operation.ErasedData(subject, _) => {
                append_format(mut out, f"  %v{index} = extractvalue {{ ptr, ptr }} ")
                append_value(mut out, value_at(program, block, block_id, base, subject))
                out.push_str(", 0\n")
            },
            Operation.ErasedSize(subject) | Operation.ErasedAlign(subject) | Operation.ErasedDrop(subject) => {
                let present(shape) = program.types.erased_of(slot_data_type(program, signature, block, subject)) else { throw EmitError.InvalidIr(instruction.span) }
                let offset = match read instruction.operation {
                    Operation.ErasedSize(_) => 1usize,
                    Operation.ErasedAlign(_) => 2usize,
                    _ => 0usize
                }
                let slot = program.erased[shape].methods.len() + program.erased[shape].parents.len() + offset
                append_format(mut out, f"  %meta.table.{index} = extractvalue {{ ptr, ptr }} ")
                append_value(mut out, value_at(program, block, block_id, base, subject))
                append_format(mut out, f", 1\n  %meta.slot.{index} = getelementptr ptr, ptr %meta.table.{index}, i64 {slot}\n")
                if offset == 0usize {
                    append_format(mut out, f"  %meta.drop.{index} = load ptr, ptr %meta.slot.{index}\n  %meta.data.{index} = extractvalue {{ ptr, ptr }} ")
                    append_value(mut out, value_at(program, block, block_id, base, subject))
                    append_format(mut out, f", 0\n  call void %meta.drop.{index}(ptr %meta.data.{index}, i32 0)\n")
                } else {
                    append_format(mut out, f"  %v{index} = load i64, ptr %meta.slot.{index}\n")
                }
            },
            Operation.ErasedCall(subject, method, arguments) => {
                let present(shape) = program.types.erased_of(slot_data_type(program, signature, block, subject)) else { throw EmitError.InvalidIr(instruction.span) }
                append_erased_call(mut out, mut allocas, program, signature, block, block_id, base, subject, shape, method, arguments, index)
            },
            Operation.ErasedUpcast(subject, parent) => {
                let present(shape) = program.types.erased_of(slot_data_type(program, signature, block, subject)) else { throw EmitError.InvalidIr(instruction.span) }
                let slot = program.erased[shape].methods.len() + parent
                append_format(mut out, f"  %upcast.table.{index} = extractvalue {{ ptr, ptr }} ")
                append_value(mut out, value_at(program, block, block_id, base, subject))
                append_format(mut out, f", 1\n  %upcast.slot.{index} = getelementptr ptr, ptr %upcast.table.{index}, i64 {slot}\n")
                append_format(mut out, f"  %upcast.parent.{index} = load ptr, ptr %upcast.slot.{index}\n  %v{index} = insertvalue {{ ptr, ptr }} ")
                append_value(mut out, value_at(program, block, block_id, base, subject))
                append_format(mut out, f", ptr %upcast.parent.{index}, 1\n")
            },
            Operation.Call(target, arguments) =>
                try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallVariadic(target, arguments, variadic) =>
                try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, variadic: variadic),
            Operation.RawWitnessCall(target, _, arguments) =>
                try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CaptureCall(target, arguments) =>
                try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers),
            Operation.CallWithArrays(target, arguments, arrays) =>
                try append_call(mut out, mut allocas, program, signature, block, block_id, base, target, arguments, present(index), instruction.span, tracking, mut callers, arrays),
            Operation.StackSlice(_, element, operands) => {
                let count = operands.len()
                append_array_stores(mut out, program, signature, block, block_id, base, index, 0usize, element, operands)
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %array.ptr.{index}.0, i64 {count}, 1\n")
            },
            Operation.SliceLiteral(element, operands) => {
                let count = operands.len()
                let alloc_count = if count == 0usize { 1usize } else { count }
                let elem_ty = program.types.slice_element_value_type(element)
                for pos in 0usize..count {
                    let deref = needs_place_deref(program, signature, block, elem_ty, operands[pos])
                    if deref {
                        append_format(mut out, f"  %sitem.deref.{index}.{pos} = load ")
                        append_data_type(mut out, program, elem_ty)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, operands[pos]))
                        out.push('\n')
                    }
                    append_format(mut out, f"  %sitem.{index}.{pos} = getelementptr [{alloc_count} x ")
                    append_data_type(mut out, program, elem_ty)
                    append_format(mut out, f"], ptr %sarray.{index}, i64 0, i64 {pos}\n  store ")
                    append_data_type(mut out, program, elem_ty)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%sitem.deref.{index}.{pos}") }
                    else if is_unit_type(elem_ty) { out.push_str("zeroinitializer") }
                    else { append_value(mut out, value_at(program, block, block_id, base, operands[pos])) }
                    append_format(mut out, f", ptr %sitem.{index}.{pos}\n")
                }
                append_format(mut out, f"  %sarray.ptr.{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %sarray.{index}, 0\n")
                append_format(mut out, f"  %v{index} = insertvalue {{ ptr, i64 }} %sarray.ptr.{index}, i64 {count}, 1\n")
            },
            Operation.ConstructOutcome(outcome, failed, value) => {
                let ok = program.types.effect_value_type(outcome.ok)
                let err = program.types.effect_value_type(outcome.err)
                let payload = if failed { err } else { ok }
                if is_unit_type(payload) {
                    let tag = if failed { "true" } else { "false" }
                    append_format(mut out, f"  %v{index} = insertvalue ")
                    append_result_type(mut out, program, ok, present(err))
                    append_format(mut out, f" zeroinitializer, i1 {tag}, 0\n")
                } else {
                    let deref = needs_place_deref(program, signature, block, payload, value)
                    let spill = !deref && needs_place_spill(program, signature, block, payload, value)
                    let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, payload, value, instruction.span) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, value) } else { none }
                    if deref {
                        append_format(mut out, f"  %out.deref.{index} = load ")
                        append_data_type(mut out, program, payload)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, value))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, value)
                        append_format(mut allocas, f"  %out.spill.{index} = alloca ")
                        append_data_type(mut allocas, program, actual_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(program, block, block_id, base, value))
                        append_format(mut out, f", ptr %out.spill.{index}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"out.fat.{index}")
                        append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, value), tag.as_text())
                    }
                    if failed {
                        append_format(mut out, f"  %tagged{index} = insertvalue ")
                        append_result_type(mut out, program, ok, present(err))
                        out.push_str(" zeroinitializer, i1 true, 0\n")
                    }
                    append_format(mut out, f"  %v{index} = insertvalue ")
                    append_result_type(mut out, program, ok, present(err))
                    if failed { append_format(mut out, f" %tagged{index}, ") }
                    else { out.push_str(" zeroinitializer, ") }
                    append_data_type(mut out, program, payload)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%out.deref.{index}") }
                    else if let present(pv) = place_val { append_value(mut out, pv) }
                    else if spill { append_format(mut out, f"%out.spill.{index}") }
                    else if fat.is_present() { append_format(mut out, f"%out.fat.{index}") }
                    else { append_value(mut out, value_at(program, block, block_id, base, value)) }
                    let field = if failed { 2usize } else { 1usize }
                    append_format(mut out, f", {field}\n")
                }
            },
            Operation.ConstructOptional(payload, value) => {
                if let present(slot) = value {
                    let optional = program.types.find_optional_data(payload).or_panic()
                    let data = program.types.copy_value_type(payload)
                    let deref = needs_place_deref(program, signature, block, data, slot)
                    let spill = !deref && needs_place_spill(program, signature, block, data, slot)
                    let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, data, slot, instruction.span) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %opt.deref.{index} = load ")
                        append_data_type(mut out, program, data)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, slot)
                        append_format(mut allocas, f"  %opt.spill.{index} = alloca ")
                        append_data_type(mut allocas, program, actual_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(program, block, block_id, base, slot))
                        append_format(mut out, f", ptr %opt.spill.{index}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"opt.fat.{index}")
                        append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, slot), tag.as_text())
                    }
                    if is_unit_type(data) {
                        append_format(mut out, f"  %v{index} = insertvalue ")
                    } else { append_format(mut out, f"  %tagged{index} = insertvalue ") }
                    append_data_type(mut out, program, optional)
                    out.push_str(" zeroinitializer, i32 1, 0\n")
                    if !is_unit_type(data) {
                        append_format(mut out, f"  %v{index} = insertvalue ")
                        append_data_type(mut out, program, optional)
                        append_format(mut out, f" %tagged{index}, ")
                        append_data_type(mut out, program, data)
                        out.push_str(" ")
                        if deref { append_format(mut out, f"%opt.deref.{index}") }
                        else if let present(pv) = place_val { append_value(mut out, pv) }
                        else if spill { append_format(mut out, f"%opt.spill.{index}") }
                        else if fat.is_present() { append_format(mut out, f"%opt.fat.{index}") }
                        else { append_value(mut out, value_at(program, block, block_id, base, slot)) }
                        out.push_str(", 1\n")
                    }
                }
            },
            Operation.CallerLocation(id) => {
                append_format(mut out, f"  %location{index} = load %nylon.caller.location, ptr ")
                try callers.append(mut out, instruction.span, tracking)
                out.push_str("\n")
                for field in 0usize..4usize {
                    append_format(mut out, f"  %location{index}.{field} = extractvalue %nylon.caller.location %location{index}, {field}\n")
                }
                append_format(mut out, f"  %path{index} = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %location{index}.0, 0\n")
                append_format(mut out, f"  %file{index} = insertvalue {{ ptr, i64 }} %path{index}, i64 %location{index}.1, 1\n")
                append_format(mut out, f"  %site{index}.0 = insertvalue ")
                append_product_type(mut out, id)
                append_format(mut out, f" zeroinitializer, {{ ptr, i64 }} %file{index}, 0\n  %site{index}.1 = insertvalue ")
                append_product_type(mut out, id)
                append_format(mut out, f" %site{index}.0, i64 %location{index}.2, 1\n  %v{index} = insertvalue ")
                append_product_type(mut out, id)
                append_format(mut out, f" %site{index}.1, i64 %location{index}.3, 2\n")
            },
            Operation.ConstructStorage(id, arguments) => {
                if returns_construction(program, signature, block, block.parameters.len() + offset) {
                    append_format(mut out, f"  %v{index} = getelementptr i8, ptr %result.slot, i64 0\n")
                }
                let present(item) = nylon_ir.nominal_product(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                let fields = read item.fields
                let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
                for member in 0usize..limit {
                    append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                    append_product_type(mut out, id)
                    append_format(mut out, f", ptr %v{index}, i32 0, i32 {member}\n")
                    let slot = arguments[member]
                    let value = value_at(program, block, block_id, base, slot)
                    let field = fields[member]
                    if let present(array) = program.types.array_of(field) {
                        append_array_copy(mut out, Value.FieldAddress(index, member), value, try array_byte_size(array, instruction.span))
                    } else {
                        let deref = needs_place_deref(program, signature, block, field, slot)
                        if deref {
                            append_format(mut out, f"  %cstor.deref.{index}.{member} = load ")
                            append_data_type(mut out, program, field)
                            out.push_str(", ptr ")
                            append_value(mut out, value)
                            out.push('\n')
                        }
                        out.push_str("  store ")
                        append_data_type(mut out, program, field)
                        out.push_str(" ")
                        if deref { append_format(mut out, f"%cstor.deref.{index}.{member}") }
                        else { append_value(mut out, value) }
                        append_format(mut out, f", ptr %field{index}.{member}\n")
                    }
                }
            },
            Operation.InitializeResultField(id, member, operand) => {
                append_format(mut out, f"  %field{index}.{member} = getelementptr inbounds ")
                append_product_type(mut out, id)
                append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
                let field = try require_product_field_type(program, id, member, instruction.span)
                let value = value_at(program, block, block_id, base, operand)
                if let present(array) = program.types.array_of(field) {
                    append_array_copy(mut out, Value.FieldAddress(index, member), value, try array_byte_size(array, instruction.span))
                } else {
                    let deref = needs_place_deref(program, signature, block, field, operand)
                    if deref {
                        append_format(mut out, f"  %ires.deref.{index}.{member} = load ")
                        append_data_type(mut out, program, field)
                        out.push_str(", ptr ")
                        append_value(mut out, value)
                        out.push('\n')
                    }
                    out.push_str("  store ")
                    append_data_type(mut out, program, field)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%ires.deref.{index}.{member}") }
                    else { append_value(mut out, value) }
                    append_format(mut out, f", ptr %field{index}.{member}\n")
                }
            },
            Operation.ReadResultField(id, member) => {
                let field = try require_product_field_type(program, id, member, instruction.span)
                let scalar = data_scalar(field)
                if scalar.is_present() { append_format(mut out, f"  %field{index}.{member}") }
                else { append_format(mut out, f"  %v{index}") }
                out.push_str(" = getelementptr inbounds ")
                append_product_type(mut out, id)
                append_format(mut out, f", ptr %result.slot, i32 0, i32 {member}\n")
                if let present(value) = scalar {
                    let ty = llvm_type(value)
                    append_format(mut out, f"  %v{index} = load {ty}, ptr %field{index}.{member}\n")
                }
            },
            Operation.FinishResult => {},
            Operation.Construct(id, arguments) => {
                let present(item) = nylon_ir.nominal_product(program, id) else { throw EmitError.InvalidIr(instruction.span) }
                let fields = read item.fields
                let limit = if arguments.len() < fields.len() { arguments.len() } else { fields.len() }
                for member in 0usize..limit {
                    let value_type = fields[member]
                    let arg_slot = arguments[member]
                    let load_arr = if program.types.array_of(value_type).is_present() { is_llvm_ptr_slot(program, signature, block, arg_slot) } else { false }
                    let deref = load_arr || needs_place_deref(program, signature, block, value_type, arg_slot)
                    let spill = !deref && needs_place_spill(program, signature, block, value_type, arg_slot)
                    let fat = if !deref && !spill { try check_product_to_fat_ptr(program, signature, block, value_type, arg_slot, instruction.span) } else { none }
                    let place_val = if spill { underlying_place_value(program, signature, block, block_id, base, arg_slot) } else { none }
                    if deref {
                        append_format(mut out, f"  %ctor.load.{index}.{member} = load ")
                        append_data_type(mut out, program, value_type)
                        out.push_str(", ptr ")
                        append_value(mut out, value_at(program, block, block_id, base, arg_slot))
                        out.push('\n')
                    } else if spill && place_val.is_none() {
                        let actual_ty = slot_data_type(program, signature, block, arg_slot)
                        append_format(mut allocas, f"  %ctor.spill.{index}.{member} = alloca ")
                        append_data_type(mut allocas, program, actual_ty)
                        allocas.push_str("\n")
                        out.push_str("  store ")
                        append_data_type(mut out, program, actual_ty)
                        out.push_str(" ")
                        append_value(mut out, value_at(program, block, block_id, base, arg_slot))
                        append_format(mut out, f", ptr %ctor.spill.{index}.{member}\n")
                    } else if let present(conv) = fat {
                        var tag = new()
                        append_format(mut tag, f"ctor.fat.{index}.{member}")
                        append_product_to_fat_ptr(mut out, mut allocas, program, conv, value_at(program, block, block_id, base, arg_slot), tag.as_text())
                    }
                    if member + 1usize == limit { append_format(mut out, f"  %v{index}") }
                    else { append_format(mut out, f"  %field{index}.{member}") }
                    out.push_str(" = insertvalue ")
                    append_product_type(mut out, id)
                    if member == 0usize { out.push_str(" zeroinitializer") }
                    else {
                        let previous = member - 1usize
                        append_format(mut out, f" %field{index}.{previous}")
                    }
                    out.push_str(", ")
                    append_data_type(mut out, program, value_type)
                    out.push_str(" ")
                    if deref { append_format(mut out, f"%ctor.load.{index}.{member}") }
                    else if let present(pv) = place_val { append_value(mut out, pv) }
                    else if spill { append_format(mut out, f"%ctor.spill.{index}.{member}") }
                    else if fat.is_present() { append_format(mut out, f"%ctor.fat.{index}.{member}") }
                    else {
                        let value = if is_unit_type(value_type) { Value.ZeroInitializer }
                            else { value_at(program, block, block_id, base, arg_slot) }
                        append_value(mut out, value)
                    }
                    append_format(mut out, f", {member}\n")
                }
            },
            Operation.Project(id, member, operand) => {
                if is_llvm_ptr_slot(program, signature, block, operand) {
                    let field_ty = try require_product_field_type(program, id, member, instruction.span)
                    append_format(mut out, f"  %proj.ptr.{index} = getelementptr ")
                    append_product_type(mut out, id)
                    out.push_str(", ptr ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", i32 0, i32 {member}\n  %v{index} = load ")
                    append_data_type(mut out, program, field_ty)
                    append_format(mut out, f", ptr %proj.ptr.{index}\n")
                } else if is_llvm_fat_ptr_slot(program, signature, block, operand) {
                    append_format(mut out, f"  %v{index} = extractvalue {{ ptr, i64 }} ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                } else {
                    append_format(mut out, f"  %v{index} = extractvalue ")
                    append_product_type(mut out, id)
                    out.push_str(" ")
                    append_value(mut out, value_at(program, block, block_id, base, operand))
                    append_format(mut out, f", {member}\n")
                }
            },
            Operation.Ext(ext) => try append_ext_op(mut out, program, signature, block, block_id, base, index, ext, instruction.span)
        }
    }
}
