import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ IndexRange, Kind, NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ CSymbol, DataType, EnumRepresentation, InlineHint, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import super.super.interface_solving.interfaces;
import super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, Context, Declarations, EnumVariant, Enumeration, FunctionHeader, GenericArgument, GenericBounds,
    GenericSignature, GenericType, InherentOwner, MethodReceiver, ModuleVisibility, NominalType, ProductParameter, ProductState,
    SourceModule, child, integer, integer_magnitude, integer_type, name, node, scalar_type, source_file };
import super.super.types.nominal_types.{ annotation_nominal, atomic_scalar_field, byte_slice_annotation, enum_layout, nominal_header,
    signature_type };
import super.super.generics.generic_bodies.signatures.{ generic_signature }
import super.super.resolution.intrinsics.operator_span;
import super.super.checking.body_checking.expression;
import super.super.syntax_access.unsupported_reason;

// @export_name / @link_name, as the seed's machine_declarations.cpp checks them: one constant
// text argument naming a valid symbol, link_name only on imports and export_name only on definitions.
internal fn symbol_attribute(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32,
    foreign_declaration: bool): List<u8>? throws CheckError {
    var symbol: List<u8>? = none
    var seen_export = false
    var seen_link = false
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        let link = spelling == b"link_name"
        if !link && spelling != b"export_name" { continue }
        if (link && seen_link) || (!link && seen_export) {
            if link { throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'link_name'") }
            throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'export_name'")
        }
        if link { seen_link = true } else { seen_export = true }
        var text: Span? = none
        var valid = attribute.children.end - attribute.children.begin == 2u32
        if valid {
            let arguments = node(parsed, child(parsed, attribute, 1u32))
            for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
                let token = parsed.tokens[token_index as usize]
                if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
                if text.is_present() || !token.kind.is(Kind.Text) || token.span.end - token.span.begin < 2u32 { valid = false }
                text = present(token.span)
            }
        }
        let present(span) = text else {
            throw CheckError(CheckPhase.Attribute, attribute.span, "symbol attributes require one constant text argument")
        }
        if !valid { throw CheckError(CheckPhase.Attribute, attribute.span, "symbol attributes require one constant text argument") }
        let name = bytes[span.begin as usize + 1usize..span.end as usize - 1usize].to_vec()
        var bad = name.is_empty()
        for position in 0usize..name.len() { if name[position] == 92u8 || name[position] == 0u8 { bad = true } }
        if bad { throw CheckError(CheckPhase.Attribute, attribute.span, "invalid external symbol name") }
        if link != foreign_declaration {
            throw CheckError(CheckPhase.Attribute, attribute.span, "link_name is for imports; export_name is for definitions")
        }
        symbol = present(take name)
    }
    symbol
}

fn naked_attribute(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): SyntaxNode? {
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        if !attribute.kind.is(NodeKind.Attribute) { break }
        let identifier = node(parsed, child(parsed, attribute, 0u32)).span
        if read bytes[identifier.begin as usize..identifier.end as usize] == b"naked" { return present(attribute) }
    }
    none
}

// The span the seed reports for a function: from its `fn` keyword.
internal fn function_keyword_span(read bytes: [u8], read parsed: Parsed, function: SyntaxNode): Span {
    for index in function.tokens.begin..function.tokens.end {
        let token = parsed.tokens[index as usize].span
        if read bytes[token.begin as usize..token.end as usize] == b"fn" { return Span(function.span.source, token.begin, function.span.end) }
    }
    function.span
}

// @naked on a foreign-ABI definition, checked as the seed's target.cpp does. The native backend
// cannot emit naked bodies yet, so a valid one is still reported as unsupported.
// Whether `annotation` names a type of this file that declares a destructor.
internal fn declares_destructor(read bytes: [u8], read parsed: Parsed, annotation: Span): bool {
    let present(root_id) = parsed.root else { return false }
    let root = node(parsed, root_id)
    let spelling = read bytes[annotation.begin as usize..annotation.end as usize]
    for index in root.children.begin..root.children.end {
        let item = node(parsed, parsed.children[index as usize])
        if !item.kind.is(NodeKind.Product) { continue }
        var named = false
        var destructor = false
        for position in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[position as usize])
            if !named && part.kind.is(NodeKind.Name) {
                if read bytes[part.span.begin as usize..part.span.end as usize] != spelling { break }
                named = true
            }
            if part.kind.is(NodeKind.Destructor) { destructor = true }
            if part.kind.is(NodeKind.Members) {
                for member in part.children.begin..part.children.end {
                    if node(parsed, parsed.children[member as usize]).kind.is(NodeKind.Destructor) { destructor = true }
                }
            }
        }
        if named && destructor { return true }
    }
    false
}

fn check_naked(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode, abi: SyntaxNode, function: SyntaxNode,
    unsafe_item: bool): Unit throws CheckError {
    let abi_text = read bytes[abi.span.begin as usize..abi.span.end as usize]
    if abi_text == b"\"C-unwind\"" {
        throw CheckError(CheckPhase.Feature, attribute.span, "naked assembly has no supported unwind metadata form")
    }
    let marker = node(parsed, child(parsed, function, 0u32))
    let unsafe_call = marker.kind.is(NodeKind.Modifier) &&
        read bytes[marker.span.begin as usize..marker.span.end as usize] == b"unsafe"
    let start = unsafe_call as u32
    let count = function.children.end - function.children.begin
    let generic = count > start + 1u32 && node(parsed, child(parsed, function, start + 1u32)).kind.is(NodeKind.GenericParameters)
    if attribute.children.end - attribute.children.begin != 1u32 || !(unsafe_call || unsafe_item) || generic {
        throw CheckError(CheckPhase.Attribute, attribute.span, "naked requires an unsafe non-generic physical ABI definition")
    }
    let formals = node(parsed, child(parsed, function, start + 1u32))
    for index in formals.children.begin..formals.children.end {
        let parameter = node(parsed, parsed.children[index as usize])
        if parameter.kind.is(NodeKind.TypeVariadic) {
            throw CheckError(CheckPhase.Attribute, attribute.span, "naked requires an unsafe non-generic physical ABI definition")
        }
        if parameter.children.end - parameter.children.begin > 2u32 {
            throw CheckError(CheckPhase.Attribute, parameter.span, "naked entries cannot have defaults or parameter patterns")
        }
        let owning = if let present(operation) = parameter.operation {
            let mode = parsed.tokens[operation as usize].span
            read bytes[mode.begin as usize..mode.end as usize] == b"take"
        } else { true }
        if owning && parameter.children.end - parameter.children.begin == 2u32 &&
            declares_destructor(bytes, parsed, node(parsed, child(parsed, parameter, 1u32)).span) {
            throw CheckError(CheckPhase.Attribute, node(parsed, child(parsed, parameter, 0u32)).span,
                "naked physical entries cannot own values requiring cleanup")
        }
    }
    var body = node(parsed, child(parsed, function, count - 1u32))
    if body.kind.is(NodeKind.Block) && body.children.end - body.children.begin == 1u32 {
        body = node(parsed, child(parsed, body, 0u32))
    }
    var assembly = false
    if body.kind.is(NodeKind.MacroInvocation) && body.children.end > body.children.begin {
        var head = node(parsed, child(parsed, body, 0u32))
        if head.kind.is(NodeKind.Field) { head = node(parsed, child(parsed, head, 1u32)) }
        assembly = read bytes[head.span.begin as usize..head.span.end as usize] == b"naked_asm"
    }
    if !assembly {
        throw CheckError(CheckPhase.Attribute, function_keyword_span(bytes, parsed, function), "a naked function body must be exactly naked_asm")
    }
    throw unsupported_reason(attribute.span, CheckReason.UnsupportedNakedAssembly)
}

// The seed rejects a second definition of one external symbol.
fn conflicting_symbol(read headers: List<FunctionHeader>, read symbol: [u8], definition: bool): bool {
    if !definition { return false }
    for header in headers.as_slice() {
        if let present(existing) = header.c_symbol.as_view(), existing.name.as_slice() == symbol,
            header.body.index != header.declaration.index { return true }
    }
    false
}

