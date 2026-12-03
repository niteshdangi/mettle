import alloc.vec.{ List, new }
import mettle_foundation.{ Diagnostics, Phase, Span }

fn hex(byte: u8): u32? {
    if byte >= b'0' && byte <= b'9' { present((byte - b'0') as u32) }
    else if byte >= b'a' && byte <= b'f' { present((byte - b'a') as u32 + 10u32) }
    else if byte >= b'A' && byte <= b'F' { present((byte - b'A') as u32 + 10u32) }
    else { none }
}

pub fn constant_text(read literal: [u8], span: Span, mut diagnostics: Diagnostics, decode: bool): List<u8>? {
    let present((value, _)) = take decode_text(literal, span, mut diagnostics, decode, false) else { return none }
    present(take value)
}

pub fn text_literal(read literal: [u8], span: Span, mut diagnostics: Diagnostics): List<u8>? {
    if literal.len() < 2 || literal[0usize] != b'"' || literal[literal.len() - 1usize] != b'"' {
        diagnostics.report(Phase.Lex, span, "unterminated text literal")
        return none
    }
    if literal.len() >= 3 && literal[0usize] == b'"' && literal[1usize] == b'"' && literal[2usize] == b'"' {
        return decode_block(literal, false, span, mut diagnostics, true)
    }
    constant_text(literal, span, mut diagnostics, true)
}

pub fn byte_string(read literal: [u8], span: Span, mut diagnostics: Diagnostics): List<u8>? {
    let present((value, _)) = take decode_byte_string(literal, span, mut diagnostics, true) else { return none }
    present(take value)
}

pub fn byte_string_length(read literal: [u8], span: Span, mut diagnostics: Diagnostics): usize? {
    if let present((_, length)) = decode_byte_string(literal, span, mut diagnostics, false) {
        present(length)
    } else { none }
}

fn decode_byte_string(read literal: [u8], span: Span, mut diagnostics: Diagnostics, decode: bool): (List<u8>, usize)? {
    if literal.len() < 3usize || literal[0usize] != b'b' ||
        literal[1usize] != b'"' || literal[literal.len() - 1usize] != b'"' {
        diagnostics.report(Phase.Lex, span, "expected a byte string literal")
        return none
    }
    decode_text(literal, span, mut diagnostics, decode, true)
}

fn decode_text(read literal: [u8], span: Span, mut diagnostics: Diagnostics, decode: bool, bytes: bool): (List<u8>, usize)? {
    var value = new<u8>()
    var index = if bytes { 2usize } else { 1usize }
    let end = literal.len() - 1
    var length = 0usize
    while index < end {
        var byte = literal[index]
        index += 1
        if byte == b'\\' {
            if index == end {
                diagnostics.report(Phase.Lex, span, "incomplete text escape")
                return none
            }
            let escape = literal[index]
            index += 1
            if escape == b'u' && !bytes {
                let present(scalar) = unicode_escape(literal, end, mut index, span, mut diagnostics) else { return none }
                let width = if scalar < 0x80u32 { 1u32 } else if scalar < 0x800u32 { 2u32 }
                    else if scalar < 0x10000u32 { 3u32 } else { 4u32 }
                if decode {
                    if width == 1u32 { value.push(scalar as u8) }
                    else {
                        let prefix = (0xffu32 << (8u32 - width)) & 0xffu32
                        var shift = (width - 1u32) * 6u32
                        value.push((prefix | (scalar >> shift)) as u8)
                        while shift != 0u32 {
                            shift -= 6u32
                            value.push((0x80u32 | ((scalar >> shift) & 0x3fu32)) as u8)
                        }
                    }
                }
                length += width as usize
                continue
            }
            byte = match escape {
                b'\\' => b'\\', b'"' => b'"', b'n' => 10u8, b'r' => 13u8, b't' => 9u8, b'0' => 0u8,
                b'x' => {
                    if end - index < 2 {
                        diagnostics.report(Phase.Lex, span, "incomplete byte escape")
                        return none
                    }
                    let high = hex(literal[index])
                    let low = hex(literal[index + 1])
                    index += 2
                    if let present(a) = high, let present(b) = low, (bytes || a < 8u32) { (a * 16u32 + b) as u8 }
                    else {
                        if bytes { diagnostics.report(Phase.Lex, span, "byte escape requires two hexadecimal digits") }
                        else { diagnostics.report(Phase.Lex, span, "text byte escape requires an ASCII value") }
                        return none
                    }
                },
                b'\'' => b'\'',
                _ => {
                    diagnostics.report(Phase.Lex, span, "unsupported constant text escape")
                    return none
                }
            }
        } else if bytes && byte >= 128u8 {
            diagnostics.report(Phase.Lex, span, "byte text must contain only ASCII characters")
            return none
        }
        if decode { value.push(take byte) }
        length += 1usize
    }
    present((take value, length))
}

