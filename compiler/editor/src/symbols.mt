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

pub parent copy enum InitKind {
    None, Expr, UnwrapOptional, UnwrapSuccess, UnwrapFailure, LoopElement, TupleElement(usize)
}

pub parent type SymbolMeta {
    pub type_expr: List<u8>
    pub implements_types: List<List<u8>>
    pub generic_params: List<List<u8>>
    pub init_begin: usize
    pub init_end: usize
    pub init_kind: InitKind
    pub is_pub: bool
}

pub parent type ImportEntry {
    pub path: List<List<u8>>
    pub member: List<u8>?
    pub bound_name: List<u8>
    pub is_glob: bool
    pub is_pub: bool
    pub parent: usize?
    pub span_begin: usize
    pub span_end: usize
    pub path_offsets: List<(usize, usize)>
    pub member_begin: usize
    pub member_end: usize
}

pub parent type ModuleDecl {
    pub symbol_id: usize
    pub name: List<u8>
    pub parent: usize?
    pub is_external: bool
    pub is_pub: bool
}

pub parent copy type NamedArgSite {
    pub label_begin: usize
    pub label_end: usize
    pub callee_begin: usize
    pub callee_end: usize
    pub callee_name_begin: usize
    pub callee_name_end: usize
}

fn empty_meta(is_pub: bool): SymbolMeta {
    SymbolMeta(List<u8>(), List<List<u8>>(), List<List<u8>>(), 0usize, 0usize, InitKind.None, is_pub)
}

