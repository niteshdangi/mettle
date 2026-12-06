import alloc.hash_map.Map
import alloc.string.{ String, from_text, new }
import alloc.vec.List
import core.cmp.Ordering
import core.text.Text
import std.{ env, fs, io, process }
import std.io.Writer
import std.macros.format
import std.path.{ Path, PathBuf }
import super.super.checksum.{ LOCK_STAGING_DIRECTORY, hash_tree, hash_legacy_tree }
import super.super.data.{ Data, DataError, Kind, Range }
import super.super.graph.{ PackageGraph, ResolveOptions, resolve_locked, resolve_with }
import super.super.inputs.{ PackageError, PackagePhase, error_at, io_result, read_data }
import super.super.sha256.{ Sha256, hex_digit }
import super.super.version
import super.{ changes, load }

@test
fn bootstrap_path_lock(): Unit throws PackageError {
    let graph = try resolve_locked(std.path.path_from_text("compiler/packages"), "main", true)
    assert(graph.packages[0].identity.as_text() == "mettle-packages@0.1.0|root|target", "root identity differs from bootstrap")
    assert(graph.packages[1].identity.as_text() == "mettle-foundation@0.1.0|path+../foundation|target", "path identity differs from bootstrap")
}

fn target_details(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let manifest = root.join("package.mettle")
    let program = root.join("program.mt")
    try io_result(capture fs.write(program, "fn main(): i32 { 0 }\n".as_bytes()), root, start, PackagePhase.Io)
    let declarations = "name: \"fixture\"\nversion: \"0.1.0\"\nmettle-version: \"1.0.0\"\nentry {\n    main { path: \"program.mt\", emit: [\"ir\", \"llvm\"] }\n    other: \"program.mt\"\n}\n"
    try io_result(capture fs.write(manifest, declarations.as_bytes()), root, start, PackagePhase.Io)
    var options = ResolveOptions()
    match take capture resolve_with(root, "main", options) {
        success(_) => assert(false, "an older compiler resolved the package"),
        failure(issue) => assert((issue.phase as u32) == (PackagePhase.Feature as u32) &&
            issue.message.as_text() == "package 'fixture' requires Mettle 1.0.0 or newer; running compiler is 0.0.0",
            "wrong minimum compiler version diagnostic")
    }
    options.compiler_version = from_text("1.0.0")
    let plan = try resolve_with(root, "main", options)
    assert(plan.emits.len() == 2 && plan.emits[0].as_text() == "ir" && plan.emits[1].as_text() == "llvm",
        "the selected target lost its advertised output formats")
    options.locked = true
    let second = try resolve_with(root, "other", options)
    assert(second.emits.len() == 1 && second.emits[0].as_text() == "executable", "the named target lost its default output")
    let present(first_key) = plan.fingerprint else { panic("missing package plan fingerprint") }
    let present(second_key) = second.fingerprint else { panic("missing alternate target fingerprint") }
    assert(first_key.as_text() == "sha256:89a88093e6ab08b210561f6f1f4062732237b322be709a93a5442e78de0c2a26" &&
        second_key.as_text() == "sha256:df603e9d9cb44b006df7ef067fbb4e3a39d1078370ce07ef50a8c6a7314faefb",
        "target fingerprints differ from the frozen package planner")
}

@test
fn selected_target_uses_emits_and_minimum_version(): Unit throws PackageError {
    try with_fixture("target-details", target_details)
}

fn require_lock_failure(read root: Path, read reason: Text): Unit {
    match take capture resolve_locked(root, "main", true) {
        success(_) => assert(false, "expected a locked check to fail"),
        failure(issue) => assert((issue.phase as u32) == (PackagePhase.Lock as u32) &&
            issue.message.as_text().find(read reason).is_present(), "wrong lock error")
    }
}

fn fixture_file(read root: Path, read fixture: Path, read relative: Text): Unit throws PackageError {
    let start = Range(0, 0)
    let original = fixture.join(relative)
    let destination = root.join(relative)
    let parent = destination.parent().or_panic()
    try io_result(take capture fs.create_dir_all(parent), root, start, PackagePhase.Io)
    let _ = try io_result(take capture fs.copy(original, destination), root, start, PackagePhase.Io)
}

