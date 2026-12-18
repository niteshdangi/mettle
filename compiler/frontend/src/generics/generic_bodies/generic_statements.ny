import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.super.checking.patterns.variant_matching.{ optional_pattern }
import super.super.super.{ CheckError, CheckPhase, CheckReason, ConstantType, Context, InherentOwner, NominalType, GenericLoop, GenericMoves, GenericObligations, GenericSignature, GenericType, ValueType, child, has_byte_tail, merge_generic_slots, name, node, owned_product_value, scalar_type, source_file }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.types.nominal_types.{ product_member }
import super.super.super.declaration.declaration_syntax.{ enumeration }
import super.super.super.resolution.name_lookup.{ inherent_constant_lookup, visible_nominal }
import super.super.super.resolution.intrinsics.{ operator_span }
import super.super.super.checking.places.{ product_field, require_borrow_field, ungroup }
import super.super.super.checking.body_checking.{ literal_condition }
import super.super.super.checking.store_support.{ scalar_to_store, store_scalar }
import super.bare_calls.{ bind_generic_pattern }
import super.body_helpers.{ dependent_product_parts, generic_list_element, generic_slice_value, require_generic_type, same_generic_type }
import super.generic_patterns.{ generic_cell_deref }
import super.generic_projection.{ generic_enum_owner, generic_place_root }
import super.generic_values.{ check_generic_value, generic_payload }
import super.signatures.{ gt_is_never, gt_mut_scalar, gt_optional, gt_product, gt_read_product, gt_scalar }

pub parent fn check_generic_block<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let mark = moved.locals.len()
    var result = GenericType.Store(nylon_types.store.records.TypeId.unit())
    for position in item.children.begin..item.children.end {
        let statement = parsed.children[position as usize]
        let syntax = node(parsed, statement)
        let last = position + 1u32 == item.children.end
        let returns = syntax.kind.is(NodeKind.Return)
        let produces = last && !syntax.semicolon
        let actual = try check_generic_value(context, signature, parameters, mut moved, statement,
            tail && (produces || returns), false, if produces || returns { expected } else { none })
        if gt_is_never(actual) {
            if !last { throw unsupported_reason(node(parsed, parsed.children[(position + 1u32) as usize]).span, CheckReason.UnsupportedGenericBody) }
            result = actual
        } else if produces { result = actual }
    }
    try moved.require_live_view(result, signature.parameters.len() + mark, item.span)
    moved.restore(mark)
    result
}

pub parent fn check_generic_binding<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    let writable = spelling == b"var"
    if (spelling != b"let" && !writable) ||
        item.children.end - item.children.begin != 2u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericBinding) }
    let pattern_id = child(parsed, item, 0u32)
    let pattern = node(parsed, pattern_id)
    let initial = child(parsed, item, 1u32)
    if node(parsed, initial).kind.is(NodeKind.LetElse) { throw unsupported_reason(node(parsed, initial).span, CheckReason.UnsupportedGenericLetElse) }
    let actual = try check_generic_value(context, signature, parameters, mut moved, initial, false, false)
    if let GenericType.Store(atid) = actual, context.types.store.generic_param_slot(atid).is_present() {
        let value = ungroup(parsed, initial)
        if node(parsed, value).kind.is(NodeKind.Name) {
            let _ = try check_generic_value(context, signature, parameters, mut moved, value, false, true)
        } else if !node(parsed, value).kind.is(NodeKind.Call) && !node(parsed, value).kind.is(NodeKind.Unary) {
            throw unsupported_reason(node(parsed, initial).span, CheckReason.UnsupportedGenericBinding)
        }
    }
    if pattern.kind.is(NodeKind.PatternWildcard) {
        return if gt_is_never(actual) { actual } else { GenericType.Store(nylon_types.store.records.TypeId.unit()) }
    }
    if writable {
        if !pattern.kind.is(NodeKind.Name) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
        let writable_ok = match actual {
            GenericType.ConstArray(_, _, _) | GenericType.FixedArray(_) | GenericType.DirectCallback(_, _) => true,
            GenericType.Store(tid) => {
                context.types.store.generic_param_slot(tid).is_present() ||
                    store_scalar(tid).is_present() || context.types.store.product_of(DataType.Store(tid)).is_present() ||
                    context.types.store.region_product_of(DataType.Store(tid)).is_present() ||
                    context.types.store.array_of(DataType.Store(tid)).is_present()
            },
            _ => false
        }
        if !writable_ok { throw unsupported_reason(node(parsed, initial).span, CheckReason.UnsupportedGenericBinding) }
    }
    if pattern.kind.is(NodeKind.PatternTuple) {
        if gt_is_never(actual) { return actual }
        try bind_generic_pattern(context, mut moved, pattern_id, actual)
        return GenericType.Store(nylon_types.store.records.TypeId.unit())
    }
    if !pattern.kind.is(NodeKind.Name) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
    if gt_is_never(actual) { return actual }
    if let present(product) = gt_product(context.types.store, actual) {
        if !context.layouts[product.module_index][product.index].value_eligible &&
            !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
            throw unsupported_reason(node(parsed, initial).span, CheckReason.UnsupportedGenericBinding)
        }
    }
    let bindable = match actual {
        GenericType.Store(tid) => !context.types.store.is_symbolic_generic_type(tid) || context.types.store.generic_param_slot(tid).is_present(),
        GenericType.RefCell(_) | GenericType.ConstArray(_, _, _) | GenericType.FixedArray(_) | GenericType.DirectCallback(_, _) | GenericType.BorrowedProduct(_, _) | GenericType.BorrowedText(_) | GenericType.BorrowedBytes(_) | GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) => true,
        _ => false
    }
    if !bindable { throw unsupported_reason(node(parsed, initial).span, CheckReason.UnsupportedGenericBinding) }
    moved.bind(try name(bytes, parsed, pattern), actual, writable)
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

