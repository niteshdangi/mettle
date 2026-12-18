import std.{ path }
import alloc.vec.{ List }
import core.text.Text
import nylon_syntax.Kind
import super.super.symbols.{ SymbolIndex, SymbolKind }
import super.{ LspSession, Receiver, Target, Workspace }
import super.module_resolution.{ enclosing_type_name, find_external_module_file, find_in_module, find_matching_angle_open, find_members_of_type, find_parent_module_file, find_visible_scoped, find_workspace_module_by_name, is_type_declaration, resolve_binding_type, resolve_import_entry, resolve_lexical_nonscoped, resolve_module_target }
import super.protocol_replies.{ owned }
import super.type_text.{ receiver_from_type_text, strip_type_modifiers, substitute_type, unwrap_element_type, unwrap_optional_text }

fn resolve_receiver_tokens(read session: LspSession, read space: Workspace, file: usize,
    expr_begin: usize, expr_end: usize, depth: usize): Receiver {
    if depth > 8 || expr_begin >= expr_end { return Receiver.Unknown }
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    var b = expr_begin
    var e = expr_end
    while b < e && idx.tokens[b].kind.is(Kind.Newline) { b += 1 }
    while e > b && idx.tokens[e - 1].kind.is(Kind.Newline) { e -= 1 }
    if b >= e { return Receiver.Unknown }
    if b + 1 == e {
        let tok = idx.tokens[b]
        if tok.kind.is(Kind.Word) {
            let name = idx.token_spelling(bytes, b)
            let off = tok.span.begin as usize
            if name == "self".as_bytes() {
                match take enclosing_type_name(session, space, file, off) {
                    present((t_name, t_args)) => { return Receiver.TypeName(take t_name, none, take t_args) },
                    none => {}
                }
            }
            if name == "super".as_bytes() {
                let inline_mod = idx.enclosing_module(off)
                if let present(m) = inline_mod {
                    return Receiver.Module(file, idx.symbols[m].parent)
                }
                if let present(pf) = find_parent_module_file(session, space, file) {
                    return Receiver.Module(pf, none)
                }
                return Receiver.Unknown
            }
            if let present(local_id) = find_visible_scoped(idx, name, off) {
                if let present(t_str) = resolve_binding_type(session, space, file, local_id, depth + 1) {
                    return receiver_from_type_text(t_str.as_slice())
                }
                return Receiver.Unknown
            }
            let scope_mod = idx.enclosing_module(off)
            for m in idx.modules.as_slice() {
                if m.parent != scope_mod || m.name.as_slice() != name { continue }
                if !m.is_external { return Receiver.Module(file, present(m.symbol_id)) }
                if let present(ef) = find_external_module_file(session, space, file, name) {
                    return Receiver.Module(ef, none)
                }
            }
            for imp in idx.imports.as_slice() {
                if imp.parent != scope_mod || imp.is_glob || imp.bound_name.as_slice() != name { continue }
                let imp_targets = resolve_import_entry(session, space, file, imp, 0usize)
                if !imp_targets.is_empty() {
                    let t = imp_targets[0usize]
                    let t_idx = session.file_index(space.files[t.file])
                    let sym = read t_idx.symbols[t.symbol]
                    if (sym.kind as u32) == (SymbolKind.Module as u32) {
                        return Receiver.Module(t.file, present(t.symbol))
                    }
                    if is_type_declaration(sym.kind) {
                        return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                    }
                    if let present(t_str) = resolve_binding_type(session, space, t.file, t.symbol, depth + 1) {
                        return receiver_from_type_text(t_str.as_slice())
                    }
                }
                if let present((tf, ti)) = resolve_module_target(session, space, file, scope_mod, imp.path.as_slice(), 0usize) {
                    return Receiver.Module(tf, ti)
                }
            }
            for t in resolve_lexical_nonscoped(session, space, file, off, name).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if (sym.kind as u32) == (SymbolKind.Module as u32) {
                    if !t_idx.modules.is_empty() {
                        for m in t_idx.modules.as_slice() {
                            if m.symbol_id == t.symbol {
                                if !m.is_external { return Receiver.Module(t.file, present(t.symbol)) }
                                if let present(ef) = find_external_module_file(session, space, t.file, name) {
                                    return Receiver.Module(ef, none)
                                }
                            }
                        }
                    }
                    return Receiver.Module(t.file, present(t.symbol))
                }
                if is_type_declaration(sym.kind) {
                    return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                }
                if (sym.kind as u32) == (SymbolKind.Static as u32) || (sym.kind as u32) == (SymbolKind.Constant as u32) {
                    if let present(t_str) = resolve_binding_type(session, space, t.file, t.symbol, depth + 1) {
                        return receiver_from_type_text(t_str.as_slice())
                    }
                }
            }
            if let present(ws_f) = find_workspace_module_by_name(session, space, name) {
                return Receiver.Module(ws_f, none)
            }
            return Receiver.Unknown
        }
    }
    if e - b >= 3 && idx.tokens[e - 1].kind.is(Kind.Word) {
        let dot_s = idx.token_spelling(bytes, e - 2)
        if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
            let member = idx.token_spelling(bytes, e - 1)
            let left = resolve_receiver_tokens(session, space, file, b, e - 2, depth + 1)
            match left {
                Receiver.Module(m_file, m_inline) => {
                    let m_idx = session.file_index(space.files[m_file])
                    for m in m_idx.modules.as_slice() {
                        if m.parent != m_inline || m.name.as_slice() != member { continue }
                        if !m.is_external { return Receiver.Module(m_file, present(m.symbol_id)) }
                        if let present(ef) = find_external_module_file(session, space, m_file, member) {
                            return Receiver.Module(ef, none)
                        }
                    }
                    for found in find_in_module(session, space, m_file, m_inline, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let sym = read f_idx.symbols[found.symbol]
                        if (sym.kind as u32) == (SymbolKind.Module as u32) {
                            return Receiver.Module(found.file, present(found.symbol))
                        }
                        if is_type_declaration(sym.kind) {
                            return Receiver.TypeName(owned(sym.name.as_slice()), none, List<List<u8>>())
                        }
                        if let present(t_str) = resolve_binding_type(session, space, found.file, found.symbol, depth + 1) {
                            return receiver_from_type_text(t_str.as_slice())
                        }
                    }
                    return Receiver.Unknown
                },
                Receiver.TypeName(t_name, qual, t_args) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    let hits = find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member, 0usize)
                    for h in hits.as_slice() {
                        let h_idx = session.file_index(space.files[h.file])
                        let h_sym = read h_idx.symbols[h.symbol]
                        if (h_sym.kind as u32) == (SymbolKind.Field as u32) {
                            if let present(f_type) = resolve_binding_type(session, space, h.file, h.symbol, depth + 1) {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = h_sym.parent {
                                    read h_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(f_type.as_slice(), t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return receiver_from_type_text(sub.as_slice())
                            }
                        } else if (h_sym.kind as u32) == (SymbolKind.Variant as u32) {
                            return Receiver.TypeName(owned(t_name.as_slice()), if let present(q) = qual.as_view() { present(owned(q.as_slice())) } else { none }, List<List<u8>>())
                        }
                    }
                    return Receiver.Unknown
                },
                _ => { return Receiver.Unknown }
            }
        }
    }
    if let present(t_str) = resolve_expr_type(session, space, file, b, e, depth + 1) {
        return receiver_from_type_text(t_str.as_slice())
    }
    Receiver.Unknown
}