fn migration_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages/path-dependency")
    let inputs = ["app/package.mettle", "app/src/main.mt", "mathlib/package.mettle", "mathlib/src/main.mt",
        "mathlib/src/twice.mt", "units/package.mettle", "units/src/main.mt"]
    for relative in inputs { try fixture_file(root, fixture, relative) }
    let app = root.join("app")
    let path = app.join("lock.mettle")
    require_lock_failure(app.as_path(), "lock.mettle is missing")
    let _ = try resolve_locked(app.as_path(), "main", false)
    let initial = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    let _ = try resolve_locked(app.as_path(), "main", true)
    var old = from_text("version: 2\n")
    old.push_str(initial.as_text().split_once("version: 3\n").or_panic().1)
    try io_result(take capture fs.write(path, old.as_bytes()), root, start, PackagePhase.Io)
    require_lock_failure(app.as_path(), "requires an unlocked update from version 2 to 3")
    let unchanged = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == old.as_text(), "locked migration overwrote the lock")
    let _ = try resolve_locked(app.as_path(), "main", false)
    let migrated = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    assert(migrated.as_text() == initial.as_text(), "version 2 did not migrate to the bootstrap layout")
    let staging = root.join("units/nested/.mettle-lock-stage")
    try io_result(take capture fs.create_dir_all(staging), root, start, PackagePhase.Io)
    let staged = staging.join("lock.mettle.tmp.repro")
    try io_result(take capture fs.write(staged, "unpublished lock".as_bytes()), root, start, PackagePhase.Io)
    let _ = try resolve_locked(app.as_path(), "main", true)
    try io_result(take capture fs.remove_file(staged), root, start, PackagePhase.Io)
    let _ = try resolve_locked(app.as_path(), "main", true)
    let extra = root.join("units/nested/lock.mettle.tmp.repro")
    try io_result(take capture fs.write(extra, "new input".as_bytes()), root, start, PackagePhase.Io)
    require_lock_failure(app.as_path(), "package 'units' content changed")
    let unchanged = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == initial.as_text(), "locked drift overwrote the lock")
    let _ = try resolve_locked(app.as_path(), "main", false)
    let _ = try resolve_locked(app.as_path(), "main", true)
}

