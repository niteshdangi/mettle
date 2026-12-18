// Lowers checked bodies to the borrow IR, following bootstrap/lowering. A body
// using a construct not handled here is reported as a gap, never passed silently.
import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import alloc.string.String
import nylon_foundation.Span
import nylon_frontend.{ AsyncKind, Binding, BodyFacts, CheckedModule, FunctionBodyState, SourceFile, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.borrow_ir.{ BorrowBlock, BorrowExit, BorrowFunction, BorrowInstruction, BorrowLocal, BorrowOp,
    BorrowProgram, BorrowStatic, BorrowTerminator, BorrowValue, Destructor, Place, Projection, ValueAccess,
    WithinFlow, projected_type }
import nylon_ir.borrow_views.{ static_view, only_static_views, view_paths }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, ProductId, SliceBacking }
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeField, TypeId }
import super.{ child, value_type }

pub copy type Unsupported { pub span: Span; pub code: u32 }

const DEPTH_LIMIT: usize = 200usize

// `fields` leads from the local to what the name denotes: a capture lives in the environment.
type Named { name: List<u8>; local_id: usize; fields: List<Projection> }
type LoopTargets {
    header: usize
    done: usize
    depth: usize
    name: List<u8>
    values: List<BorrowValue>
    blocks: List<usize>
}
type Parameter { name: List<u8>; ty: TypeId; mode: ParameterMode }
// `result` is the whole outcome for a throwing function; `error` is unknown otherwise.
type Signature { parameters: List<Parameter>; result: TypeId; error: TypeId; has_receiver: bool; variadic: bool }

type Lowering {
    function: BorrowFunction
    current: usize
    live: bool
    scopes: List<usize>
    names: List<Named>
    loops: List<LoopTargets>
    order: u32
    depth: usize
    // Whether the place being lowered is about to be written or borrowed exclusively.
    exclusive: bool
    error: TypeId
    // Bodies of the closures met so far; closure `n` is function `closure_base + n`.
    closures: List<BorrowFunction>
    closure_base: usize
    closure_nodes: List<u32>
    closure_indices: List<usize>
    closure_signatures: List<Signature>
    // Names from this index on already have a local: a later or-alternative stores into it.
    reuse_from: usize?
}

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

fn canonical(mut types: nylon_types.TypeStore, value: DataType): TypeId {
    canonical_id(mut types, type_id(value))
}

fn type_id(value: DataType): TypeId {
    match value { DataType.Store(ty) => ty }
}

fn node(read source: SourceFile, id: NodeId): SyntaxNode { source.syntax.nodes[id.index as usize] }

fn arity(item: SyntaxNode): usize { (item.children.end - item.children.begin) as usize }

fn text(read source: SourceFile, span: Span): List<u8> {
    source.bytes.as_slice()[span.begin as usize..span.end as usize].to_vec()
}

fn operator_text(read source: SourceFile, item: SyntaxNode): List<u8> {
    if let present(token) = item.operation { return text(source, source.syntax.tokens[token as usize].span) }
    List<u8>()
}

