import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.{ Diagnostics, Span }
import mettle_syntax.{ Kind, NodeKind, Parsed, SyntaxNode, parse }
import super.text.{ LineIndex, line_index }

pub type DocLine { pub text: List<u8>; pub number: usize; pub span: Span }
pub type DocItem {
    pub kind: NodeKind
    pub name: List<u8>
    pub signature: List<u8>
    pub attributes: List<List<u8>>
    pub span: Span
    pub line: usize
    pub body_end: usize?
    pub docs: List<DocLine>
    pub members: List<DocItem>
}
pub type DocPage { pub docs: List<DocLine>; pub items: List<DocItem> }

fn owned(read bytes: [u8]): List<u8> {
    var result = with_capacity<u8>(bytes.len())
    result.extend_from_slice(bytes)
    result
}

fn trivia(kind: Kind): bool {
    kind.is(Kind.Space) || kind.is(Kind.Newline) || kind.is(Kind.Comment)
}

type Extractor { lines: LineIndex; tree: Parsed; private_items: bool }

extend Extractor {
    fn token(index: usize): read [u8] from self {
        let span = self.tree.tokens[index].span
        read self.lines.contents()[span.begin as usize..span.end as usize]
    }

    fn header(begin: usize, end: usize): List<u8> {
        var result = List<u8>()
        var gap = false
        for i in begin..end {
            if trivia(self.tree.tokens[i].kind) { gap = true; continue }
            if gap && !result.is_empty() { result.push(b' ') }
            gap = false
            result.extend_from_slice(self.token(i))
        }
        result
    }

    fn comments(begin: usize, end: usize, mut pending: List<DocLine>, mut inner: List<DocLine>, module_body: bool): Unit {
        for i in begin..end {
            let token = self.tree.tokens[i]
            if !token.kind.is(Kind.Comment) { continue }
            let raw = self.token(i)
            let inside = raw.starts_with("//!".as_bytes())
            if inside {
                if !module_body { continue }
            } else if !raw.starts_with("///".as_bytes()) || raw.starts_with("////".as_bytes()) { continue }
            let start = if raw.len() > 3 && raw[3usize] == b' ' { 4usize } else { 3usize }
            let finish = if raw.len() > start && raw[raw.len() - 1] == b'\r' { raw.len() - 1 } else { raw.len() }
            let number = self.lines.position(token.span.begin as usize).line + 1
            let line = DocLine(owned(read raw[start..finish]), number, token.span)
            if inside { inner.push(take line) } else { pending.push(take line) }
        }
    }

    fn items(container: SyntaxNode, begin: usize, end: usize, inherited: bool,
        mut inner: List<DocLine>): List<DocItem> {
        let module_body = container.kind.is(NodeKind.Module) || container.kind.is(NodeKind.ModuleBody)
        var result = List<DocItem>()
        var at = begin
        var pending = List<DocLine>()
        for i in container.children.begin as usize..container.children.end as usize {
            let item = self.tree.nodes[self.tree.children[i].index as usize]
            let first = item.tokens.begin as usize
            if first < at || first >= end { continue }
            self.comments(at, first, mut pending, mut inner, module_body)
            at = item.tokens.end as usize
            self.item(item, inherited, take pending, mut result)
            pending = List<DocLine>()
        }
        self.comments(at, end, mut pending, mut inner, module_body)
        result
    }

    fn item(item: SyntaxNode, inherited: bool, take initial: List<DocLine>, mut result: List<DocItem>): Unit {
        var docs = take initial
        let kind = item.kind
        let supported = match kind {
            NodeKind.Function | NodeKind.Product | NodeKind.Union | NodeKind.Enumeration | NodeKind.Interface | NodeKind.Extension | NodeKind.NegativeExtension | NodeKind.ModuleDeclaration | NodeKind.Alias | NodeKind.AssociatedType | NodeKind.Constant | NodeKind.Static | NodeKind.MacroDefinition | NodeKind.FieldDeclaration | NodeKind.VariantDeclaration => true,
            _ => false
        }
        if !supported { return }
        let extension = kind.is(NodeKind.Extension) || kind.is(NodeKind.NegativeExtension)
        var start = item.tokens.begin as usize
        var end = item.tokens.end as usize
        var attributes = List<List<u8>>()
        var discarded = List<DocLine>()
        var exported = false
        var name_id: SyntaxNode? = none
        var body: SyntaxNode? = none
        for i in item.children.begin as usize..item.children.end as usize {
            let child = self.tree.nodes[self.tree.children[i].index as usize]
            if child.kind.is(NodeKind.Attribute) {
                self.comments(start, child.tokens.begin as usize, mut docs, mut discarded, false)
                start = child.tokens.end as usize
                let attribute = self.header(child.tokens.begin as usize, start)
                if attribute.as_slice() == "@test".as_bytes() || attribute.as_slice() == "@bench".as_bytes() ||
                    attribute.as_slice().starts_with("@test(".as_bytes()) ||
                    attribute.as_slice().starts_with("@bench(".as_bytes()) { return }
                attributes.push(take attribute)
            } else if child.kind.is(NodeKind.Visibility) {
                exported = self.header(child.tokens.begin as usize, child.tokens.end as usize).as_slice() == "pub".as_bytes()
            } else if child.kind.is(NodeKind.Name) && !name_id.is_present() { name_id = present(child) }
            else if child.kind.is(NodeKind.Block) && kind.is(NodeKind.Function) ||
                child.kind.is(NodeKind.TokenTree) && kind.is(NodeKind.MacroDefinition) ||
                child.kind.is(NodeKind.Members) || child.kind.is(NodeKind.ModuleBody) {
                end = child.tokens.begin as usize
                body = present(child)
            }
        }
        if !exported && !inherited && !self.private_items && !extension &&
            !kind.is(NodeKind.FieldDeclaration) && !kind.is(NodeKind.VariantDeclaration) { return }
        var first = start
        while first < end && trivia(self.tree.tokens[first].kind) { first += 1 }
        self.comments(start, first, mut docs, mut discarded, false)
        if kind.is(NodeKind.Enumeration) {
            for i in item.children.begin as usize..item.children.end as usize {
                let child = self.tree.nodes[self.tree.children[i].index as usize]
                if !child.kind.is(NodeKind.VariantDeclaration) { continue }
                end = child.tokens.begin as usize
                while end > first && self.token(end - 1) != "{".as_bytes() { end -= 1 }
                if end > first { end -= 1 }
                break
            }
            if end == item.tokens.end as usize {
                while end > first && self.token(end - 1) != "{".as_bytes() { end -= 1 }
                if end > first { end -= 1 }
            }
        }
        let signature = self.header(first, end)
        let name = if let present(node) = name_id, !extension {
            self.header(node.tokens.begin as usize, node.tokens.end as usize)
        } else { owned(signature.as_slice()) }
        var members = List<DocItem>()
        var body_end: usize? = none
        if let present(nested) = body {
            if nested.kind.is(NodeKind.Members) || nested.kind.is(NodeKind.ModuleBody) {
                let close = nested.tokens.end as usize - 1
                if nested.kind.is(NodeKind.ModuleBody) { body_end = present(self.tree.tokens[close].span.begin as usize) }
                var open = kind.is(NodeKind.Interface)
                if extension {
                    for i in first..end {
                        if self.token(i) == "implements".as_bytes() { open = true; break }
                    }
                }
                members = self.items(nested, nested.tokens.begin as usize + 1, close, open, mut docs)
            }
        } else if kind.is(NodeKind.Enumeration) {
            members = self.items(item, end + 1, item.tokens.end as usize - 1, true, mut discarded)
        }
        if extension && members.is_empty() && docs.is_empty() { return }
        let begin = self.tree.tokens[first].span.begin
        let span = Span(item.span.source, begin, if end > first { self.tree.tokens[end - 1].span.end } else { begin })
        let line = self.lines.position(begin as usize).line + 1
        result.push(DocItem(kind, take name, take signature, take attributes, span, line, body_end, take docs, take members))
    }
}

