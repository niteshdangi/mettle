import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EnumId, Pointee, ProductId, Scalar }
import super.super.{ BinaryProductDemand, Body, CheckError, CheckPhase, CheckReason, Context, Declarations, Enumeration, FunctionDeclaration, GenericType, InherentOwner, NominalType, ProductDemand, ProductState, SourceFile, SourceModule, Specialization, SpecializationArguments, SpecializedEffect, ValueType, annotation_nominal, binary_product_key, child, enumeration, expression, function_attributes, generic_type_argument, inside_module, integer, name, node, nominal_bound, operator_span, owned_product_value, primitive_scalar, product_member, signature_type, source_file, take_owned_place, ungroup, visible_inherent_method }
import super.super.syntax_access.{ unsupported_reason }
import super.interfaces
import super.super.checking.patterns.variant_matching.{ optional_pattern }
import super.interface_signatures.{ consuming_associated_slot, consuming_result_origin, consuming_self_constraint, family_method_error, typed_interface_signature }

fn check_consuming_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): Unit throws CheckError {
    let origin = try consuming_result_origin(sources, declarations, mounts, libraries, owner, shape)
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let result = node(parsed, shape.result)
    let present(body) = shape.body else { throw unsupported_reason(result.span, CheckReason.UnsupportedConsumingDefaultBody) }
    let block = node(parsed, body)
    if block.children.end - block.children.begin != 1u32 { throw unsupported_reason(block.span, CheckReason.UnsupportedConsumingDefaultBody) }
    let call = node(parsed, child(parsed, block, 0u32))
    if !call.kind.is(NodeKind.Call) || call.semicolon { throw unsupported_reason(call.span, CheckReason.UnsupportedConsumingDefaultCall) }
    let callee = node(parsed, child(parsed, call, 0u32))
    let base = node(parsed, child(parsed, result, 0u32))
    if !callee.kind.is(NodeKind.Name) || base.children.end - base.children.begin != 1u32 ||
        read bytes[callee.span.begin as usize..callee.span.end as usize] != read bytes[base.span.begin as usize..base.span.end as usize] {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedConsumingDefaultConstructor)
    }
    let arguments = node(parsed, child(parsed, call, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(arguments.span, CheckReason.UnsupportedConsumingDefaultArgument) }
    let operand = node(parsed, child(parsed, arguments, 0u32))
    if !operand.kind.is(NodeKind.Name) ||
        read bytes[operand.span.begin as usize..operand.span.end as usize] != b"self" { throw unsupported_reason(operand.span, CheckReason.UnsupportedConsumingDefaultArgument) }
    let wrapper = read declarations[origin.module_index].products[origin.index]
    let members = wrapper.members
    if members.children.end - members.children.begin != 1u32 { throw unsupported_reason(result.span, CheckReason.UnsupportedConsumingDefaultWrapper) }
    let definition = source_file(sources, origin.module_index)
    let field = node(definition.syntax, child(definition.syntax, members, 0u32))
    let (_, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
    let spelling = read definition.bytes.as_slice()[annotation.span.begin as usize..annotation.span.end as usize]
    if !annotation.kind.is(NodeKind.TypeName) || spelling != wrapper.parameters[0usize].name.as_slice() ||
        (!exported && !inside_module(sources, owner, origin.module_index)) { throw unsupported_reason(result.span, CheckReason.UnsupportedConsumingDefaultWrapper) }
}

fn binary_default_result(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, bound: interfaces.InterfaceId, result: SyntaxNode,
    read variable: [u8], read binding: [u8], expression: SyntaxNode): ProductId throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let base = node(parsed, child(parsed, result, 0u32))
    let arguments = node(parsed, child(parsed, result, 1u32))
    if base.children.end - base.children.begin != 1u32 ||
        arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(result.span, CheckReason.UnsupportedBinaryDefaultResult) }
    let first = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let second = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
    if read bytes[first.span.begin as usize..first.span.end as usize] != b"Self" ||
        read bytes[second.span.begin as usize..second.span.end as usize] != variable { throw unsupported_reason(result.span, CheckReason.UnsupportedBinaryDefaultResult) }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedBinaryDefaultProduct) }
    let template = read declarations[origin.module_index].products[origin.index]
    let members = template.members
    if template.copyable || template.c_layout || template.destructor.is_present() ||
        !template.regions.is_empty() || template.parameters.len() != 2usize { throw unsupported_reason(result.span, CheckReason.UnsupportedBinaryDefaultProduct) }
    let target = source_file(sources, origin.module_index)
    let target_bytes = target.bytes.as_slice()
    for index in 0usize..2usize {
        let expected = if index == 0usize { definition } else { bound }
        let parameter = read template.parameters[index]
        if let present(bounds) = parameter.bound {
            for position in bounds.children.begin..bounds.children.end {
                let syntax = node(target.syntax, target.syntax.children[position as usize])
                let contract = try nominal_bound(sources, declarations, mounts[sources[origin.module_index].package_index],
                    libraries, origin.module_index, syntax)
                if contract.module_index != expected.module_index || contract.index != expected.index {
                    throw CheckError(CheckPhase.Type, syntax.span, "return product requires an interface not provided by the method")
                }
            }
        }
    }
    if !expression.kind.is(NodeKind.Call) { throw unsupported_reason(expression.span, CheckReason.UnsupportedBinaryDefaultExpression) }
    let callee = node(parsed, child(parsed, expression, 0u32))
    if !callee.kind.is(NodeKind.Name) ||
        read bytes[callee.span.begin as usize..callee.span.end as usize] != read bytes[base.span.begin as usize..base.span.end as usize] {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedBinaryDefaultExpression)
    }
    let operands = node(parsed, child(parsed, expression, 1u32))
    let count = members.children.end - members.children.begin
    if operands.children.end - operands.children.begin != count {
        throw CheckError(CheckPhase.Type, operands.span, "constructor argument count does not match its fields")
    }
    var moved = [false, false]
    for index in 0u32..count {
        let field = node(target.syntax, child(target.syntax, members, index))
        let (_, annotation, exported) = try product_member(target_bytes, target.syntax, field)
        if !exported && !inside_module(sources, owner, origin.module_index) {
            throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
        }
        if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedBinaryDefaultField)
        }
        let spelling = read target_bytes[annotation.span.begin as usize..annotation.span.end as usize]
        let argument = node(parsed, child(parsed, operands, index))
        let parameter = if spelling == template.parameters[0usize].name.as_slice() { present(0usize) }
            else if spelling == template.parameters[1usize].name.as_slice() { present(1usize) } else { none }
        if let present(slot) = parameter {
            let operand = read bytes[argument.span.begin as usize..argument.span.end as usize]
            let matches = if slot == 0usize { operand == b"self" } else { operand == binding }
            if !argument.kind.is(NodeKind.Name) || !matches {
                throw CheckError(CheckPhase.Type, argument.span, "constructor operand does not match the ordered type parameter")
            }
            if moved[slot] { throw CheckError(CheckPhase.Ownership, argument.span, "generic binding has already been moved", CheckReason.MovedBinding) }
            moved[slot] = true
        } else {
            let present(scalar) = primitive_scalar(spelling) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedBinaryDefaultField) }
            if !(argument.kind.is(NodeKind.Integer) || argument.kind.is(NodeKind.Boolean)) { throw unsupported_reason(argument.span, CheckReason.UnsupportedBinaryDefaultLiteral) }
            try default_scalar_literal(source, argument, scalar)
        }
    }
    origin
}

