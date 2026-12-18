import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_frontend.{ AsyncKind, CheckedModule, SourceModule, source_file }
import nylon_ir.{ Block, ExtOp, Function, FunctionId, Instruction, Enumeration, InvalidIr, Module, Operation, OwnedRoot, Product, Program, StaticArray, StaticStorage, VariantFields, VerifiedProgram }
import nylon_types.{ CopyPayload, DataType, EnumRepresentation, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking }
import super.unions.{ union_backing }
import super.coroutine.{ CoroutinePlan, lower_async_constructor, plan_coroutine_product }
import super.patterns.{ field_data_type }
import super.{ Builder, LoweringError, UnsupportedReason, Value }
import super.function_lowering.{ lower_function }
import super.initialization_checks.{ private_error, report_borrows, report_lowering_error, report_lowering_issue, static_array_ids }
import super.value_helpers.{ owns_value }

fn module_span(read sources: List<SourceModule>, index: usize): Span {
    if index >= sources.len() { return Span.no_source() }
    let file = sources[index].file
    if file < sources.len(), let present(source) = sources[file].content.as_view() {
        let parsed = read source.syntax
        if let present(root) = parsed.root, (root.index as usize) < parsed.nodes.len() {
            return parsed.nodes[root.index as usize].span
        }
        return Span(file as u32, 0u32, 0u32)
    }
    Span.no_source()
}

fn declaration_span(read source: nylon_frontend.SourceFile, id: usize, fallback: Span): Span {
    if id < source.syntax.nodes.len() { source.syntax.nodes[id].span } else { fallback }
}