internal fn function_attributes(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): (InlineHint, bool) throws CheckError {
    var hint: InlineHint? = none
    var tracking = false
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        if spelling == b"track_caller" {
            if tracking { throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'track_caller'") }
            if attribute.children.end - attribute.children.begin == 2u32 {
                let arguments = node(parsed, child(parsed, attribute, 1u32))
                for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
                    let token = parsed.tokens[token_index as usize]
                    if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
                    throw CheckError(CheckPhase.Attribute, attribute.span, "track_caller accepts no arguments")
                }
            }
            tracking = true
            continue
        }
        if spelling != b"inline" { continue }
        if hint.is_present() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'inline'")
        }
        var value = InlineHint.Hint
        if attribute.children.end - attribute.children.begin == 2u32 {
            let arguments = node(parsed, child(parsed, attribute, 1u32))
            var seen = false
            for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
                let token = parsed.tokens[token_index as usize]
                if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
                let spelling = read bytes[token.span.begin as usize..token.span.end as usize]
                if seen || (spelling != b"always" && spelling != b"never") {
                    throw CheckError(CheckPhase.Attribute, attribute.span, "inline accepts no argument, 'always' or 'never'")
                }
                seen = true
                value = if spelling == b"always" { InlineHint.Always } else { InlineHint.Never }
            }
        }
        hint = present(value)
    }
    (hint.or(InlineHint.Default), tracking)
}

internal fn tracking_requires_native(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "track_caller requires a native function")
}

internal fn enum_discriminant(read bytes: [u8], read parsed: Parsed, expression: SyntaxNode,
    tag: Scalar, maximum: u128, mask: u128): u128 throws CheckError {
    var literal = expression
    var negative = false
    while true {
        if literal.kind.is(NodeKind.Group) {
            literal = node(parsed, child(parsed, literal, 0u32))
        } else if literal.kind.is(NodeKind.Unary) && !negative {
            let operation = try operator_span(parsed, literal)
            if read bytes[operation.begin as usize..operation.end as usize] != b"-" { throw unsupported_reason(expression.span, CheckReason.UnsupportedEnumDiscriminantExpression) }
            negative = true
            literal = node(parsed, child(parsed, literal, 0u32))
        } else { break }
    }
    if !literal.kind.is(NodeKind.Integer) { throw unsupported_reason(expression.span, CheckReason.UnsupportedEnumDiscriminantExpression) }
    let spelling = read bytes[literal.span.begin as usize..literal.span.end as usize]
    let (end, magnitude) = try integer_magnitude(spelling, literal.span)
    if end != spelling.len() {
        let present(suffix) = integer_type(read spelling[end..]) else {
            throw CheckError(CheckPhase.Lex, literal.span, "malformed integer literal")
        }
        if !suffix.is(tag) {
            throw CheckError(CheckPhase.Type, literal.span, "discriminant suffix does not match the enum representation")
        }
    }
    if negative && magnitude != 0u128 {
        if !tag.is_signed() || magnitude > maximum + 1u128 {
            throw CheckError(CheckPhase.Type, expression.span, "enum discriminant is outside its representation")
        }
        return mask - magnitude + 1u128
    }
    if magnitude > maximum {
        throw CheckError(CheckPhase.Type, expression.span, "enum discriminant is outside its representation")
    }
    magnitude
}

// The seed's layout checks that reject an enum declaration (semantics/machine_declarations.cpp):
// a second integer tag, and a transparent enum without exactly one variant of one payload.
fn check_enum_layout(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): Unit throws CheckError {
    var transparent = false
    var tagged = false
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        if attribute.children.end - attribute.children.begin != 2u32 { continue }
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"layout" { continue }
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        if !arguments.kind.is(NodeKind.TokenTree) { continue }
        for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
            let token = parsed.tokens[token_index as usize]
            let word = read bytes[token.span.begin as usize..token.span.end as usize]
            if word == b"transparent" { transparent = true }
            else if integer_type(word).is_present() {
                if tagged {
                    throw CheckError(CheckPhase.Attribute, token.span, "an enum cannot have multiple integer representations")
                }
                tagged = true
            }
        }
    }
    if !transparent { return }
    var variants = 0u32
    var payload = 0u32
    for position in item.children.begin..item.children.end {
        let variant = node(parsed, parsed.children[position as usize])
        if !variant.kind.is(NodeKind.VariantDeclaration) { continue }
        variants += 1u32
        payload = 0u32
        for part_position in variant.children.begin..variant.children.end {
            let part = node(parsed, parsed.children[part_position as usize])
            if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Name) || part.kind.is(NodeKind.DefaultValue) { continue }
            payload += 1u32
        }
    }
    let span = super.source_items.item_keyword_span(parsed, item, end)
    if variants != 1u32 {
        throw CheckError(CheckPhase.Attribute, span, "transparent enum representation requires exactly one variant")
    }
    if payload != 1u32 {
        throw CheckError(CheckPhase.Attribute, span, "object layout cannot be established for this representation")
    }
}

internal fn enumeration(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool): Enumeration throws CheckError {
    let item = node(parsed, declaration.id)
    try check_enum_layout(bytes, parsed, item, declaration.offset)
    let (c, explicit, transparent) = try enum_layout(bytes, parsed, item, declaration.offset)
    let tag = if let present(span) = explicit {
        let present(tag) = integer_type(read bytes[span.begin as usize..span.end as usize]) else { throw unsupported_reason(span, CheckReason.UnsupportedEnumRepresentation) }
        tag
    } else { Scalar.I32 }
    if transparent { throw unsupported_reason(item.span, CheckReason.UnsupportedEnumRepresentation) }
    let (offset, visibility, copyable) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
    let identifier = node(parsed, child(parsed, item, offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedEnumDeclaration) }
    var first = item.children.begin + offset + 1u32
    var regions = Map<List<u8>, usize>()
    var type_parameter: SyntaxNode? = none
    var type_parameters = List<ProductParameter>()
    if first < item.children.end {
        let parameters = node(parsed, parsed.children[first as usize])
        if parameters.kind.is(NodeKind.GenericParameters) {
            if c || explicit.is_present() { throw unsupported_reason(parameters.span, CheckReason.UnsupportedEnumGenericParameters) }
            for position in parameters.children.begin..parameters.children.end {
                let parameter = node(parsed, parsed.children[position as usize])
                if let present(operation) = parameter.operation {
                    let operation = parsed.tokens[operation as usize].span
                    if !type_parameters.is_empty() || read bytes[operation.begin as usize..operation.end as usize] != b"region" ||
                        parameter.children.end - parameter.children.begin != 1u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedEnumGenericParameters) }
                    let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                    let index = regions.len()
                    if regions.insert(take spelling, index).is_present() {
                        throw CheckError(CheckPhase.Region, parameter.span, "duplicate region parameter")
                    }
                    continue
                }
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                for prior in type_parameters.as_slice() {
                    if prior.name.as_slice() == spelling.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate generic type parameter")
                    }
                }
                var bound: SyntaxNode? = none
                var default_type: SyntaxNode? = none
                var unsized = false
                for index in (parameter.children.begin + 1u32)..parameter.children.end {
                    let part = node(parsed, parsed.children[index as usize])
                    if part.kind.is(NodeKind.Bounds) {
                        bound = present(part)
                        for at in part.children.begin..part.children.end {
                            let item = node(parsed, parsed.children[at as usize])
                            if read bytes[item.span.begin as usize..item.span.end as usize] == b"unsized" { unsized = true }
                        }
                    } else if part.kind.is(NodeKind.DefaultType) {
                        default_type = present(node(parsed, child(parsed, part, 0u32)))
                    } else { throw unsupported_reason(part.span, CheckReason.UnsupportedEnumGenericParameters) }
                }
                if type_parameters.is_empty() { type_parameter = present(parameter) }
                else { type_parameter = none }
                type_parameters.push(ProductParameter(take spelling, bound, default_type, unsized))
            }
            first += 1u32
        }
    }
    let empty = first == item.children.end
    if empty && (c || explicit.is_present()) {
        throw CheckError(CheckPhase.Attribute, item.span, "an uninhabited enum cannot specify a tag representation")
    }
    let representation = if empty { EnumRepresentation.Uninhabited }
        else if explicit.is_present() { EnumRepresentation.Integer(tag) }
        else { EnumRepresentation.Native }
    let mask = tag.integer_mask()
    let maximum = if tag.is_signed() { mask >> 1u32 } else { mask }
    var variant_indices = Map<List<u8>, usize>()
    var discriminants = Set<u128>()
    var variants = List<EnumVariant>()
    var has_payloads = false
    var explicit_discriminant: Span? = none
    var next: u128? = present(0u128)
    for index in first..item.children.end {
        let variant = node(parsed, parsed.children[index as usize])
        if !variant.kind.is(NodeKind.VariantDeclaration) { throw unsupported_reason(variant.span, CheckReason.UnsupportedEnumVariant) }
        let identifier = node(parsed, child(parsed, variant, 0u32))
        if !identifier.kind.is(NodeKind.Name) { throw unsupported_reason(identifier.span, CheckReason.UnsupportedEnumVariant) }
        let variant_name = try name(bytes, parsed, identifier)
        if variant_indices.insert(variant_name.as_slice().to_vec(), variants.len()).is_present() {
            throw CheckError(CheckPhase.Name, identifier.span, "duplicate enum variant")
        }
        let begin = variant.children.begin + 1u32
        var end = variant.children.end
        let last = node(parsed, parsed.children[(end - 1u32) as usize])
        let discriminant = last.kind.is(NodeKind.DefaultValue)
        if discriminant {
            end -= 1u32
            explicit_discriminant = present(last.span)
        }
        if begin < end {
            if discriminant {
                throw unsupported_reason(node(parsed, parsed.children[begin as usize]).span, CheckReason.UnsupportedEnumPayloadDiscriminant)
            }
            has_payloads = true
        }
        let bits = if !discriminant {
            let present(bits) = next else {
                throw CheckError(CheckPhase.Type, variant.span, "enum discriminant is outside its representation")
            }
            bits
        } else { try enum_discriminant(bytes, parsed, node(parsed, child(parsed, last, 0u32)), tag, maximum, mask) }
        let key = bits
        if !discriminants.insert(take key) {
            throw CheckError(CheckPhase.Type, variant.span, "duplicate enum discriminant")
        }
        var field_names = List<List<u8>>()
        for position in begin..end {
            let entry = node(parsed, parsed.children[position as usize])
            if entry.kind.is(NodeKind.Members) {
                for member_position in entry.children.begin..entry.children.end {
                    let member = node(parsed, parsed.children[member_position as usize])
                    field_names.push(try name(bytes, parsed, node(parsed, child(parsed, member, 0u32))))
                }
            }
        }
        variants.push(EnumVariant(take variant_name, bits, IndexRange(begin, end), List<DataType>(), take field_names))
        next = if bits == maximum { none } else { present(if bits == mask { 0u128 } else { bits + 1u128 }) }
    }
    if has_payloads, let present(span) = explicit_discriminant { throw unsupported_reason(span, CheckReason.UnsupportedEnumPayloadDiscriminant) }
    let single_template = if type_parameters.len() == 1usize && !regions.is_empty() && !copyable { type_parameter } else { none }
    Enumeration(declaration.id, try name(bytes, parsed, identifier), take variants, representation,
        copyable, visibility, take variant_indices, has_payloads, none,
        !has_payloads && !empty && regions.is_empty() && type_parameters.is_empty(),
        take regions, single_template, take type_parameters, none)
}

