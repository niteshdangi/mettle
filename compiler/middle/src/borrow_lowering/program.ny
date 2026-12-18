import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import alloc.string.String
import nylon_foundation.Span
import nylon_frontend.{ AsyncKind, BodyFacts, CheckedModule, FunctionBodyState, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowFunction, BorrowOp, BorrowProgram, BorrowStatic, BorrowValue, Destructor, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeKind }
import nylon_types.{ DataType, ProductId }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeField, TypeId }
import super.super.{ BorrowGap, BorrowGapKind, child }
import super.{ Context, LoopTargets, Lowering, Named, Parameter, Signature, Unsupported }
import super.closure_lowering.{ drain, finish_blocks }
import super.dispatch_lowering.{ expression }
import super.operator_lowering.{ literal }
import super.pattern_lowering.{ leave }
import super.signature_building.{ arity, async_poll_signature, canonical, compute_within_flows, declared_signature, empty_function, fat_pair, native_view, node, reference, remap_cell_type, result_sources, text, type_id }

fn lower_body(read source: SourceFile, read facts: BodyFacts, read context: Context, read signature: frontend.Function,
    index: usize, read checked: CheckedModule, environment: ProductId?, mut types: nylon_types.TypeStore,
    mut extra: List<BorrowFunction>): BorrowFunction throws Unsupported {
    let span = node(source, signature.body).span
    let declaration = node(source, signature.declaration)
    var function = empty_function(context.signatures[index], signature, span)
    function.declaration_only = false
    // The declared name, for notes and traces.
    for position in 0usize..arity(declaration) {
        let part = node(source, child(source.syntax, declaration, position))
        if part.kind.is(NodeKind.Name) {
            function.name = text(source, part.span)
            break
        }
    }
    // An `Outcome<T, E>` parameter is declared nominally; patterns need its structural variants.
    for p in 0usize..function.locals.len() {
        function.locals[p].ty = canonical(mut types, DataType.Store(function.locals[p].ty))
    }
    result_sources(mut function, source, signature, types)
    compute_within_flows(mut function, source, signature)
    var scopes = List<usize>()
    scopes.push(0usize)
    var names = List<Named>()
    for p in 0usize..function.parameters {
        names.push(Named(function.locals[p].name.as_slice().to_vec(), p + 0usize, List<Projection>()))
    }
    // A materialized closure's synthetic environment is parameter zero; its fields are capture locals.
    if let present(env) = environment, env.index < checked.products.len() {
        let fields = read checked.products[env.index].fields
        for fi in 0usize..fields.len() {
            if fields[fi].name.is_empty() { continue }
            var projections = List<Projection>()
            projections.push(Projection.field(fi as u32))
            let field_ty = type_id(DataType.Store(fields[fi].field_type.id()))
            if types.is_view(field_ty) { projections.push(Projection.dereference()) }
            names.push(Named(fields[fi].name.as_slice().to_vec(), 0usize, take projections))
        }
        if types.is_view(function.result) || types.contains_views(function.result, true) {
            if function.result_sources.is_empty() { function.result_sources.push(0usize) }
        }
    }
    var state = Lowering(take function, 0usize, true, take scopes, take names, List<LoopTargets>(),
        context.signatures[index].parameters.len() as u32, 0usize, false, context.signatures[index].error,
        List<BorrowFunction>(), context.signatures.len() + extra.len(), List<u32>(), List<usize>(), List<Signature>(), none)
    let _ = state.block()
    if facts.variadic_cursor.is_present() {
        for part in 0usize..arity(declaration) {
            let parameters = node(source, child(source.syntax, declaration, part))
            if !parameters.kind.is(NodeKind.Parameters) || arity(parameters) == 0usize { continue }
            let last = node(source, child(source.syntax, parameters, arity(parameters) - 1usize))
            if arity(last) < 2usize || !node(source, child(source.syntax, last, 1usize)).kind.is(NodeKind.TypeVariadic) { continue }
            let identifier = node(source, child(source.syntax, last, 0usize))
            let _ = state.declare(text(source, identifier.span), type_id(types.va_list_data()), true, identifier.span)
            break
        }
    }
    // A constructor fills `self` and returns it (wrapped in Outcome when it throws).
    var constructed: usize? = none
    var constructed_ty = TypeId.unknown()
    if declaration.kind.is(NodeKind.Constructor) {
        let self_ty = if state.error.is_unknown() { state.function.result } else { canonical(types, signature.result) }
        let slot = state.declare(b"self".to_vec(), self_ty, true, span)
        state.function.constructor_self_slot = present(slot)
        constructed = present(slot)
        constructed_ty = self_ty
    }
    var value = try expression(mut state, source, facts, context, mut types, signature.body)
    if state.live {
        if let present(slot) = constructed {
            value = state.emit(BorrowOp.Move, constructed_ty, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(slot)), span)
        }
        // A returned view escapes at the body's tail expression.
        var result_at: Span? = none
        let body_item = node(source, signature.body)
        if constructed.is_none() && body_item.kind.is(NodeKind.Block) && arity(body_item) > 0usize {
            let last = node(source, child(source.syntax, body_item, arity(body_item) - 1usize))
            if !last.semicolon { result_at = present(last.span) }
        }
        leave(mut state, types, value, false, span, result_at)
    }
    finish_blocks(mut state)
    drain(mut state.closures, mut extra)
    core.mem.replace(mut state.function, empty_function(context.signatures[index], signature, span))
}