fn feature_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages/features")
    let inputs = ["app/package.mettle", "app/src/main.mt", "widget/package.mettle", "widget/src/main.mt",
        "extra/package.mettle", "extra/src/main.mt"]
    for relative in inputs { try fixture_file(root, fixture, relative) }
    let app = root.join("app")
    let path = app.join("lock.mettle")
    let initial = try resolve_locked(app.as_path(), "main", false)
    assert(initial.packages.len() == 2, "an inactive optional dependency was resolved")
    assert(initial.packages[0].features[0].as_text() == "default" && initial.packages[1].features.is_empty(),
        "root defaults or dependency default suppression were lost")
    let original = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    var options = ResolveOptions()
    options.default_features = false
    options.features.push(from_text("fancy"))
    options.locked = true
    match take capture resolve_with(app.as_path(), "main", options) {
        success(_) => assert(false, "a lock for a different feature context was accepted"),
        failure(issue) => assert(issue.message.as_text().find("features change from [default] to [fancy]").is_present(),
            "wrong feature context diagnostic")
    }

    let unchanged = try io_result(take capture fs.read_to_string(path), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == original.as_text(), "locked feature changes replaced the lock")
    options.locked = false
    let selected = try resolve_with(app.as_path(), "main", options)
    assert(selected.packages.len() == 3 && selected.packages[0].features.len() == 1 &&
        selected.packages[0].features[0].as_text() == "fancy", "root requested/no-default feature context is incorrect")
    assert(selected.packages[1].features.len() == 1 && selected.packages[1].features[0].as_text() == "fancy" &&
        selected.packages[2].name.as_text() == "extra", "forwarded feature did not activate the optional dependency")
    options.locked = true
    let _ = try resolve_with(app.as_path(), "main", options)

    let bridge = root.join("bridge")
    let bridge_src = bridge.join("src")
    try io_result(take capture fs.create_dir_all(bridge_src), root, start, PackagePhase.Io)
    try io_result(take capture fs.write(bridge_src.join("main.mt"), "pub fn value(): i32 { 0 }\n".as_bytes()), root, start, PackagePhase.Io)
    try io_result(take capture fs.write(bridge.join("package.mettle"),
        "name: \"bridge\"\nversion: \"0.1.0\"\nkind: \"library\"\ndependencies { widget { path: \"../widget\", features: [\"fancy\"] } }\n".as_bytes()),
        root, start, PackagePhase.Io)
    try io_result(take capture fs.write(app.join("package.mettle"),
        "name: \"feature-app\"\nversion: \"0.1.0\"\ndependencies { widget { path: \"../widget\", default_features: false }, bridge: \"../bridge\" }\n".as_bytes()),
        root, start, PackagePhase.Io)
    let diamond = try resolve_locked(app.as_path(), "main", false)
    let app_package = read diamond.packages[0]
    let widget = app_package.dependencies[1].package
    let via_bridge = read diamond.packages[app_package.dependencies[0].package]
    assert(via_bridge.dependencies[0].package == widget && diamond.packages.len() == 4, "diamond did not reuse the package instance")
    let features = read diamond.packages[widget].features
    assert(features.len() == 3 && features[0].as_text() == "basic" && features[1].as_text() == "default" &&
        features[2].as_text() == "fancy", "incoming default and explicit features did not unify")
}

fn with_fixture(read suffix: Text, run: fn(read Path): Unit throws PackageError): Unit throws PackageError {
    let pid = process.id()
    let name = format(f"mettle-path-lock-{suffix}-{pid}")
    let root = env.temp_dir().join(name.as_text())
    let path = root.as_path()
    let start = Range(0, 0)
    try io_result(take capture fs.create_dir(path), path, start, PackagePhase.Io)
    let tested = capture run(path)
    try io_result(take capture fs.remove_dir_all(path), path, start, PackagePhase.Io)
    match take tested {
        success(_) => (),
        failure(issue) => { throw issue }
    }
}

@test
fn path_lock_migration_and_drift(): Unit throws PackageError {
    try with_fixture("migration", migration_fixture)
}

@test
fn path_feature_lock_context(): Unit throws PackageError {
    try with_fixture("features", feature_fixture)
}

