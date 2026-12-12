// Port of bootstrap/types/parameters.cpp: generic parameters, scalar constants, constant
// expressions, projections, instantiation and substitution.
import alloc.hash_map.Map
import alloc.vec.List
import super.regions.RegionId
import super.records.{ AggregateKind, BUILTIN_TYPE_COUNT, CallableType, NumericLiteral, ProductType, TypeBinding, TypeField,
    TypeId, TypeParameter, TypeParameterKind, same_regions, same_types }
import super.store.{ Entry, EntryKind, TypeStore, push_index, push_scalar_index, product_copy, type_ids }
import super.numeric.{ integer_width_on, is_integer }
import super.integer.{ evaluate_integer_constant, evaluate_integer_constant_on, integer_literal, integer_literal_fits,
    integer_literal_name }

pub const EXPANDED_ARRAY_LIMIT: u64 = 64u64
pub const EXPANDED_ARRAY_TOTAL: u64 = 1024u64
pub const DROPPABLE_ARRAY_ELEMENTS: u64 = 65536u64

fn literal_magnitude_zero(read value: NumericLiteral): bool { value.low == 0u64 && value.high == 0u64 }

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { { let copied0 = byte; out.push(copied0) } } }

fn decimal(value: u64): List<u8> { integer_literal_name(NumericLiteral.integer(value as i64)) }

fn contains_type(read values: [TypeId], ty: TypeId): bool {
    for value in values { if value.same(ty) { return true } }
    false
}

