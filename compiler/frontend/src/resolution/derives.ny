import alloc.hash_map.Set
import alloc.string.{ String, from_utf8_lossy }
import alloc.vec.List
import core.text.Text
import nylon_foundation.Span
import nylon_syntax.{ Kind, NodeKind, Parsed, SyntaxNode, Token }
import nylon_syntax.macros.{ Edit, GeneratedText, generated_edit }
import super.super.{ ActiveItem, CheckError, CheckPhase, SourceFile, child, node }

copy enum Derive { Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default }

extend Derive {
    fn path(): read Text from static {
        match self {
            Derive.Clone => "core.clone.Clone",
            Derive.Copy => "core.marker.Copy",
            Derive.Debug => "core.fmt.Debug",
            Derive.PartialEq => "core.cmp.PartialEq",
            Derive.Eq => "core.cmp.Eq",
            Derive.PartialOrd => "core.cmp.PartialOrd",
            Derive.Ord => "core.cmp.Ord",
            Derive.Hash => "core.hash.Hash",
            Derive.Default => "core.default.Default"
        }
    }
}

fn token_text(read source: SourceFile, span: Span): read [u8] from source {
    read source.bytes.as_slice()[span.begin as usize..span.end as usize]
}

fn next_token(read parsed: Parsed, mut position: u32, end: u32): Token? {
    while position < end {
        let token = parsed.tokens[position as usize]
        position += 1u32
        if !token.kind.is(Kind.Space) && !token.kind.is(Kind.Newline) && !token.kind.is(Kind.Comment) {
            return present(token)
        }
    }
    none
}

copy type Request { derive: Derive; span: Span }

fn requests(read source: SourceFile, attribute: SyntaxNode, mut seen: Set<u32>,
    mut detail: String): List<Request> throws CheckError {
    let parsed = read source.syntax
    let count = attribute.children.end - attribute.children.begin
    if count < 2u32 {
        throw CheckError(CheckPhase.Attribute, attribute.span, "derive requires a parenthesized list of interfaces")
    }
    let tree = node(parsed, child(parsed, attribute, count - 1u32))
    if !tree.kind.is(NodeKind.TokenTree) {
        throw CheckError(CheckPhase.Attribute, attribute.span, "derive requires a parenthesized list of interfaces")
    }
    var position = tree.tokens.begin + 1u32
    let end = tree.tokens.end - 1u32
    var result = List<Request>()
    var current = next_token(parsed, mut position, end)
    while let present(first) = current {
        var part = first
        var path = List<u8>()
        loop {
            if !part.kind.is(Kind.Word) {
                throw CheckError(CheckPhase.Attribute, part.span, "expected an interface name in derive(...)")
            }
            path.extend_from_slice(token_text(source, part.span))
            current = next_token(parsed, mut position, end)
            if let present(dot) = current, token_text(source, dot.span) == b"." {
                path.push(b'.')
                let present(next) = next_token(parsed, mut position, end) else {
                    throw CheckError(CheckPhase.Attribute, dot.span, "expected an interface name in derive(...)")
                }
                part = next
            } else { break }
        }
        let span = Span(first.span.source, first.span.begin, part.span.end)
        let spelling = token_text(source, part.span)
        let derive = if spelling == b"Clone" { present(Derive.Clone) }
            else if spelling == b"Copy" { present(Derive.Copy) }
            else if spelling == b"Debug" { present(Derive.Debug) }
            else if spelling == b"PartialEq" { present(Derive.PartialEq) }
            else if spelling == b"Eq" { present(Derive.Eq) }
            else if spelling == b"PartialOrd" { present(Derive.PartialOrd) }
            else if spelling == b"Ord" { present(Derive.Ord) }
            else if spelling == b"Hash" { present(Derive.Hash) }
            else if spelling == b"Default" { present(Derive.Default) }
            else { none }
        if let present(trait_kind) = derive,
            (path.as_slice() == spelling || path.as_slice() == trait_kind.path().as_bytes()) {
            if !seen.insert(trait_kind as u32) {
                detail.push_str("'")
                detail.push_str(from_utf8_lossy(spelling).as_text())
                detail.push_str("' is already derived on this type")
                throw CheckError(CheckPhase.Attribute, span, "")
            }
            result.push(Request(trait_kind, span))
        } else {
            detail.push_str("unknown derive '")
            detail.push_str(from_utf8_lossy(path.as_slice()).as_text())
            detail.push_str("'; derivable interfaces are Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash and Default")
            throw CheckError(CheckPhase.Attribute, span, "")
        }
        if let present(separator) = current {
            if token_text(source, separator.span) != b"," {
                throw CheckError(CheckPhase.Attribute, separator.span, "expected ',' between derive names")
            }
            current = next_token(parsed, mut position, end)
        }
    }
    if result.is_empty() {
        throw CheckError(CheckPhase.Attribute, attribute.span, "derive requires a parenthesized list of interfaces")
    }
    result
}