// The part of an item's span that follows its visibility marker, as the item keyword starts it.
internal fn after_visibility(read parsed: Parsed, marker: SyntaxNode, span: Span): Span {
    if !marker.kind.is(NodeKind.Visibility) { return span }
    var at = marker.tokens.end as usize
    while at < parsed.tokens.len() && (parsed.tokens[at].kind.is(Kind.Space) || parsed.tokens[at].kind.is(Kind.Newline) ||
        parsed.tokens[at].kind.is(Kind.Comment)) { at += 1 }
    if at >= parsed.tokens.len() || parsed.tokens[at].span.begin >= span.end || parsed.tokens[at].span.begin < span.begin { return span }
    Span(span.source, parsed.tokens[at].span.begin, span.end)
}

internal fn item_visibility(read bytes: [u8], read parsed: Parsed, marker: SyntaxNode,
    has_parent: bool, span: Span): ModuleVisibility throws CheckError {
    if !marker.kind.is(NodeKind.Visibility) { return ModuleVisibility.Private }
    let first = parsed.tokens[marker.tokens.begin as usize].span
    if read bytes[first.begin as usize..first.end as usize] == b"internal" { return ModuleVisibility.Internal }
    if read bytes[marker.span.begin as usize..marker.span.end as usize] == b"pub" { return ModuleVisibility.Public }
    if !has_parent {
        // Reported at the item keyword that follows the visibility marker.
        throw CheckError(CheckPhase.Name, after_visibility(parsed, marker, span), "'pub parent' needs a parent module; the package root has none")
    }
    ModuleVisibility.Parent
}

internal fn signature_header(mut store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed,
    declaration: ActiveItem, has_parent: bool, owner: InherentOwner? = none): (List<u8>, FunctionHeader, Map<List<u8>, usize>) throws CheckError {
    let item = node(parsed, declaration.id)
    if !item.kind.is(NodeKind.Function) { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let (hint, tracking) = try function_attributes(bytes, parsed, item, declaration.offset)
    let first = node(parsed, child(parsed, item, declaration.offset))
    let visibility = if declaration.test_entry { ModuleVisibility.Internal }
        else { try item_visibility(bytes, parsed, first, has_parent, item.span) }
    var offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
    var unsafe_call = false
    var const_function = false
    var asynchronous = false
    var static_method = false
    var mutable_method = false
    var taking_method = false
    let inherent = owner.is_present()
    while offset < item.children.end - item.children.begin {
        let modifier = node(parsed, child(parsed, item, offset))
        if !modifier.kind.is(NodeKind.Modifier) { break }
        let spelling = read bytes[modifier.span.begin as usize..modifier.span.end as usize]
        if spelling == b"unsafe" && !unsafe_call { unsafe_call = true }
        else if spelling == b"const" && !const_function { const_function = true }
        else if spelling == b"async" && !asynchronous { asynchronous = true }
        else if inherent && spelling == b"static" && !static_method && !mutable_method && !taking_method { static_method = true }
        else if inherent && spelling == b"mut" && !mutable_method && !static_method && !taking_method { mutable_method = true }
        else if inherent && spelling == b"take" && !taking_method && !static_method && !mutable_method { taking_method = true }
        else { break }
        offset += 1u32
    }
    let count = item.children.end - item.children.begin
    if count < offset + 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let generic = node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.GenericParameters)
    let extra = if generic { 1u32 } else { 0u32 }
    if count < offset + 3u32 + extra { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let result_slot = offset + 2u32 + extra
    let result_candidate = node(parsed, child(parsed, item, result_slot))
    let omitted_result = result_candidate.kind.is(NodeKind.Block) || result_candidate.kind.is(NodeKind.TypeEffect) ||
        result_candidate.kind.is(NodeKind.Constraints)
    let tail = result_slot + if omitted_result { 0u32 } else { 1u32 }
    if count < tail + 1u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let effect = node(parsed, child(parsed, item, tail))
    let error = if effect.kind.is(NodeKind.TypeEffect) {
        present(child(parsed, effect, 0u32))
    } else { none }
    let after_effect = tail + if error.is_present() { 1u32 } else { 0u32 }
    let constraints = if after_effect < count && node(parsed, child(parsed, item, after_effect)).kind.is(NodeKind.Constraints) {
        present(child(parsed, item, after_effect))
    } else { none }
    let body_offset = after_effect + if constraints.is_present() { 1u32 } else { 0u32 }
    if count != body_offset + 1u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let body = child(parsed, item, body_offset)
    if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature) }
    let list = node(parsed, child(parsed, item, offset + 1u32 + extra))
    var receiver_access = if mutable_method { interfaces.Receiver.Mut }
        else if taking_method { interfaces.Receiver.Take }
        else { interfaces.Receiver.Read }
    let explicit = if inherent {
        if let present((annotation, access)) = try explicit_receiver(bytes, parsed, list, static_method || mutable_method || taking_method) {
            // A primitive annotation can never be Self, wrapped or not.
            if let success(_) = capture scalar_type(bytes, node(parsed, annotation)) {
                throw CheckError(CheckPhase.Signature, function_keyword_span(bytes, parsed, item), "explicit receiver must wrap Self")
            }
            receiver_access = access
            present(annotation)
        } else { none }
    } else { none }
    let method_receiver = if let present(nominal) = owner {
        if static_method { none }
        else { present(MethodReceiver(nominal, explicit, receiver_access)) }
    } else { none }
    let (identifier, parsed_result, parameters, locals) = try signature_syntax(bytes, parsed, item, offset, extra,
        method_receiver.is_present(), explicit.is_present())
    let result = if omitted_result { body } else { parsed_result }
    var defaulted = false
    for id in parameters.as_slice() {
        let parameter = node(parsed, id)
        let annotation = parameter_annotation(parsed, parameter)
        if parameter.children.end - parameter.children.begin > annotation + 1u32 {
            if annotation == 2u32 {
                throw unsupported_reason(node(parsed, child(parsed, parameter, annotation + 1u32)).span, CheckReason.UnsupportedFormatParameter)
            }
            defaulted = true
        } else if defaulted {
            throw CheckError(CheckPhase.Type, parameter.span, "required parameters cannot follow defaulted parameters")
        }
    }
    var region_binder: NodeId? = none
    let generics = if generic {
        let generics = node(parsed, child(parsed, item, offset + 1u32))
        let parameter = node(parsed, child(parsed, generics, 0u32))
        // Region-only binders (`<region a, region b>`) have nothing to specialize, so they take the
        // region-binder path; the first region is the binder, as for extension binders.
        var only_regions = generics.children.end > generics.children.begin
        var region_names = List<List<u8>>()
        for at in generics.children.begin..generics.children.end {
            let candidate = node(parsed, parsed.children[at as usize])
            var is_region = false
            if let present(token) = candidate.operation {
                let marker = parsed.tokens[token as usize].span
                if read bytes[marker.begin as usize..marker.end as usize] == b"region" { is_region = true }
            }
            if !is_region { only_regions = false; break }
            if candidate.children.end - candidate.children.begin != 1u32 { throw unsupported_reason(generics.span, CheckReason.UnsupportedFunctionRegionParameter) }
            let spelling = try name(bytes, parsed, node(parsed, child(parsed, candidate, 0u32)))
            for existing in region_names.as_slice() {
                if existing.as_slice() == spelling.as_slice() {
                    throw CheckError(CheckPhase.Name, candidate.span, "duplicate region parameter")
                }
            }
            region_names.push(take spelling)
        }
        if only_regions {
            region_binder = present(child(parsed, parameter, 0u32))
            none
        } else {
            for id in parameters.as_slice() {
                let parameter = node(parsed, id)
                let annotation = parameter_annotation(parsed, parameter)
                if annotation == 2u32 && const_function { throw unsupported_reason(parameter.span, CheckReason.UnsupportedFormatParameter) }
                try require_literal_default(bytes, parsed, parameter)
            }
            present(try generic_signature(mut store, bytes, parsed, generics, parameters, result, error, const_function, constraints))
        }
    } else { none }
    (take identifier, FunctionHeader(declaration.id, body, result, take parameters, visibility, hint, unsafe_call,
        tracking, none, take generics, error, method_receiver, region_binder, none, asynchronous, none), take locals)
}

