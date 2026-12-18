import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, text_literal }
import nylon_types.{ Scalar }
import super.super.super.{ source_file, Binding, BodyFacts, CheckError, CheckPhase, Constant, SourceModule, child, integer, name, node, operator_span, primitive_scalar, scalar_type, unsupported }
import super.{ EvalState, EvalValue }
import super.arithmetic.{ checked_signed_bits, evaluated_binary, overflow, signed_number }
import super.eval_nodes.{ eval_node }
import super.eval_patterns.{ match_eval_pattern }
import super.eval_places.{ local_place, read_local_place, write_local_place }
import super.eval_values.{ clone_eval, contains_local_view, eval_bits, eval_equal, eval_to_public, is_aggregate_eval }
import super.lookup.{ find_const_in_scope, find_enum_variant, resolve_env, resolve_module_step }

pub parent fn eval_constant(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, index: usize, at: Span, depth: usize): EvalValue throws CheckError {
    if let present(cached) = state.eval_cache[index].as_view() {
        return clone_eval(cached)
    }
    if state.visiting[index] {
        let decl = declarations[index]
        var message = "cycle in required static initialization"
        var report_span = at
        let src = source_file(sources, decl.module_index)
        for item_ref in sources[decl.module_index].items.as_slice() {
            let item_node = node(src.syntax, item_ref.id)
            if (item_node.kind.is(NodeKind.Constant) || item_node.kind.is(NodeKind.Static)) &&
                item_node.children.end > item_node.children.begin &&
                src.syntax.children[(item_node.children.end - 1u32) as usize].index == decl.initializer.index {
                report_span = item_node.span
                message = "cycle in required static initialization"
                break
            }
            if item_node.kind.is(NodeKind.Extension) && item_node.children.end > item_node.children.begin {
                let members = node(src.syntax, src.syntax.children[(item_node.children.end - 1u32) as usize])
                var found_assoc = false
                for mp in members.children.begin..members.children.end {
                    let mnode = node(src.syntax, src.syntax.children[mp as usize])
                    if mnode.kind.is(NodeKind.Constant) && mnode.children.end > mnode.children.begin &&
                        src.syntax.children[(mnode.children.end - 1u32) as usize].index == decl.initializer.index {
                        report_span = mnode.span
                        message = "cycle in associated constant definition"
                        found_assoc = true
                        break
                    }
                }
                if found_assoc { break }
            }
        }
        throw CheckError(CheckPhase.Constant, report_span, message)
    }
    state.visiting[index] = true
    let declaration = declarations[index]
    let result = if let present(array) = declaration.elements {
        var elems = with_capacity<EvalValue>(array.count)
        if array.repeat {
            let src = source_file(sources, declarations[array.start].module_index)
            let sp = node(src.syntax, declarations[array.start].initializer).span
            let elem = try eval_constant(sources, declarations, bodies, mut state, array.start, sp, depth)
            for _ in 0usize..array.count { elems.push(clone_eval(read elem)) }
        } else {
            for pos in 0usize..array.count {
                let elem_idx = array.start + pos
                let src = source_file(sources, declarations[elem_idx].module_index)
                let sp = node(src.syntax, declarations[elem_idx].initializer).span
                elems.push(try eval_constant(sources, declarations, bodies, mut state, elem_idx, sp, depth))
            }
        }
        EvalValue.Array(take elems)
    } else {
        var env = List<(List<u8>, EvalValue)>()
        var returning = List<EvalValue>()
        try eval_node(sources, declarations, bodies, mut state,
            present(index), declaration.module_index, declaration.initializer, mut env, mut returning, depth)
    }
    state.visiting[index] = false
    if depth == 0usize {
        if match result { EvalValue.LocalView(_, _) => true, _ => false } {
            throw CheckError(CheckPhase.Constant, at,
                "constant pointer is dangling, misaligned or out of bounds")
        }
        if contains_local_view(read result) {
            throw CheckError(CheckPhase.Constant, at,
                "constant result cannot retain a pointer or view of local storage")
        }
    }
    if let present(pub_val) = eval_to_public(read result) {
        state.values[index] = present(pub_val)
    }
    state.eval_cache[index] = present(clone_eval(read result))
    result
}

fn eval_drop_scope(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, mut env: List<(List<u8>, EvalValue)>, mark: usize, depth: usize): Unit throws CheckError {
    var idx = env.len()
    while idx > mark {
        idx -= 1usize
        let item = clone_eval(read env[idx].1)
        if let EvalValue.Product(_, _, drop_opt) = item, let present(drop_info) = drop_opt {
            var drop_env = List<(List<u8>, EvalValue)>()
            drop_env.push((b"self".to_vec(), clone_eval(read env[idx].1)))
            var drop_ret = List<EvalValue>()
            let _ = try eval_node(sources, declarations, bodies, mut state,
                none, drop_info.0, drop_info.1, mut drop_env, mut drop_ret, depth + 1usize)
        }
    }
    env.truncate(mark)
}

