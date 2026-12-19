import std.{ fs, path }
import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import core.text.Text
import super.html.json_string
import super.json.{ Json, JsonKind, JsonNode, parse_json }
import super.protocol.{ LSP_MESSAGE_BYTES }
import super.symbols.{ SymbolIndex, lexical_index }
import super.text.{ LineIndex, line_index }
import completion_signature.{ workspace_completion_reply, workspace_signature_reply }
import navigation.{ workspace_navigation_reply }
import paths.{ fs_path_from_uri, join_fs_path, normalize_path_key, path_ends_with_mt, path_parent_dir, path_stem, uri_from_fs_path }
import protocol_replies.{ edit_range, failure_reply, formatting_reply, lsp_diagnostics, owned, position, position_of, range, result, symbols_reply }
import rename.{ dir_exists_on_disk, is_open_path, skip_workspace_dir, try_read_disk_mt, workspace_rename_reply }

internal module protocol_replies;
internal module paths;
internal module type_text;
internal module module_resolution;
internal module receiver_resolution;
internal module navigation;
internal module completion_signature;
internal module rename;

pub type LspSession {
    documents: Map<List<u8>, LineIndex>
    open_indices: Map<List<u8>, SymbolIndex>
    disk_documents: Map<List<u8>, LineIndex>
    disk_indices: Map<List<u8>, SymbolIndex>
    disk_uris: Map<List<u8>, List<u8>>
    workspace_roots: List<List<u8>>
    open_bytes: usize
    disk_bytes: usize
    initialized: bool
    shutdown: bool
    exited: bool
}

pub type LspUpdate {
    pub reply: List<u8>?
    pub changed_uri: List<u8>?
}

pub type LspDiagnostic {
    pub begin: usize
    pub end: usize
    pub severity: usize
    pub phase: read Text from static
    pub message: List<u8>
    pub related: (usize, usize)?
}

copy type SymbolFrame { owner: usize; next: usize }

copy enum Navigation { Hover, Definition, References }

type WorkspaceRef {
    uri: List<u8>
    path: List<u8>
    is_open: bool
}

type Workspace {
    files: List<WorkspaceRef>
    current: usize
}

copy type Target { file: usize; symbol: usize }

copy type Site { file: usize; begin: usize; end: usize }

enum Receiver {
    Module(usize, usize?)
    TypeName(List<u8>, List<u8>?, List<List<u8>>)
    Tuple(List<List<u8>>)
    Unknown
}

enum CalleeMatch { Yes, No, Ambiguous(List<Target>) }