pub parent fn resolve_expr_type(read session: LspSession, read space: Workspace, file: usize,
    expr_begin: usize, expr_end: usize, depth: usize): List<u8>? {
    if depth > 8 || expr_begin >= expr_end { return none }
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    var b = expr_begin
    var e = expr_end
    while b < e && idx.tokens[b].kind.is(Kind.Newline) { b += 1 }
    while e > b && (idx.tokens[e - 1].kind.is(Kind.Newline) || idx.token_spelling(bytes, e - 1) == ";".as_bytes()) { e -= 1 }
    while b < e {
        let s = idx.token_spelling(bytes, b)
        if s == "try".as_bytes() || s == "capture".as_bytes() || s == "take".as_bytes() ||
            s == "read".as_bytes() || s == "mut".as_bytes() || s == "await".as_bytes() ||
            s == "unsafe".as_bytes() || s == "*".as_bytes() {
            b += 1
        } else { break }
    }
    if b >= e { return none }
    var k = b
    while k < e {
        let s = idx.token_spelling(bytes, k)
        if s == "(".as_bytes() || s == "[".as_bytes() || s == "{".as_bytes() {
            let p = idx.pairs[k]
            if p < e { k = p + 1; continue }
        }
        if s == "as".as_bytes() && k + 1 < e {
            var out = List<u8>()
            for t in k + 1..e {
                if !idx.tokens[t].kind.is(Kind.Newline) {
                    if !out.is_empty() && idx.tokens[t].kind.is(Kind.Word) && idx.tokens[t - 1].kind.is(Kind.Word) {
                        out.push(b' ')
                    }
                    out.extend_from_slice(idx.token_spelling(bytes, t))
                }
            }
            if !out.is_empty() { return present(take out) }
        }
        k += 1
    }
    if b + 1 == e {
        let tok = idx.tokens[b]
        let s = idx.token_spelling(bytes, b)
        if tok.kind.is(Kind.Text) || tok.kind.is(Kind.PrefixedText) || tok.kind.is(Kind.FormatClose) {
            return present(owned("Text".as_bytes()))
        }
        if tok.kind.is(Kind.Character) { return present(owned("char".as_bytes())) }
        if tok.kind.is(Kind.Byte) { return present(owned("u8".as_bytes())) }
        if tok.kind.is(Kind.Integer) {
            for suf in ["usize", "isize", "u64", "i64", "u32", "i32", "u16", "i16", "u8", "i8"] {
                if s.ends_with(suf.as_bytes()) { return present(owned(suf.as_bytes())) }
            }
            return present(owned("i32".as_bytes()))
        }
        if tok.kind.is(Kind.Floating) {
            if s.ends_with("f32".as_bytes()) { return present(owned("f32".as_bytes())) }
            return present(owned("f64".as_bytes()))
        }
        if s == "true".as_bytes() || s == "false".as_bytes() { return present(owned("bool".as_bytes())) }
        if tok.kind.is(Kind.Word) {
            let off = tok.span.begin as usize
            if s == "self".as_bytes() {
                match take enclosing_type_name(session, space, file, off) {
                    present((t_name, _)) => { return present(take t_name) },
                    none => {}
                }
            }
            if let present(local_id) = find_visible_scoped(idx, s, off) {
                return resolve_binding_type(session, space, file, local_id, depth + 1)
            }
            for t in resolve_lexical_nonscoped(session, space, file, off, s).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if is_type_declaration(sym.kind) { return present(owned(sym.name.as_slice())) }
                if (sym.kind as u32) == (SymbolKind.Static as u32) || (sym.kind as u32) == (SymbolKind.Constant as u32) {
                    return resolve_binding_type(session, space, t.file, t.symbol, depth + 1)
                }
            }
        }
        return none
    }
    let last = e - 1
    let last_tok = idx.tokens[last]
    let last_s = idx.token_spelling(bytes, last)
    if last_tok.kind.is(Kind.FormatClose) { return present(owned("String".as_bytes())) }
    if last_s == ")".as_bytes() {
        let open = idx.rev_pairs[last]
        if open >= idx.tokens.len() || open < b { return none }
        if open == b {
            return resolve_expr_type(session, space, file, open + 1, last, depth + 1)
        }
        var callee = open - 1
        var gen_args = List<u8>()
        let cs = idx.token_spelling(bytes, callee)
        if (cs == ">".as_bytes() || cs == ">>".as_bytes()) && callee > b {
            if let present(g_open) = find_matching_angle_open(idx, bytes, callee, b) {
                for gt in g_open..callee + 1 { gen_args.extend_from_slice(idx.token_spelling(bytes, gt)) }
                if g_open > b { callee = g_open - 1 } else { return none }
            }
        }
        if !idx.tokens[callee].kind.is(Kind.Word) { return none }
        let c_name = idx.token_spelling(bytes, callee)
        if callee == b {
            if c_name == "present".as_bytes() {
                let present(inner) = take resolve_expr_type(session, space, file, open + 1, last, depth + 1) else { return none }
                var opt = take inner
                opt.push(b'?')
                return present(take opt)
            }
            if c_name == "success".as_bytes() || c_name == "failure".as_bytes() {
                return present(owned("Outcome".as_bytes()))
            }
            let off = idx.tokens[callee].span.begin as usize
            for t in resolve_lexical_nonscoped(session, space, file, off, c_name).as_slice() {
                let t_idx = session.file_index(space.files[t.file])
                let sym = read t_idx.symbols[t.symbol]
                if is_type_declaration(sym.kind) {
                    var out = owned(sym.name.as_slice())
                    out.extend_from_slice(gen_args.as_slice())
                    return present(take out)
                }
                if (sym.kind as u32) == (SymbolKind.Function as u32) && !t_idx.meta[t.symbol].type_expr.is_empty() {
                    return present(strip_type_modifiers(t_idx.meta[t.symbol].type_expr.as_slice()))
                }
            }
            return none
        }
        if callee >= b + 2 {
            let dot_s = idx.token_spelling(bytes, callee - 1)
            if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
                let recv = resolve_receiver_tokens(session, space, file, b, callee - 1, depth + 1)
                match recv {
                    Receiver.Module(m_file, m_inline) => {
                        for found in find_in_module(session, space, m_file, m_inline, c_name, 0usize).as_slice() {
                            let f_idx = session.file_index(space.files[found.file])
                            let f_sym = read f_idx.symbols[found.symbol]
                            if is_type_declaration(f_sym.kind) {
                                var out = owned(f_sym.name.as_slice())
                                out.extend_from_slice(gen_args.as_slice())
                                return present(take out)
                            }
                            if (f_sym.kind as u32) == (SymbolKind.Function as u32) && !f_idx.meta[found.symbol].type_expr.is_empty() {
                                return present(strip_type_modifiers(f_idx.meta[found.symbol].type_expr.as_slice()))
                            }
                        }
                    },
                    Receiver.TypeName(t_name, qual, t_args) => {
                        let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                        for found in find_members_of_type(session, space, file, t_name.as_slice(), q_slice, c_name, 0usize).as_slice() {
                            let f_idx = session.file_index(space.files[found.file])
                            let f_sym = read f_idx.symbols[found.symbol]
                            if (f_sym.kind as u32) == (SymbolKind.Function as u32) && !f_idx.meta[found.symbol].type_expr.is_empty() {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = f_sym.parent {
                                    read f_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(f_idx.meta[found.symbol].type_expr.as_slice(),
                                    t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return present(take sub)
                            }
                        }
                    },
                    _ => ()
                }
            }
        }
        return none
    }
    if last_s == "]".as_bytes() {
        let open = idx.rev_pairs[last]
        if open >= idx.tokens.len() || open < b { return none }
        if open > b {
            if let present(arr_t) = resolve_expr_type(session, space, file, b, open, depth + 1) {
                return unwrap_element_type(arr_t.as_slice())
            }
        }
        return none
    }
    if e - b >= 3 && idx.tokens[last].kind.is(Kind.Word) {
        let dot_s = idx.token_spelling(bytes, last - 1)
        if dot_s == ".".as_bytes() || dot_s == "?.".as_bytes() {
            let member = idx.token_spelling(bytes, last)
            let recv = resolve_receiver_tokens(session, space, file, b, last - 1, depth + 1)
            match recv {
                Receiver.Module(m_file, m_inline) => {
                    for found in find_in_module(session, space, m_file, m_inline, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let f_sym = read f_idx.symbols[found.symbol]
                        if is_type_declaration(f_sym.kind) { return present(owned(f_sym.name.as_slice())) }
                        if (f_sym.kind as u32) == (SymbolKind.Static as u32) || (f_sym.kind as u32) == (SymbolKind.Constant as u32) {
                            return resolve_binding_type(session, space, found.file, found.symbol, depth + 1)
                        }
                    }
                },
                Receiver.TypeName(t_name, qual, t_args) => {
                    let q_slice = if let present(q) = qual.as_view() { q.as_slice() } else { "".as_bytes() }
                    for found in find_members_of_type(session, space, file, t_name.as_slice(), q_slice, member, 0usize).as_slice() {
                        let f_idx = session.file_index(space.files[found.file])
                        let f_sym = read f_idx.symbols[found.symbol]
                        if (f_sym.kind as u32) == (SymbolKind.Field as u32) {
                            if let present(ft) = resolve_binding_type(session, space, found.file, found.symbol, depth + 1) {
                                let empty_params = List<List<u8>>()
                                let params = if let present(parent_id) = f_sym.parent {
                                    read f_idx.meta[parent_id].generic_params
                                } else { read empty_params }
                                var sub = substitute_type(ft.as_slice(), t_name.as_slice(), params.as_slice(), t_args.as_slice())
                                if dot_s == "?.".as_bytes() {
                                    match take unwrap_optional_text(sub.as_slice()) {
                                        present(unwrapped) => { sub = take unwrapped },
                                        none => {}
                                    }
                                }
                                return present(take sub)
                            }
                        } else if (f_sym.kind as u32) == (SymbolKind.Variant as u32) {
                            return present(owned(t_name.as_slice()))
                        }
                    }
                },
                _ => ()
            }
        }
    }
    none
}

