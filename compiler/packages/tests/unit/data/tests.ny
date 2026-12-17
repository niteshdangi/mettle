import alloc.hash_map.Set
import alloc.string
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import std.macros.format
import super.{ DataError, parse }

@test
fn escaped_keys_and_nested_entries(): Unit throws DataError {
    let table = try parse("dependencies { /* outer /* inner */\n */\n \"\\u{61}\" { path: \"../dep\", flags: [true, none] }\n}\nversion: \"1.0.0\"\n")
    let dependencies = table.field(0, "dependencies").or_panic()
    let dependency = table.field(dependencies, "a").or_panic()
    let path = table.field(dependency, "path").or_panic()
    let version = table.field(0, "version").or_panic()
    assert(table.nodes[path].text.as_text() == "../dep" && table.nodes[version].text.as_text() == "1.0.0",
        "nested values hid sibling fields")
    match take capture parse("name: \"first\"\n\"\\x6eame\": \"second\"") {
        success(_) => assert(false, "escaped duplicate key accepted"),
        failure(issue) => {
            assert(issue.span.begin == 14 && issue.message.as_text() == "duplicate key 'name'", "wrong duplicate-key diagnostic")
        }
    }
}
