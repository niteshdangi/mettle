// Port of bootstrap/types/layout.cpp: object layouts and representation queries.
// textConstantCount is ported with static constants (consteval), which this store does not hold.
import alloc.hash_map.Map
import alloc.vec.List
import super.records.{ AggregateKind, LayoutKind, ParameterMode, PointerMetadata, TypeId }
import super.numeric.{ integer_width_on, is_floating, is_integer, is_numeric }
import super.store.TypeStore

pub type ObjectLayout { pub size: u64; pub alignment: u64; pub fields: List<u64>; pub unaligned: bool }

extend ObjectLayout {
    pub static fn new(): ObjectLayout { ObjectLayout(0u64, 1u64, List<u64>(), false) }
    pub fn summary(): ObjectLayout { ObjectLayout(self.size, self.alignment, List<u64>(), self.unaligned) }
    pub fn duplicate(): ObjectLayout {
        var fields = List<u64>()
        for field in self.fields.as_slice() { { let copied0 = field; fields.push(copied0) } }
        ObjectLayout(self.size, self.alignment, take fields, self.unaligned)
    }
}

const U64_MAX: u64 = 18446744073709551615u64
const FIELD_SLACK: u64 = 536870911u64

fn align_to(value: u64, alignment: u64): u64 { (value + alignment - 1u64) & (18446744073709551615u64 ^ (alignment - 1u64)) }

fn max_u64(left: u64, right: u64): u64 { if left > right { left } else { right } }
fn min_u64(left: u64, right: u64): u64 { if left < right { left } else { right } }

fn is_kind(kind: AggregateKind, expected: AggregateKind): bool {
    super.records.same_aggregate(kind, expected)
}

fn is_layout(kind: LayoutKind, expected: LayoutKind): bool {
    match (kind, expected) {
        (LayoutKind.Native, LayoutKind.Native) | (LayoutKind.C, LayoutKind.C) | (LayoutKind.Transparent, LayoutKind.Transparent) | (LayoutKind.Integer, LayoutKind.Integer) => true,
        _ => false
    }
}

fn metadata_is(value: PointerMetadata, expected: PointerMetadata): bool {
    match (value, expected) {
        (PointerMetadata.None, PointerMetadata.None) | (PointerMetadata.ElementCount, PointerMetadata.ElementCount) | (PointerMetadata.Witness, PointerMetadata.Witness) | (PointerMetadata.Dependent, PointerMetadata.Dependent) => true,
        _ => false
    }
}

type LayoutWalk<region r> {
    types: read TypeStore from r
    active: List<TypeId>
    summaries: Map<u32, ObjectLayout>
}

