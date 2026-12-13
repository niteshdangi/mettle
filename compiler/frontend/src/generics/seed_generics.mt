// Port of bootstrap/semantics/generics.cpp onto TypeStore TypeIds:
// generic parameter environments, structural type inference and unification,
// constraint/equality propagation, constant-generic expression evaluation,
// and concrete obligation verification.
import alloc.vec.List;
import mettle_foundation.{ Diagnostics, Span };
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, character_value };
import mettle_types.store.records.{ AggregateKind, NumericLiteral, ParameterMode, TypeBinding, TypeId, TypeParameterKind };
import mettle_types.store.store.TypeStore;
import mettle_types.store.numeric.{ builtin_type, is_integer, is_signed_integer };
import mettle_types.store.integer.{ integer_literal, integer_literal_fits_on, integer_maximum_on };
import super.super.{ CheckError, CheckPhase, SourceFile, child, node };

pub const MAX_GENERIC_DEPTH: usize = 64usize

pub type GenericEnvironment {
    pub parameters: List<TypeId>
    pub names: List<(List<u8>, TypeId)>
    pub defaults: List<(TypeId, TypeId)>
    pub equalities: List<TypeBinding>
    pub declaration_span: Span
}

fn copy_type_ids(read values: [TypeId]): List<TypeId> {
    var out = List<TypeId>()
    for value in values {
        let copied = value
        out.push(copied)
    }
    out
}

fn copy_bindings(read values: [TypeBinding]): List<TypeBinding> {
    var out = List<TypeBinding>()
    for value in values {
        let copied = value
        out.push(copied)
    }
    out
}

fn contains_type_id(read values: [TypeId], target: TypeId): bool {
    for value in values {
        if value.same(target) { return true }
    }
    false
}

extend GenericEnvironment {
    pub static fn empty(declaration_span: Span = Span(0, 0, 0)): GenericEnvironment {
        GenericEnvironment(List<TypeId>(), List<(List<u8>, TypeId)>(), List<(TypeId, TypeId)>(), List<TypeBinding>(), declaration_span)
    }

    pub static fn with_parent(read parent: GenericEnvironment, declaration_span: Span): GenericEnvironment {
        var names = List<(List<u8>, TypeId)>()
        for index in 0usize..parent.names.len() {
            let ty = parent.names[index].1
            names.push((parent.names[index].0.as_slice().to_vec(), ty))
        }
        var defaults = List<(TypeId, TypeId)>()
        for index in 0usize..parent.defaults.len() {
            let pair = parent.defaults[index]
            defaults.push((pair.0, pair.1))
        }
        GenericEnvironment(copy_type_ids(parent.parameters.as_slice()), take names, take defaults,
            copy_bindings(parent.equalities.as_slice()), declaration_span)
    }

    pub fn find(read spelling: [u8]): TypeId? {
        var position = self.names.len()
        while position > 0usize {
            position -= 1usize
            if self.names[position].0.as_slice() == spelling { return present(self.names[position].1) }
        }
        none
    }

    pub fn find_default(parameter: TypeId): TypeId? {
        for index in 0usize..self.defaults.len() {
            if self.defaults[index].0.same(parameter) { return present(self.defaults[index].1) }
        }
        none
    }

    pub fn has_parameter(parameter: TypeId): bool { contains_type_id(self.parameters.as_slice(), parameter) }

    pub mut fn bind_name(read spelling: [u8], ty: TypeId): Unit {
        self.names.push((spelling.to_vec(), ty))
    }

    // Declares a type parameter in `store` with Copy/Sized/Unpin/Thin bounds, mirroring
    // Checker::makeGenericEnvironment.
    pub mut fn declare_type_parameter(mut store: TypeStore, read spelling: [u8], copy_bound: bool,
        sized: bool, unpin: bool, thin: bool, span: Span): TypeId throws CheckError {
        if self.find(spelling).is_present() {
            throw CheckError(CheckPhase.Name, span, "duplicate generic parameter")
        }
        let ty = store.declare_parameter(spelling.to_vec(), copy_bound, sized)
        if unpin { store.constrain_unpin(ty) }
        if thin { store.constrain_thin(ty) }
        self.names.push((spelling.to_vec(), ty))
        let copied = ty
        self.parameters.push(copied)
        ty
    }

    // Declares a const parameter in `store`, enforcing supported scalar types (integer, bool, char).
    pub mut fn declare_const_parameter(mut store: TypeStore, read spelling: [u8], value_type: TypeId,
        span: Span): TypeId throws CheckError {
        if self.find(spelling).is_present() {
            throw CheckError(CheckPhase.Name, span, "duplicate generic parameter")
        }
        if !value_type.is_unknown() && !is_integer(value_type) &&
            !value_type.same(TypeId.bool()) && !value_type.same(TypeId.char()) {
            throw CheckError(CheckPhase.Type, span, "const parameter requires a supported scalar type")
        }
        let ty = store.declare_const_parameter(spelling.to_vec(), value_type)
        self.names.push((spelling.to_vec(), ty))
        let copied = ty
        self.parameters.push(copied)
        ty
    }

    pub mut fn constrain_callable(mut store: TypeStore, subject: TypeId, contract: TypeId,
        take local_parameters: List<usize>, span: Span): Unit throws CheckError {
        if !store.constrain_callable_parameter(subject, contract, take local_parameters) {
            throw CheckError(CheckPhase.Type, span, "incompatible declared callable bounds")
        }
    }

    pub mut fn set_default(parameter: TypeId, default_ty: TypeId): Unit {
        for index in 0usize..self.defaults.len() {
            if self.defaults[index].0.same(parameter) {
                self.defaults[index] = (parameter, default_ty)
                return
            }
        }
        self.defaults.push((parameter, default_ty))
    }

    pub mut fn add_equality(left: TypeId, right: TypeId): Unit {
        self.equalities.push(TypeBinding(left, right))
    }
}

