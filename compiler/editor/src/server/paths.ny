import alloc.vec.{ List, with_capacity }
import super.super.protocol.{ uri_from_path }
import super.super.text.{ path_from_uri }
import super.protocol_replies.{ owned }

fn is_ascii_alpha(b: u8): bool { (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') }

pub parent fn is_word_byte(b: u8): bool {
    (b >= b'a' && b <= b'z') || (b >= b'A' && b <= b'Z') || (b >= b'0' && b <= b'9') || b == b'_' || b >= 128u8
}

@cfg(target_os = "windows")
fn is_windows(): bool { true }

@cfg(not(target_os = "windows"))
fn is_windows(): bool { false }

pub fn fs_path_from_uri(read uri: [u8]): List<u8> {
    var p = path_from_uri(uri)
    if is_windows() && p.len() >= 3 && p[0usize] == b'/' && is_ascii_alpha(p[1usize]) && p[2usize] == b':' {
        var trimmed = with_capacity<u8>(p.len() - 1)
        trimmed.extend_from_slice(read p.as_slice()[1usize..p.len()])
        return trimmed
    }
    p
}

pub parent fn normalize_path_key(read raw: [u8]): List<u8> {
    var slash = with_capacity<u8>(raw.len())
    for b in raw {
        slash.push(if is_windows() && b == b'\\' { b'/' } else { b })
    }
    let slice = slash.as_slice()
    var prefix = List<u8>()
    var start = 0usize
    if is_windows() && slice.len() >= 2 && is_ascii_alpha(slice[0usize]) && slice[1usize] == b':' {
        let drive = if slice[0usize] >= b'A' && slice[0usize] <= b'Z' { slice[0usize] + (b'a' - b'A') } else { slice[0usize] }
        prefix.push(drive)
        prefix.push(b':')
        start = 2usize
        if start < slice.len() && slice[start] == b'/' {
            prefix.push(b'/')
            start += 1
        }
    } else if !slice.is_empty() && slice[0usize] == b'/' {
        prefix.push(b'/')
        start = 1usize
    }
    var parts = List<List<u8>>()
    var i = start
    while i <= slice.len() {
        var end = i
        while end < slice.len() && slice[end] != b'/' { end += 1 }
        if end > i {
            let seg = read slice[i..end]
            if seg == ".".as_bytes() {
                ()
            } else if seg == "..".as_bytes() {
                if !parts.is_empty() && parts[parts.len() - 1].as_slice() != "..".as_bytes() {
                    let _ = parts.pop()
                } else if prefix.is_empty() {
                    parts.push(owned(seg))
                }
            } else {
                parts.push(owned(seg))
            }
        }
        i = end + 1
    }
    var out = take prefix
    for k in 0usize..parts.len() {
        if k != 0 { out.push(b'/') }
        out.extend_from_slice(parts[k].as_slice())
    }
    out
}

pub parent fn uri_from_fs_path(read raw: [u8]): List<u8> {
    var slash = with_capacity<u8>(raw.len())
    for b in raw {
        slash.push(if is_windows() && b == b'\\' { b'/' } else { b })
    }
    if !slash.is_empty() && slash[0usize] == b'/' {
        return uri_from_path(slash.as_slice())
    }
    var prefixed = with_capacity<u8>(slash.len() + 1)
    prefixed.push(b'/')
    prefixed.extend_from_slice(slash.as_slice())
    uri_from_path(prefixed.as_slice())
}

pub parent fn path_parent_dir(read p: [u8]): List<u8> {
    var end = p.len()
    while end != 0 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) { end -= 1 }
    while end != 0 && p[end - 1] != b'/' && !(is_windows() && p[end - 1] == b'\\') { end -= 1 }
    while end > 1 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) {
        if is_windows() && end == 3 && p[1usize] == b':' { break }
        end -= 1
    }
    if end == 0 { return List<u8>() }
    owned(read p[0usize..end])
}

pub parent fn path_stem(read p: [u8]): List<u8> {
    var end = p.len()
    while end != 0 && (p[end - 1] == b'/' || (is_windows() && p[end - 1] == b'\\')) { end -= 1 }
    var start = end
    while start != 0 && p[start - 1] != b'/' && !(is_windows() && p[start - 1] == b'\\') { start -= 1 }
    var dot = end
    var k = end
    while k > start {
        k -= 1
        if p[k] == b'.' { dot = k; break }
    }
    if dot <= start { dot = end }
    owned(read p[start..dot])
}

pub parent fn join_fs_path(read dir: [u8], read child: [u8]): List<u8> {
    if dir.is_empty() { return owned(child) }
    var out = owned(dir)
    let last = out[out.len() - 1]
    if last != b'/' && !(is_windows() && last == b'\\') { out.push(b'/') }
    out.extend_from_slice(child)
    out
}

pub parent fn path_ends_with_mt(read p: [u8]): bool { p.ends_with(".ny".as_bytes()) }

pub parent fn trim_ascii(read bytes: [u8]): read [u8] from bytes {
    var s = 0usize
    var e = bytes.len()
    while s < e && " \t\r\n".as_bytes().contains(bytes[s]) { s += 1 }
    while e > s && " \t\r\n".as_bytes().contains(bytes[e - 1]) { e -= 1 }
    read bytes[s..e]
}
