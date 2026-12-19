import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import core.text.Text;
import nylon_foundation.{ Phase, Span };
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ CallableSignature, DataType, EnumId, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import nylon_types.store.records.TypeId;
import super.source_items.module_declaration;
import super.constants;
import super.super.resolution.imports;
import super.super.interface_solving.interfaces;
import super.super.{ ActiveItem, AliasId, AliasState, AsyncKind, CheckError, CheckPhase, CheckReason, Constant, ConstantArrayElements, ConstantType,
    Declarations, DefaultArguments, Enumeration, Function, FunctionDeclaration, FunctionHeader, FunctionId, ImportItem, Imported,
    MacroId, ModuleVisibility, NominalType, ProductField, ProductHeader, ProductParameter, SourceModule, TypeAlias, child, integer,
    name, node, primitive_scalar, root_node, scalar_type, source_file, unsupported_reason };
import super.super.types.nominal_types.{ atomic_annotation, atomic_name, nominal_header, optional_cell_annotation, product_header, require_alias_parameters,
    static_read_pointee };
import super.declaration_syntax.{ enumeration, foreign_functions, item_visibility, parameter_annotation, signature_header };
import super.super.generics.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.resolution.name_lookup.{ declared_module };
import super.super.BinaryProductKey;

fn scalar_atomic_annotation(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, owner: usize, annotation: SyntaxNode): Scalar? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 4u32 { return none }
    if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicBool") { present(Scalar.Bool) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicU8") { present(Scalar.U8) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicI8") { present(Scalar.I8) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicU16") { present(Scalar.U16) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicI16") { present(Scalar.I16) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicU32") { present(Scalar.U32) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicI32") { present(Scalar.I32) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicU64") { present(Scalar.U64) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicI64") { present(Scalar.I64) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicUsize") { present(Scalar.Usize) }
    else if try atomic_name(sources, mounts, libraries, owner, annotation, b"AtomicIsize") { present(Scalar.Isize) }
    else { none }
}

fn check_interface_async_heap_methods(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): Unit throws CheckError {
    for part_index in item.children.begin..item.children.end {
        let members = node(parsed, parsed.children[part_index as usize])
        if !members.kind.is(NodeKind.Members) { continue }
        for position in members.children.begin..members.children.end {
            let member = node(parsed, parsed.children[position as usize])
            if !member.kind.is(NodeKind.Function) { continue }
            var async_heap = false
            var t = member.tokens.begin
            while t < member.tokens.end {
                let tok = parsed.tokens[t as usize].span
                let text = read bytes[tok.begin as usize..tok.end as usize]
                if text == b"fn" { break }
                if text == b"async" && t + 3u32 < member.tokens.end {
                    let t1 = parsed.tokens[(t + 1u32) as usize].span
                    let t2 = parsed.tokens[(t + 2u32) as usize].span
                    let t3 = parsed.tokens[(t + 3u32) as usize].span
                    if read bytes[t1.begin as usize..t1.end as usize] == b"(" &&
                        read bytes[t2.begin as usize..t2.end as usize] == b"heap" &&
                        read bytes[t3.begin as usize..t3.end as usize] == b")" {
                        async_heap = true
                        break
                    }
                }
                t += 1u32
            }
            if !async_heap { continue }
            var bad_receiver = false
            for child_pos in member.children.begin..member.children.end {
                let part = node(parsed, parsed.children[child_pos as usize])
                if part.kind.is(NodeKind.Modifier) {
                    let text = read bytes[part.span.begin as usize..part.span.end as usize]
                    if text == b"static" || text == b"take" {
                        bad_receiver = true
                        break
                    }
                }
            }
            if bad_receiver {
                throw CheckError(CheckPhase.Signature, Span(member.span.source, member.span.end, member.span.end),
                    "an `async(heap)` method needs a read or mut receiver")
            }
        }
    }
}

fn collect_array_product_targets(read bytes: [u8], read parsed: Parsed, id: NodeId,
    read type_names: Map<List<u8>, NominalType>, scope_index: usize,
    require_array: bool, in_array: bool, mut out: List<usize>): Unit {
    let ann = node(parsed, id)
    if ann.kind.is(NodeKind.TypeArray) && ann.children.end - ann.children.begin == 2u32 {
        let extent = node(parsed, child(parsed, ann, 1u32))
        if read bytes[extent.span.begin as usize..extent.span.end as usize] == b"0" { return }
        collect_array_product_targets(bytes, parsed, child(parsed, ann, 0u32), type_names, scope_index, require_array, true, mut out)
        return
    }
    if ann.kind.is(NodeKind.TypeTuple) {
        for pos in ann.children.begin..ann.children.end {
            collect_array_product_targets(bytes, parsed, parsed.children[pos as usize], type_names, scope_index, require_array, in_array, mut out)
        }
        return
    }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 && (!require_array || in_array) {
        let ident = node(parsed, child(parsed, ann, 0u32))
        let spelling = read bytes[ident.span.begin as usize..ident.span.end as usize]
        if let present(found) = type_names.get(spelling.to_vec()) {
            if let NominalType.Product(pid) = *found, pid.module_index == scope_index {
                out.push(pid.index)
            }
        }
    }
}

