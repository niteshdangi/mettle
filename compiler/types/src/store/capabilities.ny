// Port of the Copy, Unpin and thin-pointer queries at the end of bootstrap/types/type.cpp.
import alloc.vec.List
import super.records.{ AggregateKind, ParameterMode, PointerMetadata, TypeId }
import super.store.TypeStore
import super.numeric.is_numeric

fn component_copy(kind: AggregateKind): bool {
    match kind {
        AggregateKind.Optional | AggregateKind.Outcome | AggregateKind.Tuple | AggregateKind.Array | AggregateKind.Range | AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.Pin => true,
        _ => false
    }
}

extend TypeStore {
    pub fn copy_product(ty: TypeId): bool {
        let record = read self.product(ty)
        if !record.copy_requested { return false }
        if component_copy(record.kind) {
            for component in record.components.as_slice() { if !self.is_copy(component) { return false } }
            return true
        }
        let arguments = if record.generic_arguments.is_empty() { record.generic_parameters.as_slice() }
            else { record.generic_arguments.as_slice() }
        let origin = if record.generic_origin.is_unknown() { ty } else { record.generic_origin }
        let conditions = read self.product(origin)
        if !conditions.conditional_copy { return true }
        for index in conditions.copy_conditions.as_slice() {
            if index < arguments.len() && !self.is_copy(arguments[index]) { return false }
        }
        true
    }

    pub fn is_copy(ty: TypeId): bool {
        if self.is_function_pointer(ty) || self.is_pointer(ty) { return true }
        if self.is_parameter(ty) { return self.parameter(ty).copy_requested }
        if self.is_view(ty) { return (if let ParameterMode.Read = self.view(ty).mode { true } else { false }) }
        if self.is_product(ty) { return self.copy_product(ty) }
        is_numeric(ty) || ty.same(TypeId.bool()) || ty.same(TypeId.unit()) || ty.same(TypeId.never()) ||
            ty.same(TypeId.char()) || ty.same(TypeId.u8())
    }

    pub fn is_unpin(ty: TypeId): bool {
        if self.is_parameter(ty) { return self.parameter(ty).unpin }
        if self.is_slice(ty) { return self.is_unpin(self.slice(ty).element) }
        if self.is_opaque(ty) { return self.product(ty).layout.unpin == 1i64 }
        if !self.is_product(ty) { return self.contains(ty) }
        var origin = ty
        while !self.product(origin).region_origin.is_unknown() { origin = self.product(origin).region_origin }
        if !self.product(origin).generic_origin.is_unknown() { origin = self.product(origin).generic_origin }
        let arguments = if self.product(ty).generic_arguments.is_empty() { super.records.copy_ids(self.product(ty).generic_parameters.as_slice()) }
            else { super.records.copy_ids(self.product(ty).generic_arguments.as_slice()) }
        if self.product(origin).name.as_slice() == b"core::marker::PhantomData" {
            return arguments.len() == 1usize && self.is_unpin(arguments[0usize])
        }
        let unpin = self.product(origin).layout.unpin
        if unpin >= 0i64 {
            if unpin == 0i64 || self.product(origin).layout.conditional_unpin { return false }
            let conditions = super.records.copy_pairs(self.product(origin).layout.unpin_conditions.as_slice())
            for condition in conditions.as_slice() {
                let (index, requirements) = condition
                if index as usize >= arguments.len() { return false }
                let argument = arguments[index as usize]
                if (requirements & 1u32) != 0u32 && !self.is_copy(argument) { return false }
                if (requirements & 2u32) != 0u32 && !self.is_sized(argument, List<TypeId>().as_slice()) { return false }
                if (requirements & 4u32) != 0u32 && !self.is_unpin(argument) { return false }
            }
            return true
        }
        let kind = self.product(ty).kind
        if (if let AggregateKind.PhantomPinned = kind { true } else { false }) || (if let AggregateKind.Coroutine = kind { true } else { false }) { return false }
        if (if let AggregateKind.Array = kind { true } else { false }) && !self.product(ty).components.is_empty() {
            return self.is_unpin(self.product(ty).components[0usize])
        }
        var fields = List<TypeId>()
        for field in self.product(ty).fields.as_slice() { { let copied0 = field.ty; fields.push(copied0) } }
        for field in fields.as_slice() { if !self.is_unpin(field) { return false } }
        true
    }

    pub mut fn constrain_unpin(ty: TypeId) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.parameters[position].unpin = true
    }

    pub fn is_thin(ty: TypeId): bool { self.contains(ty) && (if let PointerMetadata.None = self.pointer_metadata(ty) { true } else { false }) }
}
