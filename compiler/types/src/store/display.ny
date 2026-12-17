// Port of displayType and displayPath (bootstrap/types/type.cpp, support/path.h) and of
// TypeStore::matchesSubstitution (parameters.cpp).
import alloc.vec.List
import super.records.{ AggregateKind, NumericLiteral, ParameterMode, TypeBinding, TypeId, TypeParameterKind, same_regions }
import super.store.{ TypeStore, owner_spelling, type_name }
import super.integer.{ evaluate_integer_constant, integer_literal, integer_literal_name }

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { out.push(byte) } }

fn decimal_signed(value: i64): List<u8> { integer_literal_name(integer_literal(value)) }

// The last `::` separator of a canonical path, if any.
fn last_separator(read name: [u8]): usize? {
    var found: usize? = none
    var index = 0usize
    while index + 1usize < name.len() {
        if name[index] == b':' && name[index + 1usize] == b':' { found = present(index) }
        index += 1usize
    }
    found
}

// A canonical `a::b::C` path as written in source, `a.b.C`.
pub fn display_full_path(read canonical: [u8]): List<u8> {
    var result = List<u8>()
    var index = 0usize
    while index < canonical.len() {
        if canonical[index] == b':' && index + 1usize < canonical.len() && canonical[index + 1usize] == b':' {
            result.push(b'.')
            index += 2usize
            continue
        }
        let byte = canonical[index]
        result.push(byte)
        index += 1usize
    }
    result
}

// The short name of a path, unless another name in the same message shares it.
pub fn display_path(read canonical: [u8], read names_in_message: List<List<u8>>): List<u8> {
    let present(separator) = last_separator(canonical) else { return canonical.to_vec() }
    let short_name = read canonical[separator + 2usize..]
    for name in names_in_message.as_slice() {
        if name.as_slice() == canonical { continue }
        let other = if let present(position) = last_separator(name.as_slice()) { read name.as_slice()[position + 2usize..] }
            else { name.as_slice() }
        if other == short_name { return display_full_path(canonical) }
    }
    short_name.to_vec()
}

pub fn display_builtin(ty: TypeId): List<u8> {
    if ty.is_unknown() { return b"unresolved type".to_vec() }
    let name = type_name(ty)
    if name == b"<invalid>" { return b"invalid type".to_vec() }
    name.to_vec()
}

fn structural_path(kind: AggregateKind): read [u8] from static {
    match kind {
        AggregateKind.VarArgs => b"core::ffi::VarArgs",
        AggregateKind.Ordering => b"core::sync::atomic::Ordering",
        AggregateKind.PhantomPinned => b"core::marker::PhantomPinned",
        AggregateKind.BorrowError => b"core::cell::BorrowError",
        AggregateKind.BorrowMutError => b"core::cell::BorrowMutError",
        AggregateKind.Ref => b"core::cell::Ref",
        AggregateKind.RefMut => b"core::cell::RefMut",
        AggregateKind.Uninit => b"core::mem::MaybeUninit",
        AggregateKind.ManualDrop => b"core::mem::ManuallyDrop",
        AggregateKind.UnsafeCell => b"core::cell::UnsafeCell",
        AggregateKind.Cell => b"core::cell::Cell",
        AggregateKind.RefCell => b"core::cell::RefCell",
        AggregateKind.Atomic => b"core::sync::atomic::Atomic",
        _ => b""
    }
}

fn nominal_kind(kind: AggregateKind): bool {
    match kind {
        AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.Opaque | AggregateKind.NativeVector => true,
        _ => false
    }
}

fn contains_index(read values: List<u32>, index: u32): bool {
    for value in values.as_slice() { if value == index { return true } }
    false
}

