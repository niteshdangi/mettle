// Port of bootstrap/types/identity.cpp: nominal origins, the compilation-independent type
// identity encoding and the function-pointer containment query.
import alloc.vec.List
import super.regions.RegionId
import super.records.{ AggregateKind, CallableType, NumericLiteral, ParameterMode, PointerMetadata, TypeId, TypeParameterKind, aggregate_ordinal }
import super.store.{ TypeStore, type_name }

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { { let copied0 = byte; out.push(copied0) } } }

fn push_byte(mut out: List<u8>, byte: u8) { { let copied0 = byte; out.push(copied0) } }

fn decimal(value: u64): List<u8> {
    if value == 0u64 { return b"0".to_vec() }
    var digits = List<u8>()
    var rest = value
    while rest > 0u64 {
        push_byte(mut digits, (rest % 10u64) as u8 + 48u8)
        rest = rest / 10u64
    }
    digits.reverse()
    digits
}

fn mode_code(value: ParameterMode): u8 {
    match value { ParameterMode.Value => 118u8, ParameterMode.Take => 116u8, ParameterMode.Read => 114u8, ParameterMode.Mut => 109u8 }
}

fn metadata_ordinal(value: PointerMetadata): u64 {
    match value { PointerMetadata.None => 0u64, PointerMetadata.ElementCount => 1u64, PointerMetadata.Witness => 2u64, PointerMetadata.Dependent => 3u64 }
}

fn nominal_kind(kind: AggregateKind): bool {
    match kind {
        AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.NativeVector | AggregateKind.Opaque => true,
        _ => false
    }
}

extend TypeStore {
    pub fn nominal_origin(start: TypeId): TypeId {
        var ty = start
        while self.is_product(ty) {
            let record = self.product(ty)
            if !nominal_kind(record.kind) { return TypeId.unknown() }
            if !record.region_origin.is_unknown() {
                ty = record.region_origin
                continue
            }
            return if record.generic_origin.is_unknown() { ty } else { record.generic_origin }
        }
        TypeId.unknown()
    }
}

// Builds an injective, compilation-independent encoding of a type. Every variable-length
// component is length-prefixed and every alternative carries its own tag, so distinct structures
// cannot produce the same text. Nominal types contribute their canonical package-qualified path;
// region identities are store-local, so regions are encoded by meaning: `static`, a position in an
// enclosing higher-ranked binder, or erased.
type IdentityEncoder<region r> {
    types: read TypeStore from r
    // Innermost binder last; each entry lists the binder's region parameters.
    binders: List<List<RegionId>>
    active: List<TypeId>
}