internal fn constructor_header(read bytes: [u8], read parsed: Parsed, id: NodeId, has_parent: bool,
    product: ProductId): (FunctionHeader, Map<List<u8>, usize>) throws CheckError {
    let item = node(parsed, id)
    let first = node(parsed, child(parsed, item, 0u32))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    let offset = first.kind.is(NodeKind.Visibility) as u32
    if item.children.end - item.children.begin != offset + 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedConstructorSignature) }
    let (_, body, parameters, locals) = try signature_syntax(bytes, parsed, item, offset)
    if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedConstructorSignature) }
    if locals.contains_key(b"self".to_vec()) {
        throw CheckError(CheckPhase.Name, item.span, "a constructor parameter cannot shadow 'self'")
    }
    for parameter in parameters.as_slice() {
        let syntax = node(parsed, parameter)
        if syntax.children.end - syntax.children.begin < 2u32 {
            throw unsupported_reason(syntax.span, CheckReason.UnsupportedConstructorSignature)
        }
    }
    (FunctionHeader(id, body, body, take parameters, visibility, InlineHint.Default, false,
        false, none, none, none, none, none, present(product), false, none), take locals)
}

fn generic_annotation(mut store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): GenericType throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericAnnotation)
    }
    if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        return GenericType.Store(store.generic_param(index))
    }
    GenericType.Store(DataType.from_scalar(try scalar_type(bytes, annotation)).id())
}

internal fn generic_parameter(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode, read names: List<List<u8>>): usize? throws CheckError {
    let identifier = if annotation.kind.is(NodeKind.Name) { try name(bytes, parsed, annotation) }
        else if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
            try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        } else { return none }
    for index in 0usize..names.len() {
        if names[index].as_slice() == identifier.as_slice() { return present(index) }
    }
    none
}

internal fn contains_generic_parameter(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): bool throws CheckError {
    var pending = List<SyntaxNode>()
    pending.push(annotation)
    while let present(current) = pending.pop() {
        if (try generic_parameter(bytes, parsed, current, names)).is_present() { return true }
        for position in current.children.begin..current.children.end {
            pending.push(node(parsed, parsed.children[position as usize]))
        }
    }
    false
}

internal fn thin_pointer_access(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): PointerAccess throws CheckError {
    let operation = try operator_span(parsed, annotation)
    if read bytes[operation.begin as usize..operation.end as usize] == b"mut" { PointerAccess.Mut }
    else { PointerAccess.Read }
}

internal fn dependent_pointer(mut store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): GenericType? throws CheckError {
    if !annotation.kind.is(NodeKind.TypePointer) { return none }
    let pointee = node(parsed, child(parsed, annotation, 0u32))
    let present(slot) = try generic_parameter(bytes, parsed, pointee, names) else { return none }
    present(GenericType.Store(store.pointer_generic_param(try thin_pointer_access(bytes, parsed, annotation), slot)))
}

