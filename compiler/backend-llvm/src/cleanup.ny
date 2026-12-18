import alloc.hash_map.Set
import alloc.string.String
import alloc.vec.List
import nylon_foundation.Span
import nylon_ir.{ Function, FunctionId, Program, enumeration, product }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.target.hosted_target
import super.{ EmitError, append_data_type, append_definition, append_variant_type, append_format, append_function_result_type, append_native_parameters, append_product_type, append_store_type, enum_scalar_storage, enum_tag, foreign_boundary, invalid_ir, is_never_type, is_unit_type, llvm_type, lookup_function }
import super.calls.c_indirect_aggregate

fn append_frame_type(mut out: String, id: FunctionId): Unit {
    let owner = id.module_index
    let index = id.index
    append_format(mut out, f"%nylon.frame.{owner}.{index}")
}

pub parent fn append_drop_address(mut out: String, read program: Program, ty: DataType, guarded: bool): Unit {
    let (owner, index, family) = if let present((id, place_access)) = program.types.product_place(ty), let PointerAccess.Mut = place_access { (id.module_index, id.index, "product") } else if let present(id) = program.types.product_of(ty) { (id.module_index, id.index, "product") } else if let present((id, _)) = program.types.region_product_of(ty) { (id.module_index, id.index, "product") } else if let present(id) = program.types.enumeration_of(ty) { (id.module_index, id.index, "enum") } else {
        let id = ty.id()
        (0usize, id.index as usize, "store")
    }
    if guarded { append_format(mut out, f"@nylon.drop.live.{family}.{owner}.{index}") }
    else { append_format(mut out, f"@nylon.drop.{family}.{owner}.{index}") }
}

pub parent fn append_root_addresses(mut out: String, id: FunctionId, read function: Function): Unit {
    for root in 0usize..function.owned.len() {
        append_format(mut out, f"  %root{root} = getelementptr ")
        append_frame_type(mut out, id)
        append_format(mut out, f", ptr %frame, i32 0, i32 {root}, i32 0\n  %live{root} = getelementptr ")
        append_frame_type(mut out, id)
        append_format(mut out, f", ptr %frame, i32 0, i32 {root}, i32 1\n")
    }
}

fn append_tagged_drop_address(mut out: String, id: FunctionId, root: usize): Unit {
    let owner = id.module_index
    let index = id.index
    append_format(mut out, f"@nylon.drop.live.tagged.{owner}.{index}.{root}")
}

pub parent fn append_optional_drop(mut out: String, read program: Program, payload: nylon_types.CopyPayload, field: usize): Unit {
    if !nylon_ir.is_owned(program, program.types.copy_value_type(payload)) {
        out.push_str("  br label %done\n")
        return
    }
    append_format(mut out, f"  %tag.{field} = load i32, ptr ")
    if field == 0usize { out.push_str("%object") } else { append_format(mut out, f"%payload.{field}") }
    append_format(mut out, f"\n  %present.{field} = icmp eq i32 %tag.{field}, 1\n  br i1 %present.{field}, label %drop.{field}, label %done\ndrop.{field}:\n  %member.{field} = getelementptr ")
    append_data_type(mut out, program, program.types.find_optional_data(payload).or_panic())
    out.push_str(", ptr ")
    if field == 0usize { out.push_str("%object") } else { append_format(mut out, f"%payload.{field}") }
    out.push_str(", i32 0, i32 1\n  call void ")
    append_drop_address(mut out, program, program.types.copy_value_type(payload), false)
    append_format(mut out, f"(ptr %member.{field}, i32 %unwinding)\n  br label %done\n")
}

fn append_outcome_drop(mut out: String, read program: Program, outcome: nylon_types.OutcomeType): Unit {
    out.push_str("  %failed = load i1, ptr %object\n")
    let ok = program.types.effect_value_type(outcome.ok)
    let err = program.types.effect_value_type(outcome.err)
    let drop_ok = nylon_ir.is_owned(program, ok)
    let drop_err = nylon_ir.is_owned(program, err)
    let ok_label = if drop_ok { "success" } else { "done" }
    let err_label = if drop_err { "failure" } else { "done" }
    append_format(mut out, f"  br i1 %failed, label %{err_label}, label %{ok_label}\n")
    for arm in 0usize..2usize {
        if !(if arm == 0usize { drop_ok } else { drop_err }) { continue }
        let arm_label = if arm == 0usize { ok_label } else { err_label }
        let field = arm + 1usize
        append_format(mut out, f"{arm_label}:\n  %payload.{field} = getelementptr ")
        append_data_type(mut out, program, program.types.find_outcome_data(outcome).or_panic())
        append_format(mut out, f", ptr %object, i32 0, i32 {field}\n")
        let payload = if arm == 0usize { ok } else { err }
        if let present(inner) = program.types.optional_payload_of(payload) { append_optional_drop(mut out, program, inner, field) }
        else {
            out.push_str("  call void ")
            append_drop_address(mut out, program, payload, false)
            append_format(mut out, f"(ptr %payload.{field}, i32 %unwinding)\n  br label %done\n")
        }
    }
}