extend TypeStore {
    pub fn array_count_value(count: TypeId): u64? {
        let present(value) = self.scalar_constant_value(count) else { return none }
        if value.negative || value.high != 0u64 { return none }
        present(value.low)
    }

    pub mut fn declare_parameter(take name: List<u8>, copy_requested: bool, sized: bool = true): TypeId {
        let id = self.next_type_id()
        self.entries.push(Entry(EntryKind.Parameter, self.parameters.len()))
        var record = TypeParameter.new(take name)
        record.copy_requested = copy_requested
        record.sized = sized
        self.parameters.push(take record)
        id
    }

    pub fn next_type_id(): TypeId {
        if self.entries.len() >= (4294967295u32 - BUILTIN_TYPE_COUNT) as usize { panic("type identity limit exceeded") }
        TypeId(BUILTIN_TYPE_COUNT + self.entries.len() as u32)
    }

    pub mut fn declare_const_parameter(take name: List<u8>, value_type: TypeId): TypeId {
        let result = self.declare_parameter(take name, false)
        let last = self.parameters.len() - 1usize
        self.parameters[last].kind = TypeParameterKind.Constant
        self.parameters[last].value_type = value_type
        result
    }

    pub mut fn set_constant_parameter_type(ty: TypeId, value_type: TypeId) {
        if !self.is_constant(ty) || (if let TypeParameterKind.Constant = self.parameter(ty).kind { false } else { true }) {
            panic("constant type update requires a const parameter")
        }
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.parameters[position].value_type = value_type
    }

    pub mut fn constant(value_type: TypeId, value: i64): TypeId { self.constant_literal(value_type, integer_literal(value)) }

    pub mut fn constant_literal(value_type: TypeId, take value_input: NumericLiteral): TypeId {
        var value = take value_input
        if literal_magnitude_zero(value) { value.negative = false }
        if !integer_literal_fits(value, value_type) { return self.fail(b"required scalar constant is outside its type range") }
        self.sync_lookup()
        if let present(candidates) = self.lookup.constants.get((value_type.index, value.low, value.high)) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Parameter = entry.kind { false } else { true }) { continue }
                let record = read self.parameters[entry.index]
                if (if let TypeParameterKind.Value = record.kind { true } else { false }) && record.value_type.same(value_type) && record.numeric.same(value) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        let result = self.declare_parameter(integer_literal_name(value), false)
        let last = self.parameters.len() - 1usize
        self.parameters[last].kind = TypeParameterKind.Value
        self.parameters[last].value_type = value_type
        self.parameters[last].numeric = take value
        result
    }

    pub mut fn constant_expression(read operation_text: [u8], take operands_input: List<TypeId>): TypeId {
    let operation = read operation_text[..]
        var operands = take operands_input
        if operands.len() != 2usize { return self.fail(b"constant expression requires two operands") }
        let operand_type = self.parameter(operands[0usize]).value_type
        let shift = operation == b"<<" || operation == b">>"
        let right_type = self.parameter(operands[1usize]).value_type
        if (shift && (!is_integer(operand_type) || !is_integer(right_type))) || (!shift && !operand_type.same(right_type)) {
            return self.fail(b"constant operands have different types")
        }
        let comparison = operation == b"==" || operation == b"!=" || operation == b"<" || operation == b"<=" ||
            operation == b">" || operation == b">="
        let logical = operation == b"&&" || operation == b"||"
        let boolean_bits = operation == b"&" || operation == b"|" || operation == b"^"
        if (operand_type.same(TypeId.bool()) && !comparison && !logical && !boolean_bits) ||
            (operand_type.same(TypeId.char()) && !comparison) {
            return self.fail(b"constant arithmetic requires integer operands")
        }
        if !operand_type.same(TypeId.bool()) && logical { return self.fail(b"constant logical operation requires bool operands") }
        let left = self.scalar_constant_value(operands[0usize])
        let right = self.scalar_constant_value(operands[1usize])
        if let present(divisor) = right {
            if (operation == b"/" || operation == b"%") && literal_magnitude_zero(divisor) {
                return self.fail(b"division by zero in constant expression")
            }
            if shift && (divisor.negative || divisor.high != 0u64 ||
                divisor.low >= integer_width_on(operand_type, self.pointer_bits) as u64) {
                return self.fail(b"invalid shift in constant expression")
            }
        }
        if let present(a) = left, let present(b) = right {
            let evaluated = match take capture evaluate_integer_constant_on(operation, operand_type, a, b, self.pointer_bits) {
                success(value) => value,
                failure(error) => { return self.fail(error.message) }
            }
            return self.constant_literal(if comparison || logical { TypeId.bool() } else { operand_type }, take evaluated)
        }
        self.sync_lookup()
        let key = type_ids(operands.as_slice())
        if let present(candidates) = self.lookup.operands.get(key) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Parameter = entry.kind { false } else { true }) { continue }
                let record = read self.parameters[entry.index]
                if (if let TypeParameterKind.Expression = record.kind { true } else { false }) && record.operation.as_slice() == operation &&
                    same_types(record.operands.as_slice(), operands.as_slice()) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        var display = List<u8>()
        append(mut display, b"(")
        append(mut display, self.name(operands[0usize]).as_slice())
        append(mut display, operation)
        append(mut display, self.name(operands[1usize]).as_slice())
        append(mut display, b")")
        let result = self.declare_parameter(take display, false)
        let last = self.parameters.len() - 1usize
        self.parameters[last].kind = TypeParameterKind.Expression
        self.parameters[last].value_type = if comparison || logical { TypeId.bool() } else { operand_type }
        self.parameters[last].operation = operation.to_vec()
        self.parameters[last].operands = take operands
        result
    }

    fn parameter_entry(ty: TypeId): bool {
        ty.index >= BUILTIN_TYPE_COUNT && self.contains(ty) && (if let EntryKind.Parameter = self.entry_kind(ty) { true } else { false })
    }

    pub fn is_parameter(ty: TypeId): bool {
        if !self.parameter_entry(ty) { return false }
        let record = read self.parameter(ty)
        (if let TypeParameterKind.Type = record.kind { true } else { false }) || ((if let TypeParameterKind.Projection = record.kind { true } else { false }) && record.value_type.is_unknown())
    }

    pub fn is_constant(ty: TypeId): bool {
        if !self.parameter_entry(ty) { return false }
        let record = read self.parameter(ty)
        (if let TypeParameterKind.Type = record.kind { false } else { true }) &&
            ((if let TypeParameterKind.Projection = record.kind { false } else { true }) || !record.value_type.is_unknown())
    }

    pub fn is_const_parameter(ty: TypeId): bool {
        self.parameter_entry(ty) && (if let TypeParameterKind.Constant = self.parameter(ty).kind { true } else { false })
    }

    pub fn is_projection(ty: TypeId): bool {
        self.parameter_entry(ty) && (if let TypeParameterKind.Projection = self.parameter(ty).kind { true } else { false })
    }

    pub mut fn projection(subject: TypeId, interface_type: TypeId, associated: usize, read arguments: [TypeId],
        value_type: TypeId, copy_requested: bool, sized: bool, take regions: List<RegionId>, thin: bool = false): TypeId {
        var operands = List<TypeId>()
        { let copied0 = subject; operands.push(copied0) }
        { let copied0 = interface_type; operands.push(copied0) }
        for argument in arguments { { let copied0 = argument; operands.push(copied0) } }
        self.sync_lookup()
        let key = type_ids(operands.as_slice())
        if let present(candidates) = self.lookup.operands.get(key) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Parameter = entry.kind { false } else { true }) { continue }
                let record = read self.parameters[entry.index]
                if (if let TypeParameterKind.Projection = record.kind { true } else { false }) && same_types(record.operands.as_slice(), operands.as_slice()) &&
                    record.value == associated as i64 && record.value_type.same(value_type) &&
                    record.copy_requested == copy_requested && record.sized == sized && record.thin == thin &&
                    same_regions(record.region_arguments.as_slice(), regions.as_slice()) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        var display = self.name(subject).as_slice().to_vec()
        append(mut display, b"::<associated.")
        append(mut display, decimal(associated as u64).as_slice())
        append(mut display, b">")
        let result = self.declare_parameter(take display, copy_requested, sized)
        let last = self.parameters.len() - 1usize
        self.parameters[last].kind = TypeParameterKind.Projection
        self.parameters[last].value_type = value_type
        self.parameters[last].value = associated as i64
        self.parameters[last].operands = take operands
        self.parameters[last].region_arguments = take regions
        self.parameters[last].thin = thin
        result
    }

    pub fn parameter(ty: TypeId): read TypeParameter from self {
        if !self.parameter_entry(ty) { panic("type is not a parameter or constant") }
        read self.parameters[self.entry_index(ty)]
    }

    pub mut fn constrain_parameter(ty: TypeId, copy_requested: bool, sized: bool) {
        if !self.is_parameter(ty) { panic("capability constraint requires a type parameter") }
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.parameters[position].copy_requested = self.parameters[position].copy_requested || copy_requested
        self.parameters[position].sized = self.parameters[position].sized || sized
    }

    pub mut fn constrain_thin(ty: TypeId) {
        if !self.is_parameter(ty) || (if let TypeParameterKind.Type = self.parameter(ty).kind { false } else { true }) {
            panic("thin constraint requires a type parameter")
        }
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.parameters[position].thin = true
    }

    pub fn constant_value(ty: TypeId): i64? {
        let present(scalar) = self.scalar_constant_value(ty) else { return none }
        if scalar.high != 0u64 { return none }
        let low = scalar.low
        if !scalar.negative && low <= 9223372036854775807u64 { return present(low as i64) }
        if scalar.negative && low <= 9223372036854775808u64 {
            if low == 9223372036854775808u64 { return present(-9223372036854775807i64 - 1i64) }
            return present(0i64 - low as i64)
        }
        none
    }

    pub fn scalar_constant_value(ty: TypeId): NumericLiteral? {
        if self.is_constant(ty) && (if let TypeParameterKind.Value = self.parameter(ty).kind { true } else { false }) {
            return present(self.parameter(ty).numeric.duplicate())
        }
        none
    }

    pub fn is_sized(ty: TypeId, read assumptions: [TypeId]): bool {
        var active = List<u32>()
        var known = Map<u32, bool>()
        self.sized_visit(ty, assumptions, mut active, mut known)
    }

    fn sized_visit(current: TypeId, read assumptions: [TypeId], mut active: List<u32>, mut known: Map<u32, bool>): bool {
        if self.is_slice(current) || self.is_erased(current) { return false }
        if self.is_parameter(current) { return self.parameter(current).sized || contains_type(assumptions, current) }
        if !self.is_product(current) { return self.contains(current) }
        if let present(found) = known.get(current.index) { return *found }
        let record = read self.product(current)
        if (if let AggregateKind.Opaque = record.kind { true } else { false }) && record.fields.len() == 1usize && record.fields[0usize].ty.is_unknown() {
            return true
        }
        for seen in active.as_slice() { if seen == current.index { return false } }
        { let copied0 = current.index; active.push(copied0) }
        var children = List<TypeId>()
        if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.components.is_empty() {
            { let copied0 = record.components[0usize]; children.push(copied0) }
        } else {
            for field in record.fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
        }
        var sized = true
        for child in children.as_slice() {
            if !self.sized_visit(child, assumptions, mut active, mut known) { sized = false }
        }
        let _ = active.pop()
        { let copied0 = current.index; let copied1 = sized; let _ = known.insert(copied0, copied1) }
        sized
    }

    pub fn is_symbolic(ty: TypeId): bool {
        var visited = List<u32>()
        self.symbolic_visit(ty, mut visited)
    }

    fn symbolic_visit(current: TypeId, mut visited: List<u32>): bool {
        for seen in visited.as_slice() { if seen == current.index { return false } }
        { let copied0 = current.index; visited.push(copied0) }
        if self.is_parameter(current) { return true }
        if self.is_constant(current) { return (if let TypeParameterKind.Value = self.parameter(current).kind { false } else { true }) }
        if self.is_view(current) || self.is_pointer(current) { return self.symbolic_visit(self.view(current).payload, mut visited) }
        if self.is_slice(current) { return self.symbolic_visit(self.slice(current).element, mut visited) }
        var children = List<TypeId>()
        if self.is_erased(current) {
            for argument in self.erased(current).arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
            for binding in self.erased(current).associated.as_slice() { { let copied0 = binding.argument; children.push(copied0) } }
        } else if self.is_function_pointer(current) {
            let descriptor = read self.callable(current)
            for parameter in descriptor.parameters.as_slice() { { let copied0 = parameter.ty; children.push(copied0) } }
            { let copied0 = descriptor.result; children.push(copied0) }
            { let copied0 = descriptor.error; children.push(copied0) }
        } else if self.is_product(current) {
            let record = read self.product(current)
            if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.components.is_empty() { { let copied0 = record.components[0usize]; children.push(copied0) } }
            for argument in record.generic_arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
            if !record.array_count.is_unknown() { { let copied0 = record.array_count; children.push(copied0) } }
            for bound in record.opaque_bounds.as_slice() { { let copied0 = bound; children.push(copied0) } }
            for field in record.fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
        }
        for child in children.as_slice() { if self.symbolic_visit(child, mut visited) { return true } }
        false
    }

    pub fn type_parameters(ty: TypeId, nominal_arguments_only: bool = false): List<TypeId> {
        var result = List<TypeId>()
        var visited = Map<u32, bool>()
        self.type_parameters_visit(ty, nominal_arguments_only, mut result, mut visited)
        result
    }

    fn type_parameters_visit(current: TypeId, nominal_only: bool, mut result: List<TypeId>, mut visited: Map<u32, bool>) {
        if visited.contains_key(current.index) { return }
        { let copied0 = current.index; let _ = visited.insert(copied0, true) }
        var children = List<TypeId>()
        if self.is_projection(current) {
            for operand in self.parameter(current).operands.as_slice() { { let copied0 = operand; children.push(copied0) } }
            for child in children.as_slice() { self.type_parameters_visit(child, nominal_only, mut result, mut visited) }
            return
        }
        if self.is_parameter(current) || (self.is_constant(current) && (if let TypeParameterKind.Constant = self.parameter(current).kind { true } else { false })) {
            { let copied0 = current; result.push(copied0) }
            return
        }
        if self.is_constant(current) {
            for operand in self.parameter(current).operands.as_slice() { { let copied0 = operand; children.push(copied0) } }
        } else if self.is_view(current) || self.is_pointer(current) {
            children.push(self.view(current).payload)
        } else if self.is_slice(current) {
            children.push(self.slice(current).element)
        } else if self.is_erased(current) {
            for argument in self.erased(current).arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
            for binding in self.erased(current).associated.as_slice() { { let copied0 = binding.argument; children.push(copied0) } }
        } else if self.is_product(current) {
            let record = read self.product(current)
            for argument in record.generic_arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
            let nominal = match record.kind {
                AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.NativeVector | AggregateKind.Opaque => true,
                _ => false
            }
            if nominal_only && nominal {
                if record.generic_arguments.is_empty() {
                    for parameter in record.generic_parameters.as_slice() { { let copied0 = parameter; children.push(copied0) } }
                }
                for child in children.as_slice() { self.type_parameters_visit(child, nominal_only, mut result, mut visited) }
                return
            }
            for field in record.fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
            // A symbolically sized array has no fields; its element is a component.
            if (if let AggregateKind.Array = record.kind { true } else { false }) { for component in record.components.as_slice() { { let copied0 = component; children.push(copied0) } } }
            if !record.array_count.is_unknown() { { let copied0 = record.array_count; children.push(copied0) } }
        }
        if self.is_callable(current) {
            let descriptor = read self.callable(current)
            for parameter in descriptor.parameters.as_slice() { { let copied0 = parameter.ty; children.push(copied0) } }
            { let copied0 = descriptor.result; children.push(copied0) }
            { let copied0 = descriptor.error; children.push(copied0) }
        }
        for child in children.as_slice() { self.type_parameters_visit(child, nominal_only, mut result, mut visited) }
    }

    pub mut fn set_generic_parameters(ty: TypeId, take values: List<TypeId>) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].generic_parameters = take values
    }

    mut fn substituted_callable(index: i64, read bindings: [TypeBinding], environment: TypeId): CallableType {
        var descriptor = self.callables[index as usize].duplicate()
        for position in 0usize..descriptor.parameters.len() {
            descriptor.parameters[position].ty = self.substitute(descriptor.parameters[position].ty, bindings)
        }
        descriptor.result = self.substitute(descriptor.result, bindings)
        descriptor.error = self.substitute(descriptor.error, bindings)
        descriptor.abi_result = self.substitute(descriptor.abi_result, bindings)
        descriptor.environment = environment
        descriptor
    }

    pub mut fn instantiate_product(origin: TypeId, take arguments: List<TypeId>): TypeId {
        if self.instance_depth >= 128u32 { return self.fail(b"generic type expansion limit exceeded") }
        if self.product(origin).generic_parameters.len() != arguments.len() {
            return self.fail(b"generic type argument count does not match")
        }
        self.sync_lookup()
        if let present(candidates) = self.lookup.generic_instances.get(origin.index) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Product = entry.kind { false } else { true }) { continue }
                let record = read self.products[entry.index]
                if record.region_origin.is_unknown() && record.generic_origin.same(origin) &&
                    same_types(record.generic_arguments.as_slice(), arguments.as_slice()) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        self.instance_depth += 1u32
        // Interning below can grow the product table, so keep a copy.
        let source = product_copy(self.product(origin))
        var display = source.name.as_slice().to_vec()
        append(mut display, b"<")
        var bindings = List<TypeBinding>()
        for position in 0usize..arguments.len() {
            if position != 0usize { append(mut display, b", ") }
            append(mut display, self.name(arguments[position]).as_slice())
            bindings.push(TypeBinding(source.generic_parameters[position], arguments[position]))
        }
        append(mut display, b">")
        let result = self.declare_product(take display, source.copy_requested)
        let index = self.entry_index(result)
        self.products[index].package = source.package
        self.products[index].generic_origin = origin
        self.products[index].generic_arguments = take arguments
        var fields = List<TypeField>()
        for field in source.fields.as_slice() {
            fields.push(TypeField(field.name.as_slice().to_vec(), self.substitute(field.ty, bindings.as_slice())))
        }
        self.products[index].fields = take fields
        self.products[index].kind = source.kind
        self.products[index].layout = product_copy(source).layout
        var variants = List<super.records.VariantType>()
        for variant in source.variants.as_slice() { variants.push(variant.duplicate()) }
        self.products[index].variants = take variants
        var bounds = List<TypeId>()
        for bound in source.opaque_bounds.as_slice() { bounds.push(self.substitute(bound, bindings.as_slice())) }
        self.products[index].opaque_bounds = take bounds
        self.products[index].has_destructor = source.has_destructor
        self.products[index].destructor = source.destructor
        if source.callable >= 0i64 {
            let descriptor = self.substituted_callable(source.callable, bindings.as_slice(), result)
            self.products[index].callable = self.callables.len() as i64
            self.callables.push(take descriptor)
        }
        self.instance_depth -= 1u32
        result
    }

    pub mut fn refresh_product_instances(read origins: [TypeId]) {
        if origins.is_empty() { return }
        self.invalidate_all_region_erasure()
        self.sync_lookup()
        var instances = List<u32>()
        for origin in origins {
            if let present(matches) = self.lookup.generic_instances.get(origin.index) {
                for index in matches.as_slice() {
                    var seen = false
                    for existing in instances.as_slice() { if existing == index { seen = true } }
                    if !seen { { let copied0 = index; instances.push(copied0) } }
                }
            }
        }
        for slot in instances.as_slice() {
            let index = self.entries[slot as usize].index
            let instance_origin = self.products[index].generic_origin
            if instance_origin.is_unknown() || (if let AggregateKind.Opaque = self.products[index].kind { true } else { false }) { continue }
            let source = product_copy(self.product(instance_origin))
            let instance_arguments = super.records.copy_ids(self.products[index].generic_arguments.as_slice())
            let instance_callable = self.products[index].callable
            let regional = !self.products[index].region_origin.is_unknown()
            self.products[index].package = source.package
            var bindings = List<TypeBinding>()
            for position in 0usize..source.generic_parameters.len() {
                bindings.push(TypeBinding(source.generic_parameters[position], instance_arguments[position]))
            }
            if !regional {
                var fields = List<TypeField>()
                for field in source.fields.as_slice() {
                    fields.push(TypeField(field.name.as_slice().to_vec(), self.substitute(field.ty, bindings.as_slice())))
                }
                self.products[index].fields = take fields
            }
            self.products[index].kind = source.kind
            self.products[index].layout = product_copy(source).layout
            var variants = List<super.records.VariantType>()
            for variant in source.variants.as_slice() { variants.push(variant.duplicate()) }
            self.products[index].variants = take variants
            self.products[index].has_destructor = source.has_destructor
            self.products[index].destructor = source.destructor
            if source.callable >= 0i64 {
                let descriptor = self.substituted_callable(source.callable, bindings.as_slice(), TypeId(BUILTIN_TYPE_COUNT + slot))
                if instance_callable >= 0i64 {
                    self.callables[instance_callable as usize] = take descriptor
                } else {
                    self.products[index].callable = self.callables.len() as i64
                    self.callables.push(take descriptor)
                }
            }
        }
    }

    pub mut fn canonical_count(count: TypeId): TypeId {
        if let present(value) = self.array_count_value(count) {
            let ty = if value <= 2147483647u64 { TypeId.i32() } else if value <= 9223372036854775807u64 { TypeId.i64() }
                else { TypeId.u64() }
            let present(literal) = self.scalar_constant_value(count) else { return count }
            return self.constant_literal(ty, take literal)
        }
        count
    }

    pub fn array_length(array: TypeId): u64? {
        let count = self.product(array).array_count
        if count.is_unknown() { return present(self.product(array).fields.len() as u64) }
        self.array_count_value(count)
    }

    pub fn compact_array(array: TypeId): bool {
        self.is_product(array) && (if let AggregateKind.Array = self.product(array).kind { true } else { false }) &&
            !self.product(array).array_count.is_unknown() && self.array_length(array).is_present()
    }

    fn nested_array_lengths(payload: TypeId): List<u64> {
        var lengths = List<u64>()
        var walk = payload
        while self.is_product(walk) && (if let AggregateKind.Array = self.product(walk).kind { true } else { false }) && !self.product(walk).components.is_empty() {
            var inner = 1u64
            if let present(length) = self.array_length(walk), length > 1u64 { inner = length }
            { let copied0 = inner; lengths.push(copied0) }
            walk = self.product(walk).components[0usize]
        }
        lengths
    }

    pub fn compact_array_shape(payload: TypeId, count: u64): bool {
        // Compact arrays have no per-element drop state, so droppable elements keep one place
        // per element.
        if self.needs_drop(payload) { return false }
        // Nested arrays multiply the expanded place count.
        var total = count
        for inner in self.nested_array_lengths(payload).as_slice() {
            if total > EXPANDED_ARRAY_TOTAL / inner { return true }
            total *= inner
        }
        count > EXPANDED_ARRAY_LIMIT || total > EXPANDED_ARRAY_TOTAL
    }

    pub mut fn array_type(payload: TypeId, count: TypeId): TypeId {
        var length_type = count
        if self.scalar_constant_value(count).is_present() && !self.array_count_value(count).is_present() {
            return self.fail(b"array length exceeds compiler resource limit")
        }
        if let present(length) = self.array_count_value(count) {
            if self.needs_drop(payload) {
                // Droppable elements keep a cleanup place each, so their total is bounded.
                var total = length
                for inner in self.nested_array_lengths(payload).as_slice() { total = total.wrapping_mul(inner) }
                if length > DROPPABLE_ARRAY_ELEMENTS || total > DROPPABLE_ARRAY_ELEMENTS {
                    return self.fail(b"array length exceeds compiler resource limit")
                }
            }
            if !self.compact_array_shape(payload, length) {
                var components = List<TypeId>()
                { let copied0 = payload; components.push(copied0) }
                return self.structural(AggregateKind.Array, take components, length as u32)
            }
            length_type = self.canonical_count(count)
        }
        self.sync_lookup()
        var component = List<u32>()
        { let copied0 = payload.index; component.push(copied0) }
        if let present(candidates) = self.lookup.aggregates.get(component) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Product = entry.kind { false } else { true }) { continue }
                let record = read self.products[entry.index]
                if (if let AggregateKind.Array = record.kind { true } else { false }) && record.components.len() == 1usize &&
                    record.components[0usize].same(payload) && record.array_count.same(length_type) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        var display = List<u8>()
        append(mut display, b"[")
        append(mut display, self.name(payload).as_slice())
        append(mut display, b"; ")
        append(mut display, self.name(length_type).as_slice())
        append(mut display, b"]")
        let result = self.declare_product(take display, true)
        let position = self.entry_index(result)
        self.products[position].kind = AggregateKind.Array
        { let copied0 = payload; self.products[position].components.push(copied0) }
        self.products[position].array_count = length_type
        result
    }

    pub mut fn substitute(ty: TypeId, read bindings: [TypeBinding]): TypeId {
        if bindings.is_empty() { return ty }
        for binding in bindings { if ty.same(binding.parameter) { return binding.argument } }
        if self.is_projection(ty) {
            let descriptor = self.parameter(ty).duplicate()
            var operands = List<TypeId>()
            for operand in descriptor.operands.as_slice() { operands.push(self.substitute(operand, bindings)) }
            let subject = operands[0usize]
            let interface_type = operands[1usize]
            let value_type = self.substitute(descriptor.value_type, bindings)
            return self.projection(subject, interface_type, descriptor.value as usize, operands.as_slice()[2usize..],
                value_type, descriptor.copy_requested, descriptor.sized, super.records.copy_lifetimes(descriptor.region_arguments.as_slice()),
                descriptor.thin)
        }
        if self.is_constant(ty) && (if let TypeParameterKind.Expression = self.parameter(ty).kind { true } else { false }) {
            let operation = self.parameter(ty).operation.as_slice().to_vec()
            let original = super.records.copy_ids(self.parameter(ty).operands.as_slice())
            var operands = List<TypeId>()
            for operand in original.as_slice() { operands.push(self.substitute(operand, bindings)) }
            return self.constant_expression(operation.as_slice(), take operands)
        }
        if self.is_view(ty) {
            let payload = self.view(ty).payload
            let mode = self.view(ty).mode
            let lifetime = self.view(ty).lifetime
            let replaced = self.substitute(payload, bindings)
            return self.view_type(replaced, mode, lifetime)
        }
        if self.is_pointer(ty) {
            let payload = self.pointer(ty).payload
            let mode = self.pointer(ty).mode
            let replaced = self.substitute(payload, bindings)
            return self.pointer_type(replaced, mode)
        }
        if self.is_slice(ty) {
            let element = self.substitute(self.slice(ty).element, bindings)
            return self.slice_type(element)
        }
        if self.is_erased(ty) { return self.substitute_erased(ty, bindings) }
        if self.is_function_pointer(ty) {
            var descriptor = self.callable(ty).duplicate()
            for position in 0usize..descriptor.parameters.len() {
                descriptor.parameters[position].ty = self.substitute(descriptor.parameters[position].ty, bindings)
            }
            descriptor.result = self.substitute(descriptor.result, bindings)
            descriptor.error = self.substitute(descriptor.error, bindings)
            descriptor.abi_result = self.substitute(descriptor.abi_result, bindings)
            return self.callable_type(take descriptor)
        }
        if !self.is_product(ty) { return ty }
        {
            // Plain nominal products have nothing to substitute; skip the layout copy.
            let plain = read self.product(ty)
            let nominal = match plain.kind {
                AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.NativeVector => true, _ => false
            }
            if nominal && plain.generic_origin.is_unknown() && plain.region_origin.is_unknown() &&
                !(plain.callable >= 0i64 && !plain.generic_parameters.is_empty()) { return ty }
        }
        var record = product_copy(self.product(ty))
        if self.is_opaque(ty) { return self.substitute_opaque(ty, take record, bindings) }
        if !record.region_origin.is_unknown() { return self.substitute_regional(ty, take record, bindings) }
        if record.callable >= 0i64 && record.generic_origin.is_unknown() && !record.generic_parameters.is_empty() {
            var arguments = List<TypeId>()
            for argument in record.generic_parameters.as_slice() { arguments.push(self.substitute(argument, bindings)) }
            // An identity substitution names the closure itself, not a new instance.
            if same_types(arguments.as_slice(), record.generic_parameters.as_slice()) { return ty }
            return self.instantiate_product(ty, take arguments)
        }
        if !record.generic_origin.is_unknown() {
            var arguments = List<TypeId>()
            for argument in record.generic_arguments.as_slice() { arguments.push(self.substitute(argument, bindings)) }
            return self.instantiate_product(record.generic_origin, take arguments)
        }
        match record.kind {
            AggregateKind.Product | AggregateKind.Enumeration | AggregateKind.NativeVector => { return ty },
            _ => {}
        }
        var components = List<TypeId>()
        for component in record.components.as_slice() { components.push(self.substitute(component, bindings)) }
        if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.array_count.is_unknown() {
            let count = self.substitute(record.array_count, bindings)
            return self.array_type(components[0usize], count)
        }
        self.structural(record.kind, take components, record.fields.len() as u32)
    }

    mut fn substitute_opaque(ty: TypeId, take record_input: ProductType, read bindings: [TypeBinding]): TypeId {
        var record = take record_input
        let origin = if record.generic_origin.is_unknown() { ty } else { record.generic_origin }
        // A generic declaration's opaque result is named by its parameters.
        if record.generic_origin.is_unknown() { record.generic_arguments = super.records.copy_ids(record.generic_parameters.as_slice()) }
        var changed = false
        for position in 0usize..record.generic_arguments.len() {
            let replacement = self.substitute(record.generic_arguments[position], bindings)
            if !replacement.same(record.generic_arguments[position]) { changed = true }
            record.generic_arguments[position] = replacement
        }
        for position in 0usize..record.fields.len() {
            let replacement = self.substitute(record.fields[position].ty, bindings)
            if !replacement.same(record.fields[position].ty) { changed = true }
            record.fields[position].ty = replacement
        }
        for position in 0usize..record.opaque_bounds.len() {
            let replacement = self.substitute(record.opaque_bounds[position], bindings)
            if !replacement.same(record.opaque_bounds[position]) { changed = true }
            record.opaque_bounds[position] = replacement
        }
        if !changed { return ty }
        self.sync_lookup()
        if let present(candidates) = self.lookup.generic_instances.get(origin.index) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Product = entry.kind { false } else { true }) { continue }
                let prior = read self.products[entry.index]
                if (if let AggregateKind.Opaque = prior.kind { false } else { true }) || !prior.generic_origin.same(origin) ||
                    !same_types(prior.generic_arguments.as_slice(), record.generic_arguments.as_slice()) ||
                    !same_types(prior.opaque_bounds.as_slice(), record.opaque_bounds.as_slice()) ||
                    prior.fields.len() != record.fields.len() { continue }
                var equal = true
                for field in 0usize..prior.fields.len() {
                    if !prior.fields[field].ty.same(record.fields[field].ty) { equal = false }
                }
                if equal { return TypeId(BUILTIN_TYPE_COUNT + index) }
            }
        }
        let result = self.declare_product(record.name.as_slice().to_vec(), record.copy_requested)
        record.generic_origin = origin
        let position = self.entry_index(result)
        self.products[position] = take record
        result
    }

    mut fn substitute_regional(ty: TypeId, take record: ProductType, read bindings: [TypeBinding]): TypeId {
        if !record.region_pattern.is_unknown() || !record.generic_arguments.is_empty() {
            let parameters = self.type_parameters(ty)
            var relevant = false
            for binding in bindings {
                if !binding.argument.same(binding.parameter) && contains_type(parameters.as_slice(), binding.parameter) {
                    relevant = true
                }
            }
            if !relevant { return ty }
            if self.regional_substitution_depth >= 128u32 { return self.fail(b"regional type substitution limit exceeded") }
            if self.regional_substitution_depth == 0u32 { self.regional_substitutions.clear() }
            self.regional_substitution_depth += 1u32
            // The memo key is the type followed by its bindings sorted by parameter then argument.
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
            if let present(found) = self.regional_substitutions.get(key) {
                let cached = TypeId(*found)
                self.leave_regional_substitution()
                return cached
            }
            let result = self.regional_shell(record.region_origin, super.records.copy_lifetimes(record.region_arguments.as_slice()),
                super.records.copy_ids(record.generic_arguments.as_slice()), record.region_pattern)
            { let copied1 = result.index; let _ = self.regional_substitutions.insert(take key, copied1) }
            let origin = self.substitute(record.region_origin, bindings)
            var arguments = List<TypeId>()
            for argument in record.generic_arguments.as_slice() { arguments.push(self.substitute(argument, bindings)) }
            let index = self.entry_index(result)
            self.products[index].region_origin = origin
            self.products[index].normalized_fields = record.normalized_fields
            self.sync_lookup()
            push_scalar_index(mut self.lookup.region_instances, origin.index, result.index - BUILTIN_TYPE_COUNT)
            self.products[index].generic_arguments = take arguments
            var fields = List<TypeField>()
            for field in record.fields.as_slice() {
                fields.push(TypeField(field.name.as_slice().to_vec(), self.substitute(field.ty, bindings)))
            }
            self.define_product(result, take fields)
            self.leave_regional_substitution()
            return result
        }
        let origin = self.substitute(record.region_origin, bindings)
        var fields = List<TypeField>()
        for field in record.fields.as_slice() {
            fields.push(TypeField(field.name.as_slice().to_vec(), self.substitute(field.ty, bindings)))
        }
        self.regional_product(origin, take fields, super.records.copy_lifetimes(record.region_arguments.as_slice()), record.normalized_fields)
    }

    mut fn leave_regional_substitution() {
        self.regional_substitution_depth -= 1u32
        if self.regional_substitution_depth == 0u32 { self.regional_substitutions.clear() }
    }

    mut fn substitute_erased(ty: TypeId, read bindings: [TypeBinding]): TypeId {
        // Substitution can add types, so snapshot the small parts and avoid copying the method
        // tables when no argument changes.
        var arguments = super.records.copy_ids(self.erased(ty).arguments.as_slice())
        var bound = super.records.copy_bindings(self.erased(ty).associated.as_slice())
        var changed = false
        for position in 0usize..arguments.len() {
            let next = self.substitute(arguments[position], bindings)
            if !next.same(arguments[position]) { changed = true }
            arguments[position] = next
        }
        for position in 0usize..bound.len() {
            let next = self.substitute(bound[position].argument, bindings)
            if !next.same(bound[position].argument) { changed = true }
            bound[position].argument = next
        }
        if !changed { return ty }
        var descriptor = self.erased(ty).duplicate()
        descriptor.arguments = take arguments
        descriptor.associated = take bound
        var methods = List<CallableType>()
        for method in descriptor.methods.as_slice() { methods.push(method.duplicate()) }
        var owners = super.records.copy_ids(descriptor.method_owners.as_slice())
        var slots = super.records.copy_usizes(descriptor.method_slots.as_slice())
        let parents = super.records.copy_ids(descriptor.parent_interfaces.as_slice())
        descriptor.method_owners.clear()
        descriptor.method_slots.clear()
        descriptor.parent_interfaces.clear()
        descriptor.method_types.clear()
        // Dispatch signatures can refer to their own erased receiver identity.
        let result = self.erased_type(take descriptor)
        if result.same(ty) { return result }
        var method_bindings = List<TypeBinding>()
        method_bindings.push(TypeBinding(ty, result))
        for binding in bindings { { let copied0 = binding; method_bindings.push(copied0) } }
        var rebased = List<TypeId>()
        for parent in parents.as_slice() {
            let next = self.substitute(parent, method_bindings.as_slice())
            if !contains_type(rebased.as_slice(), next) { { let copied0 = next; rebased.push(copied0) } }
        }
        if !rebased.is_empty() { self.set_erased_parents(result, take rebased) }
        if !self.erased(result).methods.is_empty() { return result }
        for position in 0usize..owners.len() { owners[position] = self.substitute(owners[position], method_bindings.as_slice()) }
        for position in 0usize..methods.len() {
            for parameter in 0usize..methods[position].parameters.len() {
                methods[position].parameters[parameter].ty =
                    self.substitute(methods[position].parameters[parameter].ty, method_bindings.as_slice())
            }
            methods[position].result = self.substitute(methods[position].result, method_bindings.as_slice())
            methods[position].error = self.substitute(methods[position].error, method_bindings.as_slice())
            methods[position].abi_result = self.substitute(methods[position].abi_result, method_bindings.as_slice())
        }
        if owners.len() == methods.len() && slots.len() == methods.len() {
            var seen = List<(u32, usize, u32, u32, u8)>()
            var unique_owners = List<TypeId>()
            var unique_slots = List<usize>()
            var unique_methods = List<CallableType>()
            for position in 0usize..methods.len() {
                let signature = if methods[position].result.is_unknown() { TypeId.unknown() }
                    else { self.callable_type(methods[position].duplicate()) }
                if !signature.is_unknown() {
                    let key = (owners[position].index, slots[position], signature.index, methods[position].abi_result.index,
                        methods[position].environment_mode.ordinal())
                    var duplicate = false
                    for existing in seen.as_slice() { if existing == key { duplicate = true } }
                    if duplicate { continue }
                    { let copied0 = key; seen.push(copied0) }
                }
                { let copied0 = owners[position]; unique_owners.push(copied0) }
                { let copied0 = slots[position]; unique_slots.push(copied0) }
                unique_methods.push(methods[position].duplicate())
            }
            owners = take unique_owners
            slots = take unique_slots
            methods = take unique_methods
        }
        if !owners.is_empty() { self.set_erased_dispatch(result, take owners, take slots) }
        self.set_erased_methods(result, take methods)
        result
    }
}