internal fn bare_signature(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read header: FunctionHeader): GenericSignature? throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var found = false
    var parameters = with_capacity<GenericType>(header.parameters.len())
    for id in header.parameters.as_slice() {
        let parameter = node(parsed, id)
        let offset = parameter_annotation(parsed, parameter)
        let annotation = node(parsed, child(parsed, parameter, offset))
        if annotation.kind.is(NodeKind.TypeName) &&
            (try atomic_scalar_field(sources, declarations, mounts, libraries, owner, annotation)).is_none(),
            let present(NominalType.Interface(bound)) = try annotation_nominal(sources, declarations,
                mounts, libraries, owner, annotation) {
            try declarations[bound.module_index].interfaces.require_bare(bound.index, annotation.span)
            if let present(default) = parameter_default(parsed, parameter) { throw unsupported_reason(node(parsed, default).span, CheckReason.UnsupportedBareInterfaceParameter) }
            let present(operation) = parameter.operation else { throw unsupported_reason(parameter.span, CheckReason.UnsupportedBareInterfaceParameter) }
            let span = parsed.tokens[operation as usize].span
            let mode = read bytes[span.begin as usize..span.end as usize]
            if mode != b"read" && mode != b"mut" && mode != b"take" { throw unsupported_reason(span, CheckReason.UnsupportedBareInterfaceParameter) }
            parameters.push(GenericType.ReadInterface(bound))
            found = true
            continue
        }
        parameters.push(GenericType.Store(nylon_types.store.records.TypeId.unit()))
    }
    if !found { return none }
    let item = node(parsed, header.declaration)
    if header.unsafe_call || header.c_symbol.is_present() { throw unsupported_reason(item.span, CheckReason.UnsupportedBareInterfaceFunction) }
    var takes = with_capacity<bool>(header.parameters.len())
    for index in 0usize..header.parameters.len() {
        let parameter = node(parsed, header.parameters[index])
        try require_literal_default(bytes, parsed, parameter)
        let mode = if let present(op) = parameter.operation {
            let sp = parsed.tokens[op as usize].span
            read bytes[sp.begin as usize..sp.end as usize]
        } else { b"" }
        if let GenericType.ReadInterface(_) = parameters[index] {} else {
            let offset = parameter_annotation(parsed, parameter)
            let ann = node(parsed, child(parsed, parameter, offset))
            if mode.is_empty(), let success(sc) = capture scalar_type(bytes, ann) {
                parameters[index] = GenericType.Store(DataType.from_scalar(sc).id())
            } else if mode == b"read" && byte_slice_annotation(bytes, parsed, ann) {
                parameters[index] = GenericType.Store(store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
            } else if mode == b"read" && ann.kind.is(NodeKind.TypeSlice) {
                if ann.children.end - ann.children.begin == 1u32,
                    let success(resolved_elem) = capture signature_type(store, sources, declarations, layouts, mounts, libraries,
                        owner, node(parsed, child(parsed, ann, 0u32)), true, false, false, true),
                    let present(se) = store.slice_element_from_data(resolved_elem) {
                    parameters[index] = GenericType.Store(store.find_backing_view(SliceBacking.Anonymous, se).or_panic().id())
                } else {
                    parameters[index] = GenericType.Store(store.byte_slice_pointer(PointerAccess.Read).id())
                }
            } else if mode == b"read" && ann.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, owner, ann) {
                parameters[index] = GenericType.Store(store.find_text_data(SliceBacking.Static).or_panic().id())
            } else {
                match capture signature_type(store, sources, declarations, layouts, mounts, libraries, owner, ann, true, false, mode == b"read", true) {
                    success(dt) if mode == b"mut" => {
                        if let present(place) = store.as_place(dt) {
                            parameters[index] = GenericType.Store(place.id())
                        } else if dt.scalar().is_present() {
                            parameters[index] = GenericType.Store(dt.id())
                        }
                    },
                    success(dt) if store.is_ordering(dt) || store.read_atomic_of(dt).is_present() ||
                        store.mutable_bytes_of(dt).is_present() || store.region_product_of(dt).is_present() ||
                        store.exclusive_byte_descriptor_of(dt).is_present() => {},
                    success(dt) if store.text_backing_of(dt).is_present() => {
                        if let present(SliceBacking.Anonymous | SliceBacking.Static) = store.text_backing_of(dt) {
                            parameters[index] = GenericType.Store(store.find_text_data(SliceBacking.Static).or_panic().id())
                        }
                    },
                    success(dt) if store.tracked_slice_of(dt).is_present() => {
                        if let present((SliceElement.Byte, sb)) = store.tracked_slice_of(dt), let SliceBacking.Anonymous | SliceBacking.Static = sb {
                            parameters[index] = GenericType.Store(store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
                        }
                    },
                    success(dt) if store.enumeration_place(dt).is_present() => {
                        if let present((id, PointerAccess.Read)) = store.enumeration_place(dt) {
                            parameters[index] = GenericType.Store(store.enumeration_data(id).id())
                        }
                    },
                    success(dt) if dt.scalar().is_present() || store.product_of(dt).is_present() ||
                        store.read_product_place(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
                        store.enumeration_of(dt).is_present() || store.optional_payload_of(dt).is_present() ||
                        store.is_pointer(dt.id()) => {
                        if mode == b"read", let present(p) = store.product_of(dt) {
                            parameters[index] = GenericType.Store(store.place(Pointee.Product(p), PointerAccess.Read).id())
                        } else {
                            parameters[index] = GenericType.Store(dt.id())
                        }
                    },
                    _ => {}
                }
            }
        }
        takes.push(read mode == b"take")
    }
    let result_node = node(parsed, header.result)
    let result = if result_node.kind.is(NodeKind.Block) { GenericType.Store(nylon_types.store.records.TypeId.unit()) }
        else {
            match capture signature_type(store, sources, declarations, layouts, mounts, libraries, owner, result_node, true, true, false, true) {
                success(dt) if store.product_of(dt).is_present() || store.read_product_place(dt).is_present() ||
                    store.read_byte_product_of(dt).is_present() || store.enumeration_of(dt).is_present() ||
                    store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                    store.byte_slice_pointer_of(dt).is_present() || store.is_pointer(dt.id()) => GenericType.Store(dt.id()),
                _ => GenericType.Store(nylon_types.store.records.TypeId.unit())
            }
        }
    let error = if let present(id) = header.error {
        let annotation = node(parsed, id)
        match capture signature_type(store, sources, declarations, layouts, mounts, libraries, owner, annotation, true, true, false, true) {
            success(dt) if store.product_of(dt).is_present() || store.enumeration_of(dt).is_present() || dt.scalar().is_present() => present(GenericType.Store(dt.id())),
            _ => present(GenericType.DeferredResult(id))
        }
    } else { none }
    present(GenericSignature(true, false, List<List<u8>>(), List<List<u8>>(), List<GenericBounds>(), Map<usize, super.super.ConstParameter>(), take parameters,
        take takes, result, error))
}

internal fn foreign_functions(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool,
    mut headers: List<FunctionHeader>, mut parameters: List<Map<List<u8>, usize>>,
    mut names: Map<List<u8>, usize>, read constant_names: Map<List<u8>, usize>,
    mut foreign_statics: List<(NodeId, List<u8>, bool, NodeId)>): Unit throws CheckError {
    let item = node(parsed, declaration.id)
    let first = node(parsed, child(parsed, item, declaration.offset))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    var offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
    let modifier = node(parsed, child(parsed, item, offset))
    let unsafe_block = modifier.kind.is(NodeKind.Modifier) &&
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"unsafe"
    if unsafe_block { offset += 1u32 }
    if item.children.end - item.children.begin != offset + 2u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedForeignDeclaration) }
    let abi = node(parsed, child(parsed, item, offset))
    let members = node(parsed, child(parsed, item, offset + 1u32))
    if let present(attribute) = naked_attribute(bytes, parsed, item, declaration.offset) {
        try check_naked(bytes, parsed, attribute, abi, members, unsafe_block)
    }
    if !abi.kind.is(NodeKind.Text) { throw unsupported_reason(item.span, CheckReason.UnsupportedForeignAbi) }
    let abi_text = read bytes[abi.span.begin as usize..abi.span.end as usize]
    if abi_text != b"\"C\"" && abi_text != b"\"C-unwind\"" {
        throw unsupported_reason(item.span, CheckReason.UnsupportedForeignAbi)
    }
    let unwind = abi_text == b"\"C-unwind\""
    if members.kind.is(NodeKind.Function) {
        let id = child(parsed, item, offset + 1u32)
        let (hint, tracking) = try function_attributes(bytes, parsed, item, declaration.offset)
        if tracking { throw tracking_requires_native(item.span) }
        let marker = node(parsed, child(parsed, members, 0u32))
        let unsafe_call = marker.kind.is(NodeKind.Modifier) &&
            read bytes[marker.span.begin as usize..marker.span.end as usize] == b"unsafe"
        let start = unsafe_call as u32
        let count = members.children.end - members.children.begin
        let generic = count > start + 1u32 && node(parsed, child(parsed, members, start + 1u32)).kind.is(NodeKind.GenericParameters)
        let extra = generic as u32
        let has_result = count == start + 4u32 + extra
        if !has_result && count != start + 3u32 + extra { throw unsupported_reason(members.span, CheckReason.UnsupportedForeignFunctionSignature) }
        let body = child(parsed, members, start + (if has_result { 3u32 } else { 2u32 }) + extra)
        if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported_reason(members.span, CheckReason.UnsupportedForeignFunctionSignature) }
        let formals = node(parsed, child(parsed, members, start + 1u32 + extra))
        var variadic_cursor: List<u8>? = none
        var variadic = false
        if formals.children.end != formals.children.begin {
            let last_param = node(parsed, parsed.children[(formals.children.end - 1u32) as usize])
            if last_param.kind.is(NodeKind.Parameter) && last_param.children.end - last_param.children.begin == 2u32 &&
                node(parsed, child(parsed, last_param, 1u32)).kind.is(NodeKind.TypeVariadic) {
                variadic = true
                variadic_cursor = present(try name(bytes, parsed, node(parsed, child(parsed, last_param, 0u32))))
            }
        }
        let (identifier, parsed_result, ids, locals) = try signature_syntax(bytes, parsed, members, start, extra, variadic: variadic)
        let result = if has_result { parsed_result } else { body }
        let name_span = node(parsed, child(parsed, members, start)).span
        let symbol = (try symbol_attribute(bytes, parsed, item, declaration.offset, false)).or(identifier.as_slice().to_vec())
        if !nylon_types.hosted_c_symbol(symbol.as_slice()) { throw unsupported_reason(name_span, CheckReason.UnsupportedForeignSymbol) }
        if conflicting_symbol(headers, symbol.as_slice(), true) {
            throw CheckError(CheckPhase.Signature, function_keyword_span(bytes, parsed, members), "conflicting external symbol")
        }
        for id in ids.as_slice() {
            let parameter = node(parsed, id)
            if parameter.operation.is_present() || parameter.children.end - parameter.children.begin != 2u32 {
                throw unsupported_reason(parameter.span, CheckReason.UnsupportedForeignParameter)
            }
        }
        var region_binder: NodeId? = none
        if generic {
            let generics = node(parsed, child(parsed, members, start + 1u32))
            let parameter = node(parsed, child(parsed, generics, 0u32))
            if generics.children.end - generics.children.begin != 1u32 { throw unsupported_reason(generics.span, CheckReason.UnsupportedForeignRegionParameter) }
            let present(token) = parameter.operation else { throw unsupported_reason(generics.span, CheckReason.UnsupportedForeignRegionParameter) }
            let marker = parsed.tokens[token as usize].span
            if read bytes[marker.begin as usize..marker.end as usize] != b"region" ||
                parameter.children.end - parameter.children.begin != 1u32 { throw unsupported_reason(generics.span, CheckReason.UnsupportedForeignRegionParameter) }
            region_binder = present(child(parsed, parameter, 0u32))
        }
        if constant_names.contains_key(identifier) { throw CheckError(CheckPhase.Name, members.span, "duplicate value") }
        if let present(previous) = names.insert(identifier.as_slice().to_vec(), headers.len()) {
            let first = node(parsed, headers[previous].declaration)
            throw CheckError(CheckPhase.Name, name_span, "duplicate function").with_related(present(first.span))
        }
        headers.push(FunctionHeader(declaration.id, body, result, take ids, visibility, hint, unsafe_block || unsafe_call,
            false, present(CSymbol(take symbol, variadic, unwind)), none, none, none, region_binder, none, false, take variadic_cursor))
        parameters.push(take locals)
        return
    }
    if first.kind.is(NodeKind.Visibility) || !members.kind.is(NodeKind.Members) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedForeignDeclaration)
    }
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if member.kind.is(NodeKind.Static) {
            var pos = 0u32
            let end = member.children.end - member.children.begin
            var ext_name: List<u8>? = none
            while pos < end {
                let attr = node(parsed, child(parsed, member, pos))
                if !attr.kind.is(NodeKind.Attribute) { break }
                let attr_name = node(parsed, child(parsed, attr, 0u32)).span
                let attr_spelling = read bytes[attr_name.begin as usize..attr_name.end as usize]
                if attr_spelling == b"link_name" && attr.children.end - attr.children.begin == 2u32 {
                    let arg = node(parsed, child(parsed, attr, 1u32))
                    if arg.kind.is(NodeKind.Text) && arg.span.end - arg.span.begin >= 2u32 {
                        ext_name = present(bytes[arg.span.begin as usize + 1usize..arg.span.end as usize - 1usize].to_vec())
                    }
                } else if attr_spelling != b"link" {
                    throw unsupported_reason(attr.span, CheckReason.UnsupportedForeignAttribute)
                }
                pos += 1u32
            }
            if pos >= end { throw unsupported_reason(member.span, CheckReason.UnsupportedForeignStatic) }
            let marker = node(parsed, child(parsed, member, pos))
            let _ = try item_visibility(bytes, parsed, marker, has_parent, member.span)
            var start = pos + (marker.kind.is(NodeKind.Visibility) as u32)
            let mut_node = node(parsed, child(parsed, member, start))
            let mutable_static = mut_node.kind.is(NodeKind.Modifier) &&
                read bytes[mut_node.span.begin as usize..mut_node.span.end as usize] == b"mut"
            if mutable_static { start += 1u32 }
            if end != start + 2u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedForeignStatic) }
            let name_node = node(parsed, child(parsed, member, start))
            let identifier = try name(bytes, parsed, name_node)
            if constant_names.contains_key(identifier) || names.contains_key(identifier) {
                throw CheckError(CheckPhase.Name, member.span, "duplicate value")
            }
            let sym_name = if let present(en) = ext_name.as_view() { en.as_slice().to_vec() } else { take identifier }
            let ann_id = child(parsed, member, start + 1u32)
            foreign_statics.push((id, take sym_name, mutable_static, ann_id))
            continue
        }
        if !member.kind.is(NodeKind.Function) { throw unsupported_reason(member.span, CheckReason.UnsupportedForeignMember) }
        var lead = 0u32
        for position in 0u32..member.children.end - member.children.begin {
            let attribute = node(parsed, child(parsed, member, position))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            lead += 1u32
            let identifier = node(parsed, child(parsed, attribute, 0u32)).span
            let spelling = read bytes[identifier.begin as usize..identifier.end as usize]
            if spelling == b"track_caller" {
                throw tracking_requires_native(attribute.span)
            }
            if spelling != b"link_name" && spelling != b"export_name" { throw unsupported_reason(attribute.span, CheckReason.UnsupportedForeignAttribute) }
        }
        let linked = try symbol_attribute(bytes, parsed, member, lead, true)
        let marker = node(parsed, child(parsed, member, lead))
        let visibility = try item_visibility(bytes, parsed, marker, has_parent, member.span)
        var start = lead + (marker.kind.is(NodeKind.Visibility) as u32)
        let modifier = node(parsed, child(parsed, member, start))
        let unsafe_call = modifier.kind.is(NodeKind.Modifier) &&
            read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"unsafe"
        if unsafe_call { start += 1u32 }
        if member.children.end - member.children.begin == start + 4u32 &&
            node(parsed, child(parsed, member, start + 3u32)).kind.is(NodeKind.TypeEffect) {
            throw CheckError(CheckPhase.Signature, function_keyword_span(bytes, parsed, member), "foreign ABI cannot carry a native typed failure")
        }
        if member.children.end - member.children.begin != start + 3u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedForeignFunctionSignature) }
        let formals = node(parsed, child(parsed, member, start + 1u32))
        let variadic = formals.children.end != formals.children.begin &&
            node(parsed, parsed.children[(formals.children.end - 1u32) as usize]).kind.is(NodeKind.TypeVariadic)
        let (identifier, result, ids, locals) = try signature_syntax(bytes, parsed, member, start, variadic: variadic)
        let name_span = node(parsed, child(parsed, member, start)).span
        let symbol = linked.or(identifier.as_slice().to_vec())
        if !nylon_types.hosted_c_symbol(symbol.as_slice()) { throw unsupported_reason(name_span, CheckReason.UnsupportedForeignSymbol) }
        for id in ids.as_slice() {
            let parameter = node(parsed, id)
            if parameter.operation.is_present() || parameter_annotation(parsed, parameter) != 1u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedForeignParameter) }
        }
        if constant_names.contains_key(identifier) { throw CheckError(CheckPhase.Name, member.span, "duplicate value") }
        if let present(previous) = names.insert(identifier.as_slice().to_vec(), headers.len()) {
            let first = node(parsed, headers[previous].declaration)
            throw CheckError(CheckPhase.Name, name_span, "duplicate function").with_related(present(first.span))
        }
        headers.push(FunctionHeader(id, id, result, take ids, visibility, InlineHint.Default, unsafe_block || unsafe_call,
            false, present(CSymbol(take symbol, variadic, unwind)), none, none, none, none, none, false, none))
        parameters.push(take locals)
    }
}

