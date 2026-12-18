import alloc.vec.{ List }
import nylon_foundation.{ Diagnostics }
import nylon_syntax.{ Kind, NodeId, NodeKind, character_value }
import super.super.super.{ CheckError, CheckPhase, SourceFile, SourceModule, child, integer, name, node, unsupported }
import super.{ EvalValue }
import super.eval_values.{ clone_eval }

pub parent fn bind_eval_pattern(read source: SourceFile, pat_id: NodeId, read value: EvalValue, mut env: List<(List<u8>, EvalValue)>): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let pat = node(parsed, pat_id)
    if pat.kind.is(NodeKind.PatternWildcard) { return }
    if pat.kind.is(NodeKind.Name) {
        env.push((try name(bytes, parsed, pat), clone_eval(value)))
        return
    }
    if pat.kind.is(NodeKind.PatternTuple) {
        let fields = match value {
            EvalValue.Tuple(f) => f.as_slice(),
            EvalValue.Product(_, f, _) => f.as_slice(),
            _ => throw CheckError(CheckPhase.Type, pat.span, "tuple pattern requires a tuple or product value")
        }
        let n = (pat.children.end - pat.children.begin) as usize
        if n != fields.len() { throw CheckError(CheckPhase.Type, pat.span, "tuple pattern arity does not match") }
        for i in 0usize..n {
            try bind_eval_pattern(source, child(parsed, pat, i as u32), read fields[i], mut env)
        }
        return
    }
    throw CheckError(CheckPhase.Feature, pat.span, "unsupported pattern in constant expression")
}