pub parent fn append_outcome_drop_helper(mut out: String, read program: Program, outcome: nylon_types.OutcomeType): Unit {
    let (ok_t, ok_a, ok_b) = outcome.ok.identity_key()
    let (err_t, err_a, err_b) = outcome.err.identity_key()
    append_format(mut out, f"define internal void @nylon.drop.outcome.{ok_t}.{ok_a}.{ok_b}.{err_t}.{err_a}.{err_b}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
    append_outcome_drop(mut out, program, outcome)
    out.push_str("done:\n  ret void\n}\n\n")
}

fn append_tagged_root_drop(mut out: String, read program: Program, id: FunctionId, root: usize, ty: DataType, span: Span): Unit throws EmitError {
    out.push_str("define internal void ")
    append_tagged_drop_address(mut out, id, root)
    out.push_str("(ptr %object, ptr %live, i32 %unwinding) uwtable {\nentry:\n")
    out.push_str("  %active = load i1, ptr %live\n  br i1 %active, label %dispatch, label %done\ndispatch:\n  store i1 false, ptr %live\n")
    if let present(payload) = program.types.optional_payload_of(ty) { append_optional_drop(mut out, program, payload, 0usize) }
    else if let present(outcome) = program.types.outcome_of(ty) { append_outcome_drop(mut out, program, outcome) }
    else { throw invalid_ir(span) }
    out.push_str("done:\n  ret void\n}\n\n")
}

pub parent fn append_root_drop(mut out: String, read program: Program, id: FunctionId, ty: DataType, root: usize, unwinding: bool): Unit {
    if !nylon_ir.is_owned(program, ty) {
        append_format(mut out, f"  store i1 false, ptr %live{root}\n")
        return
    }
    out.push_str("  call void ")
    if program.types.outcome_of(ty).is_present() || program.types.optional_payload_of(ty).is_present() { append_tagged_drop_address(mut out, id, root) }
    else { append_drop_address(mut out, program, ty, true) }
    let mode = unwinding as u32
    append_format(mut out, f"(ptr %root{root}, ptr %live{root}, i32 {mode})\n")
}

pub parent fn append_cell_replace(mut out: String, read program: Program, id: ProductId): Unit {
    let owner = id.module_index
    let index = id.index
    let optional = program.types.find_optional_data(nylon_types.CopyPayload.Product(id)).or_panic()
    append_format(mut out, f"define internal void @nylon.cell.replace.{owner}.{index}(ptr %dst, ptr %src, ptr %live) uwtable {{\nentry:\n")
    out.push_str("  %ctx = alloca { ptr, ptr, ptr, i1 }\n  store ptr %dst, ptr %ctx\n")
    out.push_str("  %source = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 1\n  store ptr %src, ptr %source\n")
    out.push_str("  %flag = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 2\n  store ptr %live, ptr %flag\n")
    out.push_str("  %old = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 3\n")
    out.push_str("  %tag = load i32, ptr %dst\n  %active = icmp eq i32 %tag, 1\n  store i1 %active, ptr %old\n")
    append_format(mut out, f"  call void @nylon_rt_replace(ptr %ctx, ptr @nylon.cell.drop.{owner}.{index}, ptr @nylon.cell.install.{owner}.{index})\n  ret void\n}}\n\n")

    append_format(mut out, f"define internal void @nylon.cell.drop.{owner}.{index}(ptr %ctx, i32 %unwinding) uwtable {{\nentry:\n")
    out.push_str("  %old = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 3\n")
    out.push_str("  %active = load i1, ptr %old\n  br i1 %active, label %drop, label %done\ndrop:\n")
    out.push_str("  store i1 false, ptr %old\n  %dst = load ptr, ptr %ctx\n  %payload = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %dst, i32 0, i32 1\n  call void ")
    append_drop_address(mut out, program, program.types.product_data(id), false)
    out.push_str("(ptr %payload, i32 %unwinding)\n  br label %done\ndone:\n  ret void\n}\n\n")

    append_format(mut out, f"define internal void @nylon.cell.install.{owner}.{index}(ptr %ctx) nounwind {{\nentry:\n")
    out.push_str("  %dst = load ptr, ptr %ctx\n  %source = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 1\n")
    out.push_str("  %src = load ptr, ptr %source\n  %tag = load i32, ptr %src\n  %active = icmp eq i32 %tag, 1\n")
    out.push_str("  br i1 %active, label %move, label %publish\nmove:\n  %from = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %src, i32 0, i32 1\n  %into = getelementptr ")
    append_data_type(mut out, program, optional)
    out.push_str(", ptr %dst, i32 0, i32 1\n  %payload = load ")
    append_product_type(mut out, id)
    out.push_str(", ptr %from\n  store ")
    append_product_type(mut out, id)
    out.push_str(" %payload, ptr %into\n  br label %publish\npublish:\n  store i32 %tag, ptr %dst\n")
    out.push_str("  %flag = getelementptr { ptr, ptr, ptr, i1 }, ptr %ctx, i32 0, i32 2\n")
    out.push_str("  %live = load ptr, ptr %flag\n  store i1 false, ptr %live\n  ret void\n}\n\n")
}

pub parent fn variadic_cursor_root(read function: Function): usize? {
    if function.owned.is_empty() || function.blocks.is_empty() { return none }
    let present(symbol) = function.c_symbol.as_view() else { return none }
    if !symbol.variadic { return none }
    let entry = read function.blocks[0usize]
    for instruction in entry.instructions.as_slice() {
        if let nylon_ir.Operation.Ext(ext) = instruction.operation, ext.kind == 50u8,
            ext.a >= entry.parameters.len(), ext.a - entry.parameters.len() < entry.instructions.len(),
            let nylon_ir.Operation.BorrowOwned(root, _) = entry.instructions[ext.a - entry.parameters.len()].operation {
            return present(root)
        }
    }
    none
}

pub parent fn append_owned_wrapper(mut out: String, read program: Program, id: FunctionId, read function: Function): Unit throws EmitError {
    let owner = id.module_index
    let index = id.index
    for root in 0usize..function.owned.len() {
        let ty = function.owned[root].value_type
        if nylon_ir.is_owned(program, ty),
            program.types.outcome_of(ty).is_present() || program.types.optional_payload_of(ty).is_present() {
            try append_tagged_root_drop(mut out, program, id, root, ty, function.span)
        }
    }
    append_frame_type(mut out, id)
    out.push_str(" = type { ")
    for root in 0usize..function.owned.len() {
        if root != 0usize { out.push_str(", ") }
        out.push_str("{ ")
        append_data_type(mut out, program, function.owned[root].value_type)
        out.push_str(", i1 }")
    }
    out.push_str(" }\n")
    append_definition(mut out, program, id, function, false)
    out.push_str(") uwtable")
    if foreign_boundary(function) { out.push_str(" nounwind") }
    let personality = hosted_target().personality
    append_format(mut out, f" personality ptr @{personality} {{\nentry:\n  %frame = alloca ")
    append_frame_type(mut out, id)
    out.push_str("\n")
    for parameter in 0usize..function.parameters.len() {
        let ty = function.parameters[parameter]
        if function.c_symbol.is_none() || c_indirect_aggregate(program, ty).is_none() { continue }
        append_format(mut out, f"  %p{parameter} = load ")
        append_data_type(mut out, program, ty)
        append_format(mut out, f", ptr %p{parameter}.val\n")
    }
    append_root_addresses(mut out, id, function)
    for root in 0usize..function.owned.len() {
        let descriptor = function.owned[root]
        if let present(parameter) = descriptor.parameter {
            out.push_str("  store ")
            append_data_type(mut out, program, descriptor.value_type)
            append_format(mut out, f" %p{parameter}")
            if program.types.array_of(descriptor.value_type).is_present() { out.push_str(".val") }
            append_format(mut out, f", ptr %root{root}\n  store i1 true, ptr %live{root}\n")
        } else { append_format(mut out, f"  store i1 false, ptr %live{root}\n") }
    }
    if let present(root) = variadic_cursor_root(function) {
        append_format(mut out, f"  call void @llvm.va_start.p0(ptr %root{root})\n  store i1 true, ptr %live{root}\n")
    }
    let never = is_never_type(function.result) && function.error.is_none()
    let returns_value = ((!is_unit_type(function.result) && !never) || function.error.is_present()) &&
        function.constructed_result(program.types).is_none()
    if returns_value { out.push_str("  %result = invoke ") } else { out.push_str("  invoke ") }
    append_function_result_type(mut out, program, function)
    append_format(mut out, f" @nylon.body.{owner}.{index}(")
    if !append_native_parameters(mut out, program, function) { out.push_str(", ") }
    out.push_str("ptr %frame) to label %done unwind label %unwind\ndone:\n")
    if let present(_) = c_indirect_aggregate(program, function.result), function.c_symbol.is_present() {
        out.push_str("  store ")
        append_data_type(mut out, program, function.result)
        out.push_str(" %result, ptr %result.slot\n  ret void")
    } else if never { out.push_str("  unreachable") } else {
        out.push_str("  ret ")
        append_function_result_type(mut out, program, function)
        if returns_value { out.push_str(" %result") }
    }
    out.push_str("\nunwind:\n  %exception = landingpad { ptr, i32 } cleanup\n  call void @nylon_rt_unwind_begin()\n")
    var root = function.owned.len()
    while root > 0usize {
        root -= 1usize
        append_root_drop(mut out, program, id, function.owned[root].value_type, root, true)
    }
    out.push_str("  call void @nylon_rt_unwind_end()\n")
    if foreign_boundary(function) { out.push_str("  call void @nylon_rt_unwind_failed()\n  unreachable\n}\n\n") }
    else { out.push_str("  resume { ptr, i32 } %exception\n}\n\n") }
}

fn append_guarded_drop(mut out: String, read program: Program, ty: DataType): Unit {
    out.push_str("define internal void ")
    append_drop_address(mut out, program, ty, true)
    out.push_str("(ptr %object, ptr %live, i32 %unwinding) uwtable {\nentry:\n  %active = load i1, ptr %live\n")
    out.push_str("  br i1 %active, label %drop, label %done\ndrop:\n  store i1 false, ptr %live\n  call void ")
    append_drop_address(mut out, program, ty, false)
    out.push_str("(ptr %object, i32 %unwinding)\n  br label %done\ndone:\n  ret void\n}\n\n")
}

pub parent fn append_product_drop(mut out: String, read program: Program, id: ProductId, read item: nylon_ir.Product): Unit {
    let owner = id.module_index
    let index = id.index
    var fields = List<(usize, DataType)>()
    for member in 0usize..item.fields.len() {
        let value = item.fields[member]
        if nylon_ir.is_owned(program, value) { fields.push((member, value)) }
    }
    for (field, child) in fields.as_slice() {
        if let present(outcome) = program.types.outcome_of(child) {
            append_format(mut out, f"define internal void @nylon.drop.product.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
            append_outcome_drop(mut out, program, outcome)
            out.push_str("done:\n  ret void\n}\n\n")
        } else if let present(payload) = program.types.optional_payload_of(child) {
            append_format(mut out, f"define internal void @nylon.drop.product.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
            append_optional_drop(mut out, program, payload, 0usize)
            out.push_str("done:\n  ret void\n}\n\n")
        }
    }
    append_guarded_drop(mut out, program, program.types.product_data(id))
    out.push_str("define internal void ")
    append_drop_address(mut out, program, program.types.product_data(id), false)
    out.push_str("(ptr %object, i32 %unwinding) uwtable {\nentry:\n")
    if fields.is_empty() && item.destructor.is_none() {
        out.push_str("  ret void\n}\n\n")
        return
    }
    out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
    out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
    append_format(mut out, f"  call void @nylon_rt_cleanup(ptr %context, ptr @nylon.drop.steps.{owner}.{index}, i32 %unwinding)\n")
    out.push_str("  ret void\n}\n\n")
    append_format(mut out, f"define internal void @nylon.drop.steps.{owner}.{index}(ptr %context, i32 %unwinding) uwtable ")
    out.push_str("{\nentry:\n  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
    out.push_str("  %next = load i32, ptr %state\n  switch i32 %next, label %done [\n")
    let first = item.destructor.is_present() as usize
    let count = fields.len() + first
    for step in 0usize..count { append_format(mut out, f"    i32 {step}, label %drop{step}\n") }
    out.push_str("  ]\n")
    for step in 0usize..count {
        let next = step + 1usize
        append_format(mut out, f"drop{step}:\n  store i32 {next}, ptr %state\n")
        if step < first {
            if let present(destructor) = item.destructor, let present(destructor_fn) = lookup_function(program, destructor) {
                let module_index = destructor.module_index
                let function_index = destructor.index
                if !destructor_fn.blocks.is_empty() {
                    append_format(mut out, f"  call void @nylon.{module_index}.{function_index}(ptr %object)\n")
                }
            }
        } else {
            let (field, child) = fields[step - first]
            out.push_str("  %field")
            append_format(mut out, f"{field} = getelementptr ")
            append_product_type(mut out, id)
            append_format(mut out, f", ptr %object, i32 0, i32 {field}\n  call void ")
            if program.types.outcome_of(child).is_present() || program.types.optional_payload_of(child).is_present() {
                append_format(mut out, f"@nylon.drop.product.field.{owner}.{index}.{field}")
            } else { append_drop_address(mut out, program, child, false) }
            append_format(mut out, f"(ptr %field{field}, i32 %unwinding)\n")
        }
        if next < count { append_format(mut out, f"  br label %drop{next}\n") }
        else { out.push_str("  br label %done\n") }
    }
    out.push_str("done:\n  ret void\n}\n\n")
}

pub parent fn append_enum_drop(mut out: String, read program: Program, id: EnumId, span: Span): Unit throws EmitError {
    let owner = id.module_index
    let index = id.index
    let ty = program.types.enumeration_data(id)
    let present(item) = enumeration(program, id) else { throw invalid_ir(span) }
    let tag = llvm_type(enum_tag(program, id))
    for ordinal in 0usize..item.variants.len() {
        let variant = read item.variants[ordinal]
        for offset in 0usize..variant.types.len() {
            let child = variant.types[offset]
            if !nylon_ir.is_owned(program, child) { continue }
            let field = variant.first + offset
            if let present(outcome) = program.types.outcome_of(child) {
                append_format(mut out, f"define internal void @nylon.drop.enum.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                append_outcome_drop(mut out, program, outcome)
                out.push_str("done:\n  ret void\n}\n\n")
            } else if let present(payload) = program.types.optional_payload_of(child) {
                append_format(mut out, f"define internal void @nylon.drop.enum.field.{owner}.{index}.{field}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                append_optional_drop(mut out, program, payload, 0usize)
                out.push_str("done:\n  ret void\n}\n\n")
            }
        }
    }
    append_guarded_drop(mut out, program, ty)
    out.push_str("define internal void ")
    append_drop_address(mut out, program, ty, false)
    out.push_str("(ptr %object, i32 %unwinding) uwtable {\nentry:\n")
    if item.variants.is_empty() || enum_scalar_storage(program, id) {
        out.push_str("  ret void\n}\n\n")
        return
    }
    out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
    out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
    append_format(mut out, f"  call void @nylon_rt_cleanup(ptr %context, ptr @nylon.drop.enum.steps.{owner}.{index}, i32 %unwinding)\n")
    out.push_str("  ret void\n}\n\n")
    append_format(mut out, f"define internal void @nylon.drop.enum.steps.{owner}.{index}(ptr %context, i32 %unwinding) uwtable ")
    out.push_str("{\nentry:\n  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
    append_format(mut out, f"  %next = load i32, ptr %state\n  %tag = load {tag}, ptr %object\n  switch {tag} %tag, label %done [\n")
    var active = List<usize>()
    for ordinal in 0usize..item.variants.len() {
        for ty in item.variants[ordinal].types.as_slice() {
            if nylon_ir.is_owned(program, ty) {
                let variant = ordinal
                active.push(variant)
                let bits = program.types.enum_discriminant(id, ordinal)
                append_format(mut out, f"    {tag} {bits}, label %variant{ordinal}\n")
                break
            }
        }
    }
    out.push_str("  ]\n")
    for ordinal in active.as_slice() {
        let variant = read item.variants[ordinal]
        var fields = List<usize>()
        for offset in 0usize..variant.types.len() {
            if nylon_ir.is_owned(program, variant.types[offset]) { fields.push(offset) }
        }
        append_format(mut out, f"variant{ordinal}:\n  switch i32 %next, label %done [\n")
        for step in 0usize..fields.len() { append_format(mut out, f"    i32 {step}, label %drop{ordinal}.{step}\n") }
        out.push_str("  ]\n")
        for step in 0usize..fields.len() {
            let next = step + 1usize
            let offset = fields[step]
            let field = variant.first + offset
            let member = offset + 2usize
            append_format(mut out, f"drop{ordinal}.{step}:\n  store i32 {next}, ptr %state\n  %field{field} = getelementptr ")
            append_variant_type(mut out, id, ordinal)
            append_format(mut out, f", ptr %object, i32 0, i32 {member}\n  call void ")
            let child = variant.types[offset]
            if program.types.outcome_of(child).is_present() || program.types.optional_payload_of(child).is_present() {
                append_format(mut out, f"@nylon.drop.enum.field.{owner}.{index}.{field}")
            } else { append_drop_address(mut out, program, child, false) }
            append_format(mut out, f"(ptr %field{field}, i32 %unwinding)\n")
            if next < fields.len() { append_format(mut out, f"  br label %drop{ordinal}.{next}\n") }
            else { out.push_str("  br label %done\n") }
        }
    }
    out.push_str("done:\n  ret void\n}\n\n")
}

fn collect_store_type_id(read program: Program, id: nylon_types.TypeId, mut seen: Set<u32>, mut list: List<nylon_types.TypeId>): Unit {
    let ty = DataType.Store(id)
    if !program.types.contains(id) || !nylon_ir.is_owned(program, ty) { return }
    if program.types.product_of(ty).is_present() || program.types.region_product_of(ty).is_present() ||
        program.types.enumeration_of(ty).is_present() { return }
    { let idx = id.index; if !seen.insert(idx) { return } }
    { let copied = id; list.push(copied) }
    if let present(outcome) = program.types.outcome_of(ty) {
        collect_store_drops(program, program.types.effect_value_type(outcome.ok), mut seen, mut list)
        collect_store_drops(program, program.types.effect_value_type(outcome.err), mut seen, mut list)
        return
    }
    if let present(payload) = program.types.optional_payload_of(ty) {
        collect_store_drops(program, program.types.copy_value_type(payload), mut seen, mut list)
        return
    }
    if !program.types.is_product(id) { return }
    let record = program.types.product(id)
    match record.kind {
        nylon_types.store.records.AggregateKind.Opaque => {
            if !record.fields.is_empty() {
                collect_store_drops(program, DataType.Store(record.fields[0usize].ty), mut seen, mut list)
            }
        },
        nylon_types.store.records.AggregateKind.Uninit | nylon_types.store.records.AggregateKind.ManualDrop | nylon_types.store.records.AggregateKind.Atomic | nylon_types.store.records.AggregateKind.VarArgs | nylon_types.store.records.AggregateKind.Coroutine => {},
        nylon_types.store.records.AggregateKind.Array => {
            if !record.components.is_empty() {
                collect_store_drops(program, DataType.Store(record.components[0usize]), mut seen, mut list)
            }
        },
        nylon_types.store.records.AggregateKind.Optional => {
            if let present(payload) = program.types.optional_payload(id) {
                collect_store_drops(program, DataType.Store(payload), mut seen, mut list)
            }
        },
        nylon_types.store.records.AggregateKind.Outcome => {
            if let present((ok, err)) = program.types.outcome_parts(id) {
                collect_store_drops(program, DataType.Store(ok), mut seen, mut list)
                collect_store_drops(program, DataType.Store(err), mut seen, mut list)
            }
        },
        nylon_types.store.records.AggregateKind.Enumeration => {
            for variant in record.variants.as_slice() {
                for fidx in variant.fields.as_slice() {
                    let pos = fidx as usize
                    if pos < record.fields.len() {
                        collect_store_drops(program, DataType.Store(record.fields[pos].ty), mut seen, mut list)
                    }
                }
            }
        },
        _ => {
            if !record.layout.union_type {
                for field in record.fields.as_slice() {
                    collect_store_drops(program, DataType.Store(field.ty), mut seen, mut list)
                }
            }
        }
    }
}

pub parent fn collect_store_drops(read program: Program, ty: DataType, mut seen: Set<u32>, mut list: List<nylon_types.TypeId>): Unit {
    if program.types.product_of(ty).is_present() || program.types.region_product_of(ty).is_present() ||
        program.types.enumeration_of(ty).is_present() { return }
    if let present((_, PointerAccess.Mut)) = program.types.product_place(ty) { return }
    let id = ty.id()
    collect_store_type_id(program, id, mut seen, mut list)
}

fn append_numeric_discriminant(mut out: String, read lit: nylon_types.store.records.NumericLiteral): Unit {
    if lit.negative { out.push('-') }
    if lit.high == 0u64 {
        let low = lit.low
        append_format(mut out, f"{low}")
    } else {
        let full = ((lit.high as u128) << 64u128) | (lit.low as u128)
        append_format(mut out, f"{full}")
    }
}

pub parent fn append_store_drop(mut out: String, read program: Program, id: nylon_types.TypeId, span: Span): Unit throws EmitError {
    let idx = id.index
    let ty = DataType.Store(id)
    append_guarded_drop(mut out, program, ty)
    out.push_str("define internal void ")
    append_drop_address(mut out, program, ty, false)
    out.push_str("(ptr %object, i32 %unwinding) uwtable {\nentry:\n")
    if let present(outcome) = program.types.outcome_of(ty) {
        append_outcome_drop(mut out, program, outcome)
        out.push_str("done:\n  ret void\n}\n\n")
        return
    }
    if let present(payload) = program.types.optional_payload_of(ty) {
        append_optional_drop(mut out, program, payload, 0usize)
        out.push_str("done:\n  ret void\n}\n\n")
        return
    }
    if !program.types.contains(id) || !program.types.is_product(id) {
        out.push_str("  ret void\n}\n\n")
        return
    }
    let record = program.types.product(id)
    if let nylon_types.store.records.AggregateKind.Opaque = record.kind {
        if !record.fields.is_empty(), nylon_ir.is_owned(program, DataType.Store(record.fields[0usize].ty)) {
            let inner = record.fields[0usize].ty
            out.push_str("  call void ")
            append_drop_address(mut out, program, DataType.Store(inner), false)
            out.push_str("(ptr %object, i32 %unwinding)\n")
        }
        out.push_str("  ret void\n}\n\n")
        return
    }
    match record.native_cleanup {
        nylon_types.store.records.NativeCleanup.VaListEnd => {
            out.push_str("  call void @llvm.va_end.p0(ptr %object)\n  ret void\n}\n\n")
            return
        },
        nylon_types.store.records.NativeCleanup.RefRelease => {
            out.push_str("  %cell = load ptr, ptr %object\n  %count = load i64, ptr %cell\n  %next = sub i64 %count, 1\n  store i64 %next, ptr %cell\n  ret void\n}\n\n")
            return
        },
        nylon_types.store.records.NativeCleanup.RefMutRelease => {
            out.push_str("  %cell = load ptr, ptr %object\n  store i64 0, ptr %cell\n  ret void\n}\n\n")
            return
        },
        nylon_types.store.records.NativeCleanup.None => {}
    }
    match record.kind {
        nylon_types.store.records.AggregateKind.VarArgs => {
            out.push_str("  call void @llvm.va_end.p0(ptr %object)\n  ret void\n}\n\n")
            return
        },
        nylon_types.store.records.AggregateKind.Uninit | nylon_types.store.records.AggregateKind.ManualDrop | nylon_types.store.records.AggregateKind.Atomic => {
            out.push_str("  ret void\n}\n\n")
            return
        },
        _ => {}
    }
    let present(stored) = nylon_types.store.layout.object_layout(program.types, id) else {
        throw invalid_ir(span)
    }
    if let nylon_types.store.records.AggregateKind.Array = record.kind {
        if !record.components.is_empty(), let present(count) = program.types.array_length(id), count > 0u64,
            nylon_ir.is_owned(program, DataType.Store(record.components[0usize])) {
            let elem = record.components[0usize]
            let present(el) = nylon_types.store.layout.object_layout(program.types, elem) else {
                throw invalid_ir(span)
            }
            let align = if el.alignment == 0u64 { 1u64 } else { el.alignment }
            let stride = ((el.size + align - 1u64) / align) * align
            out.push_str("  %context = alloca { ptr, i64 }\n  store ptr %object, ptr %context\n")
            out.push_str("  %state = getelementptr { ptr, i64 }, ptr %context, i32 0, i32 1\n  store i64 0, ptr %state\n")
            append_format(mut out, f"  call void @nylon_rt_cleanup(ptr %context, ptr @nylon.drop.store.steps.0.{idx}, i32 %unwinding)\n  ret void\n}}\n\n")
            append_format(mut out, f"define internal void @nylon.drop.store.steps.0.{idx}(ptr %context, i32 %unwinding) uwtable {{\nentry:\n")
            out.push_str("  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i64 }, ptr %context, i32 0, i32 1\n  br label %loop\nloop:\n")
            append_format(mut out, f"  %cur = load i64, ptr %state\n  %more = icmp ult i64 %cur, {count}\n  br i1 %more, label %step, label %done\nstep:\n")
            append_format(mut out, f"  %next = add i64 %cur, 1\n  store i64 %next, ptr %state\n  %off = mul i64 %cur, {stride}\n  %elem = getelementptr i8, ptr %object, i64 %off\n  call void ")
            append_drop_address(mut out, program, DataType.Store(elem), false)
            out.push_str("(ptr %elem, i32 %unwinding)\n  br label %loop\ndone:\n  ret void\n}\n\n")
            return
        }
        out.push_str("  ret void\n}\n\n")
        return
    }
    if let nylon_types.store.records.AggregateKind.Optional = record.kind {
        if let present(payload) = program.types.optional_payload(id), nylon_ir.is_owned(program, DataType.Store(payload)), stored.fields.len() >= 2usize {
            let offset = stored.fields[1usize]
            out.push_str("  %tag = load i32, ptr %object\n  %present = icmp eq i32 %tag, 1\n  br i1 %present, label %drop, label %done\ndrop:\n")
            append_format(mut out, f"  %payload = getelementptr i8, ptr %object, i64 {offset}\n  call void ")
            append_drop_address(mut out, program, DataType.Store(payload), false)
            out.push_str("(ptr %payload, i32 %unwinding)\n  br label %done\ndone:\n  ret void\n}\n\n")
            return
        }
        out.push_str("  ret void\n}\n\n")
        return
    }
    if let nylon_types.store.records.AggregateKind.Outcome = record.kind {
        if let present((ok, err)) = program.types.outcome_parts(id), stored.fields.len() >= 3usize {
            let drop_ok = nylon_ir.is_owned(program, DataType.Store(ok))
            let drop_err = nylon_ir.is_owned(program, DataType.Store(err))
            if drop_ok || drop_err {
                out.push_str("  %tag = load i32, ptr %object\n  switch i32 %tag, label %done [\n")
                if drop_ok { out.push_str("    i32 0, label %ok\n") }
                if drop_err { out.push_str("    i32 1, label %err\n") }
                out.push_str("  ]\n")
                if drop_ok {
                    let ok_off = stored.fields[1usize]
                    append_format(mut out, f"ok:\n  %okp = getelementptr i8, ptr %object, i64 {ok_off}\n  call void ")
                    append_drop_address(mut out, program, DataType.Store(ok), false)
                    out.push_str("(ptr %okp, i32 %unwinding)\n  br label %done\n")
                }
                if drop_err {
                    let err_off = stored.fields[2usize]
                    append_format(mut out, f"err:\n  %errp = getelementptr i8, ptr %object, i64 {err_off}\n  call void ")
                    append_drop_address(mut out, program, DataType.Store(err), false)
                    out.push_str("(ptr %errp, i32 %unwinding)\n  br label %done\n")
                }
                out.push_str("done:\n  ret void\n}\n\n")
                return
            }
        }
        out.push_str("  ret void\n}\n\n")
        return
    }
    if let nylon_types.store.records.AggregateKind.Enumeration = record.kind {
        var active = List<usize>()
        for ordinal in 0usize..record.variants.len() {
            for fidx in record.variants[ordinal].fields.as_slice() {
                let pos = fidx as usize
                if pos < record.fields.len() && pos < stored.fields.len() && nylon_ir.is_owned(program, DataType.Store(record.fields[pos].ty)) {
                    active.push(ordinal)
                    break
                }
            }
        }
        if active.is_empty() {
            out.push_str("  ret void\n}\n\n")
            return
        }
        let tag_offset = if stored.fields.is_empty() { 0u64 } else { stored.fields[0usize] }
        out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
        out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
        append_format(mut out, f"  call void @nylon_rt_cleanup(ptr %context, ptr @nylon.drop.store.steps.0.{idx}, i32 %unwinding)\n  ret void\n}}\n\n")
        append_format(mut out, f"define internal void @nylon.drop.store.steps.0.{idx}(ptr %context, i32 %unwinding) uwtable {{\nentry:\n")
        out.push_str("  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
        append_format(mut out, f"  %next = load i32, ptr %state\n  %tagp = getelementptr i8, ptr %object, i64 {tag_offset}\n  %tag = load ")
        append_store_type(mut out, program, record.layout.tag)
        out.push_str(", ptr %tagp\n  switch ")
        append_store_type(mut out, program, record.layout.tag)
        out.push_str(" %tag, label %done [\n")
        for ordinal in active.as_slice() {
            out.push_str("    ")
            append_store_type(mut out, program, record.layout.tag)
            out.push_str(" ")
            if ordinal < record.layout.discriminants.len() {
                append_numeric_discriminant(mut out, record.layout.discriminants[ordinal])
            } else {
                append_format(mut out, f"{ordinal}")
            }
            append_format(mut out, f", label %variant{ordinal}\n")
        }
        out.push_str("  ]\n")
        for ordinal in active.as_slice() {
            var vfields = List<(u64, nylon_types.TypeId)>()
            for fidx in record.variants[ordinal].fields.as_slice() {
                let pos = fidx as usize
                if pos < record.fields.len() && pos < stored.fields.len() && nylon_ir.is_owned(program, DataType.Store(record.fields[pos].ty)) {
                    let off = stored.fields[pos]
                    let child = record.fields[pos].ty
                    vfields.push((off, child))
                }
            }
            append_format(mut out, f"variant{ordinal}:\n  switch i32 %next, label %done [\n")
            for step in 0usize..vfields.len() { append_format(mut out, f"    i32 {step}, label %drop{ordinal}.{step}\n") }
            out.push_str("  ]\n")
            for step in 0usize..vfields.len() {
                let next = step + 1usize
                let (off, child) = vfields[step]
                append_format(mut out, f"drop{ordinal}.{step}:\n  store i32 {next}, ptr %state\n  %field{ordinal}.{step} = getelementptr i8, ptr %object, i64 {off}\n  call void ")
                append_drop_address(mut out, program, DataType.Store(child), false)
                append_format(mut out, f"(ptr %field{ordinal}.{step}, i32 %unwinding)\n")
                if next < vfields.len() { append_format(mut out, f"  br label %drop{ordinal}.{next}\n") }
                else { out.push_str("  br label %done\n") }
            }
        }
        out.push_str("done:\n  ret void\n}\n\n")
        return
    }
    var fields = List<(u64, nylon_types.TypeId)>()
    if !record.layout.union_type {
        for pos in 0usize..record.fields.len() {
            if pos < stored.fields.len() && nylon_ir.is_owned(program, DataType.Store(record.fields[pos].ty)) {
                let off = stored.fields[pos]
                let child = record.fields[pos].ty
                fields.push((off, child))
            }
        }
    }
    if fields.is_empty() {
        out.push_str("  ret void\n}\n\n")
        return
    }
    out.push_str("  %context = alloca { ptr, i32 }\n  store ptr %object, ptr %context\n")
    out.push_str("  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n  store i32 0, ptr %state\n")
    append_format(mut out, f"  call void @nylon_rt_cleanup(ptr %context, ptr @nylon.drop.store.steps.0.{idx}, i32 %unwinding)\n  ret void\n}}\n\n")
    append_format(mut out, f"define internal void @nylon.drop.store.steps.0.{idx}(ptr %context, i32 %unwinding) uwtable {{\nentry:\n")
    out.push_str("  %object = load ptr, ptr %context\n  %state = getelementptr { ptr, i32 }, ptr %context, i32 0, i32 1\n")
    out.push_str("  %next = load i32, ptr %state\n  switch i32 %next, label %done [\n")
    for step in 0usize..fields.len() { append_format(mut out, f"    i32 {step}, label %drop{step}\n") }
    out.push_str("  ]\n")
    for step in 0usize..fields.len() {
        let next = step + 1usize
        let (off, child) = fields[step]
        append_format(mut out, f"drop{step}:\n  store i32 {next}, ptr %state\n  %field{step} = getelementptr i8, ptr %object, i64 {off}\n  call void ")
        append_drop_address(mut out, program, DataType.Store(child), false)
        append_format(mut out, f"(ptr %field{step}, i32 %unwinding)\n")
        if next < fields.len() { append_format(mut out, f"  br label %drop{next}\n") }
        else { out.push_str("  br label %done\n") }
    }
    out.push_str("done:\n  ret void\n}\n\n")
}