fn find_receiver_expr_start(read idx: SymbolIndex, read bytes: [u8], dot_tok: usize): usize {
    var cur = dot_tok
    while cur != 0 {
        let prev = cur - 1
        let s = idx.token_spelling(bytes, prev)
        if s == ")".as_bytes() || s == "]".as_bytes() {
            let open = idx.rev_pairs[prev]
            if open >= idx.tokens.len() { return cur }
            cur = open
            if cur == 0 { return cur }
            let before = idx.token_spelling(bytes, cur - 1)
            if before == ">".as_bytes() || before == ">>".as_bytes() {
                if let present(g_open) = find_matching_angle_open(idx, bytes, cur - 1, 0usize) {
                    cur = g_open
                    if cur == 0 { return cur }
                } else { return cur }
            }
            let b_tok = idx.tokens[cur - 1]
            let b_s = idx.token_spelling(bytes, cur - 1)
            if b_tok.kind.is(Kind.Word) || b_s == ")".as_bytes() || b_s == "]".as_bytes() {
                continue
            }
            return cur
        }
        if s == ">".as_bytes() || s == ">>".as_bytes() {
            if let present(g_open) = find_matching_angle_open(idx, bytes, prev, 0usize) {
                cur = g_open
                continue
            }
            return cur
        }
        let tok = idx.tokens[prev]
        if tok.kind.is(Kind.Word) || tok.kind.is(Kind.Text) || tok.kind.is(Kind.PrefixedText) ||
            tok.kind.is(Kind.Integer) || tok.kind.is(Kind.Floating) || tok.kind.is(Kind.Character) ||
            tok.kind.is(Kind.Byte) || tok.kind.is(Kind.FormatClose) {
            cur = prev
            if cur >= 2 {
                let d = idx.token_spelling(bytes, cur - 1)
                if d == ".".as_bytes() || d == "?.".as_bytes() {
                    cur -= 1
                    continue
                }
            }
            return cur
        }
        return cur
    }
    cur
}

