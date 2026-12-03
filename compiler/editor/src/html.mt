import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.Span
import mettle_syntax.NodeKind
import super.documentation.{ DocItem, DocLine, DocPage }
import super.doctest.{ DocBlockKind, DoctestMode, decimal, doc_blocks, doctest_fence, hidden_doctest_line }

pub type NamedDocPage { pub name: List<u8>; pub path: List<u8>; pub page: DocPage }
pub type DocFile { pub name: List<u8>; pub bytes: List<u8> }
pub type DocReference { pub span: Span; pub spelling: List<u8> }
pub type DocLink { pub span: Span; pub spelling: List<u8>; pub target: List<u8> }
type SearchEntry { name: List<u8>; href: List<u8> }
alias LinkTable = Map<(u32, u32, List<u8>), List<u8>>

fn bytes(read text: [u8]): List<u8> {
    var result = with_capacity<u8>(text.len())
    result.extend_from_slice(text)
    result
}

fn escaped(mut out: List<u8>, read text: [u8]): Unit {
    for byte in text {
        match byte {
            b'&' => out.extend_from_slice("&amp;".as_bytes()),
            b'<' => out.extend_from_slice("&lt;".as_bytes()),
            b'>' => out.extend_from_slice("&gt;".as_bytes()),
            b'"' => out.extend_from_slice("&quot;".as_bytes()),
            _ => out.push(byte)
        }
    }
}

pub parent fn json_string(mut out: List<u8>, read text: [u8]): Unit {
    let hex = "0123456789abcdef".as_bytes()
    out.push(b'"')
    for byte in text {
        if byte == b'"' || byte == b'\\' {
            out.push(b'\\')
            out.push(byte)
        } else if byte < 32u8 {
            out.extend_from_slice("\\u00".as_bytes())
            let high = hex[(byte >> 4) as usize]
            let low = hex[(byte & 15u8) as usize]
            out.push(high)
            out.push(low)
        } else { out.push(byte) }
    }
    out.push(b'"')
}

copy type Reference { begin: usize; end: usize; next: usize }

fn path_character(byte: u8): bool {
    byte >= b'a' && byte <= b'z' || byte >= b'A' && byte <= b'Z' ||
        byte >= b'0' && byte <= b'9' || byte == b'_' || byte == b'.'
}

fn reference(read text: [u8], at: usize, explicit: bool): Reference {
    if explicit && text[at] == b'[' {
        var close = at + 1
        while close < text.len() && text[close] != b']' { close += 1 }
        if close < text.len() && (close + 1 == text.len() || text[close + 1] != b'(') {
            return Reference(at + 1, close, close + 1)
        }
    }
    if text[at] != b'.' && path_character(text[at]) {
        var end = at + 1
        while end < text.len() && path_character(text[end]) { end += 1 }
        while end > at + 1 && text[end - 1] == b'.' { end -= 1 }
        let spelling = read text[at..end]
        if spelling.contains(b'.') { return Reference(at, end, end) }
        return Reference(end, end, end)
    }
    Reference(at + 1, at + 1, at + 1)
}

fn references(mut out: List<DocReference>, read text: [u8], span: Span, explicit: bool): Unit {
    var at = 0usize
    while at < text.len() {
        let found = reference(text, at, explicit)
        if found.begin < found.end {
            out.push(DocReference(span, bytes(read text[found.begin..found.end])))
        }
        at = found.next
    }
}

fn text_references(mut out: List<DocReference>, read doc: List<DocLine>): Unit {
    if doc.is_empty() { return }
    let span = doc[0usize].span
    for block in doc_blocks(doc) {
        if let DocBlockKind.Code = block.kind { continue }
        for line in block.lines.as_slice() { references(mut out, line.as_slice(), span, true) }
    }
}

fn item_references(mut out: List<DocReference>, read item: DocItem): Unit {
    references(mut out, item.signature.as_slice(), item.span, false)
    text_references(mut out, item.docs)
    for member in item.members.as_slice() { item_references(mut out, member) }
}