// Port of Checker::agreesWherePartial: an argument whose type is still being inferred
// (represented by TypeId.unknown()) agrees with a bound type wherever it is determined.
pub fn agrees_where_partial(read store: TypeStore, bound: TypeId, partial: TypeId): bool {
    if partial.is_unknown() || bound.same(partial) { return true }
    if (store.is_view(bound) && store.is_view(partial)) || (store.is_pointer(bound) && store.is_pointer(partial)) {
        return agrees_where_partial(store, store.view(bound).payload, store.view(partial).payload)
    }
    if !store.is_product(bound) || !store.is_product(partial) { return false }
    let left = read store.product(bound)
    let right = read store.product(partial)
    if (left.kind as u32) != (right.kind as u32) || !left.generic_origin.same(right.generic_origin) { return false }
    let a = if !left.generic_origin.is_unknown() { left.generic_arguments.as_slice() } else { left.components.as_slice() }
    let b = if !right.generic_origin.is_unknown() { right.generic_arguments.as_slice() } else { right.components.as_slice() }
    if a.len() != b.len() { return false }
    for index in 0usize..a.len() {
        if !agrees_where_partial(store, a[index], b[index]) { return false }
    }
    true
}

// Port of Checker::inferGeneric: unifies `pattern` against `actual` into `bindings`.
pub fn infer_generic(mut store: TypeStore, pattern: TypeId, actual: TypeId,
    mut bindings: List<TypeBinding>, span: Span): bool throws CheckError {
    for index in 0usize..bindings.len() {
        if bindings[index].parameter.same(pattern) {
            let existing = bindings[index].argument
            if existing.is_unknown() {
                bindings[index] = TypeBinding(pattern, actual)
                return true
            }
            if existing.same(actual) || agrees_where_partial(store, existing, actual) { return true }
            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
        }
    }
    if pattern.same(actual) {
        // A generic body calling its own generic items binds each parameter to itself.
        let params = store.type_parameters(pattern)
        for p_index in 0usize..params.len() {
            let parameter = params[p_index]
            for b_index in 0usize..bindings.len() {
                if bindings[b_index].parameter.same(parameter) && bindings[b_index].argument.is_unknown() {
                    bindings[b_index] = TypeBinding(parameter, parameter)
                }
            }
        }
        return true
    }
    if actual.same(TypeId.never()) { return true }
    if (store.is_view(pattern) && store.is_view(actual)) || (store.is_pointer(pattern) && store.is_pointer(actual)) {
        let p_payload = store.view(pattern).payload
        let a_payload = store.view(actual).payload
        return try infer_generic(mut store, p_payload, a_payload, mut bindings, span)
    }
    if store.is_slice(pattern) {
        let element = store.slice(pattern).element
        if store.is_slice(actual) {
            let actual_element = store.slice(actual).element
            return try infer_generic(mut store, element, actual_element, mut bindings, span)
        }
        if store.is_product(actual) {
            let is_arr = if let AggregateKind.Array = store.product(actual).kind { true } else { false }
            if is_arr && store.product(actual).components.len() == 1usize {
                let actual_element = store.product(actual).components[0usize]
                return try infer_generic(mut store, element, actual_element, mut bindings, span)
            }
        }
        return false
    }
    if store.is_function_pointer(pattern) && store.is_callable(actual) {
        let expected_len = store.callable(pattern).parameters.len()
        let found_len = store.callable(actual).parameters.len()
        if expected_len != found_len { return false }
        var expected_params = List<TypeId>()
        var found_params = List<TypeId>()
        for index in 0usize..found_len {
            expected_params.push(store.callable(pattern).parameters[index].ty)
            found_params.push(store.callable(actual).parameters[index].ty)
        }
        let expected_result = store.callable(pattern).result
        let found_result = store.callable(actual).result
        let expected_error = store.callable(pattern).error
        let found_error = store.callable(actual).error
        var valid = true
        for index in 0usize..found_len {
            if !(try infer_generic(mut store, expected_params[index], found_params[index], mut bindings, span)) {
                valid = false
            }
        }
        if !(try infer_generic(mut store, expected_result, found_result, mut bindings, span)) { valid = false }
        if !expected_error.is_unknown() && !found_error.is_unknown() {
            if !(try infer_generic(mut store, expected_error, found_error, mut bindings, span)) { valid = false }
        }
        return valid
    }
    if !store.is_product(pattern) || !store.is_product(actual) { return false }
    let left_kind = store.product(pattern).kind
    let right_kind = store.product(actual).kind
    let is_native_vec = if let AggregateKind.NativeVector = left_kind { true } else { false }
    if (left_kind as u32) != (right_kind as u32) || is_native_vec { return false }
    let left_origin = store.product(pattern).generic_origin
    let right_origin = store.product(actual).generic_origin
    if !left_origin.same(right_origin) { return false }
    let a = if !left_origin.is_unknown() {
        copy_type_ids(store.product(pattern).generic_arguments.as_slice())
    } else {
        copy_type_ids(store.product(pattern).components.as_slice())
    }
    let b = if !right_origin.is_unknown() {
        copy_type_ids(store.product(actual).generic_arguments.as_slice())
    } else {
        copy_type_ids(store.product(actual).components.as_slice())
    }
    if a.len() != b.len() { return false }
    var valid = true
    for index in 0usize..a.len() {
        if !(try infer_generic(mut store, a[index], b[index], mut bindings, span)) { valid = false }
    }
    let is_arr = if let AggregateKind.Array = left_kind { true } else { false }
    let left_count = store.product(pattern).array_count
    if is_arr && !left_count.is_unknown() {
        var count = store.product(actual).array_count
        if let present(length) = store.array_length(actual) {
            let value_type = store.parameter(left_count).value_type
            let value = NumericLiteral(length, 0u64, List<u8>(), false, none)
            if !integer_literal_fits_on(value, value_type, store.pointer_bits) {
                throw CheckError(CheckPhase.Type, span, "inferred array length is outside the const parameter type range")
            }
            count = store.constant_literal(value_type, take value)
        }
        if !(try infer_generic(mut store, left_count, count, mut bindings, span)) { valid = false }
    }
    valid
}