copy type Field { spelling: Span; annotation: SyntaxNode; span: Span }
type Shape { spelling: Span; fields: List<Field>; positional: bool }

fn named_fields(read parsed: Parsed, members: SyntaxNode): List<Field> {
    var fields = List<Field>()
    for position in members.children.begin..members.children.end {
        let field = node(parsed, parsed.children[position as usize])
        if !field.kind.is(NodeKind.FieldDeclaration) { continue }
        let count = field.children.end - field.children.begin
        let spelling = node(parsed, child(parsed, field, count - 2u32)).span
        let annotation = node(parsed, child(parsed, field, count - 1u32))
        fields.push(Field(spelling, annotation, field.span))
    }
    fields
}

fn shapes(read parsed: Parsed, item: SyntaxNode, spelling: Span): List<Shape> {
    var result = List<Shape>()
    if item.kind.is(NodeKind.Product) {
        let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
        result.push(Shape(spelling, named_fields(parsed, members), false))
        return result
    }
    for position in item.children.begin..item.children.end {
        let variant = node(parsed, parsed.children[position as usize])
        if !variant.kind.is(NodeKind.VariantDeclaration) { continue }
        var variant_name = variant.span
        var fields = List<Field>()
        var positional = false
        for index in variant.children.begin..variant.children.end {
            let part = node(parsed, parsed.children[index as usize])
            if part.kind.is(NodeKind.Name) { variant_name = part.span }
            else if part.kind.is(NodeKind.Members) { fields = named_fields(parsed, part) }
            else if !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.DefaultValue) {
                positional = true
                fields.push(Field(part.span, part, part.span))
            }
        }
        result.push(Shape(variant_name, take fields, positional))
    }
    result
}

fn push_number(mut bytes: List<u8>, value: usize): Unit {
    if value >= 10usize { push_number(mut bytes, value / 10usize) }
    bytes.push(b'0' + (value % 10usize) as u8)
}

type Generator<region r> {
    source: read SourceFile from r
    product: Span
    enumeration: bool
    generics: SyntaxNode?
    constraints: SyntaxNode?
    bytes: List<u8>
    mapped: List<GeneratedText>
}

fn marker_bound(read source: SourceFile, span: Span): bool {
    let spelling = token_text(source, span)
    spelling == b"Sized" || spelling == b"unsized" || spelling == b"Static" || spelling == b"Copy" ||
        spelling == b"Transferable" || spelling == b"Shareable" || spelling == b"Thin" ||
        spelling == b"Unpin" || spelling == b"Freeze" || spelling == b"core.marker.Sized" ||
        spelling == b"core.marker.Copy" || spelling == b"core.marker.Transferable" ||
        spelling == b"core.marker.Shareable" || spelling == b"core.marker.Unpin" ||
        spelling == b"core.marker.Freeze"
}

fn field_contract_annotation(read parsed: Parsed, annotation: SyntaxNode): bool {
    if annotation.kind.is(NodeKind.TypeName) { return true }
    if !annotation.kind.is(NodeKind.TypeApply) || annotation.children.end - annotation.children.begin != 2u32 { return false }
    let head = node(parsed, child(parsed, annotation, 0u32))
    head.kind.is(NodeKind.TypeName)
}

fn field_constraint_contract(read source: SourceFile, constraints: SyntaxNode?, read base: [u8], read member: [u8]): Span? {
    let present(clauses) = constraints else { return none }
    let parsed = read source.syntax
    var found: Span? = none
    for position in clauses.children.begin..clauses.children.end {
        let clause = node(parsed, parsed.children[position as usize])
        if !clause.kind.is(NodeKind.Constraint) || clause.children.end - clause.children.begin < 2u32 { continue }
        let subject = node(parsed, child(parsed, clause, 0u32))
        if !subject.kind.is(NodeKind.TypeProjection) || subject.children.end - subject.children.begin != 3u32 { continue }
        let subject_base = node(parsed, child(parsed, subject, 0u32))
        if !subject_base.kind.is(NodeKind.TypeName) || subject_base.children.end - subject_base.children.begin != 1u32 { continue }
        let subject_id = node(parsed, child(parsed, subject_base, 0u32))
        let present(subject_name) = parsed.tokens[subject_id.tokens.begin as usize].identifier(source.bytes.as_slice()) else { continue }
        if subject_name.as_slice() != base { continue }
        let subject_member = node(parsed, child(parsed, subject, 2u32))
        let present(subject_spelling) = parsed.tokens[subject_member.tokens.begin as usize].identifier(source.bytes.as_slice()) else { continue }
        if subject_spelling.as_slice() != member { continue }
        let contract = node(parsed, child(parsed, subject, 1u32))
        if !field_contract_annotation(parsed, contract) { continue }
        if let present(previous) = found, token_text(source, previous) != token_text(source, contract.span) { return none }
        found = present(contract.span)
    }
    found
}