pub fn enrich_async_coro_fields(read sources: List<SourceModule>, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore): List<(TypeId, List<TypeField>)> {
    var saved = List<(TypeId, List<TypeField>)>()
    var seen = Set<u32>()
    let empty_remap = Map<u32, TypeId>()
    for module_index in 0usize..checked.len() {
        let facts = read checked[module_index]
        let source = source_file(sources, module_index)
        for function in 0usize..facts.functions.len() {
            let present(kind) = facts.async_functions.get(function) else { continue }
            let coro_id = match kind {
                AsyncKind.Constructor(cid, _) => cid,
                _ => { continue }
            }
            let coro_ty = type_id(types.product_data(coro_id))
            if coro_ty.is_unknown() || !types.is_product(coro_ty) || seen.contains(coro_ty.index) { continue }
            let _ = { let k = coro_ty.index; seen.insert(k) }
            let declared = declared_signature(source, facts.functions[function], empty_remap, mut types)
            var extra = List<TypeField>()
            for p in 0usize..declared.parameters.len() {
                let param = read declared.parameters[p]
                let pty = param.ty
                if reference(param.mode) {
                    let vty = types.view_type(pty, param.mode)
                    extra.push(TypeField(param.name.as_slice().to_vec(), vty))
                } else if types.is_view(pty) || types.contains_views(pty, true) ||
                    native_view(types, pty) || fat_pair(types, pty) {
                    extra.push(TypeField(param.name.as_slice().to_vec(), pty))
                }
            }
            if extra.is_empty() { continue }
            var orig = List<TypeField>()
            var combined = List<TypeField>()
            let fcount = types.product(coro_ty).fields.len()
            for fi in 0usize..fcount {
                let fty = types.product(coro_ty).fields[fi].ty
                orig.push(TypeField(types.product(coro_ty).fields[fi].name.as_slice().to_vec(), fty))
                combined.push(TypeField(types.product(coro_ty).fields[fi].name.as_slice().to_vec(), fty))
            }
            for e in 0usize..extra.len() {
                let ety = extra[e].ty
                combined.push(TypeField(extra[e].name.as_slice().to_vec(), ety))
            }
            types.define_product(coro_ty, take combined)
            let cty = coro_ty
            saved.push((cty, take orig))
        }
    }
    saved
}

pub fn restore_async_coro_fields(take saved: List<(TypeId, List<TypeField>)>, mut types: nylon_types.TypeStore): Unit {
    var list = take saved
    loop {
        match take list.pop() {
            present((cty, cfields)) => types.define_product(cty, take cfields),
            none => { break }
        }
    }
}

// One borrow IR function per checked function, in module then function order.
pub fn lower_borrow_program(read sources: List<SourceModule>, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore, mut gaps: List<BorrowGap>): BorrowProgram {
    let no_reused = Set<(usize, usize)>()
    var unused_offsets = List<usize>()
    lower_borrow_program_with_reused(sources, checked, mut types, mut gaps, no_reused, mut unused_offsets)
}