fn consuming_generic_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, read shape: interfaces.MethodShape): (interfaces.InterfaceId, NodeId, ProductId?) throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    try consuming_self_constraint(source, shape)
    let result = node(parsed, shape.result)
    let present(binder) = shape.type_binder else { throw unsupported_reason(result.span, CheckReason.UnsupportedConsumingGenericBinder) }
    let parameter = node(parsed, binder)
    if parameter.children.end - parameter.children.begin != 2u32 || shape.parameters.len() != 1usize {
        throw unsupported_reason(parameter.span, CheckReason.UnsupportedConsumingGenericBinder)
    }
    let variable = node(parsed, child(parsed, parameter, 0u32)).span
    let bounds = node(parsed, child(parsed, parameter, 1u32))
    if !bounds.kind.is(NodeKind.Bounds) || bounds.children.end - bounds.children.begin != 1u32 {
        throw unsupported_reason(bounds.span, CheckReason.UnsupportedConsumingGenericBound)
    }
    let contract = try nominal_bound(sources, declarations, mounts[sources[owner].package_index], libraries,
        owner, node(parsed, child(parsed, bounds, 0u32)))
    if declarations[contract.module_index].interfaces.is_unsafe(contract.index) { throw unsupported_reason(bounds.span, CheckReason.UnsupportedConsumingGenericBound) }
    let argument = node(parsed, shape.parameters[0usize])
    let present(token) = argument.operation else { throw unsupported_reason(argument.span, CheckReason.UnsupportedConsumingGenericParameter) }
    let mode = parsed.tokens[token as usize].span
    if argument.children.end - argument.children.begin != 2u32 ||
        read bytes[mode.begin as usize..mode.end as usize] != b"take" { throw unsupported_reason(argument.span, CheckReason.UnsupportedConsumingGenericParameter) }
    let annotation = node(parsed, child(parsed, argument, 1u32))
    let variable_name = read bytes[variable.begin as usize..variable.end as usize]
    if !annotation.kind.is(NodeKind.TypeName) ||
        variable_name != read bytes[annotation.span.begin as usize..annotation.span.end as usize] { throw unsupported_reason(annotation.span, CheckReason.UnsupportedConsumingGenericParameter) }
    let present(body) = shape.body else { throw unsupported_reason(result.span, CheckReason.UnsupportedConsumingGenericBody) }
    let block = node(parsed, body)
    if block.children.end - block.children.begin != 1u32 { throw unsupported_reason(block.span, CheckReason.UnsupportedConsumingGenericBody) }
    let statement = node(parsed, child(parsed, block, 0u32))
    if statement.semicolon { throw unsupported_reason(statement.span, CheckReason.UnsupportedConsumingGenericBody) }
    let binding = node(parsed, child(parsed, argument, 0u32)).span
    if result.kind.is(NodeKind.TypeApply) {
        let origin = try binary_default_result(sources, declarations, mounts, libraries, definition, contract, result,
            variable_name, read bytes[binding.begin as usize..binding.end as usize], statement)
        return (contract, body, present(origin))
    }
    if !result.kind.is(NodeKind.TypeName) ||
        variable_name != read bytes[result.span.begin as usize..result.span.end as usize] ||
        !statement.kind.is(NodeKind.Unary) { throw unsupported_reason(statement.span, CheckReason.UnsupportedConsumingGenericResult) }
    let access = try operator_span(parsed, statement)
    let operand = node(parsed, child(parsed, statement, 0u32))
    if !operand.kind.is(NodeKind.Name) || read bytes[access.begin as usize..access.end as usize] != b"take" ||
        read bytes[operand.span.begin as usize..operand.span.end as usize] != read bytes[binding.begin as usize..binding.end as usize] {
        throw unsupported_reason(statement.span, CheckReason.UnsupportedConsumingGenericResult)
    }
    (contract, body, none)
}

