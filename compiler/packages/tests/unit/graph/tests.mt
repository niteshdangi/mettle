import alloc.hash_map.{ Map, Set }
import alloc.string.{ String, from_text }
import alloc.vec.List
import alloc.vec_deque.{ Deque, new }
import core.cmp.Ordering
import core.text.Text
import std.{ fs, io }
import std.macros.format
import std.path.{ Path, PathBuf }
import super.super.data.Range
import super.super.git
import super.super.inputs.{ PackageError, PackagePhase, error_at, io_result, read_data, relative_to }
import super.super.lock
import super.super.manifest.{ Manifest, MinimumVersion, Dependency, FeatureAction, Program, MacroDecl, decode }
import super.super.sha256.Sha256
import super.super.version
import super.{ ResolveOptions, plan, resolve }

@test
fn transitive_path_graph(): Unit throws PackageError {
    let graph = try resolve(std.path.path_from_text("tests/packages/path-dependency/app"), "main")
    assert(graph.packages.len() == 3, "transitive dependency is missing")
    let app = read graph.packages[0]
    assert(app.name.as_text() == "path-app" && app.dependencies.len() == 1, "incorrect root package")
    let math = read graph.packages[app.dependencies[0].package]
    assert(math.name.as_text() == "mathlib" && math.dependencies.len() == 1, "incorrect direct dependency")
    let units = read graph.packages[math.dependencies[0].package]
    assert(units.name.as_text() == "units" && units.version.as_text() == "0.1.4", "incorrect transitive dependency")
    assert(!app.is_library && units.is_library, "selected target kind was discarded")
    if let present(entry) = units.entry {
        assert(entry.file_name().or_panic().same(std.ffi.os_str_from_text("main.mt")), "wrong dependency library source")
    } else { assert(false, "missing dependency library source") }
    match take capture resolve(std.path.path_from_text("tests/packages/path-dependency/app"), "missing") {
        success(_) => assert(false, "undeclared entry resolved"),
        failure(issue) => assert(issue.message.as_text() == "package 'path-app' has no entry 'missing'", "wrong entry diagnostic")
    }
}

@test
fn coexisting_path_versions(): Unit throws PackageError {
    let graph = try resolve(std.path.path_from_text("tests/packages/coexisting-versions/app"), "main")
    let root = read graph.packages[0]
    let direct = root.dependencies[0].package
    let bridge = read graph.packages[root.dependencies[1].package]
    let indirect = bridge.dependencies[0].package
    let first = read graph.packages[direct]
    let second = read graph.packages[indirect]
    assert(first.name.as_text() == "alpha" && second.name.as_text() == "alpha", "wrong dependency identity")
    assert(first.version.as_text() == "1.0.0" && second.version.as_text() == "2.0.0", "path versions were merged")
}

@test
fn registry_backtracks_to_unify_compatible_releases(): Unit throws PackageError {
    let graph = try resolve(std.path.path_from_text("tests/packages/resolution/app"), "main")
    let root = read graph.packages[0]
    let left = read graph.packages[root.dependencies[0].package]
    let right = read graph.packages[root.dependencies[1].package]
    let chosen = left.dependencies[0].package
    assert(graph.packages.len() == 4 && chosen == right.dependencies[0].package, "compatible requirements did not unify")
    assert(graph.packages[chosen].identity.as_text() == "util@1.0.0|registry+../../registry|target",
        "the resolver did not backtrack to the shared release")
}

@test
fn suppressed_optional_alias(): Unit {
    var options = ResolveOptions()
    options.features.push(from_text("extra"))
    match take capture plan(std.path.path_from_text("tests/packages/features/widget"), "main", options, false) {
        success(_) => assert(false, "dep:extra left an implicit feature behind"),
        failure(issue) => assert(issue.message.as_text() == "package 'widget' has no feature 'extra'", "wrong suppressed feature diagnostic")
    }
}
