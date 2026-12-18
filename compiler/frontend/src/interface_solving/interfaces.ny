import alloc.hash_map.{ Map, Set }
import core.iter.Iterator
import alloc.vec.List
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking }
import super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, Function, FunctionId, ModuleVisibility, child, explicit_receiver, item_visibility, name, node, receiver_borrow_payload,
    primitive_scalar, scalar_type, signature_syntax, ungroup }
import super.super.syntax_access.unsupported_reason

copy enum ContractType { Concrete(Scalar), Argument(usize), Associated(usize) }
copy enum ContractResult { Value(ContractType), Nominal(usize), ReceiverBorrow(usize) }
pub copy enum Target { Scalar(Scalar), Product(ProductId), Enumeration(EnumId) }
pub copy type InterfaceId { pub module_index: usize; pub index: usize }

pub fn same_associated_type(left: Pointee, right: Pointee): bool {
    let (left_kind, left_owner, left_index) = left.identity_key()
    let (right_kind, right_owner, right_index) = right.identity_key()
    left_kind == right_kind && left_owner == right_owner && left_index == right_index
}
alias InstanceKey = (u8, usize, usize, List<(usize, usize, usize)>)

extend Target {
    pub fn pointee(): Pointee {
        match self {
            Target.Scalar(scalar) => Pointee.Scalar(scalar),
            Target.Product(id) => Pointee.Product(id),
            Target.Enumeration(id) => Pointee.Enumeration(id)
        }
    }

    fn key(read arguments: [Pointee]): InstanceKey {
        var values = List<(usize, usize, usize)>()
        for argument in arguments { values.push(argument.identity_key()) }
        match self {
            Target.Scalar(scalar) => (0u8, scalar as usize, 0usize, take values),
            Target.Product(id) => (1u8, id.module_index, id.index, take values),
            Target.Enumeration(id) => (2u8, id.module_index, id.index, take values)
        }
    }
}

extend ContractType {
    fn instantiate(read instance: Instance): Pointee {
        match self {
            ContractType.Concrete(scalar) => Pointee.Scalar(scalar),
            ContractType.Argument(index) => instance.arguments[index],
            ContractType.Associated(index) => instance.associated_type(index)
        }
    }
}

pub copy enum ContractParameter { Value(Scalar), Read(Scalar), ReadSelf, ValueSelf, ReadArgument(usize), ImplicitArgument(usize), ReadAssociated(usize), ImplicitAssociated(usize) }

pub fn witness_value(read store: nylon_types.TypeStore, ty: Pointee): DataType {
    store.pointee_value_type(ty)
}

pub type Contract {
    has_receiver: bool
    result: ContractResult
    pub parameters: List<ContractParameter>
}

extend Contract {
    pub fn borrows_receiver(): bool {
        if let ContractResult.ReceiverBorrow(_) = self.result { true } else { false }
    }
}

pub copy enum Receiver { Static, Read, Mut, Take }
pub copy enum InstanceMethod { Concrete(FunctionId), Generic(NodeId, usize, usize) }

pub type MethodShape {
    pub attributes: u32
    pub receiver_mode: Receiver
    pub unsafe_call: bool
    pub name: List<u8>
    pub region_binder: NodeId?
    pub type_binder: NodeId?
    pub receiver_annotation: NodeId?
    pub parameters: List<NodeId>
    pub result: NodeId
    pub error: NodeId?
    pub constraints: NodeId?
    pub body: NodeId?
    pub locals: Map<List<u8>, usize>
}

pub fn method_shape(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): MethodShape throws CheckError {
    if !item.kind.is(NodeKind.Function) { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape) }
    let count = item.children.end - item.children.begin
    var offset = 0u32
    while offset < count {
        let attribute = node(parsed, child(parsed, item, offset))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"inline" {
            throw unsupported_reason(attribute.span, CheckReason.UnsupportedInterfaceMethodAttribute)
        }
        offset += 1u32
    }
    let attributes = offset
    let static_mode = Receiver.Static as u32
    var receiver_mode = Receiver.Read
    var unsafe_call = false
    while offset < count {
        let part = node(parsed, child(parsed, item, offset))
        if !part.kind.is(NodeKind.Modifier) { break }
        let spelling = read bytes[part.span.begin as usize..part.span.end as usize]
        if spelling == b"unsafe" && !unsafe_call { unsafe_call = true }
        else if spelling == b"const" || spelling == b"async" {}
        else if (spelling == b"mut" || spelling == b"static" || spelling == b"take") &&
            receiver_mode as u32 == Receiver.Read as u32 {
            receiver_mode = if spelling == b"mut" { Receiver.Mut }
                else if spelling == b"take" { Receiver.Take } else { Receiver.Static }
        } else { throw unsupported_reason(part.span, CheckReason.UnsupportedInterfaceMethodModifier) }
        offset += 1u32
    }
    if count < offset + 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape) }
    let prefix = node(parsed, child(parsed, item, offset + 1u32))
    let generic = prefix.kind.is(NodeKind.GenericParameters)
    let (region_binder, type_binder) = if generic {
        let param_count = prefix.children.end - prefix.children.begin
        if param_count == 1u32 {
            let id = child(parsed, prefix, 0u32)
            let parameter = node(parsed, id)
            if let present(token) = parameter.operation {
                let marker = parsed.tokens[token as usize].span
                if read bytes[marker.begin as usize..marker.end as usize] == b"region" &&
                    parameter.children.end - parameter.children.begin == 1u32 {
                    (present(child(parsed, parameter, 0u32)), none)
                } else { (none, none) }
            } else {
                (none, present(id))
            }
        } else { (none, present(child(parsed, item, offset + 1u32))) }
    } else { (none, none) }
    let extra = generic as u32
    if count < offset + 3u32 + extra { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape) }
    let list = node(parsed, child(parsed, item, offset + 1u32 + extra))
    let explicit = try explicit_receiver(bytes, parsed, list, receiver_mode as u32 != Receiver.Read as u32)
    let receiver_annotation = if let present((annotation, access)) = explicit {
        receiver_mode = access
        present(annotation)
    } else { none }
    let (spelling, result, parameters, locals) = try signature_syntax(bytes, parsed, item, offset,
        extra, receiver_mode as u32 != static_mode, receiver_annotation.is_present())
    var error: NodeId? = none
    var constraints: NodeId? = none
    var body: NodeId? = none
    offset += 3u32 + extra
    if offset < count {
        let part = node(parsed, child(parsed, item, offset))
        if part.kind.is(NodeKind.TypeEffect) {
            if part.children.end - part.children.begin != 1u32 { throw unsupported_reason(part.span, CheckReason.UnsupportedInterfaceMethodResult) }
            error = present(child(parsed, part, 0u32))
            offset += 1u32
        }
    }
    if offset < count && node(parsed, child(parsed, item, offset)).kind.is(NodeKind.Constraints) {
        constraints = present(child(parsed, item, offset))
        offset += 1u32
    }
    if offset < count {
        let id = child(parsed, item, offset)
        if !node(parsed, id).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodBody) }
        body = present(id)
        offset += 1u32
    }
    if offset != count { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape) }
    MethodShape(attributes, receiver_mode, unsafe_call, take spelling, region_binder, type_binder, receiver_annotation,
        take parameters, result, error, constraints, body, take locals)
}

// `constant` marks a `const N: T` parameter, which takes a constant argument; `copy_bound` a
// type parameter declared with a `Copy` bound.
copy enum InterfaceDefaultArgument { Self, Parameter(usize), Scalar(Scalar), Deferred(NodeId), Resolved(Pointee) }
copy type InterfaceParameter { unsized_allowed: bool; self_default: bool; constant: bool; copy_bound: bool; default: InterfaceDefaultArgument? }

extend InterfaceParameter {
    fn defaulted(): bool { self.default.is_present() }
}
pub type AbstractReadMethod { pub declaration: NodeId; pub shape: MethodShape; pub parameters: List<usize> }

// Map iteration follows key hashes, which differ between the seed-built and the
// self-built compiler; walking methods in source order keeps output identical.
pub fn source_ordered(read methods: Map<List<u8>, NodeId>): List<NodeId> {
    var ordered = List<NodeId>()
    var entries = methods.values()
    while let present(method) = entries.next() {
        let id = *method
        var at = ordered.len()
        while at > 0usize && ordered[at - 1usize].index > id.index { at -= 1usize }
        ordered.insert(at, id)
    }
    ordered
}

// Names of abstract methods, in declaration order (see source_ordered).
pub fn source_ordered_names(read methods: Map<List<u8>, AbstractReadMethod>): List<List<u8>> {
    var ids = List<NodeId>()
    var names = List<List<u8>>()
    var entries = methods.values()
    while let present(method) = entries.next() {
        let id = method.declaration
        var at = ids.len()
        while at > 0usize && ids[at - 1usize].index > id.index { at -= 1usize }
        ids.insert(at, id)
        names.insert(at, method.shape.name.as_slice().to_vec())
    }
    names
}
pub type Parent { pub contract: InterfaceId; pub arguments: List<usize>; pub concrete: Map<usize, Pointee>; pub span: Span }

pub fn parent_instance_arguments(read edge: Parent, target: Target, read child_arguments: [Pointee],
    self_slot: usize): List<Pointee>? {
    var arguments = List<Pointee>()
    for position in 0usize..edge.arguments.len() {
        if let present(pointee) = edge.concrete.get(position) { arguments.push(*pointee) }
        else if edge.arguments[position] == self_slot { arguments.push(target.pointee()) }
        else if edge.arguments[position] < child_arguments.len() {
            let argument = child_arguments[edge.arguments[position]]
            arguments.push(argument)
        }
        else { return none }
    }
    present(take arguments)
}

pub fn interface_argument_key(read arguments: [Pointee]): List<(usize, usize, usize)> {
    var key = List<(usize, usize, usize)>()
    for argument in arguments { key.push(argument.identity_key()) }
    key
}

pub fn copy_interface_arguments(read arguments: [Pointee]): List<Pointee> {
    var copied = List<Pointee>()
    for argument in arguments { copied.push(argument) }
    copied
}

type Interface {
    visibility: ModuleVisibility
    unsafe_interface: bool
    parameters: List<InterfaceParameter>
    parameter_names: Map<List<u8>, usize>
    methods: Map<List<u8>, Contract>
    typed_methods: Map<List<u8>, NodeId>
    abstract_methods: Map<List<u8>, AbstractReadMethod>
    consuming_methods: Map<List<u8>, NodeId>
    generic_methods: Map<List<u8>, NodeId>
    associated: Map<List<u8>, usize>
    associated_families: List<bool>
    associated_family_binders: List<NodeId?>
    associated_bounds: List<(usize, NodeId)>
    associated_defaults: List<NodeId?>
    associated_default_values: List<AssociatedDefaultValue?>
    ordinary: Map<InstanceKey, usize>
    fallbacks: Map<InstanceKey, usize>
    parent_annotations: List<NodeId>
    parents: List<Parent>
    static_bound: bool
    sized_bound: bool
    // Every method declaration in source order (the erased shape's slot order).
    method_declarations: List<NodeId>
    constants: Map<List<u8>, NodeId>
}

pub fn unsafe_extension(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem): bool {
    let item = node(parsed, declaration.id)
    let first = node(parsed, child(parsed, item, declaration.offset))
    first.kind.is(NodeKind.Modifier) && read bytes[first.span.begin as usize..first.span.end as usize] == b"unsafe"
}