fn field_projection_contract(read source: SourceFile, generics: SyntaxNode?, constraints: SyntaxNode?, annotation: SyntaxNode): Span? {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let member = node(parsed, child(parsed, annotation, 1u32))
    let present(spelling) = parsed.tokens[base.tokens.begin as usize].identifier(source.bytes.as_slice()) else { return none }
    let present(member_name) = parsed.tokens[member.tokens.begin as usize].identifier(source.bytes.as_slice()) else { return none }
    if let present(contract) = field_constraint_contract(source, constraints, spelling.as_slice(), member_name.as_slice()) {
        return present(contract)
    }
    let present(parameters) = generics else { return none }
    for position in parameters.children.begin..parameters.children.end {
        let parameter = node(parsed, parsed.children[position as usize])
        if parameter.operation.is_present() || parameter.children.end - parameter.children.begin < 2u32 { continue }
        let id = node(parsed, child(parsed, parameter, 0u32))
        let present(name) = parsed.tokens[id.tokens.begin as usize].identifier(source.bytes.as_slice()) else { continue }
        if spelling != name { continue }
        let bounds = node(parsed, child(parsed, parameter, 1u32))
        if !bounds.kind.is(NodeKind.Bounds) { return none }
        var found: Span? = none
        for index in bounds.children.begin..bounds.children.end {
            let bound = node(parsed, parsed.children[index as usize])
            if bound.kind.is(NodeKind.TypeName) && marker_bound(source, bound.span) { continue }
            if !field_contract_annotation(parsed, bound) { return none }
            if found.is_present() { return none }
            found = present(bound.span)
        }
        return found
    }
    none
}

