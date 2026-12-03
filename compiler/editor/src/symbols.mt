import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import mettle_syntax.{ Kind, NodeKind, Token, parse, tokenize }

pub copy enum SymbolKind {
    Function, Type, Union, Enumeration, Interface, Alias, Static, Constant, Module,
    Implementation, Field, Variant, Parameter, Local
}

pub type Symbol {
    pub kind: SymbolKind
    pub name: List<u8>
    pub detail: List<u8>
    pub begin: usize
    pub end: usize
    pub name_begin: usize
    pub name_end: usize
    pub parent: usize?
    pub scope_begin: usize
    pub scope_end: usize
}

extend SymbolKind {
    pub fn scoped(): bool {
        (self as u32) == (SymbolKind.Parameter as u32) || (self as u32) == (SymbolKind.Local as u32)
    }

    pub fn lsp_kind(parent: SymbolKind?): usize {
        match self {
            SymbolKind.Function => {
                if let present(owner) = parent {
                    if (owner as u32) != (SymbolKind.Module as u32) && (owner as u32) != (SymbolKind.Function as u32) {
                        return 6usize
                    }
                }
                12usize
            },
            SymbolKind.Type | SymbolKind.Union => 23usize,
            SymbolKind.Enumeration => 10usize,
            SymbolKind.Interface => 11usize,
            SymbolKind.Alias => 5usize,
            SymbolKind.Static | SymbolKind.Parameter | SymbolKind.Local => 13usize,
            SymbolKind.Constant => 14usize,
            SymbolKind.Module => 2usize,
            SymbolKind.Implementation => 3usize,
            SymbolKind.Field => 8usize,
            SymbolKind.Variant => 22usize
        }
    }
}

copy type Body { owner: usize; open: usize; close: usize }
type Builder<region r> {
    bytes: read [u8] from r
    tokens: List<Token>
    pairs: List<usize>
    symbols: List<Symbol>
    groups: List<usize>
    bodies: List<Body>
    header_end: usize
}

fn modifier(read name: [u8]): bool {
    for word in ["pub", "internal", "copy", "unsafe", "extern", "const", "static",
        "async", "mut", "read", "take"] {
        if word.as_bytes() == name { return true }
    }
    false
}

fn reserved(read name: [u8]): bool {
    for word in ["fn", "type", "copy", "let", "var", "read", "mut", "take", "if", "else", "while", "loop",
        "break", "continue", "return", "true", "false", "pub", "enum", "interface", "throws", "throw",
        "try", "capture", "match", "none", "present", "success", "failure", "async", "await", "for", "in",
        "module", "import", "unsafe", "extern", "static", "const", "init", "drop", "heap", "shared", "weak",
        "local", "pinned", "as", "alias", "label", "union", "where", "region", "implements", "receiver",
        "macro", "internal", "_"] {
        if word.as_bytes() == name { return true }
    }
    false
}

fn item_kind(read name: [u8]): SymbolKind? {
    if "fn".as_bytes() == name { present(SymbolKind.Function) }
    else if "type".as_bytes() == name { present(SymbolKind.Type) }
    else if "union".as_bytes() == name { present(SymbolKind.Union) }
    else if "enum".as_bytes() == name { present(SymbolKind.Enumeration) }
    else if "interface".as_bytes() == name { present(SymbolKind.Interface) }
    else if "alias".as_bytes() == name { present(SymbolKind.Alias) }
    else if "static".as_bytes() == name { present(SymbolKind.Static) }
    else if "const".as_bytes() == name { present(SymbolKind.Constant) }
    else if "module".as_bytes() == name { present(SymbolKind.Module) }
    else if "extend".as_bytes() == name { present(SymbolKind.Implementation) }
    else { none }
}

