import alloc.hash_map.Map
import alloc.vec.List
import mettle_foundation.{ Diagnostics, Span }
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, constant_text }
import mettle_types.{ AssemblyOperand, AssemblyOptions, AssemblyPiece, AssemblyRegister, Scalar }
import super.{ CheckError, CheckPhase, SourceFile }

pub copy enum RegisterClass {
    General, GeneralAbcd, GeneralByte, Xmm, Ymm, Zmm, Kreg, X87, Mmx, Tmm,
    Vector, VectorLow16, ScalarFloat, DoubleFloat, QuadFloat, Predicate
}

extend RegisterClass {
    pub fn to_assembly_register(): AssemblyRegister {
        match self {
            RegisterClass.General | RegisterClass.GeneralAbcd | RegisterClass.GeneralByte => AssemblyRegister.General,
            _ => AssemblyRegister.Vector
        }
    }

    pub fn accepts_modifier(modifier: u8): bool {
        if modifier == 0u8 { return true }
        match self {
            RegisterClass.General | RegisterClass.GeneralAbcd =>
                modifier == b'r' || modifier == b'e' || modifier == b'x' || modifier == b'h' ||
                modifier == b'l' || modifier == b'q' || modifier == b'w' || modifier == b'k' || modifier == b'c',
            RegisterClass.GeneralByte =>
                modifier == b'l' || modifier == b'h' || modifier == b'r' || modifier == b'e' ||
                modifier == b'x' || modifier == b'c',
            RegisterClass.Xmm | RegisterClass.Ymm | RegisterClass.Zmm | RegisterClass.Kreg =>
                modifier == b'x' || modifier == b'y' || modifier == b'z' || modifier == b't' || modifier == b'k',
            RegisterClass.X87 | RegisterClass.Mmx | RegisterClass.Tmm =>
                modifier == b'x' || modifier == b'y' || modifier == b'z' || modifier == b't' || modifier == b'k',
            RegisterClass.Vector | RegisterClass.VectorLow16 | RegisterClass.ScalarFloat =>
                modifier == b'v' || modifier == b's' || modifier == b'd' || modifier == b'q' ||
                modifier == b'b' || modifier == b'h' || modifier == b'x' || modifier == b'w' || modifier == b'p',
            RegisterClass.DoubleFloat | RegisterClass.QuadFloat | RegisterClass.Predicate =>
                modifier == b'v' || modifier == b's' || modifier == b'd' || modifier == b'q' ||
                modifier == b'b' || modifier == b'h' || modifier == b'x' || modifier == b'w' || modifier == b'p'
        }
    }

    pub fn to_piece_modifier(modifier: u8): u8 {
        match self.to_assembly_register() {
            AssemblyRegister.General => if modifier == b'e' { b'e' } else { 0u8 },
            AssemblyRegister.Vector => if modifier == b'x' { b'x' } else { 0u8 }
        }
    }

    pub fn accepts_scalar(scalar: Scalar): bool {
        let width = scalar.integer_width()
        match self {
            RegisterClass.GeneralByte => width == 8u32 || scalar.is(Scalar.Bool),
            RegisterClass.General | RegisterClass.GeneralAbcd =>
                (width >= 8u32 && width <= 64u32) || scalar.is(Scalar.Char) || scalar.is(Scalar.Bool) || scalar.is_float(),
            _ => (width >= 8u32 && width <= 128u32) || scalar.is(Scalar.Char) || scalar.is(Scalar.Bool) || scalar.is_float()
        }
    }
}

pub type Assembly {
    pub template: List<AssemblyPiece>
    pub inputs: List<(NodeId, AssemblyRegister, usize?)>
    pub outputs: List<(NodeId, AssemblyRegister)>
    pub options: AssemblyOptions
    pub readonly: bool
    pub noreturn: bool
    pub att_syntax: bool
    pub raw: bool
    pub naked: bool
    pub constants: List<NodeId>
    pub symbols: List<NodeId>
    pub input_classes: List<RegisterClass>
    pub output_classes: List<RegisterClass>
    pub clobber_abis: List<Span>
}

