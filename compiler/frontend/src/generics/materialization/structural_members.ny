import alloc.hash_map.Map
import alloc.vec.{ List }
import alloc.vec_deque.Deque
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, Scalar, TypeId }
import nylon_types.store.records.AggregateKind
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import super.super.super.interface_solving.interfaces
import super.super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, Declarations, DefinitionWork, Enumeration, Function, FunctionDeclaration, FunctionId, GenericArgument, GenericType, InherentOwner, ModuleVisibility, ProductApplications, ProductState, SourceModule, child, name, node, source_file, unsupported_reason }
import super.super.super.types.type_registry.{ TypeRegistry }
import super.super.super.declaration.declaration_syntax.{ contains_generic_parameter, parameter_annotation, signature_header }
import super.application_flush.{ identity_to_data }
import super.bounds.{ meets_copy_bounds }
import super.extension_members.{ find_blanket_extension_member, find_generic_enum_extension_member, push_aligned_header }
import super.type_encoding.{ resolve_substituted_target_type }

internal fn materialize_generic_enum_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    target: EnumId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_enum_extension_member(registry.store, sources, declarations, mounts, libraries, target, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    var substitutions = take raw_subs
    let _ = substitutions.insert(b"Self".to_vec(), registry.store.identity_named(Pointee.Enumeration(target)))
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(InherentOwner.Enumeration(target)))
    var stored_header = take header
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let header_idx = declarations[ext_owner].function_headers.len()
    let declaration = FunctionDeclaration(ext_owner, header_idx)
    let _ = declarations[target.module_index].inherent_methods.insert((1u8, target.index, member_name.as_slice().to_vec()), declaration)
    if stored_header.generics.is_present() {
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        if stored_header.generics.is_present() {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for p in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[p] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    let generic_parameter = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    if !generic_parameter,
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[p] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    let fn_idx = declarations[ext_owner].functions.len()
    var params = List<DataType>()
    if let present(method_receiver) = stored_header.method_receiver {
        params.push(match method_receiver.access {
            interfaces.Receiver.Take => registry.store.enumeration_data(target),
            _ => registry.store.place(Pointee.Enumeration(target), if let interfaces.Receiver.Mut = method_receiver.access {
                PointerAccess.Mut
            } else { PointerAccess.Read })
        })
    }
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, node(parsed, eid), b"", true))
    } else { none }
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// The name of a member function of an extension block, whether it is an instance method (no
// `static` or `take` modifier) and whether its receiver is `mut`. Unlike
// `interfaces.method_shape`, it reads `pub` members.
fn extension_member_name(read bytes: [u8], read parsed: Parsed, method: SyntaxNode): (List<u8>, bool, bool)? {
    var instance = true
    var writes = false
    for position in method.children.begin..method.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { continue }
        if part.kind.is(NodeKind.Modifier) {
            let modifier = read bytes[part.span.begin as usize..part.span.end as usize]
            if modifier == b"static" || modifier == b"take" { instance = false }
            if modifier == b"mut" { writes = true }
            continue
        }
        if !part.kind.is(NodeKind.Name) { return none }
        return present((bytes[part.span.begin as usize..part.span.end as usize].to_vec(), instance, writes))
    }
    none
}

// The member `member_name` of an `extend<T> [T]` block whose binder accepts `element`: a
// non-generic instance method, with the binder parameter substituted by the element type.
fn find_generic_slice_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, element: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total != offset + 3u32 && !(total == offset + 4u32 &&
                node(parsed, child(parsed, item, offset + 2u32)).kind.is(NodeKind.Constraints)) { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            if !written.kind.is(NodeKind.TypeSlice) || written.children.end - written.children.begin != 1u32 { continue }
            let written_element = node(parsed, child(parsed, written, 0u32))
            if !written_element.kind.is(NodeKind.TypeName) || written_element.children.end - written_element.children.begin != 1u32 { continue }
            let success(element_name) = capture name(bytes, parsed, node(parsed, child(parsed, written_element, 0u32))) else { continue }
            var bound = false
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name == element_name { bound = true } else { unbound = true }
            }
            if !bound || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(element_name.as_slice().to_vec(), TypeIdentity.Store(element))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, writes)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                // A member with its own generic parameters stays generic; each call specializes it.
                if !instance { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_slice_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, element: TypeId, read member_name: List<u8>): bool {
    find_generic_slice_extension_member(store, sources, declarations, element, member_name).is_present()
}