internal fn parameter_annotation(read parsed: Parsed, parameter: SyntaxNode): u32 {
    if parameter.children.end - parameter.children.begin >= 3u32 &&
        node(parsed, child(parsed, parameter, 1u32)).kind.is(NodeKind.Modifier) { 2u32 } else { 1u32 }
}

internal fn parameter_default(read parsed: Parsed, parameter: SyntaxNode): NodeId? {
    let offset = parameter_annotation(parsed, parameter) + 1u32
    if parameter.children.end - parameter.children.begin == offset + 1u32 {
        present(child(parsed, parameter, offset))
    } else { none }
}

fn require_literal_default(read bytes: [u8], read parsed: Parsed, parameter: SyntaxNode): Unit throws CheckError {
    let present(default) = parameter_default(parsed, parameter) else { return }
    let value = node(parsed, child(parsed, node(parsed, default), 0u32))
    if value.kind.is(NodeKind.Text) || value.kind.is(NodeKind.Integer) ||
        value.kind.is(NodeKind.Boolean) || value.kind.is(NodeKind.None) { return }
    if value.kind.is(NodeKind.Unary), node(parsed, child(parsed, value, 0u32)).kind.is(NodeKind.Integer) {
        let op = try operator_span(parsed, value)
        if read bytes[op.begin as usize..op.end as usize] == b"-" { return }
    }
    throw unsupported_reason(value.span, CheckReason.UnsupportedParameterDefault)
}

internal fn required_parameter_count(read parsed: Parsed, read parameters: List<NodeId>): usize {
    var count = parameters.len()
    while count > 0usize && parameter_default(parsed, node(parsed, parameters[count - 1usize])).is_present() {
        count -= 1usize
    }
    count
}

pub fn explicit_receiver(read bytes: [u8], read parsed: Parsed, parameters: SyntaxNode,
    implicit_modifier: bool): (NodeId, interfaces.Receiver)? throws CheckError {
    if parameters.children.begin == parameters.children.end { return none }
    let parameter = node(parsed, child(parsed, parameters, 0u32))
    if parameter.children.end - parameter.children.begin != 3u32 { return none }
    let marker = node(parsed, child(parsed, parameter, 0u32))
    if !marker.kind.is(NodeKind.Modifier) ||
        read bytes[marker.span.begin as usize..marker.span.end as usize] != b"receiver" { return none }
    if implicit_modifier { throw unsupported_reason(parameter.span, CheckReason.UnsupportedReceiverModifier) }
    let binding = node(parsed, child(parsed, parameter, 1u32)).span
    if read bytes[binding.begin as usize..binding.end as usize] != b"self" {
        throw CheckError(CheckPhase.Signature, receiver_pattern_end(parsed, parameter), "explicit receiver must be first and bind self")
    }
    let annotation = child(parsed, parameter, 2u32)
    let present(operation) = parameter.operation else { return present((annotation, interfaces.Receiver.Take)) }
    let access = parsed.tokens[operation as usize].span
    let spelling = read bytes[access.begin as usize..access.end as usize]
    let mode = if spelling == b"read" { interfaces.Receiver.Read }
        else if spelling == b"mut" { interfaces.Receiver.Mut }
        else if spelling == b"take" { interfaces.Receiver.Take }
        else { throw unsupported_reason(parameter.span, CheckReason.UnsupportedExplicitReceiverAccess) }
    present((annotation, mode))
}