fn check_recursive_array_products(read bytes: [u8], read parsed: Parsed, read products: List<ProductHeader>,
    read type_names: Map<List<u8>, NominalType>, scope_index: usize): Unit throws CheckError {
    for prod_index in 0usize..products.len() {
        if !products[prod_index].parameters.is_empty() { continue }
        let prod_node = node(parsed, products[prod_index].declaration)
        if !prod_node.kind.is(NodeKind.Product) { continue }
        for part_pos in prod_node.children.begin..prod_node.children.end {
            let members = node(parsed, parsed.children[part_pos as usize])
            if !members.kind.is(NodeKind.Members) { continue }
            for field_pos in members.children.begin..members.children.end {
                let field = node(parsed, parsed.children[field_pos as usize])
                if !field.kind.is(NodeKind.FieldDeclaration) || field.children.end == field.children.begin { continue }
                let ann_id = parsed.children[(field.children.end - 1u32) as usize]
                var work = List<usize>()
                collect_array_product_targets(bytes, parsed, ann_id, type_names, scope_index, true, false, mut work)
                if work.is_empty() { continue }
                var visited = Set<usize>()
                while let present(cur) = work.pop() {
                    if cur == prod_index {
                        throw CheckError(CheckPhase.Type, field.span, "recursive by-value product has no finite layout")
                    }
                    let cur_key = cur
                    if !visited.insert(cur_key) { continue }
                    if cur >= products.len() || !products[cur].parameters.is_empty() { continue }
                    let cur_node = node(parsed, products[cur].declaration)
                    if !cur_node.kind.is(NodeKind.Product) { continue }
                    for cp in cur_node.children.begin..cur_node.children.end {
                        let cm = node(parsed, parsed.children[cp as usize])
                        if !cm.kind.is(NodeKind.Members) { continue }
                        for fp in cm.children.begin..cm.children.end {
                            let cf = node(parsed, parsed.children[fp as usize])
                            if !cf.kind.is(NodeKind.FieldDeclaration) || cf.children.end == cf.children.begin { continue }
                            let cann = parsed.children[(cf.children.end - 1u32) as usize]
                            collect_array_product_targets(bytes, parsed, cann, type_names, scope_index, false, false, mut work)
                        }
                    }
                }
            }
        }
    }
}