copy enum TemplateKind { Input(usize, RegisterClass), Output(usize, RegisterClass), Const, Sym }
copy type TemplateOperand { kind: TemplateKind; ordinal: usize }

fn text(read bytes: [u8], span: Span): read [u8] from bytes {
    read bytes[span.begin as usize..span.end as usize]
}

fn child(read parsed: Parsed, index: u32): SyntaxNode {
    parsed.nodes[parsed.children[index as usize].index as usize]
}

fn register_class_from_name(read name: [u8]): RegisterClass? {
    let name = read name[..]
    if name == b"reg" { present(RegisterClass.General) }
    else if name == b"reg_abcd" { present(RegisterClass.GeneralAbcd) }
    else if name == b"reg_byte" { present(RegisterClass.GeneralByte) }
    else if name == b"xmm_reg" { present(RegisterClass.Xmm) }
    else if name == b"ymm_reg" { present(RegisterClass.Ymm) }
    else if name == b"zmm_reg" { present(RegisterClass.Zmm) }
    else if name == b"kreg" { present(RegisterClass.Kreg) }
    else if name == b"x87_reg" { present(RegisterClass.X87) }
    else if name == b"mmx_reg" { present(RegisterClass.Mmx) }
    else if name == b"tmm_reg" { present(RegisterClass.Tmm) }
    else if name == b"vreg" { present(RegisterClass.Vector) }
    else if name == b"vreg_low16" { present(RegisterClass.VectorLow16) }
    else if name == b"sreg" { present(RegisterClass.ScalarFloat) }
    else if name == b"dreg" { present(RegisterClass.DoubleFloat) }
    else if name == b"qreg" { present(RegisterClass.QuadFloat) }
    else if name == b"preg" { present(RegisterClass.Predicate) }
    else { none }
}

fn starts_with(read bytes: [u8], read prefix: [u8]): bool {
    if bytes.len() < prefix.len() { return false }
    for i in 0usize..prefix.len() {
        if bytes[i] != prefix[i] { return false }
    }
    true
}

fn explicit_register_class(read reg: [u8], span: Span): RegisterClass throws CheckError {
    let reg = read reg[..]
    if reg.is_empty() {
        throw CheckError(CheckPhase.Type, span, "explicit assembly register name cannot be empty")
    }
    if starts_with(reg, b"xmm") { return RegisterClass.Xmm }
    if starts_with(reg, b"ymm") { return RegisterClass.Ymm }
    if starts_with(reg, b"zmm") { return RegisterClass.Zmm }
    if starts_with(reg, b"mm") { return RegisterClass.Mmx }
    if starts_with(reg, b"tmm") { return RegisterClass.Tmm }
    if starts_with(reg, b"st") && !starts_with(reg, b"st(") && reg != b"st" {
        return RegisterClass.General
    }
    if starts_with(reg, b"st") { return RegisterClass.X87 }
    if reg.len() == 2usize && reg[0usize] == b'k' && reg[1usize] >= b'0' && reg[1usize] <= b'7' {
        return RegisterClass.Kreg
    }
    if (reg[0usize] == b'v' || reg[0usize] == b'q') && reg.len() >= 2usize && reg[1usize] >= b'0' && reg[1usize] <= b'9' {
        return RegisterClass.Vector
    }
    if (reg[0usize] == b'd' || reg[0usize] == b's') && reg.len() >= 2usize && reg[1usize] >= b'0' && reg[1usize] <= b'9' {
        return RegisterClass.Vector
    }
    if reg == b"al" || reg == b"ah" || reg == b"bl" || reg == b"bh" || reg == b"cl" || reg == b"ch" ||
        reg == b"dl" || reg == b"dh" || reg == b"sil" || reg == b"dil" || reg == b"bpl" || reg == b"spl" ||
        (reg.len() >= 3usize && reg[0usize] == b'r' && reg[reg.len() - 1usize] == b'b') {
        return RegisterClass.GeneralByte
    }
    RegisterClass.General
}

