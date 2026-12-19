import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import alloc.vec.List
import alloc.hash_map.Map
import nylon_editor.{ NamedDocPage, doc_references, extract_docs, render_docs }
import nylon_packages.{ PackageGraph, ResolveOptions, resolve_with }
import nylon_syntax.macros.Origin
import super.{ PackageFlags, PackageOption,  invalid_arguments, line_starts, load_source,
    package_input, report_package_error, report_path_io, report_read_error,
    report_source, supported_target, write_source_issue }

import super.artifacts.{ create_work_directory, remove_work_directory }
import super.sources.{ PackageSources, load_graph, mount_name, regular_source }

fn gather_doc_files(read source: path.Path, mut files: List<path.PathBuf>): Unit throws io.Error {
    let metadata = try fs.metadata(source)
    if metadata.is_file() {
        files.push(source.to_path_buf())
        return
    }
    if !metadata.is_dir() { throw io.from_kind(io.ErrorKind.InvalidInput) }
    var pending = List<path.PathBuf>()
    pending.push(source.to_path_buf())
    while let present(directory) = take pending.pop() {
        var entries = try fs.read_dir(directory)
        while let present(entry) = take try entries.next_entry() {
            let filename = entry.file_name()
            let name = filename.as_os_str()
            let input = entry.path()
            let kind = try entry.file_type()
            if kind.is_dir() {
                if !name.same(os_str_from_text("build")) && name.as_bytes()[0usize] != b'.' {
                    pending.push(take input)
                }
            } else if let present(extension) = input.extension(), extension.same(os_str_from_text("ny")) {
                if kind.is_file() || (kind.is_symlink() && (try fs.metadata(input)).is_file()) {
                    files.push(take input)
                }
            }
        }
    }
}

fn doc_page_name(read input: path.Path): List<u8> {
    let present(stem) = input.file_stem() else { return input.as_bytes().to_vec() }
    let name = stem.as_bytes()
    let present(parent) = input.parent() else { return name.to_vec() }
    var result = List<u8>()
    for component in parent.iter() {
        if !result.is_empty() { result.push(b'.') }
        result.extend_from_slice(component.as_bytes())
    }
    if !result.is_empty() && stem.same(os_str_from_text("module")) { return result }
    if !result.is_empty() { result.push(b'.') }
    result.extend_from_slice(name)
    result
}

fn package_doc_name(read loaded: PackageSources, read graph: PackageGraph, owner: usize): List<u8> throws io.Error {
    let package = loaded.sources[owner].package_index
    var root = owner
    while let present(parent) = loaded.sources[root].parent { root = parent }
    let base = loaded.paths[root].children.as_path()
    if owner == root && package == 0usize {
        return doc_page_name(path.path_from_os_str(loaded.paths[owner].source.file_name().or_panic()))
    }
    var name = if package == 0usize { List<u8>() }
        else if package < graph.packages.len() { mount_name(graph.packages[package].name.as_text()) }
        else { base.file_name().or_panic().as_bytes().to_vec() }
    let success(relative) = capture loaded.paths[owner].children.as_path().strip_prefix(base) else {
        throw io.from_kind(io.ErrorKind.InvalidData)
    }
    for component in relative.iter() {
        if !name.is_empty() { name.push(b'.') }
        name.extend_from_slice(component.as_bytes())
    }
    take name
}

fn document_file(read source: path.Path, read name: [u8], private_items: bool, standalone: bool,
    mut pages: List<NamedDocPage>): bool throws io.Error {
    let content = match take capture load_source(source) {
        success(content) => take content,
        failure(error) => {
            let _ = try report_read_error(source, error)
            return false
        }
    }
    let present(bytes) = take content else {
        io.eprint("nylon: error[limit]: source file must be smaller than 4 GiB [N2514]\n")
        return false
    }
    let source_id = pages.len() as u32
    let page = match take capture extract_docs(bytes.as_slice(), source_id, private_items) {
        success(page) => take page,
        failure(diagnostics) => {
            let _ = try report_source(source, bytes.as_slice(), diagnostics, List<Origin>().as_slice())
            return false
        }
    }
    if standalone {
        let references = doc_references(page)
        if !references.is_empty() {
            let starts = line_starts(bytes.as_slice())
            var out = io.buf_writer(io.stderr())
            for reference in references.as_slice() {
                let spelling = core.text.from_utf8(reference.spelling.as_slice()).or_panic()
                let message = format(f"cannot resolve documentation reference '{spelling}' without a package name graph")
                try write_source_issue(mut out, source, bytes.as_slice(), starts, reference.span.begin as usize,
                    "doc-link", message.as_text(), "warning")
            }
            try out.flush()
        }
    }
    pages.push(NamedDocPage(name.to_vec(), source.as_bytes().to_vec(), take page))
    true
}