// Materializes a member of `extend<T> [T]` for slices of `element`, registered as an inherent
// method of `InherentOwner.Slice(element)`; its receiver is the slice view the method's access asks for.
internal fn materialize_generic_slice_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    element: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_slice_extension_member(registry.store,
        sources, declarations, element, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    var substitutions = take raw_subs
    let slice_id = registry.store.slice_type(element)
    let slice_identity = TypeIdentity.Store(slice_id)
    let _ = substitutions.insert(b"Self".to_vec(), TypeIdentity.Store(slice_id))
    let target = InherentOwner.Slice(element)
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    let present(method_receiver) = header.method_receiver else { throw unsupported_reason(span, CheckReason.UnsupportedGenericReceiver) }
    let writes = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
    var stored_header = take header
    if stored_header.generics.is_present() {
        // A member with its own generic parameters (`binary_search_by<F>`) stays a generic header
        // whose instances inherit the element substitution.
        let header_idx = declarations[ext_owner].function_headers.len()
        let _ = declarations[0usize].inherent_methods.insert((4u8, element.index as usize, member_name.as_slice().to_vec()),
            FunctionDeclaration(ext_owner, header_idx))
        stored_header.visibility = ModuleVisibility.Public
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, target, substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for slot in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[slot] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, target, substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[slot] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = declarations[ext_owner].header_substitutions.insert(header_idx, take substitutions)
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let mut_access = b"mut"
    let access_len = if writes { 3usize } else { 0usize }
    var params = List<DataType>()
    params.push(try identity_to_data(mut registry.store, slice_identity, declarations, layouts,
        mut_access[0usize..access_len], span))
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let _ = declarations[0usize].inherent_methods.insert((4u8, element.index as usize, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// The member `member_name` of an `extend<T> T?` block whose binder accepts `payload`, with the
// binder parameter substituted by the payload type. Unlike slice members, a member may declare
// its own generic parameters (`map<U, F>`): those stay generic and each call specializes them.
fn find_generic_optional_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, payload: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            // Only a plain `extend<T> T? { ... }`: an implementation's members are its witnesses.
            if total != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            if !written.kind.is(NodeKind.TypeOptional) || written.children.end - written.children.begin != 1u32 { continue }
            let written_payload = node(parsed, child(parsed, written, 0u32))
            if !written_payload.kind.is(NodeKind.TypeName) || written_payload.children.end - written_payload.children.begin != 1u32 { continue }
            let success(payload_name) = capture name(bytes, parsed, node(parsed, child(parsed, written_payload, 0u32))) else { continue }
            var bound = false
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name == payload_name { bound = true } else { unbound = true }
            }
            if !bound || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(payload_name.as_slice().to_vec(), TypeIdentity.Store(payload))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, _)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                // A `take fn` is an instance method that consumes its receiver.
                let consuming = {
                    var found = false
                    for ci in method.children.begin..method.children.end {
                        let part = node(parsed, parsed.children[ci as usize])
                        if part.kind.is(NodeKind.Modifier) && read bytes[part.span.begin as usize..part.span.end as usize] == b"take" {
                            found = true
                        }
                    }
                    found
                }
                if !instance && !consuming { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_optional_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, payload: TypeId, read member_name: List<u8>): bool {
    find_generic_optional_extension_member(store, sources, declarations, payload, member_name).is_present()
}

// Materializes a member of `extend<T> T?` for optionals of `payload`, registered as an inherent
// method of `InherentOwner.Optional(payload)`. A member with its own generic parameters stays a
// generic header whose instances inherit the payload substitution.
internal fn materialize_generic_optional_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    payload: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present(found) = take find_generic_optional_extension_member(registry.store,
        sources, declarations, payload, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    let owner = InherentOwner.Optional(payload)
    var components = List<TypeId>()
    components.push(payload)
    let optional = registry.store.structural(AggregateKind.Optional, take components)
    try materialize_generic_structural_member(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, mut pending, take found, owner, optional, member_name, span)
}

// The member `member_name` of an `extend<T, E> (Outcome<T, E>)` block, with the binder's two
// parameters substituted by the outcome's success and failure types.
fn find_generic_outcome_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, outcome: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let present((ok, err)) = store.outcome_parts(outcome) else { return none }
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            var written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            while written.kind.is(NodeKind.TypeGroup) && written.children.end - written.children.begin == 1u32 {
                written = node(parsed, child(parsed, written, 0u32))
            }
            if !written.kind.is(NodeKind.TypeApply) || written.children.end - written.children.begin != 2u32 { continue }
            let head = node(parsed, child(parsed, written, 0u32))
            if !head.kind.is(NodeKind.TypeName) || read bytes[head.span.begin as usize..head.span.end as usize] != b"Outcome" { continue }
            let list = node(parsed, child(parsed, written, 1u32))
            if list.children.end - list.children.begin != 2u32 { continue }
            var names = List<List<u8>>()
            for at in list.children.begin..list.children.end {
                var argument = node(parsed, parsed.children[at as usize])
                if argument.kind.is(NodeKind.TypeArgument) && argument.children.end - argument.children.begin == 1u32 {
                    argument = node(parsed, child(parsed, argument, 0u32))
                }
                if !argument.kind.is(NodeKind.TypeName) || argument.children.end - argument.children.begin != 1u32 { break }
                let success(spelling) = capture name(bytes, parsed, node(parsed, child(parsed, argument, 0u32))) else { break }
                names.push(take spelling)
            }
            if names.len() != 2usize || names[0usize].as_slice() == names[1usize].as_slice() { continue }
            var matched = 0usize
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name.as_slice() == names[0usize].as_slice() || parameter_name.as_slice() == names[1usize].as_slice() {
                    matched += 1usize
                } else { unbound = true }
            }
            if matched != 2usize || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(names[0usize].as_slice().to_vec(), TypeIdentity.Store(ok))
            let _ = substitutions.insert(names[1usize].as_slice().to_vec(), TypeIdentity.Store(err))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, _)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                let consuming = {
                    var found = false
                    for ci in method.children.begin..method.children.end {
                        let part = node(parsed, parsed.children[ci as usize])
                        if part.kind.is(NodeKind.Modifier) && read bytes[part.span.begin as usize..part.span.end as usize] == b"take" {
                            found = true
                        }
                    }
                    found
                }
                if !instance && !consuming { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_outcome_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, outcome: TypeId, read member_name: List<u8>): bool {
    find_generic_outcome_extension_member(store, sources, declarations, outcome, member_name).is_present()
}