fn parse_decimal(read bytes: [u8]): usize? {
    if bytes.is_empty() { return none }
    var value = 0usize
    for byte in bytes {
        if byte < b'0' || byte > b'9' { return none }
        value = value * 10usize + (byte - b'0') as usize
    }
    present(value)
}

fn operand_template(read bytes: [u8], read names: Map<List<u8>, TemplateOperand>, read positional: List<TemplateOperand>,
    mut next_positional: usize, mut used: List<bool>, mut pieces: List<AssemblyPiece>, raw: bool, span: Span): usize throws CheckError {
    var position = 0usize
    while position < bytes.len() {
        let byte = bytes[position]
        position += 1usize
        if byte == 0u8 { throw CheckError(CheckPhase.Assembly, span, "assembly template contains NUL") }
        if !raw && (byte == b'{' || byte == b'}') {
            if position < bytes.len() && bytes[position] == byte {
                position += 1usize
            } else {
                if byte == b'}' { throw CheckError(CheckPhase.Type, span, "unmatched assembly template brace") }
                let start = position
                while position < bytes.len() && bytes[position] != b'}' && bytes[position] != b':' {
                    position += 1usize
                }
                let selector = read bytes[start..position]
                let operand = if selector.is_empty() {
                    if next_positional >= positional.len() {
                        throw CheckError(CheckPhase.Type, span, "positional assembly template operand out of range")
                    }
                    let op = positional[next_positional]
                    next_positional += 1usize
                    op
                } else if let present(idx) = parse_decimal(selector) {
                    if idx >= positional.len() {
                        throw CheckError(CheckPhase.Type, span, "positional assembly template operand out of range")
                    }
                    positional[idx]
                } else {
                    let present(op) = names.get(selector.to_vec()) else {
                        throw CheckError(CheckPhase.Type, span, "unknown assembly template operand")
                    }
                    *op
                }
                var modifier = 0u8
                if position < bytes.len() && bytes[position] == b':' {
                    position += 1usize
                    if position == bytes.len() { throw CheckError(CheckPhase.Type, span, "missing assembly register modifier") }
                    modifier = bytes[position]
                    if modifier == 0u8 {
                        throw CheckError(CheckPhase.Type, span, "missing assembly register modifier")
                    }
                    position += 1usize
                }
                if position == bytes.len() || bytes[position] != b'}' {
                    throw CheckError(CheckPhase.Type, span, "unmatched assembly template brace")
                }
                position += 1usize
                let index = operand.ordinal
                used[index] = true
                match operand.kind {
                    TemplateKind.Input(input_idx, reg) => {
                        if !reg.accepts_modifier(modifier) {
                            throw CheckError(CheckPhase.Assembly, span, "unsupported native assembly register modifier")
                        }
                        pieces.push(AssemblyPiece.Operand(AssemblyOperand.Input(input_idx), reg.to_piece_modifier(modifier)))
                    },
                    TemplateKind.Output(output_idx, reg) => {
                        if !reg.accepts_modifier(modifier) {
                            throw CheckError(CheckPhase.Assembly, span, "unsupported native assembly register modifier")
                        }
                        pieces.push(AssemblyPiece.Operand(AssemblyOperand.Output(output_idx), reg.to_piece_modifier(modifier)))
                    },
                    TemplateKind.Const | TemplateKind.Sym => {
                        if modifier != 0u8 {
                            throw CheckError(CheckPhase.Type, span, "const and sym assembly operands do not take register modifiers")
                        }
                    }
                }
                continue
            }
        }
        pieces.push(AssemblyPiece.Byte(byte))
    }
    next_positional
}