internal fn specialize_consuming_method<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: NodeId, definition: interfaces.InterfaceId, instance_index: usize,
    self_type: ProductId, base: NodeId, temporary: bool, arguments: SyntaxNode,
    reachable: bool): ValueType? throws CheckError {
    let source = context.source
    let parsed = read source.syntax
    let def_source = source_file(context.sources, definition.module_index)
    let def_parsed = read def_source.syntax
    let member = node(def_parsed, declaration)
    let shape = try interfaces.method_shape(def_source.bytes.as_slice(), def_parsed, member)
    let (contract, method_body, template) = try consuming_generic_default(context.sources, context.declarations,
        context.package_mounts, context.libraries, definition, shape)
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let receiver_span = node(parsed, base).span
    if !owned_product_value(context.types.store, context.declarations, context.layouts, self_type) {
        throw unsupported_reason(receiver_span, CheckReason.UnsupportedConsumingReceiver)
    }
    if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
        throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move out of a viewed place")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let actual = try expression(context, mut body, argument, reachable)
    if actual.is_none() {
        return none
    }
    let present(ValueType.Product(other_type)) = actual else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
    if !owned_product_value(context.types.store, context.declarations, context.layouts, other_type) { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
    let _ = try context.declarations[contract.module_index].interfaces.read_instance(contract.index, other_type, span)
    let result = if let present(origin) = template {
        let key = binary_product_key(origin, Pointee.Product(self_type), Pointee.Product(other_type))
        let present(product) = context.declarations[origin.module_index].binary_product_instances.get(key) else {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, self_type, other_type, span)))
            throw unsupported_reason(span, CheckReason.UnsupportedConsumingProductDemand)
        }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, *product) { throw unsupported_reason(span, CheckReason.UnsupportedConsumingResultProduct) }
        *product
    } else { other_type }
    body.specializations.push(Specialization(id, FunctionDeclaration(definition.module_index, declaration.index as usize),
        SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, result, definition, instance_index,
            take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
    present(ValueType.Product(result))
}

fn default_scalar_argument(read source: SourceFile, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, item: SyntaxNode, expected: Scalar): Unit throws CheckError {
    if item.kind.is(NodeKind.Name) {
        try default_parameter(source, shape, parameters, item, DataType.from_scalar(expected))
        return
    }
    try default_scalar_literal(source, item, expected)
}

fn default_scalar_literal(read source: SourceFile, item: SyntaxNode, expected: Scalar): Unit throws CheckError {
    if item.kind.is(NodeKind.Boolean) && expected.is(Scalar.Bool) { return }
    if item.kind.is(NodeKind.Integer) && expected.integer_width() != 0u32 {
        let bytes = source.bytes.as_slice()
        let (suffix, magnitude) = try integer(read bytes[item.span.begin as usize..item.span.end as usize], item.span)
        if let present(actual) = suffix, !actual.is(expected) {
            throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
        }
        let width = expected.integer_width() - (expected.is_signed() as u32)
        if width < 128u32 && magnitude >= (1u128 << width) {
            throw CheckError(CheckPhase.Type, item.span, "integer literal is outside its type's range")
        }
        return
    }
    throw unsupported_reason(item.span, CheckReason.UnsupportedDefaultScalarLiteral)
}

fn default_parameter(read source: SourceFile, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, item: SyntaxNode, expected: DataType): Unit throws CheckError {
    let present(parameter) = shape.locals.get(try name(source.bytes.as_slice(), source.syntax, item)) else {
        throw CheckError(CheckPhase.Name, item.span, "unresolved default method argument")
    }
    if *parameter == 0usize { throw unsupported_reason(item.span, CheckReason.UnsupportedDefaultSelfArgument) }
    if !parameters[*parameter - 1usize].is(expected) {
        throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
    }
}

fn check_forward_argument(read store: nylon_types.TypeStore, read source: SourceFile, read scope: Declarations, read declarations: List<Declarations>,
    read shape: interfaces.MethodShape, read parameters: List<DataType>, item: SyntaxNode, expected: DataType): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.Name) {
        if expected.scalar().is_present() || store.enumeration_of(expected).is_present() {
            try default_parameter(source, shape, parameters, item, expected)
            return
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedForwardDefaultArgument)
    }
    if let present(scalar) = expected.scalar() {
        try default_scalar_argument(source, shape, parameters, item, scalar)
        return
    }
    let present(expected_enum) = store.enumeration_of(expected) else { throw unsupported_reason(item.span, CheckReason.UnsupportedForwardDefaultArgument) }
    if !item.kind.is(NodeKind.Call) { throw unsupported_reason(item.span, CheckReason.UnsupportedForwardDefaultEnumConstructor) }
    let callee = node(parsed, child(parsed, item, 0u32))
    if !callee.kind.is(NodeKind.Field) { throw unsupported_reason(callee.span, CheckReason.UnsupportedForwardDefaultEnumConstructor) }
    let identifier = node(parsed, child(parsed, callee, 0u32))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedForwardDefaultEnumTarget) }
    let spelling = try name(bytes, parsed, identifier)
    if shape.locals.contains_key(spelling) || scope.names.contains_key(spelling) || scope.constant_names.contains_key(spelling) {
        throw unsupported_reason(identifier.span, CheckReason.UnsupportedForwardDefaultEnumTarget)
    }
    let nominal = if let present(target) = scope.type_names.get(spelling) { present(*target) }
        else if let present(binding) = scope.imports.get(spelling), binding.function.is_none() && binding.constant.is_none() {
            binding.nominal
        } else { none }
    let present(NominalType.Enumeration(actual_enum)) = nominal else { throw unsupported_reason(identifier.span, CheckReason.UnsupportedForwardDefaultEnumTarget) }
    if !actual_enum.is(expected_enum) {
        throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
    }
    let enumeration = read declarations[actual_enum.module_index].enumerations[actual_enum.index]
    if !enumeration.copyable || !enumeration.regions.is_empty() || !enumeration.has_payloads {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedForwardDefaultEnumTarget)
    }
    let member = node(parsed, child(parsed, callee, 1u32))
    let present(ordinal) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    let fields = read enumeration.variants[*ordinal].types
    let arguments = node(parsed, child(parsed, item, 1u32))
    if fields.len() != (arguments.children.end - arguments.children.begin) as usize {
        throw CheckError(CheckPhase.Type, item.span, "enum constructor has the wrong number of payload arguments")
    }
    for index in 0usize..fields.len() {
        let argument = node(parsed, child(parsed, arguments, index as u32))
        let present(scalar) = fields[index].scalar() else { throw unsupported_reason(argument.span, CheckReason.UnsupportedForwardDefaultEnumPayload) }
        try default_scalar_argument(source, shape, parameters, argument, scalar)
    }
}