fn binding_is_open(read store: TypeStore, read bindings: [TypeBinding], ty: TypeId): bool {
    let params = store.type_parameters(ty)
    for p_index in 0usize..params.len() {
        let param = params[p_index]
        for b_index in 0usize..bindings.len() {
            if bindings[b_index].parameter.same(param) && bindings[b_index].argument.is_unknown() {
                return true
            }
        }
    }
    false
}

fn solve_direct_binding(mut bindings: List<TypeBinding>, left: TypeId, right: TypeId): bool {
    var right_unresolved = false
    for index in 0usize..bindings.len() {
        if bindings[index].parameter.same(right) && bindings[index].argument.is_unknown() {
            right_unresolved = true
            break
        }
    }
    if right_unresolved || right.is_unknown() { return false }
    for index in 0usize..bindings.len() {
        if bindings[index].parameter.same(left) && bindings[index].argument.is_unknown() {
            bindings[index] = TypeBinding(left, right)
            return true
        }
    }
    false
}

fn solve_structural_binding(mut store: TypeStore, mut bindings: List<TypeBinding>,
    pattern: TypeId, closed: TypeId, span: Span): bool throws CheckError {
    if !binding_is_open(store, bindings.as_slice(), pattern) ||
        binding_is_open(store, bindings.as_slice(), closed) ||
        store.is_parameter(pattern) {
        return false
    }
    if closed.is_unknown() { return false }
    var attempt = copy_bindings(bindings.as_slice())
    let matched = match capture infer_generic(mut store, pattern, closed, mut attempt, span) {
        success(ok) => ok,
        failure(_) => false
    }
    if !matched { return false }
    var progress = false
    for index in 0usize..bindings.len() {
        if bindings[index].argument.is_unknown() && !attempt[index].argument.is_unknown() {
            bindings[index] = TypeBinding(bindings[index].parameter, attempt[index].argument)
            progress = true
        }
    }
    progress
}

