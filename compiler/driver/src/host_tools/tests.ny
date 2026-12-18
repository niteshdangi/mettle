import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import nylon_backend_llvm.target_triple
import nylon_packages.ResolvedPackage
import nylon_syntax.Kind
import std.path.path_from_text
import super.{ HostDependency, HostTool, MacroToken, encode_macro_request, generated_file, has_name, host_dependency, host_tool_for, macro_kind, parse_macro_response, parse_script }

fn failure_text(read text: Text): String {
    match take parse_script(text) {
        success(_) => panic("invalid build script directive was accepted"),
        failure(message) => message
    }
}

fn macro_failure(read text: Text): String {
    match take parse_macro_response(text) {
        success(_) => panic("invalid macro response was accepted"),
        failure(message) => message
    }
}

fn script_protocol(): Unit {
    let accepted = match take parse_script("ordinary\nnylon:feature=fast\r\nnylon:link-lib=c++\nnylon:module=tables=dir/../tables.ny\nnylon:rerun-if-changed=data.txt\nnylon:rerun-if-env-changed=MODE_2\nnylon:reproducible\n") {
        success(value) => value,
        failure(message) => panic(message.as_text())
    }
    assert(accepted.observations.reproducible, "script did not declare reproducibility")
    assert(accepted.observations.files.len() == 1 && accepted.observations.files[0].as_text() == "data.txt", "script input was lost")
    assert(accepted.observations.variables.len() == 1 && accepted.observations.variables[0].as_text() == "MODE_2", "script variable was lost")
    assert(accepted.features.len() == 1 && accepted.features[0].as_text() == "fast", "script feature was lost")
    assert(accepted.libraries.len() == 1 && accepted.libraries[0].as_text() == "c++", "script library was lost")
    assert(accepted.modules.len() == 1 && accepted.modules[0].name.as_text() == "tables" &&
        accepted.modules[0].file.as_text() == "tables.ny", "script module did not normalize")
    let present_repeated = match take parse_script("nylon:feature=fast\nnylon:feature=fast\nnylon:feature=two-words") {
        success(value) => value,
        failure(message) => panic(message.as_text())
    }
    assert(present_repeated.features.len() == 3, "script duplicate or hyphenated feature was lost")
    assert(failure_text("nylon:feature=Bad").as_text() == "unknown or malformed declaration 'nylon:feature=Bad'",
        "invalid feature diagnostic changed")
    assert(failure_text("nylon:link-lib=-bad").as_text().find("unknown or malformed").is_present(), "invalid link library was accepted")
    assert(failure_text("nylon:module=Bad=source.ny").as_text().find("inside the out directory").is_present(), "invalid module name was accepted")
    assert(failure_text("nylon:module").as_text().find("inside the out directory").is_present(), "bare module was accepted")
    assert(failure_text("nylon:module=ok").as_text().find("inside the out directory").is_present(), "module without a file was accepted")
    assert(failure_text("nylon:module=ok=../source.ny").as_text().find("inside the out directory").is_present(), "escaping module path was accepted")
    assert(failure_text("nylon:module=ok=a/../../source.ny").as_text().find("inside the out directory").is_present(), "nested escape was accepted")
    assert(failure_text("nylon:module=ok=/source.ny").as_text().find("inside the out directory").is_present(), "absolute module path was accepted")
    assert(failure_text("nylon:reproducible=yes").as_text().find("unknown or malformed").is_present(), "assigned reproducibility was accepted")
    assert(failure_text("nylon:rerun-if-env-changed=2BAD").as_text().find("unknown or malformed").is_present(), "invalid environment name was accepted")
    assert(failure_text("nylon:rerun-if-changed=").as_text().find("unknown or malformed").is_present(), "empty input path was accepted")
}