fn check_forwarding_default(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, interface_index: usize, read contracts: Map<List<u8>, NodeId>, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, result: DataType, error: DataType?): Unit throws CheckError {
    let present(body) = shape.body else { return }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let block = node(parsed, body)
    if shape.region_binder.is_present() { throw unsupported_reason(block.span, CheckReason.UnsupportedForwardDefaultBody) }
    let count = block.children.end - block.children.begin
    if count == 0u32 && result.is_scalar(Scalar.Unit) { return }
    if count != 1u32 { throw unsupported_reason(block.span, CheckReason.UnsupportedForwardDefaultBody) }
    let statement = node(parsed, child(parsed, block, 0u32))
    if statement.kind.is(NodeKind.Boolean) && !statement.semicolon && result.is_scalar(Scalar.Bool) { return }
    let discard = statement.kind.is(NodeKind.Binding)
    let expression = if discard {
        let operation = try operator_span(parsed, statement)
        if statement.children.end - statement.children.begin != 2u32 ||
            !node(parsed, child(parsed, statement, 0u32)).kind.is(NodeKind.PatternWildcard) ||
            read bytes[operation.begin as usize..operation.end as usize] != b"let" {
            throw unsupported_reason(statement.span, CheckReason.UnsupportedForwardDefaultBody)
        }
        node(parsed, child(parsed, statement, 1u32))
    } else {
        if statement.semicolon { throw unsupported_reason(statement.span, CheckReason.UnsupportedForwardDefaultBody) }
        statement
    }
    let propagates = expression.kind.is(NodeKind.Try)
    let call = if propagates { node(parsed, child(parsed, expression, 0u32)) } else { expression }
    if !call.kind.is(NodeKind.Call) { throw unsupported_reason(call.span, CheckReason.UnsupportedForwardDefaultCall) }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Field) || shape.receiver_mode as u32 == interfaces.Receiver.Static as u32 {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedForwardDefaultCall)
    }
    let subject = node(parsed, child(parsed, callee, 0u32))
    if !subject.kind.is(NodeKind.Name) || (try name(bytes, parsed, subject)).as_slice() != b"self" {
        throw unsupported_reason(subject.span, CheckReason.UnsupportedForwardDefaultReceiver)
    }
    let method = node(parsed, child(parsed, callee, 1u32))
    let method_name = try name(bytes, parsed, method)
    var found_target: (usize, NodeId)? = none
    if let present(t) = contracts.get(method_name) {
        found_target = present((owner, *t))
    } else {
        var queue = List<(usize, usize)>()
        for edge in declarations[owner].interfaces.parents(interface_index) {
            queue.push((edge.contract.module_index, edge.contract.index))
        }
        var qi = 0usize
        while qi < queue.len() && found_target.is_none() {
            let (pm, pi) = queue[qi]
            qi += 1usize
            if let present(pcontracts) = declarations[pm].interfaces.typed_methods(pi),
                let present(t) = pcontracts.get(method_name) {
                found_target = present((pm, *t))
                break
            }
            for edge in declarations[pm].interfaces.parents(pi) {
                queue.push((edge.contract.module_index, edge.contract.index))
            }
        }
    }
    let present((called_owner, target_node)) = found_target else {
        throw CheckError(CheckPhase.Type, method.span, "method is not declared by this interface")
    }
    let called_source = source_file(sources, called_owner)
    let called = try interfaces.method_shape(called_source.bytes.as_slice(), called_source.syntax, node(called_source.syntax, target_node))
    if called.receiver_mode as u32 == interfaces.Receiver.Static as u32 ||
        called.receiver_mode as u32 == interfaces.Receiver.Take as u32 || called.unsafe_call ||
        called.region_binder.is_present() {
        throw unsupported_reason(method.span, CheckReason.UnsupportedForwardDefaultTarget)
    }
    if called.receiver_mode as u32 == interfaces.Receiver.Mut as u32 &&
        shape.receiver_mode as u32 != interfaces.Receiver.Mut as u32 {
        throw CheckError(CheckPhase.Ownership, subject.span, "mutable method requires mutable self")
    }
    let (expected, returned, called_error, result_source) = try typed_interface_signature(store, sources, declarations, layouts, mounts, libraries,
        called_owner, none, called)
    if result_source.is_present() { throw unsupported_reason(expression.span, CheckReason.UnsupportedForwardDefaultResult) }
    if let present(effect) = called_error {
        if !propagates || error.is_none() || !effect.is(error.or_panic()) {
            throw CheckError(CheckPhase.Effects, expression.span, "propagated error must match the declared throws type")
        }
    } else if propagates {
        throw CheckError(CheckPhase.Effects, expression.span, "try/capture requires a typed throwing expression")
    }
    if (discard && !result.is_scalar(Scalar.Unit)) || (!discard && !result.is(returned)) {
        throw CheckError(CheckPhase.Type, statement.span, "default body does not match the declared result type")
    }
    if discard {
        if !returned.scalar().is_present() && store.enumeration_of(returned).is_none() {
            throw unsupported_reason(statement.span, CheckReason.UnsupportedForwardDefaultDiscard)
        }
    }
    let arguments = node(parsed, child(parsed, call, 1u32))
    if (arguments.children.end - arguments.children.begin) as usize != expected.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    for index in 0usize..expected.len() {
        try check_forward_argument(store, source, declarations[owner], declarations, shape, parameters,
            node(parsed, child(parsed, arguments, index as u32)), expected[index])
    }
}