fn is_identifier(read name: List<u8>): bool {
    if name.is_empty() { return false }
    for index in 0usize..name.len() {
        let byte = name[index]
        let letter = (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || byte == b'_' || byte >= 128u8
        let digit = byte >= b'0' && byte <= b'9'
        if !letter && !(digit && index > 0usize) { return false }
    }
    true
}

fn reference(mode: ParameterMode): bool {
    match mode { ParameterMode.Read | ParameterMode.Mut => true, _ => false }
}

// Whether the parsed declaration carries a modifier token with spelling `word`.
fn declared_with(read source: SourceFile, declaration: SyntaxNode, read word: [u8]): bool {
    for index in 0usize..arity(declaration) {
        let part = node(source, child(source.syntax, declaration, index))
        if part.kind.is(NodeKind.Modifier) && text(source, part.span).as_slice() == word { return true }
    }
    false
}

fn remap_cell_type(read cell_remap: Map<u32, TypeId>, mut types: nylon_types.TypeStore, ty: TypeId): TypeId {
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

fn declared_signature(read source: SourceFile, read signature: frontend.Function, read cell_remap: Map<u32, TypeId>,
    mut types: nylon_types.TypeStore): Signature {
    let variadic = if let present(sym) = signature.c_symbol.as_view() { sym.variadic } else { false }
    build_signature(source, signature, signature.parameters, signature.result, signature.error, variadic, cell_remap, mut types)
}

fn async_poll_signature(read source: SourceFile, read signature: frontend.Function, read body_params: List<DataType>,
    body_result: DataType, body_error: DataType?, read cell_remap: Map<u32, TypeId>,
    mut types: nylon_types.TypeStore): Signature {
    build_signature(source, signature, body_params, body_result, body_error, false, cell_remap, mut types)
}

fn empty_function(read signature: Signature, read source: frontend.Function, span: Span): BorrowFunction {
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
fn raw_byte_product(read types: nylon_types.TypeStore, ty: TypeId): bool {
    if !types.is_product(ty) { return false }
    types.product(ty).name.as_slice() == b"<read_bytes>".as_slice() || types.product(ty).name.as_slice() == b"<raw_bytes>".as_slice() ||
        types.product(ty).name.as_slice() == b"<slice>".as_slice() || types.product(ty).name.as_slice() == b"<slice_u8>".as_slice()
}

// A view lowered to a `{ data: ptr, len }` product, such as `<text>` or `<slice>`.
fn fat_pair(read types: nylon_types.TypeStore, ty: TypeId): bool {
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
fn result_sources(mut function: BorrowFunction, read file: SourceFile, read source: frontend.Function, read types: nylon_types.TypeStore): Unit {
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
fn compute_within_flows(mut function: BorrowFunction, read file: SourceFile, read source: frontend.Function): Unit {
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
fn erased_only(read types: nylon_types.TypeStore, ty: TypeId): bool {
    !view_like(types, ty) && !types.contains_views(ty, false) && types.contains_views(ty, true) && !mentions_parameter(types, ty, 0u32)
}

// Whether a value of this type, or the referent of this view, may hold an erased payload or a view.
fn holds_payload(read types: nylon_types.TypeStore, ty: TypeId): bool {
    let inner = if types.is_view(ty) { types.view(ty).payload } else { ty }
    types.contains_views(inner, true) || mentions_parameter(types, inner, 0u32)
}

// Each type is looked at once: a deep but finite type (an outcome of a list of records holding
// optional spans) is answered in full, and a recursive one ends where it repeats.
fn mentions_parameter(read types: nylon_types.TypeStore, ty: TypeId, depth: u32): bool {
    var seen = List<TypeId>()
    mentions_parameter_in(types, ty, depth, mut seen)
}

fn seen_type(mut seen: List<TypeId>, ty: TypeId): bool {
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
fn lowered_view(read types: nylon_types.TypeStore, ty: TypeId, depth: u32): bool {
    var seen = List<TypeId>()
    lowered_view_in(types, ty, depth, mut seen)
}

fn native_view(read types: nylon_types.TypeStore, ty: TypeId): bool {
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
fn view_like(read types: nylon_types.TypeStore, ty: TypeId): bool {
    if types.is_view(ty) || types.is_pointer(ty) { return true }
    if !types.is_product(ty) { return false }
    if (if let AggregateKind.Optional = types.product(ty).kind { true } else { false }) && types.product(ty).components.len() == 1usize {
        return view_like(types, types.product(ty).components[0usize])
    }
    fat_pair(types, ty)
}

extend Lowering {
    mut fn block(): usize {
        self.function.blocks.push(BorrowBlock(List<BorrowInstruction>(),
            BorrowTerminator(BorrowExit.None, none, 0usize, 0usize, Span(0u32, 0u32, 0u32))))
        self.function.blocks.len() - 1usize
    }

    fn scope(): usize { self.scopes[self.scopes.len() - 1usize] }

    mut fn open_scope(): usize {
        let id = self.function.scope_parents.len()
        self.function.scope_parents.push(present(self.scope()))
        self.scopes.push(id + 0usize)
        id
    }

    mut fn new_id(): usize {
        let id = self.function.values
        self.function.values += 1usize
        id
    }

    mut fn emit(op: BorrowOp, ty: TypeId, access: ValueAccess, take operands: List<BorrowValue>, take place: Place?,
        span: Span): BorrowValue {
        let result = BorrowValue(present(self.new_id()), ty, access)
        if self.live {
            let scope = self.scope()
            self.function.blocks[self.current].instructions.push(BorrowInstruction(op, result, take operands, take place,
                none, span, scope, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(), TypeId.unknown(), false,
                TypeId.unknown(), TypeId.unknown(), none))
        }
        result
    }

    mut fn last(): usize { self.function.blocks[self.current].instructions.len() - 1usize }

    mut fn unit(read types: nylon_types.TypeStore, span: Span): BorrowValue {
        self.emit(BorrowOp.Constant, type_id(DataType.from_scalar(nylon_types.Scalar.Unit)), ValueAccess.Owned,
            List<BorrowValue>(), none, span)
    }

    // Each byte text literal gets its own static storage root, typed as its own array.
    mut fn literal_local(index: usize, ty: TypeId, span: Span): usize {
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(b"<literal>".to_vec(), ty, false, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    // Memory reached through a raw pointer: static storage that may be written, one local per use.
    mut fn unchecked_local(index: usize, ty: TypeId, span: Span): usize {
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(b"<pointee>".to_vec(), ty, true, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    mut fn static_local(index: usize, ty: TypeId, mut_storage: bool, span: Span): usize {
        for slot in 0usize..self.function.locals.len() {
            if self.function.locals[slot].static_storage && self.function.locals[slot].static_index == index {
                if mut_storage { self.function.locals[slot].mutable_binding = true }
                return slot + 0usize
            }
        }
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(List<u8>(), ty, mut_storage, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    mut fn terminate(kind: BorrowExit, value: BorrowValue?, first: usize, second: usize, span: Span): Unit {
        if !self.live { return }
        self.function.blocks[self.current].exit = BorrowTerminator(kind, value, first, second, span)
        self.live = false
    }

    mut fn jump(target: usize, span: Span): Unit { self.terminate(BorrowExit.Jump, none, target, 0usize, span) }

    mut fn enter(block: usize): Unit {
        self.current = block
        self.live = true
    }

    mut fn scope_exit(read types: nylon_types.TypeStore, scope: usize, span: Span): Unit {
        if !self.live { return }
        let _ = self.emit(BorrowOp.ScopeExit, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, span)
        let at = self.last()
        self.function.blocks[self.current].instructions[at].number = scope as i64
    }

    mut fn exit_to(read types: nylon_types.TypeStore, depth: usize, span: Span): Unit {
        var index = self.scopes.len()
        while index > depth {
            index -= 1usize
            self.scope_exit(types, self.scopes[index], span)
        }
    }

    mut fn close_scope(read types: nylon_types.TypeStore, span: Span): Unit {
        let scope = self.scope()
        self.scope_exit(types, scope, span)
        let _ = self.scopes.pop()
    }

    mut fn declare(take name: List<u8>, ty: TypeId, mutable_binding: bool, span: Span): usize {
        let local_id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(name.as_slice().to_vec(), ty, mutable_binding, span, ParameterMode.Value,
            self.scope(), self.order, false, 0usize))
        self.order += 1u32
        self.names.push(Named(take name, local_id + 0usize, List<Projection>()))
        let _ = self.emit(BorrowOp.Declare, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(),
            present(Place.of_local(local_id)), span)
        local_id
    }

    mut fn store(take place: Place, value: BorrowValue, span: Span): Unit {
        var operands = List<BorrowValue>()
        { let copied0 = value; operands.push(copied0) }
        let _ = self.emit(BorrowOp.Store, TypeId.unknown(), ValueAccess.Owned, take operands, present(take place), span)
    }

    fn lookup(read name: List<u8>): Place? {
        var index = self.names.len()
        while index > 0usize {
            index -= 1usize
            if self.names[index].name.as_slice() == name.as_slice() {
                var place = Place.of_local(self.names[index].local_id + 0usize)
                for position in 0usize..self.names[index].fields.len() { place.project(self.names[index].fields[position]) }
                return present(take place)
            }
        }
        none
    }

    fn place_type(read types: nylon_types.TypeStore, read place: Place): TypeId? {
        if place.root < 0i64 { return none }
        projected_type(types, self.function.locals[place.root as usize].ty, place.fields.as_slice())
    }
}

type Context {
    signatures: List<Signature>
    offsets: List<usize>
    // Per erased shape, each method's signature without its receiver.
    erased: List<List<Signature>>
    // The static that stands for byte text literals, after the program's own statics.
    literal_static: usize
    // Maps synthetic core.cell.{RefCell, Ref, RefMut} product TypeIds to structural AggregateKind types.
    cell_remap: Map<u32, TypeId>
    // Signatures of async poll bodies; a call to one passes the pinned future and the context.
    polls: Set<usize>
}

fn fact_type(mut types: nylon_types.TypeStore, read facts: BodyFacts, id: NodeId): TypeId? {
    let present(fact) = facts.expression(id) else { return none }
    let present(ty) = value_type(mut types, fact) else { return none }
    present(canonical(types, ty))
}

fn binding_of(read facts: BodyFacts, id: NodeId): Binding? {
    let present(fact) = facts.expression(id) else { return none }
    fact.binding
}

// The place an expression names, materializing a temporary for other values.
fn lower_place(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): Place throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if let present(found) = state.lookup(name) { return found.duplicate() }
        if let present(binding) = binding_of(facts, id) {
            match binding {
                Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) => {
                    if let present(ty) = fact_type(mut types, facts, id) {
                        let loc = state.static_local(sid, ty, state.exclusive, item.span)
                        return Place.of_local(loc)
                    }
                },
                _ => {}
            }
        }
        // A static item the facts leave unbound and untyped (a static cell passed by reference,
        // such as `stream_state(STDIN_STATE, ...)`) is static storage: a view of it is a static loan.
        if static_binding(facts, id) && static_item_name(name.as_slice()) {
            let ty = fact_type(mut types, facts, id).or(TypeId.unknown())
            return Place.of_local(state.unchecked_local(context.literal_static + 1usize, ty, item.span))
        }
    }
    if item.kind.is(NodeKind.Group) && arity(item) == 1usize {
        return try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    }
    if item.kind.is(NodeKind.Unary) && operator_text(source, item).as_slice() == b"*" {
        var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        // Memory behind a raw pointer is unchecked, as in the seed: reading the pointer is the
        // only tracked use, and what it points at lives outside any local's storage.
        // A byte view's pointer form (`<read_bytes>`, `<raw_bytes>`) is the same raw pointer and length.
        if let present(base) = state.place_type(types, place),
            (types.is_pointer(base) && !types.is_view(base) && !types.byte_slice_pointer_of(DataType.Store(base)).is_present()) ||
            raw_byte_product(types, base) {
            let _ = state.emit(BorrowOp.Load, base, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
            var pointee = if types.is_pointer(base) { types.pointer(base).payload } else { base }
            // A generic callee's `*mut T` leaves the pointee as its own parameter or Unit; the facts know it.
            let unit_index = type_id(DataType.from_scalar(nylon_types.Scalar.Unit)).index
            if pointee.is_unknown() || pointee.index == unit_index || types.is_parameter(pointee) {
                if let present(found) = fact_type(mut types, facts, id), !found.is_unknown(), found.index != unit_index {
                    pointee = found
                } else if let present(found) = fact_type(mut types, facts, child(source.syntax, item, 0usize)),
                    types.is_pointer(found) && !types.is_view(found) {
                    pointee = types.pointer(found).payload
                }
            }
            // Dereferencing an unchecked raw pointer leaves the target unresolved so it neither
            // aliases a shared static local nor falsely marks raw-pointer-backed returns as static.
            let raw_ty = types.pointer_type(pointee, ParameterMode.Mut)
            let slot = state.declare(b"<raw>".to_vec(), raw_ty, false, item.span)
            var raw_place = Place.of_local(slot)
            raw_place.project(Projection.dereference())
            return raw_place
        }
        // A pattern binding of a view's referent already holds the value: `*found` names it as is.
        let derefs = if let present(base) = state.place_type(types, place) { types.is_view(base) || types.is_pointer(base) } else { true }
        if derefs { place.project(Projection.dereference()) }
        return place
    }
    if item.kind.is(NodeKind.Index) && arity(item) == 2usize {
        return try index_place(mut state, source, facts, context, mut types, id)
    }
    // `Shape.Dot`, `Type.CONSTANT`: a member the facts bind to a value names no place of this body.
    let value_member = if item.kind.is(NodeKind.Field) {
        match binding_of(facts, id) {
            present(Binding.ConstructVariant(_) | Binding.EnumVariant(_) | Binding.Constant(_) | Binding.ConstantText(_, _) |
                Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.FunctionAddress(_) | Binding.Function(_)) => true,
            _ => false
        }
    } else { false }
    if item.kind.is(NodeKind.Field) && arity(item) == 2usize && !value_member {
        var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        let present(base) = state.place_type(types, place) else { throw Unsupported(item.span, 369u32) }
        var owner = base
        while types.is_view(owner) || types.is_pointer(owner) {
            place.project(Projection.dereference())
            owner = if types.is_view(owner) { types.view(owner).payload } else { types.pointer(owner).payload }
        }
        if !types.is_product(owner) { throw Unsupported(item.span, 375u32) }
        if let present(binding) = binding_of(facts, id) {
            let bound_idx: usize? = match binding {
                Binding.Project(_, idx) | Binding.ProjectPlace(_, idx) | Binding.LoadField(_, idx) | Binding.ReadResultField(_, idx) | Binding.InitializeResultField(_, idx) => present(idx),
                Binding.TakeProductField(_, _, idx, _) => present(idx),
                _ => none
            }
            if let present(idx) = bound_idx, idx < types.product(owner).fields.len(),
                !types.product(owner).fields[idx].ty.is_unknown() {
                place.project(Projection.field(idx as u32))
                return place
            }
        }
        let member = text(source, node(source, child(source.syntax, item, 1usize)).span)
        for field in 0usize..types.product(owner).fields.len() {
            if types.product(owner).fields[field].name.as_slice() == member.as_slice() {
                if !types.product(owner).fields[field].ty.is_unknown() {
                    place.project(Projection.field(field as u32))
                    return place
                }
                break
            }
        }
        // Numeric tuple field projection (e.g. pair.0, pair.1).
        let field_count = types.product(owner).fields.len()
        if !member.is_empty() && field_count > 0usize {
            let max_idx = field_count - 1usize
            var parsed_idx = 0usize
            var all_digits = true
            for pos in 0usize..member.len() {
                let b = member[pos]
                if b >= b'0' && b <= b'9' {
                    let digit = (b - b'0') as usize
                    if parsed_idx > max_idx / 10usize || (parsed_idx == max_idx / 10usize && digit > max_idx % 10usize) {
                        all_digits = false
                        break
                    }
                    parsed_idx = parsed_idx * 10usize + digit
                } else { all_digits = false; break }
            }
            if all_digits && parsed_idx < field_count,
                !types.product(owner).fields[parsed_idx].ty.is_unknown() {
                place.project(Projection.field(parsed_idx as u32))
                return place
            }
        }
        // A member the borrow types do not spell (such as a builtin's field) stays an opaque part of its owner.
        if let present(member_ty) = fact_type(mut types, facts, id) {
            place.project(Projection.opaque(member_ty))
            return place
        }
        throw Unsupported(item.span, 408u32)
    }
    // Byte text is a static array, as in the seed: a borrow of it is a borrow of static
    // storage and outlives the scope that spelled it.
    if item.kind.is(NodeKind.Text), let present(spelled) = fact_type(mut types, facts, id) {
        let ty = if types.is_view(spelled) { types.view(spelled).payload } else { spelled }
        let local_id = state.literal_local(context.literal_static, ty, item.span)
        return Place.of_local(local_id)
    }
    // The temporary itself is what an exclusive borrow takes; its expression is evaluated as usual.
    let exclusive = state.exclusive
    state.exclusive = false
    let value = try expression(mut state, source, facts, context, mut types, id)
    state.exclusive = exclusive
    let local_id = state.declare(b"<temporary>".to_vec(), value.ty, true, item.span)
    state.store(Place.of_local(local_id), value, item.span)
    Place.of_local(local_id)
}

fn variant_index(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): usize? {
    if !types.is_product(ty) { return none }
    for index in 0usize..types.product(ty).variants.len() {
        if types.product(ty).variants[index].name.as_slice() == name.as_slice() { return present(index + 0usize) }
    }
    none
}

fn field_index(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): usize? {
    if !types.is_product(ty) { return none }
    for index in 0usize..types.product(ty).fields.len() {
        if types.product(ty).fields[index].name.as_slice() == name.as_slice() { return present(index + 0usize) }
    }
    none
}

// The element type of a slice, array or indexable container, or unknown.
fn element_of(read types: nylon_types.TypeStore, ty: TypeId): TypeId {
    if types.is_slice(ty) { return types.slice(ty).element }
    if !types.is_product(ty) { return TypeId.unknown() }
    if !types.product(ty).components.is_empty() { return types.product(ty).components[0usize] }
    if !types.product(ty).generic_arguments.is_empty() { return types.product(ty).generic_arguments[0usize] }
    TypeId.unknown()
}

// Follows views from a matched place to the value it denotes.
fn through_views(read state: Lowering, read types: nylon_types.TypeStore, mut place: Place, span: Span): TypeId throws Unsupported {
    var present_type = state.place_type(types, place)
    // An optional cell's view stands for the optional itself: `present` binds the view as is.
    if place.fields.is_empty() && place.root >= 0i64, (place.root as usize) < state.function.locals.len(),
        state.function.locals[place.root as usize].name.as_slice() == b"<cell>", let present(ty) = present_type {
        return ty
    }
    loop {
        let present(ty) = present_type else { throw Unsupported(span, 445u32) }
        if !types.is_view(ty) { return ty }
        place.project(Projection.dereference())
        present_type = present(types.view(ty).payload)
    }
}

fn index_place(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): Place throws Unsupported {
    let item = node(source, id)
    let exclusive = state.exclusive
    state.exclusive = false
    // An element of a static array, whose name the facts type only as a constant array (no data type), lives in static storage.
    let base_node = node(source, child(source.syntax, item, 0usize))
    // An element of a constant or static array (`TABLE[at]`) is read out of static storage, as the IR builder does.
    if let present(Binding.ConstantArrayIndex(_)) = binding_of(facts, id), !exclusive, let present(found) = fact_type(mut types, facts, id) {
        let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let element = if types.is_view(found) { types.view(found).payload } else { found }
        return Place.of_local(state.unchecked_local(context.literal_static + 1usize, element, item.span))
    }
    if base_node.kind.is(NodeKind.Name) && !exclusive && state.lookup(text(source, base_node.span)).is_none() &&
        fact_type(mut types, facts, child(source.syntax, item, 0usize)).is_none(), let present(found) = fact_type(mut types, facts, id) {
        let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let element = if types.is_view(found) { types.view(found).payload } else { found }
        return Place.of_local(state.unchecked_local(context.literal_static + 1usize, element, item.span))
    }
    var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    let base = try through_views(state, types, mut place, item.span)
    let index_id = child(source.syntax, item, 1usize)
    let index = node(source, index_id)
    var element = element_of(types, base)
    let mode = if exclusive { ParameterMode.Mut } else { ParameterMode.Read }
    let access = if exclusive { ValueAccess.Mut } else { ValueAccess.Read }
    var operands = List<BorrowValue>()
    var view = TypeId.unknown()
    var op = if exclusive { BorrowOp.ArrayBorrowMut } else { BorrowOp.ArrayBorrowRead }
    var constant: i64 = -1i64
    if index.kind.is(NodeKind.Range) {
        for bound in 0usize..arity(index) {
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, index, bound))
            { let copied0 = value; operands.push(copied0) }
        }
        // A range of an array or slice whose fact names a raw byte view (`mut bytes[..]` for a byte parameter)
        // is the slice of the base's elements.
        let found = if let present(f) = fact_type(mut types, facts, id) { f }
            else if !element.is_unknown() { types.slice_type(element) }
            else { throw Unsupported(item.span, 472u32) }
        view = if types.is_view(found) {
            if exclusive && (if let ParameterMode.Mut = types.view(found).mode { false } else { true }) {
                types.view_type(types.view(found).payload, ParameterMode.Mut, types.view(found).lifetime)
            } else { found }
        } else { types.view_type(found, mode) }
        op = if exclusive { BorrowOp.SliceBorrowMut } else { BorrowOp.SliceBorrowRead }
    } else {
        let value = try expression(mut state, source, facts, context, mut types, index_id)
        { let copied0 = value; operands.push(copied0) }
        if element.is_unknown() {
            let present(found) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 479u32) }
            element = if types.is_view(found) { types.view(found).payload } else { found }
        }
        view = types.view_type(element, mode)
        if types.is_slice(base) { op = if exclusive { BorrowOp.SliceBorrowMut } else { BorrowOp.SliceBorrowRead } }
        if let present(fact) = facts.expression(index_id), let present(bits) = fact.integer, bits < 65536u128 {
            constant = bits as i64
        }
    }
    let selected = state.emit(op, view, access, take operands, present(take place), item.span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = constant
    }
    let held = state.declare(b"<element>".to_vec(), view, true, item.span)
    state.store(Place.of_local(held), selected, item.span)
    var result = Place.of_local(held)
    result.project(Projection.dereference())
    result
}

// The path name of a variant pattern, and where its operands begin.
fn pattern_parts(read source: SourceFile, id: NodeId): (List<u8>, usize) {
    let item = node(source, id)
    var opening = item.span.end
    var at = item.span.begin as usize
    while at < item.span.end as usize {
        let byte = source.bytes[at]
        if byte == b'(' || byte == b'{' {
            opening = at as u32
            break
        }
        at += 1usize
    }
    var name = List<u8>()
    var first = 0usize
    while first < arity(item) {
        let part = node(source, child(source.syntax, item, first))
        if part.span.begin >= opening { break }
        name = text(source, part.span)
        first += 1usize
    }
    if arity(item) == 0usize { name = text(source, item.span) }
    (take name, first)
}

fn literal_value(mut state: Lowering, read source: SourceFile, ty: TypeId, id: NodeId): BorrowValue {
    let item = node(source, id)
    let value = state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    let spelled = text(source, item.span)
    if state.live && spelled.as_slice() == b"0" {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].zero_constant = true
    }
    value
}

fn compare(mut state: Lowering, left: BorrowValue, right: BorrowValue, span: Span): BorrowValue {
    var operands = List<BorrowValue>()
    { let copied0 = left; operands.push(copied0) }
    { let copied0 = right; operands.push(copied0) }
    state.emit(BorrowOp.Binary, type_id(DataType.from_scalar(nylon_types.Scalar.Bool)), ValueAccess.Owned, take operands, none, span)
}

fn variant_branch(mut state: Lowering, read place: Place, variant: usize, yes: usize, no: usize, span: Span): Unit {
    let test = state.emit(BorrowOp.VariantTest, type_id(DataType.from_scalar(nylon_types.Scalar.Bool)), ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = variant as i64
    }
    state.terminate(BorrowExit.Branch, present(test), yes, no, span)
}

// Whether `name` is `present` or `none` matched against a nullable thin pointer (an optional pointer stored as the pointer).
fn nullable_pointer_variant(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): bool {
    // A view is never optional itself, so `present`/`none` against one is an optional cell's view.
    if !types.is_pointer(ty) && !types.is_view(ty) { return false }
    name.as_slice() == b"present".as_slice() || name.as_slice() == b"none".as_slice()
}

// Branches on whether a nullable pointer is set; the borrow check treats both ways as possible.
fn pointer_branch(mut state: Lowering, read place: Place, ty: TypeId, yes: usize, no: usize, span: Span): Unit {
    let value = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), span)
    state.terminate(BorrowExit.Branch, present(value), yes, no, span)
}

// The scalar a primitive type annotation spells.
fn primitive_annotation(read spelling: [u8]): nylon_types.Scalar? {
    let scalar = if read spelling == b"i8" { nylon_types.Scalar.I8 } else if read spelling == b"i16" { nylon_types.Scalar.I16 }
        else if read spelling == b"i32" { nylon_types.Scalar.I32 } else if read spelling == b"i64" { nylon_types.Scalar.I64 }
        else if read spelling == b"i128" { nylon_types.Scalar.I128 } else if read spelling == b"isize" { nylon_types.Scalar.Isize }
        else if read spelling == b"u8" { nylon_types.Scalar.U8 } else if read spelling == b"u16" { nylon_types.Scalar.U16 }
        else if read spelling == b"u32" { nylon_types.Scalar.U32 } else if read spelling == b"u64" { nylon_types.Scalar.U64 }
        else if read spelling == b"u128" { nylon_types.Scalar.U128 } else if read spelling == b"usize" { nylon_types.Scalar.Usize }
        else if read spelling == b"bool" { nylon_types.Scalar.Bool } else if read spelling == b"char" { nylon_types.Scalar.Char }
        else if read spelling == b"f32" { nylon_types.Scalar.F32 } else if read spelling == b"f64" { nylon_types.Scalar.F64 }
        else { return none }
    present(scalar)
}

// The sub-patterns of a variant, tuple or product pattern and the places they match.
fn operand_places(read source: SourceFile, read types: nylon_types.TypeStore, id: NodeId, ty: TypeId, read place: Place, mut parts: List<NodeId>, mut paths: List<Place>): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternTuple) {
        for index in 0usize..arity(item) {
            var inner = place.duplicate()
            inner.project(Projection.field(index as u32))
            { let copied0 = child(source.syntax, item, index); parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if item.kind.is(NodeKind.PatternVariant) {
        let (name, first) = pattern_parts(source, id)
        if nullable_pointer_variant(types, ty, name) {
            // `present(p)` on a nullable pointer binds the pointer itself; `none` binds nothing.
            for position in first..arity(item) {
                let sub_id = child(source.syntax, item, position)
                if node(source, sub_id).kind.is(NodeKind.PatternRest) { continue }
                { let copied0 = sub_id; parts.push(copied0) }
                paths.push(place.duplicate())
            }
            return
        }
        let present(variant) = variant_index(types, ty, name) else {
            note_type(b"variant pattern on".as_slice(), types, ty)
            throw Unsupported(item.span, 566u32)
        }
        for position in first..arity(item) {
            let sub_id = child(source.syntax, item, position)
            let sub = node(source, sub_id)
            if sub.kind.is(NodeKind.PatternRest) { continue }
            if sub.kind.is(NodeKind.PatternField) && arity(sub) >= 1usize {
                let name_id = child(source.syntax, sub, 0usize)
                let fname = text(source, node(source, name_id).span)
                var matched_field: u32? = none
                let vfields = read types.product(ty).variants[variant].fields
                for vi in 0usize..vfields.len() {
                    let fidx = vfields[vi] as usize
                    if fidx < types.product(ty).fields.len() && types.product(ty).fields[fidx].name.as_slice() == fname.as_slice() {
                        matched_field = present(vfields[vi])
                        break
                    }
                }
                let present(fslot) = matched_field else { throw Unsupported(sub.span, 583u32) }
                var inner = place.duplicate()
                inner.project(Projection.field(fslot))
                let target = if arity(sub) > 1usize { child(source.syntax, sub, 1usize) } else { name_id }
                { let copied0 = target; parts.push(copied0) }
                paths.push(take inner)
                continue
            }
            let slot = position - first
            if slot >= types.product(ty).variants[variant].fields.len() { throw Unsupported(item.span, 592u32) }
            var inner = place.duplicate()
            inner.project(Projection.field(types.product(ty).variants[variant].fields[slot]))
            { let copied0 = sub_id; parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if item.kind.is(NodeKind.PatternArray) {
        let elem = element_of(types, ty)
        if elem.is_unknown() { throw Unsupported(item.span, 602u32) }
        for index in 0usize..arity(item) {
            let sub_id = child(source.syntax, item, index)
            if node(source, sub_id).kind.is(NodeKind.PatternRest) { continue }
            var inner = place.duplicate()
            inner.project(Projection.opaque(elem))
            { let copied0 = sub_id; parts.push(copied0) }
            paths.push(take inner)
        }
        return
    }
    if !item.kind.is(NodeKind.PatternProduct) { throw Unsupported(item.span, 613u32) }
    for index in 0usize..arity(item) {
        let field_id = child(source.syntax, item, index)
        let field = node(source, field_id)
        if !field.kind.is(NodeKind.PatternField) { continue }
        let name_id = child(source.syntax, field, 0usize)
        let name = text(source, node(source, name_id).span)
        // `Shape.Heap { w, h }` on an enumeration: the fields belong to the named variant.
        var position_found: usize? = field_index(types, ty, name)
        if position_found.is_none() && types.is_product(ty) && !types.product(ty).variants.is_empty() {
            let (variant_name, _) = pattern_parts(source, id)
            if let present(variant) = variant_index(types, ty, variant_name) {
                let vfields = read types.product(ty).variants[variant].fields
                for vi in 0usize..vfields.len() {
                    let fidx = vfields[vi] as usize
                    if fidx < types.product(ty).fields.len() && types.product(ty).fields[fidx].name.as_slice() == name.as_slice() {
                        position_found = present(fidx)
                        break
                    }
                }
            }
        }
        let present(position) = position_found else { throw Unsupported(field.span, 620u32) }
        var inner = place.duplicate()
        inner.project(Projection.field(position as u32))
        let target = if arity(field) > 1usize { child(source.syntax, field, 1usize) } else { name_id }
        { let copied0 = target; parts.push(copied0) }
        paths.push(take inner)
    }
}

// Ends the current block going to `yes` when `matched` matches and to `no` otherwise.
fn pattern_test(mut state: Lowering, read source: SourceFile, mut types: nylon_types.TypeStore, id: NodeId, read matched: Place, yes: usize, no: usize): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.PatternRest) {
        state.jump(yes, item.span)
        return
    }
    if item.kind.is(NodeKind.PatternAt) && arity(item) == 2usize {
        return try pattern_test(mut state, source, mut types, child(source.syntax, item, 1usize), matched, yes, no)
    }
    if item.kind.is(NodeKind.PatternOr) {
        for index in 0usize..arity(item) {
            let next = if index + 1usize == arity(item) { no } else { state.block() }
            try pattern_test(mut state, source, mut types, child(source.syntax, item, index), matched, yes, next)
            if next != no { state.enter(next) }
        }
        return
    }
    var place = matched.duplicate()
    let ty = try through_views(state, types, mut place, item.span)
    if item.kind.is(NodeKind.PatternLiteral) || item.kind.is(NodeKind.PatternRange) {
        let value = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        let first = if item.kind.is(NodeKind.PatternRange) { child(source.syntax, item, 0usize) } else { id }
        let expected = literal_value(mut state, source, ty, first)
        var test = compare(mut state, value, expected, item.span)
        if item.kind.is(NodeKind.PatternRange) {
            let upper = literal_value(mut state, source, ty, child(source.syntax, item, 1usize))
            let below = compare(mut state, value, upper, item.span)
            test = compare(mut state, test, below, item.span)
        }
        state.terminate(BorrowExit.Branch, present(test), yes, no, item.span)
        return
    }
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if nullable_pointer_variant(types, ty, name) {
            pointer_branch(mut state, place, ty, yes, no, item.span)
            return
        }
        if let present(variant) = variant_index(types, ty, name) {
            variant_branch(mut state, place, variant, yes, no, item.span)
        } else { state.jump(yes, item.span) }
        return
    }
    var parts = List<NodeId>()
    var paths = List<Place>()
    try operand_places(source, types, id, ty, place, mut parts, mut paths)
    if item.kind.is(NodeKind.PatternVariant) {
        let (name, _) = pattern_parts(source, id)
        let payload = if parts.is_empty() { yes } else { state.block() }
        if nullable_pointer_variant(types, ty, name) {
            pointer_branch(mut state, place, ty, payload, no, item.span)
        } else {
            let present(variant) = variant_index(types, ty, name) else { throw Unsupported(item.span, 674u32) }
            variant_branch(mut state, place, variant, payload, no, item.span)
        }
        if parts.is_empty() { return }
        state.enter(payload)
    }
    for index in 0usize..parts.len() {
        let next = if index + 1usize == parts.len() { yes } else { state.block() }
        try pattern_test(mut state, source, mut types, parts[index], paths[index], next, no)
        if next != yes { state.enter(next) }
    }
    if parts.is_empty() { state.jump(yes, item.span) }
}

// Binds one name to a matched place: by value, or as a view of it.
fn bind_name(mut state: Lowering, mut types: nylon_types.TypeStore, take name: List<u8>, take place: Place, mode: ParameterMode, span: Span): Unit throws Unsupported {
    let present(ty) = state.place_type(types, place) else { throw Unsupported(span, 690u32) }
    // A shared view is copied out as is (`present(name)` on a `(read OsStr from self)?`), so the
    // name holds the view's own loans, not a loan of the place that stores it.
    let shared_view = types.is_view(ty) && (if let ParameterMode.Read = types.view(ty).mode { true } else { false })
    // An unsized payload stored in place (an optional view `(read OsStr from self)?` keeps the
    // OsStr view as its payload) is that view itself, copied out like any shared view.
    let stored_view = !types.is_sized(ty, List<TypeId>().as_slice()) && !place.fields.is_empty() &&
        !place.fields[place.fields.len() - 1usize].is_dereference()
    let copies = types.is_copy(ty) || shared_view || stored_view
    let taking = if let ParameterMode.Take = mode { true } else { false }
    var held = if stored_view && !shared_view { types.view_type(ty, ParameterMode.Read) } else { ty }
    var op = BorrowOp.Load
    if !copies {
        if taking { op = BorrowOp.Move }
        else {
            let exclusive = if let ParameterMode.Mut = mode { true } else { false }
            held = types.view_type(ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read })
            op = if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
        }
    }
    let value = state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
    var existing: usize? = none
    if let present(mark) = state.reuse_from {
        for index in mark..state.names.len() {
            if state.names[index].name.as_slice() == name.as_slice() { existing = present(state.names[index].local_id + 0usize) }
        }
    }
    var slot = 0usize
    if let present(found) = existing {
        slot = found
        let _ = state.emit(BorrowOp.Declare, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(found)), span)
    } else { slot = state.declare(take name, held, false, span) }
    state.store(Place.of_local(slot), value, span)
}

fn binds_names(read source: SourceFile, id: NodeId): bool {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) || item.kind.is(NodeKind.PatternAt) || item.kind.is(NodeKind.PatternProduct) { return true }
    var first = 0usize
    if item.kind.is(NodeKind.PatternVariant) {
        let (_, operands) = pattern_parts(source, id)
        first = operands
    }
    for index in first..arity(item) {
        if binds_names(source, child(source.syntax, item, index)) { return true }
    }
    false
}

fn pattern_bind(mut state: Lowering, read source: SourceFile, mut types: nylon_types.TypeStore, id: NodeId, read matched: Place, mode: ParameterMode): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.PatternRest) || item.kind.is(NodeKind.PatternLiteral) || item.kind.is(NodeKind.PatternRange) { return }
    if item.kind.is(NodeKind.PatternOr) {
        if !binds_names(source, id) { return }
        let done = state.block()
        let mark = state.names.len()
        let outer = state.reuse_from
        for index in 0usize..arity(item) {
            let selected = state.block()
            let next = state.block()
            let alternative = child(source.syntax, item, index)
            try pattern_test(mut state, source, mut types, alternative, matched, selected, next)
            state.enter(selected)
            if index != 0usize { state.reuse_from = present(mark + 0usize) }
            try pattern_bind(mut state, source, mut types, alternative, matched, mode)
            state.reuse_from = outer
            state.jump(done, item.span)
            state.enter(next)
        }
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        state.enter(done)
        return
    }
    if item.kind.is(NodeKind.PatternAt) && arity(item) == 2usize {
        let name = text(source, node(source, child(source.syntax, item, 0usize)).span)
        try bind_name(mut state, mut types, take name, matched.duplicate(), ParameterMode.Read, item.span)
        return try pattern_bind(mut state, source, mut types, child(source.syntax, item, 1usize), matched, mode)
    }
    var place = matched.duplicate()
    let ty = try through_views(state, types, mut place, item.span)
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if variant_index(types, ty, name).is_present() { return }
        return try bind_name(mut state, mut types, take name, matched.duplicate(), mode, item.span)
    }
    var parts = List<NodeId>()
    var paths = List<Place>()
    try operand_places(source, types, id, ty, place, mut parts, mut paths)
    for index in 0usize..parts.len() {
        try pattern_bind(mut state, source, mut types, parts[index], paths[index], mode)
    }
}