fn parse_options(read bytes: [u8], read parsed: Parsed, part: SyntaxNode, mut options: AssemblyOptions,
    mut readonly: bool, mut noreturn: bool, mut att_syntax: bool, mut raw: bool): Unit throws CheckError {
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
        } else if name == b"readonly" {
            let old = readonly
            readonly = true
            old
        } else if name == b"nostack" {
            let old = options.nostack
            options.nostack = true
            old
        } else if name == b"preserves_flags" {
            let old = options.preserves_flags
            options.preserves_flags = true
            old
        } else if name == b"noreturn" {
            let old = noreturn
            noreturn = true
            old
        } else if name == b"att_syntax" {
            let old = att_syntax
            att_syntax = true
            old
        } else if name == b"raw" {
            let old = raw
            raw = true
            old
        } else {
            throw CheckError(CheckPhase.Assembly, token.span, "unsupported assembly option")
        }
        if duplicate { throw CheckError(CheckPhase.Assembly, token.span, "duplicate assembly option") }
    }
}

fn valid_clobber_abi(read abi: [u8]): bool {
    let abi = read abi[..]
    abi == b"C" || abi == b"sysv64" || abi == b"win64" || abi == b"efiapi" ||
        abi == b"aapcs" || abi == b"stdcall" || abi == b"fastcall" || abi == b"system"
}