internal fn check_safe_typed_contracts(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let package_index = sources[owner].package_index
        var is_library = false
        for root in libraries {
            if sources[root.value].package_index == package_index { is_library = true; break }
        }
        if is_library { continue }
        let table = read declarations[owner].interfaces
        for index in 0usize..table.declaration_count() {
            if table.is_unsafe(index) || table.is_generic(index) { continue }
            let present(contracts) = table.typed_methods(index) else { continue }
            let source = source_file(sources, owner)
            let methods_ordered = interfaces.source_ordered(contracts)
            for methods_position in 0usize..methods_ordered.len() {
                let method = methods_ordered[methods_position]
                let member = node(source.syntax, method)
                let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
                let _ = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
                if (try table.family_projection(index, source.bytes.as_slice(), source.syntax,
                    node(source.syntax, shape.result), shape.region_binder)).is_present() {
                    if shape.body.is_present() { throw unsupported_reason(member.span, CheckReason.UnsupportedFamilyDefaultBody) }
                    let _ = try family_method_error(store, sources, declarations, layouts, mounts, libraries, owner, shape)
                    continue
                }
                if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 {
                    // A by-value receiver needs a sized `Self`, from the header or a method `where` clause.
                    if !table.sized_bound(index) && shape.constraints.is_none() && shape.type_binder.is_none() {
                        throw CheckError(CheckPhase.Type,
                            super.super.declaration.declaration_syntax.function_keyword_span(source.bytes.as_slice(), source.syntax, member),
                            "interface's 'Self' is unsized unless declared 'interface Name: Sized'")
                    }
                    if shape.type_binder.is_present() {
                        let _ = try consuming_generic_default(sources, declarations, mounts, libraries,
                            interfaces.InterfaceId(owner, index), shape)
                    } else if (try consuming_associated_slot(source, table, index, shape)).is_none() {
                        try check_consuming_default(sources, declarations, mounts, libraries, owner, shape)
                    }
                    continue
                }
                if shape.type_binder.is_present() { continue }
                let (parameters, result, error, result_source) = try typed_interface_signature(store, sources, declarations, layouts, mounts, libraries,
                    owner, none, shape)
                if result_source.is_present() {
                    if let present(body) = shape.body {
                        let block = node(source.syntax, body)
                        if block.children.end - block.children.begin != 1u32 { throw unsupported_reason(block.span, CheckReason.UnsupportedSourcedDefaultBody) }
                        let statement = node(source.syntax, child(source.syntax, block, 0u32))
                        if !statement.kind.is(NodeKind.Unary) || statement.semicolon { throw unsupported_reason(statement.span, CheckReason.UnsupportedSourcedDefaultBody) }
                        let access = try operator_span(source.syntax, statement)
                        let operand = node(source.syntax, ungroup(source.syntax, child(source.syntax, statement, 0u32)))
                        let bytes = source.bytes.as_slice()
                        if read bytes[access.begin as usize..access.end as usize] != b"mut" ||
                            !operand.kind.is(NodeKind.Name) ||
                            read bytes[operand.span.begin as usize..operand.span.end as usize] != b"self" {
                            throw CheckError(CheckPhase.Region, statement.span, "returned mutable place must come from the receiver")
                        }
                    }
                    continue
                }
                try check_forwarding_default(store, sources, declarations, layouts, mounts, libraries, owner, index, contracts, shape,
                    parameters, result, error)
            }
        }
    }
}