extend LspSession {
    pub fn finished(): bool { self.exited }
    pub fn exit_status(): i32 { if self.exited && self.shutdown { 0 } else { 1 } }

    pub fn document(read uri: [u8]): (read LineIndex from self)? {
        self.documents.get(owned(uri))
    }

    pub fn open_document_uris(): List<List<u8>> {
        var uris = List<List<u8>>()
        var it = self.documents.keys()
        while let present(uri) = it.next() {
            uris.push(owned(uri.as_slice()))
        }
        uris
    }

    fn file_lines(read entry: WorkspaceRef): read LineIndex from self {
        if entry.is_open { self.documents.get(entry.uri).or_panic() } else { self.disk_documents.get(entry.path).or_panic() }
    }

    fn file_index(read entry: WorkspaceRef): read SymbolIndex from self {
        if entry.is_open { self.open_indices.get(entry.uri).or_panic() } else { self.disk_indices.get(entry.path).or_panic() }
    }

    fn build_workspace(read target_uri: [u8]): Workspace {
        var files = List<WorkspaceRef>()
        var seen_paths = Set<List<u8>>()
        var current = 0usize
        var doc_it = self.documents.keys()
        while let present(key) = doc_it.next() {
            let p = normalize_path_key(fs_path_from_uri(key.as_slice()).as_slice())
            if key.as_slice() == target_uri { current = files.len() }
            let _ = seen_paths.insert(owned(p.as_slice()))
            files.push(WorkspaceRef(owned(key.as_slice()), take p, true))
        }
        var disk_it = self.disk_documents.keys()
        while let present(key) = disk_it.next() {
            if seen_paths.contains(*key) { continue }
            let present(d_uri) = self.disk_uris.get(*key) else { continue }
            let _ = seen_paths.insert(owned(key.as_slice()))
            files.push(WorkspaceRef(owned(d_uri.as_slice()), owned(key.as_slice()), false))
        }
        Workspace(take files, current)
    }

    mut fn cache_disk_file(read raw_path: [u8]): List<u8>? {
        if self.disk_bytes >= (32usize << 20) || self.disk_documents.len() >= 512usize { return none }
        let quick_key = normalize_path_key(raw_path)
        if self.disk_documents.contains_key(quick_key) || is_open_path(self, quick_key.as_slice()) {
            return present(take quick_key)
        }
        let present((canonical, bytes)) = try_read_disk_mt(raw_path) else { return none }
        let key = normalize_path_key(canonical.as_slice())
        if self.disk_documents.contains_key(key) || is_open_path(self, key.as_slice()) {
            return present(take key)
        }
        if bytes.len() > (32usize << 20) - self.disk_bytes { return none }
        self.disk_bytes += bytes.len()
        let uri = uri_from_fs_path(canonical.as_slice())
        let idx = lexical_index(bytes.as_slice())
        let doc = line_index(take bytes)
        let _ = self.disk_uris.insert(owned(key.as_slice()), take uri)
        let _ = self.disk_indices.insert(owned(key.as_slice()), take idx)
        let _ = self.disk_documents.insert(owned(key.as_slice()), take doc)
        present(take key)
    }

    mut fn scan_workspace_roots(): Unit {
        var dirs = List<(List<u8>, usize)>()
        for root in self.workspace_roots.as_slice() {
            if dir_exists_on_disk(root.as_slice()) { dirs.push((owned(root.as_slice()), 0usize)) }
        }
        var cursor = 0usize
        while cursor < dirs.len() && self.disk_documents.len() < 512usize && self.disk_bytes < (32usize << 20) {
            let dir_path = owned(dirs[cursor].0.as_slice())
            let depth = dirs[cursor].1
            cursor += 1
            let p = path.path_buf_from_bytes(dir_path.as_slice())
            match take capture fs.read_dir(p.as_path()) {
                success(raw_entries) => {
                    var entries = take raw_entries
                    loop {
                        match take capture entries.next_entry() {
                            success(present(entry)) => {
                                let name = entry.file_name()
                                let name_bytes = name.as_os_str().as_bytes()
                                let child_path = entry.path()
                                let child_bytes = child_path.as_path().as_os_str().as_bytes()
                                let is_dir = match capture entry.file_type() {
                                    success(ft) => ft.is_dir(),
                                    failure(_) => false
                                }
                                if is_dir {
                                    if depth < 8usize && !skip_workspace_dir(name_bytes) {
                                        dirs.push((owned(child_bytes), depth + 1))
                                    }
                                } else if path_ends_with_mt(name_bytes) {
                                    let _ = self.cache_disk_file(child_bytes)
                                }
                            },
                            _ => { break }
                        }
                    }
                },
                failure(_) => ()
            }
        }
    }

    fn collect_candidate_paths(read source_path: [u8], read idx: SymbolIndex, mut out: List<List<u8>>): Unit {
        let dir = path_parent_dir(source_path)
        let stem = path_stem(source_path)
        let is_root = stem.as_slice() == "main".as_bytes() || stem.as_slice() == "module".as_bytes() ||
            stem.as_slice() == "lib".as_bytes()
        for m in idx.modules.as_slice() {
            if !m.is_external { continue }
            var mt_name = owned(m.name.as_slice())
            mt_name.extend_from_slice(".ny".as_bytes())
            if !is_root && !stem.is_empty() {
                let sub = join_fs_path(dir.as_slice(), stem.as_slice())
                out.push(join_fs_path(sub.as_slice(), mt_name.as_slice()))
                let sub_dir = join_fs_path(sub.as_slice(), m.name.as_slice())
                out.push(join_fs_path(sub_dir.as_slice(), "module.ny".as_bytes()))
            }
            out.push(join_fs_path(dir.as_slice(), mt_name.as_slice()))
            let mod_dir = join_fs_path(dir.as_slice(), m.name.as_slice())
            out.push(join_fs_path(mod_dir.as_slice(), "module.ny".as_bytes()))
        }
        for imp in idx.imports.as_slice() {
            if imp.path.is_empty() { continue }
            var base_dir = owned(dir.as_slice())
            var start = 0usize
            while start < imp.path.len() {
                let seg = imp.path[start].as_slice()
                if seg == "self".as_bytes() { start += 1 }
                else if seg == "super".as_bytes() {
                    if start == 0 && !is_root {
                        ()
                    } else {
                        base_dir = path_parent_dir(base_dir.as_slice())
                    }
                    start += 1
                } else { break }
            }
            if start >= imp.path.len() {
                for root_name in ["module.ny", "main.ny", "lib.ny"] {
                    out.push(join_fs_path(base_dir.as_slice(), root_name.as_bytes()))
                }
                continue
            }
            let first = imp.path[start].as_slice()
            var roots = List<List<u8>>()
            roots.push(owned(base_dir.as_slice()))
            if start == 0 && !is_root && !stem.is_empty() {
                roots.push(join_fs_path(dir.as_slice(), stem.as_slice()))
            }
            for r in self.workspace_roots.as_slice() {
                roots.push(owned(r.as_slice()))
                roots.push(join_fs_path(r.as_slice(), "src".as_bytes()))
            }
            var anc = path_parent_dir(dir.as_slice())
            for _ in 0usize..3usize {
                if anc.is_empty() { break }
                roots.push(owned(anc.as_slice()))
                let anc_src = join_fs_path(anc.as_slice(), first)
                roots.push(join_fs_path(anc_src.as_slice(), "src".as_bytes()))
                if first.starts_with("nylon_".as_bytes()) {
                    let short_pkg = join_fs_path(anc.as_slice(), read first["nylon_".as_bytes().len()..first.len()])
                    roots.push(join_fs_path(short_pkg.as_slice(), "src".as_bytes()))
                }
                anc = path_parent_dir(anc.as_slice())
            }
            for root_base in roots.as_slice() {
                var rel = owned(root_base.as_slice())
                for k in start..imp.path.len() {
                    if k > start {
                        var as_mt = owned(rel.as_slice())
                        as_mt.extend_from_slice(".ny".as_bytes())
                        out.push(take as_mt)
                        out.push(join_fs_path(rel.as_slice(), "module.ny".as_bytes()))
                    }
                    rel = join_fs_path(rel.as_slice(), imp.path[k].as_slice())
                }
                var full_mt = owned(rel.as_slice())
                full_mt.extend_from_slice(".ny".as_bytes())
                out.push(take full_mt)
                out.push(join_fs_path(rel.as_slice(), "module.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "main.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "lib.ny".as_bytes()))
                out.push(join_fs_path(root_base.as_slice(), "module.ny".as_bytes()))
            }
        }
    }

    mut fn discover_for_uri(read uri: [u8]): Unit {
        if !uri.starts_with("file://".as_bytes()) { return }
        let start_path = fs_path_from_uri(uri)
        let dir = path_parent_dir(start_path.as_slice())
        if !dir_exists_on_disk(dir.as_slice()) { return }
        var queue = List<List<u8>>()
        var visited = Set<List<u8>>()
        let start_key = normalize_path_key(start_path.as_slice())
        let _ = visited.insert(owned(start_key.as_slice()))
        var initial_candidates = List<List<u8>>()
        if let present(idx) = self.open_indices.get(owned(uri)) {
            self.collect_candidate_paths(start_path.as_slice(), idx, mut initial_candidates)
        }
        for c in initial_candidates.as_slice() {
            match take self.cache_disk_file(c.as_slice()) {
                present(key) => {
                    if visited.insert(owned(key.as_slice())) { queue.push(take key) }
                },
                none => {}
            }
        }
        var cursor = 0usize
        var added = 0usize
        while cursor < queue.len() && added < 64usize {
            let key = owned(queue[cursor].as_slice())
            cursor += 1
            var more = List<List<u8>>()
            if let present(idx) = self.disk_indices.get(key) {
                self.collect_candidate_paths(key.as_slice(), idx, mut more)
            }
            for c in more.as_slice() {
                if added >= 64usize { break }
                match take self.cache_disk_file(c.as_slice()) {
                    present(next_key) => {
                        if visited.insert(owned(next_key.as_slice())) {
                            queue.push(take next_key)
                            added += 1
                        }
                    },
                    none => {}
                }
            }
        }
    }

    mut fn add_workspace_root(read raw_path: [u8]): Unit {
        if raw_path.is_empty() { return }
        let norm = normalize_path_key(raw_path)
        for existing in self.workspace_roots.as_slice() {
            if existing.as_slice() == norm.as_slice() { return }
        }
        self.workspace_roots.push(take norm)
    }

    mut fn initialize_workspace(read json: Json, params: usize?): Unit {
        if let present(folders_id) = json.member(params, "workspaceFolders".as_bytes()) {
            let f_node = json.nodes[folders_id]
            if (f_node.kind as u32) == (JsonKind.Array as u32) {
                var next = f_node.first_child
                loop {
                    let cur = next
                    let present(child_id) = cur else { break }
                    next = json.nodes[child_id].next
                    if let present(f_uri) = json.string(json.member(present(child_id), "uri".as_bytes())) {
                        let p = fs_path_from_uri(f_uri)
                        self.add_workspace_root(p.as_slice())
                    }
                }
            }
        }
        if let present(root_uri) = json.string(json.member(params, "rootUri".as_bytes())) {
            let p = fs_path_from_uri(root_uri)
            self.add_workspace_root(p.as_slice())
        }
        if self.workspace_roots.is_empty() {
            if let present(root_path) = json.string(json.member(params, "rootPath".as_bytes())) {
                self.add_workspace_root(root_path)
            }
        }
        self.scan_workspace_roots()
    }

    mut fn open(read json: Json, item: usize?, read uri: [u8]): LspUpdate {
        let present(bytes) = json.string(json.member(item, "text".as_bytes())) else { return LspUpdate(none, none) }
        let key = owned(uri)
        let previous = if let present(doc) = self.documents.get(key) { doc.contents().len() } else { 0usize }
        let remaining = self.open_bytes - previous
        if bytes.len() > LSP_MESSAGE_BYTES - remaining { return LspUpdate(none, none) }
        let idx = lexical_index(bytes)
        let _ = self.open_indices.insert(owned(uri), take idx)
        let _ = self.documents.insert(take key, line_index(owned(bytes)))
        self.open_bytes = remaining + bytes.len()
        self.discover_for_uri(uri)
        LspUpdate(none, present(owned(uri)))
    }

    mut fn change(read input: [u8], read json: Json, params: usize?, read uri: [u8]): LspUpdate {
        let present(id) = json.member(params, "contentChanges".as_bytes()) else { return LspUpdate(none, none) }
        let node = json.nodes[id]
        if (node.kind as u32) != (JsonKind.Array as u32) { return LspUpdate(none, none) }
        let key = owned(uri)
        let present(old) = self.documents.get(key) else { return LspUpdate(none, none) }
        let remaining = self.open_bytes - old.contents().len()
        var current = line_index(owned(old.contents()))
        var next = node.first_child
        loop {
            let present(change) = take next else { break }
            next = json.nodes[change].next
            let present(replacement) = json.string(json.member(present(change), "text".as_bytes())) else { continue }
            let edit = edit_range(input, json, json.member(present(change), "range".as_bytes()))
            let retained = if let present(extent) = edit {
                let begin = current.offset(extent.start)
                let end = current.offset(extent.end)
                current.contents().len() - if end < begin { begin - end } else { end - begin }
            } else { 0usize }
            if replacement.len() > LSP_MESSAGE_BYTES - remaining - retained { return LspUpdate(none, none) }
            current.replace(edit, replacement)
        }
        if old.contents() == current.contents() { return LspUpdate(none, none) }
        self.open_bytes = remaining + current.contents().len()
        let idx = lexical_index(current.contents())
        let _ = self.open_indices.insert(owned(uri), take idx)
        let _ = self.documents.insert(take key, take current)
        self.discover_for_uri(uri)
        LspUpdate(none, present(owned(uri)))
    }

    mut fn close(read uri: [u8]): LspUpdate {
        let key = owned(uri)
        let present(doc) = self.documents.get(key) else { return LspUpdate(none, none) }
        self.open_bytes -= doc.contents().len()
        let empty = List<LspDiagnostic>()
        let reply = lsp_diagnostics(uri, doc, empty.as_slice())
        let _ = self.documents.remove(key)
        let _ = self.open_indices.remove(owned(uri))
        if uri.starts_with("file://".as_bytes()) {
            let p = fs_path_from_uri(uri)
            let _ = self.cache_disk_file(p.as_slice())
        }
        LspUpdate(present(take reply), present(owned(uri)))
    }

    pub mut fn receive(read input: [u8], read version: [u8]): LspUpdate {
        let success(json) = capture parse_json(input) else {
            return LspUpdate(present(failure_reply("null".as_bytes(), 32700usize, "invalid JSON".as_bytes())), none)
        }
        let root = json.nodes[json.root]
        if (root.kind as u32) != (JsonKind.Object as u32) {
            return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "a message must be an object".as_bytes())), none)
        }
        let object = present(json.root)
        let present(method) = json.string(json.member(object, "method".as_bytes())) else { return LspUpdate(none, none) }
        if method == "exit".as_bytes() {
            self.exited = true
            return LspUpdate(none, none)
        }
        var request_id: JsonNode? = none
        if let present(i) = json.member(object, "id".as_bytes()) {
            let node = json.nodes[i]
            if (node.kind as u32) != (JsonKind.String as u32) && (node.kind as u32) != (JsonKind.Number as u32) {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "invalid request id".as_bytes())), none)
            }
            request_id = present(node)
        }
        if self.shutdown {
            let present(id) = request_id else { return LspUpdate(none, none) }
            let request = read input[id.start..id.end]
            return LspUpdate(present(failure_reply(request, 32600usize, "the server is shut down".as_bytes())), none)
        }
        let params = json.member(object, "params".as_bytes())
        if method == "initialize".as_bytes() {
            let present(id) = request_id else {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "initialize requires a request id".as_bytes())), none)
            }
            let request = read input[id.start..id.end]
            if self.initialized {
                return LspUpdate(present(failure_reply(request, 32600usize, "the server is already initialized".as_bytes())), none)
            }
            self.initialized = true
            self.initialize_workspace(json, params)
            var capabilities = owned(INITIALIZE.as_bytes())
            json_string(mut capabilities, version)
            capabilities.extend_from_slice("}}".as_bytes())
            return LspUpdate(present(result(request, capabilities.as_slice())), none)
        }
        if !self.initialized {
            let present(id) = request_id else { return LspUpdate(none, none) }
            let request = read input[id.start..id.end]
            return LspUpdate(present(failure_reply(request, 32002usize, "the server is not initialized".as_bytes())), none)
        }
        if method == "shutdown".as_bytes() {
            let present(id) = request_id else {
                return LspUpdate(present(failure_reply("null".as_bytes(), 32600usize, "shutdown requires a request id".as_bytes())), none)
            }
            self.shutdown = true
            return LspUpdate(present(result(read input[id.start..id.end], "null".as_bytes())), none)
        }
        let item = json.member(params, "textDocument".as_bytes())
        let uri = json.string(json.member(item, "uri".as_bytes()))
        if method == "textDocument/didOpen".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.open(json, item, name)
        }
        if method == "textDocument/didChange".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.change(input, json, params, name)
        }
        if method == "textDocument/didClose".as_bytes() {
            let present(name) = uri else { return LspUpdate(none, none) }
            return self.close(name)
        }
        let present(id) = request_id else { return LspUpdate(none, none) }
        let request = read input[id.start..id.end]
        if method == "textDocument/formatting".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                return LspUpdate(present(formatting_reply(request, doc)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        if method == "textDocument/documentSymbol".as_bytes() {
            if let present(name) = uri, let present(doc) = self.document(name) {
                return LspUpdate(present(symbols_reply(request, doc)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let navigation = if method == "textDocument/hover".as_bytes() { present(Navigation.Hover) }
            else if method == "textDocument/definition".as_bytes() { present(Navigation.Definition) }
            else if method == "textDocument/references".as_bytes() { present(Navigation.References) }
            else { none }
        if let present(operation) = navigation {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let context = json.member(params, "context".as_bytes())
                let include_declaration = if let present(i) = json.member(context, "includeDeclaration".as_bytes()) {
                    let value = json.nodes[i]
                    (value.kind as u32) == (JsonKind.Boolean as u32) && input[value.start] == b't'
                } else { false }
                let space = self.build_workspace(name)
                return LspUpdate(present(workspace_navigation_reply(self, space, request, at, operation, include_declaration)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let completion = method == "textDocument/completion".as_bytes()
        if completion || method == "textDocument/signatureHelp".as_bytes() {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let space = self.build_workspace(name)
                let reply = if completion { workspace_completion_reply(self, space, request, at) }
                    else { workspace_signature_reply(self, space, request, at) }
                return LspUpdate(present(take reply), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        let prepare = method == "textDocument/prepareRename".as_bytes()
        if prepare || method == "textDocument/rename".as_bytes() {
            if let present(name) = uri, self.document(name).is_present() {
                let at = position_of(input, json, json.member(params, "position".as_bytes()))
                let replacement = if prepare { "".as_bytes() } else {
                    if let present(value) = json.string(json.member(params, "newName".as_bytes())) { value }
                    else { "".as_bytes() }
                }
                let space = self.build_workspace(name)
                return LspUpdate(present(workspace_rename_reply(self, space, request, at, prepare, replacement)), none)
            }
            return LspUpdate(present(failure_reply(request, 32600usize, "the document is not open".as_bytes())), none)
        }
        var message = owned("unsupported method ".as_bytes())
        message.extend_from_slice(method)
        LspUpdate(present(failure_reply(request, 32601usize, message.as_slice())), none)
    }
}

const INITIALIZE: read Text from static = "{\"capabilities\":{\"textDocumentSync\":{\"openClose\":true,\"change\":2},\"hoverProvider\":true,\"definitionProvider\":true,\"referencesProvider\":true,\"documentSymbolProvider\":true,\"completionProvider\":{\"resolveProvider\":false,\"triggerCharacters\":[\".\"]},\"signatureHelpProvider\":{\"triggerCharacters\":[\"(\",\",\"]},\"renameProvider\":{\"prepareProvider\":true},\"documentFormattingProvider\":true,\"positionEncoding\":\"utf-16\"},\"serverInfo\":{\"name\":\"nylon\",\"version\":"
