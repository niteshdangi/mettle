import alloc.hash_map.{ Map, Set }
import alloc.string
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import std.macros.format
import std.path.path_from_text
import super.data.{ Data, DataError, Kind, Range }
import super.version

pub type Target { pub name: String; pub source: String; pub library: bool; pub emits: List<String>; pub span: Range }
pub type MinimumVersion { pub version: version.Version; pub text: String; pub span: Range }
pub type GitDependency { pub url: String; pub selector: String }
pub type Dependency {
    pub name: String
    pub path: String?
    pub git: GitDependency?
    pub requirements: List<String>
    pub span: Range
    pub features: List<String>
    pub default_features: bool
    pub optional: bool
}
pub enum FeatureAction { Local(String), Activate(usize), Forward(usize, String) }
pub type Program { pub source: String; pub span: Range }
pub type MacroDecl { pub name: String; pub program: Program }
pub type Manifest {
    pub name: String
    pub version_text: String
    pub version: version.Version
    pub minimum_version: MinimumVersion?
    pub span: Range
    pub targets: List<Target>
    pub dependencies: List<Dependency>
    pub dev_dependencies: List<Dependency>
    pub build_dependencies: List<Dependency>
    pub build_script: Program?
    pub macros: List<MacroDecl>
    pub features: Map<String, List<FeatureAction>>
    pub implicit_features: Map<String, List<usize>>
    pub registry: String?
}

fn valid_name(read text: Text): bool {
    if text.is_empty() { return false }
    let first = text.as_bytes()[0]
    if first < b'a' || first > b'z' { return false }
    for byte in text.as_bytes() {
        if !(byte >= b'a' && byte <= b'z') && !(byte >= b'0' && byte <= b'9') && byte != b'_' && byte != b'-' { return false }
    }
    true
}

fn module_name(read name: Text): String {
    var out = string.new()
    for c in name.chars() { out.push(if c == '-' { '_' } else { c }) }
    out
}

