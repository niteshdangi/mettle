// Port of bootstrap/types/callables.cpp and erasure.cpp: function pointer, closure, erased
// (`any`) and opaque types.
import alloc.vec.List
import super.regions.{ RegionBinding, RegionId, RegionRequirement }
import super.records.{ AggregateKind, BUILTIN_TYPE_COUNT, CallableType, ErasedType, ParameterMode, TypeBinding, TypeField,
    TypeId, same_regions, same_types }
import super.store.{ Entry, EntryKind, TypeStore }

fn same_requirements(read left: [RegionRequirement], read right: [RegionRequirement]): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() { if !left[index].same(right[index]) { return false } }
    true
}

fn same_texts(read left: List<List<u8>>, read right: List<List<u8>>): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() { if left[index].as_slice() != right[index].as_slice() { return false } }
    true
}

fn same_sources(read left: [usize], read right: [usize]): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() { if left[index] != right[index] { return false } }
    true
}

fn same_signature(read a: CallableType, read b: CallableType): bool {
    if a.variadic != b.variadic || !same_texts(a.target_features, b.target_features) { return false }
    if a.parameters.len() != b.parameters.len() || !a.result.same(b.result) || !a.abi_result.same(b.abi_result) ||
        a.environment_mode.ordinal() != b.environment_mode.ordinal() || !a.error.same(b.error) ||
        a.mode.ordinal() != b.mode.ordinal() || a.unsafe_call != b.unsafe_call || a.abi.as_slice() != b.abi.as_slice() ||
        !same_sources(a.result_sources.as_slice(), b.result_sources.as_slice()) ||
        a.result_from_environment != b.result_from_environment || a.regions.len() != b.regions.len() ||
        !same_regions(a.region_parameters.as_slice(), b.region_parameters.as_slice()) ||
        !same_regions(a.parameter_regions.as_slice(), b.parameter_regions.as_slice()) ||
        a.region_universe != b.region_universe ||
        !same_requirements(a.region_requirements.as_slice(), b.region_requirements.as_slice()) { return false }
    for index in 0usize..a.parameters.len() {
        if !a.parameters[index].ty.same(b.parameters[index].ty) ||
            a.parameters[index].mode.ordinal() != b.parameters[index].mode.ordinal() { return false }
    }
    true
}

// Sorted-set inclusion of the seed's std::includes over sorted feature lists.
fn includes_features(read target: List<List<u8>>, read source: List<List<u8>>): bool {
    for feature in source.as_slice() {
        var found = false
        for candidate in target.as_slice() { if candidate.as_slice() == feature.as_slice() { found = true } }
        if !found { return false }
    }
    true
}

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { { let copied0 = byte; out.push(copied0) } } }

fn hash_step(hash: u64, value: u64): u64 { (hash ^ value).wrapping_mul(1099511628211u64) }