pub parent fn eval_field(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    if let present(place) = try local_place(sources, declarations, bodies, mut state, const_index, module_index,
        id, mut env, mut returning, depth) {
        return try read_local_place(env, place, item.span)
    }
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    if let present(fact) = fact_opt {
        if let present(Binding.Constant(target)) = fact.binding {
            return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        }
        if let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member)) = fact.binding {
            let base = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            return match base {
                EvalValue.Tuple(fields) => clone_eval(read fields[member]),
                EvalValue.Product(_, fields, _) => clone_eval(read fields[member]),
                _ => throw CheckError(CheckPhase.Type, item.span, "cannot project field in constant")
            }
        }
    }
    let base_id = child(parsed, item, 0u32)
    let base_node = node(parsed, base_id)
    let member_node = node(parsed, child(parsed, item, 1u32))
    let member_raw = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
    if base_node.kind.is(NodeKind.Name) {
        let base_sp = try name(bytes, parsed, base_node)
        if let present(scalar) = primitive_scalar(base_sp.as_slice()), scalar.integer_width() != 0u32 {
            let width = scalar.integer_width()
            if member_raw == b"BITS" || member_raw == b"`BITS`" { return EvalValue.Bits(Scalar.U32, width as u128) }
            if member_raw == b"MAX" || member_raw == b"`MAX`" {
                return EvalValue.Bits(scalar, scalar.integer_mask() >> (scalar.is_signed() as u32))
            }
            if member_raw == b"MIN" || member_raw == b"`MIN`" {
                let v = if scalar.is_signed() { 1u128 << (width - 1u32) } else { 0u128 }
                return EvalValue.Bits(scalar, v)
            }
        }
        if base_sp.as_slice() == b"char" {
            if member_raw == b"MAX" || member_raw == b"`MAX`" { return EvalValue.Bits(Scalar.Char, 0x10ffffu128) }
            if member_raw == b"MIN" || member_raw == b"`MIN`" { return EvalValue.Bits(Scalar.Char, 0u128) }
        }
        if let present(scalar) = primitive_scalar(base_sp.as_slice()), scalar.is_float() {
            let f64_ty = scalar.is(Scalar.F64)
            if member_raw == b"MIN" { return EvalValue.Bits(scalar, if f64_ty { 0xffefffffffffffffu64 as u128 } else { 0xff7fffffu64 as u128 }) }
            if member_raw == b"MAX" { return EvalValue.Bits(scalar, if f64_ty { 0x7fefffffffffffffu64 as u128 } else { 0x7f7fffffu64 as u128 }) }
            if member_raw == b"EPSILON" { return EvalValue.Bits(scalar, if f64_ty { 0x3cb0000000000000u64 as u128 } else { 0x34000000u64 as u128 }) }
            if member_raw == b"MIN_POSITIVE" { return EvalValue.Bits(scalar, if f64_ty { 0x0010000000000000u64 as u128 } else { 0x00800000u64 as u128 }) }
            if member_raw == b"NAN" { return EvalValue.Bits(scalar, if f64_ty { 0x7ff8000000000000u64 as u128 } else { 0x7fc00000u64 as u128 }) }
            if member_raw == b"INFINITY" { return EvalValue.Bits(scalar, if f64_ty { 0x7ff0000000000000u64 as u128 } else { 0x7f800000u64 as u128 }) }
            if member_raw == b"NEG_INFINITY" { return EvalValue.Bits(scalar, if f64_ty { 0xfff0000000000000u64 as u128 } else { 0xff800000u64 as u128 }) }
            if member_raw == b"DIGITS" { return EvalValue.Bits(Scalar.U32, if f64_ty { 15u128 } else { 6u128 }) }
            if member_raw == b"MANTISSA_DIGITS" { return EvalValue.Bits(Scalar.U32, if f64_ty { 53u128 } else { 24u128 }) }
            if member_raw == b"RADIX" { return EvalValue.Bits(Scalar.U32, 2u128) }
            if member_raw == b"MIN_EXP" { return EvalValue.Bits(Scalar.I32, (if f64_ty { (-1021i32) as u32 } else { (-125i32) as u32 }) as u128) }
            if member_raw == b"MAX_EXP" { return EvalValue.Bits(Scalar.I32, if f64_ty { 1024u128 } else { 128u128 }) }
            if member_raw == b"MIN_10_EXP" { return EvalValue.Bits(Scalar.I32, (if f64_ty { (-307i32) as u32 } else { (-37i32) as u32 }) as u128) }
            if member_raw == b"MAX_10_EXP" { return EvalValue.Bits(Scalar.I32, if f64_ty { 308u128 } else { 38u128 }) }
        }
        let member_name = try name(bytes, parsed, member_node)
        if let present(disc) = try find_enum_variant(sources, module_index, base_sp.as_slice(), member_name.as_slice()) {
            return EvalValue.Enum(module_index, take member_name, disc, List<EvalValue>())
        }
    }
    let base_val = capture eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, base_id, mut env, mut returning, depth)
    if let success(base) = take base_val {
        match base {
            EvalValue.Tuple(fields) => {
                let (_, idx) = try integer(member_raw, member_node.span)
                if idx as usize >= fields.len() { throw CheckError(CheckPhase.Type, member_node.span, "tuple index out of bounds") }
                return clone_eval(read fields[idx as usize])
            },
            EvalValue.Product(fnames, fields, _) => {
                if let success((_, idx)) = capture integer(member_raw, member_node.span) {
                    if (idx as usize) < fields.len() { return clone_eval(read fields[idx as usize]) }
                    throw CheckError(CheckPhase.Type, member_node.span, "constant product field index out of bounds")
                }
                if member_node.kind.is(NodeKind.Name) {
                    let mname = try name(bytes, parsed, member_node)
                    for fi in 0usize..fnames.len() {
                        if fnames[fi].as_slice() == mname.as_slice() {
                            return clone_eval(read fields[fi])
                        }
                    }
                }
                throw CheckError(CheckPhase.Name, member_node.span, "unknown constant product field")
            },
            EvalValue.Text(m, sp) => {
                if member_raw == b"bytes" {
                    var d = Diagnostics()
                    let sbytes = source_file(sources, m).bytes.as_slice()
                    let decoded = text_literal(read sbytes[sp.begin as usize..sp.end as usize], sp, mut d).or(List<u8>())
                    return EvalValue.Bytes(take decoded)
                }
                throw CheckError(CheckPhase.Type, item.span, "unsupported field access in constant")
            },
            _ => throw CheckError(CheckPhase.Type, item.span, "unsupported field access in constant")
        }
    }
    var mods = List<List<u8>>()
    var cur = base_node
    while cur.kind.is(NodeKind.Field) {
        mods.push(try name(bytes, parsed, node(parsed, child(parsed, cur, 1u32))))
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.Name) {
        mods.push(try name(bytes, parsed, cur))
        mods.reverse()
        var scope = module_index
        var resolved = true
        let member_name = try name(bytes, parsed, member_node)
        for i in 0usize..mods.len() {
            if let present(next_scope) = resolve_module_step(sources, scope, mods[i].as_slice()) {
                scope = next_scope
            } else if i + 1usize == mods.len(),
                let present(disc) = try find_enum_variant(sources, scope, mods[i].as_slice(), member_name.as_slice()) {
                return EvalValue.Enum(scope, take member_name, disc, List<EvalValue>())
            } else {
                resolved = false
                break
            }
        }
        if resolved, let present(target) = try find_const_in_scope(sources, declarations, scope, member_name.as_slice()) {
            return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        }
        if mods.len() == 1usize {
            let owner_word = mods[0usize].as_slice()
            let src_m = source_file(sources, module_index)
            let pm = read src_m.syntax
            let bm = src_m.bytes.as_slice()
            var assoc_target: usize? = none
            for decl_ref in sources[module_index].items.as_slice() {
                let ext = node(pm, decl_ref.id)
                if !ext.kind.is(NodeKind.Extension) || ext.children.end <= ext.children.begin { continue }
                let ext_target = node(pm, child(pm, ext, decl_ref.offset))
                let target_matches = owner_word == b"Self" ||
                    read bm[ext_target.span.begin as usize..ext_target.span.end as usize] == owner_word
                if !target_matches { continue }
                let members = node(pm, pm.children[(ext.children.end - 1u32) as usize])
                for mp in members.children.begin..members.children.end {
                    let mnode = node(pm, pm.children[mp as usize])
                    if !mnode.kind.is(NodeKind.Constant) || mnode.children.end <= mnode.children.begin { continue }
                    var co = 0u32
                    let cc = mnode.children.end - mnode.children.begin
                    while co < cc {
                        let part = node(pm, child(pm, mnode, co))
                        if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                        co += 1u32
                    }
                    if co + 2u32 < cc {
                        let cname_node = node(pm, child(pm, mnode, co))
                        if let success(sp) = capture name(bm, pm, cname_node), sp.as_slice() == member_name.as_slice() {
                            let init_id = child(pm, mnode, co + 2u32)
                            for ci in 0usize..declarations.len() {
                                if declarations[ci].module_index == module_index && declarations[ci].initializer.index == init_id.index {
                                    assoc_target = present(ci)
                                    break
                                }
                            }
                            if assoc_target.is_present() { break }
                        }
                    }
                }
                if assoc_target.is_present() { break }
            }
            if let present(target) = assoc_target {
                return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
            }
        }
    }
    throw CheckError(CheckPhase.Name, item.span, "unresolved field in constant")
}

