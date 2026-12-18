// The compilation's TypeStore and the annotation pass that names every written type by a TypeId.
// Ports bootstrap/semantics/regions.cpp Checker::annotation (and the erased/opaque parts of
// interfaces.cpp interfaceAnnotation/interfaceBound) over the native name resolution. Declaration-
// level annotations follow the seed's non-semantic path: regions are unspecified and erased.
import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, TypeIdentity };
import nylon_types.store.records.{ AggregateKind, CallableParameter, CallableType, ErasedType, LayoutKind, ParameterMode, TypeBinding,
    TypeField, TypeId, VariantType };
import nylon_types.store.regions.RegionId;
import nylon_types.store.store.TypeStore;
import nylon_types.store.numeric.builtin_type;
import super.super.generics.seed_generics;
import super.super.interface_solving.interfaces;
import super.super.{ CheckError, CheckPhase, CheckReason, Declarations, NominalType, SourceModule, child, name, node, source_file, unsupported_reason };
import super.super.resolution.imports.import_scope;
import super.super.resolution.name_lookup.declared_module;
import super.super.resolution.intrinsics.operator_span;
import super.nominal_types.{ annotation_nominal, enum_layout, generic_alias_parameters, product_member };

// One generic environment: written names of type and const parameters with their store identities.
pub type TypeScope { names: List<List<u8>>; types: List<TypeId>; bounds: List<(TypeId, interfaces.InterfaceId)> }

extend TypeScope {
    pub static fn empty(): TypeScope { TypeScope(List<List<u8>>(), List<TypeId>(), List<(TypeId, interfaces.InterfaceId)>()) }
    fn duplicate(): TypeScope {
        var names = List<List<u8>>()
        var types = List<TypeId>()
        var bounds = List<(TypeId, interfaces.InterfaceId)>()
        for position in 0usize..self.names.len() {
            names.push(self.names[position].as_slice().to_vec())
            { let copied0 = self.types[position]; types.push(copied0) }
        }
        for position in 0usize..self.bounds.len() { let copied = self.bounds[position]; bounds.push(copied) }
        TypeScope(take names, take types, take bounds)
    }
    pub mut fn bind(read spelling: [u8], ty: TypeId) {
        self.names.push(spelling.to_vec())
        { let copied0 = ty; self.types.push(copied0) }
    }
    fn find(read spelling: [u8]): TypeId? {
        var position = self.names.len()
        while position > 0usize {
            position -= 1usize
            if self.names[position].as_slice() == spelling { return present(self.types[position]) }
        }
        none
    }
    mut fn add_bound(subject: TypeId, contract: interfaces.InterfaceId) {
        self.bounds.push((subject, contract))
    }
}

pub type TypeRegistry {
    pub store: TypeStore
    pub products: Map<(usize, usize), TypeId>
    pub enumerations: Map<(usize, usize), TypeId>
    // Erased interface identities: (module, interface) -> the store's erased declaration number.
    pub interface_numbers: Map<(usize, usize), u32>
    // Per module: span begin of an outermost written type -> its TypeId.
    pub annotations: List<Map<u32, TypeId>>
    // Generic parameters of a nominal declaration, in declaration order.
    product_parameters: Map<(usize, usize), List<TypeId>>
    enumeration_parameters: Map<(usize, usize), List<TypeId>>
    opaque_count: usize
}

extend TypeRegistry {
    pub static fn new(modules: usize): TypeRegistry {
        TypeRegistry.for_target(modules, nylon_types.target.hosted_target())
    }

    pub static fn for_target(modules: usize, target: nylon_types.target.Target): TypeRegistry {
        var annotations = List<Map<u32, TypeId>>()
        for _ in 0usize..modules { annotations.push(Map<u32, TypeId>()) }
        var store = TypeStore.for_target(target)
        store.intern_generic_params()
        TypeRegistry(take store, Map<(usize, usize), TypeId>(), Map<(usize, usize), TypeId>(),
            Map<(usize, usize), u32>(), take annotations, Map<(usize, usize), List<TypeId>>(),
            Map<(usize, usize), List<TypeId>>(), 0usize)
    }

    pub fn annotation(module_index: usize, span_begin: u32): TypeId? {
        if module_index >= self.annotations.len() { return none }
        if let present(found) = self.annotations[module_index].get(span_begin) { return present(*found) }
        none
    }

    pub fn product_type(id: ProductId): TypeId? {
        if let present(found) = self.products.get((id.module_index, id.index)) { return present(*found) }
        self.store.product_id_type(id)
    }

    pub fn enumeration_type(id: EnumId): TypeId? {
        if let present(found) = self.enumerations.get((id.module_index, id.index)) { return present(*found) }
        self.store.enumeration_id_type(id)
    }
}

fn copy_types(read values: [TypeId]): List<TypeId> {
    var result = List<TypeId>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { { let copied0 = byte; out.push(copied0) } } }

// Canonical `package::module::Name` spelling of a declaration, as the seed's definition names.
fn canonical_name(read sources: List<SourceModule>, module_index: usize, read spelling: [u8]): List<u8> {
    var parts = List<List<u8>>()
    var current = module_index
    while let present(parent) = sources[current].parent {
        var keys = sources[parent].modules.keys()
        var found = false
        while let present(key) = keys.next() {
            if let present(link) = sources[parent].modules.get(key.as_slice().to_vec()), link.index == current {
                parts.push(key.as_slice().to_vec())
                found = true
                break
            }
        }
        if !found { break }
        current = parent
    }
    var out = List<u8>()
    var position = parts.len()
    while position > 0usize {
        position -= 1usize
        append(mut out, parts[position].as_slice())
        append(mut out, b"::")
    }
    append(mut out, spelling)
    out
}

fn is_type_node(kind: NodeKind): bool {
    let ordinal = kind as u32
    kind.is(NodeKind.TypeName) || (ordinal >= (NodeKind.TypeGroup as u32) && ordinal <= (NodeKind.TypeEffect as u32))
}

fn operator_word<region r>(read bytes: [u8] from r, read parsed: Parsed, item: SyntaxNode): read [u8] from r {
    let present(operation) = item.operation else { return read bytes[0usize..0usize] }
    let span = parsed.tokens[operation as usize].span
    read bytes[span.begin as usize..span.end as usize]
}

// Declares every nominal product and enumeration, with its generic parameters, before any field is
// resolved, so fields may name any nominal type of the compilation.
pub fn declare_nominals(read sources: List<SourceModule>, read declarations: List<Declarations>, mut registry: TypeRegistry) {
    for owner in 0usize..declarations.len() {
        let scope = read declarations[owner]
        for index in 0usize..scope.products.len() {
            let header = read scope.products[index]
            if header.application.is_present() { continue }
            if let present(fields) = header.tuple_fields.as_view(),
                !fields.is_empty() || header.name.is_empty() || header.name[0usize] == 40u8 { continue }
            let ty = registry.store.declare_product(canonical_name(sources, owner, header.name.as_slice()), header.copyable)
            if header.c_layout || node(source_file(sources, owner).syntax, header.declaration).kind.is(NodeKind.Union) {
                var layout = nylon_types.store.records.ProductLayout.new()
                if header.c_layout { layout.kind = LayoutKind.C }
                if node(source_file(sources, owner).syntax, header.declaration).kind.is(NodeKind.Union) { layout.union_type = true }
                registry.store.set_product_layout(ty, take layout)
            }
            { let copied0 = ty; let _ = registry.products.insert((owner, index), copied0) }
            registry.store.register_native_product(ProductId(owner, index), ty, !header.regions.is_empty())
            var parameters = List<TypeId>()
            for parameter in header.parameters.as_slice() {
                parameters.push(registry.store.declare_parameter(parameter.name.as_slice().to_vec(), false, !parameter.unsized))
            }
            if !parameters.is_empty() { registry.store.set_generic_parameters(ty, copy_types(parameters.as_slice())) }
            let _ = registry.product_parameters.insert((owner, index), take parameters)
        }
        for index in 0usize..scope.enumerations.len() {
            let header = read scope.enumerations[index]
            if header.application.is_present() { continue }
            let ty = registry.store.declare_product(canonical_name(sources, owner, header.name.as_slice()), header.copyable,
                AggregateKind.Enumeration)
            let source = source_file(sources, owner)
            let item = node(source.syntax, header.declaration)
            var explicit_discriminant = false
            for position in item.children.begin..item.children.end {
                let variant = node(source.syntax, source.syntax.children[position as usize])
                if !variant.kind.is(NodeKind.VariantDeclaration) || variant.children.begin == variant.children.end { continue }
                if node(source.syntax, source.syntax.children[(variant.children.end - 1u32) as usize]).kind.is(NodeKind.DefaultValue) {
                    explicit_discriminant = true
                }
            }
            if let success((c, tag, transparent)) = capture enum_layout(source.bytes.as_slice(), source.syntax,
                item, item.children.end - item.children.begin) {
                if c || tag.is_present() || transparent || explicit_discriminant {
                    var layout = nylon_types.store.records.ProductLayout.new()
                    if c { layout.kind = LayoutKind.C }
                    else if transparent { layout.kind = LayoutKind.Transparent }
                    else if tag.is_present() { layout.kind = LayoutKind.Integer }
                    if let present(span) = tag {
                        if let present(scalar) = super.super.integers.integer_type(read source.bytes[span.begin as usize..span.end as usize]) {
                            layout.tag = scalar_type(scalar)
                        }
                    }
                    for variant in header.variants.as_slice() {
                        let tag = if let present(tag) = header.representation.tag() { tag } else { Scalar.I32 }
                        let bits = variant.discriminant_bits
                        let negative = tag.is_signed() && bits > (tag.integer_mask() >> 1u32)
                        let magnitude = if negative { tag.integer_mask() - bits + 1u128 } else { bits }
                        layout.discriminants.push(nylon_types.store.records.NumericLiteral(magnitude as u64, (magnitude >> 64u32) as u64,
                            List<u8>(), negative, none))
                    }
                    registry.store.set_product_layout(ty, take layout)
                }
            }
            { let copied0 = ty; let _ = registry.enumerations.insert((owner, index), copied0) }
            registry.store.register_native_enumeration(EnumId(owner, index), ty)
            var parameters = List<TypeId>()
            for parameter in header.parameters.as_slice() {
                parameters.push(registry.store.declare_parameter(parameter.name.as_slice().to_vec(), false, !parameter.unsized))
            }
            if !parameters.is_empty() { registry.store.set_generic_parameters(ty, copy_types(parameters.as_slice())) }
            let _ = registry.enumeration_parameters.insert((owner, index), take parameters)
        }
        for index in 0usize..scope.interfaces.declaration_count() {
            let number = registry.interface_numbers.len() as u32
            let _ = registry.interface_numbers.insert((owner, index), number)
        }
    }
}