// Each condition of a chain must hold; bindings stay visible on the `yes` path.
fn condition_chain(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, yes: usize, no: usize): Unit throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.Conditions) {
        for index in 0usize..arity(item) {
            if !state.live { return }
            let next = if index + 1usize == arity(item) { yes } else { state.block() }
            try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, index), next, no)
            if next != yes { state.enter(next) }
        }
        return
    }
    if item.kind.is(NodeKind.Condition) {
        if arity(item) != 2usize { throw Unsupported(item.span, 789u32) }
        let pattern = child(source.syntax, item, 0usize)
        let place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let matched = state.block()
        try pattern_test(mut state, source, mut types, pattern, place, matched, no)
        state.enter(matched)
        try pattern_bind(mut state, source, mut types, pattern, place, ParameterMode.Read)
        state.jump(yes, item.span)
        return
    }
    let tested = try expression(mut state, source, facts, context, mut types, id)
    state.terminate(BorrowExit.Branch, present(tested), yes, no, item.span)
}

fn matching(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let subject_id = child(source.syntax, item, 0usize)
    var spelled = operator_text(source, item)
    if spelled.is_empty() && node(source, subject_id).kind.is(NodeKind.Unary) {
        spelled = operator_text(source, node(source, subject_id))
    }
    let mode = if spelled.as_slice() == b"take" { ParameterMode.Take } else if spelled.as_slice() == b"mut" { ParameterMode.Mut } else { ParameterMode.Read }
    let taking = if let ParameterMode.Take = mode { true } else { false }
    var subject = Place.of_local(0usize)
    // A match on an optional cell (`match unsafe { read *cell.get() }`) reads the cell's payload
    // through a view of the cell: `present(state)` binds that view, which borrows the cell itself.
    if !taking, let present(Binding.ReadOptionalCell(storage, payload)) = binding_of(facts, subject_id) {
        let payload_ty = type_id(types.product_data(payload))
        let view_ty = types.view_type(payload_ty, ParameterMode.Read)
        var cell = Place.of_local(0usize)
        match storage {
            frontend.CellSource.Parameter(index) => {
                if index >= state.function.parameters { throw Unsupported(item.span, 568u32) }
                cell = Place.of_local(index)
                if let present(found) = state.place_type(types, cell), types.is_view(found) { cell.project(Projection.dereference()) }
            },
            frontend.CellSource.Static(_) => {
                cell = Place.of_local(state.unchecked_local(context.literal_static + 1usize, payload_ty, item.span))
            }
        }
        let value = state.emit(BorrowOp.ViewRead, view_ty, ValueAccess.Owned, List<BorrowValue>(), present(take cell), item.span)
        let held = state.declare(b"<cell>".to_vec(), view_ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        subject = Place.of_local(held)
    } else if taking {
        let value = try expression(mut state, source, facts, context, mut types, subject_id)
        let held = state.declare(b"<subject>".to_vec(), value.ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        subject = Place.of_local(held)
    } else {
        state.exclusive = if let ParameterMode.Mut = mode { true } else { false }
        subject = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, subject_id))
        state.exclusive = false
    }
    let done = state.block()
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    for arm_index in 1usize..arity(item) {
        let arm_id = child(source.syntax, item, arm_index)
        let arm = node(source, arm_id)
        if arity(arm) < 2usize { throw Unsupported(arm.span, 827u32) }
        let pattern = child(source.syntax, arm, 0usize)
        let matched = state.block()
        let next = state.block()
        try pattern_test(mut state, source, mut types, pattern, subject, matched, next)
        state.enter(matched)
        let _ = state.open_scope()
        let visible = state.names.len()
        let guarded = arity(arm) == 3usize
        try pattern_bind(mut state, source, mut types, pattern, subject, if guarded && taking { ParameterMode.Read } else { mode })
        if guarded {
            let guard = node(source, child(source.syntax, arm, 1usize))
            let tested = try expression(mut state, source, facts, context, mut types, child(source.syntax, guard, 0usize))
            let accepted = state.block()
            let rejected = state.block()
            state.terminate(BorrowExit.Branch, present(tested), accepted, rejected, arm.span)
            state.enter(rejected)
            let scope = state.scope()
            state.scope_exit(types, scope, arm.span)
            state.jump(next, arm.span)
            state.enter(accepted)
            if taking { try pattern_bind(mut state, source, mut types, pattern, subject, mode) }
        }
        let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, arm, arity(arm) - 1usize))
        state.close_scope(types, arm.span)
        while state.names.len() > visible { let _ = state.names.pop() }
        if state.live {
            if result.is_unknown() || types.contains_views(value.ty, true) || view_like(types, value.ty) ||
                (!types.contains_views(result, true) && !view_like(types, result)) {
                result = value.ty
            }
            { let copied0 = value; values.push(copied0) }
            { let copied0 = state.current; blocks.push(copied0) }
            state.jump(done, arm.span)
        }
        state.enter(next)
    }
    state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
    state.enter(done)
    if values.is_empty() {
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        return BorrowValue(none, result, ValueAccess.Owned)
    }
    merge(mut state, result, take values, take blocks, item.span)
}

fn construct_variant(mut state: Lowering, ty: TypeId, variant: usize, take operands: List<BorrowValue>, span: Span): BorrowValue {
    let value = state.emit(BorrowOp.VariantConstruct, ty, ValueAccess.Owned, take operands, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = variant as i64
    }
    value
}

// Leaves the function, wrapping the value when the function throws.
fn leave(mut state: Lowering, read types: nylon_types.TypeStore, value: BorrowValue, failed: bool, span: Span, result_at: Span? = none): Unit {
    var result = value
    if !state.error.is_unknown() {
        var operands = List<BorrowValue>()
        { let copied0 = value; operands.push(copied0) }
        let outcome = state.function.result
        result = construct_variant(mut state, outcome, if failed { 1usize } else { 0usize }, take operands, span)
    }
    state.exit_to(types, 0usize, span)
    state.terminate(BorrowExit.Return, present(result), 0usize, 0usize, result_at.or(span))
}

fn attempt(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 1usize || state.error.is_unknown() { throw Unsupported(item.span, 894u32) }
    let outcome = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    // A call already typed by its success value (an optional `T?` looks like a two-way product too).
    if !types.is_outcome(outcome.ty), let present(expected) = fact_type(mut types, facts, id), expected.index == outcome.ty.index {
        return outcome
    }
    if !types.is_product(outcome.ty) || types.product(outcome.ty).variants.len() != 2usize {
        if let present(expected) = fact_type(mut types, facts, id), expected.index == outcome.ty.index {
            return outcome
        }
        throw Unsupported(item.span, 900u32)
    }
    let held = state.declare(b"<outcome>".to_vec(), outcome.ty, true, item.span)
    state.store(Place.of_local(held), outcome, item.span)
    let failed = state.block()
    let passed = state.block()
    let place = Place.of_local(held)
    variant_branch(mut state, place, 1usize, failed, passed, item.span)
    state.enter(failed)
    var thrown = Place.of_local(held)
    thrown.project(Projection.field(2u32))
    let present(error_type) = state.place_type(types, thrown) else {
        note_type(b"try on outcome".as_slice(), types, outcome.ty)
        throw Unsupported(item.span, 911u32)
    }
    let error = state.emit(BorrowOp.Move, error_type, ValueAccess.Owned, List<BorrowValue>(), present(take thrown), item.span)
    leave(mut state, types, error, true, item.span)
    state.enter(passed)
    var success_place = Place.of_local(held)
    success_place.project(Projection.field(1u32))
    let present(ok) = state.place_type(types, success_place) else { throw Unsupported(item.span, 917u32) }
    state.emit(BorrowOp.Move, ok, ValueAccess.Owned, List<BorrowValue>(), present(take success_place), item.span)
}

fn label_text(read source: SourceFile, item: SyntaxNode): List<u8> {
    if arity(item) == 0usize { return List<u8>() }
    let first = node(source, child(source.syntax, item, 0usize))
    if !first.kind.is(NodeKind.Label) || arity(first) == 0usize { return List<u8>() }
    text(source, node(source, child(source.syntax, first, 0usize)).span)
}

fn close_loop(mut state: Lowering, read types: nylon_types.TypeStore, done: usize, span: Span): BorrowValue {
    let present(targets) = state.loops.pop() else { return state.unit(types, span) }
    state.enter(done)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    for index in 0usize..targets.values.len() {
        let value = targets.values[index]
        result = value.ty
        { let copied0 = value; values.push(copied0) }
        { let copied0 = targets.blocks[index]; blocks.push(copied0) }
    }
    if values.is_empty() { return state.unit(types, span) }
    merge(mut state, result, take values, take blocks, span)
}

fn repeat(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let conditional = item.kind.is(NodeKind.While)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    if arity(item) != offset + (if conditional { 2usize } else { 1usize }) { throw Unsupported(item.span, 949u32) }
    let header = state.block()
    let body = state.block()
    let done = state.block()
    state.jump(header, item.span)
    state.enter(header)
    let _ = state.open_scope()
    let visible = state.names.len()
    // The loop's targets are in place before its condition: a labeled `continue` or `break` may
    // sit inside the condition block (`label l: while { ... continue label l ... } { }`).
    let depth = state.scopes.len() - 1usize
    state.loops.push(LoopTargets(header, done, depth, take name, List<BorrowValue>(), List<usize>()))
    if conditional {
        let failed = state.block()
        try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, offset), body, failed)
        state.enter(failed)
        let scope = state.scope()
        state.scope_exit(types, scope, item.span)
        state.jump(done, item.span)
    } else { state.jump(body, item.span) }
    state.enter(body)
    let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset + (if conditional { 1usize } else { 0usize })))
    state.close_scope(types, item.span)
    while state.names.len() > visible { let _ = state.names.pop() }
    state.jump(header, item.span)
    close_loop(mut state, types, done, item.span)
}

// `for pattern in sequence`: a borrowed sequence stays borrowed for the loop.
fn iterate(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    if arity(item) != offset + 3usize { throw Unsupported(item.span, 980u32) }
    let pattern = child(source.syntax, item, offset)
    let sequence_id = child(source.syntax, item, offset + 1usize)
    let sequence = node(source, sequence_id)
    let _ = state.open_scope()
    let visible = state.names.len()
    var held: usize? = none
    var element = Place.of_local(0usize)
    var index_type = TypeId.unknown()
    var owned_elements = false
    if sequence.kind.is(NodeKind.Range) {
        for bound in 0usize..arity(sequence) {
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, sequence, bound))
            index_type = value.ty
        }
    } else {
        // `for x in take items` consumes the sequence: each element is moved out, owned, not a
        // view of the sequence's storage.
        var consumed: usize? = none
        var place = Place.of_local(0usize)
        let exclusive_seq = (node(source, sequence_id).kind.is(NodeKind.Unary) &&
            operator_text(source, node(source, sequence_id)).as_slice() == b"mut") ||
            !facts.mutable_argument(sequence_id).is_none()
        if consuming_sequence(source, sequence_id) {
            let taken = try expression(mut state, source, facts, context, mut types, sequence_id)
            var taken_type = taken.ty
            if taken_type.is_unknown(), let present(st) = fact_type(mut types, facts, sequence_id) { taken_type = st }
            let slot = state.declare(b"<sequence>".to_vec(), taken_type, true, item.span)
            state.store(Place.of_local(slot), taken, item.span)
            consumed = present(slot)
            place = Place.of_local(slot)
        } else {
            state.exclusive = exclusive_seq
            place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, sequence_id))
            state.exclusive = false
        }
        let ty = try through_views(state, types, mut place, item.span)
        var element_type = element_of(types, ty)
        // A map's loop variable is its bucket (`entry.key`, `entry.value`), not its first type argument:
        // the checker's fact for the pattern names the product each step reads.
        var pattern_type = fact_type(mut types, facts, pattern)
        if pattern_type.is_none() && node(source, pattern).kind.is(NodeKind.Name) {
            let wanted = text(source, node(source, pattern).span)
            pattern_type = name_use_type(source, facts, mut types, child(source.syntax, item, offset + 2usize), wanted.as_slice(), 0u32)
        }
        if !types.is_slice(ty), let present(pt) = pattern_type {
            let payload = if types.is_view(pt) { types.view(pt).payload } else { pt }
            if types.is_product(payload) && !fat_pair(types, payload) && element_type.index != payload.index { element_type = payload }
        }
        if element_type.is_unknown() {
            if let present(Binding.IteratorLoop(next_fn, _) | Binding.IterableLoop(_, next_fn, _)) = binding_of(facts, id),
                next_fn.module_index < context.offsets.len() {
                let sig_idx = context.offsets[next_fn.module_index] + next_fn.index
                if sig_idx < context.signatures.len() {
                    let next_res = context.signatures[sig_idx].result
                    if let present(payload) = types.optional_payload(next_res) {
                        element_type = payload
                    } else if types.is_product(next_res) && !types.product(next_res).components.is_empty() {
                        element_type = types.product(next_res).components[0usize]
                    }
                }
            }
            if element_type.is_unknown(), let present(pt) = fact_type(mut types, facts, pattern) {
                element_type = pt
            }
            // The sequence's own fact names its element even where the lowered place has no type.
            if element_type.is_unknown(), let present(st) = fact_type(mut types, facts, sequence_id) {
                let seen = if types.is_view(st) { types.view(st).payload } else { st }
                element_type = element_of(types, seen)
            }
        }
        // A tracked slice lowered to a `{ data, len }` pair keeps its element in the store's slice table.
        if element_type.is_unknown(), let present((tracked, _)) = types.tracked_slice_of(DataType.Store(ty)) {
            element_type = types.slice_element_type(tracked)
        }
        if element_type.is_unknown() { throw Unsupported(item.span, 1015u32) }
        if let present(slot) = consumed {
            held = present(slot)
            owned_elements = true
            element = Place.of_local(slot)
            element.project(Projection.opaque(element_type))
        } else {
            let view = types.view_type(ty, if exclusive_seq { ParameterMode.Mut } else { ParameterMode.Read })
            let handle = state.emit(if exclusive_seq { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, view,
                ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), item.span)
            let slot = state.declare(b"<sequence>".to_vec(), view, false, item.span)
            state.store(Place.of_local(slot), handle, item.span)
            held = present(slot)
            element = Place.of_local(slot)
            element.project(Projection.dereference())
            element.project(Projection.opaque(element_type))
        }
    }
    let header = state.block()
    let body = state.block()
    let done = state.block()
    state.jump(header, item.span)
    state.enter(header)
    // The sequence loan stays live around the back edge.
    if let present(slot) = held {
        let present(view) = state.place_type(types, Place.of_local(slot)) else { throw Unsupported(item.span, 1032u32) }
        let _ = state.emit(BorrowOp.Load, view, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(slot)), item.span)
    }
    let more = state.unit(types, item.span)
    state.terminate(BorrowExit.Branch, present(more), body, done, item.span)
    state.enter(body)
    let _ = state.open_scope()
    if owned_elements {
        let element_type = state.place_type(types, element).or(TypeId.unknown())
        let value = state.emit(BorrowOp.Load, element_type, ValueAccess.Owned, List<BorrowValue>(), present(element.duplicate()), item.span)
        let owned = state.declare(b"<element>".to_vec(), element_type, true, item.span)
        state.store(Place.of_local(owned), value, item.span)
        try pattern_bind(mut state, source, mut types, pattern, Place.of_local(owned), ParameterMode.Take)
    } else if held.is_present() {
        try pattern_bind(mut state, source, mut types, pattern, element, ParameterMode.Read)
    } else {
        let binding = text(source, node(source, pattern).span)
        let slot = state.declare(take binding, index_type, false, item.span)
        let value = state.emit(BorrowOp.Constant, index_type, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
        state.store(Place.of_local(slot), value, item.span)
    }
    let depth = state.scopes.len() - 1usize
    state.loops.push(LoopTargets(header, done, depth, take name, List<BorrowValue>(), List<usize>()))
    let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset + 2usize))
    state.close_scope(types, item.span)
    state.jump(header, item.span)
    let result = close_loop(mut state, types, done, item.span)
    state.close_scope(types, item.span)
    while state.names.len() > visible { let _ = state.names.pop() }
    result
}