pub parent fn eval_index(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    if let present(place) = try local_place(sources, declarations, bodies, mut state, const_index, module_index,
        id, mut env, mut returning, depth) {
        return try read_local_place(env, place, item.span)
    }
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    if let present(fact) = fact_opt, let present(Binding.ConstantArrayIndex(target)) = fact.binding {
        let idx_val = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
        let (_, offset) = try eval_bits(read idx_val, node(parsed, child(parsed, item, 1u32)).span)
        let present(array) = declarations[target].elements else { panic("missing checked array extent") }
        if offset >= array.count as u128 {
            throw CheckError(CheckPhase.Constant, item.span, "array index out of bounds")
        }
        let _ = try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
        return try eval_constant(sources, declarations, bodies, mut state, array.start + offset as usize, item.span, depth)
    }
    let base = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
    let idx_val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
    let (_, offset) = try eval_bits(read idx_val, node(parsed, child(parsed, item, 1u32)).span)
    match base {
        EvalValue.Array(elems) => {
            if offset >= elems.len() as u128 {
                throw CheckError(CheckPhase.Constant, item.span, "array index out of bounds")
            }
            clone_eval(read elems[offset as usize])
        },
        EvalValue.Bytes(bs) => {
            if offset >= bs.len() as u128 {
                throw CheckError(CheckPhase.Constant, node(parsed, child(parsed, item, 1u32)).span, "array index out of bounds")
            }
            EvalValue.Bits(Scalar.U8, bs[offset as usize] as u128)
        },
        _ => throw CheckError(CheckPhase.Type, item.span, "cannot index non-array in constant")
    }
}

