#include "driver/options.h"
#include "backend/llvm/object.h"
#include "lint/lint.h"
#include <algorithm>
#include <charconv>
#include <cstdlib>
#include <iostream>
#include <system_error>

namespace nylon::driver {
Options::Options()
    : target(backend::defaultTargetTriple()), cc(NYLON_CXX_PATH),
      sysroot(NYLON_SYSROOT_PATH), libraryDirectory(NYLON_LIBRARY_PATH) {}
void usage() {
  std::cout << R"(Usage: nylon <command> [options]

  nylon --explain CODE        Explain a diagnostic, e.g. N0001
  nylon check [INPUT]         Check a file or package
  nylon build [INPUT] [-o FILE]  Compile a file or package
  nylon run [INPUT] [-- ARGS...]  Build and run a program
  nylon test [INPUT] [--doc]  Run tests and documentation examples
  nylon bench [INPUT]         Run benchmarks
  nylon fmt FILE... [--check]  Format files or check formatting
  nylon lint [INPUT]          Report lint diagnostics
  nylon doc [PATH...] [-o DIR]  Generate API documentation
  nylon clean [DIR] [--dry-run]  Remove package outputs

INPUT defaults to the current package. Use --cache-dir DIR with clean
to explicitly clear a cache. Use --version to print the compiler version.
Use --entryless (or --no-entry) with standalone check or non-executable build
to suppress entry selection.
)";
}
std::optional<Options> options(int argc, char **argv) {
  if (argc < 2)
    return std::nullopt;
  Options result;
  if (const char *limit = std::getenv("NYLON_CACHE_LIMIT_KIB")) {
    std::string_view value(limit);
    auto parsed = std::from_chars(value.data(), value.data() + value.size(),
                                  result.cacheLimitKib);
    if (value.empty() || value.size() >= 10 || parsed.ec != std::errc{} ||
        parsed.ptr != value.data() + value.size()) {
      std::cerr << "nylon: NYLON_CACHE_LIMIT_KIB must be a non-negative "
                   "integer of at most 9 digits\n";
      return std::nullopt;
    }
  }
  result.command = argv[1];
  if (result.command != "build" && result.command != "check" &&
      result.command != "tokens" && result.command != "syntax" &&
      result.command != "clean" && result.command != "fmt" &&
      result.command != "run" && result.command != "test" &&
      result.command != "bench" && result.command != "doc" &&
      result.command != "lint")
    return std::nullopt;
  bool selection = result.command == "test" || result.command == "bench";
  bool profileGiven = false;
  for (int i = 2; i < argc; ++i) {
    std::string arg = argv[i];
    if (arg == "--" && result.command == "run") {
      result.programArguments.assign(argv + i + 1, argv + argc);
      break;
    }
    if (selection && (arg == "--exact" || arg == "--include-ignored" ||
                      arg == "--ignored")) {
      result.exact |= arg == "--exact";
      result.includeIgnored |= arg == "--include-ignored";
      result.onlyIgnored |= arg == "--ignored";
      continue;
    }
    if ((selection || result.command == "lint") && arg == "--format") {
      if (++i == argc)
        return std::nullopt;
      result.format = argv[i];
      if (result.format != "human" && result.format != "json")
        return std::nullopt;
      continue;
    }
    if (result.command == "test" && arg == "--timeout") {
      if (++i == argc)
        return std::nullopt;
      std::string value = argv[i];
      unsigned seconds = 0;
      auto parsed =
          std::from_chars(value.data(), value.data() + value.size(), seconds);
      if (value.empty() || parsed.ec != std::errc{} ||
          parsed.ptr != value.data() + value.size() || seconds == 0)
        return std::nullopt;
      result.timeoutSeconds = seconds;
      continue;
    }
    if (selection && arg == "--jobs") {
      if (++i == argc)
        return std::nullopt;
      std::string value = argv[i];
      if (value.empty() || value.size() > 4 ||
          value.find_first_not_of("0123456789") != std::string::npos ||
          std::stoul(value) == 0)
        return std::nullopt;
      result.jobs = static_cast<unsigned>(std::stoul(value));
      continue;
    }
    if (result.command == "test" && arg == "--doc") {
      result.docOnly = true;
      continue;
    }
    if (result.command == "doc" && arg == "--private") {
      result.documentPrivate = true;
      continue;
    }
    if (arg == "--prepare-shipped-library") {
      result.prepareShippedLibrary = true;
      result.standalone = true;
      continue;
    }
    if (arg == "--freestanding") {
      result.freestanding = true;
      continue;
    }
    if (arg == "--check") {
      result.check = true;
      continue;
    }
    if (arg == "-g") {
      result.debugInfo = true;
      continue;
    }
    if (arg == "--standalone" &&
        (result.command == "check" || result.command == "build")) {
      result.standalone = true;
      continue;
    }
    if (arg == "--entryless" || arg == "--no-entry") {
      if (result.entryless || (result.command != "check" &&
                               result.command != "build"))
        return std::nullopt;
      result.entryless = true;
      continue;
    }
    if (arg == "--no-cache" || arg == "--explain" || arg == "--dry-run") {
      result.noCache |= arg == "--no-cache";
      result.explain |= arg == "--explain";
      result.dryRun |= arg == "--dry-run";
      continue;
    }
    if (arg == "--no-default-features" || arg == "--locked" ||
        arg == "--offline" || arg == "--frozen") {
      result.packageOptions = true;
      result.defaultFeatures &= arg != "--no-default-features";
      result.locked |= arg == "--locked" || arg == "--frozen";
      result.offline |= arg == "--offline" || arg == "--frozen";
      continue;
    }
    if (!arg.empty() && arg[0] == '-') {
      if (++i == argc)
        return std::nullopt;
      std::string value = argv[i];
      if (result.command == "lint" &&
          (arg == "--allow" || arg == "--warn" || arg == "--deny")) {
        if (value != "warnings" && !lint::known(value))
          return std::nullopt;
        result.lintLevels.emplace_back(arg.substr(2), value);
      } else if (arg == "-o")
        result.output = value;
      else if (arg == "--emit") {
        result.emit = value;
        result.emitExplicit = true;
      } else if (arg == "--profile") {
        result.profile = value;
        profileGiven = true;
      } else if (arg == "--target")
        result.target = value;
      else if (arg == "--cc")
        result.cc = value;
      else if (arg == "--library-dir") {
        result.libraryDirectory = value;
        result.editableLibrary = true;
      } else if (arg == "--sanitize") {
        for (std::size_t begin = 0; begin <= value.size();) {
          auto end = std::min(value.find(',', begin), value.size());
          if (end == begin) {
            result.sanitizerError = "--sanitize requires a non-empty list";
            break;
          }
          auto sanitizer = value.substr(begin, end - begin);
          if (sanitizer != "address" && sanitizer != "undefined" &&
              sanitizer != "thread")
            result.sanitizerError = "unknown sanitizer '" + sanitizer + "'";
          else if (!result.sanitizers.insert(sanitizer).second)
            result.sanitizerError = "duplicate sanitizer '" + sanitizer + "'";
          begin = end + 1;
        }
      } else if (arg == "--sysroot")
        result.sysroot = value;
      else if (arg == "--cache-dir")
        result.cacheDir = value;
      else if ((arg == "--cache-limit-kib" || arg == "--cache-max-age-days") &&
               !value.empty() && value.size() < 10 &&
               value.find_first_not_of("0123456789") == std::string::npos)
        (arg == "--cache-limit-kib" ? result.cacheLimitKib
                                    : result.cacheMaxAgeDays) =
            std::stoull(value);
      else if (arg == "--entry" || arg == "--registry") {
        result.packageOptions = true;
        if (arg == "--entry")
          result.entry = value;
        else
          result.registries.push_back(value);
      } else if (arg == "--features")
        for (std::size_t begin = 0; begin <= value.size();) {
          auto end = std::min(value.find(',', begin), value.size());
          if (end > begin)
            result.features.push_back(value.substr(begin, end - begin));
          begin = end + 1;
        }
      else if (arg == "--overflow-checks" && (value == "on" || value == "off"))
        result.checks = value == "on";
      else
        return std::nullopt;
    } else if (result.input.empty())
      result.input = arg;
    else if (result.command == "fmt" || result.command == "doc")
      result.moreInputs.push_back(arg);
    else if (selection)
      result.filters.push_back(arg);
    else
      return std::nullopt;
  }
  if (result.input.empty() && (result.command == "doc" || result.command == "build" ||
      result.command == "check" || result.command == "run" || result.command == "lint" || selection))
    result.input = ".";
  if (result.command == "bench" && !profileGiven)
    result.profile = "release";
  if ((result.input.empty() && result.command != "clean") ||
      (result.check && result.command != "fmt") ||

      ((result.command == "run" || selection) &&
       (!result.output.empty() || result.emit != "executable" ||
        result.freestanding)) ||
      (result.includeIgnored && result.onlyIgnored) ||
      (result.profile != "debug" && result.profile != "release") ||
      (result.emit != "executable" && result.emit != "object" &&
       result.emit != "static" && result.emit != "shared" &&
       result.emit != "package" && result.emit != "llvm" &&
       result.emit != "ir"))
    return std::nullopt;
  return result;
}
} // namespace nylon::driver