fn development_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages")
    for relative in ["path-dependency/app/package.mettle", "path-dependency/app/src/main.mt",
            "path-dependency/mathlib/package.mettle", "path-dependency/mathlib/src/main.mt",
            "path-dependency/mathlib/src/twice.mt", "path-dependency/units/package.mettle",
            "path-dependency/units/src/main.mt", "features/extra/package.mettle", "features/extra/src/main.mt"] {
        try fixture_file(root, fixture, relative)
    }
    let app = root.join("path-dependency/app")
    let manifest = app.join("package.mettle")
    let lockfile = app.join("lock.mettle")
    let extra = root.join("features/extra/package.mettle")
    var child = try io_result(take capture fs.read_to_string(extra), root, start, PackagePhase.Io)
    child.push_str("\ndev-dependencies { missing: \"../missing\" }\n")
    try io_result(take capture fs.write(extra, child.as_bytes()), root, start, PackagePhase.Io)
    var source = try io_result(take capture fs.read_to_string(manifest), root, start, PackagePhase.Io)
    source.push_str("\ndev-dependencies { extra: \"../../features/extra\", mathlib: \"../mathlib\" }\n")
    try io_result(take capture fs.write(manifest, source.as_bytes()), root, start, PackagePhase.Io)

    let normal = try resolve_locked(app.as_path(), "main", false)
    assert(normal.packages.len() == 3 && normal.packages[0].dependencies.len() == 1, "normal resolution activated a development dependency")
    let initial = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    var options = ResolveOptions()
    options.include_dev = true
    options.locked = true
    match take capture resolve_with(app.as_path(), "main", options) {
        success(_) => assert(false, "a normal lock was accepted in the development context"),
        failure(issue) => assert(issue.message.as_text().find("package 'extra' 0.1.0 is not in the lock").is_present(),
            "wrong development lock difference")
    }
    let unchanged = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == initial.as_text(), "locked development resolution rewrote the lock")

    options.locked = false
    let development = try resolve_with(app.as_path(), "main", options)
    let edges = read development.packages[0].dependencies
    assert(development.packages.len() == 4 && edges.len() == 2 && edges[1].name.as_text() == "mathlib",
        "development resolution duplicated an alias or expanded a dependency's own development dependencies")
    let selected = read development.packages[edges[0].package]
    assert(edges[0].name.as_text() == "extra" && selected.dependencies.is_empty(), "wrong root development edge")
    options.locked = true
    let _ = try resolve_with(app.as_path(), "main", options)
    require_lock_failure(app.as_path(), "package 'extra' is no longer used")

    var invalid = from_text(source.as_text().split_once("\ndev-dependencies").or_panic().0)
    invalid.push_str("\ndev-dependencies { extra { path: \"../../features/extra\", optional: true } }\n")
    try io_result(take capture fs.write(manifest, invalid.as_bytes()), root, start, PackagePhase.Io)
    match take capture resolve_locked(app.as_path(), "main", false) {
        success(_) => assert(false, "normal resolution accepted an optional development dependency"),
        failure(issue) => assert(issue.message.as_text() == "development dependencies cannot be optional", "wrong development manifest error")
    }
}

@test
fn root_development_dependencies_change_lock_reachability(): Unit throws PackageError {
    try with_fixture("development", development_fixture)
}

fn registry_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages")
    for relative in ["registry-resolution/app/package.mettle", "registry-resolution/app/src/main.mt",
            "registry/shapes/1.2.0/package.mettle", "registry/shapes/1.2.0/src/main.mt",
            "registry/util/1.3.0/package.mettle", "registry/util/1.3.0/src/main.mt",
            "registry/util/1.4.0/package.mettle", "registry/util/1.4.0/src/main.mt", "registry/util/1.4.0/YANKED"] {
        try fixture_file(root, fixture, relative)
    }
    let app = root.join("registry-resolution/app")
    let lockfile = app.join("lock.mettle")
    let chosen = try resolve_locked(app.as_path(), "main", false)
    let shapes = read chosen.packages[chosen.packages[0].dependencies[0].package]
    let util = read chosen.packages[shapes.dependencies[0].package]
    assert(shapes.identity.as_text() == "shapes@1.2.0|registry+../../registry|target" &&
        util.identity.as_text() == "util@1.3.0|registry+../../registry|target", "wrong transitive registry provenance or yanked choice")
    let initial = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    let previous = (try load(lockfile.as_path(), true)).or_panic()
    let legacy = try hash_legacy_tree(util.directory.as_path())
    let index = previous.indices.get(util.identity.as_text()).or_panic()
    let checksum = previous.packages[*index].checksum.as_text()
    assert(checksum == "sha256-tree-2:5ad960b760e1a46a3de0bf5f62cd521748a6a6bd2762a870d4583bed1a9c8b10",
        "registry checksum differs from the bootstrap lock")
    let (prefix, suffix) = initial.as_text().split_once(checksum).or_panic()
    var legacy_lock = from_text(prefix)
    legacy_lock.push_str(legacy.as_text())
    legacy_lock.push_str(suffix)
    try io_result(take capture fs.write(lockfile, legacy_lock.as_bytes()), root, start, PackagePhase.Io)
    require_lock_failure(app.as_path(), "content changed")
    let _ = try resolve_locked(app.as_path(), "main", false)

    let marker = root.join("registry/util/1.4.0/YANKED")
    try io_result(take capture fs.remove_file(marker), root, start, PackagePhase.Io)
    let marker = util.directory.join("YANKED")
    try io_result(take capture fs.write(marker, "".as_bytes()), root, start, PackagePhase.Io)
    let _ = try resolve_locked(app.as_path(), "main", true)
    let input = util.directory.join("data.txt")
    try io_result(take capture fs.write(input, "changed build input\n".as_bytes()), root, start, PackagePhase.Io)
    require_lock_failure(app.as_path(), "checksum mismatch for immutable package 'util' 1.3.0")
    match take capture resolve_locked(app.as_path(), "main", false) {
        success(_) => assert(false, "an unlocked resolution replaced a tampered checksum"),
        failure(issue) => assert(issue.message.as_text().find("checksum mismatch for immutable package 'util' 1.3.0").is_present(),
            "wrong unlocked registry checksum error")
    }
    let current = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(current.as_text() == initial.as_text(), "registry pin, migration or tampering changed the lock")
}