fn macro_protocol(): Unit {
    let accepted = match take parse_macro_response("ordinary\nnylon:text=first\\nsecond\nnylon:text=\\r\\t\\\\\\q\nnylon:error=bad\\nvalue\nnylon:error=\nnylon:rerun-if-changed=data.txt\nnylon:rerun-if-env-changed=MODE\nnylon:reproducible\r\n") {
        success(value) => value,
        failure(message) => panic(message.as_text())
    }
    assert(accepted.text.as_text() == "first\nsecond\rt\\q", "macro escaping did not preserve wire semantics")
    assert(accepted.errors.len() == 2 && accepted.errors[0].as_text() == "bad\nvalue" && accepted.errors[1].is_empty(),
        "explicit macro errors were not preserved")
    assert(accepted.observations.reproducible && accepted.observations.files.len() == 1 &&
        accepted.observations.files[0].as_text() == "data.txt" &&
        accepted.observations.variables.len() == 1 && accepted.observations.variables[0].as_text() == "MODE",
        "macro observations were not preserved")
    assert(macro_failure("nylon:feature=fast").as_text() == "unknown or malformed response line 'nylon:feature=fast'",
        "script-only directive was accepted in macro response")
    assert(macro_failure("nylon:text").as_text().find("unknown or malformed").is_present(), "bare macro text was accepted")
    assert(macro_failure("nylon:rerun-if-env-changed=bad-name").as_text().find("unknown or malformed").is_present(), "invalid macro environment was accepted")
    let empty = match take parse_macro_response("nylon:text=\nnylon:error=") {
        success(value) => value,
        failure(message) => panic(message.as_text())
    }
    assert(empty.text.is_empty() && empty.errors.len() == 1 && empty.errors[0].is_empty(), "empty macro fields were lost")
    assert(macro_kind(Kind.QuotedWord) == "quoted-word" && macro_kind(Kind.FormatHoleOpen) == "format-hole-open" &&
        macro_kind(Kind.End) == "other", "native token kind does not match the macro wire")
    let tokens = [MacroToken(from_text("word"), from_text("é"), false),
        MacroToken(from_text("text"), from_text("a\nb\rc\\d"), true)]
    let request = encode_macro_request("make_fn", tokens)
    assert(request.as_text() == "nylon-macro 1.0\nname make_fn\ntok word 0 é\ntok text 1 a\\nb\\rc\\\\d\n",
        "macro request did not encode UTF-8, spacing and escaping")
    assert(encode_macro_request("empty", List<MacroToken>().as_slice()).as_text() == "nylon-macro 1.0\nname empty\n",
        "empty macro request changed")
}

fn script_host_tool(read tool: HostTool): Unit {
    assert(tool.name.as_text() == "build-script" && tool.host == false, "script identity changed")
    assert(tool.package_name.as_text() == "script" && tool.version.as_text() == "1.0.0" &&
        tool.identity.as_text() == "script@1.0.0", "script package metadata changed")
    assert(tool.directory.ends_with(path_from_text("build-script/app")), "script package directory changed")
    assert(tool.source.ends_with(path_from_text("build-script/app/build.ny")), "script source changed")
    assert(tool.binary.ends_with(path_from_text("build-script/app/build/nylon/build-script")), "script binary location changed")
    assert(tool.out.ends_with(path_from_text("build-script/app/build/nylon/out")), "script output location changed")
    assert(tool.target.as_text() == target_triple(), "default script target changed")
    assert(tool.dependencies.len() == 1 && tool.dependencies[0].name.as_text() == "helper",
        "build script host dependency was lost")
    assert(tool.features.len() == 2 && tool.features[0].as_text() == "fast" &&
        tool.feature_list().as_text() == "fast,slow", "build script features were lost")
}

fn macro_host_tool(read tool: HostTool): Unit {
    assert(tool.name.as_text() == "make_fn" && tool.host == false, "macro identity changed")
    assert(tool.binary.ends_with(path_from_text("proc-macro/genfn/build/nylon/macros/make_fn")), "macro binary location changed")
    assert(tool.work.ends_with(path_from_text("proc-macro/genfn/build/nylon")), "macro work location changed")
    assert(tool.dependencies.is_empty(), "macro dependencies should exclude target dependencies")
    assert(tool.feature_list().is_empty(), "empty macro feature list changed")
}

