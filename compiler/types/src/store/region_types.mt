// Port of bootstrap/types/region_types.cpp and metadata.cpp: region erasure, region
// substitution, declared-region expansion, pointer metadata and unsizing tails.
import alloc.hash_map.Map
import alloc.vec.List
import super.regions.{ RegionBinding, RegionId }
import super.records.{ AggregateKind, BUILTIN_TYPE_COUNT, PointerMetadata, TypeBinding, TypeField, TypeId }
import super.store.{ TypeStore, product_copy }

fn contains_type(read values: [TypeId], ty: TypeId): bool {
    for value in values { if value.same(ty) { return true } }
    false
}

fn contains_region(read values: [RegionId], lifetime: RegionId): bool {
    for value in values { if value.same(lifetime) { return true } }
    false
}

fn structural_kind(kind: AggregateKind): bool {
    match kind {
        AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.NativeVector | AggregateKind.Opaque => false,
        _ => true
    }
}

fn visible_bindings(read bindings: [RegionBinding], read quantified: [RegionId]): List<RegionBinding> {
    var visible = List<RegionBinding>()
    for binding in bindings { if !contains_region(quantified, binding.parameter) { { let copied0 = binding; visible.push(copied0) } } }
    visible
}

// The memo key of one region substitution: the type, then its bindings sorted.
fn region_key(ty: TypeId, read bindings: [RegionBinding]): List<u32> {
    var pairs = List<(u32, u32)>()
    for binding in bindings { pairs.push((binding.parameter.index, binding.argument.index)) }
    for i in 1usize..pairs.len() {
        var j = i
        while j > 0usize && (pairs[j - 1usize].0 > pairs[j].0 ||
            (pairs[j - 1usize].0 == pairs[j].0 && pairs[j - 1usize].1 > pairs[j].1)) {
            let swap = pairs[j]
            pairs[j] = pairs[j - 1usize]
            pairs[j - 1usize] = swap
            j -= 1usize
        }
    }
    var key = List<u32>()
    { let copied0 = ty.index; key.push(copied0) }
    for pair in pairs.as_slice() {
        { let copied0 = pair.0; key.push(copied0) }
        { let copied0 = pair.1; key.push(copied0) }
    }
    key
}

type ErasureState {
    active: List<(TypeId, TypeId)>
    added: List<u32>
    revision: u64
}

type RegionSubstitution {
    active: List<TypeId>
    products: Map<List<u32>, u32>
}