// The seed's parser reports a misplaced explicit receiver at the token after its pattern.
fn receiver_pattern_end(read parsed: Parsed, parameter: SyntaxNode): Span {
    let binding = node(parsed, child(parsed, parameter, 1u32))
    for index in binding.tokens.end..parameter.tokens.end {
        let token = parsed.tokens[index as usize]
        if !token.kind.is(Kind.Space) && !token.kind.is(Kind.Comment) && !token.kind.is(Kind.Newline) { return token.span }
    }
    parameter.span
}

internal fn signature_syntax(read bytes: [u8], read parsed: Parsed, item: SyntaxNode,
    offset: u32, extra: u32 = 0u32, has_receiver: bool = false,
    explicit_receiver: bool = false, variadic: bool = false): (List<u8>, NodeId, List<NodeId>, Map<List<u8>, usize>) throws CheckError {
    let identifier = node(parsed, child(parsed, item, offset))
    let parameters = node(parsed, child(parsed, item, offset + 1u32 + extra))
    if !identifier.kind.is(NodeKind.Name) || !parameters.kind.is(NodeKind.Parameters) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionSignature)
    }
    var ids = List<NodeId>()
    var locals = Map<List<u8>, usize>()
    if has_receiver { let _ = locals.insert(b"self".to_vec(), 0usize) }
    let start = parameters.children.begin + if explicit_receiver { 1u32 } else { 0u32 }
    let end = parameters.children.end - (variadic as u32)
    for index in start..end {
        let id = parsed.children[index as usize]
        let parameter = node(parsed, id)
        let count = parameter.children.end - parameter.children.begin
        if count == 3u32 {
            let marker = node(parsed, child(parsed, parameter, 0u32))
            if marker.kind.is(NodeKind.Modifier) && read bytes[marker.span.begin as usize..marker.span.end as usize] == b"receiver" {
                throw CheckError(CheckPhase.Signature, receiver_pattern_end(parsed, parameter), "explicit receiver must be first and bind self")
            }
        }
        let annotation = parameter_annotation(parsed, parameter)
        if !parameter.kind.is(NodeKind.Parameter) || (count != annotation + 1u32 &&
            (count != annotation + 2u32 || !node(parsed, child(parsed, parameter, annotation + 1u32)).kind.is(NodeKind.DefaultValue))) {
            throw unsupported_reason(parameter.span, CheckReason.UnsupportedFunctionParameter)
        }
        if annotation == 2u32 && parameter.operation.is_present() {
            throw CheckError(CheckPhase.Type, parameter.span, "format parameters select their own read access")
        }
        let binding = node(parsed, child(parsed, parameter, 0))
        if !binding.kind.is(NodeKind.Name) { throw unsupported_reason(binding.span, CheckReason.UnsupportedParameterBinding) }
        let spelling = try name(bytes, parsed, binding)
        if let present(previous) = locals.insert(take spelling, ids.len() + (has_receiver as usize)) {
            let duplicate = CheckError(CheckPhase.Name, binding.span, "duplicate parameter")
            if has_receiver && previous == 0usize { throw duplicate }
            let first = node(parsed, ids[previous - (has_receiver as usize)])
            throw duplicate.with_related(present(first.span))
        }
        ids.push(id)
    }
    (try name(bytes, parsed, identifier), child(parsed, item, offset + 2u32 + extra), take ids, take locals)
}

internal fn literal_array_count(read bytes: [u8], extent: SyntaxNode): usize throws CheckError {
    if !extent.kind.is(NodeKind.Integer) { throw unsupported_reason(extent.span, CheckReason.UnsupportedArrayExtent) }
    let (_, count) = try integer(read bytes[extent.span.begin as usize..extent.span.end as usize], extent.span)
    if count > usize.MAX as u128 { throw CheckError(CheckPhase.Type, extent.span, "array size exceeds target address space", CheckReason.ArraySize) }
    count as usize
}

internal fn const_array_count<region r>(read context: Context<region r>, module_index: usize, extent: SyntaxNode): usize throws CheckError {
    var visiting = Set<(usize, usize)>()
    try const_array_count_guarded(context, module_index, extent, mut visiting, extent.span, 0usize)
}