// Defines the fields of every product and the variants of every enumeration.
pub fn define_nominals(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_mounts = read mounts[sources[owner].package_index]
        for index in 0usize..declarations[owner].products.len() {
            let header = read declarations[owner].products[index]
            // Interned applications and tuples carry syntax of another declaration; their fields are
            // the origin's fields under substitution, which instantiation derives.
            if header.application.is_present() { continue }
            if let present(tfields) = header.tuple_fields.as_view() {
                if !tfields.is_empty() || header.name.is_empty() || header.name[0usize] == 40u8 { continue }
                let ty = *registry.products.get((owner, index)).or_panic()
                registry.store.define_product(ty, List<TypeField>())
                continue
            }
            let ty = *registry.products.get((owner, index)).or_panic()
            var scope = TypeScope.empty()
            if let present(parameters) = registry.product_parameters.get((owner, index)) {
                for position in 0usize..header.parameters.len() {
                    scope.bind(header.parameters[position].name.as_slice(), parameters[position])
                }
            }
            scope.bind(b"Self", ty)
            var fields = List<TypeField>()
            for position in header.members.children.begin..header.members.children.end {
                let field = node(parsed, parsed.children[position as usize])
                if !field.kind.is(NodeKind.FieldDeclaration) { continue }
                let (field_name, annotation, _) = try product_member(bytes, parsed, field)
                // A field the store cannot name yet stays unknown; its legacy resolution still applies.
                let field_type = match capture resolve_type(sources, declarations, package_mounts, libraries, mut registry, owner, scope, annotation) {
                    success(ty) => ty,
                    failure(_) => TypeId.unknown()
                }
                fields.push(TypeField(take field_name, field_type))
            }
            registry.store.define_product(ty, take fields)
        }
        for index in 0usize..declarations[owner].enumerations.len() {
            let header = read declarations[owner].enumerations[index]
            if header.application.is_present() { continue }
            let ty = *registry.enumerations.get((owner, index)).or_panic()
            var scope = TypeScope.empty()
            if let present(parameters) = registry.enumeration_parameters.get((owner, index)) {
                for position in 0usize..header.parameters.len() {
                    scope.bind(header.parameters[position].name.as_slice(), parameters[position])
                }
            }
            scope.bind(b"Self", ty)
            var fields = List<TypeField>()
            var variants = List<VariantType>()
            for variant in header.variants.as_slice() {
                var members = List<u32>()
                var ordinal = 0usize
                for position in variant.fields.begin..variant.fields.end {
                    let payload = node(parsed, parsed.children[position as usize])
                    let named = payload.kind.is(NodeKind.Members)
                    let count = if named { (payload.children.end - payload.children.begin) as usize } else { 1usize }
                    for index in 0usize..count {
                        let (spelling, annotation) = if named {
                            let member = node(parsed, child(parsed, payload, index as u32))
                            let (spelling, annotation, _) = try product_member(bytes, parsed, member)
                            (spelling, annotation)
                        } else { (ordinal_text(ordinal), payload) }
                        let payload_type = match capture resolve_type(sources, declarations, package_mounts, libraries, mut registry, owner, scope, annotation) {
                            success(ty) => ty,
                            failure(_) => TypeId.unknown()
                        }
                        members.push(fields.len() as u32)
                        var field_name = variant.name.as_slice().to_vec()
                        append(mut field_name, b".")
                        append(mut field_name, spelling.as_slice())
                        fields.push(TypeField(take field_name, payload_type))
                        ordinal += 1usize
                    }
                }
                variants.push(VariantType(variant.name.as_slice().to_vec(), take members))
            }
            registry.store.define_enumeration(ty, take variants, take fields)
        }
    }
    // Instances interned before their origin's fields were known take them now.
    var origins = List<TypeId>()
    var keys = registry.product_parameters.keys()
    while let present(key) = keys.next() {
        if registry.product_parameters.get(*key).or_panic().is_empty() { continue }
        if let present(ty) = registry.products.get(*key) { { let copied0 = *ty; origins.push(copied0) } }
    }
    var enum_keys = registry.enumeration_parameters.keys()
    while let present(key) = enum_keys.next() {
        if registry.enumeration_parameters.get(*key).or_panic().is_empty() { continue }
        if let present(ty) = registry.enumerations.get(*key) { { let copied0 = *ty; origins.push(copied0) } }
    }
    registry.store.refresh_product_instances(origins.as_slice())
}

fn ordinal_text(value: usize): List<u8> {
    if value == 0usize { return b"0".to_vec() }
    var digits = List<u8>()
    var rest = value
    while rest > 0usize {
        { let copied0 = (rest % 10usize) as u8 + 48u8; digits.push(copied0) }
        rest = rest / 10usize
    }
    digits.reverse()
    digits
}

// Records the TypeId of every outermost written type of every module, resolving names in the
// generic environment of the enclosing declarations.
pub fn annotate_modules(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        if parsed.nodes.is_empty() { continue }
        let package_mounts = read mounts[sources[owner].package_index]
        let root = node(parsed, NodeId(0u32))
        var scope = TypeScope.empty()
        try annotate_node(sources, declarations, package_mounts, libraries, mut registry, owner, mut scope, root)
        var is_library = false
        for lib_entry in libraries {
            if sources[lib_entry.value].package_index == sources[owner].package_index { is_library = true; break }
        }
        if !is_library, let present(module_root) = parsed.root {
            var validation_scope = TypeScope.empty()
            try validate_module_parameters(sources, declarations, package_mounts, libraries, mut registry,
                owner, mut validation_scope, node(parsed, module_root))
        }
    }
}

fn validate_module_parameters(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize,
    mut scope: TypeScope, item: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.Parameter) {
        let count = item.children.end - item.children.begin
        if count >= 2u32 {
            let first = node(parsed, child(parsed, item, 0u32))
            let name_node = if first.kind.is(NodeKind.Modifier) && count >= 3u32 {
                node(parsed, child(parsed, item, 1u32))
            } else { first }
            var ann_pos = count
            while ann_pos > 0u32 {
                ann_pos -= 1u32
                let candidate = node(parsed, child(parsed, item, ann_pos))
                if is_type_node(candidate.kind) {
                    try check_tuple_prefix_sized(sources, declarations, mounts, libraries, mut registry, owner, scope, candidate, name_node.span)
                    try check_associated_family_arguments(sources, declarations, mounts, libraries, mut registry, owner, scope, candidate, name_node.span)
                    try check_projection_implementation(sources, declarations, mounts, libraries, owner, scope, candidate, name_node.span)
                    break
                }
            }
        }
        return
    }
    let opens_scope = item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.Product) ||
        item.kind.is(NodeKind.Enumeration) || item.kind.is(NodeKind.Extension) ||
        item.kind.is(NodeKind.Interface)
    if opens_scope {
        var inner = scope.duplicate()
        for position in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[position as usize])
            if part.kind.is(NodeKind.GenericParameters) {
                try bind_generic_parameters(sources, declarations, mounts, libraries, mut registry, owner, mut inner, part)
            } else if part.kind.is(NodeKind.Constraints) {
                for cp in part.children.begin..part.children.end {
                    let clause = node(parsed, parsed.children[cp as usize])
                    if clause.children.end - clause.children.begin != 2u32 { continue }
                    let subj = node(parsed, child(parsed, clause, 0u32))
                    let blist = node(parsed, child(parsed, clause, 1u32))
                    if !subj.kind.is(NodeKind.TypeName) || subj.children.end - subj.children.begin != 1u32 || !blist.kind.is(NodeKind.Bounds) { continue }
                    let spelling = read bytes[subj.span.begin as usize..subj.span.end as usize]
                    var adds_copy = false
                    for bi in blist.children.begin..blist.children.end {
                        let bound = node(parsed, parsed.children[bi as usize])
                        if read bytes[bound.span.begin as usize..bound.span.end as usize] == b"Copy" { adds_copy = true; break }
                    }
                    if adds_copy, let present(prev) = inner.find(spelling), !registry.store.is_copy(prev) {
                        let empty_assumptions = List<TypeId>()
                        let sized = registry.store.is_sized(prev, empty_assumptions.as_slice())
                        let updated = registry.store.declare_parameter(spelling.to_vec(), true, sized)
                        inner.bind(spelling, updated)
                    }
                }
            }
        }
        for position in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[position as usize])
            if part.kind.is(NodeKind.Parameters) || part.kind.is(NodeKind.Parameter) ||
                part.kind.is(NodeKind.Members) || part.kind.is(NodeKind.ModuleBody) ||
                part.kind.is(NodeKind.Function) || part.kind.is(NodeKind.Product) ||
                part.kind.is(NodeKind.Enumeration) || part.kind.is(NodeKind.Extension) ||
                part.kind.is(NodeKind.Interface) || part.kind.is(NodeKind.Block) {
                try validate_module_parameters(sources, declarations, mounts, libraries, mut registry, owner, mut inner, part)
            }
        }
        return
    }
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Module) || part.kind.is(NodeKind.ModuleBody) ||
            part.kind.is(NodeKind.Members) || part.kind.is(NodeKind.Parameters) ||
            part.kind.is(NodeKind.Parameter) || part.kind.is(NodeKind.Function) ||
            part.kind.is(NodeKind.Product) || part.kind.is(NodeKind.Enumeration) ||
            part.kind.is(NodeKind.Extension) || part.kind.is(NodeKind.Interface) ||
            part.kind.is(NodeKind.Block) {
            try validate_module_parameters(sources, declarations, mounts, libraries, mut registry, owner, mut scope, part)
        }
    }
}