@test
fn registry_lock_preserves_release_and_rejects_tampering(): Unit throws PackageError {
    try with_fixture("registry", registry_fixture)
}

fn host_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages/host-target-separation")
    for relative in ["app/package.mettle", "app/src/main.mt", "app/build.mt", "helper/package.mettle", "helper/src/main.mt"] {
        try fixture_file(root, fixture, relative)
    }
    let app = root.join("app")
    let lockfile = app.join("lock.mettle")
    let graph = try resolve_locked(app.as_path(), "main", false)
    let edges = read graph.packages[0].dependencies
    let target = read graph.packages[edges[0].package]
    let host = read graph.packages[edges[1].package]
    assert(edges.len() == 2 && !edges[0].is_host && edges[1].is_host && !target.is_host && host.is_host,
        "build-script mounting context was not separated")
    assert(target.identity.as_text() == "helper@0.1.0|path+../helper|target" &&
        host.identity.as_text() == "helper@0.1.0|path+../helper|host", "host and target identities differ from bootstrap")
    assert(target.features.len() == 1 && target.features[0].as_text() == "target" &&
        host.features.len() == 1 && host.features[0].as_text() == "host", "features leaked between host and target")
    assert(graph.build_scripts.len() == 1 && graph.build_scripts[0].package == 0, "wrong build script owner")
    let current = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(current.as_text().find("dependencies: [\"helper@0.1.0|path+../helper|target\", \"helper@0.1.0|path+../helper|host\"]").is_present(),
        "host and target edges were not locked in bootstrap order")
    let _ = try resolve_locked(app.as_path(), "main", true)
    let manifest = app.join("package.mettle")
    let input = try io_result(take capture fs.read_to_string(manifest), root, start, PackagePhase.Io)
    let (target_only, _) = input.as_text().split_once("\"build-dependencies\"").or_panic()
    try io_result(take capture fs.write(manifest, target_only.as_bytes()), root, start, PackagePhase.Io)
    require_lock_failure(app.as_path(), "dependencies change from")
    let unchanged = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == current.as_text(), "locked host drift rewrote the lock")
}

@test
fn host_instances_keep_separate_features_and_lock_edges(): Unit throws PackageError {
    try with_fixture("host", host_fixture)
}