extend Data {
    fn required(object: usize, read name: Text): usize throws DataError {
        let present(index) = self.field(object, name) else {
            throw DataError(self.nodes[object].span, format(f"package.mettle needs '{name}'"))
        }
        index
    }

    fn string(index: usize, read description: Text): String throws DataError {
        let node = read self.nodes[index]
        if !node.kind.is(Kind.String) { throw DataError(node.span, format(f"{description} must be a string")) }
        from_text(node.text.as_text())
    }

    fn target_name(read name: Text, path: usize?, fields: usize, span: Range): Target throws DataError {
        if !valid_name(name) { throw DataError(span, format(f"invalid entry name '{name}'")) }
        let kind = if let present(index) = self.field(fields, "kind") { try self.string(index, "'kind'") }
            else { from_text("executable") }
        let library = kind.as_text() == "library"
        if !library && kind.as_text() != "executable" { throw DataError(span, from_text("entry kind must be 'library' or 'executable'")) }
        let source = if let present(index) = path { try self.string(index, "an entry path") } else { from_text("src/main.mt") }
        if source.is_empty() || source.as_text().find_byte(0u8).is_present() {
            throw DataError(span, from_text("an entry must be a nonempty path without NUL bytes"))
        }
        var emits = List<String>()
        if let present(index) = self.field(fields, "emit") {
            let array = self.nodes[index].kind.is(Kind.Array)
            var i = if array { index + 1 } else { index }
            let end = if array { self.nodes[index].next } else { index + 1 }
            if i == end { throw DataError(self.nodes[index].span, from_text("'emit' must not be empty")) }
            var seen = Set<String>()
            while i < end {
                let emit = try self.string(i, "an emit format")
                let text = emit.as_text()
                if text != "object" && text != "llvm" && text != "ir" &&
                    !(library && (text == "static" || text == "shared" || text == "package")) &&
                    !(!library && text == "executable") {
                    let target_kind = kind.as_text()
                    throw DataError(self.nodes[i].span, format(f"emit format '{text}' is incompatible with '{target_kind}'"))
                }
                if !seen.insert(from_text(text)) { throw DataError(self.nodes[i].span, format(f"duplicate emit format '{text}'")) }
                emits.push(take emit)
                i = self.nodes[i].next
            }
        } else { emits.push(if library { from_text("static") } else { from_text("executable") }) }
        Target(from_text(name), take source, library, take emits, span)
    }

    fn targets(default_entry: bool): List<Target> throws DataError {
        var result = List<Target>()
        let map = self.field(0, "entry").or(0usize)
        if map != 0 && self.nodes[map].kind.is(Kind.Object) {
            if self.field(0, "kind").is_present() || self.field(0, "emit").is_present() {
                throw DataError(self.nodes[map].span, from_text("an entry map declares 'kind' and 'emit' per entry"))
            }
            if self.field(map, "main").is_none() { throw DataError(self.nodes[map].span, from_text("an entry map must define 'main'")) }
            var i = map + 1
            var library = false
            while i < self.nodes[map].next {
                let node = read self.nodes[i]
                let name = node.key.as_text()
                if node.kind.is(Kind.Object) {
                    var field = i + 1
                    while field < node.next {
                        let child = read self.nodes[field]
                        let key = child.key.as_text()
                        if key != "kind" && key != "path" && key != "emit" { throw DataError(child.key_span, format(f"unknown key '{key}' in an entry")) }
                        field = child.next
                    }
                    let path = self.field(i, "path")
                    if name != "main" && path.is_none() { throw DataError(node.span, from_text("a named entry requires 'path'")) }
                    let target = try self.target_name(name, path, i, node.span)
                    if library && target.library { throw DataError(node.span, from_text("a package has at most one library entry")) }
                    library = library || target.library
                    result.push(take target)
                } else {
                    result.push(try self.target_name(name, present(i), 0, node.span))
                }
                i = node.next
            }
        } else if map != 0 || default_entry || self.field(0, "kind").is_present() || self.field(0, "emit").is_present() {
            let path = if map == 0 { none } else { present(map) }
            result.push(try self.target_name("main", path, 0, self.nodes[map].span))
        }
        result
    }

    fn requirements(index: usize, read candidate: version.Version): List<String> throws DataError {
        var result = List<String>()
        let array = self.nodes[index].kind.is(Kind.Array)
        var i = if array { index + 1 } else { index }
        let end = if array { self.nodes[index].next } else { index + 1 }
        if i == end { throw DataError(self.nodes[index].span, from_text("a version requirement list must not be empty")) }
        while i < end {
            let item = try self.string(i, "a version requirement")
            let text = item.as_text()
            if version.matches(text, candidate).is_none() { throw DataError(self.nodes[i].span, format(f"invalid version requirement '{text}'")) }
            result.push(take item)
            i = self.nodes[i].next
        }
        result
    }

    fn dependencies(read section: Text, read owner: Text, read candidate: version.Version): List<Dependency> throws DataError {
        var result = List<Dependency>()
        let present(table) = self.field(0, section) else { return result }
        if !self.nodes[table].kind.is(Kind.Object) {
            throw DataError(self.nodes[table].span, format(f"[{section}] must be a table"))
        }
        let normalized_owner = module_name(owner)
        var aliases = Set<String>()
        var i = table + 1
        while i < self.nodes[table].next {
            let node = read self.nodes[i]
            let name = node.key.as_text()
            let mount = module_name(name)
            if !valid_name(name) { throw DataError(node.key_span, format(f"invalid package name '{name}' (expected [a-z][a-z0-9_-]*)")) }
            if mount.as_text() == normalized_owner.as_text() {
                throw DataError(node.key_span, format(f"dependency '{name}' has the name of its own package; a package name and its dependency names share one namespace"))
            }
            if !aliases.insert(take mount) { throw DataError(node.key_span, format(f"dependency '{name}' collides with another module root")) }
            var requirements = List<String>()
            var features = List<String>()
            var optional = false
            var default_features = true
            var git: GitDependency? = none
            let path: String? = if node.kind.is(Kind.String) && (node.text.as_text().starts_with("./") ||
                node.text.as_text().starts_with("../") || path_from_text(node.text.as_text()).is_absolute()) {
                present(from_text(node.text.as_text()))
            } else if node.kind.is(Kind.Object) {
                var f = i + 1
                var selector = from_text("HEAD")
                var selected = false
                while f < node.next {
                    let field = read self.nodes[f]
                    let key = field.key.as_text()
                    if key == "version" { requirements = try self.requirements(f, candidate) }
                    else if key == "features" {
                        if !field.kind.is(Kind.Array) { throw DataError(field.span, from_text("'features' must be an array of strings")) }
                        var member = f + 1
                        while member < field.next {
                            features.push(try self.string(member, "a feature name"))
                            member = self.nodes[member].next
                        }
                    } else if key == "optional" || key == "default_features" {
                        if !field.kind.is(Kind.Boolean) { throw DataError(field.span, format(f"'{key}' must be a boolean")) }
                        let value = field.text.as_text() == "true"
                        if key == "optional" { optional = value } else { default_features = value }
                    } else if key == "rev" || key == "tag" || key == "branch" {
                        if selected { throw DataError(node.key_span, from_text("a git dependency may specify only one of 'rev', 'tag' or 'branch'")) }
                        let value = try self.string(f, key)
                        let revision = value.as_text()
                        if revision.find_byte(0u8).is_present() { throw DataError(field.span, from_text("git selector contains a NUL byte")) }
                        selector = format(f"{key}={revision}")
                        selected = true
                    } else if key == "git" {
                        if !field.kind.is(Kind.String) { throw DataError(field.span, from_text("'git' must be a string")) }
                    } else if key != "path" { throw DataError(field.key_span, format(f"unknown key '{key}' in a dependency")) }
                    f = field.next
                }
                if let present(index) = self.field(i, "git") {
                    let url = try self.string(index, "'git'")
                    if url.is_empty() || url.as_text().find_byte(0u8).is_present() {
                        throw DataError(self.nodes[index].span, from_text("'git' must be nonempty and contain no NUL bytes"))
                    }
                    git = present(GitDependency(take url, take selector))
                } else if selected { throw DataError(node.key_span, from_text("'rev', 'tag' and 'branch' require 'git'")) }
                if let present(p) = self.field(i, "path") {
                    if git.is_present() { throw DataError(node.key_span, from_text("a dependency cannot specify both 'path' and 'git'")) }
                    present(try self.string(p, "'path'"))
                } else {
                    if requirements.is_empty() && git.is_none() { throw DataError(node.key_span, format(f"dependency '{name}' needs a 'path' or a 'version' requirement")) }
                    none
                }
            } else {
                requirements = try self.requirements(i, candidate)
                none
            }
            if let present(location) = path {
                if location.as_text().find_byte(0u8).is_present() {
                    throw DataError(node.span, from_text("dependency path contains a NUL byte"))
                }
            }
            result.push(Dependency(from_text(name), take path, take git, take requirements, node.key_span, take features, default_features, optional))
            i = node.next
        }
        result
    }

    fn registry(): String? throws DataError {
        let present(table) = self.field(0, "registry") else { return none }
        let node = read self.nodes[table]
        if !node.kind.is(Kind.Object) {
            throw DataError(node.span, from_text("[registry] must be a table with 'path' or 'url'"))
        }
        let path = self.field(table, "path")
        let url = self.field(table, "url")
        if path.is_present() && url.is_present() {
            throw DataError(node.span, from_text("[registry] cannot specify both 'path' and 'url'"))
        }
        let chosen = if path.is_present() { path } else { url }
        if node.next != table + 1 && (chosen.is_none() || node.next != table + 2) {
            throw DataError(node.span, from_text("[registry] must be a table with 'path' or 'url'"))
        }
        if let present(index) = chosen {
            let field_label = if path.is_present() { "'path'" } else { "'url'" }
            let value = try self.string(index, field_label)
            let text = value.as_text()
            if text.find_byte(0u8).is_present() {
                let kind = if path.is_present() { "path" } else { "url" }
                throw DataError(self.nodes[index].span, format(f"registry {kind} contains a NUL byte"))
            }
            if url.is_present() && !text.starts_with("https://") && !text.starts_with("http://") && !text.starts_with("git+") {
                throw DataError(self.nodes[index].span, from_text("registry 'url' must use http://, https://, or git+"))
            }
            return present(take value)
        }
        none
    }

    fn build_script(): Program? throws DataError {
        let present(table) = self.field(0, "build") else { return none }
        let node = read self.nodes[table]
        if !node.kind.is(Kind.Object) {
            throw DataError(node.span, from_text("[build] must be a table with 'script'"))
        }
        let script = self.field(table, "script")
        if node.next != table + 1 && (script.is_none() || node.next != table + 2) {
            throw DataError(node.span, from_text("[build] must be a table with 'script'"))
        }
        if let present(index) = script {
            return present(Program(try self.string(index, "'script'"), self.nodes[index].span))
        }
        none
    }

    fn macros(): List<MacroDecl> throws DataError {
        var declarations = List<MacroDecl>()
        let present(table) = self.field(0, "macros") else { return declarations }
        if !self.nodes[table].kind.is(Kind.Object) {
            throw DataError(self.nodes[table].span, from_text("[macros] must be a table of macros"))
        }
        var index = table + 1
        while index < self.nodes[table].next {
            let node = read self.nodes[index]
            let name = node.key.as_text()
            if !valid_name(name) || name.find_byte(b'-').is_present() {
                throw DataError(node.key_span, format(f"invalid macro name '{name}' (expected [a-z][a-z0-9_]*)"))
            }
            if !node.kind.is(Kind.Object) {
                throw DataError(node.span, from_text("a macro must be a table with 'source' and 'api'"))
            }
            let present(source) = self.field(index, "source") else {
                throw DataError(node.key_span, format(f"macro '{name}' needs 'source' and 'api'"))
            }
            let present(api) = self.field(index, "api") else {
                throw DataError(node.key_span, format(f"macro '{name}' needs 'source' and 'api'"))
            }
            var field = index + 1
            while field < node.next {
                if field != source && field != api {
                    let unknown = self.nodes[field].key.as_text()
                    throw DataError(self.nodes[field].key_span, format(f"unknown key '{unknown}' in a macro"))
                }
                field = self.nodes[field].next
            }
            let major = read self.nodes[api]
            if !major.kind.is(Kind.Integer) { throw DataError(major.span, from_text("'api' must be an integer major version")) }
            let spelling = major.text.as_text()
            if spelling != "1" {
                throw DataError(major.span, format(f"unsupported macro API major version {spelling} (supported: 1)"))
            }
            let path = try self.string(source, "'source'")
            if !path.is_empty() { declarations.push(MacroDecl(from_text(name), Program(take path, node.key_span))) }
            index = node.next
        }
        declarations
    }
}

