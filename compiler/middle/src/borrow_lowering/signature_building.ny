import alloc.hash_map.{ Map }
import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ SourceFile }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowBlock, BorrowFunction, BorrowLocal, WithinFlow }
import nylon_ir.borrow_views.{ only_static_views }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, SliceBacking }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.super.{ child }
import super.{ Parameter, Signature }
import super.view_tracking.{ argument, static_views_only }

// Outcomes are given their structural shape so their payloads can carry views.
// Non-static region products are unwrapped to their declared product when all
// fields are known and carry views so borrow tracking sees their fields and destructors.
fn canonical_id(mut types: nylon_types.TypeStore, ty: TypeId): TypeId {
    if ty.is_unknown() { return ty }
    if let present((pid, backing)) = types.region_product_of(DataType.Store(ty)) {
        let is_static = match backing { SliceBacking.Static => true, _ => false }
        if !is_static, let present(prod_ty) = types.product_id_type(pid), types.is_product(prod_ty) {
            let field_count = types.product(prod_ty).fields.len()
            if field_count > 0usize {
                var all_known = true
                for i in 0usize..field_count {
                    if types.product(prod_ty).fields[i].ty.is_unknown() {
                        all_known = false
                        break
                    }
                }
                if all_known && types.contains_views(prod_ty, true) {
                    return prod_ty
                }
            }
        }
        return ty
    }
    if let present(outcome) = types.outcome_of(DataType.Store(ty)) {
        var components = List<TypeId>()
        let ok_dt = types.effect_value_type(outcome.ok)
        let err_dt = types.effect_value_type(outcome.err)
        let ok = canonical_id(mut types, type_id(ok_dt))
        let err = canonical_id(mut types, type_id(err_dt))
        { let copied0 = ok; components.push(copied0) }
        { let copied0 = err; components.push(copied0) }
        return types.structural(AggregateKind.Outcome, take components)
    }
    if types.is_view(ty) {
        let payload = types.view(ty).payload
        let mapped = canonical_id(mut types, payload)
        if mapped.index != payload.index {
            return types.view_type(mapped, types.view(ty).mode, types.view(ty).lifetime)
        }
        return ty
    }
    if types.is_optional(ty) && types.is_product(ty) && types.product(ty).components.len() == 1usize {
        let inner = types.product(ty).components[0usize]
        let mapped = canonical_id(mut types, inner)
        if mapped.index != inner.index {
            var components = List<TypeId>()
            { let copied0 = mapped; components.push(copied0) }
            return types.structural(AggregateKind.Optional, take components)
        }
        return ty
    }
    if types.is_outcome(ty) && types.is_product(ty) && types.product(ty).components.len() == 2usize {
        let c0 = types.product(ty).components[0usize]
        let c1 = types.product(ty).components[1usize]
        let ok = canonical_id(mut types, c0)
        let err = canonical_id(mut types, c1)
        if ok.index != c0.index || err.index != c1.index {
            var components = List<TypeId>()
            { let copied0 = ok; components.push(copied0) }
            { let copied0 = err; components.push(copied0) }
            return types.structural(AggregateKind.Outcome, take components)
        }
        return ty
    }
    ty
}

pub parent fn canonical(mut types: nylon_types.TypeStore, value: DataType): TypeId {
    canonical_id(mut types, type_id(value))
}

pub parent fn type_id(value: DataType): TypeId {
    match value { DataType.Store(ty) => ty }
}

pub parent fn node(read source: SourceFile, id: NodeId): SyntaxNode { source.syntax.nodes[id.index as usize] }

pub parent fn arity(item: SyntaxNode): usize { (item.children.end - item.children.begin) as usize }

pub parent fn text(read source: SourceFile, span: Span): List<u8> {
    source.bytes.as_slice()[span.begin as usize..span.end as usize].to_vec()
}

pub parent fn operator_text(read source: SourceFile, item: SyntaxNode): List<u8> {
    if let present(token) = item.operation { return text(source, source.syntax.tokens[token as usize].span) }
    List<u8>()
}