fn bind_generic_parameters(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    owner: usize, mut scope: TypeScope, parameters: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for position in parameters.children.begin..parameters.children.end {
        let parameter = node(parsed, parsed.children[position as usize])
        if !parameter.kind.is(NodeKind.GenericParameter) { continue }
        let word = operator_word(bytes, parsed, parameter)
        if word == b"region" { continue }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
        let ty = if word == b"const" {
            var value_type = TypeId.unknown()
            for part_pos in parameter.children.begin + 1u32..parameter.children.end {
                let part = node(parsed, parsed.children[part_pos as usize])
                if is_type_node(part.kind) {
                    if let success(resolved) = capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, part) {
                        value_type = resolved
                    }
                    break
                }
            }
            registry.store.declare_const_parameter(spelling.as_slice().to_vec(), value_type)
        } else {
            var is_unsized = false
            var is_copy = false
            for part_pos in parameter.children.begin + 1u32..parameter.children.end {
                let part = node(parsed, parsed.children[part_pos as usize])
                if !part.kind.is(NodeKind.Bounds) { continue }
                for b_pos in part.children.begin..part.children.end {
                    let bound = node(parsed, parsed.children[b_pos as usize])
                    let b_text = read bytes[bound.span.begin as usize..bound.span.end as usize]
                    if b_text == b"unsized" { is_unsized = true }
                    else if b_text == b"Copy" { is_copy = true }
                }
            }
            registry.store.declare_parameter(spelling.as_slice().to_vec(), is_copy, !is_unsized)
        }
        scope.bind(spelling.as_slice(), ty)
        for part_pos in parameter.children.begin + 1u32..parameter.children.end {
            let part = node(parsed, parsed.children[part_pos as usize])
            if !part.kind.is(NodeKind.Bounds) { continue }
            for b_pos in part.children.begin..part.children.end {
                let bound = node(parsed, parsed.children[b_pos as usize])
                let head = if bound.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                if !head.kind.is(NodeKind.TypeName) { continue }
                if let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, head) {
                    scope.add_bound(ty, contract)
                }
            }
        }
    }
}

fn check_tuple_prefix_sized(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize,
    read scope: TypeScope, annotation: SyntaxNode, span: Span): Unit throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    var current = annotation
    while current.kind.is(NodeKind.TypeGroup) || current.kind.is(NodeKind.TypeSources) ||
        current.kind.is(NodeKind.TypeBorrow) || current.kind.is(NodeKind.TypePinned) {
        if current.children.begin >= current.children.end { return }
        current = node(parsed, child(parsed, current, 0u32))
    }
    if !current.kind.is(NodeKind.TypeTuple) { return }
    let count = current.children.end - current.children.begin
    if count < 2u32 { return }
    let empty_assumptions = List<TypeId>()
    for idx in 0u32..(count - 1u32) {
        let elem = node(parsed, child(parsed, current, idx))
        if let success(ty) = capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, elem) {
            if !ty.is_unknown() && !registry.store.is_sized(ty, empty_assumptions.as_slice()) {
                throw CheckError(CheckPhase.Type, span,
                    "by-value use of a possibly unsized type parameter requires a Sized bound")
            }
        }
        try check_tuple_prefix_sized(sources, declarations, mounts, libraries, mut registry, owner, scope, elem, span)
    }
    try check_tuple_prefix_sized(sources, declarations, mounts, libraries, mut registry, owner, scope,
        node(parsed, child(parsed, current, count - 1u32)), span)
}

fn bad_family_arguments(span: Span): CheckError {
    CheckError(CheckPhase.Type, span, "associated family arguments do not satisfy their declared constraints")
}

fn check_associated_family_arguments(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize,
    read scope: TypeScope, annotation: SyntaxNode, span: Span): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var current = annotation
    while current.kind.is(NodeKind.TypeGroup) || current.kind.is(NodeKind.TypeSources) ||
        current.kind.is(NodeKind.TypeBorrow) || current.kind.is(NodeKind.TypePinned) ||
        current.kind.is(NodeKind.TypeOptional) {
        if current.children.begin >= current.children.end { return }
        current = node(parsed, child(parsed, current, 0u32))
    }
    let (projection, args_opt) = if current.kind.is(NodeKind.TypeApply) && current.children.end - current.children.begin == 2u32 {
        let base = node(parsed, child(parsed, current, 0u32))
        if !base.kind.is(NodeKind.TypeProjection) { return }
        (base, present(node(parsed, child(parsed, current, 1u32))))
    } else if current.kind.is(NodeKind.TypeProjection) {
        let pcount = current.children.end - current.children.begin
        if pcount == 4u32 { (current, present(node(parsed, child(parsed, current, 3u32)))) }
        else { (current, none) }
    } else { return }
    let proj_count = projection.children.end - projection.children.begin
    if proj_count != 3u32 && proj_count != 4u32 { return }
    let iface_node = node(parsed, child(parsed, projection, 1u32))
    let iface_head = if iface_node.kind.is(NodeKind.TypeApply) && iface_node.children.end > iface_node.children.begin {
        node(parsed, child(parsed, iface_node, 0u32))
    } else { iface_node }
    let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(sources, declarations,
        mounts, libraries, owner, iface_head) else { return }
    let assoc_node = node(parsed, child(parsed, projection, 2u32))
    if !assoc_node.kind.is(NodeKind.Name) { return }
    let assoc_name = try name(bytes, parsed, assoc_node)
    let present(binder_id) = declarations[iface_id.module_index].interfaces.associated_family_binder(iface_id.index, assoc_name) else { return }
    let iface_source = source_file(sources, iface_id.module_index)
    let iface_parsed = read iface_source.syntax
    let iface_bytes = iface_source.bytes.as_slice()
    let binder = node(iface_parsed, binder_id)
    let param_count = binder.children.end - binder.children.begin
    let present(args_node) = args_opt else {
        if param_count > 0u32 { throw bad_family_arguments(span) }
        return
    }
    let arg_count = args_node.children.end - args_node.children.begin
    if arg_count != param_count { throw bad_family_arguments(span) }
    for idx in 0u32..param_count {
        let param = node(iface_parsed, child(iface_parsed, binder, idx))
        let arg = node(parsed, child(parsed, args_node, idx))
        let word = operator_word(iface_bytes, iface_parsed, param)
        if word == b"region" {
            if !arg.kind.is(NodeKind.TypeRegionArgument) { throw bad_family_arguments(span) }
            continue
        }
        if word == b"const" {
            if arg.kind.is(NodeKind.TypeConstArgument) { continue }
            if arg.kind.is(NodeKind.TypeName) && arg.children.end - arg.children.begin == 1u32 {
                let spelling = read bytes[arg.span.begin as usize..arg.span.end as usize]
                if let present(tid) = scope.find(spelling), registry.store.is_const_parameter(tid) { continue }
            }
            throw bad_family_arguments(span)
        }
        if arg.kind.is(NodeKind.TypeRegionArgument) || arg.kind.is(NodeKind.TypeConstArgument) { throw bad_family_arguments(span) }
        let written = if arg.kind.is(NodeKind.TypeArgument) && arg.children.end > arg.children.begin {
            node(parsed, child(parsed, arg, arg.children.end - arg.children.begin - 1u32))
        } else { arg }
        let actual_ty = match capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, written) {
            success(t) => t,
            failure(_) => TypeId.unknown()
        }
        for part_pos in param.children.begin + 1u32..param.children.end {
            let part = node(iface_parsed, iface_parsed.children[part_pos as usize])
            if !part.kind.is(NodeKind.Bounds) { continue }
            for b_pos in part.children.begin..part.children.end {
                let bound = node(iface_parsed, iface_parsed.children[b_pos as usize])
                let b_text = read iface_bytes[bound.span.begin as usize..bound.span.end as usize]
                if b_text == b"Copy" {
                    if !actual_ty.is_unknown() && !registry.store.is_copy(actual_ty) { throw bad_family_arguments(span) }
                } else if bound.kind.is(NodeKind.TypeCallable) {
                    let empty = TypeScope.empty()
                    if let success(expected_ty) = capture resolve_type(sources, declarations, mounts, libraries,
                        mut registry, iface_id.module_index, empty, bound) {
                        if !expected_ty.is_unknown() && !actual_ty.is_unknown() && !expected_ty.same(actual_ty) {
                            throw bad_family_arguments(span)
                        }
                    }
                }
            }
        }
    }
}