pub parent fn eval_unary(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let op_node = child(parsed, item, 0u32)
    let val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, op_node, mut env, mut returning, depth)
    if operator == b"take" { return val }
    if operator == b"read" || operator == b"mut" {
        if depth > 0usize {
            var inner_node = node(parsed, op_node)
            while inner_node.kind.is(NodeKind.Group) {
                inner_node = node(parsed, child(parsed, inner_node, 0u32))
            }
            if inner_node.kind.is(NodeKind.Name) {
                let sp = try name(bytes, parsed, inner_node)
                if resolve_env(env, sp.as_slice()).is_present() {
                    return EvalValue.LocalView(operator == b"mut", alloc.vec.from_array([take val]))
                }
            }
        }
        return val
    }
    if operator == b"*" {
        return match take val {
            EvalValue.LocalView(_, inner) => {
                if !inner.is_empty() { clone_eval(read inner[0usize]) } else { EvalValue.Unit }
            },
            EvalValue.BytePtr(_, off, bs) => {
                if off >= bs.len() {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                }
                EvalValue.Bits(Scalar.U8, bs[off] as u128)
            },
            EvalValue.NullPtr => {
                throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
            },
            EvalValue.SlotPtr(_, inited) => {
                if !inited {
                    throw CheckError(CheckPhase.Constant, item.span, "constant value is not fully initialized")
                }
                EvalValue.Unit
            },
            _ => throw CheckError(CheckPhase.Feature, item.span, "unsupported pointer dereference in constant")
        }
    }
    let (scalar, bits) = try eval_bits(read val, item.span)
    let is_open = if let EvalValue.OpenInt(_) = val { true } else { false }
    let op_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(op_node), let present(s) = f.scalar { s }
        else if is_open && operator == b"-" { Scalar.I128 }
        else { scalar }
    if operator == b"!" {
        EvalValue.Bits(op_scalar, if op_scalar.is(Scalar.Bool) { (bits == 0u128) as u128 }
            else { bits ^ op_scalar.integer_mask() })
    } else if op_scalar.is(Scalar.F32) {
        EvalValue.Bits(Scalar.F32, bits ^ 0x80000000u128)
    } else if op_scalar.is(Scalar.F64) {
        EvalValue.Bits(Scalar.F64, bits ^ 0x8000000000000000u128)
    } else {
        EvalValue.Bits(op_scalar, try checked_signed_bits(op_scalar, 0i128.checked_sub(signed_number(op_scalar, bits)), item.span))
    }
}