extend Builder {
    fn token(i: usize): read [u8] from self {
        let span = self.tokens[i].span
        read self.bytes[span.begin as usize..span.end as usize]
    }

    fn at(i: usize, read spelling: [u8]): bool {
        i < self.tokens.len() && self.token(i) == spelling
    }

    fn word(i: usize): bool { i < self.tokens.len() && self.tokens[i].kind.is(Kind.Word) }

    fn nameable(i: usize): bool { self.word(i) && !reserved(self.token(i)) }

    fn opener(i: usize): bool {
        self.at(i, "(".as_bytes()) || self.at(i, "[".as_bytes()) || self.at(i, "{".as_bytes())
    }

    fn closer(i: usize): bool {
        self.at(i, ")".as_bytes()) || self.at(i, "]".as_bytes()) || self.at(i, "}".as_bytes())
    }

    fn newline(i: usize): bool { self.tokens[i].kind.is(Kind.Newline) }

    fn separator(i: usize): bool { self.newline(i) || self.at(i, ";".as_bytes()) }

    fn begin(i: usize): usize {
        if i < self.tokens.len() { self.tokens[i].span.begin as usize } else { self.bytes.len() }
    }

    fn end_before(i: usize, floor: usize): usize {
        self.tokens[if i > floor { i - 1 } else { floor }].span.end as usize
    }

    fn close_offset(i: usize): usize { self.begin(self.pairs[i]) }

    fn parent(): usize? {
        if self.bodies.is_empty() { none } else { present(self.bodies[self.bodies.len() - 1].owner) }
    }

    fn squeeze(begin: usize, end: usize): List<u8> {
        var result = List<u8>()
        var gap = false
        for i in begin..end {
            let byte = self.bytes[i]
            if " \t\r\n".as_bytes().contains(byte) {
                gap = !result.is_empty()
            } else {
                if gap { result.push(b' ') }
                gap = false
                result.push(byte)
            }
        }
        if result.len() > 240 {
            var cut = 240usize
            while cut != 0 && (result[cut] & 0xc0u8) == 0x80u8 { cut -= 1 }
            result.truncate(cut)
            result.extend_from_slice("...".as_bytes())
        }
        result
    }

    fn statement_end(from: usize, commas: bool): usize {
        var i = from
        while i < self.tokens.len() {
            if self.opener(i) {
                let pair = self.pairs[i]
                if pair >= self.tokens.len() { return self.tokens.len() }
                i = pair + 1
            } else {
                if self.separator(i) || self.closer(i) || commas && self.at(i, ",".as_bytes()) { return i }
                i += 1
            }
        }
        i
    }

    fn body_start(from: usize): (usize, usize) {
        let n = self.tokens.len()
        var i = from
        while i < n {
            if self.at(i, "{".as_bytes()) { return (i, i) }
            if self.opener(i) {
                let pair = self.pairs[i]
                if pair == n { break }
                i = pair + 1
            } else {
                if self.separator(i) || self.closer(i) { return (n, i) }
                i += 1
            }
        }
        (n, n)
    }

    mut fn binding(kind: SymbolKind, name: usize, begin: usize, end: usize,
        scope_begin: usize, scope_end: usize, parent: usize?): Unit {
        var text = with_capacity<u8>(self.token(name).len())
        text.extend_from_slice(self.token(name))
        var detail = List<u8>()
        if (kind as u32) == (SymbolKind.Parameter as u32) {
            detail.extend_from_slice("(parameter) ".as_bytes())
        }
        detail.extend_from_slice(self.squeeze(begin, end).as_slice())
        let name_begin = self.begin(name)
        let name_end = self.tokens[name].span.end as usize
        self.symbols.push(Symbol(kind, take text, take detail, begin, end, name_begin, name_end,
            parent, scope_begin, scope_end))
    }

    mut fn parameters(owner: usize, name: usize, body: usize): Unit {
        let n = self.tokens.len()
        var p = name + 1
        if self.at(p, "<".as_bytes()) {
            var depth = 0i32
            while p < n && !self.at(p, "{".as_bytes()) {
                if self.at(p, "<".as_bytes()) { depth += 1 }
                else if self.at(p, ">".as_bytes()) { depth -= 1 }
                else if self.at(p, ">>".as_bytes()) { depth -= 2 }
                p += 1
                if depth <= 0 { break }
            }
        }
        if !self.at(p, "(".as_bytes()) || self.pairs[p] >= n { return }
        let close = self.pairs[p]
        var q = p + 1
        while q < close {
            if self.opener(q) {
                if self.pairs[q] >= n { return }
                q = self.pairs[q] + 1
            } else {
                if self.nameable(q) && self.at(q + 1, ":".as_bytes()) {
                    let prefix = self.token(q - 1)
                    let start = if prefix == "read".as_bytes() || prefix == "mut".as_bytes() || prefix == "take".as_bytes() {
                        q - 1
                    } else { q }
                    self.binding(SymbolKind.Parameter, q, self.begin(start),
                        self.end_before(self.statement_end(q, true), q), self.begin(body),
                        self.close_offset(body), present(owner))
                }
                q += 1
            }
        }
    }

    mut fn item(i: usize): bool {
        let present(kind) = item_kind(self.token(i)) else { return false }
        let implementation = (kind as u32) == (SymbolKind.Implementation as u32)
        let value = (kind as u32) == (SymbolKind.Static as u32) || (kind as u32) == (SymbolKind.Constant as u32)
        var name = if implementation { i } else { i + 1 }
        if value {
            if self.at(name, "fn".as_bytes()) { return false }
            while self.at(name, "mut".as_bytes()) || self.at(name, "var".as_bytes()) { name += 1 }
        }
        if !implementation && !self.nameable(name) { return false }
        var first = i
        while first != 0 && self.word(first - 1) {
            if !modifier(self.token(first - 1)) &&
                !(first > 1 && self.at(first - 1, "parent".as_bytes()) && self.at(first - 2, "pub".as_bytes())) { break }
            first -= 1
        }
        let n = self.tokens.len()
        let (body, stop) = if value || (kind as u32) == (SymbolKind.Alias as u32) {
            (n, self.statement_end(name, false))
        } else { self.body_start(name + 1) }
        let end = if body == n { self.end_before(stop, name) }
            else if self.pairs[body] < n { self.tokens[self.pairs[body]].span.end as usize }
            else { self.bytes.len() }
        let begin = self.begin(first)
        let detail = self.squeeze(begin, if body < n { self.begin(body) } else { end })
        var title = List<u8>()
        if implementation { title.extend_from_slice(detail.as_slice()) }
        else { title.extend_from_slice(self.token(name)) }
        let id = self.symbols.len()
        let parent = self.parent()
        self.symbols.push(Symbol(kind, take title, take detail, begin, end, self.begin(name),
            self.tokens[name].span.end as usize, parent, 0usize, 0usize))
        if stop > self.header_end { self.header_end = stop }
        if body < n {
            if (kind as u32) == (SymbolKind.Function as u32) { self.parameters(id, name, body) }
            let close = self.pairs[body]
            self.bodies.push(Body(id, body, close))
        }
        true
    }

    mut fn member(i: usize, body: Body): Unit {
        let kind = self.symbols[body.owner].kind
        let field = (kind as u32) == (SymbolKind.Type as u32) || (kind as u32) == (SymbolKind.Union as u32)
        if !field && (kind as u32) != (SymbolKind.Enumeration as u32) || !self.nameable(i) { return }
        if !(self.at(i - 1, "{".as_bytes()) || self.at(i - 1, ",".as_bytes()) || self.separator(i - 1) ||
            self.at(i - 1, "pub".as_bytes()) || self.at(i - 1, "internal".as_bytes())) { return }
        if field && !self.at(i + 1, ":".as_bytes()) { return }
        self.binding(if field { SymbolKind.Field } else { SymbolKind.Variant }, i, self.begin(i),
            self.end_before(self.statement_end(i, true), i), 0usize, 0usize, present(body.owner))
    }

    fn enclosing_block_end(): usize {
        var i = self.groups.len()
        while i != 0 {
            i -= 1
            let open = self.groups[i]
            if self.at(open, "{".as_bytes()) { return self.close_offset(open) }
        }
        self.bytes.len()
    }

    mut fn local_binding(i: usize): Unit {
        var previous = i
        while previous != 0 && self.newline(previous - 1) { previous -= 1 }
        if previous != 0 && (self.at(previous - 1, "if".as_bytes()) ||
            self.at(previous - 1, "while".as_bytes()) || self.at(previous - 1, ",".as_bytes())) { return }
        let name = i + 1
        let stop = self.statement_end(i, false)
        let scope_end = self.enclosing_block_end()
        let begin = self.begin(i)
        let end = self.end_before(stop, i)
        let scope = self.begin(stop)
        let parent = self.parent()
        if self.nameable(name) {
            self.binding(SymbolKind.Local, name, begin, end, scope, scope_end, parent)
        } else if self.at(name, "(".as_bytes()) && self.pairs[name] < self.tokens.len() {
            for j in name + 1..self.pairs[name] {
                if self.nameable(j) && (self.at(j - 1, "(".as_bytes()) || self.at(j - 1, ",".as_bytes())) &&
                    (self.at(j + 1, ",".as_bytes()) || self.at(j + 1, ")".as_bytes())) {
                    self.binding(SymbolKind.Local, j, begin, end, scope, scope_end, parent)
                }
            }
        }
    }

    mut fn loop_binding(i: usize): Unit {
        let n = self.tokens.len()
        var end = i + 1
        while end < n && !self.at(end, "in".as_bytes()) {
            if self.at(end, "{".as_bytes()) || self.separator(end) { return }
            end += 1
        }
        if end == n { return }
        let (body, _) = self.body_start(end + 1)
        if body == n { return }
        let begin = self.begin(i)
        let scope = self.begin(body)
        let scope_end = self.close_offset(body)
        let parent = self.parent()
        for j in i + 1..end {
            if self.nameable(j) && (j == i + 1 || self.at(j - 1, "(".as_bytes()) || self.at(j - 1, ",".as_bytes())) &&
                (j + 1 == end || self.at(j + 1, ",".as_bytes()) || self.at(j + 1, ")".as_bytes())) {
                self.binding(SymbolKind.Local, j, begin, scope, scope, scope_end, parent)
            }
        }
    }

    mut fn build(): Unit {
        let n = self.tokens.len()
        for i in 0usize..n {
            if self.opener(i) { self.groups.push(i) }
            else if self.closer(i) {
                let present(open) = take self.groups.pop() else { continue }
                self.pairs[open] = i
            }
        }
        self.groups.clear()
        for i in 0usize..n {
            while !self.bodies.is_empty() && i > self.bodies[self.bodies.len() - 1].close {
                let _ = self.bodies.pop()
            }
            if self.opener(i) { self.groups.push(i); continue }
            if self.closer(i) { let _ = self.groups.pop(); continue }
            if !self.word(i) || i != 0 && (self.at(i - 1, ".".as_bytes()) || self.at(i - 1, "?.".as_bytes())) { continue }
            if self.item(i) { continue }
            if self.at(i, "let".as_bytes()) || self.at(i, "var".as_bytes()) { self.local_binding(i); continue }
            if self.at(i, "for".as_bytes()) { self.loop_binding(i); continue }
            if i >= self.header_end && !self.bodies.is_empty() && !self.groups.is_empty() {
                let body = self.bodies[self.bodies.len() - 1]
                if self.groups[self.groups.len() - 1] == body.open { self.member(i, body) }
            }
        }
    }
}