extend<region r> Generator<region r> {
    mut fn put(read bytes: [u8]): Unit { self.bytes.extend_from_slice(bytes) }
    mut fn source_text(span: Span): Unit { self.put(token_text(self.source, span)) }

    mut fn map_field(begin: usize, span: Span): Unit {
        self.mapped.push(GeneratedText(begin, self.bytes.len(), span))
    }

    mut fn constructor(read shape: Shape): Unit {
        self.source_text(self.product)
        if self.enumeration { self.put(b"."); self.source_text(shape.spelling) }
    }

    mut fn access(read shape: Shape, field: Field, i: usize, left: bool): Unit {
        if self.enumeration {
            if left { self.put(b"__l") } else { self.put(b"__r") }
            push_number(mut self.bytes, i)
        } else {
            if left { self.put(b"self.") } else { self.put(b"other.") }
            self.source_text(field.spelling)
        }
    }

    mut fn pattern(read shape: Shape, left: bool, index_only: bool): Unit {
        self.constructor(shape)
        if shape.fields.is_empty() { return }
        if index_only && !shape.positional { self.put(b" { .. }"); return }
        if shape.positional { self.put(b"(") } else { self.put(b" { ") }
        for i in 0usize..shape.fields.len() {
            if i != 0usize { self.put(b", ") }
            if !shape.positional {
                self.source_text(shape.fields[i].spelling)
                self.put(b": ")
            }
            if index_only { self.put(b"_") }
            else { self.access(shape, shape.fields[i], i, left) }
        }
        if shape.positional { self.put(b")") } else { self.put(b" }") }
    }

    mut fn field_type(annotation: SyntaxNode): Unit {
        let parsed = read self.source.syntax
        if let present(bound) = field_projection_contract(self.source, self.generics, self.constraints, annotation) {
            let base = node(parsed, child(parsed, annotation, 0u32))
            let member = node(parsed, child(parsed, annotation, 1u32))
            self.source_text(base.span)
            self.put(b".(")
            self.source_text(bound)
            self.put(b").")
            self.source_text(member.span)
            return
        }
        var position = annotation.span.begin
        // Preserve wrappers and their syntax while qualifying projections in nested field types.
        for index in annotation.children.begin..annotation.children.end {
            if annotation.kind.is(NodeKind.TypeName) { break }
            // The qualifier in an explicit projection is an interface, not a field type.
            if annotation.kind.is(NodeKind.TypeProjection) && index == annotation.children.begin + 1u32 { continue }
            let part = node(parsed, parsed.children[index as usize])
            if part.span.begin < position || part.span.end > annotation.span.end { continue }
            self.source_text(Span(annotation.span.source, position, part.span.begin))
            self.field_type(part)
            position = part.span.end
        }
        self.source_text(Span(annotation.span.source, position, annotation.span.end))
    }

    mut fn call(read shape: Shape, i: usize, trait_kind: Derive): Unit {
        let field = shape.fields[i]
        let begin = self.bytes.len()
        // An unqualified field projection needs a type-position qualifier in the generated call.
        let group = field_projection_contract(self.source, self.generics, self.constraints, field.annotation).is_present() ||
            (!field.annotation.kind.is(NodeKind.TypeName) &&
            !field.annotation.kind.is(NodeKind.TypeApply) && !field.annotation.kind.is(NodeKind.TypeArray) &&
            !field.annotation.kind.is(NodeKind.TypeSlice) && !field.annotation.kind.is(NodeKind.TypeTuple) &&
            !field.annotation.kind.is(NodeKind.TypeGroup))
        if group { self.put(b"(") }
        self.field_type(field.annotation)
        if group { self.put(b")") }
        self.put(b".(")
        self.put(trait_kind.path().as_bytes())
        if trait_kind as u32 == Derive.PartialEq as u32 || trait_kind as u32 == Derive.PartialOrd as u32 {
            self.put(b"<"); self.field_type(field.annotation); self.put(b">")
        }
        match trait_kind {
            Derive.Clone => self.put(b").clone("), Derive.Default => self.put(b").default("), Derive.Debug => self.put(b").fmt("),
            Derive.Hash => self.put(b").hash("), Derive.PartialEq => self.put(b").eq("), Derive.PartialOrd => self.put(b").partial_cmp("),
            _ => self.put(b").cmp(")
        }
        if trait_kind as u32 != Derive.Default as u32 { self.access(shape, field, i, true) }
        match trait_kind {
            Derive.PartialEq | Derive.PartialOrd | Derive.Ord => {
                self.put(b", read "); self.access(shape, field, i, false)
            },
            Derive.Debug => { self.put(b", mut f") },
            Derive.Hash => { self.put(b", mut state") },
            _ => {}
        }
        self.put(b")")
        self.map_field(begin, field.span)
    }

    mut fn construct(read shape: Shape, trait_kind: Derive): Unit {
        self.constructor(shape)
        if self.enumeration && shape.fields.is_empty() { return }
        self.put(b"(")
        for i in 0usize..shape.fields.len() {
            if i != 0usize { self.put(b", ") }
            self.call(shape, i, trait_kind)
        }
        self.put(b")")
    }

    mut fn ordering_equal(partial: bool): Unit {
        if partial { self.put(b"present(") }
        self.put(b"core.cmp.Ordering.Equal")
        if partial { self.put(b")") }
    }

    mut fn compare(read shape: Shape, trait_kind: Derive): Unit {
        let equality = trait_kind as u32 == Derive.PartialEq as u32
        let partial = trait_kind as u32 == Derive.PartialOrd as u32
        if shape.fields.is_empty() {
            if equality { self.put(b"true") } else { self.ordering_equal(partial) }
        }
        for i in 0usize..shape.fields.len() {
            if equality && i != 0usize { self.put(b" && ") }
            let early = !equality && i + 1usize < shape.fields.len()
            if early { self.put(b"let __comparison = ") }
            self.call(shape, i, trait_kind)
            if early {
                self.put(b"\nmatch __comparison { ")
                self.ordering_equal(partial)
                self.put(b" => {}, _ => { return __comparison } }\n")
            }
        }
    }

    mut fn debug(read shape: Shape): Unit {
        self.put(b"try f.write_str(\"")
        self.display_name(shape.spelling)
        self.put(b"\")\n")
        if shape.fields.is_empty() { return }
        if shape.positional { self.put(b"try f.debug_open(\"(\")\n") }
            else { self.put(b"try f.debug_open(\" {\")\nif !f.options().alternate { try f.write_str(\" \") }\n") }
        for i in 0usize..shape.fields.len() {
            if i == 0usize { self.put(b"try f.debug_item_start(true)\n") } else { self.put(b"try f.debug_item_start(false)\n") }
            if !shape.positional {
                self.put(b"try f.write_str(\"")
                self.display_name(shape.fields[i].spelling)
                self.put(b": \")\n")
            }
            self.put(b"try ")
            self.call(shape, i, Derive.Debug)
            self.put(b"\ntry f.debug_item_end()\n")
        }
        if shape.positional { self.put(b"try f.debug_close(\")\", false)\n") }
            else { self.put(b"if !f.options().alternate { try f.write_str(\" \") }\ntry f.debug_close(\"}\", false)\n") }
    }

    mut fn display_name(span: Span): Unit {
        let spelling = token_text(self.source, span)
        let quoted = !spelling.is_empty() && spelling[0usize] == b'`'
        let begin = if quoted { 1usize } else { 0usize }
        let end = if quoted { spelling.len() - 1usize } else { spelling.len() }
        for i in begin..end {
            let byte = spelling[i]
            if byte == b'"' || byte == b'\\' { self.bytes.push(b'\\') }
            self.bytes.push(byte)
        }
    }

    mut fn body(read shape: Shape, i: usize, trait_kind: Derive): Unit {
        match trait_kind {
            Derive.Clone | Derive.Default => { self.construct(shape, trait_kind) },
            Derive.PartialEq | Derive.PartialOrd | Derive.Ord => { self.compare(shape, trait_kind) },
            Derive.Debug => { self.debug(shape) },
            Derive.Hash => {
                if self.enumeration {
                    self.put(b"usize.(core.hash.Hash).hash(")
                    push_number(mut self.bytes, i)
                    self.put(b"usize, mut state)\n")
                }
                for index in 0usize..shape.fields.len() {
                    self.call(shape, index, trait_kind)
                    self.put(b"\n")
                }
            },
            _ => {}
        }
    }
}