fn transfer(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let name = label_text(source, item)
    let offset = if name.is_empty() { 0usize } else { 1usize }
    var found: usize? = none
    var position = state.loops.len()
    while position > 0usize && found.is_none() {
        position -= 1usize
        if name.is_empty() || state.loops[position].name.as_slice() == name.as_slice() { found = present(position + 0usize) }
    }
    let present(at) = found else { throw Unsupported(item.span, 1068u32) }
    var value: BorrowValue? = none
    if arity(item) > offset {
        value = present(try expression(mut state, source, facts, context, mut types, child(source.syntax, item, offset)))
    }
    let depth = state.loops[at].depth
    state.exit_to(types, depth, item.span)
    if state.live {
        if let present(carried) = value {
            { let copied0 = carried; state.loops[at].values.push(copied0) }
            { let copied0 = state.current; state.loops[at].blocks.push(copied0) }
        }
        let target = if item.kind.is(NodeKind.Break) { state.loops[at].done } else { state.loops[at].header }
        state.jump(target, item.span)
    }
    BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
}

fn aggregate(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    var operands = List<BorrowValue>()
    let repeated = item.kind.is(NodeKind.Repeat)
    let count = if repeated { 1usize } else { arity(item) }
    for index in 0usize..count {
        let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, index))
        { let copied0 = value; operands.push(copied0) }
    }
    // A tuple spelled only to be matched on, such as `match (self, other)`, has no fact of its
    // own: its type is the tuple of its parts.
    let ty = if let present(found) = fact_type(mut types, facts, id) { found } else if item.kind.is(NodeKind.Array) && !operands.is_empty() && !operands[0usize].ty.is_unknown() {
        // An array literal of untyped parts (`[(1usize, a), (2usize, b)]` in a `for`) is an array of its first part's type.
        var element = List<TypeId>()
        { let copied0 = operands[0usize].ty; element.push(copied0) }
        types.structural(AggregateKind.Array, take element, operands.len() as u32)
    } else {
        if !item.kind.is(NodeKind.Tuple) { throw Unsupported(item.span, 1088u32) }
        var parts = List<TypeId>()
        for index in 0usize..operands.len() {
            if operands[index].ty.is_unknown() { throw Unsupported(item.span, 1088u32) }
            { let copied0 = operands[index].ty; parts.push(copied0) }
        }
        types.structural(AggregateKind.Tuple, take parts)
    }
    // An array spelled where a view is expected (`for x in [a, b]`, a `read [Text]` constant)
    // carries every view its elements hold.
    if !types.is_product(ty) {
        return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    state.emit(if repeated { BorrowOp.ArrayRepeat } else { BorrowOp.Construct }, ty, ValueAccess.Owned, take operands, none, item.span)
}

// `a.b.c` whose root name is not a local is a module or type path such as
// `core.intrinsics`, not a receiver to borrow.
fn qualified_path(read state: Lowering, read source: SourceFile, id: NodeId): bool {
    var current = id
    var depth = 0usize
    while depth < 64usize {
        let item = node(source, current)
        if item.kind.is(NodeKind.Name) {
            let name = text(source, item.span)
            return state.lookup(name).is_none()
        }
        if !item.kind.is(NodeKind.Field) || arity(item) != 2usize { return false }
        current = child(source.syntax, item, 0usize)
        depth += 1usize
    }
    false
}

// A call with no lowered callee: intrinsics and erased dispatch. The receiver is
// borrowed, the arguments evaluated, and a view result is taken to view the
// receiver, or the first argument when there is none.
fn builtin_call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, callee_id: NodeId, read arguments: List<NodeId>): BorrowValue throws Unsupported {
    let item = node(source, id)
    let callee = node(source, callee_id)
    var viewed: Place? = none
    var recv_ty = TypeId.unknown()
    var member_name = List<u8>()
    var operands = List<BorrowValue>()
    if callee.kind.is(NodeKind.Field) && arity(callee) == 2usize {
        member_name = text(source, node(source, child(source.syntax, callee, 1usize)).span)
        let base = child(source.syntax, callee, 0usize)
        // A qualified path such as `Type.function` has no receiver.
        if !qualified_path(state, source, base) {
            // An entry on the call itself says how an outer consumer uses this call's
            // result (a temporary receiver), not how this call takes its own receiver.
            let by_call = if let present(frontend.MutArgument.Temporary(_)) = facts.mutable_argument(id) { false } else { !facts.mutable_argument(id).is_none() }
            let mut_arg = by_call || !facts.mutable_argument(base).is_none() ||
                member_name.as_slice() == b"split_at_mut" || member_name.as_slice() == b"as_mut"
            var is_shared_cell_op = false
            let mname = member_name.as_slice()
            if mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" ||
                mname == b"try_borrow_mut" || mname == b"get_ref" {
                if let present(raw_base) = fact_type(mut types, facts, base) {
                    var bty = remap_cell_type(context.cell_remap, mut types, raw_base)
                    if types.is_view(bty) { bty = types.view(bty).payload }
                    if types.is_product(bty) {
                        let bkind = types.product(bty).kind
                        if (if let AggregateKind.RefCell = bkind { true } else { false }) &&
                            (mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" || mname == b"try_borrow_mut") {
                            is_shared_cell_op = true
                        } else if ((if let AggregateKind.Ref = bkind { true } else { false }) ||
                            (if let AggregateKind.RefMut = bkind { true } else { false })) && mname == b"get_ref" {
                            is_shared_cell_op = true
                        }
                    }
                }
            }
            var exclusive = if is_shared_cell_op { false } else { mut_arg }
            if exclusive && std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                std.io.eprint(f"nylon: note: exclusive receiver at {item.span.begin} (call {by_call})\n")
            }
            state.exclusive = exclusive
            var place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, base))
            state.exclusive = false
            let present(found) = state.place_type(types, place) else { throw Unsupported(item.span, 1117u32) }
            var ty = found
            // A receiver that is itself a view is reborrowed: the result views what it refers to.
            if types.is_view(ty) {
                place.project(Projection.dereference())
                ty = types.view(ty).payload
            }
            if exclusive && types.is_product(ty) {
                let rkind = types.product(ty).kind
                if ((if let AggregateKind.RefCell = rkind { true } else { false }) &&
                    (mname == b"borrow" || mname == b"borrow_mut" || mname == b"try_borrow" || mname == b"try_borrow_mut")) ||
                    (((if let AggregateKind.Ref = rkind { true } else { false }) ||
                        (if let AggregateKind.RefMut = rkind { true } else { false })) && mname == b"get_ref") {
                    exclusive = false
                }
            }
            recv_ty = ty
            if !exclusive && !types.is_view(found) &&
                (fat_pair(types, ty) || types.byte_slice_pointer_of(DataType.Store(ty)).is_present()) {
                let value = state.emit(BorrowOp.Load, ty, ValueAccess.Read, List<BorrowValue>(), present(place.duplicate()), item.span)
                { let copied0 = value; operands.push(copied0) }
            } else {
                let value = state.emit(if exclusive { BorrowOp.BorrowMut } else { BorrowOp.BorrowRead }, ty,
                    if exclusive { ValueAccess.Mut } else { ValueAccess.Read }, List<BorrowValue>(), present(place.duplicate()), item.span)
                { let copied0 = value; operands.push(copied0) }
                viewed = present(take place)
            }
        }
    }
    let is_mem_forget = viewed.is_none() && member_name.as_slice() == b"forget" && arguments.len() == 1usize
    for position in 0usize..arguments.len() {
        var given = arguments[position]
        let argument_node = node(source, given)
        if argument_node.kind.is(NodeKind.NamedArgument) && arity(argument_node) == 2usize {
            given = child(source.syntax, argument_node, 1usize)
        }
        if is_mem_forget {
            let arg_place = try lower_place(mut state, source, facts, context, mut types, given)
            let arg_ty = state.place_type(types, arg_place).or(TypeId.unknown())
            let op = if !arg_ty.is_unknown() && !types.is_copy(arg_ty) { BorrowOp.Move } else { BorrowOp.Load }
            let value = state.emit(op, arg_ty, ValueAccess.Owned, List<BorrowValue>(), present(take arg_place), node(source, given).span)
            { let copied0 = value; operands.push(copied0) }
        } else {
            let value = try expression(mut state, source, facts, context, mut types, given)
            { let copied0 = value; operands.push(copied0) }
        }
    }
    var result = type_id(DataType.from_scalar(nylon_types.Scalar.Unit))
    if let present(found) = fact_type(mut types, facts, id) { result = remap_cell_type(context.cell_remap, mut types, found) }
    if !recv_ty.is_unknown() && types.is_product(recv_ty) && !operands.is_empty() && arguments.is_empty() {
        let rkind = types.product(recv_ty).kind
        let is_ref_cell = if let AggregateKind.RefCell = rkind { true } else { false }
        let is_ref_guard = if let AggregateKind.Ref = rkind { true } else if let AggregateKind.RefMut = rkind { true } else { false }
        let m = member_name.as_slice()
        if (is_ref_cell && (m == b"borrow" || m == b"borrow_mut" || m == b"try_borrow" || m == b"try_borrow_mut")) ||
            (is_ref_guard && (m == b"get_ref" || m == b"get_mut")) {
            var machine_name = b"cell.".to_vec()
            for bi in 0usize..m.len() {
                let ch = m[bi]
                machine_name.push(ch)
            }
            var type_args = List<TypeId>()
            type_args.push(recv_ty)
            var cell_ops = List<BorrowValue>()
            { let copied0 = operands[0usize]; cell_ops.push(copied0) }
            let emitted = state.emit(BorrowOp.Machine, result, ValueAccess.Owned, take cell_ops, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].text = take machine_name
                state.function.blocks[state.current].instructions[at].type_arguments = take type_args
            }
            return emitted
        }
    }
    if let present(binding) = binding_of(facts, id), let Binding.ErasedCall(_, shape, slot) = binding, !viewed.is_none(),
        shape < context.erased.len(), slot < context.erased[shape].len(),
        context.erased[shape][slot].parameters.len() == arguments.len() {
        return dispatch_contract(mut state, types, context.erased[shape][slot], result, take operands, item.span)
    }
    if types.is_view(result) || types.contains_views(result, true) || !view_paths(result, types).is_empty() {
        if let present(place) = viewed {
            if !types.is_view(result) && types.is_product(result) && !fat_pair(types, result) &&
                types.product(result).variants.is_empty() && !types.product(result).fields.is_empty() &&
                !operands.is_empty() {
                var contract = placeholder(item.span)
                contract.result = result
                contract.parameters = 1usize
                let self_mut = if let ValueAccess.Mut = operands[0usize].access { true } else { false }
                let self_mode = if self_mut { ParameterMode.Mut } else { ParameterMode.Read }
                contract.locals.push(BorrowLocal(b"self".to_vec(), operands[0usize].ty, self_mut, item.span, self_mode, 0usize, 0u32, false, 0usize))
                contract.result_sources.push(0usize)
                let target = state.closure_base + state.closures.len()
                state.closures.push(take contract)
                var call_ops = List<BorrowValue>()
                { let copied0 = operands[0usize]; call_ops.push(copied0) }
                let emitted = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take call_ops, none, item.span)
                if state.live {
                    let at = state.last()
                    state.function.blocks[state.current].instructions[at].callee = present(target + 0usize)
                }
                return emitted
            }
            let exclusive = if types.is_view(result) {
                if let ParameterMode.Mut = types.view(result).mode { true } else { false }
            } else {
                member_name.as_slice() == b"as_mut"
            }
            return state.emit(if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, result, ValueAccess.Owned,
                List<BorrowValue>(), present(place.duplicate()), item.span)
        }
        if !operands.is_empty() {
            var sources = List<BorrowValue>()
            if static_views_only(types, result) && !mentions_parameter(types, result, 0u32) && !erased_only(types, result) {
                return state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            let erased = erased_only(types, result)
            for oi in 0usize..operands.len() {
                let op_val = operands[oi]
                if erased {
                    if holds_payload(types, op_val.ty) { sources.push(op_val) }
                } else if types.is_view(op_val.ty) || types.contains_views(op_val.ty, true) || fat_pair(types, op_val.ty) {
                    sources.push(op_val)
                }
            }
            if erased && sources.is_empty() {
                return state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            if sources.is_empty() {
                for oi in 0usize..operands.len() { { let copied0 = operands[oi]; sources.push(copied0) } }
            }
            return state.emit(BorrowOp.Cast, result, ValueAccess.Owned, take sources, none, item.span)
        }
    }
    state.emit(BorrowOp.Constant, result, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
}

// A call through `any I` goes to a bodiless function with the method's
// signature, so its views flow as they would for any declaration.
fn dispatch_contract(mut state: Lowering, read types: nylon_types.TypeStore, read method: Signature, result: TypeId, take operands: List<BorrowValue>, span: Span): BorrowValue {
    var parameters = List<Parameter>()
    let exclusive = if let ValueAccess.Mut = operands[0usize].access { true } else { false }
    parameters.push(Parameter(b"self".to_vec(), operands[0usize].ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read }))
    for index in 0usize..method.parameters.len() {
        let parameter = read method.parameters[index]
        parameters.push(Parameter(parameter.name.as_slice().to_vec(), parameter.ty, parameter.mode))
    }
    var contract = placeholder(span)
    contract.result = result
    contract.parameters = parameters.len()
    for index in 0usize..parameters.len() {
        let parameter = read parameters[index]
        contract.locals.push(BorrowLocal(parameter.name.as_slice().to_vec(), parameter.ty, if let ParameterMode.Mut = parameter.mode { true } else { false }, span, parameter.mode, 0usize, index as u32, false, 0usize))
        if (types.is_view(result) || types.contains_views(result, true)) &&
            (reference(parameter.mode) || types.is_view(parameter.ty) || types.contains_views(parameter.ty, true)) &&
            (!erased_only(types, result) || holds_payload(types, parameter.ty)) &&
            !(static_views_only(types, result) && !mentions_parameter(types, result, 0u32) && !erased_only(types, result)) {
            contract.result_sources.push(index + 0usize)
        }
    }
    let target = state.closure_base + state.closures.len()
    state.closures.push(take contract)
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].callee = present(target + 0usize)
    }
    value
}

// The payload of a present optional or successful outcome.
fn unwrap(mut state: Lowering, read types: nylon_types.TypeStore, value: BorrowValue, span: Span): BorrowValue throws Unsupported {
    if !types.is_product(value.ty) || types.product(value.ty).variants.len() != 2usize { throw Unsupported(span, 1196u32) }
    let held = state.declare(b"<unwrapped>".to_vec(), value.ty, true, span)
    state.store(Place.of_local(held), value, span)
    var payload = Place.of_local(held)
    payload.project(Projection.field(1u32))
    let present(ty) = state.place_type(types, payload) else { throw Unsupported(span, 1201u32) }
    state.emit(BorrowOp.Move, ty, ValueAccess.Owned, List<BorrowValue>(), present(take payload), span)
}