pub fn doc_references(read page: DocPage): List<DocReference> {
    var out = List<DocReference>()
    text_references(mut out, page.docs)
    for item in page.items.as_slice() { item_references(mut out, item) }
    out
}

fn linked_text(mut out: List<u8>, read text: [u8], span: Span, explicit: bool, read links: LinkTable): Unit {
    var at = 0usize
    while at < text.len() {
        let found = reference(text, at, explicit)
        if found.begin < found.end {
            let spelling = read text[found.begin..found.end]
            let key = (span.source, span.begin, bytes(spelling))
            if let present(href) = links.get(key) {
                out.extend_from_slice("<a href=\"".as_bytes())
                escaped(mut out, href.as_slice())
                out.extend_from_slice("\">".as_bytes())
                escaped(mut out, spelling)
                out.extend_from_slice("</a>".as_bytes())
            } else { escaped(mut out, spelling) }
        } else { escaped(mut out, read text[at..found.next]) }
        at = found.next
    }
}

fn inline_text(mut out: List<u8>, read text: [u8], span: Span, read links: LinkTable): Unit {
    var start = 0usize
    var at = 0usize
    while at < text.len() {
        if text[at] != b'`' { at += 1; continue }
        var close = at + 1
        while close < text.len() && text[close] != b'`' { close += 1 }
        if close == text.len() { break }
        linked_text(mut out, read text[start..at], span, true, links)
        out.extend_from_slice("<code>".as_bytes())
        linked_text(mut out, read text[at + 1..close], span, true, links)
        out.extend_from_slice("</code>".as_bytes())
        at = close + 1
        start = at
    }
    linked_text(mut out, read text[start..text.len()], span, true, links)
}

fn render_text(mut out: List<u8>, read doc: List<DocLine>, read links: LinkTable): Unit {
    if doc.is_empty() { return }
    let span = doc[0usize].span
    for block in doc_blocks(doc) {
        match block.kind {
            DocBlockKind.Paragraph => {
                out.extend_from_slice("<p>".as_bytes())
                for i in 0usize..block.lines.len() {
                    if i != 0 { out.push(b' ') }
                    inline_text(mut out, block.lines[i].as_slice(), span, links)
                }
                out.extend_from_slice("</p>\n".as_bytes())
            },
            DocBlockKind.Heading => {
                let level = if block.level < 3 { block.level + 3 } else { 6usize }
                out.extend_from_slice("<h".as_bytes())
                decimal(mut out, level)
                out.push(b'>')
                inline_text(mut out, block.lines[0usize].as_slice(), span, links)
                out.extend_from_slice("</h".as_bytes())
                decimal(mut out, level)
                out.extend_from_slice(">\n".as_bytes())
            },
            DocBlockKind.List => {
                out.extend_from_slice("<ul>\n".as_bytes())
                for line in block.lines.as_slice() {
                    out.extend_from_slice("<li>".as_bytes())
                    inline_text(mut out, line.as_slice(), span, links)
                    out.extend_from_slice("</li>\n".as_bytes())
                }
                out.extend_from_slice("</ul>\n".as_bytes())
            },
            DocBlockKind.Code => {
                out.extend_from_slice("<figure>".as_bytes())
                let fence = doctest_fence(block.info.as_slice())
                if !block.info.is_empty() && (!fence.mettle || (fence.mode as u32) != (DoctestMode.Run as u32)) {
                    out.extend_from_slice("<figcaption>".as_bytes())
                    escaped(mut out, block.info.as_slice())
                    out.extend_from_slice("</figcaption>".as_bytes())
                }
                out.extend_from_slice("<pre><code>".as_bytes())
                var separator = false
                for line in block.lines.as_slice() {
                    if hidden_doctest_line(line.as_slice()) { continue }
                    if separator { out.push(b'\n') }
                    escaped(mut out, line.as_slice())
                    separator = true
                }
                out.extend_from_slice("</code></pre></figure>\n".as_bytes())
            }
        }
    }
}