internal fn materialize_generic_outcome_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    outcome: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present(found) = take find_generic_outcome_extension_member(registry.store,
        sources, declarations, outcome, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    try materialize_generic_structural_member(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, mut pending, take found, InherentOwner.Outcome(outcome), outcome, member_name, span)
}

// Materializes a member of a generic extension of a structural type (`T?`, `Outcome<T, E>`) found
// for `self_type`, registered as an inherent method of `target`. A member with its own generic
// parameters stays a generic header whose instances inherit the extension's substitutions.
fn materialize_generic_structural_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    take found: (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>), target: InherentOwner, self_type: TypeId,
    read member_name: List<u8>, span: Span): Unit throws CheckError {
    let (ext_owner, extension, member_id, raw_subs) = take found
    var substitutions = take raw_subs
    let optional = self_type
    let _ = substitutions.insert(b"Self".to_vec(), TypeIdentity.Store(self_type))
    let (_, owner_kind, owner_index) = target.identity()
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    let present(method_receiver) = header.method_receiver else { throw unsupported_reason(span, CheckReason.UnsupportedGenericReceiver) }
    var stored_header = take header
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let header_idx = declarations[ext_owner].function_headers.len()
    let _ = declarations[0usize].inherent_methods.insert((owner_kind, owner_index, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    if stored_header.generics.is_present() {
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, target, substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for slot in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[slot] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, target, substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[slot] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = declarations[ext_owner].header_substitutions.insert(header_idx, take substitutions)
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    let fn_idx = declarations[ext_owner].functions.len()
    var params = List<DataType>()
    params.push(match method_receiver.access {
        interfaces.Receiver.Take => DataType.Store(optional),
        interfaces.Receiver.Mut => DataType.Store(registry.store.view_type(optional, nylon_types.store.records.ParameterMode.Mut)),
        _ => DataType.Store(registry.store.view_type(optional, nylon_types.store.records.ParameterMode.Read))
    })
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// A member of a blanket `extend<T> T` for a primitive receiver, registered as an inherent method
// of `InherentOwner.Scalar(scalar)`.
internal fn has_generic_scalar_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    scalar: Scalar, read member_name: List<u8>): bool {
    find_blanket_extension_member(store, sources, declarations, mounts, libraries, Pointee.Scalar(scalar), true, member_name, true).is_present()
}

internal fn materialize_generic_scalar_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    scalar: Scalar, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_blanket_extension_member(registry.store,
        sources, declarations, mounts, libraries, Pointee.Scalar(scalar), true, member_name, true) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function", CheckReason.UnresolvedFunction)
    }
    var substitutions = take raw_subs
    let present(slice_identity) = registry.store.find_identity_named(Pointee.Scalar(scalar)) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericIdentity) }
    let self_identity = slice_identity
    let _ = substitutions.insert(b"Self".to_vec(), self_identity)
    let target = InherentOwner.Scalar(scalar)
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    if header.generics.is_present() { throw unsupported_reason(span, CheckReason.UnsupportedGenericScalarMember) }
    let present(method_receiver) = header.method_receiver else { throw unsupported_reason(span, CheckReason.UnsupportedGenericReceiver) }
    let writes = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
    var stored_header = take header
    // A blanket implementation member is part of the interface surface of the receiver type.
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let mut_access = b"mut"
    let access_len = if writes { 3usize } else { 0usize }
    var params = List<DataType>()
    params.push(try identity_to_data(mut registry.store, slice_identity, declarations, layouts,
        mut_access[0usize..access_len], span))
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let _ = declarations[0usize].inherent_methods.insert((2u8, scalar as usize, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}