fn unwrap_or(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, value: BorrowValue, fallback: NodeId, span: Span): BorrowValue throws Unsupported {
    if !types.is_product(value.ty) || types.product(value.ty).variants.len() != 2usize { throw Unsupported(span, 1206u32) }
    let held = state.declare(b"<optional>".to_vec(), value.ty, true, span)
    state.store(Place.of_local(held), value, span)
    let some = state.block()
    let empty = state.block()
    let done = state.block()
    let place = Place.of_local(held)
    // Both optionals and outcomes keep the usable payload in field 1; only the tag order differs.
    let outcome = types.product(value.ty).fields.len() == 3usize
    variant_branch(mut state, place, if outcome { 0usize } else { 1usize }, some, empty, span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    state.enter(some)
    var payload = Place.of_local(held)
    payload.project(Projection.field(1u32))
    let present(ty) = state.place_type(types, payload) else { throw Unsupported(span, 1221u32) }
    let taken = state.emit(BorrowOp.Move, ty, ValueAccess.Owned, List<BorrowValue>(), present(take payload), span)
    { let copied0 = taken; values.push(copied0) }
    { let copied0 = state.current; blocks.push(copied0) }
    state.jump(done, span)
    state.enter(empty)
    let other = try expression(mut state, source, facts, context, mut types, fallback)
    if state.live {
        { let copied0 = other; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, span)
    }
    state.enter(done)
    merge(mut state, ty, take values, take blocks, span)
}

fn optional_member(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId, operand: NodeId, owner: nylon_types.ProductId, member: usize): BorrowValue throws Unsupported {
    let span = node(source, id).span
    let present(result_ty) = fact_type(mut types, facts, id) else { throw Unsupported(span, 1210u32) }
    let owner_ty = types.product_data(owner).id()
    if member >= types.product(owner_ty).fields.len() { throw Unsupported(span, 1211u32) }
    let field_ty = types.product(owner_ty).fields[member].ty
    let moving = !types.is_copy(field_ty)
    let place = if moving {
        let value = try expression(mut state, source, facts, context, mut types, operand)
        let held = state.declare(b"<optional>".to_vec(), value.ty, true, span)
        state.store(Place.of_local(held), value, span)
        Place.of_local(held)
    } else {
        try lower_place(mut state, source, facts, context, mut types, operand)
    }
    var optional_ty = if let present(ty) = state.place_type(types, place) { ty } else { throw Unsupported(span, 1212u32) }
    var field = place.duplicate()
    var empty_blocks = List<usize>()
    let done = state.block()
    loop {
        let present(payload_ty) = types.optional_payload(optional_ty) else { throw Unsupported(span, 1213u32) }
        let some = state.block()
        let empty = state.block()
        variant_branch(mut state, field, 1usize, some, empty, span)
        empty_blocks.push(empty)
        state.enter(some)
        field.project(Projection.field(1u32))
        if types.is_view(payload_ty) { field.project(Projection.dereference()) }
        if types.is_optional(payload_ty) { optional_ty = payload_ty } else { break }
    }
    field.project(Projection.field(member as u32))
    let value = state.emit(if moving { BorrowOp.Move } else { BorrowOp.Load }, field_ty, ValueAccess.Owned,
        List<BorrowValue>(), present(take field), span)
    var operands = List<BorrowValue>()
    operands.push(value)
    let present_value = construct_variant(mut state, result_ty, 1usize, take operands, span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    values.push(present_value)
    { let copied = state.current; blocks.push(copied) }
    state.jump(done, span)
    let empty = state.block()
    for target in empty_blocks.as_slice() {
        state.enter(target)
        state.jump(empty, span)
    }
    state.enter(empty)
    values.push(construct_variant(mut state, result_ty, 0usize, List<BorrowValue>(), span))
    { let copied = state.current; blocks.push(copied) }
    state.jump(done, span)
    state.enter(done)
    merge(mut state, result_ty, take values, take blocks, span)
}

// Names a single pattern introduces into the enclosing scope.
fn pattern_names(read source: SourceFile, id: NodeId, mut out: List<List<u8>>): Unit {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) {
        let spelled = text(source, item.span)
        if spelled.as_slice() != b"_" { out.push(take spelled) }
        return
    }
    for index in 0usize..arity(item) {
        pattern_names(source, child(source.syntax, item, index), mut out)
    }
}

fn is_shadowed(read shadowed: List<List<u8>>, read name: [u8]): bool {
    for index in 0usize..shadowed.len() {
        if shadowed[index].as_slice() == name { return true }
    }
    false
}

fn mutating_receiver(read facts: BodyFacts, read context: Context, id: NodeId): bool {
    let present(binding) = binding_of(facts, id) else { return false }
    let present(target) = (match binding { Binding.ValueReceiverCall(found) => present(found), _ => none }) else { return false }
    if target.module_index >= context.offsets.len() { return false }
    let index = context.offsets[target.module_index] + target.index
    if index >= context.signatures.len() || context.signatures[index].parameters.is_empty() { return false }
    if let ParameterMode.Mut = context.signatures[index].parameters[0usize].mode { true } else { false }
}

// The outer names a closure body mentions, respecting lexical shadowing, and whether each is written through.
fn used_names(read source: SourceFile, read facts: BodyFacts, read context: Context, id: NodeId, writing: bool,
    mut shadowed: List<List<u8>>, mut names: List<List<u8>>, mut written: List<bool>): Unit {
    let item = node(source, id)
    let writes = writing || (facts.mutable_argument(id).is_present() && !(if let present(frontend.MutArgument.Temporary(_)) = facts.mutable_argument(id) { true } else { false }))
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if is_shadowed(shadowed, name.as_slice()) { return }
        for index in 0usize..names.len() {
            if names[index].as_slice() == name.as_slice() {
                if writes { written[index] = true }
                return
            }
        }
        names.push(take name)
        { let copied0 = writes; written.push(copied0) }
        return
    }
    if item.kind.is(NodeKind.Block) {
        let mark = shadowed.len()
        for index in 0usize..arity(item) {
            let stmt_id = child(source.syntax, item, index)
            let stmt = node(source, stmt_id)
            if stmt.kind.is(NodeKind.Binding) && arity(stmt) >= 2usize {
                for pi in 1usize..arity(stmt) {
                    used_names(source, facts, context, child(source.syntax, stmt, pi), false, mut shadowed, mut names, mut written)
                }
                pattern_names(source, child(source.syntax, stmt, 0usize), mut shadowed)
            } else {
                used_names(source, facts, context, stmt_id, false, mut shadowed, mut names, mut written)
            }
        }
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.Arm) && arity(item) >= 2usize {
        let mark = shadowed.len()
        pattern_names(source, child(source.syntax, item, 0usize), mut shadowed)
        for index in 1usize..arity(item) {
            used_names(source, facts, context, child(source.syntax, item, index), false, mut shadowed, mut names, mut written)
        }
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.For) && arity(item) >= 3usize {
        let count = arity(item)
        let iter_idx = count - 2usize
        let body_idx = count - 1usize
        let pat_idx = count - 3usize
        used_names(source, facts, context, child(source.syntax, item, iter_idx), false, mut shadowed, mut names, mut written)
        let mark = shadowed.len()
        pattern_names(source, child(source.syntax, item, pat_idx), mut shadowed)
        used_names(source, facts, context, child(source.syntax, item, body_idx), false, mut shadowed, mut names, mut written)
        shadowed.truncate(mark)
        return
    }
    if item.kind.is(NodeKind.Closure) && arity(item) >= 1usize {
        let mark = shadowed.len()
        for index in 0usize..arity(item) {
            let part = node(source, child(source.syntax, item, index))
            if part.kind.is(NodeKind.Parameters) {
                for pi in 0usize..arity(part) {
                    let param = node(source, child(source.syntax, part, pi))
                    if arity(param) > 0usize { pattern_names(source, child(source.syntax, param, 0usize), mut shadowed) }
                }
            }
        }
        used_names(source, facts, context, child(source.syntax, item, arity(item) - 1usize), false, mut shadowed, mut names, mut written)
        shadowed.truncate(mark)
        return
    }
    let spelled = operator_text(source, item)
    let exclusive = item.kind.is(NodeKind.Unary) && spelled.as_slice() == b"mut"
    let inherits = item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index) || item.kind.is(NodeKind.Group)
    let mutates_base = item.kind.is(NodeKind.Call) && mutating_receiver(facts, context, id)
    for index in 0usize..arity(item) {
        let first = index == 0usize
        let inner = exclusive || (first && item.kind.is(NodeKind.Assign)) || (first && inherits && writes) || (first && mutates_base)
        used_names(source, facts, context, child(source.syntax, item, index), inner, mut shadowed, mut names, mut written)
    }
}

// A closure value captures views (or, for `take fn`, the values); its body is a
// function over that environment.
// The type the facts give a use of `name` inside `root`, searched depth first.
fn name_use_type(read source: SourceFile, read facts: BodyFacts, mut types: nylon_types.TypeStore, root: NodeId, read name: [u8], depth: u32): TypeId? {
    if depth > 64u32 { return none }
    let item = node(source, root)
    if item.kind.is(NodeKind.Name) && text(source, item.span).as_slice() == name {
        return fact_type(mut types, facts, root)
    }
    for index in 0usize..arity(item) {
        if let present(found) = name_use_type(source, facts, mut types, child(source.syntax, item, index), name, depth + 1u32) { return present(found) }
    }
    none
}

// Whether any expression below a node carries a fact of this body.
fn typed_within(read source: SourceFile, read facts: BodyFacts, root: NodeId): bool {
    var pending = List<NodeId>()
    let top = node(source, root)
    for index in 0usize..arity(top) { pending.push(child(source.syntax, top, index)) }
    while let present(current) = pending.pop() {
        if facts.expression(current).is_present() { return true }
        let part = node(source, current)
        for index in 0usize..arity(part) { pending.push(child(source.syntax, part, index)) }
    }
    false
}

fn closure(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) == 0usize { throw Unsupported(item.span, 1352u32) }
    // A function literal the body's facts never typed was checked as a function of its own; here it
    // is only a function value, which holds no loan of this body.
    if facts.expression(id).is_none() && facts.expression(child(source.syntax, item, arity(item) - 1usize)).is_none() {
        return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    let body_id = child(source.syntax, item, arity(item) - 1usize)
    // A literal handed to a generic callable (`stream_state(cell, fn(): T { ... })`) gets a function
    // of its own, whose facts hold its body; this body typed only the literal itself.
    if !typed_within(source, facts, body_id) {
        if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
            std.io.eprint(f"nylon: note: function literal checked on its own at {item.span.begin}\n")
        }
        return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    var taking = false
    var parameter_list: NodeId? = none
    var shadowed = List<List<u8>>()
    for index in 0usize..arity(item) {
        let part_id = child(source.syntax, item, index)
        let part = node(source, part_id)
        if part.kind.is(NodeKind.Modifier) {
            let spelled = text(source, part.span)
            if spelled.as_slice() == b"take" { taking = true }
        }
        if part.kind.is(NodeKind.Parameters) {
            parameter_list = present(part_id)
            for pi in 0usize..arity(part) {
                let param = node(source, child(source.syntax, part, pi))
                if arity(param) > 0usize { pattern_names(source, child(source.syntax, param, 0usize), mut shadowed) }
            }
        }
    }
    var names = List<List<u8>>()
    var written = List<bool>()
    used_names(source, facts, context, body_id, false, mut shadowed, mut names, mut written)

    var operands = List<BorrowValue>()
    var components = List<TypeId>()
    var captured = List<List<u8>>()
    var viewed = List<bool>()
    var mutates = false
    for index in 0usize..names.len() {
        let present(found) = state.lookup(names[index]) else { continue }
        let present(ty) = state.place_type(types, found) else { throw Unsupported(item.span, 1383u32) }
        var held = ty
        var op = BorrowOp.Load
        var view = false
        if taking {
            if !types.is_copy(ty) { op = BorrowOp.Move }
        } else if !types.is_view(ty) {
            let exclusive = written[index]
            if exclusive { mutates = true }
            held = types.view_type(ty, if exclusive { ParameterMode.Mut } else { ParameterMode.Read })
            op = if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
            view = true
        }
        let value = state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(found.duplicate()), item.span)
        { let copied0 = value; operands.push(copied0) }
        { let copied0 = held; components.push(copied0) }
        captured.push(names[index].as_slice().to_vec())
        { let copied0 = view; viewed.push(copied0) }
    }

    var parameters = List<Parameter>()
    var environment = TypeId.unknown()
    if !components.is_empty() {
        let count = components.len() as u32
        var copies = List<TypeId>()
        for index in 0usize..components.len() { { let copied0 = components[index]; copies.push(copied0) } }
        environment = types.structural(AggregateKind.Tuple, take copies, count)
        parameters.push(Parameter(b"<environment>".to_vec(), environment, if mutates { ParameterMode.Mut } else { ParameterMode.Read }))
    }
    let captures = parameters.len()
    var patterns = List<NodeId>()
    if let present(list_id) = parameter_list {
        let list = node(source, list_id)
        for index in 0usize..arity(list) {
            let parameter_id = child(source.syntax, list, index)
            let parameter = node(source, parameter_id)
            if arity(parameter) == 0usize { throw Unsupported(parameter.span, 1419u32) }
            // A closure parameter's type may be recorded on its pattern or its annotation instead.
            var typed = fact_type(mut types, facts, parameter_id)
            for part in 0usize..arity(parameter) {
                if typed.is_none() { typed = fact_type(mut types, facts, child(source.syntax, parameter, part)) }
            }
            // Otherwise the closure's own callable type lists it.
            if typed.is_none(), let present(callable) = fact_type(mut types, facts, id), types.is_callable_entry(callable),
                index < types.callable(callable).parameters.len() {
                let declared = types.callable(callable).parameters[index].ty
                if !declared.is_unknown() { typed = present(canonical(types, DataType.Store(declared))) }
            }
            // A function literal checked as a function of its own leaves its parameters untyped here,
            // but the body's uses of a parameter carry its type.
            if typed.is_none() {
                let wanted = text(source, node(source, child(source.syntax, parameter, 0usize)).span)
                typed = name_use_type(source, facts, mut types, body_id, wanted.as_slice(), 0u32)
            }
            // A primitive annotation (`fn(read value: i32)`) names its type directly.
            if typed.is_none() && arity(parameter) >= 2usize {
                let annotation = node(source, child(source.syntax, parameter, arity(parameter) - 1usize))
                if annotation.kind.is(NodeKind.TypeName), let present(scalar) = primitive_annotation(text(source, annotation.span).as_slice()) {
                    typed = present(type_id(DataType.from_scalar(scalar)))
                }
            }
            if typed.is_none() && std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                let has_fact = facts.expression(parameter_id).is_present()
                let closure_typed = fact_type(mut types, facts, id).is_present()
                std.io.eprint(f"nylon: note: closure parameter untyped: fact {has_fact} closure typed {closure_typed}\n")
            }
            let present(found) = typed else { throw Unsupported(parameter.span, 1420u32) }
            var ty = found
            let spelled = operator_text(source, parameter)
            var mode = if spelled.as_slice() == b"read" { ParameterMode.Read } else if spelled.as_slice() == b"mut" { ParameterMode.Mut } else if spelled.as_slice() == b"take" { ParameterMode.Take } else { ParameterMode.Value }
            if reference(mode) && types.is_view(ty) { ty = types.view(ty).payload } else if reference(mode) { mode = ParameterMode.Value }
            let pattern = child(source.syntax, parameter, 0usize)
            let name = text(source, node(source, pattern).span)
            { let copied0 = pattern; patterns.push(copied0) }
            parameters.push(Parameter(take name, ty, mode))
        }
    }
    var result = type_id(DataType.from_scalar(nylon_types.Scalar.Unit))
    if let present(found) = fact_type(mut types, facts, body_id) { result = found }

    var locals = List<BorrowLocal>()
    var visible = List<Named>()
    for index in 0usize..parameters.len() {
        let parameter = read parameters[index]
        locals.push(BorrowLocal(parameter.name.as_slice().to_vec(), parameter.ty, if let ParameterMode.Mut = parameter.mode { true } else { false }, item.span, parameter.mode, 0usize, index as u32, false, 0usize))
        visible.push(Named(parameter.name.as_slice().to_vec(), index + 0usize, List<Projection>()))
    }
    for index in 0usize..captured.len() {
        var fields = List<Projection>()
        fields.push(Projection.field(index as u32))
        if viewed[index] { fields.push(Projection.dereference()) }
        visible.push(Named(captured[index].as_slice().to_vec(), 0usize, take fields))
    }
    var parents = List<usize?>()
    parents.push(none)
    var function = BorrowFunction(b"closure".to_vec(), result, parameters.len(), take locals, List<BorrowBlock>(),
        take parents, List<usize>(), List<usize>(), List<WithinFlow>(), false, false, false, false, item.span, 0usize,
        TypeId.unknown(), none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
    if types.contains_views(result, true) || types.is_view(result) {
        for index in 0usize..parameters.len() { function.result_sources.push(index + 0usize) }
    }
    var scopes = List<usize>()
    scopes.push(0usize)
    let base = state.closure_base + state.closures.len()
    var child_state = Lowering(take function, 0usize, true, take scopes, take visible, List<LoopTargets>(), parameters.len() as u32, state.depth + 1usize, false, TypeId.unknown(), List<BorrowFunction>(), base, List<u32>(), List<usize>(), List<Signature>(), none)
    let _ = child_state.block()
    for index in 0usize..patterns.len() {
        let pattern = node(source, patterns[index])
        if !pattern.kind.is(NodeKind.Name) {
            try pattern_bind(mut child_state, source, mut types, patterns[index], Place.of_local(captures + index), ParameterMode.Read)
        }
    }
    let value = try expression(mut child_state, source, facts, context, mut types, body_id)
    if child_state.live { leave(mut child_state, types, value, false, item.span) }
    finish_blocks(mut child_state)
    drain(mut child_state.closures, mut state.closures)
    let position = state.closure_base + state.closures.len()
    let body = core.mem.replace(mut child_state.function, placeholder(item.span))
    state.closures.push(take body)
    { let copied0 = id.index; state.closure_nodes.push(copied0) }
    state.closure_indices.push(position + 0usize)
    state.closure_signatures.push(Signature(take parameters, result, TypeId.unknown(), false, false))

    if operands.is_empty() {
        let present(ty) = fact_type(mut types, facts, id) else { return state.unit(types, item.span) }
        return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    }
    state.emit(BorrowOp.Construct, environment, ValueAccess.Owned, take operands, none, item.span)
}

fn closure_call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId, closure_node: NodeId, callee_id: NodeId, read arguments: List<NodeId>): BorrowValue throws Unsupported {
    let item = node(source, id)
    var found: usize? = none
    for index in 0usize..state.closure_nodes.len() {
        if state.closure_nodes[index] == closure_node.index { found = present(index + 0usize) }
    }
    let present(at) = found else { throw Unsupported(item.span, 1490u32) }
    let target = state.closure_indices[at]
    let expects = state.closure_signatures[at].parameters.len()
    if expects < arguments.len() || expects > arguments.len() + 1usize { throw Unsupported(item.span, 1493u32) }
    let environment = expects - arguments.len()
    var operands = List<BorrowValue>()
    for position in 0usize..expects {
        let expected = state.closure_signatures[at].parameters[position].ty
        let mode = state.closure_signatures[at].parameters[position].mode
        let given = if position < environment { callee_id } else { arguments[position - environment] }
        let value = try argument(mut state, source, facts, context, mut types, given, expected, mode, false)
        { let copied0 = value; operands.push(copied0) }
    }
    let result = state.closure_signatures[at].result
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, item.span)
    if state.live {
        let last = state.last()
        state.function.blocks[state.current].instructions[last].callee = present(target + 0usize)
    }
    value
}