fn mentions_type(read source: SourceFile, item: SyntaxNode, read parameter: [u8]): bool {
    let parsed = read source.syntax
    if item.kind.is(NodeKind.TypeName) {
        if item.children.end - item.children.begin != 1u32 { return false }
        let id = node(parsed, child(parsed, item, 0u32))
        if !id.kind.is(NodeKind.Name) { return false }
        let present(spelling) = parsed.tokens[id.tokens.begin as usize].identifier(source.bytes.as_slice()) else { return false }
        return spelling.as_slice() == parameter
    }
    // The subject and interface of a projection are not the field type.
    if item.kind.is(NodeKind.TypeProjection) {
        for position in item.children.begin + 3u32..item.children.end {
            if mentions_type(source, node(parsed, parsed.children[position as usize]), parameter) { return true }
        }
        return false
    }
    for position in item.children.begin..item.children.end {
        if mentions_type(source, node(parsed, parsed.children[position as usize]), parameter) { return true }
    }
    false
}

fn mentions(read source: SourceFile, read shape_list: List<Shape>, id: SyntaxNode): bool {
    let present(parameter) = source.syntax.tokens[id.tokens.begin as usize].identifier(source.bytes.as_slice()) else { return false }
    for shape in shape_list.as_slice() {
        for field in shape.fields.as_slice() {
            if mentions_type(source, field.annotation, parameter.as_slice()) { return true }
        }
    }
    false
}