// The arguments of an implemented interface (`extend T implements I<A>`) against the kinds and
// bounds `I` declares: a `const` parameter takes a constant, a type parameter a type, and a type
// parameter with a `Copy` bound a Copy type. `contract` is the written interface application and
// `span` the implementation the error is reported at.
pub fn check_interface_arguments(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize,
    contract: SyntaxNode, span: Span): Unit throws CheckError {
    if !contract.kind.is(NodeKind.TypeApply) || contract.children.end - contract.children.begin != 2u32 { return }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let head = node(parsed, child(parsed, contract, 0u32))
    let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(sources, declarations,
        mounts, libraries, owner, head) else { return }
    let count = declarations[iface_id.module_index].interfaces.parameter_count(iface_id.index)
    let arguments = node(parsed, child(parsed, contract, 1u32))
    let scope = TypeScope.empty()
    var position = 0usize
    for at in arguments.children.begin..arguments.children.end {
        let argument = node(parsed, parsed.children[at as usize])
        if argument.kind.is(NodeKind.TypeRegionArgument) { continue }
        // An associated type equality names no parameter.
        if argument.kind.is(NodeKind.TypeArgument) && argument.children.end - argument.children.begin == 2u32 { continue }
        // A count mismatch is reported where the implementation is registered.
        if position >= count { return }
        let constant = declarations[iface_id.module_index].interfaces.constant_parameter(iface_id.index, position)
        let copy_bound = declarations[iface_id.module_index].interfaces.copy_parameter(iface_id.index, position)
        position += 1usize
        if argument.kind.is(NodeKind.TypeConstArgument) {
            if !constant { throw bad_interface_arguments(span) }
            continue
        }
        if !constant && !copy_bound { continue }
        let written = if argument.kind.is(NodeKind.TypeArgument) && argument.children.end > argument.children.begin {
            node(parsed, child(parsed, argument, argument.children.end - argument.children.begin - 1u32))
        } else { argument }
        let actual_ty = match capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, written) {
            success(t) => t,
            failure(_) => TypeId.unknown()
        }
        // A name that is no type (a named constant) is left to the constant's own checks.
        if actual_ty.is_unknown() || registry.store.is_const_parameter(actual_ty) { continue }
        if constant { throw bad_interface_arguments(span) }
        if copy_bound && !registry.store.is_copy(actual_ty) { throw bad_interface_arguments(span) }
    }
}

fn bad_interface_arguments(span: Span): CheckError {
    CheckError(CheckPhase.Type, span, "interface arguments do not satisfy their declared constraints")
}

// `Unrelated.(Family).Item` names a projection whose concrete base must implement the interface.
// Only a base and an interface of the checked package are decided here: their implementations
// can only be written in that package.
fn check_projection_implementation(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: usize,
    read scope: TypeScope, annotation: SyntaxNode, span: Span): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var current = annotation
    while current.kind.is(NodeKind.TypeGroup) || current.kind.is(NodeKind.TypeSources) ||
        current.kind.is(NodeKind.TypeBorrow) || current.kind.is(NodeKind.TypeOptional) {
        if current.children.begin >= current.children.end { return }
        current = node(parsed, child(parsed, current, 0u32))
    }
    if !current.kind.is(NodeKind.TypeProjection) { return }
    let proj_count = current.children.end - current.children.begin
    if proj_count != 3u32 && proj_count != 4u32 { return }
    let base = node(parsed, child(parsed, current, 0u32))
    if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 1u32 { return }
    let spelling = read bytes[base.span.begin as usize..base.span.end as usize]
    if spelling == b"Self" || scope.find(spelling).is_present() { return }
    let success(present(target)) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, base) else { return }
    var target_module = 0usize
    var declaration_id = NodeId(0u32)
    if let NominalType.Product(product) = target {
        if product.index >= declarations[product.module_index].products.len() { return }
        target_module = product.module_index
        declaration_id = declarations[product.module_index].products[product.index].declaration
    } else if let NominalType.Enumeration(enumeration) = target {
        if enumeration.index >= declarations[enumeration.module_index].enumerations.len() { return }
        target_module = enumeration.module_index
        declaration_id = declarations[enumeration.module_index].enumerations[enumeration.index].declaration
    } else { return }
    // `type Number implements Family { ... }` implements the interface at its declaration.
    let target_src = source_file(sources, target_module)
    let target_parsed = read target_src.syntax
    let declared = node(target_parsed, declaration_id)
    for position in declared.children.begin..declared.children.end {
        if node(target_parsed, target_parsed.children[position as usize]).kind.is(NodeKind.Bounds) { return }
    }
    let iface_node = node(parsed, child(parsed, current, 1u32))
    let iface_head = if iface_node.kind.is(NodeKind.TypeApply) && iface_node.children.end > iface_node.children.begin {
        node(parsed, child(parsed, iface_node, 0u32))
    } else { iface_node }
    let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
        mounts, libraries, owner, iface_head) else { return }
    let package = sources[owner].package_index
    if sources[target_module].package_index != package || sources[contract.module_index].package_index != package { return }
    for mod_idx in 0usize..sources.len() {
        if sources[mod_idx].package_index != package { continue }
        let ext_src = source_file(sources, mod_idx)
        let ext_parsed = read ext_src.syntax
        let ext_bytes = ext_src.bytes.as_slice()
        let ext_scope = read declarations[mod_idx]
        for pass in 0u8..2u8 {
            let extensions = if pass == 0u8 { ext_scope.generic_extensions.as_slice() } else { ext_scope.nominal_implementations.as_slice() }
            for extension in extensions {
                let item = node(ext_parsed, extension.id)
                if item.kind.is(NodeKind.NegativeExtension) { continue }
                let binder_index = extension.offset + (interfaces.unsafe_extension(ext_bytes, ext_parsed, extension) as u32)
                let has_binder = item.children.end - item.children.begin > binder_index &&
                    node(ext_parsed, child(ext_parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
                let offset = binder_index + (has_binder as u32)
                if item.children.end - item.children.begin < offset + 2u32 { return }
                let contract_node = node(ext_parsed, child(ext_parsed, item, offset + 1u32))
                let contract_head = if contract_node.kind.is(NodeKind.TypeApply) && contract_node.children.end > contract_node.children.begin {
                    node(ext_parsed, child(ext_parsed, contract_node, 0u32))
                } else { contract_node }
                let success(present(NominalType.Interface(implemented))) = capture annotation_nominal(sources, declarations,
                    mounts, libraries, mod_idx, contract_head) else { return }
                if implemented.module_index != contract.module_index || implemented.index != contract.index { continue }
                // A blanket implementation may cover the base; leave that to the later solver.
                if pass == 0u8 || has_binder { return }
                let target_node_raw = node(ext_parsed, child(ext_parsed, item, offset))
                let target_node = if target_node_raw.kind.is(NodeKind.TypeApply) && target_node_raw.children.end > target_node_raw.children.begin {
                    node(ext_parsed, child(ext_parsed, target_node_raw, 0u32))
                } else { target_node_raw }
                let success(present(implementing)) = capture annotation_nominal(sources, declarations,
                    mounts, libraries, mod_idx, target_node) else { return }
                if let NominalType.Product(left) = implementing, let NominalType.Product(right) = target,
                    left.module_index == right.module_index && left.index == right.index { return }
                if let NominalType.Enumeration(left) = implementing, let NominalType.Enumeration(right) = target,
                    left.module_index == right.module_index && left.index == right.index { return }
                // An alias or another spelling of the base is left to the later solver.
                if let NominalType.Alias(_) = implementing { return }
            }
        }
    }
    throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound: projection base does not implement this interface")
}

fn annotate_node(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize,
    mut scope: TypeScope, item: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.Parameter) && item.children.end - item.children.begin >= 2u32 {
        let param_name = node(parsed, child(parsed, item, 0u32))
        let param_ann = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
        if is_type_node(param_ann.kind) {
            try check_tuple_prefix_sized(sources, declarations, mounts, libraries, mut registry, owner, scope, param_ann, param_name.span)
            try check_associated_family_arguments(sources, declarations, mounts, libraries, mut registry, owner, scope, param_ann, param_name.span)
        }
    }
    if is_type_node(item.kind) {
        if !registry.annotations[owner].contains_key(item.span.begin) {
            match capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, item) {
                success(ty) => {
                    if !ty.is_unknown() && registry.store.type_parameters(ty).is_empty() &&
                        (nylon_types.store.layout.object_layout(registry.store, ty).is_present() || item.kind.is(NodeKind.TypeOutcome) ||
                            item.kind.is(NodeKind.TypeOptional) || item.kind.is(NodeKind.TypeTuple)) {
                        // An optional iterator item can keep a view's mode, tuple, or an outcome payload.
                        if registry.store.is_view(ty) || item.kind.is(NodeKind.TypeOutcome) || item.kind.is(NodeKind.TypeTuple) {
                            let _ = registry.store.optional_data(nylon_types.CopyPayload.Store(ty))
                        }
                        let _ = registry.annotations[owner].insert(item.span.begin, ty)
                    }
                },
                // A type the store cannot name yet keeps its legacy resolution path.
                failure(_) => {}
            }
        }
        for position in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[position as usize])
            try annotate_node(sources, declarations, mounts, libraries, mut registry, owner, mut scope, part)
        }
        return
    }
    let opens_scope = item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.Product) || item.kind.is(NodeKind.Union) ||
        item.kind.is(NodeKind.Enumeration) || item.kind.is(NodeKind.Extension) || item.kind.is(NodeKind.Interface) ||
        item.kind.is(NodeKind.Alias)
    let depth = scope.names.len()
    let bound_depth = scope.bounds.len()
    if opens_scope {
        for position in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[position as usize])
            if part.kind.is(NodeKind.GenericParameters) {
                try bind_generic_parameters(sources, declarations, mounts, libraries, mut registry, owner, mut scope, part)
            }
        }
        if item.kind.is(NodeKind.Extension) {
            // The extended type is the first written type after the generic parameters.
            for position in item.children.begin..item.children.end {
                let part = node(parsed, parsed.children[position as usize])
                if is_type_node(part.kind) {
                    if let success(target) = capture resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, part) {
                        scope.bind(b"Self", target)
                    }
                    break
                }
            }
        }
    }
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        try annotate_node(sources, declarations, mounts, libraries, mut registry, owner, mut scope, part)
    }
    scope.names.truncate(depth)
    scope.types.truncate(depth)
    scope.bounds.truncate(bound_depth)
}