pub fn extract_docs(read bytes: [u8], source: u32, private_items: bool): DocPage throws Diagnostics {
    var tree = parse(bytes, source)
    if tree.diagnostics.error_count != 0 { throw take tree.diagnostics }
    let present(root) = tree.root else { return DocPage(List<DocLine>(), List<DocItem>()) }
    let lines = line_index(owned(bytes))
    let node = tree.nodes[root.index as usize]
    let end = tree.tokens.len() - 1
    let extractor = Extractor(take lines, take tree, private_items)
    var docs = List<DocLine>()
    let items = extractor.items(node, 0usize, end, false, mut docs)
    DocPage(take docs, take items)
}

@test
fn preserves_original_documentation_scopes_and_headers(): Unit {
    let source = "//! file\r\n/// before\n@inline(always)\n/// after\npub fn f(x: i32): i32 { x }\npub module nested {\n//! module\n/// field docs\npub type Data { value: i32 }\n}\nfn private_item() {}\n@test\npub fn hidden_test() {}\n"
    let success(page) = capture extract_docs(source.as_bytes(), 5u32, false) else {
        assert(false, "valid documentation source failed")
        return
    }
    assert(page.docs.len() == 1 && page.docs[0usize].text.as_slice() == "file".as_bytes(), "file docs changed")
    assert(page.items.len() == 2, "private or test item included")
    let function = read page.items[0usize]
    assert(function.signature.as_slice() == "pub fn f(x: i32): i32".as_bytes(), "function body leaked into signature")
    assert(function.docs.len() == 2 && function.docs[1usize].number == 4 && function.docs[1usize].span.source == 5u32,
        "comments between attributes lost provenance")
    let nested = read page.items[1usize]
    assert(nested.docs[0usize].text.as_slice() == "module".as_bytes() && nested.body_end.is_present(),
        "inline module lost inner documentation or insertion offset")
    assert(nested.members[0usize].members[0usize].name.as_slice() == "value".as_bytes(), "private product field omitted")
}