internal fn collect(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, index: usize, mut constants: List<Constant>, mut static_count: usize, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, macro_only: bool): Declarations throws CheckError {
    let source = source_file(sources, index)
    let scope = read sources[index]
    let has_parent = scope.parent.is_present()
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var headers = List<FunctionHeader>()
    var products = List<ProductHeader>()
    var enumerations = List<Enumeration>()
    var aliases = List<TypeAlias>()
    var type_names = Map<List<u8>, NominalType>()
    var names = Map<List<u8>, usize>()
    var constant_names = Map<List<u8>, usize>()
    var parameters = List<Map<List<u8>, usize>>()
    var imports = List<ImportItem>()
    var macros = Map<List<u8>, MacroId>()
    var interface_table = interfaces.Table.new()
    var extensions = List<ActiveItem>()
    var values = List<ActiveItem>()
    var foreign_statics = List<(NodeId, List<u8>, bool, NodeId)>()
    for declaration in scope.items.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.MacroDefinition) {
            let count = item.children.end - item.children.begin
            var exported = count - declaration.offset == 3u32
            var parent_visible = false
            if exported {
                let visibility = node(parsed, child(parsed, item, declaration.offset))
                if read bytes[visibility.span.begin as usize..visibility.span.end as usize] != b"pub" {
                    // 'pub parent' opens the macro to the parent module only.
                    let first = parsed.tokens[visibility.tokens.begin as usize].span
                    if read bytes[first.begin as usize..first.end as usize] != b"pub" || !has_parent {
                        throw unsupported_reason(visibility.span, CheckReason.UnsupportedDeclarationVisibility)
                    }
                    exported = false
                    parent_visible = true
                }
            }
            let identifier = node(parsed, child(parsed, item, count - 2u32))
            let spelling = try name(bytes, parsed, identifier)
            if macros.insert(take spelling, MacroId(index, declaration.id, exported, parent_visible)).is_present() {
                throw CheckError(CheckPhase.Macro, identifier.span, "macro is already defined")
            }
            continue
        }
        if item.kind.is(NodeKind.ModuleDeclaration) {
            let nested = try module_declaration(source, item, declaration.offset)
            if !scope.modules.contains_key(nested.name) { throw unsupported_reason(item.span, CheckReason.UnsupportedDeclarationShape) }
            continue
        }
        if item.kind.is(NodeKind.Import) {
            let first = node(parsed, child(parsed, item, declaration.offset))
            let exported = first.kind.is(NodeKind.Visibility)
            if exported && read bytes[first.span.begin as usize..first.span.end as usize] != b"pub" {
                throw unsupported_reason(item.span, CheckReason.UnsupportedDeclarationVisibility)
            }
            let offset = declaration.offset + if exported { 1u32 } else { 0u32 }
            let path = node(parsed, child(parsed, item, offset))
            if !path.kind.is(NodeKind.ImportPath) { throw unsupported_reason(item.span, CheckReason.UnsupportedDeclarationShape) }
            if item.children.end - item.children.begin > offset + 1u32 {
                let selection = node(parsed, child(parsed, item, offset + 1u32))
                if !selection.kind.is(NodeKind.ImportAlias) &&
                    !selection.kind.is(NodeKind.ImportGlob) &&
                    (!selection.kind.is(NodeKind.ImportGroup) || selection.children.begin == selection.children.end) {
                    throw unsupported_reason(item.span, CheckReason.UnsupportedDeclarationShape)
                }
            }
            imports.push(ImportItem(declaration.id, offset, exported))
            continue
        }
        if macro_only { continue }
        if item.kind.is(NodeKind.Alias) {
            let (offset, visibility, _) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
            let alias_children = item.children.end - item.children.begin
            // `alias Name<region r, T: Bound> = Target`: type arguments are substituted where it is applied.
            let generic_alias = alias_children == offset + 3u32 &&
                node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.GenericParameters)
            if alias_children != offset + 2u32 && !generic_alias { throw unsupported_reason(item.span, CheckReason.UnsupportedDeclarationShape) }
            if generic_alias {
                try require_alias_parameters(bytes, parsed, node(parsed, child(parsed, item, offset + 1u32)), item.span)
            }
            let identifier = node(parsed, child(parsed, item, offset))
            let id = AliasId(index, aliases.len())
            if type_names.insert(try name(bytes, parsed, identifier), NominalType.Alias(id)).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            aliases.push(TypeAlias(declaration.id, child(parsed, item, alias_children - 1u32), visibility, AliasState.Unseen))
            continue
        }
        if item.kind.is(NodeKind.Product) || item.kind.is(NodeKind.Union) {
            let header = try product_header(bytes, parsed, declaration, has_parent)
            if header.visibility.exported() && header.name.as_slice() == b"Text",
                let present(core) = libraries.get(b"core".to_vec()),
                let present(text) = declared_module(sources, *core, b"text".to_vec()), text.index == index {
                if type_names.insert(header.name.as_slice().to_vec(), NominalType.Text).is_present() {
                    throw CheckError(CheckPhase.Name, item.span, "duplicate type")
                }
                continue
            }
            let id = NominalType.Product(ProductId(index, products.len()))
            if type_names.insert(header.name.as_slice().to_vec(), id).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            products.push(take header)
            continue
        }
        if item.kind.is(NodeKind.Enumeration) {
            let header = try enumeration(bytes, parsed, declaration, has_parent)
            let id = NominalType.Enumeration(EnumId(index, enumerations.len()))
            if type_names.insert(header.name.as_slice().to_vec(), id).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            enumerations.push(take header)
            continue
        }
        if item.kind.is(NodeKind.Interface) {
            try check_interface_async_heap_methods(bytes, parsed, item)
            let (identifier, slot) = try interface_table.declare(bytes, parsed, declaration, has_parent)
            if type_names.insert(take identifier, NominalType.Interface(interfaces.InterfaceId(index, slot))).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            continue
        }
        if item.kind.is(NodeKind.Extension) || item.kind.is(NodeKind.NegativeExtension) {
            extensions.push(declaration)
            continue
        }
        values.push(declaration)
    }
    if let present(core) = libraries.get(b"core".to_vec()), let present(root_id) = parsed.root {
        let root_node = node(parsed, root_id)
        if let present(marker) = declared_module(sources, *core, b"marker".to_vec()), marker.index == index {
            let name = b"PhantomPinned".to_vec()
            if !type_names.contains_key(name) {
                let id = NominalType.Product(ProductId(index, products.len()))
                let _ = type_names.insert(name.as_slice().to_vec(), id)
                products.push(ProductHeader(root_id, take name, root_node, Map<List<u8>, usize>(),
                    List<ProductParameter>(), none, none, false, false, ModuleVisibility.Public, none,
                    present(List<ProductField>()), 0u8))
            }
        }
        if let present(cell) = declared_module(sources, *core, b"cell".to_vec()), cell.index == index {
            for builtin_name in [b"Cell".to_vec(), b"UnsafeCell".to_vec(), b"RefCell".to_vec(), b"Ref".to_vec(), b"RefMut".to_vec()] {
                if !type_names.contains_key(builtin_name) {
                    let id = NominalType.Product(ProductId(index, products.len()))
                    let _ = type_names.insert(builtin_name.as_slice().to_vec(), id)
                    let params = alloc.vec.from_array([ProductParameter(b"T".to_vec(), none, none, true)])
                    products.push(ProductHeader(root_id, builtin_name.as_slice().to_vec(), root_node, Map<List<u8>, usize>(),
                        take params, none, none, false, false, ModuleVisibility.Public, none, none, 0u8))
                }
            }
            for builtin_name in [b"BorrowError".to_vec(), b"BorrowMutError".to_vec()] {
                if !type_names.contains_key(builtin_name) {
                    let id = NominalType.Product(ProductId(index, products.len()))
                    let _ = type_names.insert(builtin_name.as_slice().to_vec(), id)
                    products.push(ProductHeader(root_id, builtin_name.as_slice().to_vec(), root_node, Map<List<u8>, usize>(),
                        List<ProductParameter>(), none, none, false, true, ModuleVisibility.Public, none,
                        present(List<ProductField>()), 0u8))
                }
            }
        }
        if let present(mem) = declared_module(sources, *core, b"mem".to_vec()), mem.index == index {
            for builtin_name in [b"MaybeUninit".to_vec(), b"ManuallyDrop".to_vec()] {
                if !type_names.contains_key(builtin_name) {
                    let id = NominalType.Product(ProductId(index, products.len()))
                    let _ = type_names.insert(builtin_name.as_slice().to_vec(), id)
                    let params = alloc.vec.from_array([ProductParameter(b"T".to_vec(), none, none, false)])
                    products.push(ProductHeader(root_id, builtin_name.as_slice().to_vec(), root_node, Map<List<u8>, usize>(),
                        take params, none, none, false, false, ModuleVisibility.Public, none, none, 0u8))
                }
            }
        }
    }
    var implementations = with_capacity<interfaces.Implementation>(extensions.len())
    var nominal_implementations = List<ActiveItem>()
    var inherent_extensions = List<ActiveItem>()
    var generic_extensions = List<ActiveItem>()
    for extension in extensions.as_slice() {
        let item = node(parsed, extension.id)
        let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
        let offset = extension.offset + (marked_unsafe as u32)
        if item.children.end - item.children.begin > offset &&
            node(parsed, child(parsed, item, offset)).kind.is(NodeKind.GenericParameters) {
            generic_extensions.push(extension)
            continue
        }
        if item.kind.is(NodeKind.NegativeExtension) {
            nominal_implementations.push(extension)
            continue
        }
        if item.children.end - item.children.begin == offset + 2u32 &&
            node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.Members) {
            if marked_unsafe {
                throw CheckError(CheckPhase.Type, item.span, "unsafe extend requires an unsafe interface or native property")
            }
            inherent_extensions.push(extension)
        } else {
            let target = node(parsed, child(parsed, item, offset))
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            let head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
            if target.kind.is(NodeKind.TypeName) && target.children.end - target.children.begin == 1u32 &&
                head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32,
                let present(scalar) = primitive_scalar(read bytes[target.span.begin as usize..target.span.end as usize]),
                let present(binding) = type_names.get(try name(bytes, parsed, node(parsed, child(parsed, head, 0u32)))),
                let NominalType.Interface(_) = *binding {
                var early = true
                if contract.kind.is(NodeKind.TypeApply) {
                    let arguments = node(parsed, child(parsed, contract, 1u32))
                    for position in arguments.children.begin..arguments.children.end {
                        let argument = try generic_type_argument(parsed, parsed.children[position as usize])
                        early = early && primitive_scalar(read bytes[argument.span.begin as usize..argument.span.end as usize]).is_present()
                    }
                }
                let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
                for position in members.children.begin..members.children.end {
                    let member = node(parsed, parsed.children[position as usize])
                    if member.kind.is(NodeKind.Constant) {
                        early = false
                        continue
                    }
                    if !member.kind.is(NodeKind.AssociatedType) { continue }
                    if member.children.end - member.children.begin != 2u32 {
                        early = false
                        continue
                    }
                    let value = node(parsed, child(parsed, member, 1u32))
                    if !value.kind.is(NodeKind.DefaultType) { continue }
                    let ty = node(parsed, child(parsed, value, 0u32))
                    early = early && primitive_scalar(read bytes[ty.span.begin as usize..ty.span.end as usize]).is_present()
                }
                if early {
                    implementations.push(try interface_table.register(bytes, parsed, extension, interfaces.Target.Scalar(scalar), index))
                    continue
                }
            }
            nominal_implementations.push(extension)
        }
    }
    for declaration in values.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.Foreign) {
            try foreign_functions(bytes, parsed, declaration, has_parent,
                mut headers, mut parameters, mut names, constant_names, mut foreign_statics)
            continue
        }
        if item.kind.is(NodeKind.Constant) || item.kind.is(NodeKind.Static) {
            let static_storage = item.kind.is(NodeKind.Static)
            let first = node(parsed, child(parsed, item, declaration.offset))
            let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
            var offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
            var binding = node(parsed, child(parsed, item, offset))
            var mutable_static = false
            if static_storage && binding.kind.is(NodeKind.Modifier) {
                if read bytes[binding.span.begin as usize..binding.span.end as usize] != b"mut" {
                    throw unsupported_reason(item.span, CheckReason.UnsupportedStaticStorage)
                }
                mutable_static = true
                offset += 1u32
                binding = node(parsed, child(parsed, item, offset))
            }
            if static_storage && item.children.end - item.children.begin != offset + 3u32 {
                throw unsupported_reason(item.span, CheckReason.UnsupportedStaticStorage)
            }
            let identifier = try name(bytes, parsed, binding)
            if names.contains_key(identifier) || constant_names.insert(take identifier, constants.len()).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate value")
            }
            let annotation = node(parsed, child(parsed, item, offset + 1u32))
            let initializer = child(parsed, item, offset + 2u32)
            if static_storage && !annotation.kind.is(NodeKind.TypeArray) {
                if let present(payload) = try optional_cell_annotation(sources, mounts, libraries, index, annotation) {
                    constants.push(Constant(index, initializer, ConstantType.StaticOptionalCell(payload, static_count), visibility, none, true, mutable_static))
                    static_count += 1usize
                    continue
                }
                if let present(scalar) = try atomic_annotation(sources, mounts, libraries, index, annotation) {
                    constants.push(Constant(index, initializer, ConstantType.StaticAtomic(scalar, static_count), visibility, none, true, mutable_static))
                    static_count += 1usize
                    continue
                }
                if let present(scalar) = try scalar_atomic_annotation(sources, mounts, libraries, index, annotation) {
                    constants.push(Constant(index, initializer, ConstantType.StaticScalar(scalar, static_count), visibility, none, true, true))
                    static_count += 1usize
                    continue
                }
                if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                    annotation.kind.is(NodeKind.TypeName) {
                    if !scalar.has_scalar_storage() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedStaticStorage) }
                    constants.push(Constant(index, initializer, ConstantType.StaticScalar(scalar, static_count), visibility, none, true, mutable_static))
                    static_count += 1usize
                    continue
                }
                if let present(pointee) = try static_read_pointee(bytes, parsed, annotation) {
                    if pointee.kind.is(NodeKind.TypeName) &&
                        read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Text" {
                        constants.push(Constant(index, initializer, ConstantType.StaticText(child(parsed, item, offset + 1u32)), visibility, none, true, mutable_static))
                    } else {
                        constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none, true, mutable_static))
                    }
                    continue
                }
                if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
                    let slot = if mutable_static { present(static_count) } else { none }
                    if mutable_static { static_count += 1usize }
                    constants.push(Constant(index, initializer, ConstantType.StaticProduct(child(parsed, item, offset + 1u32), item.span, slot), visibility, none, true, mutable_static))
                    continue
                }
                if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOptional) ||
                    annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypePointer) ||
                    annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeBorrow) {
                    constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none, true, mutable_static))
                    continue
                }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedStaticStorage)
            }
            if annotation.kind.is(NodeKind.TypeArray) {
                let element = node(parsed, child(parsed, annotation, 0u32))
                let extent = node(parsed, child(parsed, annotation, 1u32))
                let array = node(parsed, initializer)
                if extent.kind.is(NodeKind.Integer) && array.kind.is(NodeKind.Array),
                    let success(scalar) = capture scalar_type(bytes, element),
                    scalar.has_scalar_storage() {
                    let (suffix, length) = try integer(read bytes[extent.span.begin as usize..extent.span.end as usize], extent.span)
                    if let present(kind) = suffix {
                        let limit = kind.integer_mask() >> (kind.is_signed() as u32)
                        if length > limit { throw CheckError(CheckPhase.Type, extent.span, "integer literal is outside its type") }
                    }
                    let count = (array.children.end - array.children.begin) as usize
                    if length != count as u128 {
                        throw CheckError(CheckPhase.Constant, array.span, "constant aggregate length does not match")
                    }
                    constants.push(Constant(index, initializer, ConstantType.Scalar(scalar), visibility,
                        present(ConstantArrayElements(constants.len() + 1usize, count, item.span, static_storage, false)), static_storage, mutable_static))
                    for position in array.children.begin..array.children.end {
                        constants.push(Constant(index, parsed.children[position as usize], ConstantType.Scalar(scalar), ModuleVisibility.Private, none, false, false))
                    }
                    continue
                }
                if extent.kind.is(NodeKind.Integer) && array.kind.is(NodeKind.Repeat),
                    let success(scalar) = capture scalar_type(bytes, element),
                    scalar.has_scalar_storage() {
                    let repeat_len_node = node(parsed, child(parsed, array, 1u32))
                    if repeat_len_node.kind.is(NodeKind.Integer) {
                        let (suffix, length) = try integer(read bytes[extent.span.begin as usize..extent.span.end as usize], extent.span)
                        if let present(kind) = suffix {
                            let limit = kind.integer_mask() >> (kind.is_signed() as u32)
                            if length > limit { throw CheckError(CheckPhase.Type, extent.span, "integer literal is outside its type") }
                        }
                        let (_, rlen) = try integer(read bytes[repeat_len_node.span.begin as usize..repeat_len_node.span.end as usize], repeat_len_node.span)
                        if length != rlen {
                            throw CheckError(CheckPhase.Constant, array.span, "constant aggregate length does not match")
                        }
                        constants.push(Constant(index, initializer, ConstantType.Scalar(scalar), visibility,
                            present(ConstantArrayElements(constants.len() + 1usize, length as usize, item.span, static_storage, true)), static_storage, mutable_static))
                        constants.push(Constant(index, child(parsed, array, 0u32), ConstantType.Scalar(scalar), ModuleVisibility.Private, none, false, false))
                        continue
                    }
                }
                constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none, static_storage, mutable_static))
                continue
            }
            if let present(pointee) = try static_read_pointee(bytes, parsed, annotation) {
                if pointee.kind.is(NodeKind.TypeName) &&
                    read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Text" {
                    constants.push(Constant(index, initializer, ConstantType.StaticText(child(parsed, item, offset + 1u32)), visibility, none, false, false))
                } else {
                    constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none, false, false))
                }
                continue
            }
            if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOptional) ||
                annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypePointer) ||
                annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeBorrow) ||
                (annotation.kind.is(NodeKind.TypeName) && primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]).is_none()) ||
                annotation.kind.is(NodeKind.TypeApply) {
                constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none, false, false))
                continue
            }
            let scalar = try scalar_type(bytes, annotation)
            constants.push(Constant(index, initializer, ConstantType.Scalar(scalar), visibility, none, false, false))
            continue
        }
        if item.kind.is(NodeKind.MacroInvocation),
            let present(call) = nylon_syntax.assembly.candidate(bytes, parsed, item) {
            let arguments = nylon_syntax.assembly.arguments(bytes, parsed, call)
            if !arguments.diagnostics.issues.is_empty() {
                let issue = arguments.diagnostics.issues[0usize]
                let phase = match issue.phase {
                    Phase.Lex => CheckPhase.Lex,
                    Phase.Parse => CheckPhase.Parse,
                    Phase.Feature => CheckPhase.Feature,
                    Phase.Limit => CheckPhase.Limit
                }
                throw CheckError(phase, issue.span, issue.message)
            }
            let _ = try super.super.assembly.describe(source, item, true, scope.target_facts())
            continue
        }
        let (identifier, header, scope) = try signature_header(mut store, bytes, parsed, declaration, has_parent)
        let position = headers.len()
        if constant_names.contains_key(identifier) {
            throw CheckError(CheckPhase.Name, item.span, "duplicate value")
        }
        if let present(previous) = names.insert(take identifier, position) {
            let first = node(parsed, headers[previous].declaration)
            throw CheckError(CheckPhase.Name, item.span, "duplicate function").with_related(present(first.span))
        }
        headers.push(take header)
        parameters.push(take scope)
    }
    if !macro_only {
        try check_recursive_array_products(bytes, parsed, products, type_names, index)
    }
    Declarations(List<Function>(), Map<u32, Set<usize>>(), Map<(usize, u32), FunctionId>(), take headers, List<usize?>(), List<usize>(),
        take products, Map<u32, ProductId>(), Map<u32, EnumId>(), Map<(usize, (usize, usize, usize)), ProductId>(), Map<BinaryProductKey, ProductId>(),
        Map<(usize, u32, u32), ProductId>(), Map<(usize, (usize, usize, usize)), EnumId>(),
        Map<(usize, usize, usize), ProductId>(),
        take enumerations, take aliases, take type_names, Map<u32, usize>(), List<CallableSignature>(), take names, take constant_names,
        take parameters, Map<List<u8>, Imported>(), take imports, take macros, take interface_table, take implementations,
        take nominal_implementations, take inherent_extensions, take generic_extensions, Map<(u8, usize, List<u8>), FunctionDeclaration>(),
        Map<(u8, usize, List<u8>), usize>(),
        Map<usize, FunctionDeclaration>(), Map<usize, (interfaces.InterfaceId, usize)>(),
        Map<usize, (FunctionId, EnumId, DataType)>(), Map<usize, AsyncKind>(),
        Map<usize, Map<List<u8>, TypeIdentity>>(), take foreign_statics, Map<usize, List<u8>>(), Map<u32, TypeId>(), Map<u32, usize>(), List<nylon_types.ErasedShape>(), List<(usize, usize)>(),
        Map<(usize, u32), (ProductId, FunctionId)>(), Map<usize, FunctionId>(), Map<usize, (ProductId, List<super.super.ClosureCaptureSpec>)>(), Map<usize, ProductId>(),
        Map<(usize, List<(usize, usize, usize)>), (NodeId, ProductId, FunctionId)>(),
        Map<usize, Map<List<u8>, TypeIdentity>>())
}