extend<region r> LayoutWalk<region r> {
    mut fn leave(current: TypeId) {
        var index = 0usize
        while index < self.active.len() {
            if self.active[index].same(current) {
                let _ = self.active.remove(index)
                return
            }
            index += 1usize
        }
    }

    mut fn complete(current: TypeId, take result: ObjectLayout): ObjectLayout? {
        let key0 = current.index; let _ = self.summaries.insert(key0, result.summary())
        self.leave(current)
        present(result)
    }

    mut fn visit(current: TypeId): ObjectLayout? {
        if let present(found) = self.summaries.get(current.index) { return present(found.duplicate()) }
        let types = self.types
        let pointer_size = (types.pointer_bits / 8u32) as u64
        let pointer_alignment = types.pointer_alignment
        var result = ObjectLayout.new()
        if is_integer(current) || current.same(TypeId.char()) || current.same(TypeId.bool()) {
            let bytes = (integer_width_on(current, types.pointer_bits) / 8u32) as u64
            result.size = max_u64(1u64, bytes)
            result.alignment = result.size
            return present(result)
        }
        if is_floating(current) {
            result.size = if current.same(TypeId.f32()) { 4u64 } else { 8u64 }
            result.alignment = result.size
            return present(result)
        }
        if current.same(TypeId.unit()) || current.same(TypeId.never()) { return present(result) }
        if types.is_function_pointer(current) {
            result.size = pointer_size
            result.alignment = pointer_alignment
            return present(result)
        }
        if types.is_slice(current) {
            let present(element) = self.visit(types.slice(current).element) else { return none }
            result.alignment = element.alignment
            return present(result)
        }
        if types.is_erased(current) { return present(result) }
        if types.is_view(current) || types.is_pointer(current) {
            let metadata = types.pointer_metadata(types.view(current).payload)
            if metadata_is(metadata, PointerMetadata.Dependent) { return none }
            result.size = if metadata_is(metadata, PointerMetadata.ElementCount) { pointer_size * 2u64 }
                else if metadata_is(metadata, PointerMetadata.Witness) { pointer_size * 3u64 } else { pointer_size }
            result.alignment = pointer_alignment
            if metadata_is(metadata, PointerMetadata.ElementCount) {
                result.fields.push(0u64)
                { let copied = pointer_size; result.fields.push(copied) }
            } else if metadata_is(metadata, PointerMetadata.Witness) {
                result.fields.push(0u64)
                { let copied = pointer_size; result.fields.push(copied) }
                { let copied = pointer_size * 2u64; result.fields.push(copied) }
            }
            return present(result)
        }
        if !types.is_product(current) { return none }
        for seen in self.active.as_slice() { if seen.same(current) { return none } }
        { let copied0 = current; self.active.push(copied0) }
        let record = types.product(current)
        if let present(vector) = record.vector {
            let present(element) = self.visit(vector.element) else { return none }
            result.size = element.size * vector.lanes as u64
            result.alignment = vector.alignment as u64
            return self.complete(current, take result)
        }
        if is_kind(record.kind, AggregateKind.Enumeration) && record.variants.is_empty() {
            self.leave(current)
            result.alignment = max_u64(1u64, record.layout.alignment)
            return present(result)
        }
        if is_kind(record.kind, AggregateKind.Coroutine) {
            self.leave(current)
            let present(physical) = types.coroutine_layouts.get(current.index) else { return none }
            let (size, alignment) = *physical
            result.size = size
            result.alignment = alignment
            return present(result)
        }
        if is_kind(record.kind, AggregateKind.Opaque) {
            let hidden = self.visit(record.fields[0usize].ty)
            self.leave(current)
            let present(found) = hidden else { return none }
            var layout = found.duplicate()
            layout.fields = List<u64>()
            layout.fields.push(0u64)
            return present(layout)
        }
        if is_kind(record.kind, AggregateKind.Array) {
            if record.components.is_empty() { return none }
            let present(count) = types.array_length(current) else { return none }
            let present(element) = self.visit(record.components[0usize]) else { return none }
            let stride = align_to(element.size, element.alignment)
            if count != 0u64 && stride > U64_MAX / count { return none }
            result.size = stride * count
            result.alignment = element.alignment
            result.unaligned = count != 0u64 && element.unaligned
            // Compact arrays have no per-element field offsets.
            if !types.compact_array(current) {
                for position in 0u64..count { result.fields.push(stride * position) }
            }
            return self.complete(current, take result)
        }
        var members = List<ObjectLayout>()
        for field in record.fields.as_slice() {
            let present(layout) = self.visit(field.ty) else {
                self.leave(current)
                return none
            }
            members.push(layout.duplicate())
        }
        if is_kind(record.kind, AggregateKind.Enumeration) && !is_layout(record.layout.kind, LayoutKind.Transparent) {
            let present(tag) = self.visit(record.layout.tag) else {
                self.leave(current)
                return none
            }
            for _ in 0usize..members.len() { result.fields.push(0u64) }
            result.alignment = tag.alignment
            var payload_alignment = 1u64
            for position in 1usize..members.len() {
                payload_alignment = max_u64(payload_alignment, members[position].alignment)
            }
            result.alignment = max_u64(result.alignment, payload_alignment)
            let payload = if is_layout(record.layout.kind, LayoutKind.C) { align_to(tag.size, payload_alignment) } else { tag.size }
            result.size = tag.size
            for variant in record.variants.as_slice() {
                var size = payload
                for field in variant.fields.as_slice() {
                    let member = read members[field as usize]
                    size = align_to(size, member.alignment)
                    result.fields[field as usize] = size
                    result.unaligned = result.unaligned || member.unaligned
                    if size > U64_MAX - member.size - FIELD_SLACK {
                        self.leave(current)
                        return none
                    }
                    size += member.size
                }
                result.size = max_u64(result.size, size)
            }
            result.alignment = max_u64(result.alignment, record.layout.alignment)
            result.size = align_to(result.size, result.alignment)
            return self.complete(current, take result)
        }
        if is_layout(record.layout.kind, LayoutKind.Transparent) {
            var relevant = 0usize
            let first = if is_kind(record.kind, AggregateKind.Enumeration) { 1usize } else { 0usize }
            for position in first..members.len() {
                let member = read members[position]
                if member.size != 0u64 || member.alignment != 1u64 {
                    result = member.duplicate()
                    relevant += 1usize
                }
            }
            if relevant > 1usize {
                self.leave(current)
                return none
            }
            result.fields = List<u64>()
            for _ in 0usize..members.len() { result.fields.push(0u64) }
        } else {
            for position in 0usize..members.len() {
                let member = read members[position]
                let alignment = if record.layout.packing != 0u64 { min_u64(record.layout.packing, member.alignment) }
                    else { member.alignment }
                result.alignment = max_u64(result.alignment, alignment)
                let offset = if record.layout.union_type { 0u64 } else { align_to(result.size, alignment) }
                { let copied0 = offset; result.fields.push(copied0) }
                result.unaligned = result.unaligned || member.unaligned || offset % member.alignment != 0u64
                if offset > U64_MAX - member.size - FIELD_SLACK {
                    self.leave(current)
                    return none
                }
                result.size = max_u64(result.size, offset + member.size)
            }
            if record.layout.alignment != 0u64 {
                result.alignment = max_u64(result.alignment, record.layout.alignment)
            }
            result.size = align_to(result.size, result.alignment)
        }
        self.complete(current, take result)
    }
}

