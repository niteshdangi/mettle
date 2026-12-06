import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import core.text.Text
import mettle_foundation.Span
import mettle_syntax.NodeKind
import super.super.documentation.{ DocItem, DocLine, DocPage }
import super.super.doctest.{ DocBlockKind, DoctestMode, decimal, doc_blocks, doctest_fence, hidden_doctest_line }
import super.{ DocLink, NamedDocPage, bytes, doc_references, references, render_linked_docs, section }

@test
fn renders_cross_page_links_without_rendering_hidden_lines(): Unit {
    let one = "/// See [second.target] and `<&>`.\n/// ```mettle\n/// ~ hidden()\n/// shown()\n/// ```\npub fn use_target() {}\n"
    let two = "pub fn target() {}\n"
    let success(first) = capture super.super.documentation.extract_docs(one.as_bytes(), 5u32, false) else {
        panic("first input rejected")
    }
    let success(second) = capture super.super.documentation.extract_docs(two.as_bytes(), 7u32, false) else {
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