pub parent fn resolve_receiver_at(read session: LspSession, read space: Workspace, file: usize, dot_tok: usize, depth: usize): Receiver {
    let idx = session.file_index(space.files[file])
    let bytes = session.file_lines(space.files[file]).contents()
    let expr_begin = find_receiver_expr_start(idx, bytes, dot_tok)
    if expr_begin >= dot_tok { return Receiver.Unknown }
    resolve_receiver_tokens(session, space, file, expr_begin, dot_tok, depth)
}

pub parent fn resolve_import_occurrence(read session: LspSession, read space: Workspace, file: usize, offset: usize): List<Target>? {
    let idx = session.file_index(space.files[file])
    for imp in idx.imports.as_slice() {
        for p_idx in 0usize..imp.path_offsets.len() {
            let (sb, se) = imp.path_offsets[p_idx]
            if offset >= sb && offset <= se {
                let segs = read imp.path.as_slice()[0usize..p_idx + 1]
                let is_group_item = imp.member.is_present() && imp.member_begin != imp.path_offsets[imp.path.len() - 1].0
                if p_idx + 1 == imp.path.len() && !imp.is_glob && !is_group_item {
                    let hits = resolve_import_entry(session, space, file, imp, 0usize)
                    if !hits.is_empty() { return present(take hits) }
                }
                if let present((tf, ti)) = resolve_module_target(session, space, file, imp.parent, segs, 0usize) {
                    var out = List<Target>()
                    if let present(inline_id) = ti { out.push(Target(tf, inline_id)) }
                    else {
                        let t_idx = session.file_index(space.files[tf])
                        if !t_idx.symbols.is_empty() { out.push(Target(tf, 0usize)) }
                    }
                    return present(take out)
                }
                return present(List<Target>())
            }
        }
        if imp.member.is_present() && offset >= imp.member_begin && offset <= imp.member_end {
            return present(resolve_import_entry(session, space, file, imp, 0usize))
        }
        if !imp.is_glob && offset >= imp.span_begin && offset <= imp.span_end {
            return present(resolve_import_entry(session, space, file, imp, 0usize))
        }
    }
    none
}