// Port of Checker::propagateGenericBindings: repeatedly solves direct and structural equalities
// until no open binding advances.
pub fn propagate_generic_bindings(mut store: TypeStore, read environment: GenericEnvironment,
    mut bindings: List<TypeBinding>, span: Span): Unit throws CheckError {
    var has_unknown = false
    var all_unknown = true
    for index in 0usize..bindings.len() {
        if bindings[index].argument.is_unknown() { has_unknown = true }
        else { all_unknown = false }
    }
    if !has_unknown { return }
    if environment.equalities.is_empty() { return }
    if all_unknown && environment.equalities.is_empty() { return }
    var changed = true
    while changed {
        changed = false
        for index in 0usize..environment.equalities.len() {
            let equality = environment.equalities[index]
            let left = store.substitute(equality.parameter, bindings.as_slice())
            let right = store.substitute(equality.argument, bindings.as_slice())
            if solve_direct_binding(mut bindings, equality.parameter, right) { changed = true }
            if solve_direct_binding(mut bindings, equality.argument, left) { changed = true }
            if try solve_structural_binding(mut store, mut bindings, equality.argument, left, span) { changed = true }
            if try solve_structural_binding(mut store, mut bindings, equality.parameter, right, span) { changed = true }
        }
    }
}

// Port of Checker::completeGenericBindings: propagates bindings, fills omitted trailing defaults
// under substitution, and verifies all type equalities after region erasure.
pub fn complete_generic_bindings(mut store: TypeStore, read environment: GenericEnvironment,
    mut bindings: List<TypeBinding>, span: Span): Unit throws CheckError {
    try propagate_generic_bindings(mut store, environment, mut bindings, span)
    for index in 0usize..bindings.len() {
        if bindings[index].argument.is_unknown() {
            if let present(default_ty) = environment.find_default(bindings[index].parameter) {
                let substituted = store.substitute(default_ty, bindings.as_slice())
                bindings[index] = TypeBinding(bindings[index].parameter, substituted)
            }
        }
    }
    if environment.equalities.is_empty() { return }
    for index in 0usize..environment.equalities.len() {
        let equality = environment.equalities[index]
        let left = store.substitute(equality.parameter, bindings.as_slice())
        let right = store.substitute(equality.argument, bindings.as_slice())
        if !left.is_unknown() && !right.is_unknown() {
            let erased_left = store.erase_regions(left)
            let erased_right = store.erase_regions(right)
            if !erased_left.same(erased_right) {
                throw CheckError(CheckPhase.Type, span, "generic type equality is not satisfied")
            }
        }
    }
}