fn planned_tools(): Unit {
    let directory = path_from_text("tests/packages/build-script/app").to_path_buf()
    let source = directory.join("build.ny")
    let package = ResolvedPackage(from_text("script"), from_text("1.0.0"), from_text("script@1.0.0"),
        from_text("root"), directory.to_path_buf(), none, true, false, List<nylon_packages.DependencyEdge>(),
        [from_text("fast"), from_text("slow")].to_vec(), List<String>())
    var dependencies = List<HostDependency>()
    dependencies.push(HostDependency(from_text("helper"), from_text("nylon_pkg_helper")))
    let script = host_tool_for(package, 0usize, from_text("build-script"), source.to_path_buf(), false,
        take dependencies)
    script_host_tool(script)
    let directory = path_from_text("tests/packages/proc-macro/genfn").to_path_buf()
    let source = directory.join("macros/make_fn.ny")
    let package = ResolvedPackage(from_text("macro"), from_text("1.0.0"), from_text("macro@1.0.0"),
        from_text("root"), directory.to_path_buf(), none, false, false, List<nylon_packages.DependencyEdge>(),
        List<String>(), List<String>())
    let tool = host_tool_for(package, 1usize, from_text("make_fn"), source.to_path_buf(), true, List<HostDependency>())
    macro_host_tool(tool)
    let host_package = ResolvedPackage(from_text("helper"), from_text("1.0.0"), from_text("helper@1.0.0|host"),
        from_text("root"), directory.to_path_buf(), none, true, true, List<nylon_packages.DependencyEdge>(),
        List<String>(), List<String>())
    let host = host_tool_for(host_package, 2usize, from_text("build-script"), source.to_path_buf(), false, List<HostDependency>())
    assert(host.package == 2usize && host.name.as_text() == "build-script" && host.dependencies.is_empty() && host.host,
        "host package owner or program name changed")
    assert(host.target.as_text() == target_triple(), "host package target changed")
    assert(host.binary.ends_with(path_from_text("proc-macro/genfn/build/nylon/host/build-script")) &&
        host.out.ends_with(path_from_text("proc-macro/genfn/build/nylon/host/out")),
        "host script paths overlap the target script")
    assert(host_dependency("helper", false, host_package).is_none(), "target dependency leaked into host tools")
    assert(host_dependency("helper", true, package).is_none(), "nonlibrary dependency leaked into host tools")
    assert(host_dependency("helper", true, script_package_target()).is_none(), "target package leaked through a host edge")
    let present(dependency) = host_dependency("host-helper", true, host_package) else { panic("host library dependency was lost") }
    assert(dependency.name.as_text() == "host_helper" && dependency.module_name.as_text() == host_package.module_root().as_text(),
        "host dependency alias or stable module identity changed")
    let cross = "aarch64-unknown-linux-gnu"
    let target = host_tool_for(package, 1usize, from_text("build-script"), source.to_path_buf(), false, List<HostDependency>(), cross)
    let host_cross = host_tool_for(host_package, 2usize, from_text("build-script"), source.to_path_buf(), false, List<HostDependency>(), cross)
    let macro_cross = host_tool_for(package, 1usize, from_text("make_fn"), source.to_path_buf(), true, List<HostDependency>(), cross)
    assert(target.target.as_text() == cross && target.binary.ends_with(path_from_text("proc-macro/genfn/build/nylon/targets/aarch64-unknown-linux-gnu/build-script")) &&
        target.out.ends_with(path_from_text("proc-macro/genfn/build/nylon/targets/aarch64-unknown-linux-gnu/out")),
        "target script did not use its selected configuration")
    assert(host_cross.target.as_text() == target_triple() && host_cross.out == host.out,
        "cross compilation changed the host script configuration or output")
    assert(macro_cross.target.as_text() == target_triple() && macro_cross.binary == tool.binary,
        "cross compilation changed the macro host configuration or binary")
}

fn script_package_target(): ResolvedPackage {
    let directory = path_from_text("tests/packages/build-script/app").to_path_buf()
    ResolvedPackage(from_text("target"), from_text("1.0.0"), from_text("target@1.0.0"),
        from_text("root"), directory, none, true, false, List<nylon_packages.DependencyEdge>(),
        List<String>(), List<String>())
}

fn generated_module_boundaries(): Unit {
    let directory = path_from_text("tests/packages/build-script/app").to_path_buf()
    let package = ResolvedPackage(from_text("script"), from_text("1.0.0"), from_text("script@1.0.0"),
        from_text("root"), directory.to_path_buf(), none, true, false, List<nylon_packages.DependencyEdge>(),
        List<String>(), List<String>())
    var tool = host_tool_for(package, 0usize, from_text("build-script"), directory.join("build.ny"), false,
        List<HostDependency>())
    tool.out = directory.to_path_buf()
    let present(file) = generated_file(tool, "gen", "spec.txt") else { panic("valid generated module was rejected") }
    assert(file.ends_with(path_from_text("build-script/app/spec.txt")), "valid generated module path changed")
    assert(generated_file(tool, "gen", "../missing.ny").is_none(), "missing generated module was accepted")
    assert(generated_file(tool, "gen", "../proc-macro/genfn/spec.txt").is_none(), "escaping generated module was accepted")
    let names = [from_text("fast"), from_text("slow")].to_vec()
    assert(has_name(names, "slow") && !has_name(names, "other"), "script feature membership changed")
}

@test
fn host_tools_contract(): Unit {
    script_protocol()
    macro_protocol()
    planned_tools()
    generated_module_boundaries()
}