fn library_product(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    read registry: TypeRegistry, read library: [u8], read module_name: [u8], read type_name: [u8], span: Span): TypeId throws CheckError {
    let present(root) = libraries.get(library.to_vec()) else {
        throw CheckError(CheckPhase.Name, span, "owner types require the alloc library")
    }
    let present(found_module) = declared_module(sources, *root, module_name.to_vec()) else {
        throw CheckError(CheckPhase.Name, span, "owner types require the alloc library")
    }
    let present(found) = declarations[found_module.index].type_names.get(type_name.to_vec()) else {
        throw CheckError(CheckPhase.Name, span, "owner types require the alloc library")
    }
    let NominalType.Product(origin) = *found else { throw CheckError(CheckPhase.Name, span, "owner types require the alloc library") }
    let present(ty) = registry.product_type(origin) else { throw unsupported_reason(span, CheckReason.MissingNominalTypeIdentity) }
    ty
}

fn argument_types(read sources: List<SourceModule>, read declarations: List<Declarations>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize, read scope: TypeScope,
    arguments: SyntaxNode, read expected_params: [TypeId]): List<TypeId> throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    var result = List<TypeId>()
    for position in arguments.children.begin..arguments.children.end {
        let argument = node(parsed, parsed.children[position as usize])
        if argument.kind.is(NodeKind.TypeRegionArgument) { continue }
        if argument.kind.is(NodeKind.TypeConstArgument) {
            let arg_idx = result.len()
            let expected_const = if arg_idx < expected_params.len() && registry.store.is_const_parameter(expected_params[arg_idx]) {
                let vt = registry.store.parameter(expected_params[arg_idx]).value_type
                if !vt.is_unknown() { vt } else { TypeId.usize() }
            } else { TypeId.usize() }
            let const_ty = try seed_generics.constant_type(mut registry.store, source_file(sources, owner), none,
                scope.names.as_slice(), scope.types.as_slice(), argument, expected_const)
            result.push(const_ty)
            continue
        }
        let written = if argument.kind.is(NodeKind.TypeArgument) {
            node(parsed, child(parsed, argument, argument.children.end - argument.children.begin - 1u32))
        } else { argument }
        result.push(try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, written))
    }
    result
}

// Instantiates a generic nominal with written arguments, filling omitted trailing arguments from
// the declaration's defaults (substituted with the earlier arguments), as the seed's defaults.
fn instantiate_nominal(read sources: List<SourceModule>, read declarations: List<Declarations>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, origin_module: usize, origin: TypeId,
    read parameters: List<TypeId>, read defaults: List<SyntaxNode?>, take written: List<TypeId>, span: Span): TypeId throws CheckError {
    if written.len() > parameters.len() {
        throw CheckError(CheckPhase.Type, span, "generic type argument count does not match")
    }
    var arguments = take written
    while arguments.len() < parameters.len() {
        let position = arguments.len()
        let present(default_node) = defaults[position] else {
            throw CheckError(CheckPhase.Type, span, "generic type argument count does not match")
        }
        var scope = TypeScope.empty()
        let mounts_of = read mounts
        let value = try resolve_type(sources, declarations, mounts_of, libraries, mut registry, origin_module, scope, default_node)
        var bindings = List<TypeBinding>()
        for prior in 0usize..arguments.len() { bindings.push(TypeBinding(parameters[prior], arguments[prior])) }
        let substituted = registry.store.substitute(value, bindings.as_slice())
        arguments.push(substituted)
    }
    registry.store.instantiate_product(origin, take arguments)
}

fn default_nodes(read parameters: List<super.super.ProductParameter>): List<SyntaxNode?> {
    var result = List<SyntaxNode?>()
    for parameter in parameters.as_slice() { { let copied0 = parameter.default_type; result.push(copied0) } }
    result
}

fn erased_interface(read sources: List<SourceModule>, read declarations: List<Declarations>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize, read scope: TypeScope, bound: SyntaxNode): TypeId throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    var path = bound
    var arguments: SyntaxNode? = none
    if bound.kind.is(NodeKind.TypeApply) {
        path = node(parsed, child(parsed, bound, 0u32))
        arguments = present(node(parsed, child(parsed, bound, 1u32)))
    }
    if !path.kind.is(NodeKind.TypeName) { throw unsupported_reason(bound.span, CheckReason.InvalidErasedInterface) }
    let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations, mounts, libraries, owner, path) else {
        throw CheckError(CheckPhase.Type, bound.span, "unknown interface bound")
    }
    let present(number) = registry.interface_numbers.get((contract.module_index, contract.index)) else { throw unsupported_reason(bound.span, CheckReason.InvalidErasedInterface) }
    let written_name = declarations[contract.module_index].interfaces.declaration_name(contract.index)
    var descriptor = ErasedType.new(canonical_name(sources, contract.module_index, written_name.as_slice()), *number)
    if let present(list) = arguments {
        let no_params = List<TypeId>()
        descriptor.arguments = try argument_types(sources, declarations, mounts, libraries, mut registry, owner, scope, list, no_params.as_slice())
    }
    registry.store.erased_type(take descriptor)
}

