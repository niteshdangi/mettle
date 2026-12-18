import alloc.hash_map.Map
import alloc.vec.List
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode, constant_text }
import nylon_types.{ AssemblyOperand, AssemblyOptions, AssemblyPiece, AssemblyRegister, Scalar }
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
            AssemblyRegister.General => if modifier == b'l' || modifier == b'c' { b'b' } else if modifier == b'x' { b'w' }
                else if modifier == b'r' { b'q' } else { modifier },
            AssemblyRegister.Vector => if modifier == b'b' || modifier == b'h' || modifier == b's' || modifier == b'd' ||
                modifier == b'q' || modifier == b'v' || modifier == b'w' || modifier == b'x' { modifier } else { 0u8 },
            _ => modifier
        }
    }

    pub fn accepts_scalar(scalar: Scalar): bool {
        let width = scalar.integer_width()
        match self {
            RegisterClass.GeneralByte => width == 8u32 || scalar.is(Scalar.Bool),
            RegisterClass.General | RegisterClass.GeneralAbcd =>
                (width >= 16u32 && width <= 64u32) || scalar.is(Scalar.Char) || scalar.is(Scalar.Bool) || scalar.is_float(),
            _ => (width >= 8u32 && width <= 128u32) || scalar.is(Scalar.Char) || scalar.is(Scalar.Bool) || scalar.is_float()
        }
    }

    pub fn discard_scalar(): Scalar? {
        match self {
            RegisterClass.General | RegisterClass.GeneralAbcd => present(Scalar.I64),
            RegisterClass.GeneralByte => present(Scalar.I8),
            RegisterClass.Xmm => present(Scalar.I128),
            _ => none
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

copy enum TemplateKind { Input(usize, RegisterClass), Output(usize, RegisterClass), Discard, Const, Sym }
copy type TemplateOperand { kind: TemplateKind; ordinal: usize; explicit: bool }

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

fn malformed_x86_register(read reg: [u8]): bool {
    let reg = read reg[..]
    if starts_with(reg, b"xmm") || starts_with(reg, b"ymm") || starts_with(reg, b"zmm") ||
        starts_with(reg, b"mm") || starts_with(reg, b"tmm") || starts_with(reg, b"st") {
        return true
    }
    if reg.len() >= 2usize && (reg[0usize] == b'r' || reg[0usize] == b'k') &&
        reg[1usize] >= b'0' && reg[1usize] <= b'9' {
        return true
    }
    false
}

fn is_decimal_digits(read bytes: [u8]): bool {
    if bytes.is_empty() { return false }
    for byte in bytes {
        if byte < b'0' || byte > b'9' { return false }
    }
    true
}

fn parse_decimal(read bytes: [u8]): usize? {
    if bytes.is_empty() { return none }
    var value = 0usize
    for byte in bytes {
        if byte < b'0' || byte > b'9' { return none }
        let present(shifted) = value.checked_mul(10usize) else { return none }
        let present(next) = shifted.checked_add((byte - b'0') as usize) else { return none }
        value = next
    }
    present(value)
}

fn operand_template(read bytes: [u8], read names: Map<List<u8>, TemplateOperand>, read positional: List<TemplateOperand>,
    mut next_positional: usize, mut used: List<bool>, mut pieces: List<AssemblyPiece>, raw: bool, span: Span,
    target: nylon_types.target.Target): usize throws CheckError {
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
                } else if is_decimal_digits(selector) {
                    let present(idx) = parse_decimal(selector) else {
                        throw CheckError(CheckPhase.Type, span, "positional assembly template operand out of range")
                    }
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
                if operand.explicit && !target.is_aarch64() {
                    throw CheckError(CheckPhase.Assembly, span, "explicit assembly registers cannot appear in template placeholders")
                }
                match operand.kind {
                    TemplateKind.Input(input_idx, reg) => {
                        let accepted = if target.is_aarch64() { aarch64_modifier(reg, modifier) } else { reg.accepts_modifier(modifier) }
                        if !accepted {
                            throw CheckError(CheckPhase.Assembly, span, "unsupported native assembly register modifier")
                        }
                        pieces.push(AssemblyPiece.Operand(AssemblyOperand.Input(input_idx), if target.is_aarch64() { modifier } else { reg.to_piece_modifier(modifier) }))
                    },
                    TemplateKind.Output(output_idx, reg) => {
                        let accepted = if target.is_aarch64() { aarch64_modifier(reg, modifier) } else { reg.accepts_modifier(modifier) }
                        if !accepted {
                            throw CheckError(CheckPhase.Assembly, span, "unsupported native assembly register modifier")
                        }
                        pieces.push(AssemblyPiece.Operand(AssemblyOperand.Output(output_idx), if target.is_aarch64() { modifier } else { reg.to_piece_modifier(modifier) }))
                    },
                    TemplateKind.Discard => {
                        throw CheckError(CheckPhase.Assembly, span, "discarded assembly register class is unsupported")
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

fn aarch64_modifier(reg: RegisterClass, modifier: u8): bool {
    if modifier == 0u8 { return true }
    if reg.to_assembly_register().is_vector() {
        modifier == b'b' || modifier == b'h' || modifier == b's' || modifier == b'd' || modifier == b'q' || modifier == b'v'
    } else { modifier == b'w' || modifier == b'x' }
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
    abi == b"C" || abi == b"sysv64" || abi == b"system"
}

// The x86-64 register an explicit name occupies: general registers 0..16 (rax rbx rcx rdx rsi rdi rbp rsp r8..r15),
// rip 16, vector v0..v31 at 100, k0..k7 at 200, mm at 300, tmm at 400, st(i) at 500; none for an unknown name.
fn canonical_register(read reg: [u8]): u32? {
    let reg = read reg[..]
    if reg == b"rax" || reg == b"eax" || reg == b"ax" || reg == b"al" || reg == b"ah" { return present(0u32) }
    if reg == b"rbx" || reg == b"ebx" || reg == b"bx" || reg == b"bl" || reg == b"bh" { return present(1u32) }
    if reg == b"rcx" || reg == b"ecx" || reg == b"cx" || reg == b"cl" || reg == b"ch" { return present(2u32) }
    if reg == b"rdx" || reg == b"edx" || reg == b"dx" || reg == b"dl" || reg == b"dh" { return present(3u32) }
    if reg == b"rsi" || reg == b"esi" || reg == b"si" || reg == b"sil" { return present(4u32) }
    if reg == b"rdi" || reg == b"edi" || reg == b"di" || reg == b"dil" { return present(5u32) }
    if reg == b"rbp" || reg == b"ebp" || reg == b"bp" || reg == b"bpl" { return present(6u32) }
    if reg == b"rsp" || reg == b"esp" || reg == b"sp" || reg == b"spl" { return present(7u32) }
    if reg == b"rip" || reg == b"eip" || reg == b"ip" { return present(16u32) }
    if reg.len() >= 2usize && reg[0usize] == b'r' && reg[1usize] != b'0' {
        var end = reg.len()
        let last = reg[end - 1usize]
        if last == b'b' || last == b'w' || last == b'd' { end -= 1usize }
        if let present(number) = parse_decimal(read reg[1usize..end]), number >= 8usize && number < 16usize {
            return present(number as u32)
        }
    }
    if reg.len() >= 4usize && reg[3usize] != b'0' || reg.len() == 4usize {
        if starts_with(reg, b"xmm") || starts_with(reg, b"ymm") || starts_with(reg, b"zmm") {
            if let present(number) = parse_decimal(read reg[3usize..]), number < 32usize {
                return present(100u32 + number as u32)
            }
        }
    }
    if reg.len() == 2usize && reg[0usize] == b'k' && reg[1usize] >= b'0' && reg[1usize] <= b'7' {
        return present(200u32 + (reg[1usize] - b'0') as u32)
    }
    if reg.len() == 3usize && reg[0usize] == b'm' && reg[1usize] == b'm' && reg[2usize] >= b'0' && reg[2usize] <= b'7' {
        return present(300u32 + (reg[2usize] - b'0') as u32)
    }
    if reg.len() == 4usize && starts_with(reg, b"tmm") && reg[3usize] >= b'0' && reg[3usize] <= b'7' {
        return present(400u32 + (reg[3usize] - b'0') as u32)
    }
    if reg.len() == 5usize && starts_with(reg, b"st(") && reg[3usize] >= b'0' && reg[3usize] <= b'7' && reg[4usize] == b')' {
        return present(500u32 + (reg[3usize] - b'0') as u32)
    }
    none
}

fn aarch64_register(read reg: [u8]): (u32, bool)? {
    if reg.len() < 2usize || reg.len() > 3usize { return none }
    let kind = reg[0usize]
    if kind != b'x' && kind != b'w' && kind != b'v' && kind != b'b' && kind != b'h' &&
        kind != b's' && kind != b'd' && kind != b'q' { return none }
    let present(number) = parse_decimal(read reg[1usize..]) else { return none }
    let vector = kind == b'v' || kind == b'b' || kind == b'h' || kind == b's' || kind == b'd' || kind == b'q'
    if number > if vector { 31usize } else { 30usize } { return none }
    if number == 0usize && reg.len() != 2usize { return none }
    present((number as u32, vector))
}

copy type RegisterRequest { class: RegisterClass; register: u32?; input: bool; output: bool; late: bool; discarded: bool }

fn feature_available(read features: List<List<u8>>, read wanted: [u8]): bool {
    let wanted = read wanted[..]
    if wanted == b"sse" || wanted == b"sse2" { return true }
    for feature in features.as_slice() {
        let have = feature.as_slice()
        if have == wanted { return true }
        if wanted == b"avx" && (have == b"avx2" || have == b"avx512f" || have == b"avx512bw" || have == b"fma") { return true }
        if wanted == b"avx512f" && have == b"avx512bw" { return true }
    }
    false
}

fn assign_register(read candidates: List<List<u32>>, request: usize, mut assigned: Map<u32, usize>, mut visited: List<u32>): bool {
    for position in 0usize..candidates[request].len() {
        let candidate = candidates[request][position]
        var seen = false
        for prior in 0usize..visited.len() { if visited[prior] == candidate { seen = true; break } }
        if seen { continue }
        visited.push(candidate + 0u32)
        let holder: usize? = if let present(owner) = assigned.get(candidate + 0u32) { present(*owner) } else { none }
        let free = if let present(owner) = holder { assign_register(candidates, owner, mut assigned, mut visited) } else { true }
        if free {
            let _ = assigned.insert(candidate + 0u32, request)
            return true
        }
    }
    false
}

// The seed's x86-64 register rules: reserved and overlapping explicit registers, clobber-only classes,
// required target features, and whether each simultaneous phase fits the register inventory.
fn validate_registers(read requests: List<RegisterRequest>, read features: List<List<u8>>, span: Span): Unit throws CheckError {
    var candidates = List<List<u32>>()
    var before = List<bool>()
    var after = List<bool>()
    for index in 0usize..requests.len() {
        let request = requests[index]
        var clobber_only = false
        // 1 requires avx, 2 requires avx512f.
        var feature = 0u8
        if let present(register) = request.register {
            if register == 1u32 || register == 6u32 || register == 7u32 || register == 16u32 {
                throw CheckError(CheckPhase.Assembly, span, "reserved assembly register")
            }
            for earlier in 0usize..index {
                let other = requests[earlier]
                if other.register != present(register) { continue }
                let share = (request.input && !request.output && other.output && !other.input && other.late) ||
                    (request.output && !request.input && request.late && other.input && !other.output)
                if !share { throw CheckError(CheckPhase.Assembly, span, "conflicting assembly registers") }
            }
            if register >= 116u32 && register < 132u32 { feature = 2u8 }
            if register == 200u32 || register >= 300u32 { clobber_only = true }
        }
        match request.class {
            RegisterClass.X87 | RegisterClass.Mmx | RegisterClass.Tmm => {
                if request.register.is_none() {
                    throw CheckError(CheckPhase.Assembly, span, "clobber-only classes require an explicit register")
                }
                clobber_only = true
            },
            RegisterClass.Ymm => { if feature == 0u8 { feature = 1u8 } },
            RegisterClass.Zmm | RegisterClass.Kreg => { if feature == 0u8 { feature = 2u8 } },
            _ => {}
        }
        if clobber_only && !request.discarded {
            throw CheckError(CheckPhase.Assembly, span, "this register supports only discarded output clobbers")
        }
        let available = if feature == 1u8 { feature_available(features, b"avx") }
            else if feature == 2u8 { feature_available(features, b"avx512f") } else { true }
        if !available && (!request.discarded || request.register.is_none()) {
            if feature == 1u8 {
                throw CheckError(CheckPhase.Assembly, span, "unsupported assembly register: required feature 'avx'")
            }
            throw CheckError(CheckPhase.Assembly, span, "unsupported assembly register: required feature 'avx512f'")
        }
        if clobber_only { continue }
        var options = List<u32>()
        if let present(register) = request.register { options.push(register) }
        else {
            match request.class {
                RegisterClass.General | RegisterClass.GeneralAbcd | RegisterClass.GeneralByte => {
                    for register in 0u32..4u32 { options.push(register) }
                    if let RegisterClass.GeneralAbcd = request.class {} else {
                        options.push(4u32)
                        options.push(5u32)
                        options.push(6u32)
                        for register in 8u32..16u32 { options.push(register) }
                    }
                },
                RegisterClass.Kreg => { for register in 201u32..208u32 { options.push(register) } },
                RegisterClass.Zmm => { for register in 100u32..132u32 { options.push(register) } },
                RegisterClass.Xmm | RegisterClass.Ymm => { for register in 100u32..116u32 { options.push(register) } },
                _ => { continue }
            }
        }
        candidates.push(take options)
        before.push(request.input || (request.output && !request.late))
        after.push(request.output)
    }
    for phase in [true, false] {
        var assigned = Map<u32, usize>()
        for request in 0usize..candidates.len() {
            if !(if phase { before[request] } else { after[request] }) { continue }
            var visited = List<u32>()
            if !assign_register(candidates, request, mut assigned, mut visited) {
                throw CheckError(CheckPhase.Assembly, span, "assembly operands exceed the available register inventory")
            }
        }
    }
}

pub fn describe(read source: SourceFile, item: SyntaxNode, global_mode: bool = false,
    target: nylon_types.target.Target = nylon_types.target.hosted_target()): Assembly throws CheckError {
    try describe_with(source, item, global_mode, false, List<List<u8>>(), target)
}

// Describes an inline assembly block and validates its registers against the enclosing function's target features.
pub fn describe_checked(read source: SourceFile, item: SyntaxNode, read features: List<List<u8>>,
    target: nylon_types.target.Target = nylon_types.target.hosted_target()): Assembly throws CheckError {
    try describe_with(source, item, false, true, features, target)
}

fn describe_with(read source: SourceFile, item: SyntaxNode, global_mode: bool, validate: bool,
    read features: List<List<u8>>, target: nylon_types.target.Target = nylon_types.target.hosted_target()): Assembly throws CheckError {
    var requests = List<RegisterRequest>()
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
    var has_output = false
    var implicit_output = false
    var observable = false
    var options = AssemblyOptions(false, false, false, false, false, false, false)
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
                throw error.at(item.span)
            }
            if global_mode && (options.pure || options.nomem || readonly || options.nostack || options.preserves_flags || noreturn) {
                throw CheckError(CheckPhase.Type, part.span, "global_asm only supports att_syntax and raw options")
            }
            if target.is_aarch64() && att_syntax { throw CheckError(CheckPhase.Assembly, part.span, "AArch64 assembly does not support att_syntax") }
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
                if !valid_clobber_abi(abi_name.as_slice()) || (target.is_aarch64() && abi_name.as_slice() != b"C") {
                    throw CheckError(CheckPhase.Assembly, item.span, "unsupported assembly clobber ABI")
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
                let entry = TemplateOperand(kind, ordinal, false)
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
            var explicit_register: u32? = none
            var physical_vector = false
            let (class, explicit_reg) = if reg_inner.kind.is(NodeKind.Text) {
                var diagnostics = Diagnostics()
                let present(reg_text) = take constant_text(text(bytes, reg_inner.span), reg_inner.span, mut diagnostics, true) else {
                    throw CheckError(CheckPhase.Parse, reg_inner.span, "invalid explicit assembly register text")
                }
                if target.is_aarch64() {
                    if let present((number, vector)) = aarch64_register(reg_text.as_slice()) {
                        explicit_register = present(number)
                        physical_vector = vector
                    } else {
                        throw CheckError(CheckPhase.Assembly, item.span, "unknown AArch64 assembly register")
                    }
                } else {
                    explicit_register = canonical_register(reg_text.as_slice())
                }
                if explicit_register.is_none() && malformed_x86_register(reg_text.as_slice()) {
                    throw CheckError(CheckPhase.Assembly, item.span, "unknown assembly register")
                }
                if is_input && (reg_text.as_slice() == b"ah" || reg_text.as_slice() == b"bh" ||
                    reg_text.as_slice() == b"ch" || reg_text.as_slice() == b"dh") {
                    throw CheckError(CheckPhase.Assembly, item.span, "high-byte explicit assembly input registers are unsupported")
                }
                let explicit_class = if target.is_aarch64() && physical_vector { RegisterClass.Vector }
                    else { try explicit_register_class(reg_text.as_slice(), reg_inner.span) }
                (explicit_class, true)
            } else {
                let present(register_name) = parsed.tokens[reg_inner.tokens.begin as usize].identifier(bytes) else {
                    throw CheckError(CheckPhase.Type, register.span, "invalid assembly register specification")
                }
                let present(cls) = register_class_from_name(register_name.as_slice()) else {
                    throw CheckError(CheckPhase.Feature, register.span, "unsupported native assembly register class")
                }
                if target.is_aarch64() {
                    let supported = match cls {
                        RegisterClass.General => true,
                        RegisterClass.Vector => true,
                        RegisterClass.ScalarFloat => true,
                        RegisterClass.DoubleFloat => true,
                        RegisterClass.QuadFloat => true,
                        _ => false
                    }
                    if !supported { throw CheckError(CheckPhase.Assembly, register.span, "unsupported AArch64 assembly register class") }
                }
                (cls, false)
            }
            let reg_kind = if target.is_aarch64() {
                if let present(number) = explicit_register {
                    if physical_vector { AssemblyRegister.Aarch64Vector(number as u8) } else { AssemblyRegister.Aarch64General(number as u8) }
                } else if class.to_assembly_register().is_vector() { AssemblyRegister.Aarch64Vector(255u8) }
                else { AssemblyRegister.Aarch64General(255u8) }
            } else { class.to_assembly_register() }
            let expr_start = child_offset + 1u32
            if child_count <= expr_start {
                throw CheckError(CheckPhase.Parse, part.span, "assembly operand is missing value")
            }
            if is_output {
                has_output = true
                if !explicit_reg { implicit_output = true }
            }
            var tied_output: usize? = none
            var out_idx_opt: usize? = none
            if validate && (!explicit_reg || explicit_register.is_present()) {
                let out_pos = if is_input && child_count > expr_start + 1u32 { expr_start + 1u32 } else { expr_start }
                let discard_node = parsed.nodes[parsed.children[(part.children.begin + out_pos) as usize].index as usize]
                let discarded = is_output && !is_input && discard_node.kind.is(NodeKind.AssemblyDiscard)
                let late = mode == b"lateout" || mode == b"inlateout"
                requests.push(RegisterRequest(class, explicit_register, is_input, is_output, late, discarded))
            }
            if is_output {
                let out_pos = if is_input && child_count > expr_start + 1u32 { expr_start + 1u32 } else { expr_start }
                let out_id = parsed.children[(part.children.begin + out_pos) as usize]
                let out_node = parsed.nodes[out_id.index as usize]
                let discard = out_node.kind.is(NodeKind.AssemblyDiscard)
                if !discard {
                    observable = true
                }
                if !discard || (!explicit_reg && class.discard_scalar().is_present()) {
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
                let entry = TemplateOperand(kind, ordinal, explicit_reg)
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
                positional.push(TemplateOperand(TemplateKind.Discard, ordinal, explicit_reg))
                auto_used.push(raw || explicit_reg)
                if named {
                    let identifier = parsed.tokens[part.tokens.begin as usize].identifier(bytes).or_panic()
                    if names.insert(take identifier, TemplateOperand(TemplateKind.Discard, ordinal, explicit_reg)).is_present() {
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
    if options.pure && noreturn {
        throw CheckError(CheckPhase.Assembly, item.span, "pure assembly cannot combine with noreturn")
    }
    if options.pure && !observable {
        throw CheckError(CheckPhase.Assembly, item.span, "pure assembly requires an observable output")
    }
    if options.nomem && readonly {
        throw CheckError(CheckPhase.Assembly, item.span, "nomem and readonly assembly options are mutually exclusive")
    }
    if noreturn && has_output {
        throw CheckError(CheckPhase.Assembly, item.span, "noreturn assembly cannot declare outputs")
    }
    if !clobber_abis.is_empty() && implicit_output {
        throw CheckError(CheckPhase.Assembly, item.span, "clobber_abi requires explicit assembly output registers")
    }
    if templates.is_empty() { throw CheckError(CheckPhase.Assembly, item.span, "assembly requires at least one template") }
    if validate && !target.is_aarch64() { try validate_registers(requests, features, item.span) }
    if validate && target.is_aarch64() {
        for index in 0usize..requests.len() {
            let request = requests[index]
            if let present(register) = request.register {
                for earlier in 0usize..index {
                    let other = requests[earlier]
                    if other.register == present(register) && request.class.to_assembly_register().is_vector() == other.class.to_assembly_register().is_vector() {
                        let share = (request.input && !request.output && other.output && !other.input && other.late) ||
                            (request.output && !request.input && request.late && other.input && !other.output)
                        if !share { throw CheckError(CheckPhase.Assembly, item.span, "conflicting assembly registers") }
                    }
                }
            }
        }
        for phase in [true, false] {
            var general = 0usize
            var vector = 0usize
            for request in requests.as_slice() {
                if request.discarded || !(if phase { request.input || (request.output && !request.late) } else { request.output }) { continue }
                if request.class.to_assembly_register().is_vector() { vector += 1usize } else { general += 1usize }
            }
            if general > 31usize || vector > 32usize {
                throw CheckError(CheckPhase.Assembly, item.span, "assembly operands exceed the available register inventory")
            }
        }
    }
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
        next_positional = try operand_template(contents.as_slice(), names, positional, next_positional, mut used, mut pieces, raw, item.span, target)
    }
    if !raw {
        for used_operand in used.as_slice() {
            if !used_operand { throw CheckError(CheckPhase.Assembly, item.span, "unused assembly operand") }
        }
    }
    options.readonly = readonly
    options.noreturn = noreturn
    options.att_syntax = att_syntax
    Assembly(take pieces, take inputs, take outputs, options, readonly, noreturn, att_syntax, raw, naked,
        take constants, take symbols, take input_classes, take output_classes, take clobber_abis)
}