extend<region r> Generator<region r> {
    mut fn target(generics: SyntaxNode?): Unit {
        self.source_text(self.product)
        if let present(parameters) = generics {
            self.put(b"<")
            let parsed = read self.source.syntax
            for position in parameters.children.begin..parameters.children.end {
                if position != parameters.children.begin { self.put(b", ") }
                let parameter = node(parsed, parsed.children[position as usize])
                let constant = if let present(index) = parameter.operation {
                    let span = parsed.tokens[index as usize].span
                    if token_text(self.source, span) == b"region" { self.put(b"region "); false }
                    else { self.put(b"{"); true }
                } else { false }
                self.source_text(node(parsed, child(parsed, parameter, 0u32)).span)
                if constant { self.put(b"}") }
            }
            self.put(b">")
        }
    }

    mut fn header(generics: SyntaxNode?, constraints: SyntaxNode?, read shape_list: List<Shape>,
        trait_kind: Derive): Unit {
        self.put(b"\nextend")
        if let present(parameters) = generics {
            self.put(b"<")
            let parsed = read self.source.syntax
            for position in parameters.children.begin..parameters.children.end {
                if position != parameters.children.begin { self.put(b", ") }
                let parameter = node(parsed, parsed.children[position as usize])
                let id = node(parsed, child(parsed, parameter, 0u32))
                var end = id.span.end
                var has_bound = false
                for part_index in parameter.children.begin + 1u32..parameter.children.end {
                    let part = node(parsed, parsed.children[part_index as usize])
                    if part.kind.is(NodeKind.DefaultType) || part.kind.is(NodeKind.DefaultValue) { break }
                    end = part.span.end
                    has_bound = true
                }
                self.source_text(Span(parameter.span.source, parameter.span.begin, end))
                if parameter.operation.is_none() && mentions(self.source, shape_list, id) {
                    if has_bound { self.put(b" + ") } else { self.put(b": ") }
                    self.put(trait_kind.path().as_bytes())
                }
            }
            self.put(b">")
        }
        self.put(b" ")
        self.target(generics)
        self.put(b" implements ")
        self.put(trait_kind.path().as_bytes())
        if let present(clause) = constraints { self.put(b" "); self.source_text(clause.span) }
        self.put(b" {\n")
    }

    mut fn hash_header(generics: SyntaxNode?): Unit {
        var parameter = b"__H".to_vec()
        if let present(parameters) = generics {
            let parsed = read self.source.syntax
            loop {
                var collision = false
                for index in parameters.children.begin..parameters.children.end {
                    let item = node(parsed, parsed.children[index as usize])
                    let id = node(parsed, child(parsed, item, 0u32))
                    if token_text(self.source, id.span) == parameter.as_slice() { collision = true; break }
                }
                if !collision { break }
                parameter.push(b'_')
            }
        }
        self.put(b"fn hash<")
        self.put(parameter.as_slice())
        self.put(b": core.hash.Hasher>(mut state: ")
        self.put(parameter.as_slice())
        self.put(b"): Unit {\n")
    }

    mut fn variant_indices(read shape_list: List<Shape>, left: bool): Unit {
        if left { self.put(b"let __li = match self {\n") } else { self.put(b"let __ri = match other {\n") }
        for i in 0usize..shape_list.len() {
            self.pattern(shape_list[i], left, true)
            self.put(b" => ")
            push_number(mut self.bytes, i)
            self.put(b"usize,\n")
        }
        self.put(b"}\n")
    }

    mut fn method(generics: SyntaxNode?, read shape_list: List<Shape>, trait_kind: Derive): Unit {
        let comparison = match trait_kind {
            Derive.PartialEq | Derive.PartialOrd | Derive.Ord => true,
            _ => false
        }
        let partial = trait_kind as u32 == Derive.PartialOrd as u32
        let equality = trait_kind as u32 == Derive.PartialEq as u32
        match trait_kind {
            Derive.Clone | Derive.Default => {
                if trait_kind as u32 == Derive.Clone as u32 { self.put(b"fn clone(): ") } else { self.put(b"static fn default(): ") }
                self.target(generics)
                self.put(b" {\n")
            },
            Derive.Debug => { self.put(b"fn fmt(mut f: core.fmt.Formatter): Unit throws core.fmt.Error {\n") },
            Derive.Hash => { self.hash_header(generics) },
            Derive.PartialEq | Derive.PartialOrd | Derive.Ord => {
                if equality { self.put(b"fn eq(read other: ") } else if partial { self.put(b"fn partial_cmp(read other: ") }
                    else { self.put(b"fn cmp(read other: ") }
                self.target(generics)
                if equality { self.put(b"): bool {\n") }
                    else if partial { self.put(b"): core.cmp.Ordering? {\n") }
                    else { self.put(b"): core.cmp.Ordering {\n") }
            },
            _ => { return }
        }
        if !self.enumeration {
            self.body(shape_list[0usize], 0usize, trait_kind)
        } else {
            if comparison && !equality && shape_list.len() > 1usize {
                self.variant_indices(shape_list, true)
                self.variant_indices(shape_list, false)
                if partial { self.put(b"if __li != __ri { return usize.(core.cmp.PartialOrd<usize>).partial_cmp(__li, read __ri) }\n") }
                    else { self.put(b"if __li != __ri { return usize.(core.cmp.Ord).cmp(__li, read __ri) }\n") }
            }
            self.put(b"match self {\n")
            for i in 0usize..shape_list.len() {
                let shape = read shape_list[i]
                self.pattern(shape, true, false)
                self.put(b" => {\n")
                if comparison {
                    self.put(b"match other {\n")
                    self.pattern(shape, false, false)
                    self.put(b" => {\n")
                }
                self.body(shape, i, trait_kind)
                self.put(b"\n},\n")
                if comparison {
                    if shape_list.len() > 1usize {
                        self.put(b"_ => { ")
                        if equality { self.put(b"false") } else { self.ordering_equal(partial) }
                        self.put(b" },\n")
                    }
                    self.put(b"}\n},\n")
                }
            }
            self.put(b"}")
        }
        self.put(b"\n}\n")
    }
}