// Port of Checker::annotation for one written type.
pub fn resolve_type(read sources: List<SourceModule>, read declarations: List<Declarations>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize, read scope: TypeScope,
    item: SyntaxNode): TypeId throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let count = item.children.end - item.children.begin
    match item.kind {
        NodeKind.TypeGroup => {
            return try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
        },
        NodeKind.TypeFor => {
            // Declaration-level regions are erased: a higher-ranked binder names the same type.
            return try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope,
                node(parsed, child(parsed, item, count - 1u32)))
        },
        NodeKind.TypeSources => {
            return try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
        },
        NodeKind.TypeBorrow => {
            let payload = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
            let mode = if operator_word(bytes, parsed, item) == b"read" { ParameterMode.Read } else { ParameterMode.Mut }
            return registry.store.view_type(payload, mode)
        },
        NodeKind.TypePointer => {
            let payload = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
            let mode = if operator_word(bytes, parsed, item) == b"mut" { ParameterMode.Mut } else { ParameterMode.Read }
            return registry.store.pointer_type(payload, mode)
        },
        NodeKind.TypeSlice => {
            let element = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
            return registry.store.slice_type(element)
        },
        NodeKind.TypeOptional => {
            // The parser emits one node per '?' even when both share the '??' token.
            let payload = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
            var components = List<TypeId>()
            { let copied0 = payload; components.push(copied0) }
            return registry.store.structural(AggregateKind.Optional, take components)
        },
        NodeKind.TypeTuple => {
            var components = List<TypeId>()
            for position in item.children.begin..item.children.end {
                components.push(try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope,
                    node(parsed, parsed.children[position as usize])))
            }
            let size = components.len() as u32
            return registry.store.structural(AggregateKind.Tuple, take components, size)
        },
        NodeKind.TypeOutcome => {
            let arguments = node(parsed, child(parsed, item, 1u32))
            let no_params = List<TypeId>()
            let components = try argument_types(sources, declarations, mounts, libraries, mut registry, owner, scope, arguments, no_params.as_slice())
            return registry.store.structural(AggregateKind.Outcome, take components)
        },
        NodeKind.TypeArray => {
            let element = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
            let length = node(parsed, child(parsed, item, 1u32))
            let count_type = try seed_generics.constant_type(mut registry.store, source_file(sources, owner), none,
                scope.names.as_slice(), scope.types.as_slice(), length, TypeId.usize())
            return registry.store.array_type(element, count_type)
        },
        NodeKind.TypeOwner => {
            let payload_node = node(parsed, child(parsed, item, 0u32))
            var is_local = false
            var is_weak = false
            var is_heap = false
            for ti in item.tokens.begin..payload_node.tokens.begin {
                let sp = parsed.tokens[ti as usize].span
                let tok = read bytes[sp.begin as usize..sp.end as usize]
                if tok == b"local" { is_local = true }
                else if tok == b"weak" { is_weak = true }
                else if tok == b"heap" { is_heap = true }
            }
            let payload = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, payload_node)
            let module_name = if is_heap { b"boxed".to_vec() } else if is_local { b"rc".to_vec() } else { b"arc".to_vec() }
            let type_name = if is_weak { b"Weak".to_vec() } else if is_heap { b"Heap".to_vec() }
                else if is_local { b"LocalShared".to_vec() } else { b"Shared".to_vec() }
            let origin = try library_product(sources, declarations, libraries, registry, b"alloc", module_name.as_slice(), type_name.as_slice(), item.span)
            var arguments = List<TypeId>()
            { let copied0 = payload; arguments.push(copied0) }
            return registry.store.instantiate_product(origin, take arguments)
        },
        NodeKind.TypePinned => {
            let element = node(parsed, child(parsed, item, 0u32))
            if element.kind.is(NodeKind.TypeOwner) {
                // A pinned owner is its own allocation-library type with the owner's layout; weak
                // handles do not own the payload and cannot pin it.
                let inner = node(parsed, child(parsed, element, 0u32))
                var is_local = false
                var is_weak = false
                var is_heap = false
                for ti in element.tokens.begin..inner.tokens.begin {
                    let sp = parsed.tokens[ti as usize].span
                    let tok = read bytes[sp.begin as usize..sp.end as usize]
                    if tok == b"local" { is_local = true }
                    else if tok == b"weak" { is_weak = true }
                    else if tok == b"heap" { is_heap = true }
                }
                if is_weak { throw CheckError(CheckPhase.Type, item.span, "weak handles cannot be pinned") }
                let module_name = if is_heap { b"boxed".to_vec() } else if is_local { b"rc".to_vec() } else { b"arc".to_vec() }
                let payload = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, element, 0u32)))
                let origin = try library_product(sources, declarations, libraries, registry, b"alloc", module_name.as_slice(), b"Pinned", item.span)
                var arguments = List<TypeId>()
                { let copied0 = payload; arguments.push(copied0) }
                return registry.store.instantiate_product(origin, take arguments)
            }
            let value = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, element)
            if !registry.store.is_view(value) {
                throw CheckError(CheckPhase.Type, item.span,
                    "pinned requires a view or an owner; write `pinned heap T`, `pinned shared T` or `pinned local shared T` for owned storage")
            }
            var components = List<TypeId>()
            { let copied0 = value; components.push(copied0) }
            return registry.store.structural(AggregateKind.Pin, take components)
        },
        NodeKind.TypeErased => {
            if count != 1u32 { throw CheckError(CheckPhase.Type, item.span, "erasure requires exactly one interface") }
            return try erased_interface(sources, declarations, mounts, libraries, mut registry, owner, scope, node(parsed, child(parsed, item, 0u32)))
        },
        NodeKind.TypeOpaque => {
            var bounds = List<TypeId>()
            var copyable = false
            for position in item.children.begin..item.children.end {
                let bound = node(parsed, parsed.children[position as usize])
                let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if spelling == b"Copy" { copyable = true; continue }
                if spelling == b"Unpin" || spelling == b"Sized" || spelling == b"Transferable" || spelling == b"Shareable" { continue }
                bounds.push(try erased_interface(sources, declarations, mounts, libraries, mut registry, owner, scope, bound))
            }
            var opaque_name = canonical_name(sources, owner, b"<opaque.")
            append(mut opaque_name, ordinal_text(registry.opaque_count).as_slice())
            append(mut opaque_name, b">")
            registry.opaque_count += 1usize
            return registry.store.opaque_type(take opaque_name, TypeId.unknown(), take bounds, copyable)
        },
        NodeKind.TypeCallable => { return try callable_annotation(sources, declarations, mounts, libraries, mut registry, owner, scope, item) },
        NodeKind.TypeApply => {
            let base = node(parsed, child(parsed, item, 0u32))
            let arguments = node(parsed, child(parsed, item, 1u32))
            let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, owner, base) else {
                throw CheckError(CheckPhase.Name, base.span, "unresolved or inaccessible type")
            }
            match target {
                NominalType.Product(origin) => {
                    let ty = *registry.products.get((origin.module_index, origin.index)).or_panic()
                    let parameters = copy_types(registry.product_parameters.get((origin.module_index, origin.index)).or_panic().as_slice())
                    let written = try argument_types(sources, declarations, mounts, libraries, mut registry, owner, scope, arguments, parameters.as_slice())
                    let defaults = default_nodes(declarations[origin.module_index].products[origin.index].parameters)
                    return try instantiate_nominal(sources, declarations, mounts, libraries, mut registry, origin.module_index, ty,
                        parameters, defaults, take written, item.span)
                },
                NominalType.Enumeration(origin) => {
                    let ty = *registry.enumerations.get((origin.module_index, origin.index)).or_panic()
                    let parameters = copy_types(registry.enumeration_parameters.get((origin.module_index, origin.index)).or_panic().as_slice())
                    let written = try argument_types(sources, declarations, mounts, libraries, mut registry, owner, scope, arguments, parameters.as_slice())
                    let defaults = default_nodes(declarations[origin.module_index].enumerations[origin.index].parameters)
                    return try instantiate_nominal(sources, declarations, mounts, libraries, mut registry, origin.module_index, ty,
                        parameters, defaults, take written, item.span)
                },
                NominalType.Alias(alias_id) => {
                    // A generic alias: its target with each type parameter bound to the written argument.
                    let present(alias_parameters) = generic_alias_parameters(sources, declarations, alias_id) else { throw unsupported_reason(item.span, CheckReason.InvalidGenericAliasApplication) }
                    let no_params = List<TypeId>()
                    let written = try argument_types(sources, declarations, mounts, libraries, mut registry, owner, scope, arguments, no_params.as_slice())
                    let definition = source_file(sources, alias_id.module_index)
                    let alias_parsed = read definition.syntax
                    var alias_scope = TypeScope.empty()
                    var position = 0usize
                    for at in alias_parameters.children.begin..alias_parameters.children.end {
                        let parameter = node(alias_parsed, alias_parsed.children[at as usize])
                        if parameter.operation.is_present() { continue }
                        if position >= written.len() {
                            throw CheckError(CheckPhase.Type, item.span, "generic type argument count does not match")
                        }
                        let spelling = try name(definition.bytes.as_slice(), alias_parsed, node(alias_parsed, child(alias_parsed, parameter, 0u32)))
                        let argument = written[position]
                        alias_scope.bind(spelling.as_slice(), argument)
                        position += 1usize
                    }
                    if position != written.len() {
                        throw CheckError(CheckPhase.Type, item.span, "generic type argument count does not match")
                    }
                    let target_node = node(alias_parsed, declarations[alias_id.module_index].aliases[alias_id.index].target)
                    return try resolve_type(sources, declarations, mounts, libraries, mut registry, alias_id.module_index, alias_scope, target_node)
                },
                _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedTypeApplication) }
            }
        },
        NodeKind.TypeName => {
            if count == 1u32 {
                let spelling = read bytes[item.span.begin as usize..item.span.end as usize]
                if let present(bound) = scope.find(spelling) { return bound }
                if spelling == b"Unit" { return TypeId.unit() }
                if spelling == b"Never" { return TypeId.never() }
                let builtin = builtin_type(spelling)
                if !builtin.is_unknown() { return builtin }
            }
            if count == 2u32 {
                let base = try name(bytes, parsed, node(parsed, child(parsed, item, 0u32)))
                let member = try name(bytes, parsed, node(parsed, child(parsed, item, 1u32)))
                if let present(subject) = scope.find(base.as_slice()) {
                    for bound in scope.bounds {
                        if !bound.0.same(subject) { continue }
                        let contract = bound.1
                        let table = read declarations[contract.module_index].interfaces
                        if let success(slot) = capture table.associated_index(contract.index, member, item.span) {
                            let present(number) = registry.interface_numbers.get((contract.module_index, contract.index)) else { continue }
                            let written = table.declaration_name(contract.index)
                            let descriptor = ErasedType.new(canonical_name(sources, contract.module_index, written.as_slice()), *number)
                            let interface_type = registry.store.erased_type(take descriptor)
                            return registry.store.projection(subject, interface_type, slot, List<TypeId>().as_slice(),
                                TypeId.unknown(), false, true, List<RegionId>())
                        }
                    }
                }
            }
            let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, owner, item) else {
                throw CheckError(CheckPhase.Name, item.span, "unresolved or inaccessible type")
            }
            match target {
                NominalType.Product(origin) => {
                    let ty = *registry.products.get((origin.module_index, origin.index)).or_panic()
                    if declarations[origin.module_index].products[origin.index].parameters.is_empty() { return ty }
                    let parameters = copy_types(registry.product_parameters.get((origin.module_index, origin.index)).or_panic().as_slice())
                    let defaults = default_nodes(declarations[origin.module_index].products[origin.index].parameters)
                    return try instantiate_nominal(sources, declarations, mounts, libraries, mut registry, origin.module_index, ty,
                        parameters, defaults, List<TypeId>(), item.span)
                },
                NominalType.Enumeration(origin) => {
                    let ty = *registry.enumerations.get((origin.module_index, origin.index)).or_panic()
                    if declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() { return ty }
                    let parameters = copy_types(registry.enumeration_parameters.get((origin.module_index, origin.index)).or_panic().as_slice())
                    let defaults = default_nodes(declarations[origin.module_index].enumerations[origin.index].parameters)
                    return try instantiate_nominal(sources, declarations, mounts, libraries, mut registry, origin.module_index, ty,
                        parameters, defaults, List<TypeId>(), item.span)
                },
                NominalType.Alias(alias_id) => {
                    if generic_alias_parameters(sources, declarations, alias_id).is_present() {
                        throw CheckError(CheckPhase.Type, item.span, "missing generic type argument")
                    }
                    let definition = source_file(sources, alias_id.module_index)
                    let target_node = node(definition.syntax, declarations[alias_id.module_index].aliases[alias_id.index].target)
                    var alias_scope = TypeScope.empty()
                    return try resolve_type(sources, declarations, mounts, libraries, mut registry, alias_id.module_index, alias_scope, target_node)
                },
                NominalType.Text => {
                    return registry.store.text_data(SliceBacking.Static).id()
                },
                NominalType.Interface(_) => {
                    throw CheckError(CheckPhase.Type, item.span, "an interface is not a type; write `any I` or `some I`")
                }
            }
        },
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedTypeNode) }
    }
}