pub parent fn check_generic_conditions<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let source = context.source
    var can_skip = false
    for position in item.children.begin..item.children.end {
        let clause = parsed.children[position as usize]
        let value = try check_generic_value(context, signature, parameters, mut moved, clause,
            false, false, present(Scalar.Bool))
        if gt_is_never(value) {
            return if can_skip { GenericType.Store(nylon_types.store.records.TypeId.bool()) } else { value }
        }
        try require_generic_type(context.types.store, value, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, clause).span)
        can_skip = can_skip || literal_condition(source, clause) != present(true)
    }
    GenericType.Store(nylon_types.store.records.TypeId.bool())
}

pub parent fn check_generic_condition<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, child(parsed, item, 0u32))
    let input = child(parsed, item, 1u32)
    let value = try check_generic_value(context, signature, parameters, mut moved, input, false, false)
    if gt_is_never(value) { return value }
    let present(payload) = gt_optional(context.types.store, value) else { throw unsupported_reason(node(parsed, input).span, CheckReason.UnsupportedGenericPattern) }
    if !pattern.kind.is(NodeKind.PatternVariant) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
    let spelling = try name(bytes, parsed, node(parsed, child(parsed, pattern, 0u32)))
    let absent = try optional_pattern(spelling.as_slice(), pattern.children.end - pattern.children.begin, pattern.span)
    if !absent {
        let binding = child(parsed, pattern, 1u32)
        if !node(parsed, binding).kind.is(NodeKind.PatternWildcard) {
            let present(element) = context.types.store.effect_payload(context.types.store.copy_value_type(payload)) else { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
            try bind_generic_pattern(context, mut moved, binding, try generic_payload(context.types.store, element, pattern.span))
        }
    }
    GenericType.Store(nylon_types.store.records.TypeId.bool())
}