pub parent fn is_identifier(read name: List<u8>): bool {
    if name.is_empty() { return false }
    for index in 0usize..name.len() {
        let byte = name[index]
        let letter = (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || byte == b'_' || byte >= 128u8
        let digit = byte >= b'0' && byte <= b'9'
        if !letter && !(digit && index > 0usize) { return false }
    }
    true
}

pub parent fn reference(mode: ParameterMode): bool {
    match mode { ParameterMode.Read | ParameterMode.Mut => true, _ => false }
}

// Whether the parsed declaration carries a modifier token with spelling `word`.
pub parent fn declared_with(read source: SourceFile, declaration: SyntaxNode, read word: [u8]): bool {
    for index in 0usize..arity(declaration) {
        let part = node(source, child(source.syntax, declaration, index))
        if part.kind.is(NodeKind.Modifier) && text(source, part.span).as_slice() == word { return true }
    }
    false
}

pub parent fn remap_cell_type(read cell_remap: Map<u32, TypeId>, mut types: nylon_types.TypeStore, ty: TypeId): TypeId {
    if ty.is_unknown() || cell_remap.is_empty() { return ty }
    if let present(mapped) = cell_remap.get(ty.index) { return *mapped }
    if types.is_view(ty) {
        let payload = types.view(ty).payload
        let mapped = remap_cell_type(cell_remap, mut types, payload)
        if mapped.index != payload.index {
            return types.view_type(mapped, types.view(ty).mode, types.view(ty).lifetime)
        }
    }
    if types.is_optional(ty) && types.is_product(ty) && types.product(ty).components.len() == 1usize {
        let inner = types.product(ty).components[0usize]
        let mapped = remap_cell_type(cell_remap, mut types, inner)
        if mapped.index != inner.index {
            var comps = List<TypeId>()
            comps.push(mapped)
            return types.structural(AggregateKind.Optional, take comps)
        }
    }
    if types.is_product(ty) && (if let AggregateKind.Outcome = types.product(ty).kind { true } else { false }) &&
        types.product(ty).components.len() == 2usize {
        let ok = types.product(ty).components[0usize]
        let err = types.product(ty).components[1usize]
        let mapped_ok = remap_cell_type(cell_remap, mut types, ok)
        let mapped_err = remap_cell_type(cell_remap, mut types, err)
        if mapped_ok.index != ok.index || mapped_err.index != err.index {
            var comps = List<TypeId>()
            comps.push(mapped_ok)
            comps.push(mapped_err)
            return types.structural(AggregateKind.Outcome, take comps)
        }
    }
    ty
}

fn unwrap_type_wrappers(read source: SourceFile, id: NodeId): SyntaxNode {
    var current = node(source, id)
    var steps = 0usize
    while steps < 8usize && (current.kind.is(NodeKind.TypeGroup) || current.kind.is(NodeKind.TypeSources)) && arity(current) >= 1usize {
        current = node(source, child(source.syntax, current, 0usize))
        steps += 1usize
    }
    current
}

fn parameter_has_explicit_borrow_type(read source: SourceFile, parameter: SyntaxNode, name_index: usize): bool {
    if name_index + 1usize >= arity(parameter) { return false }
    unwrap_type_wrappers(source, child(source.syntax, parameter, name_index + 1usize)).kind.is(NodeKind.TypeBorrow)
}

fn optional_borrow_return_mode(read source: SourceFile, declaration: SyntaxNode): ParameterMode? {
    var seen_params = false
    for index in 0usize..arity(declaration) {
        let part_id = child(source.syntax, declaration, index)
        let part = node(source, part_id)
        if part.kind.is(NodeKind.Parameters) { seen_params = true; continue }
        if !seen_params { continue }
        let unwrapped = unwrap_type_wrappers(source, part_id)
        if unwrapped.kind.is(NodeKind.TypeOptional) && arity(unwrapped) >= 1usize {
            let inner = unwrap_type_wrappers(source, child(source.syntax, unwrapped, 0usize))
            if inner.kind.is(NodeKind.TypeBorrow) {
                let op = operator_text(source, inner)
                return present(if op.as_slice() == b"mut" { ParameterMode.Mut } else { ParameterMode.Read })
            }
        }
    }
    none
}

fn build_signature(read source: SourceFile, read signature: frontend.Function, read param_types: List<DataType>,
    ret_type: DataType, err_type: DataType?, variadic: bool, read cell_remap: Map<u32, TypeId>,
    mut types: nylon_types.TypeStore): Signature {
    var names = List<List<u8>>()
    var modes = List<ParameterMode>()
    var explicit_borrow = List<bool>()
    let declaration = node(source, signature.declaration)
    for index in 0usize..arity(declaration) {
        let list = node(source, child(source.syntax, declaration, index))
        if !list.kind.is(NodeKind.Parameters) { continue }
        for position in 0usize..arity(list) {
            let parameter = node(source, child(source.syntax, list, position))
            if arity(parameter) == 0usize { continue }
            // `receiver read self: Self` puts the `receiver` modifier ahead of the name.
            var first = 0usize
            while first + 1usize < arity(parameter) && node(source, child(source.syntax, parameter, first)).kind.is(NodeKind.Modifier) { first += 1usize }
            let name = node(source, child(source.syntax, parameter, first))
            names.push(text(source, name.span))
            let spelled = operator_text(source, parameter)
            modes.push(if spelled.as_slice() == b"read" { ParameterMode.Read } else if spelled.as_slice() == b"mut" { ParameterMode.Mut } else if spelled.as_slice() == b"take" { ParameterMode.Take } else { ParameterMode.Value })
            explicit_borrow.push(parameter_has_explicit_borrow_type(source, parameter, first))
        }
    }
    var parameters = List<Parameter>()
    let receivers = if param_types.len() > names.len() { param_types.len() - names.len() } else { 0usize }
    for index in 0usize..param_types.len() {
        let canon_ty = canonical(mut types, param_types[index])
        var ty = remap_cell_type(cell_remap, mut types, canon_ty)
        var name = b"self".to_vec()
        var mode = ParameterMode.Value
        var has_explicit_borrow = false
        if index < receivers {
            // An implicit receiver is read unless declared otherwise; only a copy value is passed as is.
            mode = if declared_with(source, declaration, b"take") { ParameterMode.Take } else if declared_with(source, declaration, b"mut") { ParameterMode.Mut } else if types.is_view(ty) || fat_pair(types, ty) || !types.is_copy(ty) { ParameterMode.Read } else { ParameterMode.Value }
        } else if index - receivers < names.len() {
            name = names[index - receivers].as_slice().to_vec()
            mode = modes[index - receivers]
            has_explicit_borrow = explicit_borrow[index - receivers]
        }
        // Undecorated non-copy parameter `x: T` is `read x: T`, whether the frontend
        // lowered its type to `View(T, Read)` or left it as `T`.
        var undecorated_non_copy = false
        if !signature.is_c_import() && index >= receivers && !has_explicit_borrow &&
            (if let ParameterMode.Value = mode { true } else { false }) {
            if types.is_view(ty) && (if let ParameterMode.Read = types.view(ty).mode { true } else { false }) &&
                !types.is_copy(types.view(ty).payload) {
                mode = ParameterMode.Read
                undecorated_non_copy = true
            } else if !types.is_view(ty) && !types.is_erased(ty) &&
                !types.erased_of(DataType.Store(ty)).is_present() &&
                !fat_pair(types, ty) &&
                !types.byte_slice_pointer_of(DataType.Store(ty)).is_present() &&
                !types.is_copy(ty) {
                mode = ParameterMode.Read
                undecorated_non_copy = true
            }
        }
        // A reference parameter's local holds the payload itself.
        // A receiver (implicit or explicit `self`) or undecorated non-copy parameter keeps its
        // reference mode even when its type is spelled without a view.
        let explicit_receiver = index == 0usize && name.as_slice() == b"self".as_slice()
        if reference(mode) && types.is_view(ty) { ty = types.view(ty).payload } else if reference(mode) && index >= receivers && !explicit_receiver && !undecorated_non_copy { mode = ParameterMode.Value }
        parameters.push(Parameter(take name, ty, mode))
    }
    let raw_result = canonical(mut types, ret_type)
    var result = remap_cell_type(cell_remap, mut types, raw_result)
    // Restore erased `(read/mut T from ...)?` optional-view return types specialized to `Optional<T>`.
    if types.is_optional(result) && types.is_product(result) && types.product(result).components.len() == 1usize {
        let inner = types.product(result).components[0usize]
        if !types.is_view(inner) && !view_like(types, inner),
            let present(rmode) = optional_borrow_return_mode(source, declaration) {
            var comps = List<TypeId>()
            comps.push(types.view_type(inner, rmode))
            result = types.structural(AggregateKind.Optional, take comps)
        }
    }
    var error = TypeId.unknown()
    if let present(thrown) = err_type {
        let raw_error = canonical(mut types, thrown)
        error = remap_cell_type(cell_remap, mut types, raw_error)
        var components = List<TypeId>()
        { let copied0 = result; components.push(copied0) }
        { let copied0 = error; components.push(copied0) }
        result = types.structural(AggregateKind.Outcome, take components)
    }
    let has_recv = receivers > 0usize || (!parameters.is_empty() && parameters[0usize].name.as_slice() == b"self")
    Signature(take parameters, result, error, has_recv, variadic)
}

pub parent fn declared_signature(read source: SourceFile, read signature: frontend.Function, read cell_remap: Map<u32, TypeId>,
    mut types: nylon_types.TypeStore): Signature {
    let variadic = if let present(sym) = signature.c_symbol.as_view() { sym.variadic } else { false }
    build_signature(source, signature, signature.parameters, signature.result, signature.error, variadic, cell_remap, mut types)
}

pub parent fn async_poll_signature(read source: SourceFile, read signature: frontend.Function, read body_params: List<DataType>,
    body_result: DataType, body_error: DataType?, read cell_remap: Map<u32, TypeId>,
    mut types: nylon_types.TypeStore): Signature {
    build_signature(source, signature, body_params, body_result, body_error, false, cell_remap, mut types)
}

pub parent fn empty_function(read signature: Signature, read source: frontend.Function, span: Span): BorrowFunction {
    var locals = List<BorrowLocal>()
    for index in 0usize..signature.parameters.len() {
        let parameter = read signature.parameters[index]
        locals.push(BorrowLocal(parameter.name.as_slice().to_vec(), parameter.ty,
            if let ParameterMode.Mut = parameter.mode { true } else { false }, span, parameter.mode, 0usize, index as u32,
            false, 0usize))
    }
    var parents = List<usize?>()
    parents.push(none)
    BorrowFunction(List<u8>(), signature.result, signature.parameters.len(), take locals,
        List<BorrowBlock>(), take parents, List<usize>(), List<usize>(), List<WithinFlow>(), false, false, true,
        source.unsafe_call, span, 0usize, TypeId.unknown(), none, List<usize>(), source.is_c_import(),
        List<TypeId>(), List<usize>(), source.exported)
}

// A byte view lowered to its pointer-and-length product.
pub parent fn raw_byte_product(read types: nylon_types.TypeStore, ty: TypeId): bool {
    if !types.is_product(ty) { return false }
    types.product(ty).name.as_slice() == b"<read_bytes>".as_slice() || types.product(ty).name.as_slice() == b"<raw_bytes>".as_slice() ||
        types.product(ty).name.as_slice() == b"<slice>".as_slice() || types.product(ty).name.as_slice() == b"<slice_u8>".as_slice()
}

// A view lowered to a `{ data: ptr, len }` product, such as `<text>` or `<slice>`.
pub parent fn fat_pair(read types: nylon_types.TypeStore, ty: TypeId): bool {
    if !types.is_product(ty) { return false }
    let record = read types.product(ty)
    if record.name.is_empty() || record.name[0usize] != b'<' || record.fields.len() != 2usize { return false }
    types.is_pointer(record.fields[0usize].ty) && record.fields[1usize].ty.index == TypeId.usize().index
}

// The names after `from` in a function's result and effect, between its parameters and body.
fn declared_origins(read file: SourceFile, read source: frontend.Function): List<List<u8>> {
    var names = List<List<u8>>()
    let declaration = node(file, source.declaration)
    var start: u32? = none
    for index in 0usize..arity(declaration) {
        let part = node(file, child(file.syntax, declaration, index))
        if part.kind.is(NodeKind.Parameters) { start = present(part.span.end) }
    }
    let present(begin) = start else { return names }
    let end = if source.body.index != source.declaration.index { node(file, source.body).span.begin } else { declaration.span.end }
    if end <= begin || end as usize > file.bytes.len() { return names }
    let spelled = read file.bytes.as_slice()[begin as usize..end as usize]
    var at = 0usize
    while at < spelled.len() {
        let byte = spelled[at]
        let letter = (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || byte == b'_' || (byte >= b'0' && byte <= b'9')
        if !letter { at += 1usize; continue }
        let first = at
        while at < spelled.len() {
            let next = spelled[at]
            if !((next >= b'a' && next <= b'z') || (next >= b'A' && next <= b'Z') || next == b'_' || (next >= b'0' && next <= b'9')) { break }
            at += 1usize
        }
        if spelled[first..at].to_vec().as_slice() != b"from".as_slice() { continue }
        while at < spelled.len() && (spelled[at] == b' ' || spelled[at] == b'\t' || spelled[at] == b'\n' || spelled[at] == b'\r') { at += 1usize }
        if at < spelled.len() && spelled[at] == b'(' {
            at += 1usize
            while at < spelled.len() && spelled[at] != b')' {
                let c = spelled[at]
                let id_ch = (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z') || c == b'_' || (c >= b'0' && c <= b'9')
                if !id_ch { at += 1usize; continue }
                let id_start = at
                while at < spelled.len() {
                    let next = spelled[at]
                    if !((next >= b'a' && next <= b'z') || (next >= b'A' && next <= b'Z') || next == b'_' || (next >= b'0' && next <= b'9')) { break }
                    at += 1usize
                }
                names.push(spelled[id_start..at].to_vec())
            }
            if at < spelled.len() && spelled[at] == b')' { at += 1usize }
        } else if at < spelled.len() {
            let c = spelled[at]
            let id_ch = (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z') || c == b'_' || (c >= b'0' && c <= b'9')
            if id_ch {
                let id_start = at
                while at < spelled.len() {
                    let next = spelled[at]
                    if !((next >= b'a' && next <= b'z') || (next >= b'A' && next <= b'Z') || next == b'_' || (next >= b'0' && next <= b'9')) { break }
                    at += 1usize
                }
                names.push(spelled[id_start..at].to_vec())
            }
        }
    }
    names
}

// Whether a function's result spelling names a region (`Borrowed<region self>`): such a result
// borrows its inputs even where its erased type only looks static.
fn spells_region(read file: SourceFile, read source: frontend.Function): bool {
    let declaration = node(file, source.declaration)
    var start: u32? = none
    for index in 0usize..arity(declaration) {
        let part = node(file, child(file.syntax, declaration, index))
        if part.kind.is(NodeKind.Parameters) { start = present(part.span.end) }
    }
    let present(begin) = start else { return true }
    let end = if source.body.index != source.declaration.index { node(file, source.body).span.begin } else { declaration.span.end }
    if end <= begin || end as usize > file.bytes.len() { return true }
    let spelled = read file.bytes.as_slice()[begin as usize..end as usize]
    var at = 0usize
    while at < spelled.len() {
        let byte = spelled[at]
        let letter = (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || byte == b'_' || (byte >= b'0' && byte <= b'9')
        if !letter { at += 1usize; continue }
        let first = at
        while at < spelled.len() {
            let next = spelled[at]
            if !((next >= b'a' && next <= b'z') || (next >= b'A' && next <= b'Z') || next == b'_' || (next >= b'0' && next <= b'9')) { break }
            at += 1usize
        }
        if spelled[first..at].to_vec().as_slice() == b"region".as_slice() { return true }
    }
    false
}

// Which parameters a returned view may come from.
pub parent fn result_sources(mut function: BorrowFunction, read file: SourceFile, read source: frontend.Function, read types: nylon_types.TypeStore): Unit {
    // A result spelled `from self`, `from static`, `from <parameter>`, or `from (a, b)` names its sources.
    // Check declared origins before `source.result_source`, which records only a single parameter.
    let origins = declared_origins(file, source)
    if !origins.is_empty() {
        var named = List<usize>()
        var resolved = true
        for index in 0usize..origins.len() {
            if origins[index].as_slice() == b"static".as_slice() { continue }
            var found = false
            for slot in 0usize..function.parameters {
                if function.locals[slot].name.as_slice() == origins[index].as_slice() {
                    { let copied0 = slot; named.push(copied0) }
                    found = true
                    break
                }
            }
            if !found { resolved = false }
        }
        if resolved {
            function.result_sources = take named
            return
        }
    }
    // Results with no view in their type may still be one in representation (a nullable pointer for an
    // optional view, `<read_bytes>` or `<text>` for a byte view), so every result gets its sources.
    if let present(declared) = source.result_source {
        function.result_sources.push(declared + 0usize)
        return
    }
    // With no declared source, a result that is not itself a view takes its regions from the views
    // carried inside a borrowed input (an iterator's `next` result), not from that input's own borrow.
    // A source spelled with a region name, such as `from r`, also names a region carried inside an input.
    let carried_only = !view_like(types, function.result) || !origins.is_empty()
    let erased = origins.is_empty() && erased_only(types, function.result)
    // A result whose only views are static (a diagnostic's `read Text from static` message) links no
    // input to the result; the callee side drops such returns too (borrow_origins `returned`).
    // A declared result type with no region parameters (`Parsed` holding `Diag { read Text from static }`
    // in a list) can hold only static views, though their regions are left unwritten in its fields.
    // The second kind also covers an outcome whose only views are the erased payloads of a region-free
    // error (`io.Error`): those are static by declaration too. Callers then drop the whole result's
    // returned paths (borrow_origins `apply_returns`), so it must keep any spelled region out.
    if origins.is_empty() && !function.result.is_unknown() && !mentions_parameter(types, function.result, 0u32) &&
        ((static_views_only(types, function.result) && !erased_only(types, function.result)) ||
            (only_static_views(function.result, types) && !spells_region(file, source))) { return }
    // A result with no view, no erased payload and no type parameter, in type or in lowered form,
    // carries nothing borrowed from its inputs, as in the seed's region pass.
    if origins.is_empty() && !function.result.is_unknown() && !lowered_view(types, function.result, 0u32) &&
        !types.contains_views(function.result, true) && !mentions_parameter(types, function.result, 0u32) { return }
    for index in 0usize..function.parameters {
        let ty = function.locals[index].ty
        if erased && !holds_payload(types, ty) { continue }
        if reference(function.locals[index].mode) || types.is_view(ty) || types.contains_views(ty, true) ||
            native_view(types, ty) || fat_pair(types, ty) {
            function.result_sources.push(index + 0usize)
            if carried_only && reference(function.locals[index].mode) && types.contains_views(ty, true) {
                function.result_contents.push(index + 0usize)
            }
        }
    }
}

fn is_ident_byte(byte: u8): bool {
    (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || (byte >= b'0' && byte <= b'9') || byte == b'_'
}

fn is_space_byte(byte: u8): bool {
    byte == b' ' || byte == b'\t' || byte == b'\n' || byte == b'\r'
}

fn trimmed_bytes(read bytes: [u8]): List<u8> {
    var start = 0usize
    var stop = bytes.len()
    while start < stop && is_space_byte(bytes[start]) { start += 1usize }
    while stop > start && is_space_byte(bytes[stop - 1usize]) { stop -= 1usize }
    bytes[start..stop].to_vec()
}

fn extract_within_regions(read bytes: [u8]): List<List<u8>> {
    var regions = List<List<u8>>()
    var at = 0usize
    while at < bytes.len() {
        if !is_ident_byte(bytes[at]) { at += 1usize; continue }
        let first = at
        while at < bytes.len() && is_ident_byte(bytes[at]) { at += 1usize }
        if (read bytes[first..at]) != b"Within" { continue }
        var pos = at
        while pos < bytes.len() && is_space_byte(bytes[pos]) { pos += 1usize }
        if pos >= bytes.len() || bytes[pos] != b'<' { continue }
        pos += 1usize
        while pos < bytes.len() && is_space_byte(bytes[pos]) { pos += 1usize }
        let kw_start = pos
        while pos < bytes.len() && is_ident_byte(bytes[pos]) { pos += 1usize }
        if (read bytes[kw_start..pos]) != b"region" { continue }
        while pos < bytes.len() && is_space_byte(bytes[pos]) { pos += 1usize }
        let reg_start = pos
        while pos < bytes.len() && is_ident_byte(bytes[pos]) { pos += 1usize }
        if pos == reg_start || (read bytes[reg_start..pos]) == b"static" { continue }
        var close = pos
        while close < bytes.len() && is_space_byte(bytes[close]) { close += 1usize }
        if close < bytes.len() && bytes[close] == b'>' {
            regions.push(bytes[reg_start..pos].to_vec())
        }
    }
    regions
}

fn slice_mentions_region(read bytes: [u8], read reg: [u8]): bool {
    var at = 0usize
    while at < bytes.len() {
        if !is_ident_byte(bytes[at]) { at += 1usize; continue }
        let first = at
        while at < bytes.len() && is_ident_byte(bytes[at]) { at += 1usize }
        let word = read bytes[first..at]
        if word != b"region" && word != b"from" { continue }
        var pos = at
        while pos < bytes.len() && is_space_byte(bytes[pos]) { pos += 1usize }
        if pos < bytes.len() && bytes[pos] == b'(' {
            pos += 1usize
            while pos < bytes.len() && bytes[pos] != b')' {
                if !is_ident_byte(bytes[pos]) { pos += 1usize; continue }
                let id_start = pos
                while pos < bytes.len() && is_ident_byte(bytes[pos]) { pos += 1usize }
                if (read bytes[id_start..pos]) == reg { return true }
            }
        } else {
            let id_start = pos
            while pos < bytes.len() && is_ident_byte(bytes[pos]) { pos += 1usize }
            if pos > id_start && (read bytes[id_start..pos]) == reg { return true }
        }
    }
    false
}

// Records `(source, target)` parameter pairs permitted by `Within<region r>` bounds.
pub parent fn compute_within_flows(mut function: BorrowFunction, read file: SourceFile, read source: frontend.Function): Unit {
    if function.parameters < 2usize { return }
    let declaration = node(file, source.declaration)
    var subjects = List<List<u8>>()
    var regions = List<List<u8>>()
    var params_node: NodeId? = none
    for index in 0usize..arity(declaration) {
        let cid = child(file.syntax, declaration, index)
        let part = node(file, cid)
        if part.kind.is(NodeKind.Parameters) { params_node = present(cid) }
        else if part.kind.is(NodeKind.GenericParameters) {
            for g in 0usize..arity(part) {
                let gp = node(file, child(file.syntax, part, g))
                if arity(gp) < 2usize { continue }
                let subj = text(file, node(file, child(file.syntax, gp, 0usize)).span)
                for b in 1usize..arity(gp) {
                    let bnode = node(file, child(file.syntax, gp, b))
                    if !bnode.kind.is(NodeKind.Bounds) { continue }
                    let found = extract_within_regions(read file.bytes.as_slice()[bnode.span.begin as usize..bnode.span.end as usize])
                    for ri in 0usize..found.len() {
                        subjects.push(subj.as_slice().to_vec())
                        regions.push(found[ri].as_slice().to_vec())
                    }
                }
            }
        } else if part.kind.is(NodeKind.Constraints) {
            for c in 0usize..arity(part) {
                let cn = node(file, child(file.syntax, part, c))
                if arity(cn) < 2usize { continue }
                let snode = node(file, child(file.syntax, cn, 0usize))
                let subj = trimmed_bytes(read file.bytes.as_slice()[snode.span.begin as usize..snode.span.end as usize])
                let bnode = node(file, child(file.syntax, cn, 1usize))
                if !bnode.kind.is(NodeKind.Bounds) { continue }
                let found = extract_within_regions(read file.bytes.as_slice()[bnode.span.begin as usize..bnode.span.end as usize])
                for ri in 0usize..found.len() {
                    subjects.push(subj.as_slice().to_vec())
                    regions.push(found[ri].as_slice().to_vec())
                }
            }
        }
    }
    if subjects.is_empty() { return }
    var param_spans = List<(usize, usize)?>()
    for _ in 0usize..function.parameters { var empty: (usize, usize)? = none; param_spans.push(empty) }
    if let present(pid) = params_node {
        let plist = node(file, pid)
        for pi in 0usize..arity(plist) {
            let pnode = node(file, child(file.syntax, plist, pi))
            var pname_id: NodeId? = none
            var ptype_id: NodeId? = none
            for ci in 0usize..arity(pnode) {
                let ch = child(file.syntax, pnode, ci)
                let ck = node(file, ch).kind
                if ck.is(NodeKind.Modifier) || ck.is(NodeKind.DefaultValue) { continue }
                if pname_id.is_none() { pname_id = present(ch) }
                else if ptype_id.is_none() { ptype_id = present(ch) }
            }
            if let present(nid) = pname_id {
                if let present(tid) = ptype_id {
                    let pname = text(file, node(file, nid).span)
                    let tspan = node(file, tid).span
                    for slot in 0usize..function.parameters {
                        if function.locals[slot].name.as_slice() == pname.as_slice() {
                            param_spans[slot] = present((tspan.begin as usize, tspan.end as usize))
                            break
                        }
                    }
                }
            }
        }
    }
    var owner_header: (usize, usize)? = none
    if function.locals[0usize].name.as_slice() == b"self".as_slice() && param_spans[0usize].is_none() {
        var best_begin = 0u32
        var found_owner = false
        for ni in 0usize..file.syntax.nodes.len() {
            let n = file.syntax.nodes[ni]
            if (n.kind.is(NodeKind.Extension) || n.kind.is(NodeKind.Product)) &&
                n.span.begin <= declaration.span.begin && declaration.span.end <= n.span.end {
                if !found_owner || n.span.begin >= best_begin {
                    best_begin = n.span.begin
                    found_owner = true
                }
            }
        }
        if found_owner && best_begin < declaration.span.begin {
            owner_header = present((best_begin as usize, declaration.span.begin as usize))
        }
    }
    for pair in 0usize..subjects.len() {
        let subj = read subjects[pair]
        let reg = read regions[pair]
        for src in 0usize..function.parameters {
            let present((sb, se)) = param_spans[src] else { continue }
            let stype = trimmed_bytes(read file.bytes.as_slice()[sb..se])
            if stype.as_slice() != subj.as_slice() { continue }
            for dst in 0usize..function.parameters {
                if dst == src { continue }
                let target_span = if let present(sp) = param_spans[dst] { present(sp) }
                    else if dst == 0usize { owner_header } else { none }
                let present((tb, te)) = target_span else { continue }
                if !slice_mentions_region(read file.bytes.as_slice()[tb..te], reg.as_slice()) { continue }
                var exists = false
                for existing in 0usize..function.within_flows.len() {
                    let f = function.within_flows[existing]
                    if f.source == src && f.target == dst { exists = true; break }
                }
                if !exists { function.within_flows.push(WithinFlow(src + 0usize, dst + 0usize)) }
            }
        }
    }
}

// A result that holds no view, only erased payloads (an `Error` with a `Heap<any CoreError>`), can carry
// nothing borrowed from an input but the erased payloads that input holds, as in the seed's region pass.
pub parent fn erased_only(read types: nylon_types.TypeStore, ty: TypeId): bool {
    !view_like(types, ty) && !types.contains_views(ty, false) && types.contains_views(ty, true) && !mentions_parameter(types, ty, 0u32)
}

// Whether a value of this type, or the referent of this view, may hold an erased payload or a view.
pub parent fn holds_payload(read types: nylon_types.TypeStore, ty: TypeId): bool {
    let inner = if types.is_view(ty) { types.view(ty).payload } else { ty }
    types.contains_views(inner, true) || mentions_parameter(types, inner, 0u32)
}

// Each type is looked at once: a deep but finite type (an outcome of a list of records holding
// optional spans) is answered in full, and a recursive one ends where it repeats.
pub parent fn mentions_parameter(read types: nylon_types.TypeStore, ty: TypeId, depth: u32): bool {
    var seen = List<TypeId>()
    mentions_parameter_in(types, ty, depth, mut seen)
}

pub parent fn seen_type(mut seen: List<TypeId>, ty: TypeId): bool {
    for index in 0usize..seen.len() {
        if seen[index].index == ty.index { return true }
    }
    { let copied0 = ty; seen.push(copied0) }
    false
}

fn mentions_parameter_in(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, mut seen: List<TypeId>): bool {
    if depth > 64u32 { return true }
    if types.is_parameter(ty) { return true }
    if seen_type(mut seen, ty) { return false }
    if types.is_view(ty) { return mentions_parameter_in(types, types.view(ty).payload, depth + 1u32, mut seen) }
    if types.is_pointer(ty) { return mentions_parameter_in(types, types.pointer(ty).payload, depth + 1u32, mut seen) }
    if types.is_slice(ty) { return mentions_parameter_in(types, types.slice(ty).element, depth + 1u32, mut seen) }
    if !types.is_product(ty) { return false }
    let record = read types.product(ty)
    for argument in record.generic_arguments.as_slice() { if mentions_parameter_in(types, argument, depth + 1u32, mut seen) { return true } }
    for component in record.components.as_slice() { if mentions_parameter_in(types, component, depth + 1u32, mut seen) { return true } }
    for field in record.fields.as_slice() { if mentions_parameter_in(types, field.ty, depth + 1u32, mut seen) { return true } }
    false
}

// A view in lowered form here or inside an optional, outcome or tuple built around it.
pub parent fn lowered_view(read types: nylon_types.TypeStore, ty: TypeId, depth: u32): bool {
    var seen = List<TypeId>()
    lowered_view_in(types, ty, depth, mut seen)
}

pub parent fn native_view(read types: nylon_types.TypeStore, ty: TypeId): bool {
    let dt = DataType.Store(ty)
    types.text_backing_of(dt).is_present() || types.mutable_bytes_of(dt).is_present() ||
        types.tracked_slice_of(dt).is_present() || types.region_product_of(dt).is_present() ||
        types.exclusive_byte_descriptor_of(dt).is_present() || types.read_byte_product_of(dt).is_present() ||
        types.byte_slice_pointer_of(dt).is_present() || types.erased_of(dt).is_present()
}

fn lowered_view_in(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, mut seen: List<TypeId>): bool {
    if depth > 64u32 { return true }
    if view_like(types, ty) || native_view(types, ty) { return true }
    if !types.is_product(ty) { return false }
    if seen_type(mut seen, ty) { return false }
    let record = read types.product(ty)
    for component in record.components.as_slice() { if lowered_view_in(types, component, depth + 1u32, mut seen) { return true } }
    for argument in record.generic_arguments.as_slice() { if lowered_view_in(types, argument, depth + 1u32, mut seen) { return true } }
    false
}

// A view, or a type that is one in its lowered form: a pointer or a byte or text view product.
pub parent fn view_like(read types: nylon_types.TypeStore, ty: TypeId): bool {
    if types.is_view(ty) || types.is_pointer(ty) { return true }
    if !types.is_product(ty) { return false }
    if (if let AggregateKind.Optional = types.product(ty).kind { true } else { false }) && types.product(ty).components.len() == 1usize {
        return view_like(types, types.product(ty).components[0usize])
    }
    fat_pair(types, ty)
}