// Port of Checker::genericObligations (TypeStore-level parameter constraints):
// validates Copy, Sized, Unpin, Thin, const scalar value type, and callable bounds.
pub fn check_generic_obligations(mut store: TypeStore, read bindings: [TypeBinding],
    read sized_assumptions: [TypeId], span: Span): Unit throws CheckError {
    for index in 0usize..bindings.len() {
        let parameter = bindings[index].parameter
        let actual = bindings[index].argument
        if actual.is_unknown() {
            throw CheckError(CheckPhase.Type, span, "missing generic argument")
        }
        if !store.is_parameter_entry(parameter) { continue }
        let kind = store.parameter(parameter).kind
        if let TypeParameterKind.Constant = kind {
            if !store.is_constant(actual) {
                throw CheckError(CheckPhase.Type, span, "const generic parameter requires a constant argument")
            }
            let expected_value_type = store.parameter(parameter).value_type
            let actual_value_type = store.parameter(actual).value_type
            if !expected_value_type.is_unknown() && !actual_value_type.is_unknown() &&
                !expected_value_type.same(actual_value_type) {
                throw CheckError(CheckPhase.Type, span, "const generic argument type does not match parameter type")
            }
            continue
        }
        let copy_req = store.parameter(parameter).copy_requested
        let sized_req = store.parameter(parameter).sized
        let unpin_req = store.parameter(parameter).unpin
        let thin_req = store.parameter(parameter).thin
        let callable_req = store.parameter(parameter).callable_constraint
        if copy_req && !store.is_copy(actual) {
            throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy Copy bound")
        }
        if sized_req && !store.is_sized(actual, sized_assumptions) {
            throw CheckError(CheckPhase.Type, span, "generic type argument must have a known size")
        }
        if unpin_req && !store.is_unpin(actual) {
            throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy Unpin bound")
        }
        if thin_req && !store.is_thin(actual) {
            throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy Thin bound")
        }
        if !callable_req.is_unknown() {
            let expected_callable = store.substitute(callable_req, bindings)
            if !store.satisfies_callable(actual, expected_callable) {
                throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy callable bound")
            }
        }
    }
}

// Resolves positional generic arguments against `environment`, fills defaults, checks equalities
// and obligations, and instantiates `origin` in `store`.
pub fn instantiate_with_bindings(mut store: TypeStore, origin: TypeId, read environment: GenericEnvironment,
    read explicit: [TypeId], read sized_assumptions: [TypeId], span: Span,
    depth: usize = 0usize): TypeId throws CheckError {
    if depth >= MAX_GENERIC_DEPTH {
        throw CheckError(CheckPhase.Limit, span, "generic type expansion limit exceeded")
    }
    if explicit.len() > environment.parameters.len() {
        throw CheckError(CheckPhase.Type, span, "excess generic arguments")
    }
    var bindings = List<TypeBinding>()
    for index in 0usize..environment.parameters.len() {
        let param = environment.parameters[index]
        let arg = if index < explicit.len() { explicit[index] } else { TypeId.unknown() }
        bindings.push(TypeBinding(param, arg))
    }
    try complete_generic_bindings(mut store, environment, mut bindings, span)
    for index in 0usize..bindings.len() {
        if bindings[index].argument.is_unknown() {
            throw CheckError(CheckPhase.Type, span, "missing generic argument")
        }
    }
    try check_generic_obligations(mut store, bindings.as_slice(), sized_assumptions, span)
    var arguments = List<TypeId>()
    for index in 0usize..bindings.len() {
        arguments.push(bindings[index].argument)
    }
    store.instantiate_product(origin, take arguments)
}