copy enum AssociatedValue { Deferred(NodeId), Default(usize, NodeId), Resolved(Pointee), ReadProduct(ProductId), BorrowedText }
copy enum AssociatedDefaultValue { Self, Scalar(Scalar) }

type Instance {
    target: Target
    arguments: List<Pointee>
    types: List<AssociatedValue?>
    methods: Map<List<u8>, FunctionId>
    inherited_methods: Map<List<u8>, FunctionId>
}

extend Instance {
    fn associated_type(index: usize): Pointee {
        if let present(AssociatedValue.ReadProduct(id)) = self.types[index] { return Pointee.Product(id) }
        if let present(AssociatedValue.BorrowedText) = self.types[index] { return Pointee.Optional(nylon_types.CopyPayload.Text) }
        let present(AssociatedValue.Resolved(ty)) = self.types[index] else { panic("unresolved interface associated type") }
        ty
    }

    fn scalar_associated_type(index: usize, span: Span): Scalar throws CheckError {
        let present(AssociatedValue.Resolved(Pointee.Scalar(scalar))) = self.types[index] else {
            throw unsupported_reason(span, CheckReason.UnsupportedInterfaceAssociatedType)
        }
        scalar
    }

    fn satisfies(read equalities: Map<usize, Pointee>): bool {
        for equality in equalities {
            if !same_associated_type(self.associated_type(equality.key), equality.value) { return false }
        }
        true
    }
}

pub type Implementation {
    pub definition: InterfaceId
    pub target: Target
    pub index: usize
    pub members: SyntaxNode
    pub span: Span
}

pub type Table {
    names: Map<List<u8>, usize>
    declarations: List<Interface>
    instances: List<Instance>
    result_annotations: List<(NodeId, bool)>
    nominal_results: List<DataType>
}

extend Interface {
    fn complete_arguments(target: Target, mut arguments: List<Pointee>, span: Span): Unit throws CheckError {
        let supplied = arguments.len()
        if supplied > self.parameters.len() {
            throw CheckError(CheckPhase.Type, span, "incorrect number of interface type arguments")
        }
        for index in 0usize..self.parameters.len() {
            let parameter = self.parameters[index]
            if index == arguments.len(), let present(value) = parameter.default {
                let argument = match value {
                    InterfaceDefaultArgument.Self => target.pointee(),
                    InterfaceDefaultArgument.Parameter(slot) => arguments[slot],
                    InterfaceDefaultArgument.Scalar(scalar) => Pointee.Scalar(scalar),
                    InterfaceDefaultArgument.Resolved(pointee) => pointee,
                    InterfaceDefaultArgument.Deferred(_) => { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceParameter) }
                }
                arguments.push(argument)
            }
            if index < arguments.len() && (parameter.unsized_allowed || parameter.self_default) {
                if let Pointee.Scalar(scalar) = arguments[index], !scalar.has_scalar_storage() && !scalar.is(Scalar.Unit) && !scalar.is(Scalar.Never) {
                    throw unsupported_reason(span, CheckReason.UnsupportedInterfaceParameter)
                }
            }
        }
        if self.parameters.len() != arguments.len() {
            throw CheckError(CheckPhase.Type, span, "incorrect number of interface type arguments")
        }
    }

    static fn abstract_read_method(read bytes: [u8], read parsed: Parsed, declaration: NodeId,
        read generics: Map<List<u8>, usize>): AbstractReadMethod throws CheckError {
        let member = node(parsed, declaration)
        let shape = try method_shape(bytes, parsed, member)
        if shape.attributes != 0u32 || shape.unsafe_call ||
            (shape.receiver_mode as u32 != Receiver.Read as u32 && shape.receiver_mode as u32 != Receiver.Mut as u32 &&
                shape.receiver_mode as u32 != Receiver.Static as u32) ||
            shape.receiver_annotation.is_present() || shape.region_binder.is_present() || shape.type_binder.is_present() ||
            shape.error.is_present() || shape.constraints.is_present() {
            throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceMethodShape)
        }
        var parameters = List<usize>()
        for id in shape.parameters.as_slice() {
            let parameter = node(parsed, id)
            if parameter.children.end - parameter.children.begin != 2u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter) }
            if let present(operation) = parameter.operation {
                let span = parsed.tokens[operation as usize].span
                let mode = read bytes[span.begin as usize..span.end as usize]
                if mode != b"read" && mode != b"mut" && mode != b"take" { throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter) }
            }
            let annotation = node(parsed, child(parsed, parameter, 1u32))
            let spelling = try name(bytes, parsed, try type_identifier(parsed, annotation))
            if spelling.as_slice() == b"Self" { parameters.push(generics.len()) }
            else if let present(slot) = generics.get(spelling) { parameters.push(*slot) }
            else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodParameter) }
        }
        AbstractReadMethod(declaration, take shape, take parameters)
    }

    fn selected(read key: InstanceKey, span: Span): usize throws CheckError {
        if let present(index) = self.ordinary.get(key) { return *index }
        if let present(index) = self.fallbacks.get(key) { return *index }
        throw CheckError(CheckPhase.Type, span, "unsatisfied interface obligation: type does not implement this interface",
            super.super.CheckReason.UnsatisfiedInterface)
    }
}

fn type_identifier(read parsed: Parsed, annotation: SyntaxNode): SyntaxNode throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceType)
    }
    let identifier = node(parsed, child(parsed, annotation, 0u32))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedInterfaceType) }
    identifier
}

fn associated_region_binder(read bytes: [u8], read parsed: Parsed, binder: SyntaxNode): bool throws CheckError {
    if binder.children.end - binder.children.begin == 1u32 {
        let parameter = node(parsed, child(parsed, binder, 0u32))
        if let present(operation) = parameter.operation {
            let span = parsed.tokens[operation as usize].span
            if read bytes[span.begin as usize..span.end as usize] == b"region" &&
                parameter.children.end - parameter.children.begin == 1u32 {
                return true
            }
        }
    }
    false
}

fn application(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode
): (List<u8>, List<Pointee>, Map<List<u8>, NodeId>) throws CheckError {
    var types = List<Pointee>()
    var equalities = Map<List<u8>, NodeId>()
    var head = annotation
    if annotation.kind.is(NodeKind.TypeApply) {
        head = node(parsed, child(parsed, annotation, 0u32))
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        for index in arguments.children.begin..arguments.children.end {
            let argument = node(parsed, parsed.children[index as usize])
            if argument.kind.is(NodeKind.TypeRegionArgument) { continue }
            if argument.kind.is(NodeKind.TypeArgument) && !argument.operation.is_present() &&
                argument.children.end - argument.children.begin == 1u32 {
                let scalar = try scalar_type(bytes, node(parsed, child(parsed, argument, 0u32)))
                types.push(Pointee.Scalar(scalar))
                continue
            }
            if argument.kind.is(NodeKind.TypeArgument) && argument.children.end - argument.children.begin == 2u32 {
                let member = node(parsed, child(parsed, argument, 0u32))
                let rhs = child(parsed, argument, 1u32)
                let assoc_name = try name(bytes, parsed, member)
                if equalities.insert(take assoc_name, rhs).is_present() {
                    throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                }
                continue
            }
            throw unsupported_reason(argument.span, CheckReason.UnsupportedInterfaceType)
        }
    }
    (try name(bytes, parsed, try type_identifier(parsed, head)), take types, take equalities)
}

fn contract_type(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read generics: Map<List<u8>, usize>, read associated: Map<List<u8>, usize>): ContractType throws CheckError {
    if let present(index) = try self_associated(bytes, parsed, annotation, associated) {
        return ContractType.Associated(index)
    }
    let identifier = try type_identifier(parsed, annotation)
    let spelling = try name(bytes, parsed, identifier)
    if spelling.as_slice() == b"Self" {
        throw CheckError(CheckPhase.Type, annotation.span, "by-value interface Self requires a Sized bound")
    }
    if let present(index) = generics.get(spelling) { return ContractType.Argument(*index) }
    ContractType.Concrete(try scalar_type(bytes, annotation))
}

fn self_associated(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read associated: Map<List<u8>, usize>): usize? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 2u32 {
        return none
    }
    let head = node(parsed, child(parsed, annotation, 0u32))
    if (try name(bytes, parsed, head)).as_slice() != b"Self" { return none }
    let identifier = node(parsed, child(parsed, annotation, 1u32))
    let spelling = try name(bytes, parsed, identifier)
    let present(index) = associated.get(spelling) else {
        throw CheckError(CheckPhase.Name, identifier.span, "associated type is not declared by this interface")
    }
    present(*index)
}

fn method_signature(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, definition: bool
): (bool, List<u8>, NodeId, List<NodeId>, Map<List<u8>, usize>) throws CheckError {
    if !item.kind.is(NodeKind.Function) || item.children.begin == item.children.end {
        throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape)
    }
    let modifier = node(parsed, child(parsed, item, 0u32))
    let static_method = modifier.kind.is(NodeKind.Modifier) &&
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"static"
    if !(static_method || modifier.kind.is(NodeKind.Name)) ||
        item.children.end - item.children.begin != 3u32 + (static_method as u32) + (definition as u32) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodShape)
    }
    let (spelling, result, ids, locals) = try signature_syntax(bytes, parsed, item, static_method as u32, 0u32, !static_method)
    for id in ids.as_slice() {
        let parameter = node(parsed, id)
        if parameter.children.end - parameter.children.begin != 2u32 {
            throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter)
        }
        if let present(operation) = parameter.operation {
            let span = parsed.tokens[operation as usize].span
            if read bytes[span.begin as usize..span.end as usize] != b"read" { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceMethodParameter) }
        }
    }
    (!static_method, take spelling, result, take ids, take locals)
}