fn feature_actions(read data: Data, read dependencies: List<Dependency>,
        read build_dependencies: List<Dependency>): (Map<String, List<FeatureAction>>, Map<String, List<usize>>) throws DataError {
    let table = data.field(0, "features").or(0usize)
    var declared = Set<String>()
    var suppressed = Set<String>()
    if table != 0 {
        if !data.nodes[table].kind.is(Kind.Object) {
            throw DataError(data.nodes[table].span, from_text("[features] must be a table"))
        }
        var feature = table + 1
        while feature < data.nodes[table].next {
            let node = read data.nodes[feature]
            let name = node.key.as_text()
            if !node.kind.is(Kind.Array) {
                throw DataError(node.span, format(f"feature '{name}' must list its enabled items"))
            }
            let _ = declared.insert(from_text(name))
            var member = feature + 1
            while member < node.next {
                let item = read data.nodes[member]
                if !item.kind.is(Kind.String) { throw DataError(item.span, from_text("a feature item must be a string")) }
                if let present(name) = item.text.as_text().strip_prefix("dep:") {
                    let _ = suppressed.insert(from_text(name))
                }
                member = item.next
            }
            feature = node.next
        }
    }
    var normal_indices = Map<String, usize>()
    var build_indices = Map<String, usize>()
    var implicit = Map<String, List<usize>>()
    let normal = dependencies.len()
    var i = 0usize
    while i < normal {
        let index = i
        i += 1
        let dep = read dependencies[index]
        let name = dep.name.as_text()
        if dep.optional && !suppressed.contains(name) {
            if !implicit.contains_key(name) { let _ = implicit.insert(from_text(name), List<usize>()) }
            let present(slots) = implicit.get_mut(name) else { panic("missing implicit feature list") }
            let idx = index
            slots.push(idx)
        }
        let _ = normal_indices.insert(from_text(name), index)
    }
    var j = 0usize
    while j < build_dependencies.len() {
        let slot = normal + j
        let dep = read build_dependencies[j]
        j += 1
        let name = dep.name.as_text()
        if dep.optional && !suppressed.contains(name) {
            if !implicit.contains_key(name) { let _ = implicit.insert(from_text(name), List<usize>()) }
            let present(slots) = implicit.get_mut(name) else { panic("missing implicit feature list") }
            let idx = slot
            slots.push(idx)
        }
        let _ = build_indices.insert(from_text(name), slot)
    }
    var actions = Map<String, List<FeatureAction>>()
    if table == 0 { return (take actions, take implicit) }
    var feature = table + 1
    while feature < data.nodes[table].next {
        let node = read data.nodes[feature]
        let name = node.key.as_text()
        var enables = List<FeatureAction>()
        var member = feature + 1
        while member < node.next {
            let item = read data.nodes[member]
            let text = item.text.as_text()
            if let present(target) = text.strip_prefix("dep:") {
                var has_optional = false
                if let present(dep) = normal_indices.get(target) {
                    if dependencies[*dep].optional {
                        has_optional = true
                        enables.push(FeatureAction.Activate(*dep))
                    }
                }
                if let present(dep) = build_indices.get(target) {
                    if build_dependencies[*dep - normal].optional {
                        has_optional = true
                        enables.push(FeatureAction.Activate(*dep))
                    }
                }
                if !has_optional {
                    throw DataError(node.key_span, format(f"feature '{name}': '{text}' must name an optional dependency"))
                }
            // Cut by index: the native compiler does not yet lower `split_once`.
            } else if let present(slash) = text.find_byte(b'/') {
                let target = text.split_at(slash).0
                let requested = text.split_at(slash + 1usize).1
                var found = false
                if let present(dep) = normal_indices.get(target) {
                    found = true
                    enables.push(FeatureAction.Forward(*dep, from_text(requested)))
                }
                if let present(dep) = build_indices.get(target) {
                    found = true
                    enables.push(FeatureAction.Forward(*dep, from_text(requested)))
                }
                if !found {
                    throw DataError(node.key_span, format(f"feature '{name}': '{text}' names no dependency"))
                }
            } else {
                if text == name {
                    throw DataError(node.key_span, format(f"feature '{name}': a feature cannot enable itself"))
                }
                if !declared.contains(text) && !implicit.contains_key(text) {
                    throw DataError(node.key_span, format(f"feature '{name}': '{text}' is not a feature of this package"))
                }
                enables.push(FeatureAction.Local(from_text(text)))
            }
            member = item.next
        }
        let _ = actions.insert(from_text(name), take enables)
        feature = node.next
    }
    (take actions, take implicit)
}