fn node_operator(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): List<u8> {
    let present(op_token) = item.operation else { return List<u8>() }
    let sp = parsed.tokens[op_token as usize].span
    bytes[sp.begin as usize..sp.end as usize].to_vec()
}

fn parse_integer_suffix(read spelling: [u8]): (usize, TypeId) {
    let len = spelling.len()
    if len >= 5usize {
        let tail5 = read spelling[len - 5usize..len]
        if tail5 == b"usize" { return (len - 5usize, TypeId.usize()) }
        if tail5 == b"isize" { return (len - 5usize, TypeId.isize()) }
    }
    if len >= 4usize {
        let tail4 = read spelling[len - 4usize..len]
        if tail4 == b"u128" { return (len - 4usize, TypeId.u128()) }
        if tail4 == b"i128" { return (len - 4usize, TypeId.i128()) }
    }
    if len >= 3usize {
        let tail3 = read spelling[len - 3usize..len]
        if tail3 == b"u64" { return (len - 3usize, TypeId.u64()) }
        if tail3 == b"i64" { return (len - 3usize, TypeId.i64()) }
        if tail3 == b"u32" { return (len - 3usize, TypeId.u32()) }
        if tail3 == b"i32" { return (len - 3usize, TypeId.i32()) }
        if tail3 == b"u16" { return (len - 3usize, TypeId.u16()) }
        if tail3 == b"i16" { return (len - 3usize, TypeId.i16()) }
    }
    if len >= 2usize {
        let tail2 = read spelling[len - 2usize..len]
        if tail2 == b"u8" { return (len - 2usize, TypeId.u8()) }
        if tail2 == b"i8" { return (len - 2usize, TypeId.i8()) }
    }
    (len, TypeId.unknown())
}

fn parse_numeric_literal(read spelling: [u8], negative: bool): (NumericLiteral, TypeId)? {
    let (digits_end, suffix) = parse_integer_suffix(spelling)
    let raw = read spelling[0usize..digits_end]
    if raw.is_empty() { return none }
    var base = 10u64
    var start = 0usize
    if raw.len() >= 2usize && raw[0usize] == b'0' {
        let prefix = raw[1usize]
        if prefix == b'x' || prefix == b'X' { base = 16u64; start = 2usize }
        else if prefix == b'b' || prefix == b'B' { base = 2u64; start = 2usize }
        else if prefix == b'o' || prefix == b'O' { base = 8u64; start = 2usize }
    }
    var low = 0u64
    var high = 0u64
    var has_digit = false
    for index in start..raw.len() {
        let byte = raw[index]
        if byte == b'_' { continue }
        let digit: u64 = if byte >= b'0' && byte <= b'9' { (byte - b'0') as u64 }
            else if byte >= b'a' && byte <= b'f' { (byte - b'a' + 10u8) as u64 }
            else if byte >= b'A' && byte <= b'F' { (byte - b'A' + 10u8) as u64 }
            else { return none }
        if digit >= base { return none }
        has_digit = true
        // Multiply (high, low) by base and add digit, detecting 128-bit overflow.
        let value = (high as u128 << 64u32) | (low as u128)
        let max_before = (u128.MAX - digit as u128) / base as u128
        if value > max_before { return none }
        let next = value * base as u128 + digit as u128
        low = next as u64
        high = (next >> 64u32) as u64
    }
    if !has_digit { return none }
    let is_neg = negative && !(low == 0u64 && high == 0u64)
    present((NumericLiteral(low, high, List<u8>(), is_neg, none), suffix))
}