fn build_index<region r>(read bytes: [u8] from r): Builder<region r> {
    let lexed = tokenize(bytes, 0u32)
    var tokens = List<Token>()
    for token in lexed.tokens.as_slice() {
        if !token.kind.is(Kind.Space) && !token.kind.is(Kind.Comment) && !token.kind.is(Kind.End) {
            let piece = token
            tokens.push(piece)
        }
    }
    let n = tokens.len()
    var pairs = with_capacity<usize>(n)
    for _ in 0usize..n { let missing = n; pairs.push(missing) }
    var builder = Builder(read bytes, take tokens, take pairs, List<Symbol>(), List<usize>(), List<Body>(), 0usize)
    builder.build()
    builder
}

pub fn document_symbols(read bytes: [u8]): List<Symbol> {
    let builder = build_index(bytes)
    take builder.symbols
}

pub parent type CallSignatures { pub details: List<List<u8>>; pub active: usize }

extend Builder {
    fn call_at(offset: usize): (usize, usize)? {
        let n = self.tokens.len()
        var open = n
        while open != 0 {
            open -= 1
            if open == 0 || !self.at(open, "(".as_bytes()) || self.begin(open) >= offset ||
                self.pairs[open] < n && self.begin(self.pairs[open]) < offset { continue }
            var callee = open - 1
            if self.at(callee, ">".as_bytes()) || self.at(callee, ">>".as_bytes()) {
                var depth = 0i32
                loop {
                    if self.at(callee, ">".as_bytes()) { depth += 1 }
                    else if self.at(callee, ">>".as_bytes()) { depth += 2 }
                    else if self.at(callee, "<".as_bytes()) { depth -= 1 }
                    if depth <= 0 || callee == 0 { break }
                    callee -= 1
                }
                if callee != 0 && self.at(callee, "<".as_bytes()) { callee -= 1 }
            }
            if !self.nameable(callee) { continue }
            var active = 0usize
            var i = open + 1
            while i < n && self.begin(i) < offset {
                if self.opener(i) {
                    let pair = self.pairs[i]
                    if pair == n { break }
                    if self.begin(pair) < offset { i = pair }
                } else if self.at(i, ",".as_bytes()) { active += 1 }
                i += 1
            }
            return present((callee, active))
        }
        none
    }
}