fn copy_regions(read values: [RegionId]): List<RegionId> {
    var result = List<RegionId>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

fn text(mut out: List<u8>, read value: [u8]) {
    append(mut out, decimal(value.len() as u64).as_slice())
    push_byte(mut out, 58u8)
    append(mut out, value)
}

fn number(mut out: List<u8>, value: u64) {
    append(mut out, decimal(value).as_slice())
    push_byte(mut out, 59u8)
}

fn literal(mut out: List<u8>, read value: NumericLiteral) {
    push_byte(mut out, if value.negative { 45u8 } else { 43u8 })
    number(mut out, value.low)
    number(mut out, value.high)
    text(mut out, value.floating.as_slice())
    if let present(bits) = value.floating_bits {
        push_byte(mut out, 102u8)
        number(mut out, bits)
    } else {
        push_byte(mut out, 110u8)
    }
}

extend<region r> IdentityEncoder<region r> {
    mut fn write_region(mut out: List<u8>, id: RegionId) {
        if id.is_static() {
            push_byte(mut out, 115u8)
            return
        }
        for depth in 0usize..self.binders.len() {
            let binder = read self.binders[self.binders.len() - 1usize - depth]
            for position in 0usize..binder.len() {
                if binder[position].same(id) {
                    push_byte(mut out, 98u8)
                    number(mut out, depth as u64)
                    number(mut out, position as u64)
                    return
                }
            }
        }
        // Free non-static regions do not take part in identity, as in Rust's TypeId, where only
        // bound (higher-ranked) regions are distinguished.
        push_byte(mut out, 101u8)
    }

    mut fn regions(mut out: List<u8>, read ids: [RegionId]) {
        number(mut out, ids.len() as u64)
        for id in ids { self.write_region(mut out, id) }
    }

    mut fn list(mut out: List<u8>, read items: [TypeId]) {
        number(mut out, items.len() as u64)
        for item in items { self.write(mut out, item) }
    }

    mut fn signature(mut out: List<u8>, read callable: CallableType) {
        self.binders.push(copy_regions(callable.region_parameters.as_slice()))
        self.regions(mut out, callable.region_parameters.as_slice())
        push_byte(mut out, mode_code(callable.mode))
        push_byte(mut out, if callable.unsafe_call { 117u8 } else { 115u8 })
        push_byte(mut out, if callable.variadic { 86u8 } else { 70u8 })
        text(mut out, callable.abi.as_slice())
        number(mut out, callable.parameters.len() as u64)
        for parameter in callable.parameters.as_slice() {
            push_byte(mut out, mode_code(parameter.mode))
            self.write(mut out, parameter.ty)
        }
        self.write(mut out, callable.result)
        self.write(mut out, callable.error)
        number(mut out, callable.target_features.len() as u64)
        for feature in callable.target_features.as_slice() { text(mut out, feature.as_slice()) }
        // The remaining fields of the store's signature identity (same_signature): spelled binder
        // size (names are alpha-equivalent), result sources and region relations.
        number(mut out, callable.regions.len() as u64)
        number(mut out, callable.result_sources.len() as u64)
        for source in callable.result_sources.as_slice() { number(mut out, source as u64) }
        push_byte(mut out, if callable.result_from_environment { 121u8 } else { 110u8 })
        self.regions(mut out, callable.parameter_regions.as_slice())
        number(mut out, callable.region_requirements.len() as u64)
        for requirement in callable.region_requirements.as_slice() {
            self.write_region(mut out, requirement.longer)
            self.write_region(mut out, requirement.shorter)
        }
        let _ = self.binders.pop()
    }

    mut fn write(mut out: List<u8>, ty: TypeId) {
        let types = self.types
        if !types.contains(ty) || ty.builtin() {
            push_byte(mut out, 66u8)
            text(mut out, type_name(ty))
            return
        }
        for seen in self.active.as_slice() {
            if seen.same(ty) {
                // A type reached again through itself: its name closes the cycle.
                push_byte(mut out, 82u8)
                text(mut out, types.name(ty).as_slice())
                return
            }
        }
        { let copied0 = ty; self.active.push(copied0) }
        self.write_entry(mut out, ty)
        let _ = self.active.pop()
    }

    mut fn write_entry(mut out: List<u8>, ty: TypeId) {
        let types = self.types
        if types.is_pointer(ty) || types.is_view(ty) {
            let view = types.view(ty)
            push_byte(mut out, if types.is_pointer(ty) { 80u8 } else { 87u8 })
            push_byte(mut out, mode_code(view.mode))
            if types.is_view(ty) { self.write_region(mut out, view.lifetime) }
            self.write(mut out, view.payload)
            return
        }
        if types.is_slice(ty) {
            let slice = types.slice(ty)
            push_byte(mut out, 76u8)
            number(mut out, metadata_ordinal(slice.metadata))
            self.write(mut out, slice.element)
            return
        }
        if types.is_erased(ty) {
            let erased = types.erased(ty)
            push_byte(mut out, 69u8)
            text(mut out, erased.name.as_slice())
            self.binders.push(copy_regions(erased.region_parameters.as_slice()))
            self.regions(mut out, erased.region_parameters.as_slice())
            self.list(mut out, erased.arguments.as_slice())
            number(mut out, erased.associated.len() as u64)
            for binding in erased.associated.as_slice() {
                self.write(mut out, binding.parameter)
                self.write(mut out, binding.argument)
            }
            self.regions(mut out, erased.region_arguments.as_slice())
            let _ = self.binders.pop()
            self.write_region(mut out, erased.bound)
            return
        }
        if types.is_function_pointer(ty) {
            push_byte(mut out, 70u8)
            self.signature(mut out, types.callable(ty))
            return
        }
        if types.is_constant(ty) {
            push_byte(mut out, 75u8)
            self.write(mut out, types.parameter(ty).value_type)
            if let present(value) = types.scalar_constant_value(ty) {
                literal(mut out, value)
            } else {
                text(mut out, types.name(ty).as_slice())
            }
            return
        }
        if types.is_parameter(ty) {
            let parameter = types.parameter(ty)
            push_byte(mut out, 84u8)
            number(mut out, parameter_kind_ordinal(parameter.kind))
            text(mut out, parameter.name.as_slice())
            text(mut out, parameter.operation.as_slice())
            self.list(mut out, parameter.operands.as_slice())
            return
        }
        if types.is_product(ty) {
            let record = types.product(ty)
            push_byte(mut out, 78u8)
            number(mut out, aggregate_ordinal(record.kind) as u64)
            let origin = if record.generic_origin.is_unknown() { ty } else { record.generic_origin }
            text(mut out, types.product(origin).name.as_slice())
            if record.generic_origin.is_unknown() {
                self.list(mut out, record.generic_parameters.as_slice())
            } else {
                self.list(mut out, record.generic_arguments.as_slice())
            }
            self.list(mut out, record.components.as_slice())
            if let AggregateKind.Array = record.kind {
                if record.array_count.is_unknown() {
                    push_byte(mut out, 99u8)
                    number(mut out, record.fields.len() as u64)
                } else {
                    self.write(mut out, record.array_count)
                }
            }
            self.regions(mut out, record.region_arguments.as_slice())
            if record.callable >= 0i64 {
                // Closures and generated futures are distinct per definition; their name
                // identifies the definition and their captures complete it.
                push_byte(mut out, 81u8)
                self.signature(mut out, types.callable(ty))
                number(mut out, record.fields.len() as u64)
                for field in record.fields.as_slice() {
                    text(mut out, field.name.as_slice())
                    self.write(mut out, field.ty)
                }
            }
            if let present(vector) = record.vector {
                push_byte(mut out, 88u8)
                self.write(mut out, vector.element)
                number(mut out, vector.lanes as u64)
            }
            return
        }
        // Remaining store entries (opaque results) are nominal.
        push_byte(mut out, 79u8)
        text(mut out, types.name(ty).as_slice())
    }
}

pub fn type_identity(read types: TypeStore, ty: TypeId): List<u8> {
    var encoder = IdentityEncoder(read types, List<List<RegionId>>(), List<TypeId>())
    var out = List<u8>()
    encoder.write(mut out, ty)
    out
}

fn function_pointer_inside(read types: TypeStore, mut active: List<TypeId>, nested: TypeId): bool {
    if !types.contains(nested) || nested.builtin() { return false }
    if types.is_function_pointer(nested) { return true }
    for seen in active.as_slice() { if seen.same(nested) { return false } }
    { let copied0 = nested; active.push(copied0) }
    var found = false
    if types.is_pointer(nested) || types.is_view(nested) {
        found = function_pointer_inside(types, mut active, types.view(nested).payload)
    } else if types.is_slice(nested) {
        found = function_pointer_inside(types, mut active, types.slice(nested).element)
    } else if types.is_erased(nested) {
        let erased = types.erased(nested)
        for item in erased.arguments.as_slice() {
            found = found || function_pointer_inside(types, mut active, item)
        }
        for binding in erased.associated.as_slice() {
            found = found || function_pointer_inside(types, mut active, binding.argument)
        }
    } else if types.is_product(nested) && !types.is_parameter(nested) {
        let record = types.product(nested)
        for item in record.generic_arguments.as_slice() {
            found = found || function_pointer_inside(types, mut active, item)
        }
        for item in record.components.as_slice() {
            found = found || function_pointer_inside(types, mut active, item)
        }
        // Closure signatures and captures are part of the closure's identity.
        if record.callable >= 0i64 {
            for field in record.fields.as_slice() {
                found = found || function_pointer_inside(types, mut active, field.ty)
            }
        }
    }
    let _ = active.pop()
    found
}

pub fn contains_function_pointer(read types: TypeStore, ty: TypeId): bool {
    var active = List<TypeId>()
    function_pointer_inside(types, mut active, ty)
}

fn parameter_kind_ordinal(kind: TypeParameterKind): u64 {
    match kind {
        TypeParameterKind.Type => 0u64, TypeParameterKind.Constant => 1u64, TypeParameterKind.Value => 2u64,
        TypeParameterKind.Expression => 3u64, TypeParameterKind.Projection => 4u64
    }
}