pub fn character_value(read literal: [u8], byte: bool, span: Span, mut diagnostics: Diagnostics): u32? {
    let begin = if byte { 1usize } else { 0usize }
    if literal.len() < begin + 3 || literal[begin] != b'\'' || literal[literal.len() - 1] != b'\'' {
        diagnostics.report(Phase.Lex, span, "unterminated character literal")
        return none
    }
    let start = begin + 1
    let end = literal.len() - 1
    let length = end - start
    var value = 0u32
    if literal[start] == b'\\' {
        if length < 2 {
            diagnostics.report(Phase.Lex, span, "incomplete character escape")
            return none
        }
        let escape = literal[start + 1]
        if (escape == b'u' && !byte) || (escape == b'x' && byte) {
            let unicode = escape == b'u'
            if unicode && (length < 5 || literal[start + 2] != b'{' || literal[end - 1] != b'}') {
                diagnostics.report(Phase.Lex, span, "Unicode escape requires '\\u{hex}'")
                return none
            }
            if !unicode && length != 4 {
                diagnostics.report(Phase.Lex, span, "byte escape requires two hexadecimal digits")
                return none
            }
            let first = start + if unicode { 3usize } else { 2usize }
            let stop = end - if unicode { 1usize } else { 0usize }
            var valid = stop > first && stop - first <= 6
            var index = first
            while index < stop && valid {
                match hex(literal[index]) {
                    present(digit) => { value = value * 16u32 + digit },
                    none => { valid = false }
                }
                index += 1
            }
            if !valid {
                if unicode { diagnostics.report(Phase.Lex, span, "invalid Unicode scalar escape") }
                else { diagnostics.report(Phase.Lex, span, "invalid byte escape") }
                return none
            }
        } else {
            if length != 2 {
                diagnostics.report(Phase.Lex, span, "character literal must contain exactly one scalar")
                return none
            }
            value = match escape {
                b'n' => 10u32, b'r' => 13u32, b't' => 9u32, b'0' => 0u32,
                b'\\' => 92u32, b'\'' => 39u32,
                _ => {
                    diagnostics.report(Phase.Lex, span, "invalid character escape")
                    return none
                }
            }
        }
    } else {
        let first = literal[start]
        let width = if first < 128u8 { 1usize } else if first < 0xe0u8 { 2usize }
        else if first < 0xf0u8 { 3usize } else { 4usize }
        if length != width {
            diagnostics.report(Phase.Lex, span, "character literal must contain exactly one scalar")
            return none
        }
        if byte && width != 1 {
            diagnostics.report(Phase.Lex, span, "byte literal must contain exactly one ASCII byte")
            return none
        }
        value = if width == 1 { first as u32 } else { (first & (0x7fu8 >> width)) as u32 }
        var index = 1usize
        while index < width {
            value = (value << 6u32) | (literal[start + index] & 0x3fu8) as u32
            index += 1
        }
    }
    if value > (if byte { 255u32 } else { 0x10ffffu32 }) || (!byte && value >= 0xd800u32 && value <= 0xdfffu32) {
        diagnostics.report(Phase.Lex, span, "literal is not a valid Unicode scalar")
        return none
    }
    present(value)
}

pub fn validate_text(read literal: [u8], span: Span, mut diagnostics: Diagnostics): Unit {
    let bytes = literal.len() != 0 && literal[0usize] == b'b'
    let start = if bytes { 1usize } else { 0usize }
    if literal.len() >= start + 3 && literal[start] == b'"' && literal[start + 1] == b'"' && literal[start + 2] == b'"' {
        let _ = decode_block(read literal, bytes, span, mut diagnostics, false)
        return
    }
    if literal.len() < start + 2 || literal[start] != b'"' || literal[literal.len() - 1] != b'"' {
        diagnostics.report(Phase.Lex, span, "unterminated text literal")
        return
    }
    validate_content(read literal, start + 1, literal.len() - 1, bytes, span, mut diagnostics)
}

fn line_break(byte: u8): bool { byte == 10u8 || byte == 13u8 }

