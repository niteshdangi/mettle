import alloc.vec.{ List, with_capacity }
import core.text.Text
import super.super.documentation.{ DocItem, DocLine, DocPage }
import super.{ DoctestMode, doctest_fence, doctest_overlay, doctests }

@test
fn keeps_doctests_in_their_original_module(): Unit {
    let source = "module nested {\n//! ```mettle, no_run\n//! ~ const X: i32 = 1\n//! fn main() { let _ = X }\n//! ```\n}\n"
    let success(page) = capture super.super.documentation.extract_docs(source.as_bytes(), 0u32, true) else {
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