fn publish_docs(read directory: path.Path, read pages: List<NamedDocPage>): i32 throws io.Error {
    let absolute = if directory.is_absolute() { directory.to_path_buf() }
        else { (try env.current_dir()).join(directory) }
    var output = path.PathBuf.new()
    for component in absolute.iter() {
        if component.same(os_str_from_text("..")) { let _ = output.pop() }
        else if !component.same(os_str_from_text(".")) { output.push(path.path_from_os_str(component)) }
    }
    var prefix = path.PathBuf.new()
    for component in output.iter() {
        prefix.push(path.path_from_os_str(component))
        match take capture fs.symlink_metadata(prefix) {
            success(metadata) => {
                if metadata.is_symlink() {
                    var out = io.buf_writer(io.stderr())
                    try out.write("nylon: error[io]: documentation output contains a symlink: ")
                    try out.write_path(prefix)
                    try out.write(" [N1236]\n")
                    try out.flush()
                    return 1
                }
            },
            failure(error) => {
                if !error.kind().is(io.ErrorKind.NotFound) { throw error }
            }
        }
    }
    if let failure(error) = take capture fs.create_dir_all(output) {
        let reason = error.message()
        try report_path_io(output.as_path(), "create", reason.as_text())
        return 1
    }
    let temporary = try create_work_directory(output.as_path(), os_str_from_text(""))
    let file = temporary.join("page")
    let rendered = render_docs(pages)
    for page in rendered.as_slice() {
        let name = path.path_buf_from_bytes(page.name.as_slice())
        let path = output.join(name)
        let result = capture {
            var options = fs.open_options()
            options.write(true)
            options.create_new(true)
            options.set_mode(384u32)
            {
                var descriptor = try options.open(file)
                try descriptor.write_all(page.bytes.as_slice())
            }
            fs.rename(file, path)
        }
        if let failure(_) = take result {
            remove_work_directory(temporary.as_path())
            try report_path_io(path.as_path(), "write", "")
            return 1
        }
    }
    remove_work_directory(temporary.as_path())
    let count = pages.len()
    let units = if count == 1 { "module" } else { "modules" }
    var out = io.buf_writer(io.stdout())
    try out.write(f"nylon: documented {count} {units} into ")
    try out.write_path(output.join("index.html"))
    try out.write("\n")
    try out.flush()
    0
}

pub parent fn run_doc(read args: env.ArgsOs): i32 throws io.Error {
    var output: usize? = none
    var libraries: usize? = none
    var private_items = false
    var inputs = List<path.PathBuf>()
    var package = PackageFlags(none, ResolveOptions(), false)
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--private")) { private_items = true }
        else if option.same(os_str_from_text("-o")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            output = present(index)
        } else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            libraries = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            if !supported_target(args[index].as_os_str()) { return 1 }
        } else {
            if option.same(os_str_from_text("--standalone")) { return invalid_arguments() }
            match package.parse(args, mut index) {
                PackageOption.Invalid => { return invalid_arguments() },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    if option.is_empty() || option.as_bytes()[0usize] == b'-' { return invalid_arguments() }
                    inputs.push(path.path_from_os_str(option).to_path_buf())
                }
            }
        }
        index += 1usize
    }
    if inputs.is_empty() { inputs.push(path.path_buf_from_text(".")) }
    let input = inputs[0usize].as_path()
    let manifest = input.join("nylon.pkg")
    let is_package = if input.is_dir() { try regular_source(manifest.as_path()) } else { package_input(input) }
    let first_extra = if is_package { 1usize } else { 0usize }
    if package.package_only && !is_package {
        io.eprint("nylon: error[package]: package options need a package directory or nylon.pkg [N2305]\n")
        return 2
    }
    var pages = List<NamedDocPage>()
    var seen = Map<path.PathBuf, Unit>()
    var status = 0i32
    if is_package {
        let directory = if input.is_dir() { input } else { input.parent().or_panic() }
        let directory = if directory.is_empty() { path.path_from_text(".") } else { directory }
        let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
        let graph = match take capture resolve_with(directory, entry, package.options) {
            success(graph) => take graph,
            failure(error) => { return try report_package_error(error) }
        }
        let library_buf = if let present(selected) = libraries { path.path_from_os_str(args[selected].as_os_str()).to_path_buf() }
            else { super.default_library_dir() }
        let library_dir = library_buf.as_path()
        let present(loaded) = take try load_graph(graph, library_dir, true) else { return 1 }
        for owner in 0usize..loaded.sources.len() {
            if loaded.sources[owner].file != owner { continue }
            let source = loaded.paths[owner].source.as_path()
            let name = try package_doc_name(loaded, graph, owner)
            if seen.insert(source.to_path_buf(), ()).is_none() {
                if !try document_file(source, name.as_slice(), private_items, false, mut pages) { status = 1 }
            }
        }
    }
    for next in first_extra..inputs.len() {
        let root = inputs[next].as_path()
        let directory = root.is_dir()
        var files = List<path.PathBuf>()
        if let failure(error) = take capture gather_doc_files(root, mut files) {
            let _ = try report_read_error(root, error)
            status = 1
            continue
        }
        files.sort()
        for file in files.as_slice() {
            let source = file.as_path()
            let canonical = try fs.canonicalize(source)
            if seen.insert(take canonical, ()).is_present() { continue }
            let relative = if directory {
                let success(relative) = capture source.strip_prefix(root) else { throw io.from_kind(io.ErrorKind.InvalidInput) }
                relative
            } else { path.path_from_os_str(source.file_name().or_panic()) }
            let name = doc_page_name(relative)
            if !try document_file(source, name.as_slice(), private_items, !is_package, mut pages) { status = 1 }
        }
    }
    let directory = if let present(selected) = output { path.path_from_os_str(args[selected].as_os_str()).to_path_buf() }
        else if input.is_dir() && inputs.len() == 1 { input.join("build/nylon/doc") }
        else { path.path_buf_from_text("build/nylon/doc") }
    status | (try publish_docs(directory.as_path(), pages))
}