fn parse_char_literal_value(read spelling: [u8]): (bool, u64)? {
    let is_byte = spelling.len() >= 3usize && spelling[0usize] == b'b' && spelling[1usize] == b'\''
    if !is_byte && !(spelling.len() >= 2usize && spelling[0usize] == b'\'') { return none }
    var diagnostics = Diagnostics()
    let present(codepoint) = character_value(spelling, is_byte, Span(0, 0, 0), mut diagnostics) else { return none }
    if diagnostics.error_count != 0usize { return none }
    present((is_byte, codepoint as u64))
}

fn lookup_const_param(read store: TypeStore, read env: GenericEnvironment?, read names: [List<u8>],
    read types: [TypeId], read spelling: [u8]): TypeId? {
    if let present(environment) = env, let present(found) = environment.find(spelling) {
        if store.is_constant(found) { return present(found) }
    }
    var position = names.len()
    while position > 0usize {
        position -= 1usize
        if names[position].as_slice() == spelling && store.is_constant(types[position]) {
            return present(types[position])
        }
    }
    none
}

// Port of Checker::constantContext: infers the scalar type context for a constant expression.
pub fn constant_context(read store: TypeStore, read source: SourceFile, read env: GenericEnvironment?,
    read scope_names: [List<u8>], read scope_types: [TypeId], item: SyntaxNode): TypeId {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.Binary) {
        let op = node_operator(bytes, parsed, item)
        if op.as_slice() == b"<<" || op.as_slice() == b">>" {
            let left = node(parsed, child(parsed, item, 0u32))
            return constant_context(store, source, env, scope_names, scope_types, left)
        }
    }
    if item.kind.is(NodeKind.Integer) {
        let text = read bytes[item.span.begin as usize..item.span.end as usize]
        let (_, suffix) = parse_integer_suffix(text)
        return suffix
    }
    if item.kind.is(NodeKind.Name) {
        let text = read bytes[item.span.begin as usize..item.span.end as usize]
        if let present(found) = lookup_const_param(store, env, scope_names, scope_types, text) {
            return store.parameter(found).value_type
        }
    }
    for position in item.children.begin..item.children.end {
        let sub = node(parsed, parsed.children[position as usize])
        let ctx = constant_context(store, source, env, scope_names, scope_types, sub)
        if !ctx.is_unknown() { return ctx }
    }
    TypeId.unknown()
}