fn placeholder(span: Span): BorrowFunction {
    var parents = List<usize?>()
    parents.push(none)
    BorrowFunction(List<u8>(), TypeId.unknown(), 0usize, List<BorrowLocal>(), List<BorrowBlock>(), take parents,
        List<usize>(), List<usize>(), List<WithinFlow>(), false, false, true, false, span, 0usize, TypeId.unknown(),
        none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
}

// Blocks no path reaches still need a terminator.
fn finish_blocks(mut state: Lowering): Unit {
    for block in 0usize..state.function.blocks.len() {
        if let BorrowExit.None = state.function.blocks[block].exit.kind {
            state.function.blocks[block].exit.kind = BorrowExit.Unreachable
        }
    }
}

// Moves every function of `from` onto the end of `into`, in order.
fn drain(mut from: List<BorrowFunction>, mut into: List<BorrowFunction>): Unit {
    var reversed = List<BorrowFunction>()
    loop {
        let present(function) = from.pop() else { break }
        reversed.push(take function)
    }
    loop {
        let present(function) = reversed.pop() else { break }
        into.push(take function)
    }
}

// The operand under `read`, `mut` and parentheses.
// Whether every view `ty` holds is spelled with the static region (a diagnostic's
// `read Text from static` message, also on an outcome's error side): such a value carries no
// loan of any input.
fn static_views_only(read types: nylon_types.TypeStore, ty: TypeId): bool {
    !lowered_view(types, ty, 0u32) && view_reach(types, ty, 0u32, false) == 1u32
}

// 0: holds no view; 1: holds only static views; 2: holds a view of some other region.
// As in the seed, a declared product or enum with no region or type parameters holds only
// static erased values (`Heap<any CoreError>` in `io.Error`); its views must still say `static`.
fn view_reach(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, declared: bool): u32 {
    var seen = List<TypeId>()
    var seen_declared = List<TypeId>()
    view_reach_in(types, ty, depth, declared, mut seen, mut seen_declared)
}

// A type already reached under the same `declared` answers 0 here: its views were counted where first
// reached, and the overall answer is the largest found anywhere.
fn view_reach_in(read types: nylon_types.TypeStore, ty: TypeId, depth: u32, declared: bool,
    mut seen: List<TypeId>, mut seen_declared: List<TypeId>): u32 {
    if ty.is_unknown() || !types.contains(ty) { return 0u32 }
    if types.is_view(ty) { return if static_view(types, ty) { 1u32 } else { 2u32 } }
    if types.is_erased(ty) {
        return if static_view(types, ty) || (declared && types.erased(ty).bound.is_unspecified()) { 1u32 } else { 2u32 }
    }
    if depth > 64u32 { return 2u32 }
    if declared { if seen_type(mut seen_declared, ty) { return 0u32 } } else if seen_type(mut seen, ty) { return 0u32 }
    if types.is_slice(ty) { return view_reach_in(types, types.slice(ty).element, depth + 1u32, declared, mut seen, mut seen_declared) }
    if !types.is_product(ty) { return 0u32 }
    var reach = 0u32
    let aggregate = read types.product(ty)
    let nominal = (if let AggregateKind.Product = aggregate.kind { true } else if let AggregateKind.Enumeration = aggregate.kind { true } else { false })
    let inner_declared = declared || (nominal && aggregate.region_arguments.is_empty() && aggregate.region_origin.is_unknown() &&
        aggregate.generic_arguments.is_empty())
    for index in 0usize..aggregate.fields.len() {
        let inner = view_reach_in(types, aggregate.fields[index].ty, depth + 1u32, inner_declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    for index in 0usize..aggregate.components.len() {
        let inner = view_reach_in(types, aggregate.components[index], depth + 1u32, declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    for index in 0usize..aggregate.generic_arguments.len() {
        let inner = view_reach_in(types, aggregate.generic_arguments[index], depth + 1u32, declared, mut seen, mut seen_declared)
        if inner > reach { reach = inner }
    }
    reach
}

// Whether a loop's sequence is spelled `take items` (through groups).
fn consuming_sequence(read source: SourceFile, start: NodeId): bool {
    var id = start
    loop {
        let item = node(source, id)
        if arity(item) != 1usize { return false }
        if item.kind.is(NodeKind.Group) { id = child(source.syntax, item, 0usize); continue }
        return item.kind.is(NodeKind.Unary) && operator_text(source, item).as_slice() == b"take"
    }
}

// A static item the facts leave unbound, or bind only as a static cell passed by reference
// (`stream_state(STDIN_STATE, ...)`).
fn static_binding(read facts: BodyFacts, id: NodeId): bool {
    let present(binding) = binding_of(facts, id) else { return true }
    match binding {
        Binding.OptionalCellArgument(_, _) | Binding.ReadOptionalCell(_, _) | Binding.ReplaceOptionalCell(_, _) => true,
        _ => false
    }
}

// Whether `name` is spelled as a static item (upper case, digits and underscores).
fn static_item_name(read name: [u8]): bool {
    if name.len() < 2usize || name[0usize] < b'A' || name[0usize] > b'Z' { return false }
    for index in 0usize..name.len() {
        let b = name[index]
        if !((b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') || b == b'_') { return false }
    }
    true
}

fn borrowed_operand(read source: SourceFile, start: NodeId): NodeId {
    var id = start
    loop {
        let item = node(source, id)
        if arity(item) != 1usize { return id }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            id = child(source.syntax, item, 0usize)
            continue
        }
        // `unsafe { read *p }` borrows what its one expression names.
        if item.kind.is(NodeKind.Block) {
            let only = child(source.syntax, item, 0usize)
            if node(source, only).semicolon { return id }
            id = only
            continue
        }
        if !item.kind.is(NodeKind.Unary) { return id }
        let spelled = operator_text(source, item)
        if spelled.as_slice() != b"read" && spelled.as_slice() != b"mut" { return id }
        id = child(source.syntax, item, 0usize)
    }
}

fn argument(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId, expected: TypeId, mode: ParameterMode, reserved: bool): BorrowValue throws Unsupported {
    let span = node(source, id).span
    // A view in its lowered form (`<slice_u8>`, `<text>`, `ptr<read [u8]>`) passed by read
    // (or returned from a call) passes that view on as is: borrowing the local/temporary
    // holding it would tie the callee's result to this frame.
    if reference(mode), let present(found) = fact_type(mut types, facts, id) {
        let is_read = if let ParameterMode.Read = mode { true } else { false }
        let is_byte_ptr = types.byte_slice_pointer_of(DataType.Store(found)).is_present()
        if (fat_pair(types, found) && (is_read || node(source, id).kind.is(NodeKind.Call))) ||
            (is_byte_ptr && (is_read || found.index != expected.index)) {
            return try expression(mut state, source, facts, context, mut types, id)
        }
    }
    if reference(mode) {
        state.exclusive = if let ParameterMode.Mut = mode { true } else { false }
        var place = try lower_place(mut state, source, facts, context, mut types, borrowed_operand(source, id))
        state.exclusive = false
        var present_type = state.place_type(types, place)
        // A local holding a lowered read view (`<slice_u8>`, `<text>`, `ptr<read [u8]>`) whose
        // expression fact was typed as a view still passes that view directly rather than
        // borrowing the local slot holding it.
        if let present(current) = present_type {
            let is_read = if let ParameterMode.Read = mode { true } else { false }
            let is_byte_ptr = types.byte_slice_pointer_of(DataType.Store(current)).is_present()
            if (fat_pair(types, current) && is_read) ||
                (is_byte_ptr && (is_read || current.index != expected.index)) {
                return state.emit(BorrowOp.Load, current, ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
            }
        }
        // Passing a reference through reborrows what it refers to.
        if let present(current) = present_type, current.index != expected.index, types.is_view(current) {
            place.project(Projection.dereference())
            present_type = present(types.view(current).payload)
        }
        let op = if let ParameterMode.Read = mode { BorrowOp.BorrowRead } else if reserved { BorrowOp.ReserveMut } else { BorrowOp.BorrowMut }
        let access = if let ParameterMode.Read = mode { ValueAccess.Read } else { ValueAccess.Mut }
        let ty = present_type.or(expected)
        return state.emit(op, ty, access, List<BorrowValue>(), present(take place), span)
    }
    // A plain place passed where a view is declared is borrowed implicitly.
    if types.is_view(expected) {
        let actual = fact_type(mut types, facts, id)
        let is_view = if let present(found) = actual { types.is_view(found) } else { false }
        if !is_view && node(source, id).kind.is(NodeKind.Name) {
            var place = try lower_place(mut state, source, facts, context, mut types, id)
            let held = state.place_type(types, place)
            let already = if let present(found) = held { types.is_view(found) } else { false }
            if !already {
                let exclusive = if let ParameterMode.Mut = types.view(expected).mode { true } else { false }
                return state.emit(if exclusive { BorrowOp.ViewMut } else { BorrowOp.ViewRead }, expected,
                    ValueAccess.Owned, List<BorrowValue>(), present(take place), span)
            }
        }
    }
    try expression(mut state, source, facts, context, mut types, id)
}

fn call(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 1598u32) }
    let callee_id = child(source.syntax, item, 0usize)
    let list = node(source, child(source.syntax, item, 1usize))
    var arguments = List<NodeId>()
    for index in 0usize..arity(list) {
        let found = child(source.syntax, list, index)
        { let copied0 = found; arguments.push(copied0) }
    }
    // Intrinsics such as `core.mem.size_of<T>()` and builtin methods record no binding.
    let present(binding) = binding_of(facts, id) else { return try builtin_call(mut state, source, facts, context, mut types, id, callee_id, arguments) }
    if let Binding.ConstructVariant(ordinal) = binding {
        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1608u32) }
        var has_named = false
        for index in 0usize..arguments.len() {
            if node(source, arguments[index]).kind.is(NodeKind.NamedArgument) { has_named = true; break }
        }
        var operands = List<BorrowValue>()
        if has_named && types.is_product(ty) && ordinal < types.product(ty).variants.len() {
            var vfields = List<usize>()
            for vi in 0usize..types.product(ty).variants[ordinal].fields.len() {
                vfields.push(types.product(ty).variants[ordinal].fields[vi] as usize)
            }
            var evaluated = List<BorrowValue?>()
            for _ in 0usize..vfields.len() { var nothing: BorrowValue? = none; evaluated.push(nothing) }
            var next = 0usize
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize {
                    let fname = text(source, node(source, child(source.syntax, arg_node, 0usize)).span)
                    let val_id = child(source.syntax, arg_node, 1usize)
                    var slot = vfields.len()
                    for vi in 0usize..vfields.len() {
                        let fidx = vfields[vi]
                        if fidx < types.product(ty).fields.len() && types.product(ty).fields[fidx].name.as_slice() == fname.as_slice() {
                            slot = vi + 0usize
                        }
                    }
                    let value = try expression(mut state, source, facts, context, mut types, val_id)
                    if slot < vfields.len() { { let copied0 = value; evaluated[slot] = present(copied0) } }
                } else {
                    let value = try expression(mut state, source, facts, context, mut types, arguments[index])
                    if next < vfields.len() { { let copied0 = value; evaluated[next] = present(copied0) } }
                    next += 1usize
                }
            }
            for vi in 0usize..vfields.len() {
                if let present(value) = evaluated[vi] {
                    { let copied0 = value; operands.push(copied0) }
                } else {
                    let fidx = vfields[vi]
                    let fty = if fidx < types.product(ty).fields.len() { types.product(ty).fields[fidx].ty } else { TypeId.unknown() }
                    let value = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    { let copied0 = value; operands.push(copied0) }
                }
            }
        } else {
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[index] }
                let value = try expression(mut state, source, facts, context, mut types, val_id)
                { let copied0 = value; operands.push(copied0) }
            }
        }
        return construct_variant(mut state, ty, ordinal, take operands, item.span)
    }
    match binding {
        Binding.ClosureCall(closure_node) => {
            return try closure_call(mut state, source, facts, context, mut types, id, closure_node, callee_id, arguments)
        },
        Binding.IndirectCall(_) => {
            let target = try expression(mut state, source, facts, context, mut types, callee_id)
            var call_operands = List<BorrowValue>()
            for position in 0usize..arguments.len() {
                let arg_node = node(source, arguments[position])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[position] }
                let value = try expression(mut state, source, facts, context, mut types, val_id)
                { let copied0 = value; call_operands.push(copied0) }
            }
            let result = fact_type(mut types, facts, id).or(type_id(DataType.from_scalar(nylon_types.Scalar.Unit)))
            let value = state.emit(BorrowOp.IndirectCall, result, ValueAccess.Owned, take call_operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].target = present(target)
            }
            return value
        },
        Binding.OptionalUnwrap(operand) | Binding.OutcomeUnwrap(operand) => {
            let value = try expression(mut state, source, facts, context, mut types, operand)
            return try unwrap(mut state, types, value, item.span)
        },
        Binding.OptionalOr(operand, fallback) => {
            let value = try expression(mut state, source, facts, context, mut types, operand)
            return try unwrap_or(mut state, source, facts, context, mut types, value, fallback, item.span)
        },
        Binding.OptionalMember(operand, owner, member) => {
            return try optional_member(mut state, source, facts, context, mut types, id, operand, owner, member)
        },
        Binding.OptionalCheck(operand, _) | Binding.OptionalClone(operand, _) | Binding.OutcomeCheck(operand, _) => {
            let place = try lower_place(mut state, source, facts, context, mut types, operand)
            if let present(pty) = state.place_type(types, place) {
                let _ = state.emit(BorrowOp.Load, pty, ValueAccess.Read, List<BorrowValue>(), present(take place), item.span)
            }
            return try literal(mut state, facts, mut types, id, item.span)
        },
        _ => {}
    }
    if let Binding.Construct(prod) = binding {
        let present(raw_ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1698u32) }
        let ty = if types.is_view(raw_ty) {
            let pd = types.product_data(prod)
            canonical(mut types, pd)
        } else { raw_ty }
        var has_named = false
        for index in 0usize..arguments.len() {
            if node(source, arguments[index]).kind.is(NodeKind.NamedArgument) { has_named = true; break }
        }
        var operands = List<BorrowValue>()
        if has_named && types.is_product(ty) {
            let fcount = types.product(ty).fields.len()
            var evaluated = List<BorrowValue?>()
            for _ in 0usize..fcount { var nothing: BorrowValue? = none; evaluated.push(nothing) }
            var next = 0usize
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize {
                    let fname = text(source, node(source, child(source.syntax, arg_node, 0usize)).span)
                    let val_id = child(source.syntax, arg_node, 1usize)
                    var slot = fcount
                    for fi in 0usize..fcount {
                        if types.product(ty).fields[fi].name.as_slice() == fname.as_slice() { slot = fi + 0usize }
                    }
                    let value = try expression(mut state, source, facts, context, mut types, val_id)
                    if slot < fcount { { let copied0 = value; evaluated[slot] = present(copied0) } }
                } else {
                    let value = try expression(mut state, source, facts, context, mut types, arguments[index])
                    if next < fcount { { let copied0 = value; evaluated[next] = present(copied0) } }
                    next += 1usize
                }
            }
            for fi in 0usize..fcount {
                if let present(value) = evaluated[fi] {
                    { let copied0 = value; operands.push(copied0) }
                } else {
                    let fty = types.product(ty).fields[fi].ty
                    let value = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    { let copied0 = value; operands.push(copied0) }
                }
            }
        } else {
            for index in 0usize..arguments.len() {
                let arg_node = node(source, arguments[index])
                let val_id = if arg_node.kind.is(NodeKind.NamedArgument) && arity(arg_node) == 2usize { child(source.syntax, arg_node, 1usize) } else { arguments[index] }
                let value = try expression(mut state, source, facts, context, mut types, val_id)
                { let copied0 = value; operands.push(copied0) }
            }
        }
        return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    let direct = match binding {
        Binding.Function(_) | Binding.ValueReceiverCall(_) | Binding.ClosureEnvCall(_) | Binding.CaptureCall(_, _, _) | Binding.ThrowingCall(_, _, _) => true,
        _ => false
    }
    if !direct { return try builtin_call(mut state, source, facts, context, mut types, id, callee_id, arguments) }
    var is_value_receiver = false
    var is_closure_env_call = false
    let target = match binding {
        Binding.Function(found) => found,
        Binding.ValueReceiverCall(found) => {
            is_value_receiver = true
            found
        },
        Binding.ClosureEnvCall(found) => {
            is_closure_env_call = true
            found
        },
        Binding.CaptureCall(found, _, vr) => {
            is_value_receiver = vr
            found
        },
        Binding.ThrowingCall(found, _, vr) => {
            is_value_receiver = vr
            found
        },
        _ => { throw Unsupported(item.span, 1765u32) }
    }
    if target.module_index >= context.offsets.len() { throw Unsupported(item.span, 1767u32) }
    let index = context.offsets[target.module_index] + target.index
    if index >= context.signatures.len() { throw Unsupported(item.span, 1769u32) }
    var method = false
    if is_closure_env_call {
        var with_env = List<NodeId>()
        with_env.push(callee_id)
        for position in 0usize..arguments.len() { { let copied0 = arguments[position]; with_env.push(copied0) } }
        arguments = take with_env
    } else {
        let actual_callee = if node(source, callee_id).kind.is(NodeKind.GenericApply) && arity(node(source, callee_id)) > 0usize {
            child(source.syntax, node(source, callee_id), 0usize)
        } else { callee_id }
        let callee_node = node(source, actual_callee)
        let base_is_value = callee_node.kind.is(NodeKind.Field) && arity(callee_node) == 2usize && {
            let base_id = child(source.syntax, callee_node, 0usize)
            let base_node = node(source, base_id)
            facts.expression(base_id).is_present() ||
                (base_node.kind.is(NodeKind.Name) && state.lookup(text(source, base_node.span)).is_present())
        }
        // A receiver that is itself a call (`slot.as_mut().poll(..)`) carries no fact of its own here;
        // one argument fewer than the parameters still marks a method call.
        let receiver_by_count = context.signatures[index].has_receiver && !context.signatures[index].variadic &&
            arguments.len() + 1usize == context.signatures[index].parameters.len()
        let polled = context.polls.contains(index)
        method = callee_node.kind.is(NodeKind.Field) && (polled || is_value_receiver || (context.signatures[index].has_receiver && (base_is_value || receiver_by_count)))
        if method {
            if !callee_node.kind.is(NodeKind.Field) || arity(callee_node) != 2usize { throw Unsupported(item.span, 1782u32) }
            var with_receiver = List<NodeId>()
            with_receiver.push(child(source.syntax, callee_node, 0usize))
            for position in 0usize..arguments.len() { { let copied0 = arguments[position]; with_receiver.push(copied0) } }
            arguments = take with_receiver
        }
    }
    // Evaluate arguments in written source order, then place each into its parameter slot.
    let expects = context.signatures[index].parameters.len()
    let variadic = context.signatures[index].variadic
    var evaluated = List<BorrowValue?>()
    for _ in 0usize..expects {
        var nothing: BorrowValue? = none
        evaluated.push(nothing)
    }
    var extra_operands = List<BorrowValue>()
    var reservation: BorrowValue? = none
    var next = 0usize
    for position in 0usize..arguments.len() {
        let given = node(source, arguments[position])
        var slot = next
        var value_id = arguments[position]
        if given.kind.is(NodeKind.NamedArgument) && arity(given) == 2usize {
            let name = text(source, node(source, child(source.syntax, given, 0usize)).span)
            value_id = child(source.syntax, given, 1usize)
            slot = expects
            for candidate in 0usize..expects {
                if context.signatures[index].parameters[candidate].name.as_slice() == name.as_slice() { slot = candidate + 0usize }
            }
        } else { next += 1usize }
        if slot >= expects {
            if variadic || context.polls.contains(index) {
                let value = try expression(mut state, source, facts, context, mut types, value_id)
                { let copied0 = value; extra_operands.push(copied0) }
                continue
            }
            if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_present() {
                let have = arguments.len()
                let want = expects
                let has_self = context.signatures[index].has_receiver
                let callee_module = target.module_index
                let callee_index = target.index
                std.io.eprint(f"nylon: note: call has {have} arguments for {want} parameters (receiver {has_self}, method {method}, callee {callee_module}:{callee_index})\n")
            }
            throw Unsupported(item.span, 1817u32)
        }
        let expected = context.signatures[index].parameters[slot].ty
        let mode = context.signatures[index].parameters[slot].mode
        // A mutable receiver is reserved while the arguments are evaluated.
        let reserved = method && slot == 0usize && (if let ParameterMode.Mut = mode { true } else { false })
        let value = try argument(mut state, source, facts, context, mut types, value_id, expected, mode, reserved)
        if reserved { reservation = present(value) }
        { let copied0 = value; evaluated[slot] = present(copied0) }
    }
    var operands = List<BorrowValue>()
    for position in 0usize..expects {
        if let present(value) = evaluated[position] {
            { let copied0 = value; operands.push(copied0) }
        } else {
            // An omitted argument takes its default, which holds no view.
            let expected = context.signatures[index].parameters[position].ty
            let value = state.emit(BorrowOp.Constant, expected, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            { let copied0 = value; operands.push(copied0) }
        }
    }
    for extra in 0usize..extra_operands.len() {
        let copied0 = extra_operands[extra]
        operands.push(copied0)
    }
    if let present(reserved) = reservation {
        var activated = List<BorrowValue>()
        { let copied0 = reserved; activated.push(copied0) }
        let _ = state.emit(BorrowOp.Activate, TypeId.unknown(), ValueAccess.Owned, take activated, none, item.span)
    }
    var result = context.signatures[index].result
    // A generic result instantiated to a type holding no view (`to_vec` on `[u8]` gives `List<u8>`)
    // carries nothing borrowed; its uninstantiated `List<T>` would link it to the receiver's storage.
    // The facts type a throwing call by its success value; the call itself still yields the outcome.
    if let present(found) = fact_type(mut types, facts, id), mentions_parameter(types, result, 0u32),
        !found.is_unknown(), types.is_outcome(result) == types.is_outcome(found), !mentions_parameter(types, found, 0u32), !lowered_view(types, found, 0u32),
        !types.contains_views(found, true) {
        result = found
    }
    // A call of an async poll yields the `Poll` the facts type, not the body's own result.
    if context.polls.contains(index), let present(found) = fact_type(mut types, facts, id), !found.is_unknown() { result = found }
    let value = state.emit(BorrowOp.Call, result, ValueAccess.Owned, take operands, none, item.span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].callee = present(index + 0usize)
    }
    value
}