pub parent fn eval_cast(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() { bodies[ci].expression(id) } else { none }
    let op_node = child(parsed, item, 0u32)
    let val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, op_node, mut env, mut returning, depth)
    let target_node = node(parsed, child(parsed, item, 1u32))
    let is_local_view = match val { EvalValue.LocalView(_, _) => true, _ => false }
    if target_node.kind.is(NodeKind.TypePointer) && is_local_view {
        return val
    }
    let target = if let present(fact) = fact_opt, let present(s) = fact.scalar { s }
        else { try scalar_type(bytes, target_node) }
    let (scalar, bits) = try eval_bits(read val, item.span)
    let op_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(op_node), let present(s) = f.scalar { s } else { scalar }
    if op_scalar.is_float() || target.is_float() {
        let out = if op_scalar.is(Scalar.F32) && target.is(Scalar.F64) {
            (f32.from_bits(bits as u32) as f64).to_bits() as u128
        } else if op_scalar.is(Scalar.F64) && target.is(Scalar.F32) {
            (f64.from_bits(bits as u64) as f32).to_bits() as u128
        } else if op_scalar.is(target) {
            bits
        } else if target.is(Scalar.F32) {
            (if op_scalar.is_signed() { signed_number(op_scalar, bits) as f32 } else { bits as f32 }).to_bits() as u128
        } else if target.is(Scalar.F64) {
            (if op_scalar.is_signed() { signed_number(op_scalar, bits) as f64 } else { bits as f64 }).to_bits() as u128
        } else {
            let value = if op_scalar.is(Scalar.F32) { f32.from_bits(bits as u32) as f64 } else { f64.from_bits(bits as u64) }
            if target.is_signed() { (value as i128) as u128 & target.integer_mask() }
            else { (value as u128) & target.integer_mask() }
        }
        EvalValue.Bits(target, out)
    } else {
        let extended = if op_scalar.is_signed() { signed_number(op_scalar, bits) as u128 } else { bits }
        EvalValue.Bits(target, if target.is(Scalar.Char) { extended } else { extended & target.integer_mask() })
    }
}

fn narrow_open_local(read bytes: [u8], read parsed: Parsed, operand_id: NodeId, bits: u128, target: Scalar,
    mut env: List<(List<u8>, EvalValue)>): Unit throws CheckError {
    if target.integer_width() == 0u32 { return }
    var cur = node(parsed, operand_id)
    while cur.kind.is(NodeKind.Group) { cur = node(parsed, child(parsed, cur, 0u32)) }
    if !cur.kind.is(NodeKind.Name) { return }
    let spelling = try name(bytes, parsed, cur)
    if let present(slot) = resolve_env(env, spelling.as_slice()), let EvalValue.OpenInt(_) = env[slot].1 {
        let max_val = if target.is_signed() { target.integer_mask() >> 1u32 } else { target.integer_mask() }
        if bits > max_val { throw overflow(cur.span) }
        env[slot].1 = EvalValue.Bits(target, bits & target.integer_mask())
    }
}

pub parent fn eval_binary(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let left_id = child(parsed, item, 0u32)
    let right_id = child(parsed, item, 1u32)
    let left = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, left_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    let short_circuit = if let EvalValue.Bits(_, lbits) = left {
        (operator == b"&&" && lbits == 0u128) || (operator == b"||" && lbits != 0u128)
    } else { false }
    if short_circuit { return left }
    let right = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, right_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    if (operator == b"==" || operator == b"!=") && is_aggregate_eval(left) {
        let eq = try eval_equal(sources, read left, read right, item.span)
        return EvalValue.Bits(Scalar.Bool, (eq == (operator == b"==")) as u128)
    }
    let (ls, lbits) = try eval_bits(read left, item.span)
    let (rs, rbits) = try eval_bits(read right, item.span)
    let l_open = if let EvalValue.OpenInt(_) = left { true } else { false }
    let r_open = if let EvalValue.OpenInt(_) = right { true } else { false }
    let is_ord_cmp = operator == b"==" || operator == b"!=" || operator == b"<" ||
        operator == b"<=" || operator == b">" || operator == b">="
    if is_ord_cmp {
        if l_open && !r_open { try narrow_open_local(bytes, parsed, left_id, lbits, rs, mut env) }
        else if r_open && !l_open { try narrow_open_local(bytes, parsed, right_id, rbits, ls, mut env) }
    }
    let l_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(left_id), let present(s) = f.scalar { s }
        else if l_open && !r_open { rs }
        else { ls }
    let r_scalar = if let present(ci) = const_index, ci < bodies.len(),
        let present(f) = bodies[ci].expression(right_id), let present(s) = f.scalar { s }
        else if r_open && !l_open { ls }
        else { rs }
    let res_bits = try evaluated_binary(operator, l_scalar, r_scalar, lbits, rbits, item.span, depth)
    let is_cmp = is_ord_cmp || operator == b"&&" || operator == b"||"
    if !is_cmp && l_open && r_open {
        EvalValue.OpenInt(res_bits)
    } else {
        let res_scalar = if is_cmp { Scalar.Bool } else { l_scalar }
        EvalValue.Bits(res_scalar, res_bits)
    }
}