extend Table {
    pub static fn new(): Table {
        Table(Map<List<u8>, usize>(), List<Interface>(), List<Instance>(), List<(NodeId, bool)>(), List<DataType>())
    }

    pub fn nominal_result_annotations(): read [(NodeId, bool)] from self { self.result_annotations.as_slice() }

    pub mut fn set_nominal_results(take results: List<DataType>): Unit { self.nominal_results = take results }

    pub fn declaration_count(): usize { self.declarations.len() }

    // The written name of an interface declaration.
    pub fn declaration_name(index: usize): List<u8> {
        var keys = self.names.keys()
        while let present(key) = keys.next() {
            if let present(found) = self.names.get(key.as_slice().to_vec()), *found == index { return key.as_slice().to_vec() }
        }
        List<u8>()
    }

    // The index of the interface declared as `name` in this module.
    pub fn named_index(read name: List<u8>): usize? {
        if let present(found) = self.names.get(name) { present(*found) } else { none }
    }

    pub fn static_bound(index: usize): bool { self.declarations[index].static_bound }

    pub fn sized_bound(index: usize): bool { self.declarations[index].sized_bound }

    pub fn parent_annotations(index: usize): read [NodeId] from self {
        self.declarations[index].parent_annotations.as_slice()
    }

    pub fn parents(index: usize): read [Parent] from self {
        self.declarations[index].parents.as_slice()
    }

    pub mut fn set_parents(index: usize, take parents: List<Parent>, has_static: bool, sized: bool): Unit {
        self.declarations[index].parents = take parents
        self.declarations[index].static_bound = has_static
        self.declarations[index].sized_bound = sized
    }

    pub mut fn declare(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool): (List<u8>, usize) throws CheckError {
        let item = node(parsed, declaration.id)
        var offset = declaration.offset
        let first = node(parsed, child(parsed, item, offset))
        let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
        if first.kind.is(NodeKind.Visibility) { offset += 1u32 }
        let modifier = node(parsed, child(parsed, item, offset))
        let unsafe_interface = modifier.kind.is(NodeKind.Modifier) &&
            read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"unsafe"
        if unsafe_interface { offset += 1u32 }
        let identifier = node(parsed, child(parsed, item, offset))
        if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedInterfaceType) }
        offset += 1u32
        let parameter_list = node(parsed, child(parsed, item, offset))
        var generics = Map<List<u8>, usize>()
        var type_parameters = List<InterfaceParameter>()
        var abstract_parameters = false
        var defaulted = false
        if parameter_list.kind.is(NodeKind.GenericParameters) {
            for index in parameter_list.children.begin..parameter_list.children.end {
                let parameter = node(parsed, parsed.children[index as usize])
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    let word = read bytes[marker.begin as usize..marker.end as usize]
                    if word == b"const" && parameter.children.end > parameter.children.begin {
                        // A constant parameter takes an argument position of its own; arguments are
                        // checked against its kind where implementations are checked.
                        let constant_name = node(parsed, child(parsed, parameter, 0u32))
                        let constant_spelling = try name(bytes, parsed, constant_name)
                        let constant_position = generics.len()
                        if constant_spelling.as_slice() == b"Self" || generics.insert(take constant_spelling, constant_position).is_present() {
                            throw CheckError(CheckPhase.Name, constant_name.span, "duplicate interface type parameter")
                        }
                        if defaulted {
                            throw CheckError(CheckPhase.Type, parameter.span, "required interface type parameter follows a defaulted parameter")
                        }
                        type_parameters.push(InterfaceParameter(false, false, true, false, none))
                        continue
                    }
                    if word != b"region" {
                        throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceParameter)
                    }
                    continue
                }
                let parameter_name = node(parsed, child(parsed, parameter, 0u32))
                let spelling = try name(bytes, parsed, parameter_name)
                let position = generics.len()
                if spelling.as_slice() == b"Self" || generics.insert(take spelling, position).is_present() {
                    throw CheckError(CheckPhase.Name, parameter_name.span, "duplicate interface type parameter")
                }
                var unsized_allowed = false
                var self_default = false
                var copy_bound = false
                var default: InterfaceDefaultArgument? = none
                for part_index in 1u32..parameter.children.end - parameter.children.begin {
                    let part = node(parsed, child(parsed, parameter, part_index))
                    if part.kind.is(NodeKind.Bounds) {
                        for bound_index in part.children.begin..part.children.end {
                            let bound = node(parsed, parsed.children[bound_index as usize])
                            let word = read bytes[bound.span.begin as usize..bound.span.end as usize]
                            if word == b"unsized" {
                                unsized_allowed = true
                            } else if word == b"Copy" {
                                copy_bound = true
                            } else if !bound.kind.is(NodeKind.TypeName) && !bound.kind.is(NodeKind.TypeApply) {
                                throw unsupported_reason(bound.span, CheckReason.UnsupportedInterfaceBound)
                            }
                        }
                    } else if part.kind.is(NodeKind.DefaultType) {
                        let annotation = node(parsed, child(parsed, part, 0u32))
                        if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
                            let identifier = try type_identifier(parsed, annotation)
                            let spelling = try name(bytes, parsed, identifier)
                            if spelling.as_slice() == b"Self" {
                                self_default = true
                                default = present(InterfaceDefaultArgument.Self)
                            } else if let present(slot) = generics.get(spelling), *slot < type_parameters.len() {
                                default = present(InterfaceDefaultArgument.Parameter(*slot))
                            } else if let present(scalar) = primitive_scalar(spelling.as_slice()) {
                                default = present(InterfaceDefaultArgument.Scalar(scalar))
                            } else {
                                default = present(InterfaceDefaultArgument.Deferred(child(parsed, part, 0u32)))
                            }
                        } else {
                            default = present(InterfaceDefaultArgument.Deferred(child(parsed, part, 0u32)))
                        }
                    } else { throw unsupported_reason(part.span, CheckReason.UnsupportedInterfaceParameter) }
                }
                if defaulted && default.is_none() {
                    throw CheckError(CheckPhase.Type, parameter.span, "required interface type parameter follows a defaulted parameter")
                }
                defaulted = default.is_present()
                abstract_parameters = abstract_parameters || unsized_allowed || self_default
                type_parameters.push(InterfaceParameter(unsized_allowed, self_default, false, copy_bound, default))
            }
            offset += 1u32
        }
        var parent_annotations = List<NodeId>()
        var has_sized = false
        let bounds = node(parsed, child(parsed, item, offset))
        if bounds.kind.is(NodeKind.Bounds) {
            for position in bounds.children.begin..bounds.children.end {
                let id = parsed.children[position as usize]
                let bound = node(parsed, id)
                if bound.kind.is(NodeKind.TypeName) && bound.children.end - bound.children.begin == 1u32 {
                    let identifier = node(parsed, child(parsed, bound, 0u32))
                    let spelling = try name(bytes, parsed, identifier)
                    if spelling.as_slice() == b"Sized" { has_sized = true }
                    if generics.contains_key(spelling) { throw unsupported_reason(bound.span, CheckReason.UnsupportedInterfaceBound) }
                }
                parent_annotations.push(id)
            }
            offset += 1u32
        }
        if offset < item.children.end - item.children.begin &&
            node(parsed, child(parsed, item, offset)).kind.is(NodeKind.Constraints) {
            let clause = node(parsed, child(parsed, item, offset))
            for at in clause.children.begin..clause.children.end {
                let entry = node(parsed, parsed.children[at as usize])
                if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
                let subject = node(parsed, child(parsed, entry, 0u32))
                if subject.kind.is(NodeKind.TypeName) &&
                    read bytes[subject.span.begin as usize..subject.span.end as usize] == b"Self" {
                    let list = node(parsed, child(parsed, entry, 1u32))
                    if list.kind.is(NodeKind.Bounds) {
                        for position in list.children.begin..list.children.end {
                            let id = parsed.children[position as usize]
                            let bound = node(parsed, id)
                            if bound.kind.is(NodeKind.TypeName) && bound.children.end - bound.children.begin == 1u32 {
                                let identifier = node(parsed, child(parsed, bound, 0u32))
                                let spelling = try name(bytes, parsed, identifier)
                                if spelling.as_slice() == b"Sized" { has_sized = true }
                            }
                            parent_annotations.push(id)
                        }
                    }
                }
            }
            offset += 1u32
        }
        let members = node(parsed, child(parsed, item, offset))
        if !members.kind.is(NodeKind.Members) {
            throw unsupported_reason(members.span, CheckReason.UnsupportedInterfaceImplementation)
        }
        var associated = Map<List<u8>, usize>()
        var associated_families = List<bool>()
        var associated_family_binders = List<NodeId?>()
        var associated_bounds = List<(usize, NodeId)>()
        var associated_defaults = List<NodeId?>()
        var associated_default_values = List<AssociatedDefaultValue?>()
        for index in members.children.begin..members.children.end {
            let member = node(parsed, parsed.children[index as usize])
            if !member.kind.is(NodeKind.AssociatedType) { continue }
            let count = member.children.end - member.children.begin
            let position = associated.len()
            var offset = 1u32
            var family = false
            var family_binder: NodeId? = none
            if offset < count {
                let part_id = child(parsed, member, offset)
                let part = node(parsed, part_id)
                if part.kind.is(NodeKind.GenericParameters) {
                    family = try associated_region_binder(bytes, parsed, part)
                    family_binder = present(part_id)
                    offset += 1u32
                }
            }
            var default_id: NodeId? = none
            while offset < count {
                let part = node(parsed, child(parsed, member, offset))
                if part.kind.is(NodeKind.Bounds) {
                    associated_bounds.push((position, child(parsed, member, offset)))
                    offset += 1u32
                } else if part.kind.is(NodeKind.Constraints) {
                    offset += 1u32
                } else if part.kind.is(NodeKind.DefaultType) {
                    if part.children.end - part.children.begin != 1u32 { throw unsupported_reason(part.span, CheckReason.UnsupportedInterfaceAssociatedType) }
                    default_id = present(child(parsed, part, 0u32))
                    offset += 1u32
                } else {
                    throw unsupported_reason(part.span, CheckReason.UnsupportedInterfaceAssociatedType)
                }
            }
            let identifier = node(parsed, child(parsed, member, 0u32))
            if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedInterfaceAssociatedType) }
            if associated.insert(try name(bytes, parsed, identifier), position).is_present() {
                throw CheckError(CheckPhase.Name, member.span, "duplicate associated type declaration")
            }
            var default_value: AssociatedDefaultValue? = none
            if let present(id) = default_id {
                let value = node(parsed, id)
                if value.kind.is(NodeKind.TypeName) && value.children.end - value.children.begin == 1u32 {
                    let spelling = read bytes[value.span.begin as usize..value.span.end as usize]
                    if spelling == b"Self" { default_value = present(AssociatedDefaultValue.Self) }
                    else if let present(scalar) = primitive_scalar(spelling) { default_value = present(AssociatedDefaultValue.Scalar(scalar)) }
                }
            }
            associated_families.push(family)
            associated_family_binders.push(family_binder)
            associated_defaults.push(default_id)
            associated_default_values.push(default_value)
        }
        var methods = Map<List<u8>, Contract>()
        var typed_methods = Map<List<u8>, NodeId>()
        var consuming_methods = Map<List<u8>, NodeId>()
        var generic_methods = Map<List<u8>, NodeId>()
        var abstract_methods = Map<List<u8>, AbstractReadMethod>()
        var method_declarations = List<NodeId>()
        abstract_parameters = abstract_parameters && associated.is_empty() && !unsafe_interface
        if abstract_parameters {
            for index in members.children.begin..members.children.end {
                let member = node(parsed, parsed.children[index as usize])
                if !member.kind.is(NodeKind.Function) { continue }
                for position in member.children.begin..member.children.end {
                    let part = node(parsed, parsed.children[position as usize])
                    if part.kind.is(NodeKind.GenericParameters) || part.kind.is(NodeKind.Constraints) ||
                        part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeEffect) ||
                        part.kind.is(NodeKind.TypeSources) || part.kind.is(NodeKind.TypeBorrow) ||
                        part.kind.is(NodeKind.TypeOutcome) ||
                        part.kind.is(NodeKind.TypeErased) || part.kind.is(NodeKind.TypePinned) {
                        abstract_parameters = false
                        break
                    }
                }
                if !abstract_parameters { break }
            }
        }
        var typed = unsafe_interface || (!generics.is_empty() && !abstract_parameters)
        for family in associated_families.as_slice() { typed = typed || family }
        if !typed && generics.is_empty() {
            for index in members.children.begin..members.children.end {
                let member = node(parsed, parsed.children[index as usize])
                if !member.kind.is(NodeKind.Function) { continue }
                for position in member.children.begin..member.children.end {
                    let part = node(parsed, parsed.children[position as usize])
                    if !associated.is_empty() {
                        if part.kind.is(NodeKind.Parameters),
                            let present((_, Receiver.Take)) = try explicit_receiver(bytes, parsed, part, false) {
                            typed = true
                        }
                        if part.kind.is(NodeKind.Block) || part.kind.is(NodeKind.GenericParameters) ||
                            part.kind.is(NodeKind.TypeOptional) || part.kind.is(NodeKind.TypeOutcome) ||
                            part.kind.is(NodeKind.TypeTuple) || part.kind.is(NodeKind.TypeSources) ||
                            part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeErased) ||
                            part.kind.is(NodeKind.TypePinned) || part.kind.is(NodeKind.TypeBorrow) ||
                            part.kind.is(NodeKind.TypePointer) || part.kind.is(NodeKind.TypeSlice) ||
                            (part.kind.is(NodeKind.Modifier) && {
                                let modifier = read bytes[part.span.begin as usize..part.span.end as usize]
                                modifier == b"mut" || modifier == b"take" || modifier == b"static"
                            }) {
                            typed = true
                        }
                        continue
                    }
                    if part.kind.is(NodeKind.TypeEffect) || part.kind.is(NodeKind.Block) ||
                        part.kind.is(NodeKind.GenericParameters) || part.kind.is(NodeKind.TypeApply) ||
                        part.kind.is(NodeKind.TypeOptional) || part.kind.is(NodeKind.TypeOutcome) ||
                        part.kind.is(NodeKind.TypeTuple) ||
                        (part.kind.is(NodeKind.TypeSources) && (try receiver_borrow_payload(bytes, parsed, part)).is_none()) ||
                        part.kind.is(NodeKind.TypeErased) || part.kind.is(NodeKind.TypePinned) ||
                        part.kind.is(NodeKind.TypeBorrow) || part.kind.is(NodeKind.TypePointer) ||
                        part.kind.is(NodeKind.TypeSlice) ||
                        (part.kind.is(NodeKind.Parameters) && {
                            var complex = (try explicit_receiver(bytes, parsed, part, false)).is_present()
                            for p in part.children.begin..part.children.end {
                                let param = node(parsed, parsed.children[p as usize])
                                if param.children.end - param.children.begin >= 2u32 {
                                    let ann = node(parsed, child(parsed, param, param.children.end - param.children.begin - 1u32))
                                    if !ann.kind.is(NodeKind.TypeName) || ann.children.end - ann.children.begin != 1u32 {
                                        complex = true
                                    } else {
                                        let word = read bytes[ann.span.begin as usize..ann.span.end as usize]
                                        if word != b"Self" && primitive_scalar(word).is_none() { complex = true }
                                    }
                                }
                            }
                            complex
                        }) ||
                        (has_sized && part.kind.is(NodeKind.TypeName) &&
                            read bytes[part.span.begin as usize..part.span.end as usize] == b"Self") ||
                        (part.kind.is(NodeKind.Modifier) && {
                            let modifier = read bytes[part.span.begin as usize..part.span.end as usize]
                            modifier == b"mut" || modifier == b"take" || modifier == b"static" || modifier == b"unsafe"
                        }) {
                        typed = true
                    }
                }
            }
        }
        var constants = Map<List<u8>, NodeId>()
        for index in members.children.begin..members.children.end {
            let id = parsed.children[index as usize]
            let member = node(parsed, id)
            if member.kind.is(NodeKind.AssociatedType) { continue }
            if member.kind.is(NodeKind.Constant) {
                var c_offset = 0u32
                let c_children = member.children.end - member.children.begin
                while c_offset < c_children {
                    let part = node(parsed, child(parsed, member, c_offset))
                    if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                    c_offset += 1u32
                }
                if c_offset + 1u32 < c_children {
                    let cname = try name(bytes, parsed, node(parsed, child(parsed, member, c_offset)))
                    let _ = constants.insert(take cname, child(parsed, member, c_offset + 1u32))
                }
                continue
            }
            if member.kind.is(NodeKind.Function) { let declared = id; method_declarations.push(declared) }
            if abstract_parameters {
                let method = try Interface.abstract_read_method(bytes, parsed, id, generics)
                let spelling = method.shape.name.as_slice().to_vec()
                if abstract_methods.insert(take spelling, take method).is_present() {
                    throw CheckError(CheckPhase.Name, member.span, "duplicate interface method")
                }
                continue
            }
            if typed {
                let shape = try method_shape(bytes, parsed, member)
                if shape.attributes != 0u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceMethodAttribute) }
                if shape.receiver_mode as u32 == Receiver.Take as u32 {
                    let method = id
                    if shape.type_binder.is_present() {
                        let _ = generic_methods.insert(shape.name.as_slice().to_vec(), take method)
                    } else if shape.constraints.is_present() && node(parsed, shape.result).kind.is(NodeKind.TypeApply) {
                        let _ = consuming_methods.insert(shape.name.as_slice().to_vec(), take method)
                    }
                }
                if typed_methods.insert(take shape.name, id).is_present() {
                    throw CheckError(CheckPhase.Name, member.span, "duplicate interface method")
                }
                continue
            }
            let (has_receiver, spelling, result, ids, _) = try method_signature(bytes, parsed, member, false)
            let annotation = node(parsed, result)
            let result_type = if let present(payload) = try receiver_borrow_payload(bytes, parsed, annotation) {
                if !has_receiver || !generics.is_empty() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodResult) }
                let slot = self.result_annotations.len()
                self.result_annotations.push((payload, true))
                ContractResult.ReceiverBorrow(slot)
            } else if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 && {
                let candidate = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
                candidate.as_slice() != b"Self" && !generics.contains_key(candidate) &&
                    primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]).is_none()
            } {
                let slot = self.result_annotations.len()
                self.result_annotations.push((result, false))
                ContractResult.Nominal(slot)
            } else { ContractResult.Value(try contract_type(bytes, parsed, annotation, generics, associated)) }
            var parameters = List<ContractParameter>()
            for id in ids.as_slice() {
                let parameter = node(parsed, id)
                let annotation = node(parsed, child(parsed, parameter, 1u32))
                let borrowed = parameter.operation.is_present()
                if read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" {
                    if borrowed {
                        if !has_receiver { throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter) }
                        parameters.push(ContractParameter.ReadSelf)
                    } else {
                        parameters.push(if has_sized { ContractParameter.ValueSelf } else { ContractParameter.ReadSelf })
                    }
                    continue
                }
                let ty = try contract_type(bytes, parsed, annotation, generics, associated)
                match ty {
                    ContractType.Argument(slot) => {
                        parameters.push(if borrowed { ContractParameter.ReadArgument(slot) } else { ContractParameter.ImplicitArgument(slot) })
                    },
                    ContractType.Associated(slot) => {
                        parameters.push(if borrowed { ContractParameter.ReadAssociated(slot) } else { ContractParameter.ImplicitAssociated(slot) })
                    },
                    ContractType.Concrete(scalar) => {
                        if borrowed && !scalar.has_scalar_storage() { throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter) }
                        parameters.push(if borrowed { ContractParameter.Read(scalar) } else { ContractParameter.Value(scalar) })
                    }
                }
            }
            if methods.insert(take spelling, Contract(has_receiver, result_type, take parameters)).is_present() {
                throw CheckError(CheckPhase.Name, member.span, "duplicate interface method")
            }
        }
        let spelling = try name(bytes, parsed, identifier)
        let index = self.declarations.len()
        let slot = index
        if self.names.insert(spelling.as_slice().to_vec(), slot).is_present() {
            throw CheckError(CheckPhase.Name, item.span, "duplicate type")
        }
        self.declarations.push(Interface(visibility, unsafe_interface, take type_parameters, take generics, take methods, take typed_methods,
            take abstract_methods,
            take consuming_methods, take generic_methods, take associated, take associated_families, take associated_family_binders, take associated_bounds,
            take associated_defaults,
            take associated_default_values,
            Map<InstanceKey, usize>(), Map<InstanceKey, usize>(),
            take parent_annotations, List<Parent>(), false, false, take method_declarations, take constants))
        (take spelling, index)
    }

    pub fn constant_declarations(index: usize): read Map<List<u8>, NodeId> from self {
        read self.declarations[index].constants
    }

    pub fn typed_methods(index: usize): (read Map<List<u8>, NodeId> from self)? {
        let methods = read self.declarations[index].typed_methods
        if methods.is_empty() { none } else { present(methods) }
    }

    pub fn method_declarations(index: usize): read [NodeId] from self { self.declarations[index].method_declarations.as_slice() }

    pub fn abstract_methods(index: usize): read Map<List<u8>, AbstractReadMethod> from self {
        read self.declarations[index].abstract_methods
    }

    pub fn instance_arguments(index: usize): read [Pointee] from self {
        self.instances[index].arguments.as_slice()
    }

    pub fn complete_instance_arguments(index: usize, target: Target, take supplied: List<Pointee>): List<Pointee>? {
        let definition = read self.declarations[index]
        var arguments = take supplied
        if let failure(_) = capture definition.complete_arguments(target, mut arguments, Span(0u32, 0u32, 0u32)) { return none }
        present(take arguments)
    }

    pub fn instance_parameter(interface_index: usize, instance_index: usize, read spelling: List<u8>): Pointee? {
        let present(slot) = self.declarations[interface_index].parameter_names.get(spelling) else { return none }
        if *slot < self.instances[instance_index].arguments.len() {
            present(self.instances[instance_index].arguments[*slot])
        } else { none }
    }

    pub fn instance_associated(interface_index: usize, instance_index: usize, read spelling: List<u8>): Pointee? {
        let present(slot) = self.declarations[interface_index].associated.get(spelling) else { return none }
        present(self.instances[instance_index].associated_type(*slot))
    }

    pub fn instance_associated_read(read store: nylon_types.TypeStore, interface_index: usize, instance: usize, read spelling: List<u8>): DataType? {
        let present(slot) = self.declarations[interface_index].associated.get(spelling) else { return none }
        if let present(AssociatedValue.ReadProduct(id)) = self.instances[instance].types[*slot] {
            present(store.place(Pointee.Product(id), PointerAccess.Read))
        } else { none }
    }

    pub fn require_applied_parent(index: usize, subject: Target, take arguments: List<Pointee>, span: Span): Unit throws CheckError {
        let definition = read self.declarations[index]
        var complete = take arguments
        try definition.complete_arguments(subject, mut complete, span)
        let key = subject.key(complete.as_slice())
        let _ = try definition.selected(key, span)
    }

    pub fn abstract_read_call(index: usize, read bytes: [u8], read parsed: Parsed, read method: AbstractReadMethod,
        value: SyntaxNode): NodeId throws CheckError {
        let definition = read self.declarations[index]
        if !value.kind.is(NodeKind.Call) { throw unsupported_reason(value.span, CheckReason.UnsupportedInterfaceMethodBody) }
        let callee = node(parsed, child(parsed, value, 0u32))
        if !callee.kind.is(NodeKind.Field) { throw unsupported_reason(callee.span, CheckReason.UnsupportedInterfaceMethodBody) }
        let subject = node(parsed, child(parsed, callee, 0u32))
        if !subject.kind.is(NodeKind.Name) || (try name(bytes, parsed, subject)).as_slice() != b"self" {
            throw unsupported_reason(subject.span, CheckReason.UnsupportedInterfaceMethodBody)
        }
        let member = node(parsed, child(parsed, callee, 1u32))
        let present(called) = definition.abstract_methods.get(try name(bytes, parsed, member)) else {
            if !definition.parent_annotations.is_empty() { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceMethodBody) }
            throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
        }
        let arguments = node(parsed, child(parsed, value, 1u32))
        if (arguments.children.end - arguments.children.begin) as usize != called.parameters.len() {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        for position in 0usize..called.parameters.len() {
            let item = node(parsed, ungroup(parsed, child(parsed, arguments, position as u32)))
            if !item.kind.is(NodeKind.Name) { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceMethodBody) }
            let present(slot) = method.shape.locals.get(try name(bytes, parsed, item)) else {
                throw CheckError(CheckPhase.Name, item.span, "unresolved default method argument")
            }
            let actual = if *slot == 0usize { definition.parameters.len() } else { method.parameters[*slot - 1usize] }
            if actual != called.parameters[position] {
                throw CheckError(CheckPhase.Type, item.span, "argument does not match the interface parameter type")
            }
        }
        called.shape.result
    }

    pub fn is_unsafe(index: usize): bool { self.declarations[index].unsafe_interface }
    pub fn is_generic(index: usize): bool { !self.declarations[index].parameters.is_empty() }

    pub fn consuming_methods(index: usize): read Map<List<u8>, NodeId> from self {
        read self.declarations[index].consuming_methods
    }

    pub fn associated_family_binder(index: usize, read spelling: List<u8>): NodeId? {
        let present(slot) = self.declarations[index].associated.get(spelling) else { return none }
        self.declarations[index].associated_family_binders[*slot]
    }

    pub mut fn add_typed_default(instance: usize, take name: List<u8>, function: FunctionId): Unit {
        let _ = self.instances[instance].methods.insert(take name, function)
    }

    pub mut fn add_inherited_method(instance: usize, take name: List<u8>, function: FunctionId): Unit {
        let _ = self.instances[instance].inherited_methods.insert(take name, function)
    }

    pub fn instance_index_for(interface_index: usize, target: Target): usize? {
        self.find_instance(interface_index, target, List<Pointee>())
    }

    pub fn find_instance(interface_index: usize, target: Target, take supplied: List<Pointee>): usize? {
        let definition = read self.declarations[interface_index]
        var arguments = take supplied
        if let failure(_) = capture definition.complete_arguments(target, mut arguments, Span(0u32, 0u32, 0u32)) { return none }
        let key = target.key(arguments.as_slice())
        if let present(index) = definition.ordinary.get(key) { return present(*index) }
        if let present(index) = definition.fallbacks.get(key) { return present(*index) }
        none
    }

    pub fn registered_instances(interface_index: usize): List<(Target, usize)> {
        var instances = List<(Target, usize)>()
        let definition = read self.declarations[interface_index]
        var ordinary = definition.ordinary.values()
        while let present(index) = ordinary.next() { instances.push((self.instances[*index].target, *index)) }
        var fallbacks = definition.fallbacks.values()
        while let present(index) = fallbacks.next() { instances.push((self.instances[*index].target, *index)) }
        instances
    }

    pub fn witness_method(instance: usize, read name: List<u8>): FunctionId? {
        if let present(method) = self.instances[instance].methods.get(name) { return present(*method) }
        if let present(method) = self.instances[instance].inherited_methods.get(name) { return present(*method) }
        none
    }

    pub mut fn set_typed_methods(read implementation: Implementation, take methods: Map<List<u8>, FunctionId>): Unit {
        let iface_idx = implementation.definition.index
        let owner_mod = implementation.definition.module_index
        let target = implementation.target
        let inst_idx = implementation.index
        self.instances[inst_idx].methods = take methods
        // Pull methods from same-module superinterfaces already registered for `target`.
        var parent_indices = List<(usize, List<Pointee>)>()
        for edge in self.declarations[iface_idx].parents.as_slice() {
            if edge.contract.module_index == owner_mod,
                let present(arguments) = parent_instance_arguments(edge, target, self.instances[inst_idx].arguments.as_slice(),
                    self.declarations[iface_idx].parameters.len()) {
                let owned = copy_interface_arguments(arguments.as_slice())
                parent_indices.push((edge.contract.index, take owned))
            }
        }
        var visited = Set<(usize, List<(usize, usize, usize)>)>()
        var cursor = 0usize
        while cursor < parent_indices.len() {
            let p_idx = parent_indices[cursor].0
            let arguments = copy_interface_arguments(parent_indices[cursor].1.as_slice())
            cursor += 1usize
            if !visited.insert((p_idx, interface_argument_key(arguments))) { continue }
            for edge in self.declarations[p_idx].parents.as_slice() {
                if edge.contract.module_index == owner_mod,
                    let present(next) = parent_instance_arguments(edge, target, arguments, self.declarations[p_idx].parameters.len()) {
                    let owned = copy_interface_arguments(next.as_slice())
                    parent_indices.push((edge.contract.index, take owned))
                }
            }
            if let present(p_inst) = self.find_instance(p_idx, target, copy_interface_arguments(arguments.as_slice())) {
                var inherited = List<(List<u8>, FunctionId)>()
                for entry in self.instances[p_inst].methods {
                    inherited.push((entry.key.as_slice().to_vec(), entry.value))
                }
                for entry in self.instances[p_inst].inherited_methods {
                    inherited.push((entry.key.as_slice().to_vec(), entry.value))
                }
                for i in 0usize..inherited.len() {
                    let _ = self.instances[inst_idx].inherited_methods.insert(inherited[i].0.as_slice().to_vec(), inherited[i].1)
                }
            }
        }
        // Push methods to any same-module subinterfaces already registered for `target`.
        var own_methods = List<(List<u8>, FunctionId)>()
        for entry in self.instances[inst_idx].methods {
            own_methods.push((entry.key.as_slice().to_vec(), entry.value))
        }
        for entry in self.instances[inst_idx].inherited_methods {
            own_methods.push((entry.key.as_slice().to_vec(), entry.value))
        }
        if !own_methods.is_empty() {
            for sub_idx in 0usize..self.declarations.len() {
                if sub_idx == iface_idx { continue }
                let sub_instances = self.registered_instances(sub_idx)
                for (sub_target, sub_inst) in sub_instances.as_slice() {
                    if !same_associated_type(target.pointee(), sub_target.pointee()) { continue }
                    var inherits = false
                    var queue = List<(usize, List<Pointee>)>()
                    for edge in self.declarations[sub_idx].parents.as_slice() {
                        if edge.contract.module_index == owner_mod,
                            let present(arguments) = parent_instance_arguments(edge, target, self.instances[sub_inst].arguments.as_slice(),
                                self.declarations[sub_idx].parameters.len()) {
                            let owned = copy_interface_arguments(arguments.as_slice())
                            queue.push((edge.contract.index, take owned))
                        }
                    }
                    var seen = Set<(usize, List<(usize, usize, usize)>)>()
                    var cursor = 0usize
                    while cursor < queue.len() {
                        let idx = queue[cursor].0
                        let arguments = copy_interface_arguments(queue[cursor].1.as_slice())
                        cursor += 1usize
                        if !seen.insert((idx, interface_argument_key(arguments))) { continue }
                        if idx == iface_idx && interface_argument_key(arguments) ==
                            interface_argument_key(self.instances[inst_idx].arguments.as_slice()) {
                            inherits = true
                            break
                        }
                        for edge in self.declarations[idx].parents.as_slice() {
                            if edge.contract.module_index == owner_mod,
                                let present(next) = parent_instance_arguments(edge, target, arguments, self.declarations[idx].parameters.len()) {
                                let owned = copy_interface_arguments(next.as_slice())
                                queue.push((edge.contract.index, take owned))
                            }
                        }
                    }
                    if !inherits { continue }
                    for i in 0usize..own_methods.len() {
                        let _ = self.instances[sub_inst].inherited_methods.insert(own_methods[i].0.as_slice().to_vec(), own_methods[i].1)
                    }
                }
            }
        }
    }

    pub mut fn register(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, target: Target,
        module_index: usize, take resolved: (usize, List<Pointee>)? = none, region_binder: bool = false): Implementation throws CheckError {
        let item = node(parsed, declaration.id)
        let marked_unsafe = unsafe_extension(bytes, parsed, declaration)
        var offset = declaration.offset + (marked_unsafe as u32) + (region_binder as u32)
        let total = item.children.end - item.children.begin
        if !region_binder && offset < total &&
            node(parsed, child(parsed, item, offset)).kind.is(NodeKind.GenericParameters) {
            offset += 1u32
        }
        let has_constraints = total == offset + 4u32 &&
            node(parsed, child(parsed, item, offset + 2u32)).kind.is(NodeKind.Constraints)
        if total != offset + 3u32 && !has_constraints { throw unsupported_reason(item.span, CheckReason.UnsupportedInterfaceImplementation) }
        let members = node(parsed, child(parsed, item, total - 1u32))
        if !members.kind.is(NodeKind.Members) { throw unsupported_reason(members.span, CheckReason.UnsupportedInterfaceImplementation) }
        let annotation = node(parsed, child(parsed, item, offset + 1u32))
        let (interface_index, supplied, app_equalities) = match take resolved {
            present((index, arguments)) => (index, take arguments, Map<List<u8>, NodeId>()),
            none => {
                let (spelling, arguments, equalities) = try application(bytes, parsed, annotation)
                let present(index) = self.names.get(spelling) else {
                    throw CheckError(CheckPhase.Name, annotation.span, "unresolved local interface")
                }
                (*index, take arguments, take equalities)
            }
        }
        var arguments = take supplied
        let definition = mut self.declarations[interface_index]
        if definition.unsafe_interface != marked_unsafe {
            let message = if definition.unsafe_interface { "unsafe interface implementation requires an unsafe extend" }
                else { "unsafe extend requires an unsafe interface or native property" }
            let phase = if definition.unsafe_interface { CheckPhase.Unsafe } else { CheckPhase.Type }
            throw CheckError(phase, item.span, message)
        }
        try definition.complete_arguments(target, mut arguments, annotation.span)
        let key = target.key(arguments.as_slice())
        var fallback = false
        for index in 0u32..declaration.offset {
            let attribute = node(parsed, child(parsed, item, index))
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"fallback" { continue }
            if fallback { throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'fallback'") }
            if attribute.children.end - attribute.children.begin != 1u32 {
                throw CheckError(CheckPhase.Attribute, attribute.span, "fallback does not accept arguments")
            }
            fallback = true
        }
        if (if fallback { definition.fallbacks.contains_key(key) }
            else { definition.ordinary.contains_key(key) }) {
            let keyword = parsed.tokens[item.operation.or_panic() as usize]
            throw CheckError(CheckPhase.Type, keyword.span, "overlapping interface implementation")
        }
        var types = List<AssociatedValue?>()
        for _ in 0usize..definition.associated.len() { types.push(none) }
        var defined = 0usize
        for eq_entry in app_equalities {
            let present(slot) = definition.associated.get(eq_entry.key) else {
                throw CheckError(CheckPhase.Type, node(parsed, eq_entry.value).span, "associated type is not declared by this interface")
            }
            if types[*slot].is_present() {
                throw CheckError(CheckPhase.Name, node(parsed, eq_entry.value).span, "duplicate associated type definition")
            }
            let rhs = node(parsed, eq_entry.value)
            let associated = if let present(scalar) = primitive_scalar(read bytes[rhs.span.begin as usize..rhs.span.end as usize]) {
                AssociatedValue.Resolved(Pointee.Scalar(scalar))
            } else { AssociatedValue.Deferred(eq_entry.value) }
            types[*slot] = present(associated)
            defined += 1usize
        }
        for index in members.children.begin..members.children.end {
            let member = node(parsed, parsed.children[index as usize])
            if !member.kind.is(NodeKind.AssociatedType) { continue }
            let identifier = node(parsed, child(parsed, member, 0u32))
            let spelling = try name(bytes, parsed, identifier)
            let present(slot) = definition.associated.get(spelling) else {
                throw CheckError(CheckPhase.Type, identifier.span, "associated type is not declared by this interface")
            }
            if types[*slot].is_present() {
                throw CheckError(CheckPhase.Name, identifier.span, "duplicate associated type definition")
            }
            let count = member.children.end - member.children.begin
            if count < 2u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceAssociatedType) }
            let binder = node(parsed, child(parsed, member, 1u32))
            let has_generics = binder.kind.is(NodeKind.GenericParameters)
            let is_region_family = if has_generics { try associated_region_binder(bytes, parsed, binder) } else { false }
            if is_region_family != definition.associated_families[*slot] {
                throw CheckError(CheckPhase.Type, member.span, "associated family region parameter count does not match")
            }
            let offset = 1u32 + has_generics as u32
            if count != offset + 1u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceAssociatedType) }
            let value = node(parsed, child(parsed, member, offset))
            if !value.kind.is(NodeKind.DefaultType) { throw unsupported_reason(value.span, CheckReason.UnsupportedInterfaceAssociatedType) }
            let id = child(parsed, value, 0u32)
            let annotation = node(parsed, id)
            let associated = if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
                AssociatedValue.Resolved(Pointee.Scalar(scalar))
            } else { AssociatedValue.Deferred(id) }
            types[*slot] = present(associated)
            defined += 1usize
        }
        for slot in 0usize..types.len() {
            if types[slot].is_none(), let present(def_id) = definition.associated_defaults[slot] {
                types[slot] = present(AssociatedValue.Default(module_index, def_id))
                defined += 1usize
            }
        }
        if defined != types.len() {
            throw CheckError(CheckPhase.Type, item.span, "implementation is missing associated types")
        }
        let index = self.instances.len()
        let slot = index
        if fallback { let _ = definition.fallbacks.insert(take key, slot) }
        else { let _ = definition.ordinary.insert(take key, slot) }
        self.instances.push(Instance(target, take arguments, take types, Map<List<u8>, FunctionId>(), Map<List<u8>, FunctionId>()))
        Implementation(InterfaceId(module_index, interface_index), target, index, members, item.span)
    }

    pub mut fn register_generic_witness(interface_index: usize, target: Target, take supplied: List<Pointee>,
        read assoc_values: Map<List<u8>, Pointee>, span: Span): usize? {
        let definition = mut self.declarations[interface_index]
        var arguments = take supplied
        match capture definition.complete_arguments(target, mut arguments, span) {
            success(_) => {},
            failure(_) => { return none }
        }
        let key = target.key(arguments.as_slice())
        if definition.ordinary.contains_key(key) || definition.fallbacks.contains_key(key) { return none }
        var types = List<AssociatedValue?>()
        for _ in 0usize..definition.associated.len() { types.push(none) }
        for entry in assoc_values {
            if let present(slot) = definition.associated.get(entry.key) {
                types[*slot] = present(AssociatedValue.Resolved(entry.value))
            }
        }
        for slot in 0usize..types.len() {
            if types[slot].is_none() {
                let value = if let present(AssociatedDefaultValue.Self) = definition.associated_default_values[slot] { target.pointee() }
                    else if let present(AssociatedDefaultValue.Scalar(scalar)) = definition.associated_default_values[slot] { Pointee.Scalar(scalar) }
                    else { Pointee.Scalar(Scalar.Unit) }
                types[slot] = present(AssociatedValue.Resolved(value))
            }
        }
        let index = self.instances.len()
        let key_idx = index
        let _ = definition.ordinary.insert(take key, key_idx)
        self.instances.push(Instance(target, take arguments, take types, Map<List<u8>, FunctionId>(), Map<List<u8>, FunctionId>()))
        present(index)
    }

    fn implementation_type(read store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
        target: Target, read definition: Interface, read instance: Instance, same_module: bool): DataType throws CheckError {
        if let present(index) = try self_associated(bytes, parsed, annotation, definition.associated) {
            return witness_value(store, instance.associated_type(index))
        }
        if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
            let identifier = node(parsed, child(parsed, annotation, 0u32))
            if (try name(bytes, parsed, identifier)).as_slice() == b"Self" {
                return witness_value(store, target.pointee())
            }
        }
        DataType.from_scalar(if same_module { try self.scalar_annotation(bytes, parsed, annotation) }
            else { try scalar_type(bytes, annotation) })
    }

    pub mut fn implement(read store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, read implementation: Implementation, owner: usize,
        read implementation_types: Map<u32, DataType>, receiver_type: DataType?,
        mut functions: List<Function>, mut scopes: List<Map<List<u8>, usize>>): Unit throws CheckError {
        let definition = read self.declarations[implementation.definition.index]
        let same_module = owner == implementation.definition.module_index
        let declared = read self.instances[implementation.index]
        let key = implementation.target.key(declared.arguments.as_slice())
        let selected = read self.instances[try definition.selected(key, implementation.span)]
        let members = implementation.members
        var methods = Map<List<u8>, FunctionId>()
        for index in members.children.begin..members.children.end {
            let id = parsed.children[index as usize]
            let member = node(parsed, id)
            if member.kind.is(NodeKind.AssociatedType) || member.kind.is(NodeKind.Constant) { continue }
            // A local interface method is never unsafe, so an unsafe implementation adds a precondition.
            if member.kind.is(NodeKind.Function) && member.children.end > member.children.begin {
                let leading = node(parsed, child(parsed, member, 0u32))
                if leading.kind.is(NodeKind.Modifier) && read bytes[leading.span.begin as usize..leading.span.end as usize] == b"unsafe" {
                    throw CheckError(CheckPhase.Type, super.super.declaration.declaration_syntax.function_keyword_span(bytes, parsed, member),
                        "implementation method contract does not match interface")
                }
            }
            let (has_receiver, method, result, ids, locals) = try method_signature(bytes, parsed, member, true)
            let body = child(parsed, member, member.children.end - member.children.begin - 1u32)
            if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceMethodBody) }
            let present(contract) = definition.methods.get(method) else {
                throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
            }
            if contract.has_receiver != has_receiver || contract.parameters.len() != ids.len() {
                throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
            }
            let result_type = match contract.result {
                ContractResult.Value(expected) => {
                    let actual = if let present(ty) = implementation_types.get(result.index) { *ty }
                        else { try self.implementation_type(store, bytes, parsed, node(parsed, result),
                            implementation.target, definition, selected, same_module) }
                    if !witness_value(store, expected.instantiate(selected)).is(actual) {
                        throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
                    }
                    actual
                },
                ContractResult.ReceiverBorrow(slot) | ContractResult.Nominal(slot) => {
                    let expected = self.nominal_results[slot]
                    let actual = if let present(actual) = implementation_types.get(result.index) { *actual }
                        else { try self.implementation_type(store, bytes, parsed, node(parsed, result),
                            implementation.target, definition, selected, same_module) }
                    if actual.is(expected) { expected }
                    else { throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface") }
                }
            }
            var parameters = List<DataType>()
            if has_receiver {
                let present(parameter) = receiver_type else { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceMethodReceiver) }
                parameters.push(parameter)
            }
            for position in 0usize..ids.len() {
                let parameter = node(parsed, ids[position])
                let (expected, explicit_borrow, implicit_borrow) = match contract.parameters[position] {
                    ContractParameter.Value(scalar) => (Pointee.Scalar(scalar), false, false),
                    ContractParameter.Read(scalar) => (Pointee.Scalar(scalar), true, false),
                    ContractParameter.ReadSelf => (implementation.target.pointee(), true, false),
                    ContractParameter.ValueSelf => (implementation.target.pointee(), false, true),
                    ContractParameter.ReadArgument(slot) => (selected.arguments[slot], true, false),
                    ContractParameter.ImplicitArgument(slot) => (selected.arguments[slot], false, true),
                    ContractParameter.ReadAssociated(slot) => (selected.associated_type(slot), true, false),
                    ContractParameter.ImplicitAssociated(slot) => (selected.associated_type(slot), false, true)
                }
                let annotation = child(parsed, parameter, 1u32)
                let actual = if let present(ty) = implementation_types.get(annotation.index) { *ty }
                    else { try self.implementation_type(store, bytes, parsed, node(parsed, annotation),
                        implementation.target, definition, selected, same_module) }
                let borrowed = if explicit_borrow {
                    if !parameter.operation.is_present() {
                        throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
                    }
                    true
                } else if implicit_borrow {
                    if parameter.operation.is_present() {
                        let op_span = parsed.tokens[parameter.operation.or_panic() as usize].span
                        if read bytes[op_span.begin as usize..op_span.end as usize] != b"read" {
                            throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
                        }
                        true
                    } else { store.as_read_place(actual).is_present() && actual.scalar().is_none() }
                } else {
                    if parameter.operation.is_present() {
                        throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
                    }
                    false
                }
                if !witness_value(store, expected).is(actual) {
                    throw CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
                }
                if borrowed {
                    let place = if let present(place) = store.as_read_place(actual) { place }
                        else if actual.is_scalar(Scalar.Never) || store.enumeration_of(actual).is_present() { actual }
                        else { throw unsupported_reason(parameter.span, CheckReason.UnsupportedInterfaceMethodParameter) }
                    parameters.push(place)
                } else { parameters.push(actual) }
            }
            if methods.insert(take method, FunctionId(owner, functions.len())).is_present() {
                throw CheckError(CheckPhase.Name, member.span, "duplicate implementation method")
            }
            functions.push(Function(id, body, result_type, take parameters, false, 0usize, InlineHint.Default, false, false, none, none, none, none,
                List<usize>()))
            scopes.push(take locals)
        }
        if methods.len() != definition.methods.len() {
            throw CheckError(CheckPhase.Type, implementation.span, "implementation is missing interface methods")
        }
        self.instances[implementation.index].methods = take methods
    }

    pub fn select(index: usize, target: Target, take supplied: List<Pointee>, read method: List<u8>,
        span: Span): FunctionId throws CheckError {
        let definition = read self.declarations[index]
        var arguments = take supplied
        try definition.complete_arguments(target, mut arguments, span)
        let key = target.key(arguments.as_slice())
        if !definition.methods.contains_key(method) && !definition.typed_methods.contains_key(method) &&
            !definition.abstract_methods.contains_key(method) {
            if let success(instance) = capture definition.selected(key, span),
                let present(function) = self.witness_method(instance, method) {
                return function
            }
            throw CheckError(CheckPhase.Name, span, "method is not declared by this interface")
        }
        let success(instance) = capture definition.selected(key, span) else {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface obligation: type does not implement this interface",
                super.super.CheckReason.UnsatisfiedInterface)
        }
        let present(function) = self.witness_method(instance, method) else { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceWitness) }
        function
    }

    pub fn safe_instance_method(target: ProductId, read method: List<u8>, span: Span,
        allow_consuming: bool): InstanceMethod? throws CheckError {
        let mut_target = Target.Product(target)
        var result: InstanceMethod? = none
        for definition_index in 0usize..self.declarations.len() {
            let definition = read self.declarations[definition_index]
            // Abstract-read interfaces (`PartialEq`, `PartialOrd`) keep their methods, defaults included,
            // in `abstract_methods`; their instances witness them like typed ones.
            if (!definition.parameters.is_empty() && !definition.parameters[0usize].defaulted()) ||
                !definition.typed_methods.contains_key(method) && !definition.abstract_methods.contains_key(method) { continue }
            var args = List<Pointee>()
            if !definition.parameters.is_empty() {
                match capture definition.complete_arguments(mut_target, mut args, span) {
                    success(_) => {},
                    failure(_) => { continue }
                }
            }
            let key = mut_target.key(args.as_slice())
            let generic = definition.generic_methods.get(method)
            if !allow_consuming && (generic.is_present() || definition.consuming_methods.contains_key(method)) { continue }
            let instance = if let present(index) = definition.ordinary.get(key) { *index }
                else if let present(index) = definition.fallbacks.get(key) { *index }
                else { continue }
            let selected = if let present(declaration) = generic { InstanceMethod.Generic(*declaration, definition_index, instance) }
                else if let present(function) = self.witness_method(instance, method) { InstanceMethod.Concrete(function) }
                else { continue }
            if result.is_present() { throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces") }
            result = present(selected)
        }
        result
    }

    pub fn typed_instance_contract(target: ProductId, read method: List<u8>, span: Span): (NodeId, usize, usize)? throws CheckError {
        let mut_target = Target.Product(target)
        var result: (NodeId, usize, usize)? = none
        for index in 0usize..self.declarations.len() {
            let definition = read self.declarations[index]
            if (!definition.parameters.is_empty() && !definition.parameters[0usize].defaulted()) || definition.unsafe_interface { continue }
            let present(declaration) = definition.typed_methods.get(method) else { continue }
            var args = List<Pointee>()
            if !definition.parameters.is_empty() {
                match capture definition.complete_arguments(mut_target, mut args, span) {
                    success(_) => {},
                    failure(_) => { continue }
                }
            }
            let key = mut_target.key(args.as_slice())
            let instance = if let present(ordinary) = definition.ordinary.get(key) { *ordinary }
                else if let present(fallback) = definition.fallbacks.get(key) { *fallback }
                else { continue }
            if result.is_present() { throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces") }
            result = present((*declaration, index, instance))
        }
        result
    }

    pub fn scalar_instance_method(target: Scalar, read method: List<u8>, span: Span): FunctionId? throws CheckError {
        let self_key = Pointee.Scalar(target).identity_key()
        var result: FunctionId? = none
        for definition in self.declarations.as_slice() {
            if definition.unsafe_interface { continue }
            let instance = if definition.abstract_methods.contains_key(method) {
                var match_index: usize? = none
                var self_match: usize? = none
                var ordinary_count = 0usize
                for entry in definition.ordinary {
                    if entry.key.0 != 0u8 || entry.key.1 != target as usize { continue }
                    ordinary_count += 1usize
                    match_index = present(entry.value)
                    if entry.key.3.is_empty() || (entry.key.3.len() == 1usize && entry.key.3[0usize] == self_key) {
                        self_match = present(entry.value)
                    }
                }
                if ordinary_count > 1usize {
                    match_index = if self_match.is_present() { self_match } else {
                        throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                    }
                }
                if match_index.is_none() {
                    var fallback_count = 0usize
                    var self_fallback: usize? = none
                    for entry in definition.fallbacks {
                        if entry.key.0 != 0u8 || entry.key.1 != target as usize || definition.ordinary.contains_key(entry.key) { continue }
                        fallback_count += 1usize
                        match_index = present(entry.value)
                        if entry.key.3.is_empty() || (entry.key.3.len() == 1usize && entry.key.3[0usize] == self_key) {
                            self_fallback = present(entry.value)
                        }
                    }
                    if fallback_count > 1usize {
                        match_index = if self_fallback.is_present() { self_fallback } else {
                            throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                        }
                    }
                }
                match_index
            } else {
                if !definition.parameters.is_empty() && !definition.parameters[0usize].defaulted() { continue }
                let present(contract) = definition.methods.get(method) else { continue }
                if !contract.has_receiver { continue }
                var args = List<Pointee>()
                if !definition.parameters.is_empty() {
                    match capture definition.complete_arguments(Target.Scalar(target), mut args, span) {
                        success(_) => {},
                        failure(_) => { continue }
                    }
                }
                let lookup_key = if args.is_empty() { Target.Scalar(target).key(List<Pointee>().as_slice()) } else { Target.Scalar(target).key(args.as_slice()) }
                if let present(index) = definition.ordinary.get(lookup_key) { present(*index) }
                else if let present(index) = definition.fallbacks.get(lookup_key) { present(*index) }
                else { none }
            }
            let present(instance) = instance else { continue }
            let present(selected) = self.witness_method(instance, method) else { continue }
            if result.is_present() { throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces") }
            result = present(selected)
        }
        result
    }

    // Typed interfaces (a `Self?` result, a `take` method) keep their methods in `typed_methods`, which
    // `scalar_instance_method` and `enum_instance_method` do not search. A scalar or enum receiver finds such a
    // method here only when exactly one interface of this table declares it and implements it for the target.
    pub fn typed_instance_method(target: Target, read method: List<u8>, span: Span): FunctionId? throws CheckError {
        var found: FunctionId? = none
        var count = 0usize
        for definition in self.declarations.as_slice() {
            if definition.unsafe_interface { continue }
            if !definition.parameters.is_empty() && !definition.parameters[0usize].defaulted() { continue }
            if !definition.typed_methods.contains_key(method) || definition.generic_methods.contains_key(method) { continue }
            var args = List<Pointee>()
            if !definition.parameters.is_empty() {
                match capture definition.complete_arguments(target, mut args, span) {
                    success(_) => {},
                    failure(_) => { continue }
                }
            }
            let lookup_key = target.key(args.as_slice())
            let instance = if let present(index) = definition.ordinary.get(lookup_key) { *index }
                else if let present(index) = definition.fallbacks.get(lookup_key) { *index }
                else { continue }
            let present(selected) = self.witness_method(instance, method) else { continue }
            count += 1usize
            found = present(selected)
        }
        if count == 1usize { found } else { none }
    }

    pub fn enum_instance_method(target: EnumId, read method: List<u8>, span: Span): FunctionId? throws CheckError {
        let self_key = Pointee.Enumeration(target).identity_key()
        var result: FunctionId? = none
        for definition in self.declarations.as_slice() {
            if definition.unsafe_interface { continue }
            let instance = if definition.abstract_methods.contains_key(method) {
                var match_index: usize? = none
                var self_match: usize? = none
                var ordinary_count = 0usize
                for entry in definition.ordinary {
                    if entry.key.0 != 2u8 || entry.key.1 != target.module_index || entry.key.2 != target.index { continue }
                    ordinary_count += 1usize
                    match_index = present(entry.value)
                    if entry.key.3.is_empty() || (entry.key.3.len() == 1usize && entry.key.3[0usize] == self_key) {
                        self_match = present(entry.value)
                    }
                }
                if ordinary_count > 1usize {
                    match_index = if self_match.is_present() { self_match } else {
                        throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                    }
                }
                if match_index.is_none() {
                    var fallback_count = 0usize
                    var self_fallback: usize? = none
                    for entry in definition.fallbacks {
                        if entry.key.0 != 2u8 || entry.key.1 != target.module_index || entry.key.2 != target.index || definition.ordinary.contains_key(entry.key) { continue }
                        fallback_count += 1usize
                        match_index = present(entry.value)
                        if entry.key.3.is_empty() || (entry.key.3.len() == 1usize && entry.key.3[0usize] == self_key) {
                            self_fallback = present(entry.value)
                        }
                    }
                    if fallback_count > 1usize {
                        match_index = if self_fallback.is_present() { self_fallback } else {
                            throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
                        }
                    }
                }
                match_index
            } else {
                if !definition.parameters.is_empty() && !definition.parameters[0usize].defaulted() { continue }
                let present(contract) = definition.methods.get(method) else { continue }
                if !contract.has_receiver { continue }
                var args = List<Pointee>()
                if !definition.parameters.is_empty() {
                    match capture definition.complete_arguments(Target.Enumeration(target), mut args, span) {
                        success(_) => {},
                        failure(_) => { continue }
                    }
                }
                let lookup_key = if args.is_empty() { Target.Enumeration(target).key(List<Pointee>().as_slice()) } else { Target.Enumeration(target).key(args.as_slice()) }
                if let present(index) = definition.ordinary.get(lookup_key) { present(*index) }
                else if let present(index) = definition.fallbacks.get(lookup_key) { present(*index) }
                else { none }
            }
            let present(instance) = instance else { continue }
            let present(selected) = self.witness_method(instance, method) else { continue }
            if result.is_present() { throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces") }
            result = present(selected)
        }
        result
    }

    pub fn has_interfaces(): bool { !self.declarations.is_empty() }

    pub fn visibility(index: usize): ModuleVisibility { self.declarations[index].visibility }

    pub fn require_bare(index: usize, span: Span): Unit throws CheckError {
        let parameters = read self.declarations[index].parameters
        if parameters.is_empty() || parameters[0usize].defaulted() { return }
        throw CheckError(CheckPhase.Type, span, "interface type argument count does not match")
    }

    pub fn complete_bound_arguments(index: usize, bound_slot: usize, mut arguments: List<usize>, span: Span): Unit throws CheckError {
        let parameters = read self.declarations[index].parameters
        let supplied = arguments.len()
        if supplied > parameters.len() {
            throw CheckError(CheckPhase.Type, span, "interface type argument count does not match")
        }
        for position in supplied..parameters.len() {
            let present(default) = parameters[position].default else {
                throw CheckError(CheckPhase.Type, span, "interface type argument count does not match")
            }
            let slot = match default {
                InterfaceDefaultArgument.Self => bound_slot,
                InterfaceDefaultArgument.Parameter(slot) => if slot < arguments.len() { arguments[slot] } else { bound_slot },
                InterfaceDefaultArgument.Scalar(_) | InterfaceDefaultArgument.Resolved(_) => bound_slot,
                InterfaceDefaultArgument.Deferred(_) => { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceParameter) }
            }
            arguments.push(take slot)
        }
    }

    pub fn default_pointee(index: usize, position: usize): Pointee? {
        let present(default) = self.declarations[index].parameters[position].default else { return none }
        match default {
            InterfaceDefaultArgument.Scalar(scalar) => present(Pointee.Scalar(scalar)),
            InterfaceDefaultArgument.Resolved(pointee) => present(pointee),
            _ => none
        }
    }

    pub fn default_parameter(index: usize, position: usize): usize? {
        let present(default) = self.declarations[index].parameters[position].default else { return none }
        if let InterfaceDefaultArgument.Parameter(slot) = default { present(slot) } else { none }
    }

    pub fn default_annotation(index: usize, position: usize): NodeId? {
        let present(default) = self.declarations[index].parameters[position].default else { return none }
        if let InterfaceDefaultArgument.Deferred(id) = default { present(id) } else { none }
    }

    pub mut fn resolve_default(index: usize, position: usize, pointee: Pointee): Unit {
        self.declarations[index].parameters[position].default = present(InterfaceDefaultArgument.Resolved(pointee))
    }

    pub fn accepts_unsized_argument(index: usize, position: usize): bool {
        self.declarations[index].parameters[position].unsized_allowed
    }

    pub fn parameter_count(index: usize): usize { self.declarations[index].parameters.len() }

    pub fn constant_parameter(index: usize, position: usize): bool {
        self.declarations[index].parameters[position].constant
    }

    pub fn copy_parameter(index: usize, position: usize): bool {
        self.declarations[index].parameters[position].copy_bound
    }

    pub fn self_slot(index: usize): usize { self.declarations[index].parameters.len() }

    pub fn parameter_slot(index: usize, read spelling: List<u8>): usize? {
        if let present(slot) = self.declarations[index].parameter_names.get(spelling) { present(*slot) } else { none }
    }

    pub fn read_contract(interface_index: usize, read method: List<u8>): (read Contract from self)? {
        self.declarations[interface_index].methods.get(method)
    }

    pub fn read_result(read contract: Contract, span: Span): DataType throws CheckError {
        if !contract.has_receiver { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceMethodReceiver) }
        match contract.result {
            ContractResult.Value(ContractType.Concrete(scalar)) => DataType.from_scalar(scalar),
            ContractResult.ReceiverBorrow(slot) | ContractResult.Nominal(slot) => self.nominal_results[slot],
            _ => { throw unsupported_reason(span, CheckReason.UnsupportedInterfaceMethodResult) }
        }
    }

    pub fn read_instance(interface_index: usize, product: ProductId, span: Span): usize throws CheckError {
        let definition = read self.declarations[interface_index]
        let target = Target.Product(product)
        var arguments = List<Pointee>()
        try definition.complete_arguments(target, mut arguments, span)
        let key = target.key(arguments.as_slice())
        try definition.selected(key, span)
    }

    pub fn require_instance(interface_index: usize, target: Target,
        read equalities: Map<usize, Pointee>, span: Span,
        take positional: List<Pointee> = List<Pointee>()): Unit throws CheckError {
        let definition = read self.declarations[interface_index]
        var arguments = take positional
        try definition.complete_arguments(target, mut arguments, span)
        let key = target.key(arguments.as_slice())
        if equalities.is_empty() {
            let _ = try definition.selected(key, span)
            return
        }
        let ordinary = definition.ordinary.get(key)
        if let present(index) = ordinary, self.instances[*index].satisfies(equalities) { return }
        let fallback = definition.fallbacks.get(key)
        if let present(index) = fallback, self.instances[*index].satisfies(equalities) { return }
        if ordinary.is_none() && fallback.is_none() {
            throw CheckError(CheckPhase.Type, span, "unsatisfied interface obligation: type does not implement this interface",
                super.super.CheckReason.UnsatisfiedInterface)
        }
        throw CheckError(CheckPhase.Type, span, "interface witness does not satisfy the required associated type equality")
    }

    // Whether `target` is known not to implement the interface: its arguments complete from
    // their defaults and no instance is registered for it.
    pub fn lacks_instance(interface_index: usize, target: Target, span: Span): bool {
        let definition = read self.declarations[interface_index]
        var arguments = List<Pointee>()
        if let failure(_) = capture definition.complete_arguments(target, mut arguments, span) { return false }
        let key = target.key(arguments.as_slice())
        !definition.ordinary.contains_key(key) && !definition.fallbacks.contains_key(key)
    }

    // Erasure (port of bootstrap/types/erasure.cpp): the instance a concrete target erases through.
    pub fn erasure_instance(interface_index: usize, target: Target, span: Span): usize throws CheckError {
        let definition = read self.declarations[interface_index]
        var arguments = List<Pointee>()
        try definition.complete_arguments(target, mut arguments, span)
        let key = target.key(arguments.as_slice())
        try definition.selected(key, span)
    }

    // Any instance of the interface: erased method signatures are read off its witnesses.
    pub fn some_instance(interface_index: usize): usize? {
        var values = self.declarations[interface_index].ordinary.values()
        while let present(index) = values.next() { return present(*index) }
        var fallbacks = self.declarations[interface_index].fallbacks.values()
        while let present(index) = fallbacks.next() { return present(*index) }
        none
    }

    // Any witness method registered for `method_name` across instances of `interface_index`.
    pub fn some_witness_method(interface_index: usize, read method_name: List<u8>): FunctionId? {
        var values = self.declarations[interface_index].ordinary.values()
        while let present(index) = values.next() {
            if let present(target) = self.instances[*index].methods.get(method_name) { return present(*target) }
        }
        var fallbacks = self.declarations[interface_index].fallbacks.values()
        while let present(index) = fallbacks.next() {
            if let present(target) = self.instances[*index].methods.get(method_name) { return present(*target) }
        }
        none
    }

    pub fn instance_methods(instance: usize): read Map<List<u8>, FunctionId> from self { read self.instances[instance].methods }

    pub fn instance_inherited_methods(instance: usize): read Map<List<u8>, FunctionId> from self { read self.instances[instance].inherited_methods }

    pub fn product_instances_with_associated(interface_index: usize, read assoc_name: List<u8>): List<(ProductId, Pointee)> {
        var out = List<(ProductId, Pointee)>()
        let definition = read self.declarations[interface_index]
        let present(slot) = definition.associated.get(assoc_name) else { return out }
        for entry in definition.ordinary {
            if entry.key.0 == 1u8 && entry.key.3.is_empty() {
                if let present(AssociatedValue.Resolved(pt)) = self.instances[entry.value].types[*slot] {
                    out.push((ProductId(entry.key.1, entry.key.2), pt))
                }
            }
        }
        for entry in definition.fallbacks {
            if entry.key.0 == 1u8 && entry.key.3.is_empty() {
                if let present(AssociatedValue.Resolved(pt)) = self.instances[entry.value].types[*slot] {
                    out.push((ProductId(entry.key.1, entry.key.2), pt))
                }
            }
        }
        out
    }

    pub fn read_method(instance: usize, read method: List<u8>): FunctionId {
        self.witness_method(instance, method).or_panic()
    }

    pub fn associated_index(interface_index: usize, read spelling: List<u8>, span: Span): usize throws CheckError {
        let present(index) = self.declarations[interface_index].associated.get(spelling) else {
            throw CheckError(CheckPhase.Name, span, "associated type is not declared by this interface")
        }
        *index
    }

    pub fn associated_name(interface_index: usize, slot: usize): List<u8> {
        for entry in self.declarations[interface_index].associated {
            if entry.value == slot { return entry.key.as_slice().to_vec() }
        }
        List<u8>()
    }

    pub fn associated_is_borrowed(instance: usize, slot: usize): bool {
        match self.instances[instance].types[slot] {
            present(AssociatedValue.ReadProduct(_)) | present(AssociatedValue.BorrowedText) => true,
            present(AssociatedValue.Resolved(Pointee.Scalar(scalar))) => scalar.is(Scalar.Unit),
            _ => false
        }
    }

    pub fn associated_equality(interface_index: usize, read bytes: [u8], read parsed: Parsed,
        argument: SyntaxNode): (usize, SyntaxNode) throws CheckError {
        if !argument.kind.is(NodeKind.TypeArgument) || argument.children.end - argument.children.begin != 2u32 {
            throw unsupported_reason(argument.span, CheckReason.UnsupportedInterfaceAssociatedType)
        }
        let member = node(parsed, child(parsed, argument, 0u32))
        let spelling = try name(bytes, parsed, member)
        let slot = try self.associated_index(interface_index, spelling, member.span)
        if self.declarations[interface_index].associated_families[slot] { throw unsupported_reason(member.span, CheckReason.UnsupportedInterfaceAssociatedType) }
        (slot, node(parsed, child(parsed, argument, 1u32)))
    }

    pub fn associated_projection(interface_index: usize, read bytes: [u8], read parsed: Parsed,
        annotation: SyntaxNode): usize? throws CheckError {
        let definition = read self.declarations[interface_index]
        let present(slot) = try self_associated(bytes, parsed, annotation, definition.associated) else { return none }
        if definition.associated_families[slot] {
            throw CheckError(CheckPhase.Type, annotation.span, "associated family requires a region argument")
        }
        present(slot)
    }

    pub fn family_projection(interface_index: usize, read bytes: [u8], read parsed: Parsed,
        annotation: SyntaxNode, binder: NodeId?): usize? throws CheckError {
        if !annotation.kind.is(NodeKind.TypeApply) { return none }
        let definition = read self.declarations[interface_index]
        let base = node(parsed, child(parsed, annotation, 0u32))
        let present(slot) = try self_associated(bytes, parsed, base, definition.associated) else { return none }
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if !definition.associated_families[slot] || arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "associated family region argument count does not match")
        }
        let argument = node(parsed, child(parsed, arguments, 0u32))
        let present(origin) = binder else { throw unsupported_reason(argument.span, CheckReason.UnsupportedInterfaceAssociatedType) }
        if !argument.kind.is(NodeKind.TypeRegionArgument) || argument.children.end - argument.children.begin != 1u32 ||
            (try name(bytes, parsed, node(parsed, child(parsed, argument, 0u32)))) != (try name(bytes, parsed, node(parsed, origin))) {
            throw CheckError(CheckPhase.Region, argument.span, "associated family argument must name the declared region")
        }
        present(slot)
    }

    pub fn associated_bounds(interface_index: usize): read [(usize, NodeId)] from self {
        self.declarations[interface_index].associated_bounds.as_slice()
    }

    pub fn associated_count(interface_index: usize): usize { self.declarations[interface_index].associated.len() }

    pub fn associated_is_family(interface_index: usize, slot: usize): bool {
        self.declarations[interface_index].associated_families[slot]
    }

    pub fn deferred_associated_type(instance: usize, slot: usize): NodeId? {
        if let present(AssociatedValue.Deferred(id)) = self.instances[instance].types[slot] { present(id) }
        else { none }
    }

    pub fn deferred_associated_default(instance: usize, slot: usize): (usize, NodeId)? {
        if let present(AssociatedValue.Default(module_index, id)) = self.instances[instance].types[slot] {
            present((module_index, id))
        } else { none }
    }

    pub mut fn resolve_associated_type(instance: usize, slot: usize, ty: Pointee): Unit {
        self.instances[instance].types[slot] = present(AssociatedValue.Resolved(ty))
    }

    pub mut fn resolve_associated_read(instance: usize, slot: usize, product: ProductId): Unit {
        self.instances[instance].types[slot] = present(AssociatedValue.ReadProduct(product))
    }

    pub mut fn resolve_associated_text(instance: usize, slot: usize): Unit {
        self.instances[instance].types[slot] = present(AssociatedValue.BorrowedText)
    }

    pub fn associated_value_type(read store: nylon_types.TypeStore, instance: usize, slot: usize): DataType {
        if let present(AssociatedValue.ReadProduct(id)) = self.instances[instance].types[slot] {
            store.place(Pointee.Product(id), PointerAccess.Read)
        } else if let present(AssociatedValue.BorrowedText) = self.instances[instance].types[slot] {
            store.find_text_data(SliceBacking.Anonymous).or_panic()
        } else { witness_value(store, self.associated_type(instance, slot)) }
    }

    pub fn associated_type(instance: usize, slot: usize): Pointee { self.instances[instance].associated_type(slot) }

    pub fn scalar_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): Scalar throws CheckError {
        if !annotation.kind.is(NodeKind.TypeProjection) { return try scalar_type(bytes, annotation) }
        if annotation.children.end - annotation.children.begin != 3u32 { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceAssociatedType) }
        let scalar = try scalar_type(bytes, node(parsed, child(parsed, annotation, 0u32)))
        let interface_type = node(parsed, child(parsed, annotation, 1u32))
        let (spelling, supplied, _) = try application(bytes, parsed, interface_type)
        let present(interface_index) = self.names.get(spelling) else {
            throw CheckError(CheckPhase.Name, interface_type.span, "unresolved local interface")
        }
        let definition = read self.declarations[*interface_index]
        var arguments = take supplied
        let target = Target.Scalar(scalar)
        try definition.complete_arguments(target, mut arguments, interface_type.span)
        let key = target.key(arguments.as_slice())
        let identifier = node(parsed, child(parsed, annotation, 2u32))
        let associated = try name(bytes, parsed, identifier)
        let index = try self.associated_index(*interface_index, associated, identifier.span)
        if definition.associated_families[index] {
            throw CheckError(CheckPhase.Type, identifier.span, "associated family requires a region argument")
        }
        let instance = try definition.selected(key, annotation.span)
        try self.instances[instance].scalar_associated_type(index, annotation.span)
    }
}