fn merge(mut state: Lowering, ty: TypeId, take values: List<BorrowValue>, take blocks: List<usize>,
    span: Span): BorrowValue {
    let value = state.emit(BorrowOp.Phi, ty, ValueAccess.Owned, take values, none, span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].predecessors = take blocks
    }
    value
}

fn branch(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let count = arity(item)
    if count < 2usize || count > 3usize || !node(source, child(source.syntax, item, 1usize)).kind.is(NodeKind.Block) { throw Unsupported(item.span, 1869u32) }
    let yes = state.block()
    let no = state.block()
    let done = state.block()
    let failed = state.block()
    let _ = state.open_scope()
    let visible = state.names.len()
    try condition_chain(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize), yes, failed)
    state.enter(failed)
    let scope = state.scope()
    state.scope_exit(types, scope, item.span)
    state.jump(no, item.span)
    var values = List<BorrowValue>()
    var blocks = List<usize>()
    var result = TypeId.unknown()
    state.enter(yes)
    let taken = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    let branch_scope = state.scope()
    var branch_exit_span = item.span
    var loc_idx = state.function.locals.len()
    while loc_idx > 0usize {
        loc_idx -= 1usize
        if state.function.locals[loc_idx].scope == branch_scope {
            branch_exit_span = state.function.locals[loc_idx].span
            break
        }
    }
    state.close_scope(types, branch_exit_span)
    while state.names.len() > visible { let _ = state.names.pop() }
    if state.live {
        result = taken.ty
        { let copied0 = taken; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, item.span)
    }
    state.enter(no)
    var fallback = state.unit(types, item.span)
    if count == 3usize {
        fallback = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 2usize))
    }
    if state.live {
        if result.is_unknown() || types.contains_views(fallback.ty, true) || view_like(types, fallback.ty) ||
            (!types.contains_views(result, true) && !view_like(types, result)) {
            result = fallback.ty
        }
        { let copied0 = fallback; values.push(copied0) }
        { let copied0 = state.current; blocks.push(copied0) }
        state.jump(done, item.span)
    }
    state.enter(done)
    if values.is_empty() {
        state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
        return BorrowValue(none, result, ValueAccess.Owned)
    }
    merge(mut state, result, take values, take blocks, item.span)
}

fn braces(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let _ = state.open_scope()
    let visible = state.names.len()
    var result = state.unit(types, item.span)
    for index in 0usize..arity(item) {
        if !state.live { break }
        let statement = child(source.syntax, item, index)
        let value = try expression(mut state, source, facts, context, mut types, statement)
        if index + 1usize == arity(item) && !node(source, statement).semicolon { result = value }
    }
    var ending = item.span
    if ending.end > ending.begin { ending.begin = ending.end - 1u32 }
    state.close_scope(types, ending)
    while state.names.len() > visible { let _ = state.names.pop() }
    result
}

fn bind(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    let count = arity(item)
    if count < 2usize || count > 4usize { throw Unsupported(item.span, 1936u32) }
    let pattern = child(source.syntax, item, 0usize)
    let name = text(source, node(source, pattern).span)
    var last = child(source.syntax, item, count - 1usize)
    if node(source, last).kind.is(NodeKind.LetElse) || !is_identifier(name) {
        var otherwise: NodeId? = none
        if node(source, last).kind.is(NodeKind.LetElse) {
            otherwise = present(last)
            last = child(source.syntax, item, count - 2usize)
        }
        let value = try expression(mut state, source, facts, context, mut types, last)
        let held = state.declare(b"<matched>".to_vec(), value.ty, true, item.span)
        state.store(Place.of_local(held), value, item.span)
        let matched = Place.of_local(held)
        if let present(clause) = otherwise {
            let yes = state.block()
            let no = state.block()
            try pattern_test(mut state, source, mut types, pattern, matched, yes, no)
            state.enter(no)
            let refused = node(source, clause)
            let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, refused, 0usize))
            state.terminate(BorrowExit.Unreachable, none, 0usize, 0usize, item.span)
            state.enter(yes)
        }
        try pattern_bind(mut state, source, mut types, pattern, matched, ParameterMode.Take)
        return state.unit(types, item.span)
    }
    let spelled = text(source, item.span)
    let mutable_binding = spelled.len() > 3usize && spelled[0usize] == b'v' && spelled[1usize] == b'a' && spelled[2usize] == b'r'
    let kind = node(source, last).kind
    let uninitialized = count == 2usize && (kind.is(NodeKind.TypeName) || kind.is(NodeKind.TypeApply) ||
        kind.is(NodeKind.TypeTuple) || kind.is(NodeKind.TypeOptional) || kind.is(NodeKind.TypePointer) ||
        kind.is(NodeKind.TypeArray) || kind.is(NodeKind.TypeSlice) || kind.is(NodeKind.TypeBorrow) ||
        kind.is(NodeKind.TypeOutcome) || kind.is(NodeKind.TypeSources) || kind.is(NodeKind.TypeErased) ||
        kind.is(NodeKind.TypeOpaque) || kind.is(NodeKind.TypeCallable) || kind.is(NodeKind.TypeOwner) ||
        kind.is(NodeKind.TypePinned) || kind.is(NodeKind.TypeGroup) || kind.is(NodeKind.TypeProjection) ||
        kind.is(NodeKind.TypeEffect))
    if uninitialized {
        let present(raw_ty) = fact_type(mut types, facts, pattern) else { throw Unsupported(item.span, 1974u32) }
        let ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
        let _ = state.declare(take name, ty, mutable_binding, item.span)
        return state.unit(types, item.span)
    }
    let value = try expression(mut state, source, facts, context, mut types, last)
    let fallback = value.ty
    let raw_ty = fact_type(mut types, facts, pattern).or(fallback)
    var ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
    if count == 2usize && types.is_view(ty) && types.is_view(value.ty) &&
        (if let ParameterMode.Mut = types.view(ty).mode { false } else { true }) &&
        (if let ParameterMode.Mut = types.view(value.ty).mode { true } else { false }) &&
        types.view(ty).payload.index == types.view(value.ty).payload.index {
        ty = types.view_type(types.view(ty).payload, ParameterMode.Mut, types.view(ty).lifetime)
    }
    let local_id = state.declare(take name, ty, mutable_binding, item.span)
    state.store(Place.of_local(local_id), value, item.span)
    state.unit(types, item.span)
}

fn assign(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 1989u32) }
    let target = child(source.syntax, item, 0usize)
    // `a op= b` on a product calls its compound-assignment overload: `b` first, then `mut a`.
    if let present(Binding.EnumComparison(op_target)) = binding_of(facts, id), op_target.module_index < context.offsets.len() {
        let fn_idx = context.offsets[op_target.module_index] + op_target.index
        if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 2usize {
            let present(out) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 1990u32) }
            let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
            let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
            let p1_ty = context.signatures[fn_idx].parameters[1usize].ty
            let p1_mode = context.signatures[fn_idx].parameters[1usize].mode
            let v1 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize), p1_ty, p1_mode, false)
            let v0 = try argument(mut state, source, facts, context, mut types, target, p0_ty, p0_mode, false)
            var operands = List<BorrowValue>()
            { let copied0 = v0; operands.push(copied0) }
            { let copied0 = v1; operands.push(copied0) }
            let call_val = state.emit(BorrowOp.Call, out, ValueAccess.Owned, take operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
            }
            return call_val
        }
    }
    var value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    state.exclusive = true
    let place = if let present(Binding.StaticScalar(sid) | Binding.StaticAtomic(sid)) = binding_of(facts, target),
        fact_type(mut types, facts, target).is_none() {
        Place.of_local(state.static_local(sid, value.ty, true, node(source, target).span))
    } else {
        try lower_place(mut state, source, facts, context, mut types, target)
    }
    state.exclusive = false
    if operator_text(source, item).as_slice() != b"=" {
        // A compound assignment reads and writes one scalar type; a static's place may not carry it.
        let value_type = value.ty
        let ty = state.place_type(types, place).or(value_type)
        let held = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), item.span)
        var operands = List<BorrowValue>()
        { let copied0 = held; operands.push(copied0) }
        { let copied0 = value; operands.push(copied0) }
        value = state.emit(BorrowOp.Binary, ty, ValueAccess.Owned, take operands, none, item.span)
    }
    state.store(take place, value, item.span)
    state.unit(types, item.span)
}

// Reads a place, moving out of it where the checker recorded a take.
fn load(mut state: Lowering, read facts: BodyFacts, mut types: nylon_types.TypeStore, take place: Place, id: NodeId,
    moving: bool, span: Span): BorrowValue throws Unsupported {
    let present(ty) = state.place_type(types, place) else { throw Unsupported(span, 2010u32) }
    var takes = moving
    if let present(binding) = binding_of(facts, id) {
        match binding {
            Binding.TakeLocal(_) | Binding.TakeOwned(_, _) => { takes = true },
            _ => {}
        }
    }
    state.emit(if takes { BorrowOp.Move } else { BorrowOp.Load }, ty, ValueAccess.Owned, List<BorrowValue>(),
        present(take place), span)
}

fn literal(mut state: Lowering, read facts: BodyFacts, mut types: nylon_types.TypeStore, id: NodeId,
    span: Span): BorrowValue throws Unsupported {
    let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(span, 2024u32) }
    let value = state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, span)
    if state.live, let present(fact) = facts.expression(id), let present(bits) = fact.integer, bits == 0u128 {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].zero_constant = true
    }
    value
}

fn unary(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 1usize { throw Unsupported(item.span, 2036u32) }
    let operand = child(source.syntax, item, 0usize)
    let spelled = operator_text(source, item)
    if spelled.as_slice() == b"take" {
        let place = try lower_place(mut state, source, facts, context, mut types, operand)
        return try load(mut state, facts, mut types, take place, id, true, node(source, operand).span)
    }
    if spelled.as_slice() == b"*" {
        let place = try lower_place(mut state, source, facts, context, mut types, id)
        return try load(mut state, facts, mut types, take place, id, false, item.span)
    }
    if spelled.as_slice() == b"read" || spelled.as_slice() == b"mut" {
        let is_mut = spelled.as_slice() == b"mut"
        state.exclusive = is_mut
        var place = try lower_place(mut state, source, facts, context, mut types, operand)
        state.exclusive = false
        // `read state` on a local that already holds a view reborrows through it (a `present(state)`
        // binding of an optional cell), not the local's own storage.
        if let present(held) = state.place_type(types, place), types.is_view(held),
            !is_mut || (if let ParameterMode.Mut = types.view(held).mode { true } else { false }),
            place.fields.is_empty() || !place.fields[place.fields.len() - 1usize].is_dereference() {
            place.project(Projection.dereference())
            let op = if is_mut { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
            return state.emit(op, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        }
        // `read x` on a local holding a lowered read view (`<text>`, `<read_bytes>`, `ptr<read [u8]>`,
        // or an erased trait view) carries its existing loans directly rather than borrowing the local slot.
        if !is_mut, let present(held) = state.place_type(types, place),
            fat_pair(types, held) || types.byte_slice_pointer_of(DataType.Store(held)).is_present() ||
            types.is_erased(held) || types.erased_of(DataType.Store(held)).is_present(),
            !(place.fields.is_empty() && (place.root as usize) < state.function.parameters &&
                reference(state.function.locals[place.root as usize].mode)) {
            return state.emit(BorrowOp.Load, held, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
        }
        // An argument such as `mut state` may carry no fact of its own: use the place's type.
        var raw_ty = if let present(found) = fact_type(mut types, facts, id) { found }
            else if let present(found) = state.place_type(types, place) { found }
            else { throw Unsupported(item.span, 2048u32) }
        // A generic body's facts may type `read *p` as Unit; the place knows its real type.
        let unit_index = type_id(DataType.from_scalar(nylon_types.Scalar.Unit)).index
        let spelled_payload = if types.is_view(raw_ty) { types.view(raw_ty).payload } else { raw_ty }
        if spelled_payload.index == unit_index, let present(found) = state.place_type(types, place),
            !found.is_unknown(), found.index != unit_index { raw_ty = found }
        let ty = if types.is_view(raw_ty) {
            if is_mut && (if let ParameterMode.Mut = types.view(raw_ty).mode { false } else { true }) {
                types.view_type(types.view(raw_ty).payload, ParameterMode.Mut, types.view(raw_ty).lifetime)
            } else { raw_ty }
        } else { types.view_type(raw_ty, if is_mut { ParameterMode.Mut } else { ParameterMode.Read }) }
        let op = if is_mut { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
        return state.emit(op, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
    }
    if let present(fact) = facts.expression(id), fact.integer.is_present() {
        return try literal(mut state, facts, mut types, id, item.span)
    }
    // `-x` or `!x` on a product calls its Neg or Not overload.
    if let present(Binding.EnumComparison(target)) = binding_of(facts, id), target.module_index < context.offsets.len() {
        let fn_idx = context.offsets[target.module_index] + target.index
        if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 1usize {
            let present(out) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2072u32) }
            let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
            let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
            let v0 = try argument(mut state, source, facts, context, mut types, operand, p0_ty, p0_mode, false)
            var call_operands = List<BorrowValue>()
            { let copied0 = v0; call_operands.push(copied0) }
            let call_val = state.emit(BorrowOp.Call, out, ValueAccess.Owned, take call_operands, none, item.span)
            if state.live {
                let at = state.last()
                state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
            }
            return call_val
        }
    }
    let value = try expression(mut state, source, facts, context, mut types, operand)
    let copied0 = value
    let out_ty = fact_type(mut types, facts, id).or(value.ty)
    var operands = List<BorrowValue>()
    operands.push(copied0)
    state.emit(BorrowOp.Unary, out_ty, ValueAccess.Owned, take operands, none, item.span)
}

fn binary(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    if arity(item) != 2usize { throw Unsupported(item.span, 2071u32) }
    let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2072u32) }
    let spelled = operator_text(source, item)
    if let present(binding) = binding_of(facts, id) {
        let op_target: frontend.FunctionId? = match binding {
            Binding.Function(found) | Binding.ValueReceiverCall(found) | Binding.EnumComparison(found) => present(found),
            _ => none
        }
        if let present(target) = op_target, target.module_index < context.offsets.len() {
            let fn_idx = context.offsets[target.module_index] + target.index
            if fn_idx < context.signatures.len() && context.signatures[fn_idx].parameters.len() == 2usize {
                let p0_ty = context.signatures[fn_idx].parameters[0usize].ty
                let p0_mode = context.signatures[fn_idx].parameters[0usize].mode
                let p1_ty = context.signatures[fn_idx].parameters[1usize].ty
                let p1_mode = context.signatures[fn_idx].parameters[1usize].mode
                let v0 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize), p0_ty, p0_mode, false)
                let v1 = try argument(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize), p1_ty, p1_mode, false)
                var operands = List<BorrowValue>()
                { let copied0 = v0; operands.push(copied0) }
                { let copied0 = v1; operands.push(copied0) }
                let call_val = state.emit(BorrowOp.Call, ty, ValueAccess.Owned, take operands, none, item.span)
                if state.live {
                    let at = state.last()
                    state.function.blocks[state.current].instructions[at].callee = present(fn_idx + 0usize)
                }
                return call_val
            }
        }
    }
    let left = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    if spelled.as_slice() == b"&&" || spelled.as_slice() == b"||" {
        let more = state.block()
        let done = state.block()
        let first = state.current + 0usize
        let both = spelled.as_slice() == b"&&"
        state.terminate(BorrowExit.Branch, present(left), if both { more } else { done }, if both { done } else { more },
            item.span)
        state.enter(more)
        let right = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        var values = List<BorrowValue>()
        var blocks = List<usize>()
        { let copied0 = left; values.push(copied0) }
        { let copied0 = first; blocks.push(copied0) }
        { let copied0 = right; values.push(copied0) }
        blocks.push(state.current + 0usize)
        state.jump(done, item.span)
        state.enter(done)
        return merge(mut state, ty, take values, take blocks, item.span)
    }
    let right = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
    var operands = List<BorrowValue>()
    { let copied0 = left; operands.push(copied0) }
    { let copied0 = right; operands.push(copied0) }
    state.emit(BorrowOp.Binary, ty, ValueAccess.Owned, take operands, none, item.span)
}