fn contains_word(read text: [u8], read word: [u8]): bool {
    if word.len() > text.len() { return false }
    for start in 0usize..(text.len() - word.len() + 1usize) {
        if read text[start..start + word.len()] == word { return true }
    }
    false
}

// Port of Checker::callableAnnotation for declaration-level callable types.
fn callable_annotation(read sources: List<SourceModule>, read declarations: List<Declarations>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize, read scope: TypeScope,
    item: SyntaxNode): TypeId throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var descriptor = CallableType.new()
    var cursor = item.children.begin
    while cursor < item.children.end {
        let part = node(parsed, parsed.children[cursor as usize])
        if part.kind.is(NodeKind.TypeBinders) { cursor += 1u32; continue }
        if part.kind.is(NodeKind.TypeModifier) || part.kind.is(NodeKind.Modifier) {
            let word = read bytes[part.span.begin as usize..part.span.end as usize]
            if word == b"take" { descriptor.mode = ParameterMode.Take }
            else if word == b"mut" { descriptor.mode = ParameterMode.Mut }
            else if word == b"unsafe" { descriptor.unsafe_call = true }
            else if word.len() > 6usize && read word[0usize..6usize] == b"extern" {
                let quoted = read word[6usize..word.len()]
                var abi = List<u8>()
                for byte in quoted { if byte != 34u8 && byte != 32u8 { { let copied0 = byte; abi.push(copied0) } } }
                descriptor.abi = take abi
            } else if word == b"extern" { descriptor.abi = b"C".to_vec() }
            cursor += 1u32
            continue
        }
        break
    }
    if cursor + 2u32 > item.children.end { throw unsupported_reason(item.span, CheckReason.InvalidCallableAnnotation) }
    let inputs = node(parsed, parsed.children[cursor as usize])
    if !inputs.kind.is(NodeKind.TypeParameters) { throw unsupported_reason(inputs.span, CheckReason.InvalidCallableAnnotation) }
    for position in inputs.children.begin..inputs.children.end {
        let input = node(parsed, parsed.children[position as usize])
        if input.kind.is(NodeKind.TypeVariadic) { descriptor.variadic = true; continue }
        var mode = ParameterMode.Value
        var written = input
        if input.kind.is(NodeKind.TypeParameter) {
            var inner = input.children.begin
            while inner < input.children.end {
                let piece = node(parsed, parsed.children[inner as usize])
                if piece.kind.is(NodeKind.TypeModifier) || piece.kind.is(NodeKind.Modifier) {
                    let word = read bytes[piece.span.begin as usize..piece.span.end as usize]
                    mode = if word == b"take" { ParameterMode.Take } else if word == b"read" { ParameterMode.Read }
                        else if word == b"mut" { ParameterMode.Mut } else { mode }
                    inner += 1u32
                    continue
                }
                if piece.kind.is(NodeKind.Name) { inner += 1u32; continue }
                written = piece
                break
            }
        }
        let ty = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, written)
        descriptor.parameters.push(CallableParameter(ty, mode, List<u8>()))
    }
    let output = node(parsed, parsed.children[(cursor + 1u32) as usize])
    descriptor.result = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope, output)
    descriptor.abi_result = descriptor.result
    if cursor + 2u32 < item.children.end {
        let effect = node(parsed, parsed.children[(cursor + 2u32) as usize])
        if effect.kind.is(NodeKind.TypeEffect) && effect.children.end > effect.children.begin {
            descriptor.error = try resolve_type(sources, declarations, mounts, libraries, mut registry, owner, scope,
                node(parsed, child(parsed, effect, 0u32)))
        }
    }
    registry.store.callable_type(take descriptor)
}

// Store identity of a native scalar.
pub fn scalar_type(scalar: Scalar): TypeId {
    if scalar.is(Scalar.Unit) { return TypeId.unit() }
    if scalar.is(Scalar.Never) { return TypeId.never() }
    builtin_type(scalar.spelling().as_bytes())
}

// Store identity of a resolved native type, for nominals already registered.
pub fn pointee_type(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, value: Pointee): TypeId? {
    match value {
        Pointee.Scalar(scalar) => present(scalar_type(scalar)),
        Pointee.Product(id) => registry.product_type(id),
        Pointee.Enumeration(id) => registry.enumeration_type(id),
        Pointee.Array(array) => {
            let count = registry.store.constant(TypeId.usize(), array.count as i64)
            present(registry.store.array_type(scalar_type(array.element), count))
        },
        Pointee.Optional(payload) => match payload {
            nylon_types.CopyPayload.Scalar(scalar) => present(optional_of(mut registry, scalar_type(scalar))),
            nylon_types.CopyPayload.Product(id) => {
                let present(inner) = registry.product_type(id) else { return none }
                present(optional_of(mut registry, inner))
            },
            nylon_types.CopyPayload.ReadProduct(id) => {
                let present(inner) = registry.product_type(id) else { return none }
                let view = registry.store.view_type(inner, ParameterMode.Read)
                present(optional_of(mut registry, view))
            },
            nylon_types.CopyPayload.Enumeration(id) => {
                let present(inner) = registry.enumeration_type(id) else { return none }
                present(optional_of(mut registry, inner))
            },
            nylon_types.CopyPayload.ReadEnumeration(id) => {
                let present(inner) = registry.enumeration_type(id) else { return none }
                let view = registry.store.view_type(inner, ParameterMode.Read)
                present(optional_of(mut registry, view))
            },
            nylon_types.CopyPayload.Text => {
                let text_id = registry.store.text_data(SliceBacking.Static).id()
                present(optional_of(mut registry, text_id))
            },
            nylon_types.CopyPayload.Erased(shape) => {
                let present(erased) = erased_shape_type(sources, declarations, mut registry, shape) else { return none }
                let view = registry.store.view_type(erased, ParameterMode.Read)
                present(optional_of(mut registry, view))
            },
            nylon_types.CopyPayload.Store(id) => present(optional_of(mut registry, id)),
            nylon_types.CopyPayload.Callable(contract) => {
                let callable_tid = registry.store.callable_data(contract).id()
                present(optional_of(mut registry, callable_tid))
            }
        },
        Pointee.Store(id) => present(id)
    }
}

fn erased_shape_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    mut registry: TypeRegistry, shape: usize): TypeId? {
    if declarations.is_empty() || shape >= declarations[0usize].erased_interfaces.len() { return none }
    let (owner, index) = declarations[0usize].erased_interfaces[shape]
    let present(number) = registry.interface_numbers.get((owner, index)) else { return none }
    let written_name = declarations[owner].interfaces.declaration_name(index)
    let descriptor = ErasedType.new(canonical_name(sources, owner, written_name.as_slice()), *number)
    present(registry.store.erased_type(take descriptor))
}

fn optional_of(mut registry: TypeRegistry, payload: TypeId): TypeId {
    var components = List<TypeId>()
    { let copied0 = payload; components.push(copied0) }
    registry.store.structural(AggregateKind.Optional, take components)
}

pub fn identity_type(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, value: TypeIdentity): TypeId? {
    let tid = value.id()
    if tid.is_unknown() { return present(TypeId.unknown()) }
    if registry.store.is_text_data(DataType.Store(tid)) {
        return present(tid)
    }
    if registry.store.is_slice(tid) {
        return present(registry.store.view_type(tid, ParameterMode.Read))
    }
    if let present(shape) = registry.store.erased_of(DataType.Store(tid)) {
        if let present(ety) = erased_shape_type(sources, declarations, mut registry, shape) { return present(ety) }
        return present(tid)
    }
    present(tid)
}

// An application of a region-free template over a region product (`Holder<Src<region r>>`) may store
// it by value and then carries its region (`finish_product_layouts` lifts it), so it interns region views too.
fn region_arguments(read declarations: List<Declarations>, read registry: TypeRegistry, read arguments: [TypeId]): bool {
    for index in 0usize..arguments.len() {
        let present(found) = registry.store.product_of(DataType.Store(arguments[index])) else { continue }
        // Synthesized products (tuples, applications) have store identities but no declaration entry.
        if found.module_index >= declarations.len() || found.index >= declarations[found.module_index].products.len() { continue }
        if !declarations[found.module_index].products[found.index].regions.is_empty() { return true }
        if let present(app) = declarations[found.module_index].products[found.index].application.as_view(),
            !declarations[app.origin.module_index].products[app.origin.index].regions.is_empty() { return true }
    }
    false
}