copy type Body { owner: usize; open: usize; close: usize }
type Builder<region r> {
    bytes: read [u8] from r
    tokens: List<Token>
    pairs: List<usize>
    rev_pairs: List<usize>
    symbols: List<Symbol>
    meta: List<SymbolMeta>
    imports: List<ImportEntry>
    modules: List<ModuleDecl>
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

    fn is_pub_before(i: usize): bool {
        var first = i
        while first != 0 && self.word(first - 1) {
            if self.at(first - 1, "pub".as_bytes()) || self.at(first - 1, "internal".as_bytes()) { return true }
            if !modifier(self.token(first - 1)) &&
                !(first > 1 && self.at(first - 1, "parent".as_bytes()) && self.at(first - 2, "pub".as_bytes())) { break }
            first -= 1
        }
        false
    }

    fn join_tokens(from: usize, to: usize): List<u8> {
        var out = List<u8>()
        if from >= to { return out }
        var prev_word = false
        var prev_space_after = false
        var prev_close = false
        for idx in from..to {
            if self.newline(idx) { continue }
            let tok = self.token(idx)
            let is_w = self.word(idx)
            let need_space = if out.is_empty() { false }
                else if prev_space_after { true }
                else if prev_word && is_w { true }
                else if prev_close && is_w { true }
                else { false }
            if need_space { out.push(b' ') }
            out.extend_from_slice(tok)
            prev_word = is_w
            prev_space_after = tok == ",".as_bytes() || tok == ":".as_bytes() || tok == "->".as_bytes() ||
                tok == "+".as_bytes()
            prev_close = tok == "]".as_bytes() || tok == ")".as_bytes()
        }
        out
    }

    fn type_end(from: usize, stop_at_eq: bool, stop_at_comma: bool): usize {
        let n = self.tokens.len()
        var i = from
        var angle = 0i32
        while i < n {
            if self.opener(i) {
                let pair = self.pairs[i]
                if pair >= n { return n }
                i = pair + 1
                continue
            }
            if self.at(i, "<".as_bytes()) { angle += 1; i += 1; continue }
            if self.at(i, ">".as_bytes()) {
                if angle > 0 { angle -= 1; i += 1; continue }
                return i
            }
            if self.at(i, ">>".as_bytes()) {
                if angle > 0 { angle -= 2; if angle < 0 { angle = 0 }; i += 1; continue }
                return i
            }
            if angle == 0 {
                if self.separator(i) || self.closer(i) ||
                    self.at(i, "{".as_bytes()) || self.at(i, "=>".as_bytes()) ||
                    self.at(i, "throws".as_bytes()) || self.at(i, "where".as_bytes()) ||
                    self.at(i, "implements".as_bytes()) || self.at(i, "not".as_bytes()) ||
                    self.at(i, "else".as_bytes()) || self.at(i, "in".as_bytes()) {
                    return i
                }
                if stop_at_comma && self.at(i, ",".as_bytes()) { return i }
                if stop_at_eq && self.at(i, "=".as_bytes()) { return i }
            }
            i += 1
        }
        i
    }

    fn extract_generic_params(start: usize): (usize, List<List<u8>>) {
        var params = List<List<u8>>()
        let n = self.tokens.len()
        if !self.at(start, "<".as_bytes()) { return (start, take params) }
        var p = start + 1
        var depth = 1i32
        var expect_name = true
        while p < n && !self.at(p, "{".as_bytes()) {
            if self.at(p, "<".as_bytes()) { depth += 1 }
            else if self.at(p, ">".as_bytes()) {
                depth -= 1
                if depth <= 0 { return (p + 1, take params) }
            } else if self.at(p, ">>".as_bytes()) {
                depth -= 2
                if depth <= 0 { return (p + 1, take params) }
            } else if depth == 1 {
                if self.at(p, ",".as_bytes()) { expect_name = true }
                else if expect_name && self.word(p) {
                    if !self.at(p, "region".as_bytes()) && !self.at(p, "const".as_bytes()) && !reserved(self.token(p)) {
                        params.push(name_bytes(self.token(p)))
                        expect_name = false
                    }
                }
            }
            p += 1
        }
        (start, take params)
    }

    fn extract_implements(from: usize, stop: usize): List<List<u8>> {
        var list = List<List<u8>>()
        var seg = from
        var i = from
        var angle = 0i32
        while i < stop {
            if self.opener(i) {
                let pair = self.pairs[i]
                if pair >= stop { break }
                i = pair + 1
                continue
            }
            if self.at(i, "<".as_bytes()) { angle += 1 }
            else if self.at(i, ">".as_bytes()) && angle > 0 { angle -= 1 }
            else if self.at(i, ">>".as_bytes()) && angle > 0 { angle -= 2; if angle < 0 { angle = 0 } }
            else if angle == 0 && self.at(i, "+".as_bytes()) {
                let item = self.join_tokens(seg, i)
                if !item.is_empty() { list.push(take item) }
                seg = i + 1
            }
            i += 1
        }
        let tail = self.join_tokens(seg, stop)
        if !tail.is_empty() { list.push(take tail) }
        list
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
        scope_begin: usize, scope_end: usize, parent: usize?, take meta: SymbolMeta): Unit {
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
        self.meta.push(take meta)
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
                    let p_end = self.statement_end(q, true)
                    let t_end = self.type_end(q + 2, true, true)
                    var meta = empty_meta(false)
                    meta.type_expr = self.join_tokens(q + 2, t_end)
                    self.binding(SymbolKind.Parameter, q, self.begin(start),
                        self.end_before(p_end, q), self.begin(body),
                        self.close_offset(body), present(owner), take meta)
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
        var is_pub = false
        while first != 0 && self.word(first - 1) {
            if self.at(first - 1, "pub".as_bytes()) || self.at(first - 1, "internal".as_bytes()) { is_pub = true }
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
        var meta = empty_meta(is_pub)
        if (kind as u32) == (SymbolKind.Function as u32) {
            let (after_gen, gparams) = self.extract_generic_params(name + 1)
            meta.generic_params = take gparams
            if self.at(after_gen, "(".as_bytes()) && self.pairs[after_gen] < n {
                let p_close = self.pairs[after_gen]
                if p_close + 1 < n && self.at(p_close + 1, ":".as_bytes()) {
                    let r_end = self.type_end(p_close + 2, true, true)
                    meta.type_expr = self.join_tokens(p_close + 2, r_end)
                }
            }
        } else if (kind as u32) == (SymbolKind.Type as u32) || (kind as u32) == (SymbolKind.Union as u32) {
            let (after_gen, gparams) = self.extract_generic_params(name + 1)
            meta.generic_params = take gparams
            if self.at(after_gen, "implements".as_bytes()) {
                let i_end = self.type_end(after_gen + 1, true, false)
                meta.implements_types = self.extract_implements(after_gen + 1, i_end)
            }
        } else if (kind as u32) == (SymbolKind.Interface as u32) {
            let (after_gen, gparams) = self.extract_generic_params(name + 1)
            meta.generic_params = take gparams
            if self.at(after_gen, ":".as_bytes()) {
                let i_end = self.type_end(after_gen + 1, true, false)
                meta.implements_types = self.extract_implements(after_gen + 1, i_end)
            }
        } else if implementation {
            let (after_gen, gparams) = self.extract_generic_params(i + 1)
            meta.generic_params = take gparams
            var t_start = after_gen
            if t_start < n && self.newline(t_start) { t_start += 1 }
            while t_start < n && (self.at(t_start, "read".as_bytes()) || self.at(t_start, "mut".as_bytes()) ||
                self.at(t_start, "take".as_bytes())) { t_start += 1 }
            let t_end = self.type_end(t_start, false, false)
            if !self.at(t_end, "not".as_bytes()) {
                meta.type_expr = self.join_tokens(t_start, t_end)
                if self.at(t_end, "implements".as_bytes()) {
                    let i_end = self.type_end(t_end + 1, true, false)
                    meta.implements_types = self.extract_implements(t_end + 1, i_end)
                }
            }
        } else if (kind as u32) == (SymbolKind.Alias as u32) {
            let (after_gen, gparams) = self.extract_generic_params(name + 1)
            meta.generic_params = take gparams
            if self.at(after_gen, "=".as_bytes()) && after_gen + 1 < stop {
                meta.type_expr = self.join_tokens(after_gen + 1, stop)
            }
        } else if value {
            var pos = name + 1
            if self.at(pos, ":".as_bytes()) {
                let t_end = self.type_end(pos + 1, true, false)
                meta.type_expr = self.join_tokens(pos + 1, t_end)
                pos = t_end
            }
            if self.at(pos, "=".as_bytes()) && pos + 1 < stop {
                meta.init_begin = pos + 1
                meta.init_end = stop
                meta.init_kind = InitKind.Expr
            }
        }
        let id = self.symbols.len()
        let parent = self.parent()
        if (kind as u32) == (SymbolKind.Module as u32) {
            self.modules.push(ModuleDecl(id, name_bytes(title.as_slice()), parent, body == n, is_pub))
        }
        self.symbols.push(Symbol(kind, take title, take detail, begin, end, self.begin(name),
            self.tokens[name].span.end as usize, parent, 0usize, 0usize))
        self.meta.push(take meta)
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
            self.at(i - 1, "pub".as_bytes()) || self.at(i - 1, "internal".as_bytes()) ||
            (self.at(i - 1, "parent".as_bytes()) && i >= 2 && self.at(i - 2, "pub".as_bytes()))) { return }
        if field && !self.at(i + 1, ":".as_bytes()) { return }
        let is_pub = if field { self.is_pub_before(i) } else { true }
        var meta = empty_meta(is_pub)
        if field {
            let t_end = self.type_end(i + 2, false, true)
            meta.type_expr = self.join_tokens(i + 2, t_end)
        } else {
            meta.type_expr = name_bytes(self.symbols[body.owner].name.as_slice())
            if self.at(i + 1, "(".as_bytes()) && self.pairs[i + 1] < self.tokens.len() {
                let close = self.pairs[i + 1]
                var seg = i + 2
                var k = seg
                var angle = 0i32
                while k < close {
                    if self.opener(k) {
                        let p = self.pairs[k]
                        if p >= close { break }
                        k = p + 1
                        continue
                    }
                    if self.at(k, "<".as_bytes()) { angle += 1 }
                    else if self.at(k, ">".as_bytes()) && angle > 0 { angle -= 1 }
                    else if self.at(k, ">>".as_bytes()) && angle > 0 { angle -= 2; if angle < 0 { angle = 0 } }
                    else if angle == 0 && self.at(k, ",".as_bytes()) {
                        let pt = self.join_tokens(seg, k)
                        if !pt.is_empty() { meta.implements_types.push(take pt) }
                        seg = k + 1
                    }
                    k += 1
                }
                let pt = self.join_tokens(seg, close)
                if !pt.is_empty() { meta.implements_types.push(take pt) }
            }
        }
        self.binding(if field { SymbolKind.Field } else { SymbolKind.Variant }, i, self.begin(i),
            self.end_before(self.statement_end(i, true), i), 0usize, 0usize, present(body.owner), take meta)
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

    fn find_eq_and_rhs_end(from: usize, limit: usize, stop_at_comma: bool): (usize?, usize) {
        let n = self.tokens.len()
        let end_lim = if limit < n { limit } else { n }
        var eq: usize? = none
        var if_depth = 0usize
        var k = from
        while k < end_lim {
            if self.opener(k) {
                let p = self.pairs[k]
                if p >= end_lim { break }
                k = p + 1
                continue
            }
            if !eq.is_present() && self.at(k, "=".as_bytes()) {
                eq = present(k)
            } else if eq.is_present() {
                if self.at(k, "if".as_bytes()) { if_depth += 1 }
                else if self.at(k, "else".as_bytes()) {
                    if if_depth == 0 { return (eq, k) }
                    if_depth -= 1
                } else if stop_at_comma && self.at(k, ",".as_bytes()) {
                    return (eq, k)
                }
            }
            k += 1
        }
        (eq, end_lim)
    }

    fn find_condition_body(from: usize): usize {
        let n = self.tokens.len()
        var k = from
        while k < n {
            if self.at(k, "match".as_bytes()) {
                k += 1
                while k < n && !self.at(k, "{".as_bytes()) {
                    if self.opener(k) {
                        let p = self.pairs[k]
                        if p >= n { return n }
                        k = p + 1
                    } else { k += 1 }
                }
                if k < n && self.at(k, "{".as_bytes()) {
                    let p = self.pairs[k]
                    if p >= n { return n }
                    k = p + 1
                    continue
                }
                return n
            }
            if self.at(k, "{".as_bytes()) { return k }
            if self.opener(k) {
                let p = self.pairs[k]
                if p >= n { return n }
                k = p + 1
                continue
            }
            if self.at(k, ";".as_bytes()) || self.closer(k) { return n }
            k += 1
        }
        n
    }

    mut fn emit_pattern_bindings(pat_begin: usize, pat_end: usize, decl_begin: usize, decl_end: usize,
        scope_begin: usize, scope_end: usize, parent: usize?,
        read explicit_type: [u8], init_begin: usize, init_end: usize, default_kind: InitKind): Unit {
        let n = self.tokens.len()
        if pat_begin >= pat_end || pat_end > n { return }
        if pat_begin + 1 == pat_end && self.nameable(pat_begin) {
            var meta = empty_meta(false)
            meta.type_expr = name_bytes(explicit_type)
            meta.init_begin = init_begin
            meta.init_end = init_end
            meta.init_kind = default_kind
            self.binding(SymbolKind.Local, pat_begin, decl_begin, decl_end, scope_begin, scope_end, parent, take meta)
            return
        }
        if (self.at(pat_begin, "present".as_bytes()) || self.at(pat_begin, "success".as_bytes()) ||
            self.at(pat_begin, "failure".as_bytes())) && self.at(pat_begin + 1, "(".as_bytes()) &&
            self.pairs[pat_begin + 1] < pat_end {
            let kind = if self.at(pat_begin, "present".as_bytes()) { InitKind.UnwrapOptional }
                else if self.at(pat_begin, "success".as_bytes()) { InitKind.UnwrapSuccess }
                else { InitKind.UnwrapFailure }
            let close = self.pairs[pat_begin + 1]
            self.emit_pattern_bindings(pat_begin + 2, close, decl_begin, decl_end, scope_begin, scope_end,
                parent, "".as_bytes(), init_begin, init_end, kind)
            return
        }
        if self.at(pat_begin, "(".as_bytes()) && self.pairs[pat_begin] < pat_end {
            let close = self.pairs[pat_begin]
            var idx = 0usize
            var j = pat_begin + 1
            while j < close {
                if self.opener(j) {
                    let p = self.pairs[j]
                    if p >= close { break }
                    j = p + 1
                    continue
                }
                if self.nameable(j) && (self.at(j - 1, "(".as_bytes()) || self.at(j - 1, ",".as_bytes())) &&
                    (self.at(j + 1, ",".as_bytes()) || self.at(j + 1, ")".as_bytes())) {
                    var meta = empty_meta(false)
                    meta.init_begin = init_begin
                    meta.init_end = init_end
                    meta.init_kind = InitKind.TupleElement(idx)
                    self.binding(SymbolKind.Local, j, decl_begin, decl_end, scope_begin, scope_end, parent, take meta)
                }
                if self.at(j, ",".as_bytes()) { idx += 1 }
                j += 1
            }
            return
        }
        var j = pat_begin
        while j < pat_end {
            if self.nameable(j) && !self.at(j + 1, "(".as_bytes()) && !self.at(j + 1, "{".as_bytes()) &&
                !self.at(j + 1, ".".as_bytes()) && !self.at(j + 1, ":".as_bytes()) &&
                !(j != 0 && self.at(j - 1, ".".as_bytes())) {
                var meta = empty_meta(false)
                meta.init_begin = init_begin
                meta.init_end = init_end
                meta.init_kind = InitKind.None
                self.binding(SymbolKind.Local, j, decl_begin, decl_end, scope_begin, scope_end, parent, take meta)
            }
            j += 1
        }
    }

    mut fn local_binding(i: usize): Unit {
        let n = self.tokens.len()
        var previous = i
        while previous != 0 && self.newline(previous - 1) { previous -= 1 }
        let conditional = previous != 0 && (self.at(previous - 1, "if".as_bytes()) ||
            self.at(previous - 1, "while".as_bytes()) || self.at(previous - 1, ",".as_bytes()))
        let parent = self.parent()
        if conditional {
            let body = self.find_condition_body(i + 1)
            if body >= n || self.pairs[body] >= n { return }
            let scope_end = self.close_offset(body)
            let (eq_opt, cond_end) = self.find_eq_and_rhs_end(i + 1, body, true)
            let present(eq) = eq_opt else { return }
            var pat_end = eq
            var explicit_type = List<u8>()
            var k = i + 1
            while k < eq {
                if self.opener(k) {
                    let p = self.pairs[k]
                    if p >= eq { break }
                    k = p + 1
                    continue
                }
                if self.at(k, ":".as_bytes()) {
                    pat_end = k
                    explicit_type = self.join_tokens(k + 1, eq)
                    break
                }
                k += 1
            }
            let (init_begin, init_end) = if eq + 1 < cond_end { (eq + 1, cond_end) } else { (0usize, 0usize) }
            self.emit_pattern_bindings(i + 1, pat_end, self.begin(i), self.end_before(cond_end, i),
                self.begin(cond_end), scope_end, parent, explicit_type.as_slice(), init_begin, init_end, InitKind.Expr)
            return
        }
        let name = i + 1
        let stop = self.statement_end(i, false)
        let scope_end = self.enclosing_block_end()
        let begin = self.begin(i)
        let end = self.end_before(stop, i)
        let scope = self.begin(stop)
        let (eq_opt, rhs_end) = self.find_eq_and_rhs_end(i + 1, stop, false)
        var pat_end = if let present(eq) = eq_opt { eq } else { rhs_end }
        var explicit_type = List<u8>()
        var k = i + 1
        while k < pat_end {
            if self.opener(k) {
                let p = self.pairs[k]
                if p >= pat_end { break }
                k = p + 1
                continue
            }
            if self.at(k, ":".as_bytes()) {
                explicit_type = self.join_tokens(k + 1, pat_end)
                pat_end = k
                break
            }
            k += 1
        }
        let (init_begin, init_end) = if let present(eq) = eq_opt {
            if eq + 1 < rhs_end { (eq + 1, rhs_end) } else { (0usize, 0usize) }
        } else { (0usize, 0usize) }
        let init_kind = if init_begin < init_end { InitKind.Expr } else { InitKind.None }
        if self.nameable(name) {
            var meta = empty_meta(false)
            meta.type_expr = take explicit_type
            meta.init_begin = init_begin
            meta.init_end = init_end
            meta.init_kind = init_kind
            self.binding(SymbolKind.Local, name, begin, end, scope, scope_end, parent, take meta)
        } else if (self.at(name, "present".as_bytes()) || self.at(name, "success".as_bytes()) ||
            self.at(name, "failure".as_bytes())) && self.at(name + 1, "(".as_bytes()) &&
            self.pairs[name + 1] < pat_end {
            self.emit_pattern_bindings(name, pat_end, begin, end, scope, scope_end, parent,
                explicit_type.as_slice(), init_begin, init_end, init_kind)
        } else if self.at(name, "(".as_bytes()) && self.pairs[name] < self.tokens.len() {
            var idx = 0usize
            for j in name + 1..self.pairs[name] {
                if self.nameable(j) && (self.at(j - 1, "(".as_bytes()) || self.at(j - 1, ",".as_bytes())) &&
                    (self.at(j + 1, ",".as_bytes()) || self.at(j + 1, ")".as_bytes())) {
                    var meta = empty_meta(false)
                    meta.init_begin = init_begin
                    meta.init_end = init_end
                    meta.init_kind = if init_begin < init_end { InitKind.TupleElement(idx) } else { InitKind.None }
                    self.binding(SymbolKind.Local, j, begin, end, scope, scope_end, parent, take meta)
                }
                if self.at(j, ",".as_bytes()) { idx += 1 }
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
        let (init_begin, init_end) = if end + 1 < body { (end + 1, body) } else { (0usize, 0usize) }
        for j in i + 1..end {
            if self.nameable(j) && (j == i + 1 || self.at(j - 1, "(".as_bytes()) || self.at(j - 1, ",".as_bytes())) &&
                (j + 1 == end || self.at(j + 1, ",".as_bytes()) || self.at(j + 1, ")".as_bytes())) {
                var meta = empty_meta(false)
                meta.init_begin = init_begin
                meta.init_end = init_end
                meta.init_kind = InitKind.LoopElement
                self.binding(SymbolKind.Local, j, begin, scope, scope, scope_end, parent, take meta)
            }
        }
    }

    mut fn match_bindings(i: usize): Unit {
        let n = self.tokens.len()
        var subj_begin = i + 1
        if subj_begin < n && (self.at(subj_begin, "mut".as_bytes()) || self.at(subj_begin, "take".as_bytes())) {
            subj_begin += 1
        }
        let brace = self.find_condition_body(subj_begin)
        if brace >= n || self.pairs[brace] >= n { return }
        let close = self.pairs[brace]
        let parent = self.parent()
        var cur = brace + 1
        while cur < close {
            while cur < close && (self.separator(cur) || self.at(cur, ",".as_bytes())) { cur += 1 }
            if cur >= close { break }
            let arm_start = cur
            var pat_end = close
            var arrow = close
            var k = cur
            while k < close {
                if self.opener(k) {
                    let p = self.pairs[k]
                    if p >= close { break }
                    k = p + 1
                    continue
                }
                if pat_end == close && self.at(k, "if".as_bytes()) { pat_end = k }
                if self.at(k, "=>".as_bytes()) {
                    if pat_end == close { pat_end = k }
                    arrow = k
                    break
                }
                k += 1
            }
            if arrow >= close { break }
            var body_end = arrow + 1
            while body_end < close && self.newline(body_end) { body_end += 1 }
            if body_end < close && self.at(body_end, "{".as_bytes()) {
                let b_close = self.pairs[body_end]
                if b_close < close { body_end = b_close + 1 } else { body_end = close }
            } else {
                while body_end < close {
                    if self.opener(body_end) {
                        let p = self.pairs[body_end]
                        if p >= close { body_end = close; break }
                        body_end = p + 1
                        continue
                    }
                    if self.separator(body_end) || self.at(body_end, ",".as_bytes()) { break }
                    body_end += 1
                }
            }
            let scope_begin = self.begin(arrow + 1)
            let scope_end = self.begin(body_end)
            self.emit_pattern_bindings(arm_start, pat_end, self.begin(arm_start), scope_end,
                scope_begin, scope_end, parent, "".as_bytes(), subj_begin, brace, InitKind.Expr)
            cur = body_end + 1
        }
    }

    mut fn closure_bindings(i: usize): Unit {
        let n = self.tokens.len()
        let open = i + 1
        if !self.at(open, "(".as_bytes()) || self.pairs[open] >= n { return }
        let close = self.pairs[open]
        var body_pos = close + 1
        while body_pos < n {
            if self.at(body_pos, "{".as_bytes()) || self.at(body_pos, "=>".as_bytes()) { break }
            if self.opener(body_pos) {
                let p = self.pairs[body_pos]
                if p >= n { return }
                body_pos = p + 1
                continue
            }
            if self.at(body_pos, ";".as_bytes()) || self.closer(body_pos) { return }
            body_pos += 1
        }
        if body_pos >= n { return }
        let (scope_begin, scope_end) = if self.at(body_pos, "{".as_bytes()) {
            if self.pairs[body_pos] >= n { return }
            (self.begin(body_pos), self.close_offset(body_pos))
        } else {
            let stop = self.statement_end(body_pos + 1, true)
            (self.begin(body_pos + 1), self.begin(stop))
        }
        let parent = self.parent()
        var q = open + 1
        while q < close {
            if self.opener(q) {
                if self.pairs[q] >= close { break }
                q = self.pairs[q] + 1
            } else {
                if self.nameable(q) {
                    let prefix = self.token(q - 1)
                    let start = if prefix == "read".as_bytes() || prefix == "mut".as_bytes() || prefix == "take".as_bytes() {
                        q - 1
                    } else { q }
                    var meta = empty_meta(false)
                    var end_tok = q + 1
                    if self.at(q + 1, ":".as_bytes()) {
                        let t_end = self.type_end(q + 2, true, true)
                        meta.type_expr = self.join_tokens(q + 2, t_end)
                        end_tok = t_end
                    }
                    if (self.at(q - 1, "(".as_bytes()) || self.at(q - 1, ",".as_bytes()) || start < q) &&
                        (self.at(q + 1, ":".as_bytes()) || self.at(q + 1, ",".as_bytes()) || self.at(q + 1, ")".as_bytes())) {
                        self.binding(SymbolKind.Parameter, q, self.begin(start), self.end_before(end_tok, q),
                            scope_begin, scope_end, parent, take meta)
                    }
                }
                q += 1
            }
        }
    }

    mut fn import_decl(i: usize): Unit {
        let n = self.tokens.len()
        let is_pub = self.is_pub_before(i)
        let parent = self.parent()
        var path = List<List<u8>>()
        var path_offsets = List<(usize, usize)>()
        var p = i + 1
        while p < n && self.word(p) {
            path.push(name_bytes(self.token(p)))
            path_offsets.push((self.begin(p), self.tokens[p].span.end as usize))
            if self.at(p + 1, ".".as_bytes()) && p + 2 < n && self.word(p + 2) {
                p += 2
            } else {
                p += 1
                break
            }
        }
        if path.is_empty() { return }
        if self.at(p, ".".as_bytes()) && p + 1 < n {
            if self.at(p + 1, "*".as_bytes()) {
                var p_copy = List<List<u8>>()
                for seg in path.as_slice() { p_copy.push(name_bytes(seg.as_slice())) }
                var po_copy = List<(usize, usize)>()
                for po in path_offsets.as_slice() { po_copy.push(po) }
                self.imports.push(ImportEntry(take p_copy, none, name_bytes("*".as_bytes()), true, is_pub,
                    parent, self.begin(p + 1), self.tokens[p + 1].span.end as usize, take po_copy, 0usize, 0usize))
                return
            }
            if self.at(p + 1, "{".as_bytes()) && self.pairs[p + 1] < n {
                let close = self.pairs[p + 1]
                var k = p + 2
                while k < close {
                    if self.word(k) && !self.at(k, "as".as_bytes()) {
                        let m_begin = self.begin(k)
                        let m_end = self.tokens[k].span.end as usize
                        var alias_tok = k
                        if k + 2 < close && self.at(k + 1, "as".as_bytes()) && self.word(k + 2) {
                            alias_tok = k + 2
                            k += 2
                        }
                        var p_copy = List<List<u8>>()
                        for seg in path.as_slice() { p_copy.push(name_bytes(seg.as_slice())) }
                        var po_copy = List<(usize, usize)>()
                        for po in path_offsets.as_slice() { po_copy.push(po) }
                        self.imports.push(ImportEntry(take p_copy, present(name_bytes(read self.bytes[m_begin..m_end])),
                            name_bytes(self.token(alias_tok)), false, is_pub, parent,
                            self.begin(alias_tok), self.tokens[alias_tok].span.end as usize, take po_copy, m_begin, m_end))
                    }
                    k += 1
                }
                return
            }
        }
        let last_off = path_offsets[path_offsets.len() - 1]
        var alias_name = name_bytes(path[path.len() - 1].as_slice())
        var a_begin = last_off.0
        var a_end = last_off.1
        if self.at(p, "as".as_bytes()) && p + 1 < n && self.word(p + 1) {
            alias_name = name_bytes(self.token(p + 1))
            a_begin = self.begin(p + 1)
            a_end = self.tokens[p + 1].span.end as usize
        }
        let member_name = name_bytes(path[path.len() - 1].as_slice())
        self.imports.push(ImportEntry(take path, present(take member_name), take alias_name, false, is_pub,
            parent, a_begin, a_end, take path_offsets, last_off.0, last_off.1))
    }

    mut fn build(): Unit {
        let n = self.tokens.len()
        for i in 0usize..n {
            if self.opener(i) { self.groups.push(i) }
            else if self.closer(i) {
                let present(open) = take self.groups.pop() else { continue }
                self.pairs[open] = i
                self.rev_pairs[i] = open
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
            if self.at(i, "import".as_bytes()) { self.import_decl(i); continue }
            if self.item(i) { continue }
            if i >= self.header_end && self.at(i, "fn".as_bytes()) && i + 1 < n && self.at(i + 1, "(".as_bytes()) {
                self.closure_bindings(i)
                continue
            }
            if self.at(i, "let".as_bytes()) || self.at(i, "var".as_bytes()) { self.local_binding(i); continue }
            if self.at(i, "for".as_bytes()) { self.loop_binding(i); continue }
            if self.at(i, "match".as_bytes()) { self.match_bindings(i); continue }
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
    var rev_pairs = with_capacity<usize>(n)
    for _ in 0usize..n { let p = n; let r = n; pairs.push(p); rev_pairs.push(r) }
    var builder = Builder(read bytes, take tokens, take pairs, take rev_pairs,
        List<Symbol>(), List<SymbolMeta>(), List<ImportEntry>(), List<ModuleDecl>(),
        List<usize>(), List<Body>(), 0usize)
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
    pub meta: List<SymbolMeta>
    pub imports: List<ImportEntry>
    pub modules: List<ModuleDecl>
    pub tokens: List<Token>
    pub pairs: List<usize>
    pub rev_pairs: List<usize>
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

fn identifier_byte(byte: u8): bool {
    (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') || (byte >= b'0' && byte <= b'9') || byte == b'_' || byte >= 128u8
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
    SymbolIndex(take builder.symbols, take uses, take names, take builder.meta,
        take builder.imports, take builder.modules, take builder.tokens, take builder.pairs, take builder.rev_pairs)
}

extend SymbolIndex {
    pub parent fn token_spelling(read bytes: [u8], tok: usize): read [u8] from bytes {
        let span = self.tokens[tok].span
        read bytes[span.begin as usize..span.end as usize]
    }

    pub parent fn token_at_offset(begin: usize): usize? {
        var low = 0usize
        var high = self.tokens.len()
        while low < high {
            let middle = low + (high - low) / 2
            if (self.tokens[middle].span.begin as usize) < begin { low = middle + 1 } else { high = middle }
        }
        if low < self.tokens.len() && (self.tokens[low].span.begin as usize) == begin { present(low) } else { none }
    }

    pub parent fn occurrence(offset: usize): Occurrence? {
        var low = 0usize
        var high = self.uses.len()
        while low < high {
            let middle = low + (high - low) / 2
            if self.uses[middle].begin <= offset { low = middle + 1 } else { high = middle }
        }
        if low != 0 && offset <= self.uses[low - 1].end { present(self.uses[low - 1]) } else { none }
    }

    pub parent fn symbols_named(read name: [u8]): (read List<usize> from self)? {
        self.names.get(name_bytes(name))
    }

    pub parent fn enclosing_owner(offset: usize): usize? {
        var found: usize? = none
        var best_begin = 0usize
        for i in 0usize..self.symbols.len() {
            let sym = read self.symbols[i]
            let is_owner = match sym.kind {
                SymbolKind.Implementation | SymbolKind.Type | SymbolKind.Union => true,
                SymbolKind.Enumeration | SymbolKind.Interface => true,
                _ => false
            }
            if !is_owner { continue }
            if sym.begin <= offset && offset < sym.end {
                if !found.is_present() || sym.begin >= best_begin {
                    found = present(i)
                    best_begin = sym.begin
                }
            }
        }
        found
    }

    pub parent fn enclosing_module(offset: usize): usize? {
        var found: usize? = none
        var best_begin = 0usize
        for i in 0usize..self.symbols.len() {
            let sym = read self.symbols[i]
            if (sym.kind as u32) != (SymbolKind.Module as u32) { continue }
            if sym.end > sym.name_end + 2 && sym.begin <= offset && offset < sym.end {
                if !found.is_present() || sym.begin >= best_begin {
                    found = present(i)
                    best_begin = sym.begin
                }
            }
        }
        found
    }

    pub parent fn call_at_offset(read bytes: [u8], offset: usize): (usize, usize)? {
        let n = self.tokens.len()
        var open = n
        while open != 0 {
            open -= 1
            if open == 0 || self.token_spelling(bytes, open) != "(".as_bytes() ||
                (self.tokens[open].span.begin as usize) >= offset ||
                (self.pairs[open] < n && (self.tokens[self.pairs[open]].span.begin as usize) < offset) { continue }
            var callee = open - 1
            let cs = self.token_spelling(bytes, callee)
            if cs == ">".as_bytes() || cs == ">>".as_bytes() {
                var depth = 0i32
                loop {
                    let s = self.token_spelling(bytes, callee)
                    if s == ">".as_bytes() { depth += 1 }
                    else if s == ">>".as_bytes() { depth += 2 }
                    else if s == "<".as_bytes() { depth -= 1 }
                    if depth <= 0 || callee == 0 { break }
                    callee -= 1
                }
                if callee != 0 && self.token_spelling(bytes, callee) == "<".as_bytes() { callee -= 1 }
            }
            let ctok = self.tokens[callee]
            if !ctok.kind.is(Kind.Word) || reserved(self.token_spelling(bytes, callee)) { continue }
            var active = 0usize
            var i = open + 1
            while i < n && (self.tokens[i].span.begin as usize) < offset {
                let s = self.token_spelling(bytes, i)
                if s == "(".as_bytes() || s == "[".as_bytes() || s == "{".as_bytes() {
                    let pair = self.pairs[i]
                    if pair == n { break }
                    if (self.tokens[pair].span.begin as usize) < offset { i = pair }
                } else if s == ",".as_bytes() { active += 1 }
                i += 1
            }
            return present((callee, active))
        }
        none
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
        let parameter = (item.kind as u32) == (SymbolKind.Parameter as u32)
        if (item.kind as u32) != (SymbolKind.Local as u32) && !parameter { throw LocalRenameError.Unsupported }
        let parsed = parse(bytes, 0u32)
        if parsed.diagnostics.error_count != 0 { throw LocalRenameError.Unsupported }
        for node in parsed.nodes.as_slice() {
            if node.span.end as usize <= item.begin || node.span.begin as usize >= item.scope_end { continue }
            if node.kind.is(NodeKind.Closure) || node.kind.is(NodeKind.MacroInvocation) ||
                node.kind.is(NodeKind.MacroDefinition) || node.kind.is(NodeKind.Import) ||
                node.kind.is(NodeKind.Attribute) || node.kind.is(NodeKind.Assembly) || node.kind.is(NodeKind.Arm) ||
                node.kind.is(NodeKind.Interpolation) ||
                node.kind.is(NodeKind.PatternAt) || node.kind.is(NodeKind.PatternOr) || node.kind.is(NodeKind.PatternArray) ||
                node.kind.is(NodeKind.PatternProduct) {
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

    pub parent fn has_named_label(read bytes: [u8], read name: [u8]): bool {
        let n = self.tokens.len()
        var i = 0usize
        while i < n {
            let tok = self.tokens[i]
            let begin = tok.span.begin as usize
            let end = tok.span.end as usize
            if end <= bytes.len() && (read bytes[begin..end]) == name {
                var j = i + 1
                while j < n && (self.tokens[j].kind as u32) == (Kind.Newline as u32) { j += 1 }
                if j < n {
                    let nb = self.tokens[j].span.begin as usize
                    let ne = self.tokens[j].span.end as usize
                    if ne <= bytes.len() && (read bytes[nb..ne]) == ":".as_bytes() { return true }
                }
            }
            i += 1
        }
        false
    }
}

fn callee_identifier_span(read bytes: [u8], callee_begin: usize, callee_end: usize): (usize, usize) {
    var end = callee_end
    while end > callee_begin && " \t\r\n".as_bytes().contains(bytes[end - 1]) { end -= 1 }
    if end > callee_begin && bytes[end - 1] == b'>' {
        var depth = 0usize
        var i = end
        var matched = false
        while i > callee_begin {
            i -= 1
            if bytes[i] == b'>' {
                depth += 1
            } else if bytes[i] == b'<' {
                depth -= 1
                if depth == 0 {
                    end = i
                    matched = true
                    break
                }
            }
        }
        if !matched { return (callee_end, callee_end) }
        while end > callee_begin && " \t\r\n".as_bytes().contains(bytes[end - 1]) { end -= 1 }
    }
    var start = end
    while start > callee_begin && identifier_byte(bytes[start - 1]) { start -= 1 }
    (start, end)
}

pub parent fn named_argument_sites(read bytes: [u8], read name: [u8]): List<NamedArgSite> throws LocalRenameError {
    let parsed = parse(bytes, 0u32)
    if parsed.diagnostics.error_count != 0 { throw LocalRenameError.Unsupported }
    var sites = List<NamedArgSite>()
    for call in parsed.nodes.as_slice() {
        if !call.kind.is(NodeKind.Call) { continue }
        if call.children.end - call.children.begin < 2 { continue }
        let callee = read parsed.nodes[parsed.children[call.children.begin as usize].index as usize]
        let args = read parsed.nodes[parsed.children[(call.children.begin + 1u32) as usize].index as usize]
        if !args.kind.is(NodeKind.Arguments) { continue }
        let callee_begin = callee.span.begin as usize
        let callee_end = callee.span.end as usize
        if callee_end > bytes.len() { continue }
        let (name_begin, name_end) = callee_identifier_span(bytes, callee_begin, callee_end)
        var c = args.children.begin as usize
        while c < args.children.end as usize {
            let arg = read parsed.nodes[parsed.children[c].index as usize]
            c += 1
            if !arg.kind.is(NodeKind.NamedArgument) { continue }
            let label_begin = arg.span.begin as usize
            let label_end = label_begin + name.len()
            if label_end > bytes.len() || read bytes[label_begin..label_end] != name { continue }
            if label_end < bytes.len() && identifier_byte(bytes[label_end]) { continue }
            sites.push(NamedArgSite(label_begin, label_end, callee_begin, callee_end, name_begin, name_end))
        }
    }
    sites
}