pub parent fn call_signatures(read bytes: [u8], offset: usize): CallSignatures? {
    let builder = build_index(bytes)
    let present((callee, active)) = builder.call_at(offset) else { return none }
    let spelling = builder.token(callee)
    var details = List<List<u8>>()
    for symbol in builder.symbols.as_slice() {
        if (symbol.kind as u32) == (SymbolKind.Function as u32) && symbol.name.as_slice() == spelling {
            details.push(name_bytes(symbol.detail.as_slice()))
        }
    }
    if details.is_empty() { return none }
    present(CallSignatures(take details, active))
}

pub parent copy enum SymbolRole { Declaration, Lexical, Member, Label }
pub parent copy type Occurrence { pub begin: usize; pub end: usize; pub role: SymbolRole; pub target: usize? }
pub parent type SymbolIndex {
    pub symbols: List<Symbol>
    pub uses: List<Occurrence>
    names: Map<List<u8>, List<usize>>
}

pub parent copy enum LocalRenameError { Unsupported, InvalidName, DuplicateBinding, ChangesBinding }

pub parent fn valid_rename_identifier(read name: [u8]): bool {
    if name.is_empty() || reserved(name) || name[0usize] == b'`' { return false }
    let lexed = tokenize(name, 0u32)
    lexed.diagnostics.error_count == 0 && !lexed.tokens.is_empty() &&
        lexed.tokens[0usize].kind.is(Kind.Word) && lexed.tokens[0usize].span.end as usize == name.len()
}