// Names every interned generic application by the store instance of its origin. Applications may
// take other applications as arguments, so linking repeats until no application advances.
pub fn link_instances(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry) {
    loop {
        var advanced = false
        var waiting = false
        for owner in 0usize..declarations.len() {
            for index in 0usize..declarations[owner].products.len() {
                if registry.products.contains_key((owner, index)) { continue }
                let present(application) = declarations[owner].products[index].application.as_view() else { continue }
                let present(origin) = registry.product_type(application.origin) else { waiting = true; continue }
                var arguments = List<TypeId>()
                var complete = true
                for argument in application.arguments.as_slice() {
                    match identity_type(sources, declarations, libraries, mut registry, argument) {
                        present(ty) => { arguments.push(ty) },
                        none => { complete = false; break }
                    }
                }
                if !complete { waiting = true; continue }
                let lifted = region_arguments(declarations, registry, arguments.as_slice())
                let instance = registry.store.instantiate_product(origin, take arguments)
                let has_region = !declarations[owner].products[index].regions.is_empty() ||
                    !declarations[application.origin.module_index].products[application.origin.index].regions.is_empty() || lifted
                registry.store.register_native_product(ProductId(owner, index), { let copied0 = instance; copied0 }, has_region)
                let _ = registry.products.insert((owner, index), instance)
                advanced = true
            }
            for index in 0usize..declarations[owner].enumerations.len() {
                if registry.enumerations.contains_key((owner, index)) { continue }
                let present(application) = declarations[owner].enumerations[index].application.as_view() else { continue }
                let present(origin) = registry.enumeration_type(application.origin) else { waiting = true; continue }
                var arguments = List<TypeId>()
                var complete = true
                for argument in application.arguments.as_slice() {
                    match identity_type(sources, declarations, libraries, mut registry, argument) {
                        present(ty) => { arguments.push(ty) },
                        none => { complete = false; break }
                    }
                }
                if !complete { waiting = true; continue }
                let instance = registry.store.instantiate_product(origin, take arguments)
                registry.store.register_native_enumeration(EnumId(owner, index), { let copied0 = instance; copied0 })
                let _ = registry.enumerations.insert((owner, index), instance)
                advanced = true
            }
        }
        if !advanced || !waiting { break }
    }
}

// Tuple products are structural in the store (AggregateKind.Tuple over their element types), as the
// seed interns them; resolved to a fixpoint since tuples may nest.
pub fn link_tuples(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry) {
    var changed = true
    while changed {
        changed = false
        for owner in 0usize..declarations.len() {
            for index in 0usize..declarations[owner].products.len() {
                let header = read declarations[owner].products[index]
                if header.application.is_present() || registry.products.get((owner, index)).is_present() { continue }
                let present(fields) = header.tuple_fields.as_view() else { continue }
                var elements = List<TypeId>()
                var complete = true
                for field in fields.as_slice() {
                    let ft_tid = field.field_type.id()
                    let dt = nylon_types.DataType.Store(ft_tid)
                    let element: TypeId? = if let present(scalar) = dt.scalar() {
                        present(scalar_type(scalar))
                    } else if let present(id) = registry.store.product_of(dt) {
                        registry.product_type(id)
                    } else if let present(id) = registry.store.enumeration_of(dt) {
                        registry.enumeration_type(id)
                    } else if let present((access, shape)) = registry.store.field_erased_pointer_of(field.field_type) {
                        if let present(payload) = erased_shape_type(sources, declarations, mut registry, shape) {
                            let mode = if let PointerAccess.Mut = access { ParameterMode.Mut } else { ParameterMode.Read }
                            present(registry.store.pointer_type(payload, mode))
                        } else { none }
                    } else if let present(access) = registry.store.byte_slice_pointer_of(dt) {
                        let slice = registry.store.slice_type(TypeId.u8())
                        let mode = if let PointerAccess.Mut = access { ParameterMode.Mut } else { ParameterMode.Read }
                        present(registry.store.pointer_type(slice, mode))
                    } else if let present(array) = registry.store.array_of(dt) {
                        let count = registry.store.constant(TypeId.usize(), array.count as i64)
                        present(registry.store.array_type(scalar_type(array.element), count))
                    } else if let present(payload) = registry.store.optional_payload_of(dt) {
                        pointee_type(sources, declarations, libraries, mut registry, Pointee.from_optional(payload))
                    } else {
                        present(ft_tid)
                    }
                    if let present(ty) = element { elements.push(ty) } else { complete = false }
                }
                if !complete { continue }
                let ty = registry.store.structural(AggregateKind.Tuple, take elements)
                { let copied0 = ty; let _ = registry.products.insert((owner, index), copied0) }
            registry.store.register_native_product(ProductId(owner, index), ty)
                changed = true
            }
        }
    }
}

// Links tuples and generic product/enum instances together to fixpoint so nested tuples-of-instances
// and instances-of-tuples both receive store identities.
pub fn link_all(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry) {
    loop {
        let before = registry.products.len() + registry.enumerations.len()
        link_tuples(sources, declarations, libraries, mut registry)
        link_instances(sources, declarations, libraries, mut registry)
        let after = registry.products.len() + registry.enumerations.len()
        if after == before { break }
    }
    registry.store.intern_native_views()
}

pub fn pointer_identity(read sources: List<SourceModule>, read declarations: List<Declarations>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, access: PointerAccess, pointee: Pointee): TypeId {
    let mode = match access { PointerAccess.Read => ParameterMode.Read, PointerAccess.Mut => ParameterMode.Mut }
    if let present(payload) = pointee_type(sources, declarations, libraries, mut registry, pointee) {
        return registry.store.pointer_type(payload, mode)
    }
    TypeId.unknown()
}

pub fn register_application_product(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, id: ProductId, origin: ProductId,
    read arguments: [TypeIdentity]) {
    if registry.products.contains_key((id.module_index, id.index)) { return }
    let present(origin_ty) = registry.product_type(origin) else { return }
    var store_args = List<TypeId>()
    for argument in arguments {
        let present(ty) = identity_type(sources, declarations, libraries, mut registry, argument) else { return }
        store_args.push(ty)
    }
    let lifted = region_arguments(declarations, registry, store_args.as_slice())
    let instance = registry.store.instantiate_product(origin_ty, take store_args)
    let has_region = (id.index < declarations[id.module_index].products.len() &&
            !declarations[id.module_index].products[id.index].regions.is_empty()) ||
        !declarations[origin.module_index].products[origin.index].regions.is_empty() || lifted
    registry.store.register_native_product(id, { let copied0 = instance; copied0 }, has_region)
    let _ = registry.products.insert((id.module_index, id.index), instance)
}

pub fn register_application_enum(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, id: EnumId, origin: EnumId,
    read arguments: [TypeIdentity]) {
    if registry.enumerations.contains_key((id.module_index, id.index)) { return }
    let present(origin_ty) = registry.enumeration_type(origin) else { return }
    var store_args = List<TypeId>()
    for argument in arguments {
        let present(ty) = identity_type(sources, declarations, libraries, mut registry, argument) else { return }
        store_args.push(ty)
    }
    let instance = registry.store.instantiate_product(origin_ty, take store_args)
    registry.store.register_native_enumeration(id, { let copied0 = instance; copied0 })
    let _ = registry.enumerations.insert((id.module_index, id.index), instance)
}

pub fn register_tuple_product(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, id: ProductId,
    read fields: [super.super.ProductField]) {
    if registry.products.contains_key((id.module_index, id.index)) { return }
    var elements = List<TypeId>()
    for field in fields {
        let ft_tid = field.field_type.id()
        let dt = nylon_types.DataType.Store(ft_tid)
        let element: TypeId? = if let present(scalar) = dt.scalar() {
            present(scalar_type(scalar))
        } else if let present(pid) = registry.store.product_of(dt) {
            if let present(t) = registry.product_type(pid) { present(t) } else { present(ft_tid) }
        } else if let present(eid) = registry.store.enumeration_of(dt) {
            if let present(t) = registry.enumeration_type(eid) { present(t) } else { present(ft_tid) }
        } else if let present((access, shape)) = registry.store.field_erased_pointer_of(field.field_type) {
            if let present(payload) = erased_shape_type(sources, declarations, mut registry, shape) {
                let mode = if let PointerAccess.Mut = access { ParameterMode.Mut } else { ParameterMode.Read }
                present(registry.store.pointer_type(payload, mode))
            } else { present(ft_tid) }
        } else if let present(access) = registry.store.byte_slice_pointer_of(dt) {
            let slice = registry.store.slice_type(TypeId.u8())
            let mode = if let PointerAccess.Mut = access { ParameterMode.Mut } else { ParameterMode.Read }
            present(registry.store.pointer_type(slice, mode))
        } else if let present(array) = registry.store.array_of(dt) {
            let count = registry.store.constant(TypeId.usize(), array.count as i64)
            present(registry.store.array_type(scalar_type(array.element), count))
        } else if let present(payload) = registry.store.optional_payload_of(dt) {
            if let present(t) = pointee_type(sources, declarations, libraries, mut registry, Pointee.from_optional(payload)) {
                present(t)
            } else { present(ft_tid) }
        } else {
            present(ft_tid)
        }
        let present(ty) = element else { return }
        elements.push(ty)
    }
    let ty = registry.store.structural(AggregateKind.Tuple, take elements)
    registry.store.register_native_product(id, { let copied0 = ty; copied0 })
    let _ = registry.products.insert((id.module_index, id.index), ty)
}