pub parent fn check_generic_while<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let source = context.source
    let conditional = item.kind.is(NodeKind.While)
    if item.children.end - item.children.begin != (if conditional { 2u32 } else { 1u32 }) { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericLoop) }
    let block = parsed.children[(item.children.end - 1u32) as usize]
    let condition = if conditional { present(child(parsed, item, 0u32)) } else { none }
    let literal = if let present(id) = condition { literal_condition(source, id) } else { present(true) }
    let mark = moved.locals.len()
    var entry = moved.slots.as_slice().to_vec()
    loop {
        if let present(id) = condition {
            let test = try check_generic_value(context, signature, parameters, mut moved, id, false, false, present(Scalar.Bool))
            if gt_is_never(test) {
                moved.restore(mark)
                return test
            }
            try require_generic_type(context.types.store, test, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, id).span)
        }
        let count = entry.len()
        var exit = moved.slots.as_slice()[..count].to_vec()
        moved.loops.push(GenericLoop(count, none, none))
        let iteration = try check_generic_value(context, signature, parameters, mut moved, block, false, false)
        moved.restore(mark)
        let transfers = moved.loops.pop().or_panic()
        if literal == present(false) {
            moved.slots = take exit
            return GenericType.Store(nylon_types.store.records.TypeId.unit())
        }
        var changed = false
        if gt_is_never(iteration) {} else {
            changed = merge_generic_slots(mut entry, moved.slots)
        }
        if let present(backedge) = transfers.continues.as_view() {
            changed = merge_generic_slots(mut entry, backedge) || changed
        }
        if changed {
            moved.slots = entry.as_slice().to_vec()
            continue
        }
        if let present(leaving) = transfers.breaks.as_view() {
            let _ = merge_generic_slots(mut exit, leaving)
        } else if literal == present(true) {
            return GenericType.Store(nylon_types.store.records.TypeId.never())
        }
        moved.slots = take exit
        return GenericType.Store(nylon_types.store.records.TypeId.unit())
    }
}

pub parent fn check_generic_for<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    if item.children.end - item.children.begin != 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericFor) }
    let pattern = child(parsed, item, 0u32)
    let operand = child(parsed, item, 1u32)
    let iterable = node(parsed, operand)
    let element_type = if iterable.kind.is(NodeKind.Range) {
        if iterable.children.end - iterable.children.begin != 2u32 { throw unsupported_reason(iterable.span, CheckReason.UnsupportedGenericFor) }
        let lower = child(parsed, iterable, 0u32)
        let upper = child(parsed, iterable, 1u32)
        let first = try check_generic_value(context, signature, parameters, mut moved, lower, false, false)
        if gt_is_never(first) { return first }
        let present(scalar) = gt_scalar(first) else { throw unsupported_reason(iterable.span, CheckReason.UnsupportedGenericFor) }
        if scalar.integer_width() == 0u32 { throw CheckError(CheckPhase.Type, iterable.span, "range bounds must be integers") }
        let last = try check_generic_value(context, signature, parameters, mut moved, upper, false, false, present(scalar))
        if gt_is_never(last) { return last }
        try require_generic_type(context.types.store, last, first, node(parsed, upper).span)
        first
    } else {
        let input = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, none, true)
        if gt_is_never(input) { return input }
        let element = match input {
            GenericType.ConstArray(element, _, _) => SliceElement.from_data(DataType.from_scalar(element)),
            GenericType.FixedArray(array) => SliceElement.from_data(DataType.from_scalar(array.element)),
            GenericType.Store(tid) => {
                if let present((se, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) { present(se) }
                else if let present(array) = context.types.store.array_of(DataType.Store(tid)) { SliceElement.from_data(DataType.from_scalar(array.element)) }
                else { generic_list_element(context, input) }
            },
            _ => generic_list_element(context, input),
        }
        let present(element) = element else { throw unsupported_reason(iterable.span, CheckReason.UnsupportedGenericFor) }
        try generic_slice_value(context.types.store, element, iterable.span)
    }
    let block = child(parsed, item, 2u32)
    let mark = moved.locals.len()
    var entry = moved.slots.as_slice().to_vec()
    loop {
        moved.loops.push(GenericLoop(entry.len(), none, none))
        if !node(parsed, pattern).kind.is(NodeKind.PatternWildcard) {
            try bind_generic_pattern(context, mut moved, pattern, element_type)
        }
        let result = try check_generic_value(context, signature, parameters, mut moved, block, false, false)
        moved.restore(mark)
        let transfers = moved.loops.pop().or_panic()
        var changed = false
        if gt_is_never(result) {} else {
            changed = merge_generic_slots(mut entry, moved.slots)
        }
        if let present(edge) = transfers.continues.as_view() {
            changed = merge_generic_slots(mut entry, edge) || changed
        }
        if !changed {
            if let present(edge) = transfers.breaks.as_view() { let _ = merge_generic_slots(mut entry, edge) }
            moved.slots = take entry
            break
        }
        moved.slots = entry.as_slice().to_vec()
    }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