pub fn lower(read sources: List<SourceModule>, mut checked: List<CheckedModule>): VerifiedProgram throws LoweringError {
    if sources.len() != checked.len() { throw LoweringError.Inconsistent(module_span(sources, 0usize)) }
    try report_borrows(sources, mut checked)
    var modules = List<Module>()
    var optional_products = List<(usize, usize)>()
    var entry: FunctionId? = none
    let arrays = static_array_ids(checked)
    var store = if checked.is_empty() { nylon_types.TypeStore.new() }
        else { core.mem.replace(mut checked[0usize].types, nylon_types.TypeStore.new()) }
    var first_error: LoweringError? = none
    for index in 0usize..sources.len() {
        let source = source_file(sources, index)
        let facts = read checked[index]
        let module_at = module_span(sources, index)
        if facts.bodies.len() != facts.functions.len() {
            throw LoweringError.Inconsistent(module_at)
        }

        if let present(selected) = facts.entry {
            if entry.is_present() {
                let at = if selected < facts.functions.len() {
                    declaration_span(source, facts.functions[selected].declaration.index as usize, module_at)
                } else { module_at }
                throw LoweringError.Inconsistent(at)
            }
            entry = present(FunctionId(index, selected))
        }
        var coro_plans = Map<usize, CoroutinePlan>()
        var coro_fields = Map<usize, List<DataType>>()
        for function in 0usize..facts.functions.len() {
            if facts.bodies[function].expression_count() == 0usize { continue }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Poll(coro_id, _, _, body_params, _) => {
                        let plan_node = facts.functions[function].declaration.index as usize
                        let plan_span = declaration_span(source, plan_node, module_at)
                        let plan = try plan_coroutine_product(source.syntax, facts.bodies[function], checked, mut store, body_params, plan_span)
                        var copied_fields = with_capacity<DataType>(plan.fields.len())
                        for f in plan.fields.as_slice() { copied_fields.push(f) }
                        let cidx = coro_id.index
                        let _ = coro_fields.insert(cidx, take copied_fields)
                        let _ = coro_plans.insert(coro_id.index, take plan)
                    },
                    _ => {}
                }
            }
        }
        var coro_ctors = Map<usize, Function>()
        for function in 0usize..facts.functions.len() {
            let signature = read facts.functions[function]
            let body_index = signature.body.index as usize
            if body_index >= source.syntax.nodes.len() { continue }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Constructor(coro_id, _) => {
                        // No plan means the poll body was never checked, so nothing reaches this constructor.
                        let present(plan) = coro_plans.get(coro_id.index) else { continue }
                        let ctor_fn = try lower_async_constructor(plan, coro_id, signature, checked, mut store,
                            source.syntax.nodes[body_index].span)
                        let _ = coro_ctors.insert(function, take ctor_fn)
                    },
                    _ => {}
                }
            }
        }
        var functions = List<Function>()
        for function in 0usize..facts.functions.len() {
            let signature = read facts.functions[function]
            if signature.is_c_import(), let present(symbol) = signature.c_symbol.as_view() {
                let declaration = signature.declaration.index as usize
                if declaration >= source.syntax.nodes.len() { throw LoweringError.Inconsistent(module_at) }
                var parameters = with_capacity<DataType>(signature.parameters.len())
                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                functions.push(Function(take parameters, signature.result, List<Block>(),
                    source.syntax.nodes[declaration].span, InlineHint.Default, false, signature.unsafe_call,
                    present(symbol.duplicate()), none, none, List<nylon_ir.OwnedRoot>()))
                continue
            }
            let body_index = signature.body.index as usize
            if body_index >= source.syntax.nodes.len() {
                throw LoweringError.Inconsistent(declaration_span(source, signature.declaration.index as usize, module_at))
            }
            if let present(kind) = facts.async_functions.get(function) {
                match kind {
                    AsyncKind.Constructor(_, _) => {
                        match take coro_ctors.remove(function) {
                            present(ctor_fn) => functions.push(take ctor_fn),
                            none => {
                                // Unreached constructor (its poll body was never checked): keep a bodiless declaration.
                                let declaration = signature.declaration.index as usize
                                let decl_span = declaration_span(source, declaration, module_at)
                                var parameters = with_capacity<DataType>(signature.parameters.len())
                                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                                functions.push(Function(take parameters, signature.result, List<Block>(),
                                    decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                                    none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                            }
                        }
                    },
                    AsyncKind.Poll(coro_id, poll_enum, body_error, body_params, body_result) => {
                        if facts.bodies[function].expression_count() == 0usize {
                            // Unreached poll (never checked): keep a bodiless declaration, as for any unreached function.
                            let declaration = signature.declaration.index as usize
                            let decl_span = declaration_span(source, declaration, module_at)
                            var parameters = with_capacity<DataType>(signature.parameters.len())
                            for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                            functions.push(Function(take parameters, signature.result, List<Block>(),
                                decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                                none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                            continue
                        }
                        let present(plan) = take coro_plans.remove(coro_id.index) else {
                            throw LoweringError.Inconsistent(source.syntax.nodes[body_index].span)
                        }
                        var copied_params = with_capacity<DataType>(body_params.len())
                        for p in body_params.as_slice() { copied_params.push(p) }
                        functions.push(try lower_function(sources, index, facts.bodies[function], signature, checked, mut store, arrays,
                            present((take plan, coro_id, poll_enum, body_error, take copied_params, body_result))))
                    }
                }
                continue
            }
            if facts.bodies[function].expression_count() == 0usize {
                let declaration = signature.declaration.index as usize
                let decl_span = declaration_span(source, declaration, module_at)
                var parameters = with_capacity<DataType>(signature.parameters.len())
                for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
                functions.push(Function(take parameters, signature.result, List<Block>(),
                    decl_span, signature.inline_hint, signature.track_caller, signature.unsafe_call,
                    none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                continue
            }
            // Keep going after a failed function so one run reports every one.
            let closure_env = if let present(eid) = facts.closure_envs.get(function) { present(*eid) } else { none }
            match take capture lower_function(sources, index, facts.bodies[function], signature, checked, mut store, arrays, none, closure_env) {
                success(lowered) => functions.push(take lowered),
                failure(error) => {
                    report_lowering_error(sources, error)
                    if first_error.is_none() { first_error = present(error) }
                    functions.push(Function(List<DataType>(), signature.result, List<Block>(),
                        declaration_span(source, signature.declaration.index as usize, module_at), signature.inline_hint, signature.track_caller, signature.unsafe_call,
                        none, private_error(signature.error), signature.result_source, List<nylon_ir.OwnedRoot>()))
                }
            }
        }
        var products = with_capacity<Product?>(facts.products.len())
        for product_idx in 0usize..facts.products.len() {
            let product = read facts.products[product_idx]
            let span = source.syntax.nodes[product.declaration.index as usize].span
            match take coro_fields.remove(product_idx) {
                present(fields) => {
                    products.push(present(Product(take fields, span, false, none, false, none)))
                    continue
                },
                none => {}
            }
            if product.generic_template {
                products.push(none)
                continue
            }
            if let present(backing) = try union_backing(mut store, checked, ProductId(index, product_idx), span) {
                let fields = if backing.is_scalar(Scalar.Unit) { List<DataType>() } else { alloc.vec.from_array([backing]) }
                products.push(present(Product(take fields, span, false, none, product.copyable, none)))
                continue
            }
            let has_bt = if product.layout.is_none() && product.fields.len() == 1usize {
                var cur_ft = product.fields[0usize].field_type
                var found_bt = false
                var depth = 0usize
                while depth < 8usize {
                    if store.is_byte_tail_field(cur_ft) { found_bt = true; break }
                    let cft = cur_ft.id()
                    if let present(inner) = store.product_of(DataType.Store(cft)) {
                        let ip = read checked[inner.module_index].products[inner.index]
                        if ip.fields.len() == 1usize { cur_ft = ip.fields[0usize].field_type; depth += 1usize }
                        else { break }
                    } else { break }
                }
                found_bt
            } else { false }
            if has_bt {
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.layout.is_none() {
                if product.fields.len() != 1usize { throw LoweringError.Inconsistent(span) }
                if !store.is_byte_tail_field(product.fields[0usize].field_type) { throw LoweringError.Inconsistent(span) }
                products.push(present(Product(List<DataType>(), span, true, none, true, none)))
                continue
            }
            if product.fields.len() == 1usize && store.is_mutable_region_bytes_field(product.fields[0usize].field_type) {
                let mut_bytes_ty = store.mutable_bytes(SliceBacking.Anonymous)
                products.push(present(Product(alloc.vec.from_array([mut_bytes_ty]),
                    span, false, present(0usize), false, none)))
                continue
            }
            if !product.value_eligible && !product.read_eligible && product.region_field.is_none() {
                var opt_fields = with_capacity<DataType>(product.fields.len())
                var opt_ok = true
                for field in product.fields.as_slice() {
                    match capture field_data_type(mut store, field.field_type, span) {
                        success(fdt) => {
                            if fdt.is_scalar(Scalar.Never) || store.is_ordering(fdt) || store.read_atomic_of(fdt).is_present() ||
                                store.is_raw_byte_pointer(fdt) || store.optional_cell_of(fdt).is_present() ||
                                store.exclusive_byte_descriptor_of(fdt).is_present() || store.is_va_list(fdt) ||
                                (product.copyable && owns_value(checked, store, fdt)) {
                                opt_ok = false
                                break
                            }
                            opt_fields.push(fdt)
                        },
                        failure(_) => { opt_ok = false; break }
                    }
                }
                if !opt_ok {
                    products.push(none)
                    continue
                }
                let destructor = if let present(id) = product.destructor, id.module_index < checked.len(),
                    id.index < checked[id.module_index].bodies.len(), checked[id.module_index].bodies[id.index].expression_count() != 0usize {
                    present(FunctionId(id.module_index, id.index))
                } else { none }
                if destructor.is_present() && product.copyable {
                    products.push(none)
                    continue
                }
                let mi = index
                let pi = product_idx
                optional_products.push((mi, pi))
                products.push(present(Product(take opt_fields, span, false, none, product.copyable, destructor)))
                continue
            }
            var fields = with_capacity<DataType>(product.fields.len())
            for field in product.fields.as_slice() {
                fields.push(try field_data_type(mut store, field.field_type, span))
            }
            // A destructor whose body was never checked belongs to a product no reached code uses
            // (reaching a product reaches its destructor), so it has nothing to run.
            let destructor = if let present(id) = product.destructor, id.module_index < checked.len(),
                id.index < checked[id.module_index].bodies.len(), checked[id.module_index].bodies[id.index].expression_count() != 0usize {
                present(FunctionId(id.module_index, id.index))
            } else { none }
            products.push(present(Product(take fields, span, false, product.region_field, product.copyable, destructor)))
        }
        var enumerations = with_capacity<Enumeration?>(facts.enumerations.len())
        for item in facts.enumerations.as_slice() {
            if item.variants.is_empty() {
                let span = source.syntax.nodes[item.declaration.index as usize].span
                enumerations.push(present(Enumeration(item.representation, Set<u128>(), List<VariantFields>(), item.copyable, span)))
                continue
            }
            let present(tag_type) = item.representation.tag() else {
                enumerations.push(none)
                continue
            }
            if tag_type.integer_width() == 0u32 {
                enumerations.push(none)
                continue
            }
            if !item.value_eligible {
                if !item.has_payloads {
                    if !item.copyable {
                        enumerations.push(none)
                        continue
                    }
                } else {
                    let EnumRepresentation.Native = item.representation else {
                        enumerations.push(none)
                        continue
                    }
                    var total_fields = 0usize
                    var all_valid = true
                    for vi in 0usize..item.variants.len() {
                        let variant = read item.variants[vi]
                        if variant.discriminant_bits != vi as u128 { all_valid = false; break }
                        total_fields += variant.types.len()
                        for field in variant.types.as_slice() {
                            if item.copyable && owns_value(checked, store, field) { all_valid = false; break }
                            let ok = if let present(_) = store.pointer_of(field) { true } else if store.byte_slice_pointer_of(field).is_present() { true } else if store.read_atomic_of(field).is_present() || store.is_ordering(field) || store.callable_of(field).is_present() || store.erased_of(field).is_present() || store.optional_cell_of(field).is_present() || store.is_raw_byte_pointer(field) { false } else if let present(t) = store.read_byte_product_of(field) { checked[t.module_index].products[t.index].layout.is_none() || !checked[t.module_index].products[t.index].generic_template } else if let present((t, place_access)) = store.product_place(field), let PointerAccess.Read = place_access { !checked[t.module_index].products[t.index].generic_template && checked[t.module_index].products[t.index].layout.is_present() } else if field.is_scalar(Scalar.Never) { false } else if let present(t) = store.product_of(field) { !checked[t.module_index].products[t.index].generic_template && checked[t.module_index].products[t.index].layout.is_present() } else if let present(t) = store.enumeration_of(field) { !checked[t.module_index].enumerations[t.index].variants.is_empty() } else if store.array_of(field).is_present() { false                             } else if store.optional_payload_of(field).is_present() || store.outcome_of(field).is_present() {
                                true
                            } else if let present(tb) = store.text_backing_of(field) {
                                match tb {
                                    SliceBacking.Static | SliceBacking.Anonymous | SliceBacking.Parameter(_) => true,
                                    _ => false,
                                }
                            } else if store.tracked_slice_of(field).is_present() { true }
                            else if store.mutable_bytes_of(field).is_present() || store.region_product_of(field).is_present() || store.exclusive_byte_descriptor_of(field).is_present() { false }
                            else {
                                let id = field.id()
                                !checked.is_empty() && store.contains(id) && nylon_types.store.layout.object_layout(store, id).is_present()
                            }
                            if !ok { all_valid = false; break }
                        }
                        if !all_valid { break }
                    }
                    if !all_valid || total_fields == 0usize {
                        enumerations.push(none)
                        continue
                    }
                }
            }
            let span = source.syntax.nodes[item.declaration.index as usize].span
            var tags = Set<u128>()
            var variants = List<VariantFields>()
            var first = 1usize
            for variant in item.variants.as_slice() {
                let _ = tags.insert(variant.discriminant_bits)
                if item.has_payloads {
                    var fields = with_capacity<DataType>(variant.types.len())
                    for field in variant.types.as_slice() { fields.push(field) }
                    variants.push(VariantFields(first, take fields))
                    first += variant.types.len()
                }
            }
            enumerations.push(present(Enumeration(item.representation, take tags, take variants, item.copyable, span)))
        }
        modules.push(Module(take functions, take products, take enumerations))
    }
    var pruned = true
    while pruned {
        pruned = false
        for pair in optional_products.as_slice() {
            let mi = pair.0
            let pi = pair.1
            let keep = {
                if let present(prod) = modules[mi].products[pi].as_view() {
                    var ok = true
                    for field in prod.fields.as_slice() {
                        if let present(t) = store.product_of(field) {
                            if let present(inner) = modules[t.module_index].products[t.index].as_view() {
                                if inner.byte_tail || inner.region_field.is_present() || (prod.copyable && !inner.copyable) { ok = false; break }
                            } else { ok = false; break }
                        } else if let present(t) = store.enumeration_of(field) {
                            if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break }
                        } else if let present((t, _)) = store.region_product_of(field) {
                            if modules[t.module_index].products[t.index].is_none() { ok = false; break }
                        } else if let present(t) = store.read_byte_product_of(field) {
                            if let present(inner) = modules[t.module_index].products[t.index].as_view() {
                                if !inner.byte_tail { ok = false; break }
                            } else { ok = false; break }
                        } else if let present((pt, acc)) = store.place_of(field) {
                            match pt {
                                Pointee.Scalar(_) => {},
                                Pointee.Product(t) => { if modules[t.module_index].products[t.index].is_none() { ok = false; break } },
                                Pointee.Enumeration(t) => {
                                    if let PointerAccess.Mut = acc { ok = false; break }
                                    if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break }
                                },
                                _ => { ok = false; break }
                            }
                        } else if let present(payload) = store.optional_payload_of(field) {
                            match payload {
                                CopyPayload.Product(t) => { if modules[t.module_index].products[t.index].is_none() { ok = false; break } },
                                CopyPayload.Enumeration(t) => { if modules[t.module_index].enumerations[t.index].is_none() { ok = false; break } },
                                _ => {}
                            }
                        } else if store.pointer_of(field).is_present() || store.byte_slice_pointer_of(field).is_present() ||
                            store.callable_of(field).is_present() || store.erased_of(field).is_present() ||
                            store.array_of(field).is_present() || store.outcome_of(field).is_present() ||
                            store.text_backing_of(field).is_present() || store.tracked_slice_of(field).is_present() ||
                            store.mutable_bytes_of(field).is_present() || field.scalar().is_present() {
                        } else if let DataType.Store(id) = field {
                            if !store.contains(id) || nylon_types.store.layout.object_layout(store, id).is_none() || (prod.copyable && !store.is_copy(id)) {
                                ok = false; break
                            }
                        } else { ok = false; break }
                    }
                    ok
                } else { true }
            }
            if !keep {
                modules[mi].products[pi] = none
                pruned = true
            }
        }
    }
    var callables = List<nylon_types.CallableSignature>()
    var static_arrays = List<StaticArray>()
    var statics = List<StaticStorage>()
    var erased = List<nylon_types.ErasedShape>()
    if !checked.is_empty() {
        for array in checked[0usize].constant_arrays.as_slice() {
            static_arrays.push(StaticArray(array.element, array.values.as_slice().to_vec(), array.span, array.static_storage))
        }
        for index in 0usize..checked[0usize].statics.len() {
            let (initializer, span) = checked[0usize].statics[index]
            var values = List<(Scalar, u128)>()
            for value in checked[0usize].static_values[index].as_slice() { values.push(value) }
            statics.push(StaticStorage(initializer, span, take values))
        }
        for shape in checked[0usize].erased_shapes.as_slice() { erased.push(shape.duplicate()) }
        for signature in checked[0usize].callables.as_slice() {
            var parameters = with_capacity<DataType>(signature.parameters.len())
            for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
            callables.push(nylon_types.CallableSignature(take parameters, signature.result, signature.error, signature.outcome, signature.unsafe_call, signature.c_abi, signature.c_unwind))
        }
    }
    if let present(error) = first_error { throw error }
    var issues = List<InvalidIr>()
    match take capture nylon_ir.verify_collecting(Program(take modules, entry, take callables, take static_arrays, take statics, take erased, take store), mut issues) {
        success(verified) => verified,
        failure(error) => {
            for issue in issues.as_slice() {
                let violation = issue.violation as u32
                report_lowering_issue(sources, "invalid IR", violation, issue.span)
            }
            throw LoweringError.Invalid(error)
        }
    }
}

// Owner unsizing (`Heap<T>` to `Heap<any I>`): a bitwise move that rebuilds the owner with its payload
// pointer erased through `table`. The fields are read from a borrow of the source, the target is
// constructed from them, then the source is forgotten (its destructor must not run).
internal fn unsize_owner<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, value: Value, source: ProductId, target: ProductId,
    read table: nylon_types.ErasedTable, at: Span): Unit throws LoweringError {
    let rooted = if value.root.is_present() { value } else {
        let root = builder.new_root(builder.types.product_data(source))
        let present(index) = root.root else { throw LoweringError.Inconsistent(at) }
        builder.blocks[builder.current].instructions.push(Instruction(Operation.InitOwned(index, value.slot), at))
        root
    }
    let present(source_root) = rooted.root else { throw LoweringError.Inconsistent(at) }
    builder.emit_value(Operation.BorrowOwned(source_root, false), builder.types.place(Pointee.Product(source), PointerAccess.Read), at)
    let place = try builder.pop_value(at)
    let fields = read checked[source.module_index].products[source.index].fields
    var operands = with_capacity<usize>(fields.len())
    for index in 0usize..fields.len() {
        let field_type = try field_data_type(mut builder.types, fields[index].field_type, at)
        if index != 0usize && owns_value(checked, builder.types, field_type) { throw LoweringError.Unsupported(at, UnsupportedReason.UnsizeOwnedField) }
        builder.emit_value(Operation.LoadField(source, index, place.slot), field_type, at)
        let loaded = try builder.pop_value(at)
        if index != 0usize { operands.push(loaded.slot); continue }
        let present(pointer) = builder.types.pointer_of(field_type) else { throw LoweringError.Inconsistent(at) }
        let payload_place = match pointer.pointee {
            Pointee.Product(id) => builder.types.place(Pointee.Product(id), PointerAccess.Mut),
            Pointee.Scalar(scalar) => builder.types.place(Pointee.Scalar(scalar), PointerAccess.Mut),
            Pointee.Enumeration(id) => builder.types.place(Pointee.Enumeration(id), PointerAccess.Read),
            Pointee.Store(_) | Pointee.Optional(CopyPayload.Store(_)) => builder.types.place(Pointee.Scalar(Scalar.U8), PointerAccess.Mut),
            _ => { throw LoweringError.Unsupported(at, UnsupportedReason.UnsizePointee) }
        }
        builder.emit_value(Operation.Ext(ExtOp.make(3u8, payload_place, loaded.slot)), payload_place, at)
        let payload = try builder.pop_value(at)
        let shape = table.shape
        builder.emit_value(Operation.EraseView(table.duplicate(), payload.slot), builder.types.erased_data(shape), at)
        let erased = try builder.pop_value(at)
        operands.push(erased.slot)
    }
    builder.emit_value(Operation.Construct(target, take operands), builder.types.product_data(target), at)
    let rebuilt = try builder.pop_value(at)
    builder.emit_value(Operation.MoveOwned(source_root), builder.types.product_data(source), at)
    let moved = try builder.pop_value(at)
    builder.emit_value(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), moved.slot)), DataType.from_scalar(Scalar.Unit), at)
    let _ = try builder.pop_value(at)
    builder.values.push(rebuilt)
    try builder.protect(builder.types.product_data(target), at)
}