pub fn lower_borrow_program_with_reused(read sources: List<SourceModule>, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore, mut gaps: List<BorrowGap>, read reused_functions: Set<(usize, usize)>,
    mut out_offsets: List<usize>): BorrowProgram {
    let literal_static = if checked.is_empty() { 0usize } else { checked[0usize].statics.len() }
    var cell_remap = Map<u32, TypeId>()
    for m in 0usize..sources.len() {
        if sources[m].parent.is_present() { continue }
        let present(cell_link) = sources[m].modules.get(b"cell".to_vec()) else { continue }
        let core_parsed = read source_file(sources, m).syntax
        if m < checked.len() {
            for p in 0usize..checked[m].products.len() {
                let prod = read checked[m].products[p]
                let decl_idx = prod.declaration.index as usize
                if !prod.fields.is_empty() && prod.name.as_slice() == b"core.cell.RefCell" &&
                    decl_idx < core_parsed.nodes.len() && core_parsed.nodes[decl_idx].kind.is(NodeKind.Module) {
                    let prod_ty = type_id(types.product_data(ProductId(m, p)))
                    if types.is_product(prod_ty) && !types.product(prod_ty).fields.is_empty() {
                        let fcount = types.product(prod_ty).fields.len()
                        let payload = types.product(prod_ty).fields[fcount - 1usize].ty
                        var comps = List<TypeId>()
                        comps.push(payload)
                        let mapped = types.structural(AggregateKind.RefCell, take comps)
                        let _ = cell_remap.insert(prod_ty.index, mapped)
                    }
                }
            }
        }
        let cm = (*cell_link).index
        if cm < sources.len() && cm < checked.len() {
            let cell_parsed = read source_file(sources, cm).syntax
            for p in 0usize..checked[cm].products.len() {
                let prod = read checked[cm].products[p]
                let name = prod.name.as_slice()
                let decl_idx = prod.declaration.index as usize
                if !prod.fields.is_empty() &&
                    (name == b"RefCell" || name == b"RefMut" || name == b"Ref") &&
                    decl_idx < cell_parsed.nodes.len() && cell_parsed.nodes[decl_idx].kind.is(NodeKind.Module) {
                    let prod_ty = type_id(types.product_data(ProductId(cm, p)))
                    if types.is_product(prod_ty) {
                        let payload = if !types.product(prod_ty).fields.is_empty() {
                            let fcount = types.product(prod_ty).fields.len()
                            types.product(prod_ty).fields[fcount - 1usize].ty
                        } else if !types.product(prod_ty).generic_arguments.is_empty() {
                            types.product(prod_ty).generic_arguments[0usize]
                        } else {
                            prod.fields[prod.fields.len() - 1usize].field_type.id()
                        }
                        var cell_comps = List<TypeId>()
                        cell_comps.push(payload)
                        let cell_ty = types.structural(AggregateKind.RefCell, take cell_comps)
                        let mapped = if name == b"RefCell" {
                            cell_ty
                        } else {
                            let auth = types.view_type(cell_ty, ParameterMode.Read)
                            var guard_comps = List<TypeId>()
                            guard_comps.push(auth)
                            types.structural(if name == b"RefMut" { AggregateKind.RefMut } else { AggregateKind.Ref }, take guard_comps)
                        }
                        let _ = cell_remap.insert(prod_ty.index, mapped)
                    }
                }
            }
        }
    }
    var context = Context(List<Signature>(), List<usize>(), List<List<Signature>>(), literal_static, take cell_remap, Set<usize>())
    if !checked.is_empty() {
        for shape in 0usize..checked[0usize].erased_shapes.len() {
            var methods = List<Signature>()
            for slot in 0usize..checked[0usize].erased_shapes[shape].methods.len() {
                var parameters = List<Parameter>()
                let count = checked[0usize].erased_shapes[shape].methods[slot].parameters.len()
                for position in 0usize..count {
                    var ty = remap_cell_type(context.cell_remap, mut types, type_id(checked[0usize].erased_shapes[shape].methods[slot].parameters[position]))
                    var mode = ParameterMode.Value
                    if types.is_view(ty) {
                        mode = types.view(ty).mode
                        if reference(mode) { ty = types.view(ty).payload } else { mode = ParameterMode.Value }
                    }
                    parameters.push(Parameter(List<u8>(), ty, mode))
                }
                let raw_result = canonical(mut types, checked[0usize].erased_shapes[shape].methods[slot].result)
                let result = remap_cell_type(context.cell_remap, mut types, raw_result)
                methods.push(Signature(take parameters, result, TypeId.unknown(), false, false))
            }
            context.erased.push(take methods)
        }
    }
    for module_index in 0usize..checked.len() {
        context.offsets.push(context.signatures.len())
        for function in 0usize..checked[module_index].functions.len() {
            let signature = read checked[module_index].functions[function]
            let source = source_file(sources, module_index)
            let sig = if let present(kind) = checked[module_index].async_functions.get(function) {
                match kind {
                    AsyncKind.Poll(_, _, body_error, body_params, body_result) => {
                        let _ = context.polls.insert(context.signatures.len())
                        async_poll_signature(source, signature, body_params, body_result, body_error, context.cell_remap, mut types)
                    },
                    _ =>
                        declared_signature(source, signature, context.cell_remap, mut types)
                }
            } else {
                declared_signature(source, signature, context.cell_remap, mut types)
            }
            context.signatures.push(take sig)
        }
    }
    var destructors = List<Destructor>()
    for module_index in 0usize..checked.len() {
        for product in 0usize..checked[module_index].products.len() {
            let present(found) = checked[module_index].products[product].destructor else { continue }
            if found.module_index >= context.offsets.len() { continue }
            let ty = type_id(types.product_data(ProductId(module_index, product)))
            let dtor_index = context.offsets[found.module_index] + found.index
            types.set_destructor(ty, dtor_index as i64)
            destructors.push(Destructor(ty, dtor_index))
        }
    }
    var functions = List<BorrowFunction>()
    var closures = List<BorrowFunction>()
    for module_index in 0usize..checked.len() {
        let facts = read checked[module_index]
        for function in 0usize..facts.functions.len() {
            let signature = read facts.functions[function]
            let index = context.offsets[module_index] + function
            let source = source_file(sources, module_index)
            let span = node(source, signature.body).span
            var lowered: BorrowFunction? = none
            let body_kind = node(source, signature.body).kind
            let has_source_body = !signature.is_c_import() && signature.body.index != signature.declaration.index &&
                !body_kind.is(NodeKind.Function) && !body_kind.is(NodeKind.Constructor) && !body_kind.is(NodeKind.Destructor) &&
                !body_kind.is(NodeKind.Name) && !body_kind.is(NodeKind.TypeName)
            let is_async_ctor = if let present(kind) = facts.async_functions.get(function),
                let AsyncKind.Constructor(_, _) = *kind { true } else { false }
            let is_reused = reused_functions.contains((module_index + 0usize, function + 0usize))
            let body_state = if is_reused {
                FunctionBodyState.Cached
            } else if function < facts.body_states.len() {
                facts.body_states[function]
            } else {
                FunctionBodyState.Deferred
            }
            match body_state {
                FunctionBodyState.Checked => {
                    if function < facts.bodies.len() && facts.bodies[function].expression_count() != 0usize &&
                        !signature.is_c_import() {
                        let environment = if let present(env) = facts.closure_envs.get(function) { present(*env) } else { none }
                        match take capture lower_body(source, facts.bodies[function], context, signature, index, facts, environment, mut types, mut closures) {
                            success(body) => { lowered = present(take body) },
                            failure(gap) => {
                                let recorded = BorrowGap(gap.span, BorrowGapKind.Unsupported(gap.code), module_index, function)
                                note_gap(recorded, source)
                                gaps.push(recorded)
                            }
                        }
                    } else if has_source_body && !is_async_ctor {
                        let recorded = BorrowGap(span, BorrowGapKind.MissingBody, module_index, function)
                        note_gap(recorded, source)
                        gaps.push(recorded)
                    }
                },
                FunctionBodyState.Cached | FunctionBodyState.Deferred | FunctionBodyState.DeclarationOnly => {}
            }
            match take lowered {
                present(body) => { functions.push(take body) },
                none => {
                    var declared = empty_function(context.signatures[index], signature, span)
                    if is_async_ctor {
                        for p in 0usize..declared.parameters {
                            let ty = declared.locals[p].ty
                            if reference(declared.locals[p].mode) || types.is_view(ty) || types.contains_views(ty, true) ||
                                native_view(types, ty) || fat_pair(types, ty) {
                                declared.result_sources.push(p + 0usize)
                            }
                        }
                    } else {
                        result_sources(mut declared, source, signature, types)
                    }
                    compute_within_flows(mut declared, source, signature)
                    functions.push(take declared)
                }
            }
        }
    }
    drain(mut closures, mut functions)
    var borrow_statics = List<BorrowStatic>()
    if !checked.is_empty() {
        for (static_init, static_span) in checked[0usize].statics.as_slice() {
            let (sty, smut) = match static_init {
                nylon_types.StaticInitializer.Scalar(sc, _) => (type_id(DataType.from_scalar(sc)), false),
                nylon_types.StaticInitializer.MutableScalar(sc, _) => (type_id(DataType.from_scalar(sc)), true),
                nylon_types.StaticInitializer.AtomicNull(sc) | nylon_types.StaticInitializer.AtomicAddress(sc, _) | nylon_types.StaticInitializer.AtomicRelocation(sc, _) => (type_id(DataType.from_scalar(sc)), false),
                nylon_types.StaticInitializer.EmptyOptionalCell(pid) => (type_id(types.product_data(pid)), false),
                nylon_types.StaticInitializer.Aggregate(ty) => (type_id(ty), true)
            }
            borrow_statics.push(BorrowStatic(List<u8>(), sty, smut, static_span, none))
        }
    }
    // Byte text literals: immutable static storage with no views of its own.
    borrow_statics.push(BorrowStatic(b"<literal>".to_vec(), type_id(DataType.from_scalar(nylon_types.Scalar.U8)), false,
        Span.no_source(), none))
    // Memory behind raw pointers: a static root of its own, so a callee's loan of pointee memory
    // is never taken for a loan of a byte literal the caller spells.
    borrow_statics.push(BorrowStatic(b"<pointee>".to_vec(), type_id(DataType.from_scalar(nylon_types.Scalar.U8)), true,
        Span.no_source(), none))
    out_offsets = take context.offsets
    BorrowProgram(take functions, take borrow_statics, take destructors, none)
}