pub parent fn check_generic_field<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, projecting: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, item, 0u32))
    if base.kind.is(NodeKind.GenericApply) {
        let gbase = node(parsed, child(parsed, base, 0u32))
        if gbase.kind.is(NodeKind.Name) {
            let osp = try name(bytes, parsed, gbase)
            if let present(nom) = try visible_nominal(context, context.owner.module_index, osp, gbase.span) {
                let owner_opt: InherentOwner? = match nom {
                    NominalType.Product(p) => present(InherentOwner.Product(p)),
                    NominalType.Enumeration(e) => present(InherentOwner.Enumeration(e)),
                    NominalType.Text => present(InherentOwner.Text),
                    _ => none
                }
                if let present(owner) = owner_opt {
                    let member = node(parsed, child(parsed, item, 1u32))
                    let msp = try name(bytes, parsed, member)
                    if let present(cidx) = try inherent_constant_lookup(context, owner, msp, item.span) {
                        if let ConstantType.Scalar(sc) = context.constants[cidx].ty {
                            return GenericType.Store(scalar_to_store(sc))
                        }
                        var generic_owner = false
                        let actuals = node(parsed, child(parsed, base, 1u32))
                        for pos in actuals.children.begin..actuals.children.end {
                            let actual = node(parsed, parsed.children[pos as usize])
                            let first = actual.tokens.begin
                            if first < actual.tokens.end,
                                let present(word) = parsed.tokens[first as usize].identifier(bytes),
                                parameters.contains_key(word) {
                                generic_owner = true
                            }
                        }
                        if generic_owner {
                            throw CheckError(CheckPhase.Feature, item.span, "generic nominal associated constant requires a concrete owner type",
                                super.super.super.CheckReason.GenericPrecheck)
                        }
                    }
                }
            }
        }
    }
    if let present(id) = try generic_enum_owner(context, signature, parameters, moved, base) {
        let member = node(parsed, child(parsed, item, 1u32))
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        let present(index) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
            throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
        }
        if !enumeration.variants[*index].types.is_empty() { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericEnumVariant) }
        return GenericType.Store(context.types.store.enumeration_data(id).id())
    }
    if signature.implicit_read && base.kind.is(NodeKind.Name),
        let present(slot) = parameters.get(try name(bytes, parsed, base)),
        let GenericType.ReadInterface(_) = signature.parameters[*slot] {
        throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
    }
    if base.kind.is(NodeKind.Name) {
        let base_sp = try name(bytes, parsed, base)
        let dep_info: (ProductId, usize)? = if let present(index) = moved.find_local(base_sp.as_slice()) {
            dependent_product_parts(moved.locals[index].value)
        } else if let present(slot) = parameters.get(base_sp) {
            dependent_product_parts(signature.parameters[*slot])
        } else { none }
        if let present((template, _)) = dep_info {
            let member = node(parsed, child(parsed, item, 1u32))
            let field_name = try name(bytes, parsed, member)
            let tpl_src = source_file(context.sources, template.module_index)
            let tpl_header = read context.declarations[template.module_index].products[template.index]
            for pos in tpl_header.members.children.begin..tpl_header.members.children.end {
                let fnode = node(tpl_src.syntax, tpl_src.syntax.children[pos as usize])
                if fnode.kind.is(NodeKind.Destructor) || fnode.kind.is(NodeKind.Function) { continue }
                let (fname, fann, _) = try product_member(tpl_src.bytes.as_slice(), tpl_src.syntax, fnode)
                if fname.as_slice() == field_name.as_slice() {
                    if let success(sc) = capture scalar_type(tpl_src.bytes.as_slice(), fann) {
                        return GenericType.Store(scalar_to_store(sc))
                    }
                    break
                }
            }
        }
    }
    let actual = try check_generic_value(context, signature, parameters, mut moved,
        child(parsed, item, 0u32), false, false, none, true)
    if let GenericType.ByteHalves(root, writable) = actual {
        let member = node(parsed, child(parsed, item, 1u32)).span
        let selector = read bytes[member.begin as usize..member.end as usize]
        if selector == b"0" || selector == b"1" { return GenericType.ByteView(root, writable) }
        throw CheckError(CheckPhase.Type, member, "tuple field index is out of range")
    }
    let (product, borrowed, origin) = if let GenericType.BorrowedProduct(product, source) = actual {
        (product, true, present(source))
    } else if let present(product) = gt_read_product(context.types.store, actual), gt_product(context.types.store, actual).is_none() {
        (product, true, none)
    } else if let present(product) = gt_product(context.types.store, actual) {
        (product, false, none)
    } else {
        throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
    }
    let (_, field) = try product_field(context, product, item)
    if borrowed && has_byte_tail(context.types.store, context.layouts[product.module_index][product.index]) {
        if !projecting { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericField) }
        return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
    }
    if borrowed { try require_borrow_field(field, item.span) }
    match field {
        ValueType.Concrete(scalar) => GenericType.Store(scalar_to_store(scalar)),
        ValueType.Product(product) => if let present(source) = origin { GenericType.BorrowedProduct(product, source) }
            else if borrowed { GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) }
            else { GenericType.Store(context.types.store.product_data(product).id()) },
        ValueType.ReadProduct(product) => if let present(source) = origin { GenericType.BorrowedProduct(product, source) }
            else { GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) },
        ValueType.Optional(payload) => GenericType.Store(context.types.store.find_optional_data(payload).or_panic().id()),
        ValueType.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
        ValueType.Text(SliceBacking.Static) => GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()),
        ValueType.Store(tid) if context.types.store.is_pointer(tid) => GenericType.Store(tid),
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericField) }
    }
}