fn decode_block(read literal: [u8], bytes: bool, span: Span, mut diagnostics: Diagnostics, decode: bool): List<u8>? {
    if bytes { diagnostics.report(Phase.Lex, span, "byte text blocks are reserved"); return none }
    var value = new<u8>()
    let count = literal.len()
    if count < 6 || literal[count - 1] != b'"' || literal[count - 2] != b'"' || literal[count - 3] != b'"' {
        diagnostics.report(Phase.Lex, span, "unterminated text block")
        return none
    }
    let end = count - 3
    var first = 3usize
    while first < end && !line_break(literal[first]) { first += 1 }
    if first == end { diagnostics.report(Phase.Lex, span, "unterminated text block"); return none }
    let crlf = literal[first] == 13u8 && first + 1 < end && literal[first + 1] == 10u8
    let content = if crlf { first + 2 } else { first + 1 }
    var last = end
    while last > content && !line_break(literal[last - 1]) { last -= 1 }
    if last == content { return present(take value) }
    var scan = last
    while scan < end {
        if literal[scan] != 32u8 && literal[scan] != 9u8 { diagnostics.report(Phase.Lex, span, "unterminated text block"); return none }
        scan += 1
    }
    var content_end = last - 1
    if literal[content_end] == 10u8 && content_end > content && literal[content_end - 1] == 13u8 { content_end -= 1 }
    let width = end - last
    var line = content
    while true {
        var stop = line
        while stop < content_end && !line_break(literal[stop]) { stop += 1 }
        var indented = stop - line >= width
        var offset = 0usize
        while indented && offset < width {
            if literal[line + offset] != literal[last + offset] { indented = false }
            offset += 1
        }
        if !indented {
            var cursor = line
            while cursor < stop {
                if literal[cursor] != 32u8 && literal[cursor] != 9u8 {
                    diagnostics.report(Phase.Lex, span, "text block line is indented less than its closing \"\"\"")
                    return none
                }
                cursor += 1
            }
        }
        if decode && indented {
            for position in line + width..stop {
                let byte = literal[position]
                value.push(take byte)
            }
        }
        if stop == content_end { break }
        if decode { value.push(10u8) }
        let pair = literal[stop] == 13u8 && stop + 1 < content_end && literal[stop + 1] == 10u8
        line = if pair { stop + 2 } else { stop + 1 }
    }
    present(take value)
}

fn unicode_escape(read literal: [u8], end: usize, mut index: usize, span: Span, mut diagnostics: Diagnostics): u32? {
    if index == end || literal[index] != b'{' {
        diagnostics.report(Phase.Lex, span, "Unicode escape requires '\\u{hex}'")
        return none
    }
    index += 1
    let begin = index
    var close = index
    while close < end && literal[close] != b'}' { close += 1 }
    if close == end {
        diagnostics.report(Phase.Lex, span, "Unicode escape requires '\\u{hex}'")
        return none
    }
    var valid = close > begin && close - begin <= 6
    var value = 0u32
    while valid && index < close {
        match hex(literal[index]) { present(part) => { value = value * 16u32 + part }, none => { valid = false } }
        index += 1
    }
    if !valid || value > 0x10ffffu32 || (value >= 0xd800u32 && value <= 0xdfffu32) {
        diagnostics.report(Phase.Lex, span, "invalid Unicode scalar escape")
        return none
    }
    index = close + 1
    present(value)
}

pub fn validate_fragment(read literal: [u8], span: Span, mut diagnostics: Diagnostics): Unit {
    validate_content(read literal, 0usize, literal.len(), false, span, mut diagnostics)
}

fn validate_content(read literal: [u8], start: usize, end: usize, bytes: bool, span: Span, mut diagnostics: Diagnostics): Unit {
    var index = start
    while index < end {
        let byte = literal[index]
        index += 1
        if byte != b'\\' {
            if bytes && byte >= 128u8 { diagnostics.report(Phase.Lex, span, "byte text must contain only ASCII characters"); return }
            continue
        }
        if index == end { diagnostics.report(Phase.Lex, span, "incomplete text escape"); return }
        let escape = literal[index]
        index += 1
        if escape == b'n' || escape == b'r' || escape == b't' || escape == b'0' || escape == b'\\' || escape == b'"' || escape == b'\'' { continue }
        if escape == b'x' {
            var value = 0u32
            var valid = end - index >= 2
            var digit = 0usize
            while valid && digit < 2 {
                match hex(literal[index + digit]) { present(part) => { value = value * 16u32 + part }, none => { valid = false } }
                digit += 1
            }
            if !valid || (!bytes && value > 127u32) {
                if bytes { diagnostics.report(Phase.Lex, span, "byte escape requires two hexadecimal digits") }
                else { diagnostics.report(Phase.Lex, span, "text byte escape requires two hexadecimal digits no greater than 7f") }
                return
            }
            index += 2
        } else if escape == b'u' && !bytes {
            if unicode_escape(literal, end, mut index, span, mut diagnostics).is_none() { return }
        } else { diagnostics.report(Phase.Lex, span, "invalid text escape"); return }
    }
}