pub parent fn eval_block(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let mark = env.len()
    var result = EvalValue.Unit
    for pos in item.children.begin..item.children.end {
        let stmt_id = parsed.children[pos as usize]
        let stmt = node(parsed, stmt_id)
        let val = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, stmt_id, mut env, mut returning, depth)
        if !returning.is_empty() {
            let copied = clone_eval(read returning[0usize])
            try eval_drop_scope(sources, declarations, bodies, mut state, mut env, mark, depth)
            return copied
        }
        result = if pos + 1u32 == item.children.end && !stmt.semicolon { take val } else { EvalValue.Unit }
    }
    try eval_drop_scope(sources, declarations, bodies, mut state, mut env, mark, depth)
    result
}

pub parent fn eval_assign(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    let span = try operator_span(parsed, item)
    let operator = read bytes[span.begin as usize..span.end as usize]
    let lhs = node(parsed, child(parsed, item, 0u32))
    if lhs.kind.is(NodeKind.Unary) {
        let uop_span = try operator_span(parsed, lhs)
        if read bytes[uop_span.begin as usize..uop_span.end as usize] == b"*" {
            let ptr_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, lhs, 0u32), mut env, mut returning, depth)
            match read ptr_val {
                EvalValue.LocalView(writable, _) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                },
                EvalValue.BytePtr(writable, off, bs) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                    if off >= bs.len() {
                        throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                    }
                },
                EvalValue.NullPtr => {
                    throw CheckError(CheckPhase.Constant, item.span, "constant pointer is dangling, misaligned or out of bounds")
                },
                EvalValue.SlotPtr(writable, _) => {
                    if !writable {
                        throw CheckError(CheckPhase.Constant, item.span, "constant write requires exclusive access")
                    }
                },
                _ => {}
            }
            let _ = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
            return EvalValue.Unit
        }
    }
    if let present(place) = try local_place(sources, declarations, bodies, mut state, const_index, module_index,
        child(parsed, item, 0u32), mut env, mut returning, depth) {
        if !returning.is_empty() { return EvalValue.Unit }
        let current = if operator == b"=" { none } else { present(try read_local_place(env, place, lhs.span)) }
        let rhs = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
        if !returning.is_empty() { return EvalValue.Unit }
        if operator == b"=" {
            try write_local_place(mut env, place, take rhs, lhs.span)
        } else {
            let present(current) = current else { panic("missing compound assignment operand") }
            let l_open = if let EvalValue.OpenInt(_) = current { true } else { false }
            let r_open = if let EvalValue.OpenInt(_) = rhs { true } else { false }
            let (ls, lbits) = try eval_bits(read current, item.span)
            let (rs, rbits) = try eval_bits(read rhs, item.span)
            let eff_ls = if l_open && !r_open { rs } else { ls }
            let eff_rs = if r_open && !l_open { eff_ls } else { rs }
            let op = read operator[0usize..operator.len() - 1usize]
            let updated = try evaluated_binary(op, eff_ls, eff_rs, lbits, rbits, item.span, depth)
            let value = if l_open && r_open { EvalValue.OpenInt(updated) } else { EvalValue.Bits(eff_ls, updated) }
            try write_local_place(mut env, place, take value, lhs.span)
        }
        return EvalValue.Unit
    }
    if !lhs.kind.is(NodeKind.Name) {
        throw CheckError(CheckPhase.Feature, lhs.span, "constant assignment requires a local variable")
    }
    throw CheckError(CheckPhase.Name, lhs.span, "unresolved local variable in constant")
}

pub parent fn eval_while(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let item = node(parsed, id)
    let cond_id = child(parsed, item, 0u32)
    let body_id = child(parsed, item, 1u32)
    loop {
        let mark = env.len()
        let active = try eval_condition(sources, declarations, bodies, mut state,
            const_index, module_index, cond_id, mut env, mut returning, depth)
        if !returning.is_empty() || !active { break }
        let _ = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, body_id, mut env, mut returning, depth)
        env.truncate(mark)
        if returning.len() == 3usize { returning.clear(); break }
        if returning.len() == 4usize { returning.clear(); continue }
        if !returning.is_empty() { break }
    }
    EvalValue.Unit
}

pub parent fn eval_loop(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let item = node(parsed, id)
    let body_id = child(parsed, item, 0u32)
    loop {
        let _ = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, body_id, mut env, mut returning, depth)
        if returning.len() == 3usize {
            let _ = returning.pop()
            let _ = returning.pop()
            return returning.pop().or(EvalValue.Unit)
        }
        if returning.len() == 4usize { returning.clear(); continue }
        if !returning.is_empty() { break }
    }
    EvalValue.Unit
}