fn check_abstract_enum_arm(read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, enumeration: EnumId, binding: NodeId?, branch: NodeId): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let value = node(parsed, ungroup(parsed, branch))
    if value.kind.is(NodeKind.Boolean) { return }
    if !value.kind.is(NodeKind.Call) { throw unsupported_reason(value.span, CheckReason.UnsupportedAbstractEnumDefault) }
    let callee = node(parsed, child(parsed, value, 0u32))
    if !callee.kind.is(NodeKind.Field) { throw unsupported_reason(callee.span, CheckReason.UnsupportedAbstractEnumDefault) }
    let subject = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !subject.kind.is(NodeKind.Name) { throw unsupported_reason(subject.span, CheckReason.UnsupportedAbstractEnumDefault) }
    let present(pattern) = binding else {
        throw CheckError(CheckPhase.Name, subject.span, "unresolved default method value")
    }
    if (try name(bytes, parsed, subject)) != (try name(bytes, parsed, node(parsed, pattern))) {
        throw CheckError(CheckPhase.Name, subject.span, "unresolved default method value")
    }
    let member = node(parsed, child(parsed, callee, 1u32))
    let present(method) = try visible_inherent_method(sources, declarations, owner, InherentOwner.Enumeration(enumeration), member, true) else {
        throw CheckError(CheckPhase.Type, member.span, "unknown enum receiver method")
    }
    let scope = read declarations[method.module_index]
    let present(index) = scope.definition_ids[method.index] else { throw unsupported_reason(member.span, CheckReason.UnsupportedAbstractEnumMethod) }
    let function = read scope.functions[index]
    let arguments = node(parsed, child(parsed, value, 1u32))
    if (arguments.children.end - arguments.children.begin) as usize + 1usize != function.parameters.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    if arguments.children.begin != arguments.children.end || function.unsafe_call || function.error.is_present() {
        throw unsupported_reason(value.span, CheckReason.UnsupportedAbstractEnumMethod)
    }
    if !function.result.is_scalar(Scalar.Bool) {
        throw CheckError(CheckPhase.Type, value.span, "default body does not match the declared result type")
    }
}