fn has_constructor(read parsed: Parsed, item: SyntaxNode): bool {
    let count = item.children.end - item.children.begin
    if count == 0u32 { return false }
    let members = node(parsed, child(parsed, item, count - 1u32))
    if !members.kind.is(NodeKind.Members) { return false }
    for i in members.children.begin..members.children.end {
        if node(parsed, parsed.children[i as usize]).kind.is(NodeKind.Constructor) { return true }
    }
    false
}

fn extension_constructor(read source: SourceFile, read items: List<ActiveItem>, product: Span): bool {
    let parsed = read source.syntax
    for active in items.as_slice() {
        let item = node(parsed, active.id)
        if !item.kind.is(NodeKind.Extension) || !has_constructor(parsed, item) { continue }
        var offset = active.offset
        var target = node(parsed, child(parsed, item, offset))
        if target.kind.is(NodeKind.GenericParameters) {
            offset += 1u32
            target = node(parsed, child(parsed, item, offset))
        }
        if target.kind.is(NodeKind.TypeApply) { target = node(parsed, child(parsed, target, 0u32)) }
        if token_text(source, target.span) == token_text(source, product) { return true }
    }
    false
}

internal fn append_derives(read source: SourceFile, read items: List<ActiveItem>, item: SyntaxNode,
    mut edits: List<Edit>, mut detail: String): Unit throws CheckError {
    let parsed = read source.syntax
    var offset = 0u32
    var seen = Set<u32>()
    var derives = List<Request>()
    while offset < item.children.end - item.children.begin {
        let attr = node(parsed, child(parsed, item, offset))
        if !attr.kind.is(NodeKind.Attribute) { break }
        offset += 1u32
        let id = node(parsed, child(parsed, attr, 0u32))
        if token_text(source, id.span) != b"derive" { continue }
        if !item.kind.is(NodeKind.Product) && !item.kind.is(NodeKind.Enumeration) && !item.kind.is(NodeKind.Union) {
            throw CheckError(CheckPhase.Attribute, attr.span, "derive applies to type and enum declarations")
        }
        for request in try requests(source, attr, mut seen, mut detail) { derives.push(request) }
        edits.push(generated_edit(attr.span, List<u8>(), List<GeneratedText>()))
    }
    if derives.is_empty() { return }
    var copy_token: Span? = none
    var keyword = item.span
    var spelling = item.span
    var generics: SyntaxNode? = none
    var clause: SyntaxNode? = none
    for pos in item.children.begin + offset..item.children.end {
        let part = node(parsed, parsed.children[pos as usize])
        if part.kind.is(NodeKind.Name) { spelling = part.span }
        else if part.kind.is(NodeKind.GenericParameters) { generics = present(part) }
        else if part.kind.is(NodeKind.Constraints) { clause = present(part) }
        else if part.kind.is(NodeKind.Modifier) && token_text(source, part.span) == b"copy" { copy_token = present(part.span) }
    }
    for pos in item.tokens.begin..item.tokens.end {
        let token = parsed.tokens[pos as usize]
        if token.span.begin >= spelling.begin { break }
        let text = token_text(source, token.span)
        if text == b"type" || text == b"enum" || text == b"union" { keyword = token.span }
    }
    let enumeration = item.kind.is(NodeKind.Enumeration)
    let shape_list = shapes(parsed, item, spelling)
    let has_init = has_constructor(parsed, item) || extension_constructor(source, items, spelling)
    var bytes = List<u8>()
    var mappings = List<GeneratedText>()
    for request in derives.as_slice() {
        let trait_kind = request.derive
        if let Derive.Copy = trait_kind {
            if copy_token.is_present() {
                detail.push_str("'")
                detail.push_str(from_utf8_lossy(token_text(source, spelling)).as_text())
                detail.push_str("' is already a copy type")
                throw CheckError(CheckPhase.Attribute, request.span, "")
            }
            edits.push(generated_edit(Span(keyword.source, keyword.begin, keyword.begin), b"copy ".to_vec(), List<GeneratedText>()))
            continue
        }
        let reason = if enumeration && trait_kind as u32 == Derive.Default as u32 {
            "is not implemented for enums; implement Default manually to choose the default variant"
        } else if item.kind.is(NodeKind.Union) {
            "is not implemented for unions"
        } else if enumeration && shape_list.is_empty() {
            "is not implemented for enums without variants"
        } else if has_init {
            "is not implemented for types with an init constructor"
        } else { "" }
        if !reason.is_empty() {
            detail.push_str("derive(")
            let full_path = trait_kind.path()
            let qualified = full_path.as_bytes()
            var start = 0usize
            for index in 0usize..qualified.len() { if qualified[index] == b'.' { start = index + 1usize } }
            detail.push_str(from_utf8_lossy(read qualified[start..qualified.len()]).as_text())
            detail.push_str(") ")
            detail.push_str(reason)
            throw CheckError(CheckPhase.Feature, request.span, "")
        }
        var generator = Generator(read source, spelling, enumeration, generics, clause, take bytes, take mappings)
        let begin = generator.bytes.len()
        let first_mapping = generator.mapped.len()
        generator.header(generics, clause, shape_list, trait_kind)
        generator.method(generics, shape_list, trait_kind)
        generator.put(b"}\n")
        generator.mapped.insert(first_mapping, GeneratedText(begin, begin, request.span))
        bytes = take generator.bytes
        mappings = take generator.mapped
    }
    if !bytes.is_empty() {
        edits.push(generated_edit(Span(item.span.source, item.span.end, item.span.end), take bytes, mappings))
    }
}