internal fn default_helper_parameter(mut store: nylon_types.TypeStore, read declarations: List<Declarations>,
    read layouts: List<List<super.super.ProductState>>, data_type: DataType): DataType {
    if let present(id) = store.product_of(data_type) {
        if declarations[id.module_index].products[id.index].copyable { data_type }
        else if layouts[id.module_index][id.index].layout.is_none() { store.read_byte_product(id) }
        else { store.place(Pointee.Product(id), PointerAccess.Read) }
    } else if let present(id) = store.enumeration_of(data_type) {
        if declarations[id.module_index].enumerations[id.index].copyable { data_type }
        else { store.place(Pointee.Enumeration(id), PointerAccess.Read) }
    } else if let present(nylon_types.CopyPayload.Product(id)) = store.optional_payload_of(data_type) {
        if declarations[id.module_index].products[id.index].copyable { data_type }
        else { store.optional_data(nylon_types.CopyPayload.ReadProduct(id)) }
    } else if let present(nylon_types.CopyPayload.Enumeration(id)) = store.optional_payload_of(data_type) {
        if declarations[id.module_index].enumerations[id.index].copyable { data_type }
        else { store.optional_data(nylon_types.CopyPayload.ReadEnumeration(id)) }
    } else { data_type }
}

internal fn resolve_defaults(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<super.super.ProductState>>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let parsed = read source_file(sources, owner).syntax
        let (plans, helpers) = {
            let scope = read declarations[owner]
            var plans = List<(usize, DefaultArguments)>()
            var helpers = List<(Function, usize)>()
            for index in 0usize..scope.function_headers.len() {
                let header = read scope.function_headers[index]
                if header.parameters.is_empty() { continue }
                let last = node(parsed, header.parameters[header.parameters.len() - 1usize])
                if last.children.end - last.children.begin != parameter_annotation(parsed, last) + 2u32 { continue }
                let present(target) = scope.definition_ids[index] else { continue }
                let function = read scope.functions[target]
                let recv_offset = header.method_receiver.is_present() as usize
                for position in 0usize..header.parameters.len() {
                    let parameter = node(parsed, header.parameters[position])
                    let data_type = function.parameters[position + recv_offset]
                    let required = parameter.children.end - parameter.children.begin != parameter_annotation(parsed, parameter) + 2u32
                    let supported = if let present((_, place_access)) = store.product_place(data_type), let PointerAccess.Read = place_access { true } else if let present((_, place_access)) = store.product_place(data_type), let PointerAccess.Mut = place_access { required } else if let present(_) = store.pointer_of(data_type) { required } else if let present((_, place_access)) = store.scalar_place(data_type), let PointerAccess.Read = place_access { true } else if let present((_, place_access)) = store.scalar_place(data_type), let PointerAccess.Mut = place_access { required } else if data_type.scalar().is_present() { parameter.operation.is_none() } else if store.product_of(data_type).is_present() || store.enumeration_of(data_type).is_present() { true } else if store.byte_slice_pointer_of(data_type).is_present() { required } else if store.read_byte_product_of(data_type).is_present() { required } else if store.optional_payload_of(data_type).is_present() { true                     } else if store.array_of(data_type).is_present() { required } else if let present(backing) = store.text_backing_of(data_type) {
                        if let SliceBacking.Anonymous | SliceBacking.Static = backing { true } else { required }
                    } else if let present((element, backing)) = store.tracked_slice_of(data_type) {
                        match (element, backing) {
                            (SliceElement.Byte, SliceBacking.Anonymous | SliceBacking.Static) => true,
                            _ => required
                        }
                    } else if store.mutable_bytes_of(data_type).is_present() || store.region_product_of(data_type).is_present() ||
                        store.exclusive_byte_descriptor_of(data_type).is_present() { required } else { required }
                    if !supported && !required {
                        // A borrowed slice default is a view the callee keeps: an array literal is a temporary.
                        let slice_annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
                        var default_value = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter) + 1u32))
                        while (default_value.kind.is(NodeKind.DefaultValue) || default_value.kind.is(NodeKind.Group)) &&
                            default_value.children.end > default_value.children.begin {
                            default_value = node(parsed, child(parsed, default_value, 0u32))
                        }
                        if slice_annotation.kind.is(NodeKind.TypeSlice) &&
                            (default_value.kind.is(NodeKind.Array) || default_value.kind.is(NodeKind.Repeat)) {
                            throw CheckError(CheckPhase.Type, node(parsed, child(parsed, parameter, 0u32)).span,
                                "default of a borrowed unsized parameter must be a literal or a view of static storage; an array literal is not static")
                        }
                    }
                    if !supported { throw unsupported_reason(parameter.span, CheckReason.UnsupportedDefaultValue) }
                }
                var first = true
                for position in 0usize..header.parameters.len() {
                    let parameter = node(parsed, header.parameters[position])
                    if parameter.children.end - parameter.children.begin != parameter_annotation(parsed, parameter) + 2u32 { continue }
                    if first {
                        plans.push((target, DefaultArguments(position + recv_offset, scope.functions.len() + helpers.len())))
                        first = false
                    }
                    let default_node = child(parsed, parameter, parameter_annotation(parsed, parameter) + 1u32)
                    var earlier = with_capacity<DataType>(position + recv_offset)
                    for p in 0usize..(position + recv_offset) {
                        earlier.push(default_helper_parameter(mut store, declarations, layouts, function.parameters[p]))
                    }
                    let data_type = function.parameters[position + recv_offset]
                    let result = if let present((id, place_access)) = store.product_place(data_type), let PointerAccess.Read = place_access { store.product_data(id) }
                        else if let present(SliceBacking.Anonymous) = store.text_backing_of(data_type) { store.text_data(SliceBacking.Static) }
                        else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = store.tracked_slice_of(data_type) { store.tracked_slice(SliceElement.Byte, SliceBacking.Static) }
                        else { data_type }
                    helpers.push((Function(default_node, default_node, result,
                        take earlier, false, 0usize, InlineHint.Default, header.unsafe_call, false, none, function.error, none, none, List<usize>()), index))
                }
            }
            (take plans, take helpers)
        }
        for (target, plan) in take plans { declarations[owner].functions[target].defaults = present(plan) }
        for (helper, index) in take helpers {
            declarations[owner].functions.push(take helper)
            declarations[owner].parameter_owners.push(index)
        }
    }
}