fn check_abstract_optional_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, enumeration: EnumId, item: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var succeeded = false
    var failed = false
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let pattern = node(parsed, child(parsed, arm, 0u32))
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedAbstractOptionalPattern) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let absent = try optional_pattern(spelling, arity, pattern.span)
        if (absent && failed) || (!absent && succeeded) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if absent { failed = true } else { succeeded = true }
        let binding = if absent { none } else {
            let id = child(parsed, pattern, 1u32)
            let payload = node(parsed, id)
            if payload.kind.is(NodeKind.Name) { present(id) }
            else if payload.kind.is(NodeKind.PatternWildcard) { none }
            else { throw unsupported_reason(payload.span, CheckReason.UnsupportedAbstractOptionalPattern) }
        }
        try check_abstract_enum_arm(sources, declarations, owner, enumeration, binding, child(parsed, arm, 1u32))
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match") }
}

// `require_sized(self)` in a default body: a generic parameter without `unsized` requires a Sized
// argument, and an interface's Self is not known to be Sized.
fn self_passed_as_sized(read store: nylon_types.TypeStore, read bytes: [u8], read parsed: nylon_syntax.Parsed,
    read declarations: List<Declarations>, owner: usize, call: SyntaxNode): bool throws CheckError {
    let scope = read declarations[owner]
    if !call.kind.is(NodeKind.Call) || call.children.end - call.children.begin != 2u32 { return false }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, callee)
    let present(index) = scope.names.get(spelling) else { return false }
    if *index >= scope.function_headers.len() { return false }
    let present(signature) = scope.function_headers[*index].generics.as_view() else { return false }
    let arguments = node(parsed, child(parsed, call, 1u32))
    for position in arguments.children.begin..arguments.children.end {
        let argument = node(parsed, ungroup(parsed, parsed.children[position as usize]))
        if !argument.kind.is(NodeKind.Name) || read bytes[argument.span.begin as usize..argument.span.end as usize] != b"self" { continue }
        let at = (position - arguments.children.begin) as usize
        if at >= signature.parameters.len() { continue }
        let GenericType.Store(tid) = signature.parameters[at] else { continue }
        var slot = signature.bounds.len()
        if let present(found) = store.generic_param_slot(tid) { slot = found }
        else if let present(found) = store.read_generic_param_slot(tid) { slot = found }
        if slot < signature.bounds.len() && !signature.bounds[slot].unsized { return true }
    }
    false
}