extend TypeStore {
    pub mut fn declared_regions(ty: TypeId): TypeId {
        var known = Map<u32, u32>()
        var active = List<u32>()
        self.declared_visit(ty, mut known, mut active)
    }

    mut fn declared_visit(current: TypeId, mut known: Map<u32, u32>, mut active: List<u32>): TypeId {
        if let present(found) = known.get(current.index) { return TypeId(*found) }
        for seen in active.as_slice() { if seen == current.index { return current } }
        { let copied0 = current.index; active.push(copied0) }
        var result = current
        if self.is_view(current) {
            let payload = self.view(current).payload
            let mode = self.view(current).mode
            let lifetime = self.view(current).lifetime
            let inner = self.declared_visit(payload, mut known, mut active)
            result = self.view_type(inner, mode, lifetime)
        } else if self.is_pointer(current) {
            let payload = self.pointer(current).payload
            let mode = self.pointer(current).mode
            let inner = self.declared_visit(payload, mut known, mut active)
            result = self.pointer_type(inner, mode)
        } else if self.is_slice(current) {
            let inner = self.declared_visit(self.slice(current).element, mut known, mut active)
            result = self.slice_type(inner)
        } else if self.is_function_pointer(current) {
            var signature = self.callable(current).duplicate()
            for index in 0usize..signature.parameters.len() {
                signature.parameters[index].ty = self.declared_visit(signature.parameters[index].ty, mut known, mut active)
            }
            signature.result = self.declared_visit(signature.result, mut known, mut active)
            signature.error = self.declared_visit(signature.error, mut known, mut active)
            signature.abi_result = self.declared_visit(signature.abi_result, mut known, mut active)
            result = self.callable_type(take signature)
        } else if self.is_product(current) && !self.is_opaque(current) {
            var record = product_copy(self.product(current))
            if record.region_origin.is_unknown() && !record.region_pattern.is_unknown() {
                let pattern_arguments = super.records.copy_ids(self.product(record.region_pattern).generic_arguments.as_slice())
                let pattern_regions = super.records.copy_lifetimes(self.product(record.region_pattern).region_arguments.as_slice())
                var arguments = List<TypeBinding>()
                var index = 0usize
                while index < record.generic_arguments.len() && index < pattern_arguments.len() {
                    let argument = self.declared_visit(record.generic_arguments[index], mut known, mut active)
                    arguments.push(TypeBinding(pattern_arguments[index], argument))
                    index += 1usize
                }
                var regions = List<RegionBinding>()
                for position in 0usize..pattern_regions.len() {
                    let argument = if position < record.region_arguments.len() { record.region_arguments[position] }
                        else { RegionId.unspecified() }
                    regions.push(RegionBinding(pattern_regions[position], argument))
                }
                let expanded = self.substitute(record.region_pattern, arguments.as_slice())
                result = self.substitute_regions(expanded, regions.as_slice())
            } else if !record.region_origin.is_unknown() {
                var arguments = List<TypeId>()
                for argument in record.generic_arguments.as_slice() {
                    arguments.push(self.declared_visit(argument, mut known, mut active))
                }
                if !super.records.same_types(arguments.as_slice(), record.generic_arguments.as_slice()) {
                    result = self.regional_shell(current, super.records.copy_lifetimes(record.region_arguments.as_slice()), take arguments,
                        record.region_pattern)
                }
            } else if !record.components.is_empty() && (if let AggregateKind.Product = record.kind { false } else { true }) &&
                (if let AggregateKind.Enumeration = record.kind { false } else { true }) {
                for index in 0usize..record.components.len() {
                    record.components[index] = self.declared_visit(record.components[index], mut known, mut active)
                }
                result = if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.array_count.is_unknown() {
                    self.array_type(record.components[0usize], record.array_count)
                } else {
                    let count = record.fields.len() as u32
                    self.structural(record.kind, take record.components, count)
                }
            }
        }
        let _ = active.pop()
        { let copied0 = current.index; let copied1 = result.index; let _ = known.insert(copied0, copied1) }
        result
    }

    pub mut fn erase_regions(ty: TypeId): TypeId {
        var state = ErasureState(List<(TypeId, TypeId)>(), List<u32>(), self.region_erasure_revision)
        let result = self.erase_visit(ty, false, mut state)
        if self.fault.is_present() {
            // A failed erasure leaves no partial entries behind.
            for index in state.added.as_slice() { let _ = self.erased_regions.remove(index) }
            return result
        }
        self.region_erasure_type_count = self.entries.len()
        result
    }

    mut fn erase_visit(current: TypeId, expanding: bool, mut state: ErasureState): TypeId {
        if current.index < BUILTIN_TYPE_COUNT { return current }
        if let present(found) = self.erased_regions.get(current.index) { return TypeId(*found) }
        var found_at: usize? = none
        for index in 0usize..state.active.len() {
            if state.active[index].0.same(current) {
                found_at = present(index)
                break
            }
        }
        if let present(found) = found_at, !expanding {
            var owner: usize? = none
            for index in found..state.active.len() {
                let entry = state.active[index].0
                if self.is_product(entry) && self.product(entry).normalized_fields {
                    owner = present(index)
                    break
                }
            }
            let present(owner_index) = owner else { return self.fail(b"cyclic structural region erasure") }
            if state.active[owner_index].1.is_unknown() {
                let owner_type = state.active[owner_index].0
                let arguments = super.records.copy_ids(self.product(owner_type).generic_arguments.as_slice())
                state.active[owner_index].1 = self.regional_shell(owner_type, List<RegionId>(), take arguments)
            }
            if owner_index == found { return state.active[owner_index].1 }
            return self.erase_visit(current, true, mut state)
        }
        state.active.push((current, TypeId.unknown()))
        var result = current
        if self.is_pointer(current) {
            let payload = self.pointer(current).payload
            let mode = self.pointer(current).mode
            let inner = self.erase_visit(payload, false, mut state)
            result = self.pointer_type(inner, mode)
        } else if self.is_view(current) {
            let payload = self.view(current).payload
            let mode = self.view(current).mode
            let inner = self.erase_visit(payload, false, mut state)
            result = self.view_type(inner, mode, RegionId.unspecified())
        } else if self.is_slice(current) {
            let inner = self.erase_visit(self.slice(current).element, false, mut state)
            result = self.slice_type(inner)
        } else if self.is_function_pointer(current) {
            var descriptor = self.callable(current).duplicate()
            for index in 0usize..descriptor.parameters.len() {
                descriptor.parameters[index].ty = self.erase_visit(descriptor.parameters[index].ty, false, mut state)
            }
            descriptor.result = self.erase_visit(descriptor.result, false, mut state)
            descriptor.error = self.erase_visit(descriptor.error, false, mut state)
            descriptor.abi_result = self.erase_visit(descriptor.abi_result, false, mut state)
            descriptor.region_parameters.clear()
            descriptor.parameter_regions.clear()
            descriptor.region_requirements.clear()
            descriptor.region_universe = 0u32
            result = self.callable_type(take descriptor)
        } else if self.is_erased(current) {
            result = self.erased_bound(current, RegionId.unspecified())
        } else if self.is_product(current) {
            if self.product(current).normalized_fields {
                var fields = List<TypeField>()
                for field in self.product(current).fields.as_slice() { fields.push(field.duplicate()) }
                for index in 0usize..fields.len() { fields[index].ty = self.erase_visit(fields[index].ty, false, mut state) }
                let origin = self.erase_visit(self.product(current).region_origin, false, mut state)
                let last = state.active.len() - 1usize
                if !state.active[last].1.is_unknown() {
                    result = state.active[last].1
                    var record = product_copy(self.product(origin))
                    record.fields = take fields
                    record.region_origin = origin
                    record.region_arguments.clear()
                    record.normalized_fields = true
                    let position = self.entry_index(result)
                    self.products[position] = take record
                } else {
                    result = self.regional_product(origin, take fields, List<RegionId>(), true)
                }
            } else if !self.product(current).region_origin.is_unknown() {
                result = self.erase_visit(self.product(current).region_origin, false, mut state)
            } else if (if let AggregateKind.Opaque = self.product(current).kind { false } else { true }) {
                let kind = self.product(current).kind
                if !self.product(current).generic_origin.is_unknown() {
                    let origin = self.product(current).generic_origin
                    var arguments = super.records.copy_ids(self.product(current).generic_arguments.as_slice())
                    for index in 0usize..arguments.len() { arguments[index] = self.erase_visit(arguments[index], false, mut state) }
                    result = self.instantiate_product(origin, take arguments)
                } else if (if let AggregateKind.Product = kind { false } else { true }) && (if let AggregateKind.Enumeration = kind { false } else { true }) &&
                    (if let AggregateKind.NativeVector = kind { false } else { true }) {
                    var components = super.records.copy_ids(self.product(current).components.as_slice())
                    let count = self.product(current).array_count
                    let fields = self.product(current).fields.len() as u32
                    for index in 0usize..components.len() {
                        components[index] = self.erase_visit(components[index], false, mut state)
                    }
                    result = if (if let AggregateKind.Array = kind { true } else { false }) && !count.is_unknown() { self.array_type(components[0usize], count) }
                        else { self.structural(kind, take components, fields) }
                }
            }
        }
        let _ = state.active.pop()
        if state.revision == self.region_erasure_revision && !self.erased_regions.contains_key(current.index) {
            { let copied0 = current.index; state.added.push(copied0) }
            { let copied0 = current.index; let copied1 = result.index; let _ = self.erased_regions.insert(copied0, copied1) }
        }
        if state.revision == self.region_erasure_revision && result.index >= BUILTIN_TYPE_COUNT &&
            !self.erased_regions.contains_key(result.index) {
            { let copied0 = result.index; state.added.push(copied0) }
            { let copied0 = result.index; let copied1 = result.index; let _ = self.erased_regions.insert(copied0, copied1) }
        }
        result
    }

    pub mut fn substitute_regions(ty: TypeId, read bindings: [RegionBinding]): TypeId {
        var state = RegionSubstitution(List<TypeId>(), Map<List<u32>, u32>())
        self.region_visit(ty, bindings, mut state)
    }

    mut fn region_visit(nested: TypeId, read substitutions: [RegionBinding], mut state: RegionSubstitution): TypeId {
        if substitutions.is_empty() { return nested }
        let key = region_key(nested, substitutions)
        if let present(found) = state.products.get(key) { return TypeId(*found) }
        if contains_type(state.active.as_slice(), nested) { return nested }
        { let copied0 = nested; state.active.push(copied0) }
        var result = nested
        if self.is_projection(nested) {
            let descriptor = self.parameter(nested).duplicate()
            var arguments = List<TypeId>()
            for index in 2usize..descriptor.operands.len() {
                arguments.push(self.region_visit(descriptor.operands[index], substitutions, mut state))
            }
            var regions = List<RegionId>()
            for lifetime in descriptor.region_arguments.as_slice() { regions.push(self.regions.substitute(lifetime, substitutions)) }
            let subject = self.region_visit(descriptor.operands[0usize], substitutions, mut state)
            let interface_type = self.region_visit(descriptor.operands[1usize], substitutions, mut state)
            result = self.projection(subject, interface_type, descriptor.value as usize, arguments.as_slice(),
                descriptor.value_type, descriptor.copy_requested, descriptor.sized, take regions, descriptor.thin)
        } else if self.is_pointer(nested) {
            let payload = self.pointer(nested).payload
            let mode = self.pointer(nested).mode
            let inner = self.region_visit(payload, substitutions, mut state)
            result = self.pointer_type(inner, mode)
        } else if self.is_view(nested) {
            let payload = self.view(nested).payload
            let mode = self.view(nested).mode
            let lifetime = self.regions.substitute(self.view(nested).lifetime, substitutions)
            let inner = self.region_visit(payload, substitutions, mut state)
            result = self.view_type(inner, mode, lifetime)
        } else if self.is_slice(nested) {
            let inner = self.region_visit(self.slice(nested).element, substitutions, mut state)
            result = self.slice_type(inner)
        } else if self.is_product(nested) {
            var record = product_copy(self.product(nested))
            if structural_kind(record.kind) {
                for index in 0usize..record.components.len() {
                    record.components[index] = self.region_visit(record.components[index], substitutions, mut state)
                }
                result = if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.array_count.is_unknown() {
                    self.array_type(record.components[0usize], record.array_count)
                } else {
                    let count = record.fields.len() as u32
                    self.structural(record.kind, take record.components, count)
                }
            } else {
                var arguments_changed = false
                for index in 0usize..record.generic_arguments.len() {
                    let substituted = self.region_visit(record.generic_arguments[index], substitutions, mut state)
                    if !substituted.same(record.generic_arguments[index]) { arguments_changed = true }
                    record.generic_arguments[index] = substituted
                }
                if !record.region_pattern.is_unknown() || arguments_changed {
                    var regions_changed = false
                    for index in 0usize..record.region_arguments.len() {
                        let substituted = self.regions.substitute(record.region_arguments[index], substitutions)
                        if !substituted.same(record.region_arguments[index]) { regions_changed = true }
                        record.region_arguments[index] = substituted
                    }
                    // An unaffected type keeps its identity instead of a fresh shell.
                    if !regions_changed && !arguments_changed {
                        { let copied1 = nested.index; let _ = state.products.insert(super.records.copy_u32s(key.as_slice()), copied1) }
                        var fields_changed = false
                        for field in record.fields.as_slice() {
                            if !self.region_visit(field.ty, substitutions, mut state).same(field.ty) { fields_changed = true }
                        }
                        if !fields_changed {
                            let _ = state.active.pop()
                            return nested
                        }
                        let _ = state.products.remove(key)
                    }
                    result = self.regional_shell(nested, super.records.copy_lifetimes(record.region_arguments.as_slice()),
                        super.records.copy_ids(record.generic_arguments.as_slice()), record.region_pattern)
                    { let copied1 = result.index; let _ = state.products.insert(super.records.copy_u32s(key.as_slice()), copied1) }
                    var fields = List<TypeField>()
                    for field in record.fields.as_slice() {
                        fields.push(TypeField(field.name.as_slice().to_vec(), self.region_visit(field.ty, substitutions, mut state)))
                    }
                    self.define_product(result, take fields)
                    let _ = state.active.pop()
                    return result
                }
                var changed = false
                for index in 0usize..record.fields.len() {
                    let substituted = self.region_visit(record.fields[index].ty, substitutions, mut state)
                    if !substituted.same(record.fields[index].ty) { changed = true }
                    record.fields[index].ty = substituted
                }
                for index in 0usize..record.region_arguments.len() {
                    let substituted = self.regions.substitute(record.region_arguments[index], substitutions)
                    if !substituted.same(record.region_arguments[index]) { changed = true }
                    record.region_arguments[index] = substituted
                }
                if changed {
                    result = self.regional_product(nested, take record.fields, take record.region_arguments)
                }
            }
        } else if self.is_function_pointer(nested) {
            var descriptor = self.callable(nested).duplicate()
            let visible = visible_bindings(substitutions, descriptor.region_parameters.as_slice())
            for index in 0usize..descriptor.parameters.len() {
                descriptor.parameters[index].ty = self.region_visit(descriptor.parameters[index].ty, visible.as_slice(), mut state)
            }
            for index in 0usize..descriptor.parameter_regions.len() {
                descriptor.parameter_regions[index] = self.regions.substitute(descriptor.parameter_regions[index], visible.as_slice())
            }
            for index in 0usize..descriptor.region_requirements.len() {
                descriptor.region_requirements[index].longer =
                    self.regions.substitute(descriptor.region_requirements[index].longer, visible.as_slice())
                descriptor.region_requirements[index].shorter =
                    self.regions.substitute(descriptor.region_requirements[index].shorter, visible.as_slice())
            }
            descriptor.result = self.region_visit(descriptor.result, visible.as_slice(), mut state)
            descriptor.error = self.region_visit(descriptor.error, visible.as_slice(), mut state)
            descriptor.abi_result = self.region_visit(descriptor.abi_result, visible.as_slice(), mut state)
            result = self.callable_type(take descriptor)
        } else if self.is_erased(nested) {
            result = self.substitute_erased_regions(nested, substitutions, mut state)
        }
        let _ = state.active.pop()
        result
    }

    mut fn substitute_erased_regions(nested: TypeId, read substitutions: [RegionBinding], mut state: RegionSubstitution): TypeId {
        var descriptor = self.erased(nested).duplicate()
        let visible = visible_bindings(substitutions, descriptor.region_parameters.as_slice())
        for index in 0usize..descriptor.arguments.len() {
            descriptor.arguments[index] = self.region_visit(descriptor.arguments[index], visible.as_slice(), mut state)
        }
        for index in 0usize..descriptor.associated.len() {
            descriptor.associated[index].argument = self.region_visit(descriptor.associated[index].argument, visible.as_slice(), mut state)
        }
        for index in 0usize..descriptor.region_arguments.len() {
            descriptor.region_arguments[index] = self.regions.substitute(descriptor.region_arguments[index], visible.as_slice())
        }
        if !descriptor.bound.is_unspecified() { descriptor.bound = self.regions.substitute(descriptor.bound, visible.as_slice()) }
        for index in 0usize..descriptor.region_requirements.len() {
            descriptor.region_requirements[index].longer =
                self.regions.substitute(descriptor.region_requirements[index].longer, visible.as_slice())
            descriptor.region_requirements[index].shorter =
                self.regions.substitute(descriptor.region_requirements[index].shorter, visible.as_slice())
        }
        if descriptor.region_parameters.is_empty() {
            var universe = 0u32
            var compatible = true
            for argument in descriptor.region_arguments.as_slice() {
                let inner = self.regions.get(argument).universe
                if self.regions.ancestor(universe, inner) { universe = inner }
                else if !self.regions.ancestor(inner, universe) { compatible = false }
            }
            // Views in arguments and associated bindings also name regions.
            var visited = List<u32>()
            var pending = List<TypeId>()
            for argument in descriptor.arguments.as_slice() { { let copied0 = argument; pending.push(copied0) } }
            for binding in descriptor.associated.as_slice() { { let copied0 = binding.argument; pending.push(copied0) } }
            pending.reverse()
            while let present(value) = pending.pop() {
                var seen = false
                for index in visited.as_slice() { if index == value.index { seen = true } }
                if seen { continue }
                { let copied0 = value.index; visited.push(copied0) }
                if self.is_view(value) {
                    let inner = self.regions.get(self.view(value).lifetime).universe
                    if self.regions.ancestor(universe, inner) { universe = inner }
                    else if !self.regions.ancestor(inner, universe) { compatible = false }
                    pending.push(self.view(value).payload)
                } else if self.is_product(value) {
                    let components = super.records.copy_ids(self.product(value).components.as_slice())
                    for position in 0usize..components.len() { { let copied0 = components[components.len() - 1usize - position]; pending.push(copied0) } }
                }
            }
            if compatible { descriptor.region_universe = universe }
        }
        var owners = super.records.copy_ids(descriptor.method_owners.as_slice())
        let slots = super.records.copy_usizes(descriptor.method_slots.as_slice())
        let result = self.erased_type(take descriptor)
        if !owners.is_empty() {
            for index in 0usize..owners.len() {
                owners[index] = if owners[index].same(nested) { result } else { self.region_visit(owners[index], visible.as_slice(), mut state) }
            }
            self.set_erased_dispatch(result, take owners, slots)
        }
        result
    }

    pub fn pointer_metadata(start: TypeId): PointerMetadata {
        var visited = List<u32>()
        var ty = start
        loop {
            for seen in visited.as_slice() { if seen == ty.index { return PointerMetadata.Dependent } }
            { let copied0 = ty.index; visited.push(copied0) }
            if self.is_erased(ty) { return PointerMetadata.Witness }
            if self.is_slice(ty) { return PointerMetadata.ElementCount }
            if self.is_parameter(ty) {
                if self.parameter(ty).thin { return PointerMetadata.None }
                if !self.is_sized(ty, List<TypeId>().as_slice()) { return PointerMetadata.Dependent }
            }
            if !self.is_product(ty) || self.product(ty).fields.is_empty() { return PointerMetadata.None }
            let count = self.product(ty).fields.len()
            ty = self.product(ty).fields[count - 1usize].ty
        }
    }

    fn tail_conversion(from: TypeId, to: TypeId, erased: bool, mut active: List<(u32, u32)>): (TypeId, TypeId)? {
        for pair in active.as_slice() { if pair.0 == from.index && pair.1 == to.index { return none } }
        active.push((from.index, to.index))
        var result: (TypeId, TypeId)? = none
        if erased && self.is_erased(to) {
            result = present((from, to))
        } else if !erased && self.is_product(from) && (if let AggregateKind.Array = self.product(from).kind { true } else { false }) && self.is_slice(to) &&
            self.product(from).components[0usize].same(self.slice(to).element) {
            result = present((from, to))
        } else if self.is_product(from) && self.is_product(to) {
            let a = read self.product(from)
            let b = read self.product(to)
            let origin_a = if a.generic_origin.is_unknown() { from } else { a.generic_origin }
            let origin_b = if b.generic_origin.is_unknown() { to } else { b.generic_origin }
            let cell = match a.kind {
                AggregateKind.Cell | AggregateKind.RefCell | AggregateKind.ManualDrop | AggregateKind.UnsafeCell => true,
                _ => false
            } && super.records.same_aggregate(a.kind, b.kind)
            var valid = (origin_a.same(origin_b) || cell) && !a.fields.is_empty() && a.fields.len() == b.fields.len() &&
                a.generic_arguments.len() == b.generic_arguments.len()
            let arguments_a = super.records.copy_ids(a.generic_arguments.as_slice())
            let arguments_b = super.records.copy_ids(b.generic_arguments.as_slice())
            var fields_a = List<TypeId>()
            for field in a.fields.as_slice() { { let copied0 = field.ty; fields_a.push(copied0) } }
            var fields_b = List<TypeId>()
            for field in b.fields.as_slice() { { let copied0 = field.ty; fields_b.push(copied0) } }
            var changed = 0usize
            var position = 0usize
            while valid && position < arguments_a.len() {
                if !arguments_a[position].same(arguments_b[position]) {
                    changed += 1usize
                    valid = changed == 1usize &&
                        self.tail_conversion(arguments_a[position], arguments_b[position], erased, mut active).is_present()
                }
                position += 1usize
            }
            position = 0usize
            while valid && position + 1usize < fields_a.len() {
                valid = fields_a[position].same(fields_b[position])
                position += 1usize
            }
            if valid {
                let last = fields_a.len() - 1usize
                result = self.tail_conversion(fields_a[last], fields_b[last], erased, mut active)
            }
        }
        let _ = active.pop()
        result
    }

    pub fn unsized_array(source: TypeId, target: TypeId): TypeId? {
        var active = List<(u32, u32)>()
        let present(conversion) = self.tail_conversion(source, target, false, mut active) else { return none }
        present(conversion.0)
    }

    pub fn erased_tail(source: TypeId, target: TypeId): (TypeId, TypeId)? {
        var active = List<(u32, u32)>()
        self.tail_conversion(source, target, true, mut active)
    }
}