// With NYLON_LOWERING_NOTES set, names the type a lowering step could not handle.
pub parent fn note_type(read what: [u8], read types: nylon_types.TypeStore, ty: TypeId): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    let heading = String.from_utf8_lossy(what)
    let spelled = if types.contains(ty) { String.from_utf8_lossy(types.name(ty).as_slice()) } else { String.from_utf8_lossy(b"<unknown>".as_slice()) }
    let a = heading.as_text()
    let b = spelled.as_text()
    std.io.eprint(f"nylon: note: {a} type {b}\n")
}

// With NYLON_LOWERING_NOTES set, names the identity of a gap and its source line.
fn note_gap(gap: BorrowGap, read source: SourceFile): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    // The source line holding the gap, so the note can be found without the module table.
    let bytes = source.bytes.as_slice()
    var first = gap.span.begin as usize
    if first > bytes.len() { first = bytes.len() }
    var last = first
    while first > 0usize && bytes[first - 1usize] != b'\n' { first -= 1usize }
    while last < bytes.len() && bytes[last] != b'\n' { last += 1usize }
    var line = 1usize
    for at in 0usize..first { if bytes[at] == b'\n' { line += 1usize } }
    let shown = String.from_utf8_lossy(bytes[first..last])
    let text = shown.as_text()
    let kind = String.from_utf8_lossy(gap.message())
    let reason = kind.as_text()
    let code = gap.code()
    std.io.eprint(f"nylon: note: borrow gap code {code} ({reason}) in function {gap.module_index}:{gap.function_index} at source {gap.span.source}:{gap.span.begin} line {line}: {text}\n")
}
