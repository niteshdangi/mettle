import alloc.vec.{ List, with_capacity }
import core.text.Text
import super.documentation.{ DocItem, DocLine, DocPage }

pub copy enum DocBlockKind { Paragraph, Heading, List, Code }
pub type DocBlock {
    pub kind: DocBlockKind
    pub level: usize
    pub info: List<u8>
    pub lines: List<List<u8>>
    pub line: usize
}

fn owned(read bytes: [u8]): List<u8> {
    var result = with_capacity<u8>(bytes.len())
    result.extend_from_slice(bytes)
    result
}

fn horizontal_space(byte: u8): bool { byte == b' ' || byte == b'\t' }

fn trimmed<region r>(read bytes: [u8] from r): read [u8] from r {
    var begin = 0usize
    var end = bytes.len()
    while begin < end && horizontal_space(bytes[begin]) { begin += 1 }
    while begin < end && horizontal_space(bytes[end - 1]) { end -= 1 }
    read bytes[begin..end]
}

pub fn doc_blocks(read docs: List<DocLine>): List<DocBlock> {
    var blocks = List<DocBlock>()
    var at = 0usize
    while at < docs.len() {
        let text = trimmed(docs[at].text.as_slice())
        if text.is_empty() { at += 1; continue }
        if text.starts_with("```".as_bytes()) {
            let info = owned(trimmed(read text[3usize..text.len()]))
            at += 1
            let line = if at < docs.len() { docs[at].number } else { 0usize }
            var code = List<List<u8>>()
            while at < docs.len() && trimmed(docs[at].text.as_slice()) != "```".as_bytes() {
                code.push(owned(docs[at].text.as_slice()))
                at += 1
            }
            if at < docs.len() { at += 1 }
            blocks.push(DocBlock(DocBlockKind.Code, 0usize, take info, take code, line))
            continue
        }
        var hashes = 0usize
        while hashes < text.len() && text[hashes] == b'#' { hashes += 1 }
        let heading = hashes != 0 && hashes <= 6 && hashes < text.len() && text[hashes] == b' '
        let bullet = text.starts_with("- ".as_bytes()) || text.starts_with("* ".as_bytes())
        if heading {
            var lines = List<List<u8>>()
            lines.push(owned(trimmed(read text[hashes..text.len()])))
            blocks.push(DocBlock(DocBlockKind.Heading, hashes, List<u8>(), take lines, docs[at].number))
        } else {
            let kind = if bullet { DocBlockKind.List } else { DocBlockKind.Paragraph }
            let extent = if bullet { trimmed(read text[2usize..text.len()]) } else { text }
            if !blocks.is_empty() && at != 0 && !trimmed(docs[at - 1].text.as_slice()).is_empty() {
                let i = blocks.len() - 1
                let previous = blocks[i].kind
                if (previous as u32) == (kind as u32) {
                    blocks[i].lines.push(owned(extent))
                    at += 1
                    continue
                }
                if let DocBlockKind.List = previous, docs[at].text[0usize] == b' ' {
                    let j = blocks[i].lines.len() - 1
                    blocks[i].lines[j].push(b' ')
                    blocks[i].lines[j].extend_from_slice(text)
                    at += 1
                    continue
                }
            }
            var lines = List<List<u8>>()
            lines.push(owned(extent))
            blocks.push(DocBlock(kind, 0usize, List<u8>(), take lines, docs[at].number))
        }
        at += 1
    }
    blocks
}

pub copy enum DoctestMode { Run, NoRun, Ignore, ShouldPanic, CompileFail }
pub type DoctestFence { pub mettle: bool; pub mode: DoctestMode; pub phase: List<u8> }
pub type Doctest {
    pub mode: DoctestMode
    pub phase: List<u8>
    pub insertion: usize?
    pub line: usize
    pub name: List<u8>
    pub code: List<u8>
}

fn separator(byte: u8): bool { byte == b',' || horizontal_space(byte) }

pub fn doctest_fence(read info: [u8]): DoctestFence {
    var mettle = true
    var fail = false
    var ignore = false
    var panic = false
    var skip = false
    var phase = List<u8>()
    var i = 0usize
    while i < info.len() {
        if separator(info[i]) { i += 1; continue }
        let begin = i
        while i < info.len() && !separator(info[i]) { i += 1 }
        let word = read info[begin..i]
        if word == "mettle".as_bytes() { continue }
        if word == "ignore".as_bytes() { ignore = true }
        else if word == "no_run".as_bytes() { skip = true }
        else if word == "should_panic".as_bytes() { panic = true }
        else if word == "compile_fail".as_bytes() { fail = true }
        else if word.starts_with("compile_fail(".as_bytes()) && word.ends_with(")".as_bytes()) {
            fail = true
            phase = owned(read word[13usize..word.len() - 1])
        } else { mettle = false }
    }
    let mode = if ignore { DoctestMode.Ignore }
        else if fail { DoctestMode.CompileFail }
        else if panic { DoctestMode.ShouldPanic }
        else if skip { DoctestMode.NoRun }
        else { DoctestMode.Run }
    DoctestFence(mettle, mode, take phase)
}

pub fn hidden_doctest_line(read bytes: [u8]): bool {
    bytes.len() == 1 && bytes[0usize] == b'~' || bytes.starts_with("~ ".as_bytes())
}