pub parent fn check_generic_index<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    projecting: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let base = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32),
        false, false, none, true)
    let view = match base {
        GenericType.BorrowedBytes(_) => present(SliceElement.Byte),
        GenericType.ConstArray(element, _, _) => SliceElement.from_data(DataType.from_scalar(element)),
        GenericType.FixedArray(array) => SliceElement.from_data(DataType.from_scalar(array.element)),
        GenericType.Store(tid) => {
            if let present((se, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) { present(se) }
            else if let present(array) = context.types.store.array_of(DataType.Store(tid)) { SliceElement.from_data(DataType.from_scalar(array.element)) }
            else { generic_list_element(context, base) }
        },
        _ => generic_list_element(context, base)
    }
    let present(element) = view else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericIndex) }
    let operand = child(parsed, item, 1u32)
    let subscript = node(parsed, operand)
    if subscript.kind.is(NodeKind.Range) {
        for position in subscript.children.begin..subscript.children.end {
            let bound = parsed.children[position as usize]
            let actual = try check_generic_value(context, signature, parameters, mut moved, bound,
                false, false, present(Scalar.Usize))
            if gt_is_never(actual) { return actual }
            try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(Scalar.Usize)), node(parsed, bound).span)
        }
        if let GenericType.BorrowedBytes(_) = base { return base }
        if let SliceElement.Byte = element {
            return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
        }
        return GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, element).or_panic().id())
    }
    let index = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, present(Scalar.I32))
    if !same_generic_type(index, GenericType.Store(scalar_to_store(Scalar.Usize))) {
        try require_generic_type(context.types.store, index, GenericType.Store(scalar_to_store(Scalar.I32)), node(parsed, operand).span)
    }
    if gt_is_never(index) { return index }
    if let SliceElement.Product(product) = element {
        if !projecting && context.declarations[product.module_index].products[product.index].copyable {
            return GenericType.Store(context.types.store.product_data(product).id())
        }
        if let GenericType.BorrowedProduct(_, origin) = base { return GenericType.BorrowedProduct(product, origin) }
        if let present(root) = try generic_place_root(context, signature, parameters, moved, item) {
            let origin = moved.borrow_origin(root)
            return GenericType.BorrowedProduct(product, origin)
        }
    }
    try generic_slice_value(context.types.store, element, subscript.span)
}