fn name_bytes(read bytes: [u8]): List<u8> {
    var name = with_capacity<u8>(bytes.len())
    name.extend_from_slice(bytes)
    name
}

pub parent fn lexical_index(read bytes: [u8]): SymbolIndex {
    let builder = build_index(bytes)
    var declarations = Map<usize, usize>()
    var names = Map<List<u8>, List<usize>>()
    for i in 0usize..builder.symbols.len() {
        let item = read builder.symbols[i]
        let index = i
        let _ = declarations.insert(item.name_begin, index)
        let key = name_bytes(item.name.as_slice())
        let bucket = names.entry(take key).or_insert(List<usize>())
        bucket.push(i)
    }
    var uses = List<Occurrence>()
    for i in 0usize..builder.tokens.len() {
        if !builder.nameable(i) { continue }
        let begin = builder.begin(i)
        let end = builder.tokens[i].span.end as usize
        var role = SymbolRole.Lexical
        var candidate: usize? = none
        if let present(id) = declarations.get(begin) {
            role = SymbolRole.Declaration
            candidate = present(*id)
        } else if i != 0 && (builder.at(i - 1, ".".as_bytes()) || builder.at(i - 1, "?.".as_bytes())) {
            role = SymbolRole.Member
        } else if builder.at(i + 1, ":".as_bytes()) || i != 0 && builder.at(i - 1, "label".as_bytes()) {
            role = SymbolRole.Label
        } else if let present(bucket) = names.get(name_bytes(builder.token(i))) {
            var scope = 0usize
            for id in bucket.as_slice() {
                let item = read builder.symbols[id]
                if !item.kind.scoped() || item.scope_begin > begin || begin >= item.scope_end { continue }
                if !candidate.is_present() || item.scope_begin > scope {
                    candidate = present(id)
                    scope = item.scope_begin
                }
            }
        }
        uses.push(Occurrence(begin, end, role, candidate))
    }
    SymbolIndex(take builder.symbols, take uses, take names)
}