internal fn check_foreign_symbols(read sources: List<SourceModule>, read declarations: List<Declarations>): Unit throws CheckError {
    var symbols = Map<List<u8>, FunctionId>()
    for module_index in 0usize..declarations.len() {
        let functions = read declarations[module_index].functions
        for index in 0usize..functions.len() {
            let function = read functions[index]
            let present(symbol) = function.c_symbol.as_view() else { continue }
            let span = node(source_file(sources, module_index).syntax, function.declaration).span
            if let present(previous) = symbols.get(symbol.name) {
                let earlier = read declarations[previous.module_index].functions[previous.index]
                if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                    earlier.c_symbol.as_view().or_panic().unwind != symbol.unwind ||
                    !nylon_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
                    throw CheckError(CheckPhase.Type, span, "conflicting declarations for the same external C symbol")
                }
                if function.is_c_import() { continue }
                if !earlier.is_c_import() { throw CheckError(CheckPhase.Name, span, "duplicate external C definition") }
            }
            let _ = symbols.insert(symbol.name.as_slice().to_vec(), FunctionId(module_index, index))
        }
    }
    var static_symbols = Map<List<u8>, (usize, bool)>()
    for module_index in 0usize..declarations.len() {
        let fstatics = read declarations[module_index].foreign_statics
        for fstat in fstatics.as_slice() {
            let span = node(source_file(sources, module_index).syntax, fstat.0).span
            if symbols.contains_key(fstat.1) {
                throw CheckError(CheckPhase.Signature, span, "conflicting external static storage contract")
            }
            if let present(prev) = static_symbols.get(fstat.1) {
                if prev.1 != fstat.2 {
                    throw CheckError(CheckPhase.Signature, span, "conflicting external static storage contract")
                }
            } else {
                let _ = static_symbols.insert(fstat.1.as_slice().to_vec(), (module_index, fstat.2))
            }
        }
    }
}