// Port of Checker::constantType: builds a constant or symbolic constant-expression TypeId
// in `store` for array lengths and const generic arguments.
pub fn constant_type(mut store: TypeStore, read source: SourceFile, read env: GenericEnvironment?,
    read scope_names: [List<u8>], read scope_types: [TypeId], item: SyntaxNode,
    expected: TypeId): TypeId throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.TypeConstArgument) {
        if item.children.end > item.children.begin {
            let inner = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
            return try constant_type(mut store, source, env, scope_names, scope_types, inner, expected)
        }
    }
    if item.kind.is(NodeKind.Name) {
        let text = read bytes[item.span.begin as usize..item.span.end as usize]
        if let present(found) = lookup_const_param(store, env, scope_names, scope_types, text) {
            return found
        }
    }
    if item.kind.is(NodeKind.Group) && item.children.end > item.children.begin {
        let inner = node(parsed, child(parsed, item, 0u32))
        return try constant_type(mut store, source, env, scope_names, scope_types, inner, expected)
    }
    if item.kind.is(NodeKind.Boolean) {
        let text = read bytes[item.span.begin as usize..item.span.end as usize]
        return store.constant(TypeId.bool(), if text == b"true" { 1i64 } else { 0i64 })
    }
    if item.kind.is(NodeKind.Character) {
        let text = read bytes[item.span.begin as usize..item.span.end as usize]
        let present((is_byte, code)) = parse_char_literal_value(text) else {
            throw CheckError(CheckPhase.Type, item.span, "invalid character literal in constant expression")
        }
        return store.constant_literal(if is_byte { TypeId.u8() } else { TypeId.char() }, NumericLiteral(code, 0u64, List<u8>(), false, none))
    }
    let neg_integer = item.kind.is(NodeKind.Unary) && node_operator(bytes, parsed, item).as_slice() == b"-" &&
        item.children.end > item.children.begin && node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Integer)
    if item.kind.is(NodeKind.Integer) || neg_integer {
        let syntax = if neg_integer { node(parsed, child(parsed, item, 0u32)) } else { item }
        let text = read bytes[syntax.span.begin as usize..syntax.span.end as usize]
        let present((lit, suffix)) = parse_numeric_literal(text, neg_integer) else {
            throw CheckError(CheckPhase.Type, item.span, "invalid integer literal in constant expression")
        }
        let target_type = if !suffix.is_unknown() { suffix }
            else if is_integer(expected) { expected }
            else { TypeId.i32() }
        if !integer_literal_fits_on(lit, target_type, store.pointer_bits) {
            throw CheckError(CheckPhase.Type, item.span, "required integer constant is outside its type range")
        }
        let result = store.constant_literal(target_type, take lit)
        if store.take_failure().is_present() {
            throw CheckError(CheckPhase.Type, item.span, "required integer constant is outside its type range")
        }
        return result
    }
    if item.kind.is(NodeKind.Binary) && item.children.end - item.children.begin >= 2u32 {
        let op = node_operator(bytes, parsed, item)
        let is_shift = op.as_slice() == b"<<" || op.as_slice() == b">>"
        var ctx = constant_context(store, source, env, scope_names, scope_types, item)
        if ctx.is_unknown() { ctx = expected }
        let left_node = node(parsed, child(parsed, item, 0u32))
        let right_node = node(parsed, child(parsed, item, 1u32))
        let left = try constant_type(mut store, source, env, scope_names, scope_types, left_node, ctx)
        let right = try constant_type(mut store, source, env, scope_names, scope_types, right_node,
            if is_shift { TypeId.unknown() } else { ctx })
        var operands = List<TypeId>()
        operands.push(left)
        operands.push(right)
        let result = store.constant_expression(op.as_slice(), take operands)
        if store.take_failure().is_present() {
            throw CheckError(CheckPhase.Type, item.span, "invalid constant expression")
        }
        return result
    }
    if item.kind.is(NodeKind.Unary) && item.children.end > item.children.begin {
        let op = node_operator(bytes, parsed, item)
        let inner = node(parsed, child(parsed, item, 0u32))
        if op.as_slice() == b"-" {
            let operand = try constant_type(mut store, source, env, scope_names, scope_types, inner, expected)
            let val_ty = store.parameter(operand).value_type
            let zero = store.constant(val_ty, 0i64)
            var operands = List<TypeId>()
            operands.push(zero)
            operands.push(operand)
            let result = store.constant_expression(b"-", take operands)
            if store.take_failure().is_present() {
                throw CheckError(CheckPhase.Type, item.span, "invalid constant negation")
            }
            return result
        }
        if op.as_slice() == b"!" {
            let operand = try constant_type(mut store, source, env, scope_names, scope_types, inner, expected)
            let val_ty = store.parameter(operand).value_type
            let mask = if val_ty.same(TypeId.bool()) { integer_literal(0i64) }
                else if is_signed_integer(val_ty) { integer_literal(-1i64) }
                else { integer_maximum_on(val_ty, store.pointer_bits) }
            let mask_const = store.constant_literal(val_ty, take mask)
            var operands = List<TypeId>()
            operands.push(operand)
            operands.push(mask_const)
            let expr_op: read [u8] from static = if val_ty.same(TypeId.bool()) { b"==" } else { b"^" }
            let result = store.constant_expression(expr_op, take operands)
            if store.take_failure().is_present() {
                throw CheckError(CheckPhase.Type, item.span, "invalid constant bitwise or logical negation")
            }
            return result
        }
    }
    throw CheckError(CheckPhase.Type, item.span, "unsupported operation in required constant integer/scalar expression")
}