pub parent fn eval_for(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let offset = if node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Label) { 1u32 } else { 0u32 }
    let pat_id = child(parsed, item, offset)
    let iter_id = child(parsed, item, offset + 1u32)
    let body_id = child(parsed, item, offset + 2u32)
    var range_id = iter_id
    var iterable = node(parsed, range_id)
    while iterable.kind.is(NodeKind.Group) {
        if state.steps == 0usize { throw CheckError(CheckPhase.Limit, iterable.span, "constant evaluation exceeded the step budget") }
        state.steps -= 1usize
        range_id = child(parsed, iterable, 0u32)
        iterable = node(parsed, range_id)
    }
    if iterable.kind.is(NodeKind.Range) {
        return try eval_for_range(sources, declarations, bodies, mut state, const_index, module_index,
            item.span, iterable, pat_id, body_id, mut env, mut returning, depth)
    }
    let iter_val = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, iter_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    match take iter_val {
        EvalValue.Array(elems) => {
            for ei in 0usize..elems.len() {
                let mark = env.len()
                if !(try match_eval_pattern(sources, source, module_index, pat_id, read elems[ei], mut env)) {
                    throw CheckError(CheckPhase.Constant, item.span, "refutable pattern in for loop")
                }
                let _ = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, body_id, mut env, mut returning, depth)
                env.truncate(mark)
                if returning.len() == 3usize {
                    returning.clear()
                    return EvalValue.Unit
                }
                if returning.len() == 4usize { returning.clear(); continue }
                if !returning.is_empty() { break }
            }
            EvalValue.Unit
        },
        EvalValue.Bytes(elems) => {
            for byte in elems.as_slice() {
                let mark = env.len()
                let value = EvalValue.Bits(Scalar.U8, byte as u128)
                if !(try match_eval_pattern(sources, source, module_index, pat_id, read value, mut env)) {
                    throw CheckError(CheckPhase.Constant, item.span, "refutable pattern in for loop")
                }
                let _ = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, body_id, mut env, mut returning, depth)
                env.truncate(mark)
                if returning.len() == 3usize {
                    returning.clear()
                    return EvalValue.Unit
                }
                if returning.len() == 4usize { returning.clear(); continue }
                if !returning.is_empty() { break }
            }
            EvalValue.Unit
        },
        EvalValue.Text(_, _) => throw CheckError(CheckPhase.Feature, iterable.span,
            "text iteration is not supported in required constant evaluation"),
        _ => throw CheckError(CheckPhase.Feature, iterable.span, "unsupported for iterable in native required constant")
    }
}

fn eval_for_range(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, for_span: Span, iterable: SyntaxNode, pat_id: NodeId, body_id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if iterable.children.end - iterable.children.begin != 2u32 {
        throw CheckError(CheckPhase.Type, iterable.span, "for requires a concrete range or array")
    }
    let lo_id = child(parsed, iterable, 0u32)
    let hi_id = child(parsed, iterable, 1u32)
    let low = try eval_node(sources, declarations, bodies, mut state, const_index, module_index, lo_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    let high = try eval_node(sources, declarations, bodies, mut state, const_index, module_index, hi_id, mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    let (low_scalar, low_bits) = try super.eval_values.eval_bits(read low, node(parsed, lo_id).span)
    let (scalar, high_bits) = try super.eval_values.eval_bits(read high, node(parsed, hi_id).span)
    let low_open = if let EvalValue.OpenInt(_) = low { true } else { false }
    let open = if let EvalValue.OpenInt(_) = high { true } else { false }
    let scalar = if open && !low_open { low_scalar } else if open { Scalar.I32 } else { scalar }
    if scalar.integer_width() == 0u32 && !scalar.is(Scalar.Char) { throw CheckError(CheckPhase.Type, iterable.span, "range bounds must be integers") }
    let operation = try operator_span(parsed, iterable)
    let inclusive = read bytes[operation.begin as usize..operation.end as usize] == b"..="
    var cursor = low_bits
    if !open && !low_scalar.is(scalar) && !low_open {
        throw CheckError(CheckPhase.Type, iterable.span, "scalar type does not match")
    }
    loop {
        let active = if scalar.is_signed() {
            let current = signed_number(scalar, cursor)
            let end = signed_number(scalar, high_bits)
            current < end || (inclusive && current == end)
        } else { cursor < high_bits || (inclusive && cursor == high_bits) }
        if !active { break }
        if state.steps == 0usize { throw CheckError(CheckPhase.Limit, iterable.span, "constant evaluation exceeded the step budget") }
        state.steps -= 1usize
        let mark = env.len()
        let value = EvalValue.Bits(scalar, cursor)
        if !(try match_eval_pattern(sources, source, module_index, pat_id, read value, mut env)) {
            throw CheckError(CheckPhase.Constant, for_span, "refutable pattern in for loop")
        }
        let _ = try eval_node(sources, declarations, bodies, mut state, const_index, module_index, body_id, mut env, mut returning, depth)
        env.truncate(mark)
        if returning.len() == 3usize {
            returning.clear()
            return EvalValue.Unit
        }
        if returning.len() == 4usize { returning.clear() }
        if !returning.is_empty() { break }
        if cursor == high_bits { break }
        if scalar.is(Scalar.Char) {
            cursor = if cursor == 0xd7ffu128 { 0xe000u128 } else { cursor + 1u128 }
        } else { cursor = cursor.wrapping_add(1u128) & scalar.integer_mask() }
    }
    EvalValue.Unit
}

pub parent fn eval_if(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let item = node(parsed, id)
    let mark = env.len()
    let cond_id = child(parsed, item, 0u32)
    let matched = try eval_condition(sources, declarations, bodies, mut state,
        const_index, module_index, cond_id, mut env, mut returning, depth)
    if !returning.is_empty() { env.truncate(mark); return EvalValue.Unit }
    let result = if matched {
        try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
    } else if item.children.end - item.children.begin == 3u32 {
        try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, item, 2u32), mut env, mut returning, depth)
    } else { EvalValue.Unit }
    env.truncate(mark)
    result
}