fn dispatch(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    let item = node(source, id)
    match item.kind {
        NodeKind.Match => { return try matching(mut state, source, facts, context, mut types, id) },
        NodeKind.For => { return try iterate(mut state, source, facts, context, mut types, id) },
        NodeKind.Try => { return try attempt(mut state, source, facts, context, mut types, id) },
        NodeKind.Array | NodeKind.Tuple | NodeKind.Repeat => { return try aggregate(mut state, source, facts, context, mut types, id) },
        NodeKind.Unsafe => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2136u32) }
            return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        },
        NodeKind.Text => { return try literal(mut state, facts, mut types, id, item.span) },
        NodeKind.Cast => {
            if arity(item) == 0usize { throw Unsupported(item.span, 2141u32) }
            let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2142u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        NodeKind.Index => {
            let place = try index_place(mut state, source, facts, context, mut types, id)
            return try load(mut state, facts, mut types, take place, id, false, item.span)
        },
        NodeKind.None | NodeKind.Present | NodeKind.Success | NodeKind.Failure => {
            let present(found_ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2153u32) }
            var ty = remap_cell_type(context.cell_remap, mut types, found_ty)
            var operands = List<BorrowValue>()
            if arity(item) == 1usize {
                let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
                let vty = value.ty
                if item.kind.is(NodeKind.Present) && types.is_optional(ty) && types.is_product(ty) &&
                    types.product(ty).components.len() == 1usize && types.is_view(vty) &&
                    !types.is_view(types.product(ty).components[0usize]) {
                    var comps = List<TypeId>()
                    comps.push(vty)
                    ty = types.structural(AggregateKind.Optional, take comps)
                }
                operands.push(value)
            }
            let second = item.kind.is(NodeKind.Present) || item.kind.is(NodeKind.Failure)
            return construct_variant(mut state, ty, if second { 1usize } else { 0usize }, take operands, item.span)
        },
        NodeKind.Throw => {
            if arity(item) != 1usize || state.error.is_unknown() { throw Unsupported(item.span, 2163u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            leave(mut state, types, value, true, item.span)
            return BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
        },
        NodeKind.Closure => {
            if let present(fact) = facts.expression(id), let present(Binding.ClosureConstruct(_)) = fact.binding {
                let ty = fact_type(mut types, facts, id).or(TypeId.unknown())
                var operands = List<BorrowValue>()
                if !ty.is_unknown() && types.is_product(ty) {
                    let taking = declared_with(source, item, b"take")
                    let fcount = types.product(ty).fields.len()
                    for fi in 0usize..fcount {
                        let fname = types.product(ty).fields[fi].name.as_slice().to_vec()
                        let fty = types.product(ty).fields[fi].ty
                        if let present(found_place) = state.lookup(fname) {
                            var captured = found_place.duplicate()
                            let cap_ty = state.place_type(types, captured).or(TypeId.unknown())
                            let op = if types.is_view(fty) {
                                if !cap_ty.is_unknown() && types.is_view(cap_ty) &&
                                    types.view(cap_ty).payload.index == types.view(fty).payload.index {
                                    if taking { BorrowOp.Move } else {
                                        captured.project(Projection.dereference())
                                        if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
                                    }
                                } else if let ParameterMode.Mut = types.view(fty).mode { BorrowOp.ViewMut } else { BorrowOp.ViewRead }
                            } else if taking || !types.is_copy(fty) { BorrowOp.Move } else { BorrowOp.Load }
                            let val = state.emit(op, fty, ValueAccess.Owned, List<BorrowValue>(), present(take captured), item.span)
                            operands.push(val)
                        } else {
                            let val = state.emit(BorrowOp.Constant, fty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                            operands.push(val)
                        }
                    }
                }
                return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
            }
            return try closure(mut state, source, facts, context, mut types, id)
        },
        NodeKind.Coalesce => {
            if arity(item) != 2usize { throw Unsupported(item.span, 2170u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            return try unwrap_or(mut state, source, facts, context, mut types, value, child(source.syntax, item, 1usize), item.span)
        },
        NodeKind.OptionalField => {
            if arity(item) != 2usize { throw Unsupported(item.span, 2171u32) }
            let present(Binding.OptionalMember(operand, owner, member)) = binding_of(facts, id) else { throw Unsupported(item.span, 2172u32) }
            return try optional_member(mut state, source, facts, context, mut types, id, operand, owner, member)
        },
        NodeKind.Capture => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2175u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            let present(ty) = fact_type(mut types, facts, id) else { return value }
            if ty.index == value.ty.index || !types.is_product(ty) || types.product(ty).variants.len() != 2usize { return value }
            if types.is_product(value.ty) && types.product(value.ty).variants.len() == 2usize { return value }
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return construct_variant(mut state, ty, 0usize, take operands, item.span)
        },
        // Awaiting suspends across the future poll and resumes in a successor block.
        NodeKind.Await => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2186u32) }
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
            let resumed = state.block()
            state.terminate(BorrowExit.Suspend, present(value), resumed, 0usize, item.span)
            state.enter(resumed)
            let present(ty) = fact_type(mut types, facts, id) else { return value }
            var operands = List<BorrowValue>()
            { let copied0 = value; operands.push(copied0) }
            return state.emit(BorrowOp.Cast, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        // Formatting reads its holes and produces owned text.
        NodeKind.Interpolation => {
            for index in 0usize..arity(item) {
                let piece_id = child(source.syntax, item, index)
                let piece = node(source, piece_id)
                if !piece.kind.is(NodeKind.FormatHole) || arity(piece) == 0usize { continue }
                let hole_expr = child(source.syntax, piece, 0usize)
                let place = try lower_place(mut state, source, facts, context, mut types, hole_expr)
                if let present(pty) = state.place_type(types, place) {
                    let _ = state.emit(BorrowOp.Load, pty, ValueAccess.Owned, List<BorrowValue>(), present(take place), piece.span)
                }
            }
            return try literal(mut state, facts, mut types, id, item.span)
        },
        NodeKind.Block => { return try braces(mut state, source, facts, context, mut types, id) },
        NodeKind.Binding => { return try bind(mut state, source, facts, context, mut types, id) },
        NodeKind.Assign => { return try assign(mut state, source, facts, context, mut types, id) },
        NodeKind.If => { return try branch(mut state, source, facts, context, mut types, id) },
        NodeKind.While | NodeKind.Loop => { return try repeat(mut state, source, facts, context, mut types, id) },
        NodeKind.Call => { return try call(mut state, source, facts, context, mut types, id) },
        NodeKind.Unary => { return try unary(mut state, source, facts, context, mut types, id) },
        NodeKind.Binary => { return try binary(mut state, source, facts, context, mut types, id) },
        NodeKind.Group | NodeKind.DefaultValue => {
            if arity(item) != 1usize { throw Unsupported(item.span, 2219u32) }
            return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        },
        NodeKind.Unit => { return state.unit(types, item.span) },
        NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Byte => {
            return try literal(mut state, facts, mut types, id, item.span)
        },
        NodeKind.NamedArgument => {
            if arity(item) == 2usize {
                return try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
            }
            throw Unsupported(item.span, 2230u32)
        },
        NodeKind.Range => {
            for bound in 0usize..arity(item) {
                let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, bound))
            }
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            return state.unit(types, item.span)
        },
        NodeKind.Owner => {
            if arity(item) >= 1usize {
                var target = child(source.syntax, item, arity(item) - 1usize)
                let target_node = node(source, target)
                if target_node.kind.is(NodeKind.Arguments) && arity(target_node) >= 1usize {
                    target = child(source.syntax, target_node, 0usize)
                }
                let inner = try expression(mut state, source, facts, context, mut types, target)
                if let present(raw_ty) = fact_type(mut types, facts, id) {
                    let ty = remap_cell_type(context.cell_remap, mut types, raw_ty)
                    if ty.index != inner.ty.index {
                        var operands = List<BorrowValue>()
                        { let copied0 = inner; operands.push(copied0) }
                        return state.emit(BorrowOp.Construct, ty, ValueAccess.Owned, take operands, none, item.span)
                    }
                }
                return inner
            }
            return state.unit(types, item.span)
        },
        NodeKind.Assembly => {
            var operands = List<BorrowValue>()
            let ty = fact_type(mut types, facts, id).or(type_id(DataType.from_scalar(nylon_types.Scalar.Unit)))
            if let success(spec) = take capture frontend.assembly.describe(source, item) {
                for inp in 0usize..spec.inputs.len() {
                    let value = try expression(mut state, source, facts, context, mut types, spec.inputs[inp].0)
                    { let copied0 = value; operands.push(copied0) }
                }
                let asm_ty = ty
                let emitted = state.emit(BorrowOp.Assembly, asm_ty, ValueAccess.Owned, take operands, none, item.span)
                for out_idx in 0usize..spec.outputs.len() {
                    let out_id = spec.outputs[out_idx].0
                    state.exclusive = true
                    let out_place = try lower_place(mut state, source, facts, context, mut types, out_id)
                    state.exclusive = false
                    let fallback_ty = ty
                    let out_ty = state.place_type(types, out_place).or(fallback_ty)
                    let out_val = state.emit(BorrowOp.Constant, out_ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                    state.store(take out_place, out_val, item.span)
                }
                return emitted
            }
            return state.emit(BorrowOp.Assembly, ty, ValueAccess.Owned, take operands, none, item.span)
        },
        NodeKind.GenericApply => {
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2278u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.FunctionAddress(_) | Binding.Function(_) | Binding.Constant(_) | Binding.StaticScalar(_) | Binding.StaticAtomic(_) | Binding.EnumVariant(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // A generic function named with explicit arguments (`render<region r>`) is a constant too.
            if arity(item) > 0usize {
                let base_kind = node(source, child(source.syntax, item, 0usize)).kind
                if base_kind.is(NodeKind.Name) || base_kind.is(NodeKind.Field) {
                    return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
                }
            }
            throw Unsupported(item.span, 2290u32)
        },
        NodeKind.Name => {
            let name = text(source, item.span)
            if let present(found) = state.lookup(name) {
                return try load(mut state, facts, mut types, found.duplicate(), id, false, item.span)
            }
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2303u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) => {
                        if let present(ty) = fact_type(mut types, facts, id) {
                            let loc = state.static_local(sid, ty, false, item.span)
                            return state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(loc)), item.span)
                        }
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.Constant(_) | Binding.ConstantText(_, _) | Binding.StaticArrayView(_) | Binding.ReadOptionalCell(_, _) | Binding.EnumVariant(_) | Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.CallerLocation(_) | Binding.NullPointer | Binding.DirectCallbackArgument | Binding.DiscardPlace => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.FunctionAddress(_) | Binding.Function(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            // A name the body does not declare (a capture or a constant the facts only type)
            // holds no loan of this body.
            if let present(ty) = fact_type(mut types, facts, id) {
                return state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // An untyped static item holds no loan of this body.
            if static_binding(facts, id) && static_item_name(name.as_slice()) {
                return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            // A type name used as the base of a variant or associated item holds no loan either.
            if !name.is_empty() && name[0usize] >= b'A' && name[0usize] <= b'Z' {
                return state.emit(BorrowOp.Constant, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, item.span)
            }
            throw Unsupported(item.span, 2322u32)
        },
        NodeKind.Field => {
            if let present(Binding.SliceLength(_)) = binding_of(facts, id), arity(item) == 2usize {
                let place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
                let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2327u32) }
                return state.emit(BorrowOp.SliceLength, ty, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
            }
            if let present(fact) = facts.expression(id), fact.integer.is_present() {
                return try literal(mut state, facts, mut types, id, item.span)
            }
            if let present(binding) = binding_of(facts, id) {
                match binding {
                    Binding.ConstructVariant(ordinal) => {
                        let present(ty) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 2336u32) }
                        return construct_variant(mut state, ty, ordinal, List<BorrowValue>(), item.span)
                    },
                    Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) => {
                        if let present(ty) = fact_type(mut types, facts, id) {
                            let loc = state.static_local(sid, ty, false, item.span)
                            return state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(Place.of_local(loc)), item.span)
                        }
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    Binding.Constant(_) | Binding.ConstantText(_, _) | Binding.StaticArrayView(_) | Binding.ReadOptionalCell(_, _) | Binding.EnumVariant(_) | Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.CallerLocation(_) | Binding.NullPointer | Binding.DirectCallbackArgument | Binding.FunctionAddress(_) | Binding.Function(_) => {
                        return try literal(mut state, facts, mut types, id, item.span)
                    },
                    _ => {}
                }
            }
            let place = try lower_place(mut state, source, facts, context, mut types, id)
            return try load(mut state, facts, mut types, take place, id, false, item.span)
        },
        NodeKind.Return => {
            var value = BorrowValue(none, TypeId.unknown(), ValueAccess.Owned)
            if arity(item) == 0usize { value = state.unit(types, item.span) }
            else { value = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize)) }
            leave(mut state, types, value, false, item.span)
            return value
        },
        NodeKind.Break | NodeKind.Continue => { return try transfer(mut state, source, facts, context, mut types, id) },
        _ => { throw Unsupported(item.span, 2363u32) }
    }
}

fn expression(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): BorrowValue throws Unsupported {
    if state.depth >= DEPTH_LIMIT { throw Unsupported(node(source, id).span, 2369u32) }
    state.depth += 1usize
    let value = try dispatch(mut state, source, facts, context, mut types, id)
    state.depth -= 1usize
    value
}

fn lower_body(read source: SourceFile, read facts: BodyFacts, read context: Context, read signature: frontend.Function,
    index: usize, mut types: nylon_types.TypeStore, mut extra: List<BorrowFunction>): BorrowFunction throws Unsupported {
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
    mut types: nylon_types.TypeStore, mut gaps: List<Span>): BorrowProgram {
    let no_reused = Set<(usize, usize)>()
    var unused_offsets = List<usize>()
    lower_borrow_program_with_reused(sources, checked, mut types, mut gaps, no_reused, mut unused_offsets)
}

pub fn lower_borrow_program_with_reused(read sources: List<SourceModule>, read checked: List<CheckedModule>,
    mut types: nylon_types.TypeStore, mut gaps: List<Span>, read reused_functions: Set<(usize, usize)>,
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
                        match take capture lower_body(source, facts.bodies[function], context, signature, index, mut types, mut closures) {
                            success(body) => { lowered = present(take body) },
                            failure(gap) => { let at = gap.span; gaps.push(at); note_gap(gap, source) }
                        }
                    } else if has_source_body && !is_async_ctor {
                        let gap_span = span
                        gaps.push(gap_span)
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
                nylon_types.StaticInitializer.AtomicNull(sc) => (type_id(DataType.from_scalar(sc)), false),
                nylon_types.StaticInitializer.EmptyOptionalCell(pid) => (type_id(types.product_data(pid)), false)
            }
            borrow_statics.push(BorrowStatic(List<u8>(), sty, smut, static_span, none))
        }
    }
    // Byte text literals: immutable static storage with no views of its own.
    borrow_statics.push(BorrowStatic(b"<literal>".to_vec(), type_id(DataType.from_scalar(nylon_types.Scalar.U8)), false,
        Span(0u32, 0u32, 0u32), none))
    // Memory behind raw pointers: a static root of its own, so a callee's loan of pointee memory
    // is never taken for a loan of a byte literal the caller spells.
    borrow_statics.push(BorrowStatic(b"<pointee>".to_vec(), type_id(DataType.from_scalar(nylon_types.Scalar.U8)), true,
        Span(0u32, 0u32, 0u32), none))
    out_offsets = take context.offsets
    BorrowProgram(take functions, take borrow_statics, take destructors, none)
}

// With NYLON_LOWERING_NOTES set, names the type a lowering step could not handle.
fn note_type(read what: [u8], read types: nylon_types.TypeStore, ty: TypeId): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    let heading = String.from_utf8_lossy(what)
    let spelled = if types.contains(ty) { String.from_utf8_lossy(types.name(ty).as_slice()) } else { String.from_utf8_lossy(b"<unknown>".as_slice()) }
    let a = heading.as_text()
    let b = spelled.as_text()
    std.io.eprint(f"nylon: note: {a} type {b}\n")
}

// With NYLON_LOWERING_NOTES set, names the lowering step that could not translate a body
// (code is its line in borrow_lowering.ny when the codes were assigned).
fn note_gap(gap: Unsupported, read source: SourceFile): Unit {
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
    std.io.eprint(f"nylon: note: borrow gap code {gap.code} at source {gap.span.source}:{gap.span.begin} line {line}: {text}\n")
}