pub parent fn decimal(mut out: List<u8>, value: usize): Unit {
    if value >= 10 { decimal(mut out, value / 10) }
    out.push(b'0' + (value % 10) as u8)
}

fn examples(read docs: List<DocLine>, read page: [u8], read owner: [u8], insertion: usize?,
    mut out: List<Doctest>): Unit {
    for block in doc_blocks(docs) {
        if let DocBlockKind.Code = block.kind {
            let fence = doctest_fence(block.info.as_slice())
            if !fence.mettle { continue }
            var code = List<u8>()
            var blank = true
            for line in block.lines.as_slice() {
                let bytes = line.as_slice()
                let contents = if hidden_doctest_line(bytes) {
                    if bytes.len() > 2 { read bytes[2usize..bytes.len()] } else { "".as_bytes() }
                } else { bytes }
                blank = blank && trimmed(contents).is_empty()
                code.extend_from_slice(contents)
                code.push(b'\n')
            }
            if blank { continue }
            var name = owned(page)
            name.extend_from_slice(" - ".as_bytes())
            name.extend_from_slice(owner)
            name.extend_from_slice(" (line ".as_bytes())
            decimal(mut name, block.line)
            name.push(b')')
            out.push(Doctest(fence.mode, take fence.phase, insertion, block.line, take name, take code))
        }
    }
}

fn item_examples(read item: DocItem, read page: [u8], read prefix: [u8], enclosing: usize?,
    mut out: List<Doctest>): Unit {
    let insertion = if item.body_end.is_present() { item.body_end } else { enclosing }
    var owner = owned(prefix)
    if !owner.is_empty() { owner.push(b'.') }
    owner.extend_from_slice(item.name.as_slice())
    examples(item.docs, page, owner.as_slice(), insertion, mut out)
    for member in item.members.as_slice() { item_examples(member, page, owner.as_slice(), insertion, mut out) }
}

pub fn doctests(read page: DocPage, read name: [u8]): List<Doctest> {
    var out = List<Doctest>()
    examples(page.docs, name, "(module)".as_bytes(), none, mut out)
    for item in page.items.as_slice() { item_examples(item, name, "".as_bytes(), none, mut out) }
    out
}

fn program_entry(read code: [u8]): usize? {
    var at = 0usize
    while at < code.len() {
        let line = read code[at..code.len()]
        if line.starts_with("fn main(".as_bytes()) { return present(at) }
        while at < code.len() && code[at] != b'\n' { at += 1 }
        if at < code.len() { at += 1 }
    }
    none
}

pub fn doctest_overlay(read source: [u8], read tests: List<Doctest>, read picks: [usize]): List<u8> {
    var order = with_capacity<(usize, usize)>(picks.len())
    for i in 0usize..picks.len() {
        let insertion = tests[picks[i]].insertion
        let at = if let present(at) = insertion, at < source.len() { at } else { source.len() }
        order.push((at, i))
    }
    order.sort()
    var out = with_capacity<u8>(source.len())
    var previous = 0usize
    for (offset, i) in order.as_slice() {
        let index = picks[i]
        let test = read tests[index]
        let code = test.code.as_slice()
        out.extend_from_slice(read source[previous..offset])
        previous = offset
        out.push(b'\n')
        let entry = program_entry(code)
        if let present(at) = entry { out.extend_from_slice(read code[0usize..at]) }
        out.extend_from_slice("@test\n".as_bytes())
        match test.mode {
            DoctestMode.ShouldPanic => out.extend_from_slice("@should_panic\n".as_bytes()),
            DoctestMode.NoRun => out.extend_from_slice("@ignore(\"no_run\")\n".as_bytes()),
            _ => {}
        }
        out.extend_from_slice("fn __doctest_".as_bytes())
        decimal(mut out, index)
        if let present(at) = entry { out.extend_from_slice(read code[at + 7..code.len()]) }
        else {
            out.extend_from_slice("() {\n".as_bytes())
            out.extend_from_slice(code)
            out.extend_from_slice("}\n".as_bytes())
        }
    }
    out.extend_from_slice(read source[previous..source.len()])
    out
}

@test
fn keeps_doctests_in_their_original_module(): Unit {
    let source = "module nested {\n//! ```mettle, no_run\n//! ~ const X: i32 = 1\n//! fn main() { let _ = X }\n//! ```\n}\n"
    let success(page) = capture super.documentation.extract_docs(source.as_bytes(), 0u32, true) else {
        assert(false, "documentation source rejected")
        return
    }
    let tests = doctests(page, "example".as_bytes())
    assert(tests.len() == 1 && tests[0usize].name.as_slice() == "example - nested (line 3)".as_bytes(),
        "wrong doctest scope or original line")
    let overlay = doctest_overlay(source.as_bytes(), tests, [0usize])
    assert(overlay.as_slice().ends_with("\nconst X: i32 = 1\n@test\n@ignore(\"no_run\")\nfn __doctest_0() { let _ = X }\n}\n".as_bytes()),
        "overlay failed to keep markup out or moved code outside the module")
    let fence = doctest_fence("should_panic,compile_fail(ownership),ignore".as_bytes())
    assert(fence.phase.as_slice() == "ownership".as_bytes() && (fence.mode as u32) == (DoctestMode.Ignore as u32),
        "fence phase or option precedence changed")
}