fn macro_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages")
    for relative in ["proc-macro/app/package.mettle", "proc-macro/app/src/main.mt", "proc-macro/genfn/package.mettle",
            "proc-macro/genfn/macros/make_fn.mt", "host-target-separation/helper/package.mettle",
            "host-target-separation/helper/src/main.mt"] {
        try fixture_file(root, fixture, relative)
    }
    let manifest = root.join("proc-macro/genfn/package.mettle")
    var source = try io_result(take capture fs.read_to_string(manifest), root, start, PackagePhase.Io)
    source.push_str("\ndependencies { helper { path: \"../../host-target-separation/helper\", optional: true, default_features: false } }\n")
    source.push_str("features { default: [\"helper/host\"] }\n")
    try io_result(take capture fs.write(manifest, source.as_bytes()), root, start, PackagePhase.Io)
    let app = root.join("proc-macro/app")
    let graph = try super.super.graph.resolve(app.as_path(), "main")
    let planned = read graph.macros[0]
    let package = read graph.packages[planned.package]
    assert(graph.macros.len() == 1 && package.entry.is_none() && !package.is_library && !package.is_host &&
        planned.name.as_text() == "make_fn" && planned.api == 1u32, "wrong procedural macro owner or API")
    assert(planned.source.is_absolute() && planned.source.file_name().or_panic().same(std.ffi.os_str_from_text("make_fn.mt")),
        "macro program path was not resolved")
    assert(package.dependencies.len() == 2 && !package.dependencies[0].is_host && package.dependencies[1].is_host,
        "macro feature forwarding did not mirror dependency activation")
    for edge in package.dependencies.as_slice() {
        let features = read graph.packages[edge.package].features
        assert(features.len() == 1 && features[0].as_text() == "host", "forwarded macro feature was lost")
    }
    let program = root.join("proc-macro/genfn/macros/make_fn.mt")
    try io_result(take capture fs.remove_file(program), root, start, PackagePhase.Io)
    match take capture resolve_locked(app.as_path(), "main", false) {
        success(_) => assert(false, "a missing macro source was accepted"),
        failure(issue) => assert(issue.message.as_text() == "macro source 'macros/make_fn.mt' does not exist", "wrong missing macro diagnostic")
    }
}

@test
fn procedural_macro_plans_host_feature_edges_without_a_library(): Unit throws PackageError {
    try with_fixture("macros", macro_fixture)
}

@test
fn host_script_plan_is_dependency_first(): Unit throws PackageError {
    let graph = try super.super.graph.resolve(std.path.path_from_text("tests/packages/driver-contracts/host-script-order/app"), "main")
    let scripts = read graph.build_scripts
    assert(scripts.len() == 2 && scripts[1].package == 0 && graph.packages[scripts[0].package].is_host,
        "host dependency script must precede the root script")
}

fn fixture_git(read repository: Path, read operation: Text, read argument: Text, read value: Text = ""): Unit throws PackageError {
    var git = process.command_text("git")
    git.current_dir(repository)
    for option in ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", "-c", "tag.gpgSign=false"] {
        git.arg_text(option)
    }
    git.arg_text(operation)
    git.arg_text(argument)
    if !value.is_empty() { git.arg_text(value) }
    let output = try io_result(take capture git.output(), repository, Range(0, 0), PackagePhase.Package)
    if !output.status.succeeded() {
        let detail = alloc.string.from_utf8_lossy(output.stderr.as_slice())
        let message = detail.as_text()
        throw error_at(repository, Range(0, 0), format(f"fixture git command failed: {message}"), PackagePhase.Package)
    }
}

fn require_git_failure(read app: Path, read options: ResolveOptions, read reason: Text): Unit {
    match take capture resolve_with(app, "main", options) {
        success(_) => assert(false, "Git resolution should have failed"),
        failure(issue) => assert(issue.message.as_text().find(read reason).is_present(), "wrong Git resolution error")
    }
}