fn const_array_count_guarded<region r>(read context: Context<region r>, module_index: usize, extent: SyntaxNode,
    mut visiting: Set<(usize, usize)>, use_span: Span, depth: usize): usize throws CheckError {
    if depth >= 128usize {
        throw CheckError(CheckPhase.Limit, use_span, "array length evaluation depth limit exceeded")
    }
    let source = source_file(context.sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var item = extent
    while item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.DefaultValue) { item = node(parsed, child(parsed, item, 0u32)) }
    if item.kind.is(NodeKind.Integer) { return try literal_array_count(bytes, item) }
    if item.kind.is(NodeKind.Binary) && item.children.end - item.children.begin == 2u32 {
        let left_node = node(parsed, child(parsed, item, 0u32))
        let right_node = node(parsed, child(parsed, item, 1u32))
        if left_node.kind.is(NodeKind.Integer) && right_node.kind.is(NodeKind.Integer) {
            let (lsuf, lv) = try integer(read bytes[left_node.span.begin as usize..left_node.span.end as usize], left_node.span)
            let (rsuf, rv) = try integer(read bytes[right_node.span.begin as usize..right_node.span.end as usize], right_node.span)
            if lsuf.is_none() && rsuf.is_none() && lv <= i32.MAX as u128 && rv <= i32.MAX as u128 {
                let op_span = try operator_span(parsed, item)
                let op = read bytes[op_span.begin as usize..op_span.end as usize]
                let a = lv as i32
                let b = rv as i32
                let computed: i32? = if op == b"+" { a.checked_add(b) }
                    else if op == b"-" { a.checked_sub(b) }
                    else if op == b"*" { a.checked_mul(b) }
                    else { none }
                if op == b"+" || op == b"-" || op == b"*" {
                    let present(val) = computed else {
                        throw CheckError(CheckPhase.Type, item.span, "required integer constant overflows")
                    }
                    if val >= 0i32 { return val as usize }
                }
            }
        }
    }
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, item)
        if module_index == context.owner.module_index && !context.type_arguments.is_empty() {
            let origin = context.declarations[module_index].parameter_owners[context.owner.index]
            if let present(signature) = context.declarations[module_index].function_headers[origin].generics.as_view() {
                for slot in 0usize..signature.names.len() {
                    if signature.names[slot] == spelling && slot < context.type_arguments.len(),
                        let GenericArgument.Constant(scalar, count) = context.type_arguments[slot] {
                        if scalar.integer_width() == 0u32 {
                            throw CheckError(CheckPhase.Type, item.span, "array length must have an integer type")
                        }
                        if (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) ||
                            count > usize.MAX as u128 {
                            throw CheckError(CheckPhase.Type, item.span, "array size exceeds target address space", CheckReason.ArraySize)
                        }
                        return count as usize
                    }
                }
            }
        }
        let decls = read context.declarations[module_index]
        let cidx = if let present(i) = decls.constant_names.get(spelling) { present(*i) }
            else if let present(imp) = decls.imports.get(spelling) { imp.constant }
            else { none }
        let present(index) = cidx else {
            throw CheckError(CheckPhase.Type, item.span, "array length must be a constant integer")
        }
        let c = context.constants[index]
        let report_span = if visiting.is_empty() { item.span } else { use_span }
        if !visiting.insert((c.module_index, index)) {
            throw CheckError(CheckPhase.Constant, report_span, "cycle in constant evaluation")
        }
        let cs = source_file(context.sources, c.module_index)
        let outcome = capture const_array_count_guarded(context, c.module_index, node(cs.syntax, c.initializer), mut visiting, report_span, depth + 1usize)
        let _ = visiting.remove((c.module_index, index))
        return match outcome {
            success(n) => n,
            failure(err) => {
                if let CheckPhase.Feature = err.phase, c.module_index == context.owner.module_index {
                    let evaluated = try super.constants.eval_nodes.scalar_expression(context, c.initializer, Scalar.Usize)
                    if evaluated > usize.MAX as u128 {
                        throw CheckError(CheckPhase.Limit, item.span, "array size exceeds target address space", CheckReason.ArraySize)
                    }
                    evaluated as usize
                } else { throw err }
            }
        }
    }
    if item.kind.is(NodeKind.Field) {
        let base_node = node(parsed, child(parsed, item, 0u32))
        let member_node = node(parsed, child(parsed, item, 1u32))
        let member_sp = try name(bytes, parsed, member_node)
        var cidx: usize? = none
        if base_node.kind.is(NodeKind.Name) {
            let bsp = try name(bytes, parsed, base_node)
            if let present(scalar) = super.super.primitive_scalar(bsp.as_slice()) {
                cidx = try super.super.resolution.name_lookup.inherent_constant_lookup(context, InherentOwner.Scalar(scalar), member_sp, item.span)
            }
        }
        if cidx.is_none() && base_node.kind.is(NodeKind.GenericApply) {
            let gbase = node(parsed, child(parsed, base_node, 0u32))
            if gbase.kind.is(NodeKind.Name) {
                let osp = try name(bytes, parsed, gbase)
                if let present(nom) = try super.super.resolution.name_lookup.visible_nominal(context, module_index, osp, gbase.span) {
                    let owner_opt: InherentOwner? = match nom {
                        NominalType.Product(p) => present(InherentOwner.Product(p)),
                        NominalType.Enumeration(e) => present(InherentOwner.Enumeration(e)),
                        NominalType.Text => present(InherentOwner.Text),
                        _ => none
                    }
                    if let present(owner) = owner_opt {
                        cidx = try super.super.resolution.name_lookup.inherent_constant_lookup(context, owner, member_sp, item.span)
                    }
                }
            }
        }
        if cidx.is_none() && base_node.kind.is(NodeKind.Field) {
            let inner_base = node(parsed, child(parsed, base_node, 0u32))
            let inner_member = node(parsed, child(parsed, base_node, 1u32))
            let inner_sp = try name(bytes, parsed, inner_member)
            var inner_cidx: usize? = none
            if inner_base.kind.is(NodeKind.Name) {
                let osp = try name(bytes, parsed, inner_base)
                if let present(nom) = try super.super.resolution.name_lookup.visible_nominal(context, module_index, osp, inner_base.span) {
                    let owner_opt: InherentOwner? = match nom {
                        NominalType.Product(p) => present(InherentOwner.Product(p)),
                        NominalType.Enumeration(e) => present(InherentOwner.Enumeration(e)),
                        NominalType.Text => present(InherentOwner.Text),
                        _ => none
                    }
                    if let present(owner) = owner_opt {
                        inner_cidx = try super.super.resolution.name_lookup.inherent_constant_lookup(context, owner, inner_sp, base_node.span)
                    }
                }
            }
            if let present(ic) = inner_cidx {
                let c = context.constants[ic]
                let cs = source_file(context.sources, c.module_index)
                let cparsed = read cs.syntax
                let cinit = node(cparsed, c.initializer)
                if cinit.kind.is(NodeKind.Call) {
                    let callee = node(cparsed, child(cparsed, cinit, 0u32))
                    let args = node(cparsed, child(cparsed, cinit, 1u32))
                    if callee.kind.is(NodeKind.Name) {
                        let psp = try name(cs.bytes.as_slice(), cparsed, callee)
                        if let present(NominalType.Product(pid)) = try super.super.resolution.name_lookup.visible_nominal(context, c.module_index, psp, callee.span) {
                            let pfields = read context.layouts[pid.module_index][pid.index].fields
                            for fi in 0usize..pfields.len() {
                                if pfields[fi].name.as_slice() == member_sp.as_slice() && fi < (args.children.end - args.children.begin) as usize {
                                    let report_span = if visiting.is_empty() { item.span } else { use_span }
                                    if !visiting.insert((c.module_index, ic)) {
                                        throw CheckError(CheckPhase.Constant, report_span, "cycle in constant evaluation")
                                    }
                                    let outcome = capture const_array_count_guarded(context, c.module_index, node(cparsed, child(cparsed, args, fi as u32)), mut visiting, report_span, depth + 1usize)
                                    let _ = visiting.remove((c.module_index, ic))
                                    return match outcome {
                                        success(n) => n,
                                        failure(err) => { throw err }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if cidx.is_none() {
            var components = List<SyntaxNode>()
            var head = base_node
            var path_ok = true
            while head.kind.is(NodeKind.Field) {
                components.push(node(parsed, child(parsed, head, 1u32)))
                head = node(parsed, child(parsed, head, 0u32))
            }
            if !head.kind.is(NodeKind.Name) { path_ok = false }
            if path_ok {
                components.push(head)
                components.reverse()
                if let success(scope) = capture super.super.resolution.name_lookup.module_path_target(context, components.as_slice(), base_node.span) {
                    cidx = try super.super.resolution.name_lookup.constant_target(context, scope, member_sp, item.span)
                }
                if cidx.is_none() {
                    let (tscope, owner_node) = if components.len() > 1usize {
                        let prefix_end = components.len() - 1usize
                        let success(m) = capture super.super.resolution.name_lookup.module_path_target(context, read components.as_slice()[0usize..prefix_end], base_node.span) else {
                            throw unsupported_reason(item.span, CheckReason.UnsupportedArrayLengthExpression)
                        }
                        (m, components[prefix_end])
                    } else { (module_index, components[0usize]) }
                    let osp = try name(bytes, parsed, owner_node)
                    if let present(nom) = try super.super.resolution.name_lookup.visible_nominal(context, tscope, osp, owner_node.span) {
                        let owner_opt: InherentOwner? = match nom {
                            NominalType.Product(p) => present(InherentOwner.Product(p)),
                            NominalType.Enumeration(e) => present(InherentOwner.Enumeration(e)),
                            NominalType.Text => present(InherentOwner.Text),
                            _ => none
                        }
                        if let present(owner) = owner_opt {
                            cidx = try super.super.resolution.name_lookup.inherent_constant_lookup(context, owner, member_sp, item.span)
                        }
                    }
                }
            }
        }
        if let present(index) = cidx {
            let c = context.constants[index]
            if let super.super.ConstantType.Scalar(_) = c.ty {} else {
                throw CheckError(CheckPhase.Constant, item.span, "required integer expression needs a scalar associated constant")
            }
            let report_span = if visiting.is_empty() { item.span } else { use_span }
            if !visiting.insert((c.module_index, index)) {
                throw CheckError(CheckPhase.Constant, report_span, "cycle in constant evaluation")
            }
            let cs = source_file(context.sources, c.module_index)
            let outcome = capture const_array_count_guarded(context, c.module_index, node(cs.syntax, c.initializer), mut visiting, report_span, depth + 1usize)
            let _ = visiting.remove((c.module_index, index))
            return match outcome {
                success(n) => n,
                failure(err) => { throw err }
            }
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedArrayLengthExpression)
    }
    if item.kind.is(NodeKind.Binary) && item.children.end - item.children.begin == 2u32 {
        let op = try operator_span(parsed, item)
        let sp = read bytes[op.begin as usize..op.end as usize]
        if sp == b"+" || sp == b"-" || sp == b"*" || sp == b"/" || sp == b"%" ||
            sp == b"<<" || sp == b">>" || sp == b"&" || sp == b"|" || sp == b"^" {
            let left = try const_array_count_guarded(context, module_index, node(parsed, child(parsed, item, 0u32)), mut visiting, use_span, depth + 1usize)
            let right = try const_array_count_guarded(context, module_index, node(parsed, child(parsed, item, 1u32)), mut visiting, use_span, depth + 1usize)
            let result = try super.constants.arithmetic.binary(sp, Scalar.Usize, Scalar.Usize, left as u128, right as u128, item.span)
            if result > usize.MAX as u128 {
                throw CheckError(CheckPhase.Limit, item.span, "array size exceeds target address space", CheckReason.ArraySize)
            }
            return result as usize
        }
    }
    throw unsupported_reason(item.span, CheckReason.UnsupportedArrayLengthExpression)
}

internal fn array_annotation_bytes(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): u64 throws CheckError {
    let elem = node(parsed, child(parsed, annotation, 0u32))
    let count = try literal_array_count(bytes, node(parsed, child(parsed, annotation, 1u32)))
    let elem_size: u64 = if elem.kind.is(NodeKind.TypeArray) {
        try array_annotation_bytes(bytes, parsed, elem)
    } else {
        let sc = try scalar_type(bytes, elem)
        sc.hosted_layout().size
    }
    let count_u64 = count as u64
    let max_bytes = 0x7fff_ffff_ffff_ffffu64
    if elem_size > 0u64 && count_u64 > max_bytes / elem_size {
        throw CheckError(CheckPhase.Limit, annotation.span, "array size exceeds target address space", CheckReason.ArraySize)
    }
    elem_size * count_u64
}

internal fn scalar_array_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): nylon_types.ScalarArray throws CheckError {
    let elem = node(parsed, child(parsed, annotation, 0u32))
    if elem.kind.is(NodeKind.TypeArray) {
        let _ = try array_annotation_bytes(bytes, parsed, annotation)
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedNestedScalarArray)
    }
    let element = try scalar_type(bytes, elem)
    let count = try literal_array_count(bytes, node(parsed, child(parsed, annotation, 1u32)))
    let array = nylon_types.ScalarArray(element, count)
    if array.hosted_layout().is_none() {
        throw CheckError(CheckPhase.Limit, annotation.span, "array size exceeds target address space", CheckReason.ArraySize)
    }
    array
}