pub fn object_layout(read types: TypeStore, ty: TypeId): ObjectLayout? {
    var walk = LayoutWalk(read types, List<TypeId>(), Map<u32, ObjectLayout>())
    walk.visit(ty)
}

fn visited_before(mut visited: List<TypeId>, ty: TypeId): bool {
    for seen in visited.as_slice() { if seen.same(ty) { return true } }
    { let copied0 = ty; visited.push(copied0) }
    false
}

fn coroutine_inside(read types: TypeStore, mut visited: List<TypeId>, current: TypeId): bool {
    if !types.is_product(current) || visited_before(mut visited, current) { return false }
    let record = types.product(current)
    if is_kind(record.kind, AggregateKind.Coroutine) { return true }
    if is_kind(record.kind, AggregateKind.Array) && !record.components.is_empty() {
        return coroutine_inside(types, mut visited, record.components[0usize])
    }
    for field in record.fields.as_slice() {
        if coroutine_inside(types, mut visited, field.ty) { return true }
    }
    false
}

// True when the layout depends on a coroutine state, which the backend sizes from its body's
// frame; such layouts are unknown before code generation.
pub fn coroutine_dependent(read types: TypeStore, ty: TypeId): bool {
    var visited = List<TypeId>()
    coroutine_inside(types, mut visited, ty)
}

fn custom_inside(read types: TypeStore, mut visited: List<TypeId>, current: TypeId): bool {
    if !types.is_product(current) || visited_before(mut visited, current) { return false }
    let record = types.product(current)
    let layout = read record.layout
    if is_kind(record.kind, AggregateKind.Array) && record.fields.is_empty() { return true }
    if (is_kind(record.kind, AggregateKind.Enumeration) && !fieldless_enumeration(types, current)) ||
        !is_layout(layout.kind, LayoutKind.Native) || layout.alignment != 0u64 ||
        layout.packing != 0u64 || layout.union_type || !layout.discriminants.is_empty() { return true }
    for field in record.fields.as_slice() {
        if custom_inside(types, mut visited, field.ty) { return true }
    }
    false
}

pub fn custom_representation(read types: TypeStore, ty: TypeId): bool {
    var visited = List<TypeId>()
    custom_inside(types, mut visited, ty)
}

fn c_inside(read types: TypeStore, mut active: List<TypeId>, current: TypeId): bool {
    if is_numeric(current) || current.same(TypeId.bool()) || current.same(TypeId.char()) ||
        current.same(TypeId.unit()) || current.same(TypeId.never()) { return true }
    if types.is_product(current) && types.product(current).vector.is_present() { return true }
    if types.is_pointer(current) || types.is_view(current) {
        return metadata_is(types.pointer_metadata(types.view(current).payload), PointerMetadata.None)
    }
    for seen in active.as_slice() { if seen.same(current) { return true } }
    { let copied0 = current; active.push(copied0) }
    var result = false
    if types.is_function_pointer(current) {
        let signature = types.callable(current)
        let abi = signature.abi.as_slice()
        result = abi == b"C" || abi == b"C-unwind" || abi == b"system"
        result = c_inside(types, mut active, signature.result) && result
        for parameter in signature.parameters.as_slice() {
            let by_view = match parameter.mode { ParameterMode.Read | ParameterMode.Mut => true, _ => false }
            let ok = if by_view { types.is_sized(parameter.ty, List<TypeId>().as_slice()) } else { c_inside(types, mut active, parameter.ty) }
            result = result && ok
        }
    } else if types.is_product(current) {
        let record = types.product(current)
        result = !is_layout(record.layout.kind, LayoutKind.Native) || is_kind(record.kind, AggregateKind.Array)
        if is_kind(record.kind, AggregateKind.Array) && !record.components.is_empty() {
            result = c_inside(types, mut active, record.components[0usize]) && result
        } else {
            for field in record.fields.as_slice() {
                result = c_inside(types, mut active, field.ty) && result
            }
        }
    }
    let _ = active.pop()
    result
}

pub fn c_compatible(read types: TypeStore, ty: TypeId): bool {
    var active = List<TypeId>()
    c_inside(types, mut active, ty)
}

pub fn fieldless_enumeration(read types: TypeStore, ty: TypeId): bool {
    if !types.is_product(ty) || !is_kind(types.product(ty).kind, AggregateKind.Enumeration) { return false }
    for variant in types.product(ty).variants.as_slice() {
        if !variant.fields.is_empty() { return false }
    }
    true
}