internal fn check_abstract_interface_defaults(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let table = read declarations[owner].interfaces
        if !table.has_interfaces() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for index in 0usize..table.declaration_count() {
            var methods = table.abstract_methods(index).values()
            while let present(method) = methods.next() {
                let annotation = node(parsed, method.shape.result)
                if annotation.kind.is(NodeKind.TypeName) &&
                    read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" { continue }
                let result = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true)
                if !result.is_scalar(Scalar.Bool) && !result.is_scalar(Scalar.Unit) {
                    let present(nylon_types.CopyPayload.Enumeration(_)) = store.optional_payload_of(result) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedAbstractDefaultResult) }
                }
                let present(body) = method.shape.body else { continue }
                let block = node(parsed, body)
                if block.children.end - block.children.begin != 1u32 { throw unsupported_reason(block.span, CheckReason.UnsupportedAbstractDefaultResult) }
                let statement = child(parsed, block, 0u32)
                let initial = node(parsed, statement)
                if initial.semicolon { throw unsupported_reason(initial.span, CheckReason.UnsupportedAbstractDefaultResult) }
                var value = node(parsed, ungroup(parsed, statement))
                if !result.is_scalar(Scalar.Bool) {
                    let sized_self = try self_passed_as_sized(store, bytes, parsed, declarations, owner, value)
                    if sized_self && result.is_scalar(Scalar.Unit) {
                        throw CheckError(CheckPhase.Type, value.span, "interface Self does not satisfy Sized")
                    }
                    throw unsupported_reason(value.span, CheckReason.UnsupportedAbstractDefaultResult)
                }
                while value.kind.is(NodeKind.Unary) {
                    let span = try operator_span(parsed, value)
                    if read bytes[span.begin as usize..span.end as usize] != b"!" { throw unsupported_reason(span, CheckReason.UnsupportedAbstractDefaultUnary) }
                    value = node(parsed, ungroup(parsed, child(parsed, value, 0u32)))
                }
                if value.kind.is(NodeKind.Boolean) { continue }
                let matching = value.kind.is(NodeKind.Match)
                let call = if matching {
                    if value.operation.is_present() { throw unsupported_reason(value.span, CheckReason.UnsupportedAbstractDefaultMatch) }
                    node(parsed, ungroup(parsed, child(parsed, value, 0u32)))
                } else { value }
                let returned = node(parsed, try table.abstract_read_call(index, bytes, parsed, method, call))
                let ty = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, returned, true, true)
                if matching, let present(nylon_types.CopyPayload.Enumeration(enumeration)) = store.optional_payload_of(ty) {
                    try check_abstract_optional_default(sources, declarations, owner, enumeration, value)
                } else if matching || !ty.is_scalar(Scalar.Bool) {
                    throw CheckError(CheckPhase.Type, value.span, "default body does not match the declared result type")
                }
            }
        }
    }
}