extend TypeStore {
    pub fn callable_key(index: usize): List<u32> { self.callable_key_of(self.callables[index]) }

    pub fn callable_key_of(read descriptor: CallableType): List<u32> {
        var key = List<u32>()
        { let copied0 = descriptor.region_universe; key.push(copied0) }
        key.push(descriptor.region_parameters.len() as u32)
        for lifetime in descriptor.region_parameters.as_slice() { { let copied0 = lifetime.index; key.push(copied0) } }
        key.push(descriptor.parameter_regions.len() as u32)
        for lifetime in descriptor.parameter_regions.as_slice() { { let copied0 = lifetime.index; key.push(copied0) } }
        key.push(descriptor.region_requirements.len() as u32)
        for requirement in descriptor.region_requirements.as_slice() {
            { let copied0 = requirement.longer.index; key.push(copied0) }
            { let copied0 = requirement.shorter.index; key.push(copied0) }
        }
        { let copied0 = descriptor.result.index; key.push(copied0) }
        { let copied0 = descriptor.error.index; key.push(copied0) }
        for parameter in descriptor.parameters.as_slice() { { let copied0 = parameter.ty.index; key.push(copied0) } }
        key
    }

    pub mut fn callable_type(take descriptor_input: CallableType): TypeId {
        var descriptor = take descriptor_input
        self.sync_lookup()
        let key = self.callable_key_of(descriptor)
        if let present(candidates) = self.lookup.callables.get(key) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Callable = entry.kind { true } else { false }) && same_signature(self.callables[entry.index], descriptor) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        let result = self.next_type_id()
        descriptor.environment = TypeId.unknown()
        descriptor.function = -1i64
        var name = List<u8>()
        match descriptor.mode {
            ParameterMode.Mut => append(mut name, b"mut fn("),
            ParameterMode.Take => append(mut name, b"take fn("),
            _ => append(mut name, b"fn(")
        }
        for index in 0usize..descriptor.parameters.len() {
            if index != 0usize { append(mut name, b", ") }
            match descriptor.parameters[index].mode {
                ParameterMode.Read => append(mut name, b"read "),
                ParameterMode.Mut => append(mut name, b"mut "),
                ParameterMode.Take => append(mut name, b"take "),
                ParameterMode.Value => {}
            }
            append(mut name, self.name(descriptor.parameters[index].ty).as_slice())
        }
        if descriptor.variadic { if descriptor.parameters.is_empty() { append(mut name, b"...") } else { append(mut name, b", ...") } }
        append(mut name, b"): ")
        append(mut name, self.name(descriptor.result).as_slice())
        if !descriptor.error.is_unknown() {
            append(mut name, b" throws ")
            append(mut name, self.name(descriptor.error).as_slice())
        }
        if !descriptor.abi.is_empty() {
            var prefixed = b"extern \"".to_vec()
            append(mut prefixed, descriptor.abi.as_slice())
            append(mut prefixed, b"\" ")
            append(mut prefixed, name.as_slice())
            name = take prefixed
        }
        if descriptor.unsafe_call {
            var prefixed = b"unsafe ".to_vec()
            append(mut prefixed, name.as_slice())
            name = take prefixed
        }
        descriptor.name = take name
        self.entries.push(Entry(EntryKind.Callable, self.callables.len()))
        self.callables.push(take descriptor)
        result
    }

    pub mut fn closure_type(take name_input: List<u8>, take captures: List<TypeField>, take descriptor_input: CallableType): TypeId {
        var name = take name_input
        var descriptor = take descriptor_input
        var copyable = (if let ParameterMode.Take = descriptor.mode { false } else { true })
        for held in captures.as_slice() { copyable = copyable && self.is_copy(held.ty) }
        let result = self.declare_product(take name, copyable)
        self.define_product(result, take captures)
        let position = self.entry_index(result)
        self.products[position].callable = self.callables.len() as i64
        descriptor.environment = result
        descriptor.name = self.products[position].name.as_slice().to_vec()
        self.callables.push(take descriptor)
        result
    }

    pub mut fn define_closure(ty: TypeId, take captures: List<TypeField>, take descriptor_input: CallableType) {
        var descriptor = take descriptor_input
        if !self.is_product(ty) || self.product(ty).callable < 0i64 { panic("closure definition requires a closure type") }
        self.invalidate_region_erasure(ty)
        descriptor.environment = ty
        descriptor.name = self.product(ty).name.as_slice().to_vec()
        var copyable = (if let ParameterMode.Take = descriptor.mode { false } else { true })
        for held in captures.as_slice() { copyable = copyable && self.is_copy(held.ty) }
        let position = self.entry_index(ty)
        self.products[position].fields = take captures
        self.products[position].copy_requested = copyable
        let callable = self.products[position].callable as usize
        self.callables[callable] = take descriptor
    }

    pub mut fn set_coroutine_interior(closure: TypeId, take held: List<TypeId>) {
        let _ = self.coroutine_interiors.remove(closure.index)
        { let copied0 = closure.index; let _ = self.coroutine_interiors.insert(copied0, take held) }
    }

    pub mut fn coroutine_interior(closure: TypeId): List<TypeId> {
        var current = closure
        while self.is_product(current) && !self.product(current).region_origin.is_unknown() {
            current = self.product(current).region_origin
        }
        if !self.is_product(current) { return List<TypeId>() }
        var bindings = List<TypeBinding>()
        let origin = self.product(current).generic_origin
        if !origin.is_unknown() {
            let parameters = super.records.copy_ids(self.product(origin).generic_parameters.as_slice())
            let arguments = super.records.copy_ids(self.product(current).generic_arguments.as_slice())
            var index = 0usize
            while index < parameters.len() && index < arguments.len() {
                bindings.push(TypeBinding(parameters[index], arguments[index]))
                index += 1usize
            }
            current = origin
        }
        var held = List<TypeId>()
        if let present(interior) = self.coroutine_interiors.get(current.index) { held = super.records.copy_ids(interior.as_slice()) }
        if !bindings.is_empty() {
            for index in 0usize..held.len() { held[index] = self.substitute(held[index], bindings.as_slice()) }
        }
        held
    }

    pub fn is_function_pointer(ty: TypeId): bool {
        ty.index >= BUILTIN_TYPE_COUNT && self.contains(ty) && (if let EntryKind.Callable = self.entry_kind(ty) { true } else { false })
    }

    pub fn is_callable(ty: TypeId): bool {
        self.is_function_pointer(ty) || (self.is_parameter(ty) && !self.parameter(ty).callable_constraint.is_unknown()) ||
            (self.is_product(ty) && self.product(ty).callable >= 0i64)
    }

    pub fn callable(ty: TypeId): read CallableType from self {
        if self.is_parameter(ty) { return self.callable(self.parameter(ty).callable_constraint) }
        if self.is_product(ty) { return read self.callables[self.product(ty).callable as usize] }
        read self.callables[self.entry_index(ty)]
    }

    pub fn satisfies_callable(actual: TypeId, contract: TypeId): bool {
        if !self.is_callable(actual) || !self.is_function_pointer(contract) { return false }
        let source = read self.callable(actual)
        let target = read self.callable(contract)
        if source.variadic != target.variadic { return false }
        if (source.unsafe_call && !target.unsafe_call) || source.abi.as_slice() != target.abi.as_slice() { return false }
        if !includes_features(target.target_features, source.target_features) { return false }
        if !source.result.same(target.result) || !source.error.same(target.error) ||
            !same_sources(source.result_sources.as_slice(), target.result_sources.as_slice()) ||
            source.result_from_environment != target.result_from_environment ||
            source.parameters.len() != target.parameters.len() { return false }
        if ((if let ParameterMode.Take = source.mode { true } else { false }) && (if let ParameterMode.Take = target.mode { false } else { true })) ||
            ((if let ParameterMode.Mut = source.mode { true } else { false }) && (if let ParameterMode.Read = target.mode { true } else { false })) { return false }
        for index in 0usize..source.parameters.len() {
            if !source.parameters[index].ty.same(target.parameters[index].ty) ||
                source.parameters[index].mode.ordinal() != target.parameters[index].mode.ordinal() { return false }
        }
        true
    }

    pub mut fn constrain_callable_parameter(ty: TypeId, contract: TypeId, take local_parameters: List<usize>): bool {
        if !self.is_parameter(ty) || !self.is_function_pointer(contract) { return false }
        let prior = self.parameter(ty).callable_constraint
        // Bounds written twice differ in the identities of their quantified regions.
        if !prior.is_unknown() && self.is_function_pointer(prior) &&
            self.callable(prior).region_parameters.len() == self.callable(contract).region_parameters.len() &&
            !self.callable(prior).region_parameters.is_empty() {
            var renamed = self.callable(contract).duplicate()
            let prior_regions = super.records.copy_lifetimes(self.callable(prior).region_parameters.as_slice())
            var bindings = List<RegionBinding>()
            for index in 0usize..renamed.region_parameters.len() {
                bindings.push(RegionBinding(renamed.region_parameters[index], prior_regions[index]))
            }
            for index in 0usize..renamed.parameters.len() {
                renamed.parameters[index].ty = self.substitute_regions(renamed.parameters[index].ty, bindings.as_slice())
            }
            renamed.result = self.substitute_regions(renamed.result, bindings.as_slice())
            renamed.error = self.substitute_regions(renamed.error, bindings.as_slice())
            renamed.region_parameters = take prior_regions
            let renamed_type = self.callable_type(take renamed)
            if self.satisfies_callable(prior, renamed_type) { return true }
        }
        if !prior.is_unknown() && !self.satisfies_callable(prior, contract) && !self.satisfies_callable(contract, prior) {
            return false
        }
        if prior.is_unknown() || self.satisfies_callable(contract, prior) {
            let erased = self.erase_regions(contract)
            self.invalidate_region_erasure(ty)
            let position = self.entry_index(ty)
            self.parameters[position].callable_constraint = contract
            self.parameters[position].erased_callable_constraint = erased
            self.parameters[position].callable_local_parameters = take local_parameters
        }
        true
    }

    pub fn erased_key(index: usize): (u32, u64) { self.erased_key_of(self.erased_types[index]) }

    pub fn erased_key_of(read descriptor: ErasedType): (u32, u64) {
        var hash = 14695981039346656037u64
        hash = hash_step(hash, descriptor.region_universe as u64)
        hash = hash_step(hash, descriptor.bound.index as u64)
        hash = hash_step(hash, descriptor.arguments.len() as u64)
        for argument in descriptor.arguments.as_slice() { hash = hash_step(hash, argument.index as u64) }
        hash = hash_step(hash, descriptor.associated.len() as u64)
        for binding in descriptor.associated.as_slice() {
            hash = hash_step(hash, binding.parameter.index as u64)
            hash = hash_step(hash, binding.argument.index as u64)
        }
        hash = hash_step(hash, descriptor.region_arguments.len() as u64)
        for lifetime in descriptor.region_arguments.as_slice() { hash = hash_step(hash, lifetime.index as u64) }
        hash = hash_step(hash, descriptor.region_parameters.len() as u64)
        for lifetime in descriptor.region_parameters.as_slice() { hash = hash_step(hash, lifetime.index as u64) }
        hash = hash_step(hash, descriptor.region_requirements.len() as u64)
        for requirement in descriptor.region_requirements.as_slice() {
            hash = hash_step(hash, requirement.longer.index as u64)
            hash = hash_step(hash, requirement.shorter.index as u64)
        }
        (descriptor.declaration, hash | 1u64)
    }

    pub mut fn erased_type(take descriptor_input: ErasedType): TypeId {
        var descriptor = take descriptor_input
        // Stable insertion sort of the associated bindings by parameter.
        for i in 1usize..descriptor.associated.len() {
            var j = i
            while j > 0usize && descriptor.associated[j - 1usize].parameter.index > descriptor.associated[j].parameter.index {
                let swap = descriptor.associated[j]
                descriptor.associated[j] = descriptor.associated[j - 1usize]
                descriptor.associated[j - 1usize] = swap
                j -= 1usize
            }
        }
        self.sync_lookup()
        let key = self.erased_key_of(descriptor)
        if let present(candidates) = self.lookup.erased.get(key) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Erased = entry.kind { false } else { true }) { continue }
                let prior = read self.erased_types[entry.index]
                if prior.declaration != descriptor.declaration ||
                    !same_types(prior.arguments.as_slice(), descriptor.arguments.as_slice()) ||
                    !same_regions(prior.region_arguments.as_slice(), descriptor.region_arguments.as_slice()) ||
                    !same_regions(prior.region_parameters.as_slice(), descriptor.region_parameters.as_slice()) ||
                    prior.region_universe != descriptor.region_universe ||
                    !same_requirements(prior.region_requirements.as_slice(), descriptor.region_requirements.as_slice()) ||
                    !prior.bound.same(descriptor.bound) || prior.associated.len() != descriptor.associated.len() { continue }
                var equal = true
                for binding in 0usize..prior.associated.len() {
                    if !prior.associated[binding].parameter.same(descriptor.associated[binding].parameter) ||
                        !prior.associated[binding].argument.same(descriptor.associated[binding].argument) { equal = false }
                }
                if equal { return TypeId(BUILTIN_TYPE_COUNT + index) }
            }
        }
        let result = self.next_type_id()
        self.entries.push(Entry(EntryKind.Erased, self.erased_types.len()))
        self.erased_types.push(take descriptor)
        result
    }

    pub mut fn erased_bound(ty: TypeId, bound: RegionId): TypeId {
        if self.erased(ty).bound.same(bound) { return ty }
        var descriptor = self.erased(ty).duplicate()
        descriptor.bound = bound
        self.erased_type(take descriptor)
    }

    pub mut fn set_erased_methods(ty: TypeId, take methods_input: List<CallableType>) {
        var methods = take methods_input
        self.invalidate_region_erasure(ty)
        var pointers = List<TypeId>()
        for method in methods.as_slice() {
            pointers.push(if method.result.is_unknown() { TypeId.unknown() } else { self.callable_type(method.duplicate()) })
        }
        let position = self.entry_index(ty)
        self.erased_types[position].methods = take methods
        self.erased_types[position].method_types = take pointers
    }

    pub mut fn set_erased_dispatch(ty: TypeId, take owners: List<TypeId>, take slots: List<usize>) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.erased_types[position].method_owners = take owners
        self.erased_types[position].method_slots = take slots
    }

    pub mut fn set_erased_parents(ty: TypeId, take parents: List<TypeId>) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.erased_types[position].parent_interfaces = take parents
    }

    pub fn erased(ty: TypeId): read ErasedType from self { read self.erased_types[self.entry_index(ty)] }

    pub mut fn opaque_type(take name: List<u8>, hidden: TypeId, take bounds: List<TypeId>, copy_requested: bool): TypeId {
        let result = self.declare_product(take name, copy_requested)
        var fields = List<TypeField>()
        fields.push(TypeField.named(b"<hidden>", hidden))
        self.define_product(result, take fields)
        let position = self.entry_index(result)
        self.products[position].kind = AggregateKind.Opaque
        self.products[position].opaque_bounds = take bounds
        result
    }

    pub fn is_opaque(ty: TypeId): bool { self.is_product(ty) && (if let AggregateKind.Opaque = self.product(ty).kind { true } else { false }) }

    pub mut fn set_opaque_bounds(ty: TypeId, take bounds: List<TypeId>) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].opaque_bounds = take bounds
    }
}