pub fn describe(read source: SourceFile, item: SyntaxNode, global_mode: bool = false): Assembly throws CheckError {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var names = Map<List<u8>, TemplateOperand>()
    var positional = List<TemplateOperand>()
    var inputs = List<(NodeId, AssemblyRegister, usize?)>()
    var outputs = List<(NodeId, AssemblyRegister)>()
    var input_classes = List<RegisterClass>()
    var output_classes = List<RegisterClass>()
    var constants = List<NodeId>()
    var symbols = List<NodeId>()
    var clobber_abis = List<Span>()
    var auto_used = List<bool>()
    var options = AssemblyOptions(false, false, false, false)
    var readonly = false
    var noreturn = false
    var att_syntax = false
    var raw = false
    var naked = false
    var templates = List<Span>()
    let has_op = item.operation.is_present()
    if has_op && item.children.end > item.children.begin {
        let head = child(parsed, item.children.begin)
        let leaf = if head.kind.is(NodeKind.Field) { child(parsed, head.children.begin + 1u32) } else { head }
        let leaf_bytes = text(bytes, leaf.span)
        naked = leaf_bytes == b"naked_asm"
    }
    var start = item.children.begin
    if has_op {
        start += 1u32
    } else if item.kind.is(NodeKind.MacroInvocation) {
        let count = item.children.end - item.children.begin
        var pos = 0u32
        while pos < count {
            let ch = child(parsed, item.children.begin + pos)
            if ch.kind.is(NodeKind.Attribute) || ch.kind.is(NodeKind.Visibility) { pos += 1u32 }
            else { break }
        }
        start = item.children.begin + count - 1u32
    }
    for index in start..item.children.end {
        let part = child(parsed, index)
        if part.kind.is(NodeKind.Text) {
            let span = part.span
            templates.push(span)
        } else if part.kind.is(NodeKind.AssemblyOptions) {
            if let failure(error) = capture parse_options(bytes, parsed, part, mut options, mut readonly, mut noreturn, mut att_syntax, mut raw) {
                throw CheckError(error.phase, item.span, error.message)
            }
            if global_mode && (options.pure || options.nomem || readonly || options.nostack || options.preserves_flags || noreturn) {
                throw CheckError(CheckPhase.Type, part.span, "global_asm only supports att_syntax and raw options")
            }
        } else if part.kind.is(NodeKind.AssemblyClobberAbi) {
            if global_mode || naked {
                throw CheckError(CheckPhase.Type, part.span, "clobber_abi is not valid on global or naked assembly")
            }
            for ci in part.children.begin..part.children.end {
                let abi_node = child(parsed, ci)
                var diagnostics = Diagnostics()
                let present(abi_name) = take constant_text(text(bytes, abi_node.span), abi_node.span, mut diagnostics, true) else {
                    throw CheckError(CheckPhase.Parse, abi_node.span, "invalid clobber_abi text")
                }
                if !valid_clobber_abi(abi_name.as_slice()) {
                    throw CheckError(CheckPhase.Type, abi_node.span, "unsupported clobber ABI")
                }
                clobber_abis.push(abi_node.span)
            }
        } else if part.kind.is(NodeKind.AssemblyOperand) {
            let operation = part.operation.or_panic()
            let mode = text(bytes, parsed.tokens[operation as usize].span)
            let named = operation != part.tokens.begin
            let child_count = part.children.end - part.children.begin
            let child_offset = if named { 1u32 } else { 0u32 }
            let ordinal = positional.len()
            if mode == b"const" || mode == b"sym" {
                if child_count != child_offset + 1u32 {
                    throw CheckError(CheckPhase.Parse, part.span, "const and sym assembly operands take one expression")
                }
                let expr_id = parsed.children[(part.children.begin + child_offset) as usize]
                let kind = if mode == b"const" {
                    constants.push(expr_id)
                    TemplateKind.Const
                } else {
                    symbols.push(expr_id)
                    TemplateKind.Sym
                }
                let entry = TemplateOperand(kind, ordinal)
                let entry_copy = entry
                positional.push(entry_copy)
                let raw_copy = raw
                auto_used.push(raw_copy)
                if named {
                    let identifier = parsed.tokens[part.tokens.begin as usize].identifier(bytes).or_panic()
                    let entry_map = entry
                    if names.insert(take identifier, entry_map).is_present() {
                        throw CheckError(CheckPhase.Type, part.span, "duplicate assembly operand")
                    }
                }
                continue
            }
            if global_mode || naked {
                throw CheckError(CheckPhase.Type, part.span, "global_asm and naked_asm only support const and sym operands")
            }
            let is_input = mode == b"in" || mode == b"inout" || mode == b"inlateout"
            let is_output = mode != b"in"
            if !is_input && mode != b"out" && mode != b"lateout" {
                throw CheckError(CheckPhase.Feature, part.span, "unsupported native assembly operand mode")
            }
            let register = child(parsed, part.children.begin + child_offset)
            let reg_inner = child(parsed, register.children.begin)
            let (class, explicit_reg) = if reg_inner.kind.is(NodeKind.Text) {
                var diagnostics = Diagnostics()
                let present(reg_text) = take constant_text(text(bytes, reg_inner.span), reg_inner.span, mut diagnostics, true) else {
                    throw CheckError(CheckPhase.Parse, reg_inner.span, "invalid explicit assembly register text")
                }
                (try explicit_register_class(reg_text.as_slice(), reg_inner.span), true)
            } else {
                let present(register_name) = parsed.tokens[reg_inner.tokens.begin as usize].identifier(bytes) else {
                    throw CheckError(CheckPhase.Type, register.span, "invalid assembly register specification")
                }
                let present(cls) = register_class_from_name(register_name.as_slice()) else {
                    throw CheckError(CheckPhase.Feature, register.span, "unsupported native assembly register class")
                }
                (cls, false)
            }
            let reg_kind = class.to_assembly_register()
            let expr_start = child_offset + 1u32
            if child_count <= expr_start {
                throw CheckError(CheckPhase.Parse, part.span, "assembly operand is missing value")
            }
            var tied_output: usize? = none
            var out_idx_opt: usize? = none
            if is_output {
                let out_pos = if is_input && child_count > expr_start + 1u32 { expr_start + 1u32 } else { expr_start }
                let out_id = parsed.children[(part.children.begin + out_pos) as usize]
                let out_node = parsed.nodes[out_id.index as usize]
                if !out_node.kind.is(NodeKind.AssemblyDiscard) {
                    let out_idx = outputs.len()
                    outputs.push((out_id, reg_kind))
                    let out_class = class
                    output_classes.push(out_class)
                    out_idx_opt = present(out_idx)
                    if is_input { tied_output = present(out_idx) }
                }
            }
            var in_idx_opt: usize? = none
            if is_input {
                let in_id = parsed.children[(part.children.begin + expr_start) as usize]
                let in_idx = inputs.len()
                inputs.push((in_id, reg_kind, tied_output))
                let in_class = class
                input_classes.push(in_class)
                in_idx_opt = present(in_idx)
            }
            let template_kind_opt = if let present(out_idx) = out_idx_opt {
                let tmpl_class = class
                present(TemplateKind.Output(out_idx, tmpl_class))
            } else if let present(in_idx) = in_idx_opt {
                let tmpl_class = class
                present(TemplateKind.Input(in_idx, tmpl_class))
            } else { none }
            if let present(kind) = template_kind_opt {
                let entry = TemplateOperand(kind, ordinal)
                let entry_copy = entry
                positional.push(entry_copy)
                let used_flag = raw || explicit_reg
                auto_used.push(used_flag)
                if named {
                    let identifier = parsed.tokens[part.tokens.begin as usize].identifier(bytes).or_panic()
                    let entry_map = entry
                    if names.insert(take identifier, entry_map).is_present() {
                        throw CheckError(CheckPhase.Type, part.span, "duplicate assembly operand")
                    }
                }
            } else {
                positional.push(TemplateOperand(TemplateKind.Const, ordinal))
                auto_used.push(true)
                if named {
                    let identifier = parsed.tokens[part.tokens.begin as usize].identifier(bytes).or_panic()
                    if names.insert(take identifier, TemplateOperand(TemplateKind.Const, ordinal)).is_present() {
                        throw CheckError(CheckPhase.Type, part.span, "duplicate assembly operand")
                    }
                }
            }
        } else {
            throw CheckError(CheckPhase.Type, part.span, "unexpected assembly argument")
        }
    }
    if options.pure && !options.nomem && !readonly {
        throw CheckError(CheckPhase.Assembly, item.span, "pure assembly requires nomem or readonly")
    }
    if options.pure && outputs.is_empty() {
        throw CheckError(CheckPhase.Assembly, item.span, "pure assembly requires an observable output")
    }
    if options.nomem && readonly {
        throw CheckError(CheckPhase.Assembly, item.span, "nomem and readonly assembly options are mutually exclusive")
    }
    if noreturn && !outputs.is_empty() {
        throw CheckError(CheckPhase.Assembly, item.span, "noreturn assembly cannot declare outputs")
    }
    if templates.is_empty() { throw CheckError(CheckPhase.Assembly, item.span, "assembly requires at least one template") }
    var pieces = List<AssemblyPiece>()
    var used = take auto_used
    var next_positional = 0usize
    for template in 0usize..templates.len() {
        let span = templates[template]
        if template != 0usize { pieces.push(AssemblyPiece.Byte(b'\n')) }
        var diagnostics = Diagnostics()
        let present(contents) = take constant_text(text(bytes, span), span, mut diagnostics, true) else {
            throw CheckError(CheckPhase.Parse, span, "invalid assembly template text")
        }
        next_positional = try operand_template(contents.as_slice(), names, positional, next_positional, mut used, mut pieces, raw, item.span)
    }
    for used_operand in used.as_slice() {
        if !used_operand { throw CheckError(CheckPhase.Type, item.span, "unused assembly operand") }
    }
    Assembly(take pieces, take inputs, take outputs, options, readonly, noreturn, att_syntax, raw, naked,
        take constants, take symbols, take input_classes, take output_classes, take clobber_abis)
}