pub fn decode(read data: Data, default_entry: bool): Manifest throws DataError {
    let root = read data.nodes[0]
    if !root.kind.is(Kind.Object) { throw DataError(root.span, from_text("package.mettle must contain an object")) }
    var i = 1usize
    while i < root.next {
        let node = read data.nodes[i]
        let key = node.key.as_text()
        if key != "name" && key != "version" && key != "mettle-version" && key != "description" && key != "kind" && key != "entry" &&
            key != "emit" && key != "dependencies" && key != "dev-dependencies" && key != "registry" && key != "features" &&
            key != "build-dependencies" && key != "build" && key != "macros" {
            throw DataError(node.key_span, format(f"unknown key '{key}' in package.mettle"))
        }
        i = node.next
    }
    let name_index = try data.required(0, "name")
    let name = try data.string(name_index, "'name'")
    let package_name = name.as_text()
    let span = data.nodes[name_index].span
    if !valid_name(package_name) { throw DataError(span, format(f"invalid package name '{package_name}' (expected [a-z][a-z0-9_-]*)")) }
    if package_name == "core" || package_name == "alloc" || package_name == "std" || package_name == "package" || package_name == "self" || package_name == "super" {
        throw DataError(span, format(f"package name '{package_name}' collides with a reserved module root"))
    }
    let index = try data.required(0, "version")
    let version_text = try data.string(index, "'version'")
    let text = version_text.as_text()
    let present(parsed) = version.parse(text) else { throw DataError(data.nodes[index].span, format(f"invalid SemVer version '{text}'")) }
    let minimum = if let present(index) = data.field(0, "mettle-version") {
        let value = try data.string(index, "'mettle-version'")
        let location = data.nodes[index].span
        let present(required) = version.parse(value.as_text()) else {
            throw DataError(location, from_text("'mettle-version' must be a minimum compiler version in MAJOR.MINOR.PATCH form"))
        }
        present(MinimumVersion(take required, take value, location))
    } else { none }
    let targets = try data.targets(default_entry)
    let dependencies = try data.dependencies("dependencies", package_name, parsed)
    let dev_dependencies = try data.dependencies("dev-dependencies", package_name, parsed)
    for dependency in dev_dependencies.as_slice() {
        if dependency.optional { throw DataError(dependency.span, from_text("development dependencies cannot be optional")) }
    }
    let build_dependencies = try data.dependencies("build-dependencies", package_name, parsed)
    let (features, implicit) = try feature_actions(data, dependencies, build_dependencies)
    Manifest(take name, take version_text, take parsed, take minimum, span, take targets, take dependencies, take dev_dependencies,
        take build_dependencies, try data.build_script(), try data.macros(), take features, take implicit, try data.registry())
}
