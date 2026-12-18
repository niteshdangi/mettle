import std.{ fs, io, path }
import std.macros.format
import nylon_editor.{ LintPolicy, default_lint_policy, parse_lint_policy }
import super.read_source

fn read_policy(read file: path.Path): LintPolicy? throws io.Error {
    let display = file.to_string_lossy()
    let name = display.as_text()
    if !(try fs.metadata(file)).is_file() {
        io.eprint(f"nylon: error[lint]: expected a regular file at {name}\n")
        return none
    }
    var input = try fs.open(file)
    let present(bytes) = take try read_source(mut input, 65536usize) else {
        io.eprint(f"nylon: error[lint]: {name} exceeds 64 KiB\n")
        return none
    }
    let success(text) = core.text.from_utf8(bytes.as_slice()) else {
        io.eprint(f"nylon: error[lint]: expected UTF-8 in {name}\n")
        return none
    }
    match take capture parse_lint_policy(text) {
        success(policy) => present(take policy),
        failure(line) => {
            io.eprint(f"nylon: error[lint]: {name}:{line}: invalid or duplicate rule; expected RULE allow|warn|deny [LIMIT [deny LIMIT]]\n")
            none
        }
    }
}

// Resolve once per command. Dependencies and the caller's working directory
// cannot override the policy of the input package.
pub parent fn project_lint_policy(read source: path.Path): LintPolicy? throws io.Error {
    let absolute = try fs.canonicalize(source)
    var directory = if source.is_dir() { absolute.as_path().to_path_buf() }
        else { absolute.parent().or_panic().to_path_buf() }
    loop {
        let file = directory.join("nylon.lint")
        if try fs.try_exists(file) { return try read_policy(file.as_path()) }
        if try fs.try_exists(directory.join(".git")) { break }
        let next = match directory.parent() {
            present(parent) => parent.to_path_buf(),
            none => { break }
        }
        directory = next
    }
    present(default_lint_policy())
}