fn html_header(read title: [u8]): List<u8> {
    var out = bytes("<!doctype html>\n<html lang=\"en\">\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">\n<title>".as_bytes())
    escaped(mut out, title)
    out.extend_from_slice("</title>\n<link rel=\"stylesheet\" href=\"style.css\">\n<main>\n".as_bytes())
    out
}

fn slug(mut out: List<u8>, read title: [u8], fallback: u8): Unit {
    for byte in title {
        let valid = byte >= b'a' && byte <= b'z' || byte >= b'A' && byte <= b'Z' ||
            byte >= b'0' && byte <= b'9' || "-_.".as_bytes().contains(byte)
        out.push(if valid { byte } else { fallback })
    }
}

fn unique(read base: [u8], read extension: [u8], mut used: Set<List<u8>>): List<u8> {
    var suffix = 1usize
    loop {
        var name = bytes(base)
        if suffix != 1 {
            name.push(b'-')
            decimal(mut name, suffix)
        }
        name.extend_from_slice(extension)
        if used.insert(bytes(name.as_slice())) { return name }
        suffix += 1
    }
}

fn section(kind: NodeKind): usize {
    match kind {
        NodeKind.ModuleDeclaration => 0usize,
        NodeKind.Product | NodeKind.Union => 1usize,
        NodeKind.Enumeration => 2usize,
        NodeKind.Interface => 3usize,
        NodeKind.Function => 4usize,
        NodeKind.Constant | NodeKind.Static => 5usize,
        NodeKind.Alias | NodeKind.AssociatedType => 6usize,
        NodeKind.MacroDefinition => 7usize,
        _ => 8usize
    }
}

fn kind_name(kind: NodeKind): read Text from static {
    match kind {
        NodeKind.ModuleDeclaration => "module",
        NodeKind.Product | NodeKind.AssociatedType => "type",
        NodeKind.Union => "union",
        NodeKind.Enumeration => "enum",
        NodeKind.Interface => "interface",
        NodeKind.Function => "function",
        NodeKind.Constant | NodeKind.Static => "constant",
        NodeKind.Alias => "alias",
        NodeKind.MacroDefinition => "macro",
        _ => "implementation"
    }
}

type Writer { file: List<u8>; used: Set<List<u8>>; search: List<SearchEntry>; collect: bool }

extend Writer {
    mut fn anchor(read prefix: [u8], read qualified: [u8], read name: [u8]): List<u8> {
        var base = bytes(prefix)
        if !base.is_empty() { base.push(b'.') }
        slug(mut base, name, b'.')
        let id = unique(base.as_slice(), "".as_bytes(), mut self.used)
        if !self.collect { return id }
        var key = bytes(qualified)
        key.push(b'.')
        key.extend_from_slice(name)
        var href = bytes(self.file.as_slice())
        href.push(b'#')
        href.extend_from_slice(id.as_slice())
        self.search.push(SearchEntry(take key, take href))
        id
    }

    mut fn items(mut out: List<u8>, read items: List<DocItem>, read prefix: [u8], read qualified: [u8],
        read path: [u8], read links: LinkTable): Unit {
        let sections = ["Modules", "Types", "Enums", "Interfaces", "Functions", "Constants",
            "Aliases", "Macros", "Implementations"]
        var order = with_capacity<(usize, List<u8>, usize)>(items.len())
        for i in 0usize..items.len() {
            order.push((section(items[i].kind), bytes(items[i].name.as_slice()), i))
        }
        order.sort()
        var previous: usize? = none
        for (group, _, i) in order.as_slice() {
            if !self.collect && previous != present(group) {
                if previous.is_present() { out.extend_from_slice("</section>\n".as_bytes()) }
                out.extend_from_slice("<section>\n<h2>".as_bytes())
                out.extend_from_slice(sections[group].as_bytes())
                out.extend_from_slice("</h2>\n".as_bytes())
                previous = present(group)
            }
            self.item(mut out, items[i], prefix, qualified, path, links)
        }
        if previous.is_present() { out.extend_from_slice("</section>\n".as_bytes()) }
    }

    mut fn item(mut out: List<u8>, read item: DocItem, read prefix: [u8], read qualified: [u8],
        read path: [u8], read links: LinkTable): Unit {
        let id = self.anchor(prefix, qualified, item.name.as_slice())
        var name = bytes(qualified)
        name.push(b'.')
        name.extend_from_slice(item.name.as_slice())
        if self.collect {
            if item.kind.is(NodeKind.ModuleDeclaration) {
                self.items(mut out, item.members, id.as_slice(), name.as_slice(), path, links)
            } else {
                for member in item.members.as_slice() {
                    let _ = self.anchor(id.as_slice(), name.as_slice(), member.name.as_slice())
                }
            }
            return
        }
        out.extend_from_slice("<article id=\"".as_bytes())
        out.extend_from_slice(id.as_slice())
        out.extend_from_slice("\">\n<h3><a href=\"#".as_bytes())
        out.extend_from_slice(id.as_slice())
        out.extend_from_slice("\">".as_bytes())
        if item.kind.is(NodeKind.Extension) || item.kind.is(NodeKind.NegativeExtension) {
            escaped(mut out, "extend".as_bytes())
        } else { escaped(mut out, item.name.as_slice()) }
        out.extend_from_slice("</a><span class=\"kind\">".as_bytes())
        out.extend_from_slice(kind_name(item.kind).as_bytes())
        out.extend_from_slice("</span><span class=\"src\">".as_bytes())
        escaped(mut out, path)
        out.push(b':')
        decimal(mut out, item.line)
        out.extend_from_slice("</span></h3>\n<pre class=\"sig\"><code>".as_bytes())
        for attribute in item.attributes.as_slice() {
            escaped(mut out, attribute.as_slice())
            out.push(b'\n')
        }
        linked_text(mut out, item.signature.as_slice(), item.span, false, links)
        out.extend_from_slice("</code></pre>\n".as_bytes())
        render_text(mut out, item.docs, links)
        if item.kind.is(NodeKind.ModuleDeclaration) {
            out.extend_from_slice("<div class=\"nested\">\n".as_bytes())
            self.items(mut out, item.members, id.as_slice(), name.as_slice(), path, links)
            out.extend_from_slice("</div>\n".as_bytes())
        } else if !item.members.is_empty() {
            out.extend_from_slice("<dl class=\"members\">\n".as_bytes())
            for member in item.members.as_slice() {
                let member_id = self.anchor(id.as_slice(), name.as_slice(), member.name.as_slice())
                out.extend_from_slice("<dt id=\"".as_bytes())
                out.extend_from_slice(member_id.as_slice())
                out.extend_from_slice("\"><code>".as_bytes())
                linked_text(mut out, member.signature.as_slice(), member.span, false, links)
                out.extend_from_slice("</code></dt>\n<dd>".as_bytes())
                render_text(mut out, member.docs, links)
                out.extend_from_slice("</dd>\n".as_bytes())
            }
            out.extend_from_slice("</dl>\n".as_bytes())
        }
        out.extend_from_slice("</article>\n".as_bytes())
    }
}

pub fn render_linked_docs(read pages: List<NamedDocPage>, read resolved: [DocLink]): List<DocFile> {
    var used = Set<List<u8>>()
    let _ = used.insert(bytes("index.html".as_bytes()))
    var files = with_capacity<DocFile>(pages.len() + 5)
    var search = List<SearchEntry>()
    var page_order = with_capacity<(List<u8>, usize)>(pages.len())
    for i in 0usize..pages.len() { page_order.push((bytes(pages[i].name.as_slice()), i)) }
    page_order.sort()
    var names = with_capacity<List<u8>>(pages.len())
    var links = LinkTable()
    var sink = List<u8>()
    for (_, i) in page_order.as_slice() {
        let entry = read pages[i]
        let name = entry.name.as_slice()
        var base = List<u8>()
        slug(mut base, name, b'_')
        let file = unique(base.as_slice(), ".html".as_bytes(), mut used)
        var writer = Writer(bytes(file.as_slice()), Set<List<u8>>(), List<SearchEntry>(), true)
        writer.items(mut sink, entry.page.items, "".as_bytes(), name, entry.path.as_slice(), links)
        search.push(SearchEntry(bytes(name), bytes(file.as_slice())))
        search.append(mut writer.search)
        names.push(take file)
    }
    if !resolved.is_empty() {
        var targets = Map<List<u8>, usize>()
        let unknown = search.len()
        for i in 0usize..search.len() {
            let key = bytes(search[i].name.as_slice())
            let entry = if targets.get(key).is_present() { unknown } else { i }
            let _ = targets.insert(take key, entry)
        }
        for link in resolved {
            if let present(found) = targets.get(link.target), *found != unknown {
                let key = (link.span.source, link.span.begin, bytes(link.spelling.as_slice()))
                let _ = links.insert(take key, bytes(search[*found].href.as_slice()))
            }
        }
    }
    var index = html_header("Documentation".as_bytes())
    index.extend_from_slice("<h1>Documentation</h1>\n<label>Search <input id=\"search\" type=\"search\"></label>\n<ul id=\"results\"></ul>\n<ul class=\"modules\">\n".as_bytes())
    for position in 0usize..page_order.len() {
        let i = page_order[position].1
        let entry = read pages[i]
        let name = entry.name.as_slice()
        let file = names[position].as_slice()
        index.extend_from_slice("<li><a href=\"".as_bytes())
        index.extend_from_slice(file)
        index.extend_from_slice("\"><code>".as_bytes())
        escaped(mut index, name)
        index.extend_from_slice("</code></a></li>\n".as_bytes())
        var out = html_header(name)
        out.extend_from_slice("<nav><a href=\"index.html\">All modules</a></nav>\n<h1>".as_bytes())
        escaped(mut out, name)
        out.extend_from_slice("</h1>\n<p class=\"src\">".as_bytes())
        escaped(mut out, entry.path.as_slice())
        out.extend_from_slice("</p>\n".as_bytes())
        render_text(mut out, entry.page.docs, links)
        var writer = Writer(List<u8>(), Set<List<u8>>(), List<SearchEntry>(), false)
        writer.items(mut out, entry.page.items, "".as_bytes(), name, entry.path.as_slice(), links)
        out.extend_from_slice("</main>\n".as_bytes())
        files.push(DocFile(bytes(file), take out))
    }
    index.extend_from_slice("</ul>\n</main>\n<script src=\"search-index.js\"></script>\n<script src=\"search.js\"></script>\n".as_bytes())
    var order = with_capacity<(List<u8>, usize)>(search.len())
    for i in 0usize..search.len() { order.push((bytes(search[i].name.as_slice()), i)) }
    order.sort()
    var json = bytes("[".as_bytes())
    for position in 0usize..order.len() {
        let sorting = read order[position]
        let key = sorting.0.as_slice()
        if position != 0 && order[position - 1].0.as_slice() == key ||
            position + 1 < order.len() && order[position + 1].0.as_slice() == key {
            continue
        }
        if json.len() != 1 { json.push(b',') }
        json.extend_from_slice("{\"name\":".as_bytes())
        json_string(mut json, key)
        json.extend_from_slice(",\"href\":".as_bytes())
        json_string(mut json, search[sorting.1].href.as_slice())
        json.push(b'}')
    }
    json.extend_from_slice("]\n".as_bytes())
    var js = bytes("const mettleSearch = ".as_bytes())
    js.extend_from_slice(json.as_slice())
    js.extend_from_slice(";\n".as_bytes())
    files.insert(0usize, DocFile(bytes("style.css".as_bytes()), bytes(STYLE.as_bytes())))
    files.insert(0usize, DocFile(bytes("index.html".as_bytes()), take index))
    files.push(DocFile(bytes("search-index.json".as_bytes()), take json))
    files.push(DocFile(bytes("search-index.js".as_bytes()), take js))
    files.push(DocFile(bytes("search.js".as_bytes()), bytes(SEARCH.as_bytes())))
    files
}

pub fn render_docs(read pages: List<NamedDocPage>): List<DocFile> {
    let links = List<DocLink>()
    render_linked_docs(pages, links.as_slice())
}

@test
fn renders_cross_page_links_without_rendering_hidden_lines(): Unit {
    let one = "/// See [second.target] and `<&>`.\n/// ```mettle\n/// ~ hidden()\n/// shown()\n/// ```\npub fn use_target() {}\n"
    let two = "pub fn target() {}\n"
    let success(first) = capture super.documentation.extract_docs(one.as_bytes(), 5u32, false) else {
        panic("first input rejected")
    }
    let success(second) = capture super.documentation.extract_docs(two.as_bytes(), 7u32, false) else {
        panic("second input rejected")
    }
    let found = doc_references(first)
    assert(found.len() == 1 && found[0usize].span.source == 5u32, "documentation references lost their source")
    let links = [DocLink(found[0usize].span, bytes("second.target".as_bytes()), bytes("second.target".as_bytes()))]
    var pages = List<NamedDocPage>()
    pages.push(NamedDocPage(bytes("first".as_bytes()), bytes("first.mt".as_bytes()), take first))
    pages.push(NamedDocPage(bytes("second".as_bytes()), bytes("second.mt".as_bytes()), take second))
    let site = render_linked_docs(pages, links)
    let body = site[2usize].bytes.as_slice()
    let expected = "<p>See <a href=\"second.html#target\">second.target</a> and <code>&lt;&amp;&gt;</code>.</p>\n<figure><pre><code>shown()</code></pre></figure>\n</article>\n</section>\n</main>\n"
    assert(body.ends_with(expected.as_bytes()), "link, inline escaping or hidden setup rendering changed")
}

const STYLE: read Text from static = ":root{color-scheme:light dark;--bg:light-dark(#fff,#181a1b);--fg:light-dark(#202124,#eee);--dim:light-dark(#555,#aaa);--rule:light-dark(#ddd,#444);--code:light-dark(#f5f5f5,#222);--accent:light-dark(#2453a2,#82aaff)}\nbody{margin:0;background:var(--bg);color:var(--fg);font:16px/1.6 system-ui,sans-serif}\nmain{max-width:50rem;margin:0 auto;padding:1.5rem 1.25rem 4rem}\na{color:inherit}nav{font-size:.9rem;color:var(--dim)}h2{border-bottom:1px solid var(--rule)}h3{display:flex;gap:.6rem;align-items:baseline}h3 a{text-decoration:none}.kind{font-size:.72rem;text-transform:uppercase;color:var(--accent)}.src{margin-left:auto;font:.75rem ui-monospace,monospace;color:var(--dim)}pre{background:var(--code);padding:.7rem .9rem;border-radius:6px;overflow-x:auto}pre.sig{border-left:3px solid var(--accent)}figure{margin:.6rem 0}figcaption{font-size:.72rem;color:var(--dim);text-transform:uppercase}.nested,dl.members{margin-left:1rem;padding-left:1rem;border-left:1px solid var(--rule)}ul.modules{list-style:none;padding:0}\n"
const SEARCH: read Text from static = "const input = document.getElementById('search');\nconst results = document.getElementById('results');\ninput.addEventListener('input', () => {\n  results.replaceChildren();\n  const query = input.value.trim().toLowerCase();\n  if (!query) return;\n  for (const item of mettleSearch) {\n    if (!item.name.toLowerCase().includes(query)) continue;\n    const li = document.createElement('li');\n    const link = document.createElement('a');\n    link.href = item.href; link.textContent = item.name;\n    li.append(link); results.append(li);\n  }\n});\n"
