import alloc.hash_map.Map
import alloc.vec.List
import mettle_foundation.{ Diagnostics, Span }
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, constant_text }
import mettle_types.{ AssemblyOperand, AssemblyOptions, AssemblyPiece, AssemblyRegister }
import super.{ CheckError, CheckPhase, SourceFile }

pub type Assembly {
    pub template: List<AssemblyPiece>
    pub inputs: List<(NodeId, AssemblyRegister, usize?)>
    pub outputs: List<(NodeId, AssemblyRegister)>
    pub options: AssemblyOptions
}

copy type TemplateOperand { operand: AssemblyOperand; register: AssemblyRegister; ordinal: usize }

fn text(read bytes: [u8], span: Span): read [u8] from bytes {
    read bytes[span.begin as usize..span.end as usize]
}

fn child(read parsed: Parsed, index: u32): SyntaxNode {
    parsed.nodes[parsed.children[index as usize].index as usize]
}

fn operand_template(read bytes: [u8], read names: Map<List<u8>, TemplateOperand>, mut used: List<bool>,
    mut pieces: List<AssemblyPiece>, span: Span): Unit throws CheckError {
    var position = 0usize
    while position < bytes.len() {
        let byte = bytes[position]
        position += 1usize
        if byte == 0u8 { throw CheckError(CheckPhase.Type, span, "assembly template contains NUL") }
        if byte == b'{' || byte == b'}' {
            if position < bytes.len() && bytes[position] == byte {
                position += 1usize
            } else {
                if byte == b'}' { throw CheckError(CheckPhase.Type, span, "unmatched assembly template brace") }
                let start = position
                while position < bytes.len() && bytes[position] != b'}' && bytes[position] != b':' {
                    position += 1usize
                }
                let name = bytes[start..position].to_vec()
                let present(operand) = names.get(name) else {
                    throw CheckError(CheckPhase.Type, span, "unknown assembly template operand")
                }
                var modifier = 0u8
                if position < bytes.len() && bytes[position] == b':' {
                    position += 1usize
                    if position == bytes.len() { throw CheckError(CheckPhase.Type, span, "missing assembly register modifier") }
                    modifier = bytes[position]
                    if modifier == 0u8 || !operand.register.accepts_modifier(modifier) {
                        throw CheckError(CheckPhase.Feature, span, "unsupported native assembly register modifier")
                    }
                    position += 1usize
                }
                if position == bytes.len() || bytes[position] != b'}' {
                    throw CheckError(CheckPhase.Type, span, "unmatched assembly template brace")
                }
                position += 1usize
                let index = operand.ordinal
                used[index] = true
                pieces.push(AssemblyPiece.Operand(operand.operand, modifier))
                continue
            }
        }
        pieces.push(AssemblyPiece.Byte(byte))
    }
}

fn parse_options(read bytes: [u8], read parsed: Parsed, part: SyntaxNode, mut options: AssemblyOptions): Unit throws CheckError {
    for index in part.children.begin..part.children.end {
        let token = parsed.tokens[child(parsed, index).tokens.begin as usize]
        let present(identifier) = token.identifier(bytes) else { continue }
        let name = identifier.as_slice()
        let duplicate = if name == b"pure" {
            let old = options.pure
            options.pure = true
            old
        } else if name == b"nomem" {
            let old = options.nomem
            options.nomem = true
            old
        } else if name == b"nostack" {
            let old = options.nostack
            options.nostack = true
            old
        } else if name == b"preserves_flags" {
            let old = options.preserves_flags
            options.preserves_flags = true
            old
        } else {
            throw CheckError(CheckPhase.Feature, token.span, "unsupported native assembly option")
        }
        if duplicate { throw CheckError(CheckPhase.Type, token.span, "duplicate assembly option") }
    }
}

pub fn describe(read source: SourceFile, item: SyntaxNode): Assembly throws CheckError {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var names = Map<List<u8>, TemplateOperand>()
    var inputs = List<(NodeId, AssemblyRegister, usize?)>()
    var outputs = List<(NodeId, AssemblyRegister)>()
    var options = AssemblyOptions(false, false, false, false)
    var templates = List<Span>()
    let start = item.children.begin + (if item.operation.is_present() { 1u32 } else { 0u32 })
    for index in start..item.children.end {
        let part = child(parsed, index)
        if part.kind.is(NodeKind.Text) {
            let span = part.span
            templates.push(span)
        } else if part.kind.is(NodeKind.AssemblyOptions) {
            try parse_options(bytes, parsed, part, mut options)
        } else if part.kind.is(NodeKind.AssemblyOperand) {
            let operation = part.operation.or_panic()
            let mode = text(bytes, parsed.tokens[operation as usize].span)
            let writes = mode == b"inout" || mode == b"lateout"
            if !writes && mode != b"in" {
                throw CheckError(CheckPhase.Feature, part.span, "unsupported native assembly operand mode")
            }
            if part.children.end - part.children.begin != 3u32 || operation == part.tokens.begin {
                throw CheckError(CheckPhase.Feature, part.span, "native assembly requires named operands and a single place for inout")
            }
            let register = child(parsed, part.children.begin + 1u32)
            let register_name = child(parsed, register.children.begin)
            let present(register_name) = parsed.tokens[register_name.tokens.begin as usize].identifier(bytes) else {
                throw CheckError(CheckPhase.Feature, register.span, "native assembly does not support explicit registers")
            }
            let class = if register_name.as_slice() == b"reg" { AssemblyRegister.General }
            else if register_name.as_slice() == b"xmm_reg" { AssemblyRegister.Vector }
            else {
                throw CheckError(CheckPhase.Feature, register.span, "native assembly supports only the reg and xmm_reg register classes")
            }
            let identifier = parsed.tokens[part.tokens.begin as usize].identifier(bytes).or_panic()
            let value = parsed.children[(part.children.begin + 2u32) as usize]
            let output = outputs.len()
            let operand = if writes { AssemblyOperand.Output(output) } else { AssemblyOperand.Input(inputs.len()) }
            let ordinal = names.len()
            if names.insert(take identifier, TemplateOperand(operand, class, ordinal)).is_present() {
                throw CheckError(CheckPhase.Type, part.span, "duplicate assembly operand")
            }
            if writes { outputs.push((value, class)) }
            if mode != b"lateout" {
                inputs.push((value, class, if writes { present(output) } else { none }))
            }
        } else {
            throw CheckError(CheckPhase.Feature, part.span, "native assembly does not support clobber ABI")
        }
    }
    if outputs.is_empty() { throw CheckError(CheckPhase.Feature, item.span, "native assembly requires an output") }
    if options.pure && !options.nomem { throw CheckError(CheckPhase.Type, item.span, "pure assembly requires nomem or readonly") }
    if templates.is_empty() { throw CheckError(CheckPhase.Type, item.span, "assembly requires at least one template") }
    var pieces = List<AssemblyPiece>()
    var used = List<bool>()
    for _ in 0usize..names.len() { used.push(false) }
    for template in 0usize..templates.len() {
        let span = templates[template]
        if template != 0usize { pieces.push(AssemblyPiece.Byte(b'\n')) }
        var diagnostics = Diagnostics()
        let present(contents) = take constant_text(text(bytes, span), span, mut diagnostics, true) else {
            throw CheckError(CheckPhase.Parse, span, "invalid assembly template text")
        }
        try operand_template(contents.as_slice(), names, mut used, mut pieces, span)
    }
    for used_operand in used.as_slice() {
        if !used_operand { throw CheckError(CheckPhase.Type, item.span, "unused assembly operand") }
    }
    Assembly(take pieces, take inputs, take outputs, options)
}