// Methods written in a type's body belong to the type as if they were written in an `extend`
// of it, as the seed's parser attaches them. Move them into a generated extension that keeps
// their source positions, so the rest of the frontend only sees fields in type bodies.
internal fn append_member_extension(read source: SourceFile, item: SyntaxNode, mut edits: List<Edit>): Unit {
    if !item.kind.is(NodeKind.Product) { return }
    let parsed = read source.syntax
    var spelling = item.span
    var generics: SyntaxNode? = none
    var clause: SyntaxNode? = none
    var members: SyntaxNode? = none
    for pos in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[pos as usize])
        if part.kind.is(NodeKind.Name) { spelling = part.span }
        else if part.kind.is(NodeKind.GenericParameters) { generics = present(part) }
        else if part.kind.is(NodeKind.Constraints) { clause = present(part) }
        else if part.kind.is(NodeKind.Members) { members = present(part) }
    }
    let present(body) = members else { return }
    var methods = List<SyntaxNode>()
    for pos in body.children.begin..body.children.end {
        let member = node(parsed, parsed.children[pos as usize])
        if member.kind.is(NodeKind.Function) { methods.push(member) }
    }
    if methods.is_empty() { return }
    var generator = Generator(read source, spelling, false, none, none, List<u8>(), List<GeneratedText>())
    generator.put(b"\nextend")
    if let present(parameters) = generics {
        generator.put(b"<")
        for position in parameters.children.begin..parameters.children.end {
            if position != parameters.children.begin { generator.put(b", ") }
            let parameter = node(parsed, parsed.children[position as usize])
            var end = node(parsed, child(parsed, parameter, 0u32)).span.end
            for part_index in parameter.children.begin + 1u32..parameter.children.end {
                let part = node(parsed, parsed.children[part_index as usize])
                if part.kind.is(NodeKind.DefaultType) || part.kind.is(NodeKind.DefaultValue) { break }
                end = part.span.end
            }
            generator.source_text(Span(parameter.span.source, parameter.span.begin, end))
        }
        generator.put(b">")
    }
    generator.put(b" ")
    generator.target(generics)
    if let present(constraints) = clause {
        generator.put(b" ")
        generator.source_text(constraints.span)
    }
    generator.put(b" {\n")
    for method in methods.as_slice() {
        let base = generator.bytes.len()
        generator.source_text(method.span)
        for index in method.tokens.begin..method.tokens.end {
            let token = parsed.tokens[index as usize].span
            if token.begin < method.span.begin || token.end > method.span.end { continue }
            let begin = base + (token.begin - method.span.begin) as usize
            generator.mapped.push(GeneratedText(begin, begin + (token.end - token.begin) as usize, token))
        }
        generator.put(b"\n")
        edits.push(generated_edit(method.span, List<u8>(), List<GeneratedText>()))
    }
    generator.put(b"}\n")
    let bytes = take generator.bytes
    let mappings = take generator.mapped
    edits.push(generated_edit(Span(item.span.source, item.span.end, item.span.end), bytes, mappings))
}