extend TypeStore {
    // The type as a diagnostic spells it: short nominal paths unless another type named in the
    // same message shares the short name.
    pub fn display_type(ty: TypeId, read names_in_message: [TypeId]): List<u8> {
        var paths = List<List<u8>>()
        var collected = List<u32>()
        self.display_collect(ty, mut paths, mut collected)
        for related in names_in_message { self.display_collect(related, mut paths, mut collected) }
        var active = List<u32>()
        var out = List<u8>()
        self.display_render(ty, paths, mut active, mut out)
        out
    }

    fn display_collect(nested: TypeId, mut paths: List<List<u8>>, mut collected: List<u32>) {
        if !self.contains(nested) || contains_index(collected, nested.index) { return }
        { let copied0 = nested.index; collected.push(copied0) }
        var children = List<TypeId>()
        if self.is_view(nested) || self.is_pointer(nested) {
            children.push(self.view(nested).payload)
        } else if self.is_slice(nested) {
            children.push(self.slice(nested).element)
        } else if self.is_erased(nested) {
            paths.push(self.erased(nested).name.as_slice().to_vec())
            for argument in self.erased(nested).arguments.as_slice() { children.push(argument) }
        } else if self.is_callable(nested) && !self.is_parameter(nested) {
            let signature = read self.callable(nested)
            for parameter in signature.parameters.as_slice() { children.push(parameter.ty) }
            children.push(signature.result)
            if !signature.error.is_unknown() { children.push(signature.error) }
        } else if self.is_product(nested) {
            let record = read self.product(nested)
            let structural = structural_path(record.kind)
            if !structural.is_empty() {
                paths.push(structural.to_vec())
            } else if nominal_kind(record.kind) {
                let origin = if record.generic_origin.is_unknown() { nested } else { record.generic_origin }
                paths.push(self.product(origin).name.as_slice().to_vec())
            }
            if !record.generic_origin.is_unknown() {
                for argument in record.generic_arguments.as_slice() { children.push(argument) }
            } else {
                for component in record.components.as_slice() { children.push(component) }
            }
        } else if self.is_parameter(nested) {
            let parameter = read self.parameter(nested)
            if let TypeParameterKind.Type = parameter.kind { paths.push(parameter.name.as_slice().to_vec()) }
            for operand in parameter.operands.as_slice() { children.push(operand) }
        }
        for child in children.as_slice() { self.display_collect(child, mut paths, mut collected) }
    }

    fn display_render(nested: TypeId, read paths: List<List<u8>>, mut active: List<u32>, mut out: List<u8>) {
        if !self.contains(nested) {
            append(mut out, display_builtin(nested).as_slice())
            return
        }
        if contains_index(active, nested.index) {
            append(mut out, self.name(nested).as_slice())
            return
        }
        { let copied0 = nested.index; active.push(copied0) }
        self.display_render_entry(nested, paths, mut active, mut out)
        let _ = active.pop()
    }

    fn display_render_entry(nested: TypeId, read paths: List<List<u8>>, mut active: List<u32>, mut out: List<u8>) {
        if self.is_view(nested) || self.is_pointer(nested) {
            let payload = self.view(nested).payload
            let reading = if let ParameterMode.Read = self.view(nested).mode { true } else { false }
            let pointer = self.is_pointer(nested)
            if pointer { append(mut out, b"ptr<") }
            if reading { append(mut out, b"read ") } else { append(mut out, b"mut ") }
            self.display_render(payload, paths, mut active, mut out)
            if pointer { append(mut out, b">") }
            return
        }
        if self.is_slice(nested) {
            append(mut out, b"[")
            self.display_render(self.slice(nested).element, paths, mut active, mut out)
            append(mut out, b"]")
            return
        }
        if self.is_erased(nested) {
            append(mut out, b"any ")
            append(mut out, display_path(self.erased(nested).name.as_slice(), paths).as_slice())
            let arguments = super.records.copy_ids(self.erased(nested).arguments.as_slice())
            if !arguments.is_empty() {
                append(mut out, b"<")
                for index in 0usize..arguments.len() {
                    if index != 0usize { append(mut out, b", ") }
                    self.display_render(arguments[index], paths, mut active, mut out)
                }
                append(mut out, b">")
            }
            return
        }
        if self.is_parameter(nested) {
            if let TypeParameterKind.Type = self.parameter(nested).kind {
                append(mut out, display_path(self.parameter(nested).name.as_slice(), paths).as_slice())
                return
            }
            append(mut out, display_path(self.name(nested).as_slice(), paths).as_slice())
            return
        }
        if self.is_constant(nested) {
            if let present(value) = self.constant_value(nested) {
                append(mut out, decimal_signed(value).as_slice())
                return
            }
            append(mut out, display_path(self.name(nested).as_slice(), paths).as_slice())
            return
        }
        if self.is_callable(nested) {
            self.display_render_callable(nested, paths, mut active, mut out)
            return
        }
        if self.is_product(nested) {
            self.display_render_product(nested, paths, mut active, mut out)
            return
        }
        append(mut out, display_builtin(nested).as_slice())
    }

    fn display_render_callable(nested: TypeId, read paths: List<List<u8>>, mut active: List<u32>, mut out: List<u8>) {
        let signature = self.callable(nested).duplicate()
        var body = List<u8>()
        match signature.mode {
            ParameterMode.Mut => append(mut body, b"mut fn("),
            ParameterMode.Take => append(mut body, b"take fn("),
            _ => append(mut body, b"fn(")
        }
        for index in 0usize..signature.parameters.len() {
            if index != 0usize { append(mut body, b", ") }
            match signature.parameters[index].mode {
                ParameterMode.Read => append(mut body, b"read "),
                ParameterMode.Mut => append(mut body, b"mut "),
                ParameterMode.Take => append(mut body, b"take "),
                ParameterMode.Value => {}
            }
            self.display_render(signature.parameters[index].ty, paths, mut active, mut body)
        }
        if signature.variadic {
            if signature.parameters.is_empty() { append(mut body, b"...") } else { append(mut body, b", ...") }
        }
        append(mut body, b"): ")
        self.display_render(signature.result, paths, mut active, mut body)
        if !signature.error.is_unknown() {
            append(mut body, b" throws ")
            self.display_render(signature.error, paths, mut active, mut body)
        }
        if signature.unsafe_call { append(mut out, b"unsafe ") }
        if !signature.abi.is_empty() {
            append(mut out, b"extern \"")
            append(mut out, signature.abi.as_slice())
            append(mut out, b"\" ")
        }
        append(mut out, body.as_slice())
    }

    fn display_render_product(nested: TypeId, read paths: List<List<u8>>, mut active: List<u32>, mut out: List<u8>) {
        let kind = self.product(nested).kind
        let components = super.records.copy_ids(self.product(nested).components.as_slice())
        if let AggregateKind.Optional = kind, !components.is_empty() {
            self.display_render(components[0usize], paths, mut active, mut out)
            append(mut out, b"?")
            return
        }
        if let AggregateKind.Outcome = kind, components.len() == 2usize {
            append(mut out, b"Outcome<")
            self.display_render(components[0usize], paths, mut active, mut out)
            append(mut out, b", ")
            self.display_render(components[1usize], paths, mut active, mut out)
            append(mut out, b">")
            return
        }
        if let AggregateKind.Tuple = kind {
            append(mut out, b"(")
            for index in 0usize..components.len() {
                if index != 0usize { append(mut out, b", ") }
                self.display_render(components[index], paths, mut active, mut out)
            }
            if components.len() == 1usize { append(mut out, b",") }
            append(mut out, b")")
            return
        }
        if let AggregateKind.Array = kind, !components.is_empty() {
            let count = self.product(nested).array_count
            let fields = self.product(nested).fields.len()
            append(mut out, b"[")
            self.display_render(components[0usize], paths, mut active, mut out)
            append(mut out, b"; ")
            if let present(value) = self.constant_value(count) {
                append(mut out, decimal_signed(value).as_slice())
            } else if count.is_unknown() {
                append(mut out, decimal_signed(fields as i64).as_slice())
            } else {
                self.display_render(count, paths, mut active, mut out)
            }
            append(mut out, b"]")
            return
        }
        if let AggregateKind.Range = kind, !components.is_empty() {
            append(mut out, b"Range<")
            self.display_render(components[0usize], paths, mut active, mut out)
            append(mut out, b">")
            return
        }
        if let AggregateKind.Pin = kind, !components.is_empty() {
            append(mut out, b"pinned ")
            self.display_render(components[0usize], paths, mut active, mut out)
            return
        }
        if let AggregateKind.Coroutine = kind, components.len() >= 2usize {
            append(mut out, b"future yielding ")
            self.display_render(components[0usize], paths, mut active, mut out)
            return
        }
        let structural = structural_path(kind)
        if !structural.is_empty() {
            append(mut out, display_path(structural, paths).as_slice())
            if components.is_empty() { return }
            var argument = components[0usize]
            let reference = match kind { AggregateKind.Ref | AggregateKind.RefMut => true, _ => false }
            if reference && self.is_view(argument) { argument = self.view(argument).payload }
            append(mut out, b"<")
            self.display_render(argument, paths, mut active, mut out)
            append(mut out, b">")
            return
        }
        let generic_origin = self.product(nested).generic_origin
        let origin = if generic_origin.is_unknown() { nested } else { generic_origin }
        let base_name = self.product(origin).name.as_slice().to_vec()
        let arguments = if generic_origin.is_unknown() { super.records.copy_ids(self.product(nested).generic_parameters.as_slice()) }
            else { super.records.copy_ids(self.product(nested).generic_arguments.as_slice()) }
        if !arguments.is_empty() {
            let spelling = owner_spelling(base_name.as_slice())
            if !spelling.is_empty() {
                append(mut out, spelling)
                append(mut out, b" ")
                self.display_render(arguments[0usize], paths, mut active, mut out)
                return
            }
        }
        append(mut out, display_path(base_name.as_slice(), paths).as_slice())
        if !generic_origin.is_unknown() && !arguments.is_empty() {
            append(mut out, b"<")
            for index in 0usize..arguments.len() {
                if index != 0usize { append(mut out, b", ") }
                self.display_render(arguments[index], paths, mut active, mut out)
            }
            append(mut out, b">")
        }
    }

    // The scalar value a constant pattern takes under the bindings, when it is known.
    fn substituted_value(ty: TypeId, read bindings: [TypeBinding]): NumericLiteral? {
        for binding in bindings { if ty.same(binding.parameter) { return self.scalar_constant_value(binding.argument) } }
        if !self.is_constant(ty) { return none }
        let kind = self.parameter(ty).kind
        if let TypeParameterKind.Value = kind { return present(self.parameter(ty).numeric.duplicate()) }
        let TypeParameterKind.Expression = kind else { return none }
        let left_operand = self.parameter(ty).operands[0usize]
        let right_operand = self.parameter(ty).operands[1usize]
        let operation = self.parameter(ty).operation.as_slice().to_vec()
        let present(a) = self.substituted_value(left_operand, bindings) else { return none }
        let present(b) = self.substituted_value(right_operand, bindings) else { return none }
        let value_type = self.parameter(left_operand).value_type
        match take capture evaluate_integer_constant(operation.as_slice(), value_type, a, b) {
            success(value) => present(value),
            failure(_) => none
        }
    }

    pub fn matches_substitution(pattern: TypeId, actual: TypeId, read bindings: [TypeBinding]): bool {
        for binding in bindings { if pattern.same(binding.parameter) { return actual.same(binding.argument) } }
        if pattern.same(actual) { return true }
        if self.is_projection(pattern) && self.is_projection(actual) {
            let left = read self.parameter(pattern)
            let right = read self.parameter(actual)
            if left.value != right.value || !left.value_type.same(right.value_type) ||
                left.operands.len() != right.operands.len() ||
                !same_regions(left.region_arguments.as_slice(), right.region_arguments.as_slice()) { return false }
            for index in 0usize..left.operands.len() {
                if !self.matches_substitution(left.operands[index], right.operands[index], bindings) { return false }
            }
            return true
        }
        if self.is_constant(pattern) && self.is_constant(actual) {
            if !self.parameter(pattern).value_type.same(self.parameter(actual).value_type) { return false }
            let present(expected) = self.substituted_value(pattern, bindings) else { return false }
            let present(found) = self.substituted_value(actual, bindings) else { return false }
            return expected.same(found)
        }
        if (self.is_view(pattern) && self.is_view(actual)) || (self.is_pointer(pattern) && self.is_pointer(actual)) {
            return self.view(pattern).mode.ordinal() == self.view(actual).mode.ordinal() &&
                self.view(pattern).lifetime.same(self.view(actual).lifetime) &&
                self.matches_substitution(self.view(pattern).payload, self.view(actual).payload, bindings)
        }
        if self.is_slice(pattern) && self.is_slice(actual) {
            return self.matches_substitution(self.slice(pattern).element, self.slice(actual).element, bindings)
        }
        if self.is_erased(pattern) && self.is_erased(actual) {
            let left = read self.erased(pattern)
            let right = read self.erased(actual)
            if left.declaration != right.declaration || left.arguments.len() != right.arguments.len() ||
                left.associated.len() != right.associated.len() { return false }
            for index in 0usize..left.arguments.len() {
                if !self.matches_substitution(left.arguments[index], right.arguments[index], bindings) { return false }
            }
            for index in 0usize..left.associated.len() {
                if !left.associated[index].parameter.same(right.associated[index].parameter) ||
                    !self.matches_substitution(left.associated[index].argument, right.associated[index].argument, bindings) {
                    return false
                }
            }
            return true
        }
        if self.is_function_pointer(pattern) && self.is_function_pointer(actual) {
            let left = read self.callable(pattern)
            let right = read self.callable(actual)
            if left.mode.ordinal() != right.mode.ordinal() || left.parameters.len() != right.parameters.len() { return false }
            for index in 0usize..left.parameters.len() {
                if left.parameters[index].mode.ordinal() != right.parameters[index].mode.ordinal() ||
                    !self.matches_substitution(left.parameters[index].ty, right.parameters[index].ty, bindings) { return false }
            }
            return self.matches_substitution(left.result, right.result, bindings) &&
                self.matches_substitution(left.error, right.error, bindings)
        }
        if !self.is_product(pattern) || !self.is_product(actual) { return false }
        let left = read self.product(pattern)
        let right = read self.product(actual)
        if !super.records.same_aggregate(left.kind, right.kind) { return false }
        if let AggregateKind.Opaque = left.kind {
            let left_origin = if left.generic_origin.is_unknown() { pattern } else { left.generic_origin }
            let right_origin = if right.generic_origin.is_unknown() { actual } else { right.generic_origin }
            if !left_origin.same(right_origin) || left.fields.len() != right.fields.len() { return false }
            for index in 0usize..left.fields.len() {
                if !self.matches_substitution(left.fields[index].ty, right.fields[index].ty, bindings) { return false }
            }
            return true
        }
        if !left.generic_origin.is_unknown() && left.generic_origin.same(right.generic_origin) {
            if left.generic_arguments.len() != right.generic_arguments.len() { return false }
            for index in 0usize..left.generic_arguments.len() {
                if !self.matches_substitution(left.generic_arguments[index], right.generic_arguments[index], bindings) {
                    return false
                }
            }
            return true
        }
        if nominal_kind(left.kind) && !(if let AggregateKind.Opaque = left.kind { true } else { false }) { return false }
        if left.components.len() != right.components.len() { return false }
        if let AggregateKind.Array = left.kind {
            var count = left.array_count
            for binding in bindings { if count.same(binding.parameter) { count = binding.argument } }
            let expected = self.substituted_value(count, bindings)
            if !right.array_count.is_unknown() {
                if count.is_unknown() || !self.matches_substitution(count, right.array_count, bindings) { return false }
            } else if let present(value) = expected {
                if !value.same(integer_literal(right.fields.len() as i64)) { return false }
            } else if left.fields.len() != right.fields.len() {
                return false
            }
        }
        for index in 0usize..left.components.len() {
            if !self.matches_substitution(left.components[index], right.components[index], bindings) { return false }
        }
        true
    }
}