fn eval_condition(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): bool throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let cond_node = node(parsed, id)
    let mark = env.len()
    if cond_node.kind.is(NodeKind.Conditions) {
        for ci in cond_node.children.begin..cond_node.children.end {
            let cid = parsed.children[ci as usize]
            if !(try eval_condition(sources, declarations, bodies, mut state,
                const_index, module_index, cid, mut env, mut returning, depth)) {
                env.truncate(mark)
                return false
            }
        }
        return true
    }
    if cond_node.kind.is(NodeKind.Condition) {
        let subj = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, child(parsed, cond_node, 1u32), mut env, mut returning, depth)
        if !returning.is_empty() { env.truncate(mark); return false }
        let matched = try match_eval_pattern(sources, source, module_index, child(parsed, cond_node, 0u32), read subj, mut env)
        if !matched { env.truncate(mark) }
        return matched
    }
    let cv = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, id, mut env, mut returning, depth)
    if !returning.is_empty() { env.truncate(mark); return false }
    let (_, bits) = try eval_bits(read cv, cond_node.span)
    bits != 0u128
}

pub parent fn eval_match(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let subj = try eval_node(sources, declarations, bodies, mut state,
        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    for ai in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[ai as usize])
        if !arm.kind.is(NodeKind.Arm) { continue }
        let mark = env.len()
        if try match_eval_pattern(sources, source, module_index, child(parsed, arm, 0u32), read subj, mut env) {
            let count = arm.children.end - arm.children.begin
            var guard_ok = true
            if count == 3u32 {
                let guard = node(parsed, child(parsed, arm, 1u32))
                let guard_id = if guard.kind.is(NodeKind.Guard) { child(parsed, guard, 0u32) } else { child(parsed, arm, 1u32) }
                let gv = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, guard_id, mut env, mut returning, depth)
                if !returning.is_empty() { env.truncate(mark); return EvalValue.Unit }
                let (_, gb) = try eval_bits(read gv, guard.span)
                guard_ok = gb != 0u128
            }
            if guard_ok {
                let body_id = child(parsed, arm, count - 1u32)
                let res = try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, body_id, mut env, mut returning, depth)
                env.truncate(mark)
                return res
            }
        }
        env.truncate(mark)
    }
    throw CheckError(CheckPhase.Constant, item.span, "non-exhaustive constant match")
}

pub parent fn extract_type_arg_names(read bytes: [u8], read parsed: Parsed, callee: SyntaxNode): List<List<u8>> {
    var result = List<List<u8>>()
    if !callee.kind.is(NodeKind.GenericApply) || callee.children.end - callee.children.begin < 2u32 { return result }
    let tlist = node(parsed, child(parsed, callee, 1u32))
    for ti in tlist.children.begin..tlist.children.end {
        let targ = node(parsed, parsed.children[ti as usize])
        let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end > targ.children.begin {
            node(parsed, child(parsed, targ, 0u32))
        } else { targ }
        result.push(bytes[inner.span.begin as usize..inner.span.end as usize].to_vec())
    }
    result
}

pub parent fn resolve_type_env(read type_env: List<(List<u8>, List<u8>)>, read name_bytes: [u8]): List<u8> {
    var i = type_env.len()
    while i > 0usize {
        i -= 1usize
        if type_env[i].0.as_slice() == name_bytes {
            return type_env[i].1.as_slice().to_vec()
        }
    }
    name_bytes.to_vec()
}