pub parent fn match_eval_pattern(read sources: List<SourceModule>, read source: SourceFile, module_index: usize,
    pat_id: NodeId, read value: EvalValue, mut env: List<(List<u8>, EvalValue)>): bool throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let pat = node(parsed, pat_id)
    if pat.kind.is(NodeKind.PatternWildcard) { return true }
    if pat.kind.is(NodeKind.Name) {
        env.push((try name(bytes, parsed, pat), clone_eval(value)))
        return true
    }
    if pat.kind.is(NodeKind.PatternOr) {
        for ci in pat.children.begin..pat.children.end {
            let mark = env.len()
            if try match_eval_pattern(sources, source, module_index, parsed.children[ci as usize], value, mut env) {
                return true
            }
            env.truncate(mark)
        }
        return false
    }
    if pat.kind.is(NodeKind.PatternTuple) {
        let fields = match value {
            EvalValue.Tuple(f) => f.as_slice(),
            EvalValue.Product(_, f, _) => f.as_slice(),
            _ => { return false }
        }
        let n = (pat.children.end - pat.children.begin) as usize
        if n != fields.len() { return false }
        let mark = env.len()
        for i in 0usize..n {
            if !(try match_eval_pattern(sources, source, module_index, child(parsed, pat, i as u32), read fields[i], mut env)) {
                env.truncate(mark)
                return false
            }
        }
        return true
    }
    if pat.kind.is(NodeKind.None) {
        return match read value { EvalValue.Optional(false, _) => true, _ => false }
    }
    if pat.kind.is(NodeKind.PatternVariant) {
        let count = pat.children.end - pat.children.begin
        if count == 0u32 { return false }
        let first = node(parsed, child(parsed, pat, 0u32))
        let first_sp = read bytes[first.span.begin as usize..first.span.end as usize]
        if first_sp == b"present" && count == 2u32 {
            return match read value {
                EvalValue.Optional(true, payload) => {
                    if payload.is_empty() { return false }
                    try match_eval_pattern(sources, source, module_index, child(parsed, pat, 1u32), read payload[0usize], mut env)
                },
                _ => false
            }
        }
        if first_sp == b"none" && count == 1u32 {
            return match read value { EvalValue.Optional(false, _) => true, _ => false }
        }
        if (first_sp == b"success" || first_sp == b"failure") && count == 2u32 {
            let want_ok = first_sp == b"success"
            return match read value {
                EvalValue.Outcome(ok, payload) => {
                    if ok != want_ok || payload.is_empty() { return false }
                    try match_eval_pattern(sources, source, module_index, child(parsed, pat, 1u32), read payload[0usize], mut env)
                },
                _ => false
            }
        }
        match read value {
            EvalValue.Enum(_, var_name, _, fields) => {
                var delimiter = pat.tokens.end
                for index in pat.tokens.begin..pat.tokens.end {
                    let token = parsed.tokens[index as usize]
                    if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"(" {
                        delimiter = index
                        break
                    }
                }
                var path_end = 0u32
                while path_end < count && node(parsed, child(parsed, pat, path_end)).tokens.begin < delimiter {
                    path_end += 1u32
                }
                if path_end == 0u32 { return false }
                let member = node(parsed, child(parsed, pat, path_end - 1u32))
                let msp = try name(bytes, parsed, member)
                if msp.as_slice() != var_name.as_slice() { return false }
                let sub_count = (count - path_end) as usize
                if sub_count != fields.len() { return false }
                let mark = env.len()
                for i in 0usize..sub_count {
                    if !(try match_eval_pattern(sources, source, module_index, child(parsed, pat, path_end + i as u32), read fields[i], mut env)) {
                        env.truncate(mark)
                        return false
                    }
                }
                return true
            },
            _ => { return false }
        }
    }
    if pat.kind.is(NodeKind.PatternProduct) {
        let count = pat.children.end - pat.children.begin
        if count == 0u32 { return false }
        return match read value {
            EvalValue.NamedEnum(_, var_name, _, fnames, fields) => {
                var delimiter = pat.tokens.end
                for index in pat.tokens.begin..pat.tokens.end {
                    let token = parsed.tokens[index as usize]
                    if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"{" {
                        delimiter = index
                        break
                    }
                }
                var path_end = 0u32
                while path_end < count && node(parsed, child(parsed, pat, path_end)).tokens.begin < delimiter {
                    path_end += 1u32
                }
                if path_end == 0u32 { return false }
                let member = node(parsed, child(parsed, pat, path_end - 1u32))
                let msp = try name(bytes, parsed, member)
                if msp.as_slice() != var_name.as_slice() { return false }
                let mark = env.len()
                for pi in path_end..count {
                    let fnode = node(parsed, child(parsed, pat, pi))
                    if fnode.kind.is(NodeKind.PatternRest) { continue }
                    if !fnode.kind.is(NodeKind.PatternField) { env.truncate(mark); return false }
                    let fname_id = child(parsed, fnode, 0u32)
                    let fname = try name(bytes, parsed, node(parsed, fname_id))
                    let sub_id = if fnode.children.end - fnode.children.begin == 2u32 { child(parsed, fnode, 1u32) } else { fname_id }
                    var matched_field = false
                    for fi in 0usize..fnames.len() {
                        if fnames[fi].as_slice() == fname.as_slice() {
                            if !(try match_eval_pattern(sources, source, module_index, sub_id, read fields[fi], mut env)) {
                                env.truncate(mark)
                                return false
                            }
                            matched_field = true
                            break
                        }
                    }
                    if !matched_field { env.truncate(mark); return false }
                }
                true
            },
            _ => false
        }
    }
    if pat.kind.is(NodeKind.PatternLiteral) {
        let inner = if pat.children.begin < pat.children.end { child(parsed, pat, 0u32) } else { pat_id }
        return try match_literal_node(sources, source, inner, value)
    }
    try match_literal_node(sources, source, pat_id, value)
}

fn match_literal_node(read sources: List<SourceModule>, read source: SourceFile, pat_id: NodeId, read value: EvalValue): bool throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let lit = node(parsed, pat_id)
    if lit.kind.is(NodeKind.Boolean) {
        let want = bytes[lit.span.begin as usize] == b't'
        return match read value { EvalValue.Bits(_, b) => (b != 0u128) == want, _ => false }
    }
    if lit.kind.is(NodeKind.Character) || lit.kind.is(NodeKind.Byte) {
        var diagnostics = Diagnostics()
        let present(code) = character_value(read bytes[lit.span.begin as usize..lit.span.end as usize],
            lit.kind.is(NodeKind.Byte), lit.span, mut diagnostics) else { return false }
        return match read value { EvalValue.Bits(_, b) => b == code as u128, _ => false }
    }
    if lit.kind.is(NodeKind.Integer) || lit.kind.is(NodeKind.Unary) {
        var negative = false
        var cur = lit
        if cur.kind.is(NodeKind.Unary) {
            negative = true
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if !cur.kind.is(NodeKind.Integer) { return false }
        let (_, mag) = try integer(read bytes[cur.span.begin as usize..cur.span.end as usize], cur.span)
        return match read value {
            EvalValue.Bits(sc, b) => {
                let bits = if negative && mag != 0u128 { sc.integer_mask() - mag + 1u128 } else { mag }
                b == bits
            },
            _ => false
        }
    }
    false
}