pub parent fn check_generic_binary<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let source = context.source
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    let comparison = spelling == b"<" || spelling == b"<=" || spelling == b">" || spelling == b">=" ||
        spelling == b"==" || spelling == b"!="
    let bitwise = spelling == b"&" || spelling == b"|" || spelling == b"^"
    let shift = spelling == b"<<" || spelling == b">>"
    if spelling == b"&&" || spelling == b"||" {
        let left = child(parsed, item, 0u32)
        let right = child(parsed, item, 1u32)
        let first = try check_generic_value(context, signature, parameters, mut moved, left, false, false, present(Scalar.Bool))
        if gt_is_never(first) { return first }
        try require_generic_type(context.types.store, first, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, left).span)
        let literal = literal_condition(source, left)
        let short = literal == present(spelling == b"||")
        let before = moved.slots.as_slice().to_vec()
        let next = try check_generic_value(context, signature, parameters, mut moved, right, false, false, present(Scalar.Bool))
        try require_generic_type(context.types.store, next, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, right).span)
        if short { moved.slots = take before }
        if literal.is_present() && !short { return next }
        return GenericType.Store(nylon_types.store.records.TypeId.bool())
    }
    if !comparison && !bitwise && !shift && spelling != b"+" && spelling != b"-" && spelling != b"*" && spelling != b"/" && spelling != b"%" {
        throw unsupported_reason(op, CheckReason.UnsupportedGenericBinary)
    }
    let lhs = child(parsed, item, 0u32)
    let rhs = child(parsed, item, 1u32)
    let left = try check_generic_value(context, signature, parameters, mut moved, lhs, false, false, expected)
    if gt_is_never(left) { return left }
    let scalar_opt = gt_scalar(left)
    let present(scalar) = scalar_opt else {
        if comparison {
            let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, none)
            if gt_is_never(right) { return right }
            if let GenericType.Store(ltid) = left, let GenericType.Store(rtid) = right {
                let l_slot = if let present(s) = context.types.store.generic_param_slot(ltid) { present(s) }
                    else if let present(s) = context.types.store.read_generic_param_slot(ltid) { present(s) }
                    else { context.types.store.mut_generic_param_slot(ltid) }
                let r_slot = if let present(s) = context.types.store.generic_param_slot(rtid) { present(s) }
                    else if let present(s) = context.types.store.read_generic_param_slot(rtid) { present(s) }
                    else { context.types.store.mut_generic_param_slot(rtid) }
                if let present(ls) = l_slot, let present(rs) = r_slot, ls == rs {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
                if ltid.index == rtid.index {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
                if let present(lp) = gt_product(context.types.store, left), let present(rp) = gt_product(context.types.store, right),
                    lp.is(rp) {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
            }
        }
        throw unsupported_reason(op, CheckReason.UnsupportedGenericBinary)
    }
    if scalar.integer_width() == 0u32 {
        throw CheckError(CheckPhase.Type, op, "arithmetic operands must be integers of the same type")
    }
    let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false,
        if shift { none } else { present(scalar) })
    if gt_is_never(right) { return right }
    if shift {
        if let present(count) = gt_scalar(right), count.integer_width() != 0u32 { return left }
        throw CheckError(CheckPhase.Type, op, "shift operands must both be integers")
    }
    try require_generic_type(context.types.store, right, left, node(parsed, rhs).span)
    if comparison { GenericType.Store(nylon_types.store.records.TypeId.bool()) } else { left }
}

