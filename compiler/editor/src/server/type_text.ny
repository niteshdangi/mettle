import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import super.{ Receiver, Target }
import super.paths.{ trim_ascii }
import super.protocol_replies.{ owned }

pub parent fn strip_type_modifiers(read raw: [u8]): List<u8> {
    var cur = trim_ascii(raw)
    loop {
        if cur.starts_with("read ".as_bytes()) { cur = trim_ascii(read cur[5usize..cur.len()]) }
        else if cur.starts_with("mut ".as_bytes()) { cur = trim_ascii(read cur[4usize..cur.len()]) }
        else if cur.starts_with("take ".as_bytes()) { cur = trim_ascii(read cur[5usize..cur.len()]) }
        else if cur.starts_with("pinned ".as_bytes()) { cur = trim_ascii(read cur[7usize..cur.len()]) }
        else { break }
    }
    var depth = 0i32
    var i = 0usize
    while i < cur.len() {
        let b = cur[i]
        if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
        else if b == b')' || b == b']' || (b == b'>' && (i == 0 || cur[i - 1] != b'-')) {
            if depth > 0 { depth -= 1 }
        } else if depth == 0 && cur.len() - i >= 6 && (read cur[i..i + 6]) == " from ".as_bytes() {
            cur = trim_ascii(read cur[0usize..i])
            break
        }
        i += 1
    }
    owned(cur)
}

pub parent fn unwrap_optional_text(read raw: [u8]): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let slice = cleaned.as_slice()
    if !slice.is_empty() && slice[slice.len() - 1] == b'?' {
        return present(strip_type_modifiers(read slice[0usize..slice.len() - 1]))
    }
    none
}

fn split_top_level_commas(read inner: [u8]): List<List<u8>> {
    var out = List<List<u8>>()
    var start = 0usize
    var depth = 0i32
    for i in 0usize..inner.len() {
        let b = inner[i]
        if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
        else if b == b')' || b == b']' || (b == b'>' && (i == 0 || inner[i - 1] != b'-')) {
            if depth > 0 { depth -= 1 }
        } else if b == b',' && depth == 0 {
            let part = strip_type_modifiers(read inner[start..i])
            if !part.is_empty() { out.push(take part) }
            start = i + 1
        }
    }
    if start < inner.len() {
        let part = strip_type_modifiers(read inner[start..inner.len()])
        if !part.is_empty() { out.push(take part) }
    }
    out
}

pub parent fn split_type_parts(read raw: [u8]): (List<u8>, List<u8>?, List<List<u8>>) {
    let cleaned = strip_type_modifiers(raw)
    var s = cleaned.as_slice()
    if !s.is_empty() && s[s.len() - 1] == b'?' {
        s = trim_ascii(read s[0usize..s.len() - 1])
    }
    var args = List<List<u8>>()
    if !s.is_empty() && s[s.len() - 1] == b'>' {
        var depth = 0i32
        var i = s.len()
        var open_angle = s.len()
        while i != 0 {
            i -= 1
            if s[i] == b'>' { depth += 1 }
            else if s[i] == b'<' {
                depth -= 1
                if depth == 0 { open_angle = i; break }
            }
        }
        if open_angle < s.len() {
            args = split_top_level_commas(read s[open_angle + 1..s.len() - 1])
            s = trim_ascii(read s[0usize..open_angle])
        }
    }
    var last_dot: usize? = none
    for i in 0usize..s.len() {
        if s[i] == b'.' { last_dot = present(i) }
    }
    if let present(dot) = last_dot {
        (owned(trim_ascii(read s[dot + 1..s.len()])), present(owned(trim_ascii(read s[0usize..dot]))), take args)
    } else {
        (owned(s), none, take args)
    }
}

pub parent fn unwrap_element_type(read raw: [u8]): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.len() >= 2 && s[0usize] == b'[' && s[s.len() - 1] == b']' {
        var inner = read s[1usize..s.len() - 1]
        var depth = 0i32
        for i in 0usize..inner.len() {
            let b = inner[i]
            if b == b'(' || b == b'[' || b == b'<' { depth += 1 }
            else if b == b')' || b == b']' || b == b'>' { if depth > 0 { depth -= 1 } }
            else if b == b';' && depth == 0 {
                inner = read inner[0usize..i]
                break
            }
        }
        let elem = strip_type_modifiers(inner)
        if !elem.is_empty() { return present(take elem) }
    }
    let (base, _, args) = split_type_parts(s)
    if (base.as_slice() == "List".as_bytes() || base.as_slice() == "Set".as_bytes() ||
        base.as_slice() == "Slice".as_bytes()) && !args.is_empty() {
        return present(owned(args[0usize].as_slice()))
    }
    if base.as_slice() == "Map".as_bytes() && args.len() >= 2 {
        return present(owned(args[1usize].as_slice()))
    }
    none
}

pub parent fn unwrap_tuple_element(read raw: [u8], idx: usize): List<u8>? {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.len() >= 2 && s[0usize] == b'(' && s[s.len() - 1] == b')' {
        let elems = split_top_level_commas(read s[1usize..s.len() - 1])
        if idx < elems.len() { return present(owned(elems[idx].as_slice())) }
    }
    none
}

pub parent fn substitute_type(read raw: [u8], read self_type: [u8], read params: [List<u8>], read args: [List<u8>]): List<u8> {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s == "Self".as_bytes() && !self_type.is_empty() { return owned(self_type) }
    for i in 0usize..params.len() {
        if i < args.len() && s == params[i].as_slice() {
            return owned(args[i].as_slice())
        }
    }
    if !s.is_empty() && s[s.len() - 1] == b'?' {
        let inner = substitute_type(read s[0usize..s.len() - 1], self_type, params, args)
        var out = take inner
        out.push(b'?')
        return out
    }
    if s.len() >= 2 && s[0usize] == b'[' && s[s.len() - 1] == b']' {
        let inner = substitute_type(read s[1usize..s.len() - 1], self_type, params, args)
        var out = owned("[".as_bytes())
        out.extend_from_slice(inner.as_slice())
        out.push(b']')
        return out
    }
    let (base, qual, t_args) = split_type_parts(s)
    if !t_args.is_empty() {
        var out = List<u8>()
        if let present(q) = qual {
            out.extend_from_slice(q.as_slice())
            out.push(b'.')
        }
        out.extend_from_slice(base.as_slice())
        out.push(b'<')
        for k in 0usize..t_args.len() {
            if k != 0 { out.extend_from_slice(", ".as_bytes()) }
            let sub = substitute_type(t_args[k].as_slice(), self_type, params, args)
            out.extend_from_slice(sub.as_slice())
        }
        out.push(b'>')
        return out
    }
    owned(s)
}

pub parent fn receiver_from_type_text(read raw: [u8]): Receiver {
    let cleaned = strip_type_modifiers(raw)
    let s = cleaned.as_slice()
    if s.is_empty() { return Receiver.Unknown }
    if s.len() >= 2 && s[0usize] == b'(' && s[s.len() - 1] == b')' {
        return Receiver.Tuple(split_top_level_commas(read s[1usize..s.len() - 1]))
    }
    let (base, qual, args) = split_type_parts(s)
    if base.is_empty() { return Receiver.Unknown }
    Receiver.TypeName(take base, take qual, take args)
}

pub parent fn push_unique_target(mut out: List<Target>, t: Target): Unit {
    for existing in out.as_slice() {
        if existing.file == t.file && existing.symbol == t.symbol { return }
    }
    out.push(t)
}