extend SymbolIndex {
    pub parent fn occurrence(offset: usize): Occurrence? {
        var low = 0usize
        var high = self.uses.len()
        while low < high {
            let middle = low + (high - low) / 2
            if self.uses[middle].begin <= offset { low = middle + 1 } else { high = middle }
        }
        if low != 0 && offset <= self.uses[low - 1].end { present(self.uses[low - 1]) } else { none }
    }

    pub parent fn top_level(id: usize): bool {
        let present(parent) = self.symbols[id].parent else { return true }
        (self.symbols[parent].kind as u32) == (SymbolKind.Module as u32)
    }

    pub parent fn targets(read bytes: [u8], use: Occurrence): List<usize> {
        var targets = List<usize>()
        if let SymbolRole.Label = use.role { return targets }
        if let present(index) = use.target {
            targets.push(index)
            return targets
        }
        let key = name_bytes(read bytes[use.begin..use.end])
        let present(candidates) = self.names.get(key) else { return targets }
        for id in candidates.as_slice() {
            let kind = self.symbols[id].kind
            if kind.scoped() || (kind as u32) == (SymbolKind.Implementation as u32) { continue }
            if let SymbolRole.Lexical = use.role, !self.top_level(id) { continue }
            let index = id
            targets.push(index)
        }
        targets
    }

    pub parent fn local_rename(read bytes: [u8], target: usize, read replacement: [u8]): List<Occurrence> throws LocalRenameError {
        let item = read self.symbols[target]
        if (item.kind as u32) != (SymbolKind.Local as u32) { throw LocalRenameError.Unsupported }
        let parsed = parse(bytes, 0u32)
        if parsed.diagnostics.error_count != 0 { throw LocalRenameError.Unsupported }
        for node in parsed.nodes.as_slice() {
            if node.span.end as usize <= item.begin || node.span.begin as usize >= item.scope_end { continue }
            if node.kind.is(NodeKind.Closure) || node.kind.is(NodeKind.MacroInvocation) ||
                node.kind.is(NodeKind.MacroDefinition) || node.kind.is(NodeKind.Import) ||
                node.kind.is(NodeKind.Attribute) || node.kind.is(NodeKind.Assembly) || node.kind.is(NodeKind.Arm) ||
                node.kind.is(NodeKind.Condition) || node.kind.is(NodeKind.Interpolation) ||
                node.kind.is(NodeKind.PatternAt) || node.kind.is(NodeKind.PatternOr) || node.kind.is(NodeKind.PatternArray) ||
                node.kind.is(NodeKind.PatternProduct) || node.kind.is(NodeKind.PatternVariant) {
                throw LocalRenameError.Unsupported
            }
            if node.kind.is(NodeKind.TypeName) {
                let begin = node.span.begin as usize
                let name = read bytes[begin..node.span.end as usize]
                if name == item.name.as_slice() || name == replacement { throw LocalRenameError.Unsupported }
            }
        }
        var edits = List<Occurrence>()
        if replacement.is_empty() { return edits }
        if !valid_rename_identifier(replacement) { throw LocalRenameError.InvalidName }
        let current = item.name.as_slice()
        let collision = !(current == replacement)
        var shadowing = List<usize>()
        if collision {
            if let present(bucket) = self.names.get(name_bytes(replacement)) {
                for id in bucket.as_slice() {
                    let other = read self.symbols[id]
                    if !other.kind.scoped() { continue }
                    if other.scope_begin == item.scope_begin && other.scope_end == item.scope_end {
                        throw LocalRenameError.DuplicateBinding
                    }
                    let index = id
                    shadowing.push(index)
                }
            }
        }
        for use in self.uses.as_slice() {
            let matches = use.target == present(target)
            if collision && use.begin >= item.scope_begin && use.begin < item.scope_end {
                if let SymbolRole.Lexical = use.role {
                    let spelling = read bytes[use.begin..use.end]
                    if matches || spelling == replacement {
                        var visible = target
                        for id in shadowing.as_slice() {
                            let other = read self.symbols[id]
                            if other.scope_begin <= use.begin && use.begin < other.scope_end &&
                                other.scope_begin > self.symbols[visible].scope_begin { visible = id }
                        }
                        if use.target != present(visible) { throw LocalRenameError.ChangesBinding }
                    }
                }
            }
            if matches {
                let site = use
                edits.push(site)
            }
        }
        edits
    }
}

@test
fn retains_nested_symbols_in_incomplete_source(): Unit {
    let text = "module nested {\n  type Thing { value: i32 }\n  fn incomplete(x: i32) {\n"
    let symbols = document_symbols(text.as_bytes())
    assert(symbols.len() == 5 && symbols[0usize].end == text.as_bytes().len(), "open declarations lost their ranges")
    assert(symbols[1usize].parent == present(0usize) && symbols[2usize].parent == present(1usize) &&
        symbols[2usize].name.as_slice() == "value".as_bytes(), "nested product field was not indexed")
    assert(symbols[3usize].name.as_slice() == "incomplete".as_bytes() && symbols[4usize].kind.scoped(),
        "function and parameter were not indexed separately")
}