pub parent fn check_generic_assignment<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let lhs = child(parsed, item, 0u32)
    let target = node(parsed, ungroup(parsed, lhs))
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    if target.kind.is(NodeKind.Field) {
        let base = node(parsed, child(parsed, target, 0u32))
        if base.kind.is(NodeKind.Name),
            let present(index) = moved.find_local((try name(bytes, parsed, base)).as_slice()),
            gt_product(context.types.store, moved.locals[index].value).is_present() {
            if !moved.locals[index].writable {
                throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding")
            }
            let root = signature.parameters.len() + index
            try moved.require_exclusive_view(root, target.span)
            let field = try check_generic_field(context, signature, parameters, mut moved, target, false)
            if gt_is_never(field) { return field }
            if let present(scalar) = gt_scalar(field) {
                return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
            }
        }
        if base.kind.is(NodeKind.Index) {
            let list = node(parsed, ungroup(parsed, child(parsed, base, 0u32)))
            if list.kind.is(NodeKind.Name), let present(index) = moved.find_local((try name(bytes, parsed, list)).as_slice()),
                gt_product(context.types.store, moved.locals[index].value).is_present(),
                let present(SliceElement.Product(_)) = generic_list_element(context, moved.locals[index].value) {
                if !moved.locals[index].writable {
                    throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding")
                }
                let root = signature.parameters.len() + index
                try moved.require_exclusive_view(root, target.span)
                let field = try check_generic_field(context, signature, parameters, mut moved, target, false)
                if gt_is_never(field) { return field }
                let present(scalar) = gt_scalar(field) else { throw unsupported_reason(target.span, CheckReason.UnsupportedGenericAssignment) }
                return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
            }
        }
    }
    if target.kind.is(NodeKind.Name) {
        let binding = try name(bytes, parsed, target)
        let writable = if let present(index) = moved.find_local(binding.as_slice()) {
            let entry = read moved.locals[index]
            if let present(scalar) = gt_scalar(entry.value) {
                if !entry.writable { throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding") }
                present(scalar)
            } else { none }
        } else if let present(slot) = parameters.get(binding),
            let present(scalar) = gt_mut_scalar(context.types.store, signature.parameters[*slot]) {
            present(scalar)
        } else { none }
        if let present(scalar) = writable {
            return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
        }
    }
    let present((_, slot)) = try generic_cell_deref(context, signature, parameters, moved, lhs,
        moved.unsafe_context) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericAssignment) }
    if spelling != b"=" { throw unsupported_reason(op, CheckReason.UnsupportedGenericAssignment) }
    let rhs = node(parsed, ungroup(parsed, child(parsed, item, 1u32)))
    if rhs.kind.is(NodeKind.Present) {
        let operand = child(parsed, rhs, 0u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
        try require_generic_type(context.types.store, actual, GenericType.RefCell(slot), node(parsed, operand).span)
        if gt_is_never(actual) { return actual }
    } else if !rhs.kind.is(NodeKind.None) { throw unsupported_reason(rhs.span, CheckReason.UnsupportedGenericAssignment) }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

fn assign_generic_scalar<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    scalar: Scalar, op: Span): GenericType throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let spelling = read bytes[op.begin as usize..op.end as usize]
    if spelling != b"=" {
        if spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
            spelling != b"/=" && spelling != b"%=" { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericAssignment) }
        if scalar.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
        }
    }
    let parsed = read context.source.syntax
    let rhs = child(parsed, item, 1u32)
    let actual = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
    try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(scalar)), node(parsed, rhs).span)
    if gt_is_never(actual) { return actual }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

pub parent fn check_generic_if<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let arity = item.children.end - item.children.begin
    if arity != 2u32 && arity != 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericBody) }
    let condition = child(parsed, item, 0u32)
    let mark = moved.locals.len()
    let outer_slots = moved.slots.len()
    let test = try check_generic_value(context, signature, parameters, mut moved, condition, false, false, present(Scalar.Bool))
    if gt_is_never(test) {
        moved.restore(mark)
        return test
    }
    try require_generic_type(context.types.store, test, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, condition).span)
    let before = moved.slots.as_slice()[..outer_slots].to_vec()
    let lhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 1u32), tail, false, expected)
    moved.restore(mark)
    let consequent = moved.slots.as_slice().to_vec()
    moved.slots = take before
    let rhs = if arity == 3u32 {
        try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 2u32), tail, false, expected)
    } else { GenericType.Store(nylon_types.store.records.TypeId.unit()) }
    if gt_is_never(lhs) { return rhs }
    if gt_is_never(rhs) {
        moved.slots = take consequent
        return lhs
    }
    try require_generic_type(context.types.store, rhs, lhs, item.span)
    for index in 0usize..moved.slots.len() { moved.slots[index] = moved.slots[index] || consequent[index] }
    lhs
}

// `fn_addr` of a bare type parameter: nothing bounds it to a function pointer.
pub parent fn unbounded_address_operand<region r>(read context: Context<region r>, read signature: GenericSignature, value: GenericType): bool {
    let GenericType.Store(tid) = value else { return false }
    let present(slot) = context.types.store.generic_param_slot(tid) else { return false }
    if slot >= signature.bounds.len() { return false }
    let bounds = read signature.bounds[slot]
    if bounds.callback.is_present() || bounds.static_bound.is_present() || bounds.unsized || bounds.copyable { return false }
    match read bounds.nominal {
        GenericObligations.Resolved(obligations) => obligations.is_empty(),
        GenericObligations.Unresolved(written) => written.is_empty()
    }
}
