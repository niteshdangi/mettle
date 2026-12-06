#pragma once

#include "diagnostics/diagnostics.h"
#include "expansion/expand.h"
#include "expansion/macros.h"
#include "expansion/procedural.h"
#include "resolution/resolve.h"
#include "source/source.h"
#include "syntax/ast.h"
#include <functional>
#include <map>
#include <optional>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace mettle::resolution {
// Providers own I/O and return a canonical path as Source::path. In-memory
// callers supply a source catalog; this component never opens a file.
using SourceProvider =
    std::function<std::optional<Source>(const std::string &path)>;
using BuiltinMethodIndex = std::map<std::string, std::vector<std::string>>;
BuiltinMethodIndex discoverBuiltinMethods(const std::string &directory,
                                          const SourceProvider &provider);
// Native libraries (`core`, `alloc`, `std`) live at DIRECTORY/NAME/module.mt
// and are read through the same provider as program sources. A library root is
// mounted as a root module only when the loaded sources reference it and the
// program does not declare a root module of that name (user roots shadow the
// library). An empty directory disables library mounting.
struct Library {
  std::string directory;
  // `alloc` stays available (it only needs a provided allocator); `std` does
  // not.
  bool freestanding = false;
  // Dependency packages: each library source is mounted as the public root
  // module `name` before library references are scanned, and is treated as
  // user code (it may name the library roots and the prelude).
  struct Package {
    // Package display name and its library source.
    std::string name, source;
    // Unique package-instance module root and its direct dependency aliases.
    std::string module;
    std::vector<std::pair<std::string, std::string>> dependencies;
    // Features the package resolution enabled for this package.
    std::set<std::string> features;
    std::string instanceIdentity;
  };
  std::vector<Package> packages;
  // Dependency aliases visible from the selected root package.
  std::vector<std::pair<std::string, std::string>> packageDependencies;
  // Target facts and the root source's features that `@cfg` predicates test;
  // a dependency package tests its own features, the standard libraries none.
  expansion::Configuration configuration{};
  // Test/benchmark builds: the selected package's `@test` (or `@bench`)
  // functions are collected into `Module::tests`, the root `main` is dropped
  // and a synthesized harness entry is loaded beside it.
  enum class Harness { None, Test, Bench } harness = Harness::None;
  std::string unitTestDirectory;
  // Host-program macros that every loaded source may invoke; null for none.
  // The host must outlive the load.
  const expansion::Procedures *procedures = nullptr;
  std::string rootIdentity;
  struct CompiledModule {
    std::string root;
    std::function<std::optional<Module>()> declarations;
    // Cache-only header probe; a miss must not prepare or check the library.
    std::function<std::optional<Module>()> declarationIndex{};
    std::vector<std::string> replaces{};
    std::function<bool()> available{};
  };
  std::vector<CompiledModule> compiled;
  std::function<std::optional<BuiltinMethodIndex>()> builtinMethodIndex;
  expansion::MacroModuleProvider compiledMacros;
  SourcePackages compiledSourcePackages;
  std::map<SourceId, std::vector<std::string>> compiledSourceModules;
  expansion::SourceAllocator allocateSource;
  std::function<bool(const expansion::MacroLibrary &)> macroExports;
  expansion::MacroSourceIdentity identifyMacroSource;
  expansion::MacroEnvironmentProvider macroEnvironment;
  std::function<void(const Source &)> included;
};
// An original source file and its external-module path. The driver uses these
// inputs to discover and overlay doctests without changing package files.
struct SourceModule {
  Source source;
  std::vector<std::string> path;
  // Empty for the root and native library sources; otherwise the resolved
  // package-instance module identity that owns this source.
  std::string packageIdentity;
};
std::optional<Module> load(Source root, const SourceProvider &provider,
                           Diagnostics &diagnostics,
                           const Library &library = {},
                           std::vector<SourceModule> *sourceModules = nullptr,
                           std::vector<SourceModule> *allSources = nullptr,
                           SourcePackages *sourcePackages = nullptr);
std::optional<Module> load(const std::vector<Source> &sources,
                           Diagnostics &diagnostics,
                           const Library &library = {},
                           SourcePackages *sourcePackages = nullptr);
} // namespace mettle::resolution