fn git_fixture(read root: Path): Unit throws PackageError {
    let start = Range(0, 0)
    let fixture = std.path.path_from_text("tests/packages/driver-contracts/git-script")
    for relative in ["app/package.mettle", "app/src/main.mt", "repository/package.mettle", "repository/src/main.mt",
            "repository/build.mt", "repository/macros/git_value.mt", "repository/nested/helper/package.mettle",
            "repository/nested/helper/src/main.mt", "repository/nested/helper/build.mt", "repository/spec.txt"] {
        try fixture_file(root, fixture, relative)
    }
    let repository = root.join("repository")
    let directory = repository.as_path()
    let repository_manifest = repository.join("package.mettle")
    let text = try io_result(take capture fs.read_to_string(repository_manifest), root, start, PackagePhase.Io)
    let (before, after) = text.as_text().split_once("    outside { path: \"../outside\" }\n").or_panic()
    var input = from_text(before)
    input.push_str(after)
    try io_result(take capture fs.write(repository_manifest, input.as_bytes()), root, start, PackagePhase.Io)
    try fixture_git(directory, "init", "-b", "main")
    try fixture_git(directory, "config", "user.name", "Mettle fixture")
    try fixture_git(directory, "config", "user.email", "fixture@example.invalid")
    try fixture_git(directory, "add", ".")
    try fixture_git(directory, "commit", "-m", "first fixture revision")
    try fixture_git(directory, "tag", "first")

    let app = root.join("app")
    let manifest = app.join("package.mettle")
    let template = try io_result(take capture fs.read_to_string(manifest), root, start, PackagePhase.Io)
    let (before, after) = template.as_text().split_once("__GIT_URL__").or_panic()
    let url = repository.to_str().or_panic()
    let quoted = format(f"{before}{url}{after}")
    try io_result(take capture fs.write(manifest, quoted.as_bytes()), root, start, PackagePhase.Io)
    var options = ResolveOptions()
    options.cache_dir = present(root.join("cache"))
    options.offline = true
    require_git_failure(app.as_path(), options, "offline mode has no cached repository")
    options.offline = false
    let graph = try resolve_with(app.as_path(), "main", options)
    let package = read graph.packages[graph.packages[0].dependencies[0].package]
    let provenance = package.source.as_text()
    assert(package.git_selectors.len() == 1 && package.git_selectors[0].as_text() == "branch=main", "branch selector was not tracked")
    let expected = format(f"path+{provenance}/nested/helper")
    assert(package.dependencies.len() == 2 && graph.packages[package.dependencies[0].package].source.as_text() == expected.as_text() &&
        graph.packages[package.dependencies[1].package].source.as_text() == expected.as_text(), "nested host/target Git path depends on the cache location")
    let origin = graph.git_origin(package.dependencies[0].package).or_panic()
    let (_, commit) = provenance.rsplit_once("#").or_panic()
    assert(origin.directory.as_path() == package.directory.as_path() && origin.commit.as_text() == commit &&
        origin.source.as_text() == provenance, "nested package lost the owning Git checkout")
    let lockfile = app.join("lock.mettle")
    let initial = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(initial.as_text().find("git_selectors: [\"branch=main\"]").is_present(), "lock omitted Git selector provenance")

    try io_result(take capture fs.write(repository.join("spec.txt"), "second revision".as_bytes()), root, start, PackagePhase.Io)
    try fixture_git(directory, "add", "spec.txt")
    try fixture_git(directory, "commit", "-m", "second fixture revision")
    options.locked = true
    require_git_failure(app.as_path(), options, "--locked forbids changing it")
    options.offline = true
    let frozen = try resolve_with(app.as_path(), "main", options)
    assert(frozen.packages[frozen.packages[0].dependencies[0].package].source.as_text() == provenance,
        "offline resolution used the updated branch rather than its locked commit")

    let (before, after) = quoted.as_text().split_once("branch: \"main\"").or_panic()
    let changed = format(f"{before}tag: \"first\"{after}")
    try io_result(take capture fs.write(manifest, changed.as_bytes()), root, start, PackagePhase.Io)
    require_git_failure(app.as_path(), options, "Git selectors change from [branch=main] to [tag=first]")
    try io_result(take capture fs.write(manifest, quoted.as_bytes()), root, start, PackagePhase.Io)
    try io_result(take capture fs.write(package.directory.join("untracked.txt"), "dirty".as_bytes()), root, start, PackagePhase.Io)
    require_git_failure(app.as_path(), options, "cached checkout contains modified or untracked files")
    let unchanged = try io_result(take capture fs.read_to_string(lockfile), root, start, PackagePhase.Io)
    assert(unchanged.as_text() == initial.as_text(), "Git errors altered the lock")
}

@test
fn git_revisions_lock_provenance_and_never_fetch_offline(): Unit throws PackageError {
    try with_fixture("git", git_fixture)
}
