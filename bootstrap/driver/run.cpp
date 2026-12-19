#include "diagnostics/codes.h"
#include "backend/llvm/numeric.h"
#include "driver/build_script.h"
#include "driver/cache.h"
#include "driver/checked_library.h"
#include "driver/document.h"
#include "driver/execute.h"
#include "driver/inspect.h"
#include "driver/options.h"
#include "driver/output.h"
#include "driver/procedural.h"
#include "expansion/macros.h"
#include "lint/lint.h"
#include "packages/manifest.h"
#include "packages/plan.h"
#include "packages/sha256.h"
#include "pipeline/compile.h"
#include "resolution/load.h"
#include "semantics/checked.h"
#include "support/limits.h"
#include "syntax/format.h"
#include "syntax/lexer.h"
#include "syntax/parser.h"
#include "types/target.h"
#include "llvm/ADT/SmallString.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/Program.h"
#include <algorithm>
#include <array>
#include <cerrno>
#include <cstdlib>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <limits>
#include <map>
#include <set>
#include <string_view>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace nylon::driver {
namespace {
bool packageInput(const Options &options) {
  std::error_code error;
  return std::filesystem::is_directory(options.input, error) ||
         std::filesystem::path(options.input).filename() == "nylon.pkg";
}

std::filesystem::path packageSourceStore(const Options &options) {
  namespace fs = std::filesystem;
  fs::path root;
  const char *environment = std::getenv("NYLON_CACHE_DIR");
  if (!options.cacheDir.empty())
    root = options.cacheDir;
  else if (environment && *environment)
    root = environment;
  else if (const char *xdg = std::getenv("XDG_CACHE_HOME"); xdg && *xdg)
    root = fs::path(xdg) / "nylon";
  else if (const char *home = std::getenv("HOME"); home && *home)
    root = fs::path(home) / ".cache" / "nylon";
  return root / "sources" / "git";
}

bool runGit(const std::vector<std::string> &arguments,
            const std::optional<std::string> &stdoutPath,
            std::string &problem) {
  std::vector<llvm::StringRef> refs;
  refs.reserve(arguments.size());
  for (const auto &argument : arguments)
    refs.emplace_back(argument);
  std::optional<llvm::StringRef> redirects[3] = {
      std::nullopt,
      stdoutPath ? std::optional<llvm::StringRef>(*stdoutPath) : std::nullopt,
      std::nullopt};
  auto program = llvm::sys::findProgramByName("git");
  if (!program) {
    problem = "cannot find git on PATH";
    return false;
  }
  std::string message;
  bool notLaunched = false;
  int status = llvm::sys::ExecuteAndWait(
      *program, refs, std::nullopt, redirects, 0, 0, &message, &notLaunched);
  if (!notLaunched && status == 0)
    return true;
  problem = notLaunched ? "cannot start git: " + message
                        : "git exited with status " + std::to_string(status);
  return false;
}

std::optional<std::string> gitOutput(const std::vector<std::string> &arguments,
                                     const std::filesystem::path &store,
                                     std::string &problem,
                                     bool allowEmpty = false) {
  struct TemporaryOutput {
    llvm::SmallString<256> path;
    ~TemporaryOutput() {
      if (!path.empty())
        llvm::sys::fs::remove(path);
    }
  } output;
  auto model = (store / "nylon-git-output-%%%%%%.txt").generic_string();
  if (auto error = llvm::sys::fs::createUniqueFile(model, output.path)) {
    problem = "cannot create git output file: " + error.message();
    return std::nullopt;
  }
  auto path = output.path.str().str();
  if (!runGit(arguments, path, problem))
    return std::nullopt;
  std::ifstream stream(path, std::ios::binary);
  if (!stream) {
    problem = "cannot open git output file";
    return std::nullopt;
  }
  std::string text((std::istreambuf_iterator<char>(stream)),
                   std::istreambuf_iterator<char>());
  if (stream.bad()) {
    problem = "cannot read git output file";
    return std::nullopt;
  }
  while (!text.empty() && (text.back() == '\n' || text.back() == '\r'))
    text.pop_back();
  if (text.empty() && !allowEmpty) {
    problem = "git returned an empty revision";
    return std::nullopt;
  }
  return text;
}

std::optional<packages::GitCheckout>
checkoutGit(const Options &options, const std::string &url,
            const std::string &selector, const std::string &lockedCommit,
            bool offline, std::string &problem) {
  namespace fs = std::filesystem;
  packages::Sha256 hash;
  hash.update(url);
  auto key = hash.finish();
  auto root = packageSourceStore(options);
  auto mirror = root / "mirrors" / key;
  std::error_code error;
  fs::create_directories(mirror.parent_path(), error);
  if (error) {
    problem = "cannot create package source store: " + error.message();
    return std::nullopt;
  }
  if (!fs::exists(mirror)) {
    if (offline) {
      problem = "offline mode has no cached repository";
      return std::nullopt;
    }
    if (!runGit(
            {"git", "clone", "--mirror", "--", url, mirror.generic_string()},
            std::nullopt, problem))
      return std::nullopt;
  } else if (!offline && !runGit({"git", "--git-dir=" + mirror.generic_string(),
                                  "fetch", "--tags", "origin"},
                                 std::nullopt, problem))
    return std::nullopt;

  std::string expression;
  if (offline && !lockedCommit.empty())
    expression = lockedCommit + "^{commit}";
  else if (selector.rfind("rev=", 0) == 0)
    expression = selector.substr(4) + "^{commit}";
  else if (selector.rfind("tag=", 0) == 0)
    expression = "refs/tags/" + selector.substr(4) + "^{commit}";
  else if (selector.rfind("branch=", 0) == 0)
    expression = "refs/heads/" + selector.substr(7) + "^{commit}";
  else
    expression = "HEAD^{commit}";
  auto commit =
      gitOutput({"git", "--git-dir=" + mirror.generic_string(), "rev-parse",
                 "--verify", "--end-of-options", expression},
                root, problem);
  if (!commit)
    return std::nullopt;

  auto checkout = root / "checkouts" / key / *commit;
  if (!fs::exists(checkout)) {
    fs::create_directories(checkout.parent_path(), error);
    if (error) {
      problem = "cannot create git checkout directory: " + error.message();
      return std::nullopt;
    }
    if (!runGit({"git", "clone", "--shared", "--no-checkout", "--",
                 mirror.generic_string(), checkout.generic_string()},
                std::nullopt, problem) ||
        !runGit({"git", "-C", checkout.generic_string(), "checkout", "--detach",
                 *commit},
                std::nullopt, problem))
      return std::nullopt;
  }
  auto head = gitOutput({"git", "-C", checkout.generic_string(), "rev-parse",
                         "--verify", "HEAD^{commit}"},
                        root, problem);
  if (!head || *head != *commit) {
    if (head)
      problem = "cached checkout does not match commit " + *commit;
    return std::nullopt;
  }
  auto status = gitOutput({"git", "-C", checkout.generic_string(), "status",
                           "--porcelain", "--untracked-files=all"},
                          root, problem, true);
  if (!status || !status->empty()) {
    if (status && !status->empty())
      problem = "cached checkout contains modified or untracked files";
    return std::nullopt;
  }
  auto canonical = fs::canonical(checkout, error);
  if (error) {
    problem = "cannot identify git checkout: " + error.message();
    return std::nullopt;
  }
  return packages::GitCheckout{canonical.generic_string(), *commit};
}

namespace fs = std::filesystem;

bool beneath(const fs::path &path, const fs::path &directory) {
  auto relative = path.lexically_relative(directory);
  return !relative.empty() && *relative.begin() != "..";
}

class PackageWorkCopies {
public:
  bool lock(const fs::path &root, std::string &problem) {
    std::error_code error;
    auto directory = root / "build";
    fs::create_directories(directory, error);
    if (error) {
      problem =
          "cannot create package build-lock directory: " + error.message();
      return false;
    }
    auto path = directory / "nylon-package-work.lock";
    guard.descriptor = open(path.c_str(), O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (guard.descriptor < 0 || flock(guard.descriptor, LOCK_EX) != 0) {
      problem = "cannot lock package build work: " +
                std::error_code(errno, std::generic_category()).message();
      return false;
    }
    struct stat opened{}, current{};
    if (fstat(guard.descriptor, &opened) != 0 ||
        stat(path.c_str(), &current) != 0 || opened.st_dev != current.st_dev ||
        opened.st_ino != current.st_ino) {
      problem = "package build-work lock was replaced";
      return false;
    }
    return true;
  }

  bool prepare(const Options &options, packages::Plan &plan,
               std::string &problem) {
    origins = plan.origins;
    for (const auto &mount : plan.mounts)
      inputs.push_back(mount.source);
    for (const auto &mount : plan.hostMounts)
      inputs.push_back(mount.source);
    for (const auto &script : plan.scripts)
      inputs.push_back(script.source);
    for (const auto &macro : plan.macros)
      inputs.push_back(macro.source);
    inputs.push_back(plan.root);
    auto root = origin(plan.rootIdentity);
    if (!root) {
      problem = "missing root package provenance";
      return false;
    }
    try {
      auto directory =
          fs::path(root->directory) / "build" / "nylon" / "package-work";
      for (bool host : {false, true}) {
        std::map<fs::path, std::string> roots;
        std::set<fs::path> outputs;
        packages::Sha256 hash;
        for (const auto &field :
             {std::string("nylon-package-work-1"), plan.fingerprint,
              options.target, options.profile,
              std::string(host ? "host" : "target")}) {
          hash.update(field);
          hash.update(std::string_view("\0", 1));
        }
        for (const auto &package : origins) {
          if (package.host != host)
            continue;
          auto work = fs::path(package.directory) / "build" / "nylon";
          bool tool = false;
          for (const auto &script : plan.scripts)
            if (script.identity == package.identity) {
              tool = true;
              outputs.insert(work / "build-script");
              outputs.insert(work / "build-script.stdout");
              outputs.insert(work / "out");
            }
          for (const auto &macro : plan.macros)
            if (macro.identity == package.identity) {
              tool = true;
              for (const auto &suffix :
                   {"", ".request", ".response", ".stderr"})
                outputs.insert(work / "macros" / (macro.name + suffix));
            }
          if (!tool || (!host && package.gitRoot.empty()))
            continue;
          roots.emplace(package.gitRoot.empty() ? package.directory
                                                : package.gitRoot,
                        package.gitCommit);
          hash.update(package.identity);
          hash.update(std::string_view("\0", 1));
        }
        if (roots.empty())
          continue;
        auto key = hash.finish();
        auto &view = views[key];
        view.host = host;
        view.directory = fs::weakly_canonical(directory / key);
        view.tree = view.directory / "tree";
        view.roots = std::move(roots);
        view.outputs = std::move(outputs);
        view.outputs.insert(directory);
      }
      auto protectedPath = [&](const fs::path &destination) {
        auto path = fs::weakly_canonical(destination);
        return std::any_of(origins.begin(), origins.end(),
                           [&](const auto &package) {
                             return !package.gitRoot.empty() &&
                                    (beneath(path, package.gitRoot) ||
                                     beneath(package.gitRoot, path));
                           });
      };
      bool tools = !plan.scripts.empty() || !plan.macros.empty();
      if (tools && protectedPath(fs::path(root->directory) / "build" /
                                 "nylon-package-work.lock")) {
        problem = "package build lock would overlap immutable Git source";
        return false;
      }
      for (const auto &[key, view] : views)
        if (protectedPath(view.directory)) {
          problem = "package build work would overlap immutable Git source";
          return false;
        }
      if (tools && !lock(root->directory, problem))
        return false;
      if (!views.empty())
        fs::create_directories(directory);
      for (auto &[key, view] : views) {
        bool fresh = !fs::exists(view.directory);
        if (fresh) {
          llvm::SmallString<256> staging;
          if (auto error = llvm::sys::fs::createUniqueDirectory(
                  view.directory.string() + ".staging", staging)) {
            problem = "cannot stage package build copy: " + error.message();
            return false;
          }
          view.pending = staging.str().str();
        }
        auto tree = (fresh ? view.pending : view.directory) / "tree";
        mirror(view.roots.begin()->first.root_path(), tree, view);
        for (const auto &[source, commit] : view.roots) {
          auto destination = tree / source.relative_path();
          copyInputs(source, destination, view, source);
        }
        if (fresh) {
          fs::rename(view.pending, view.directory);
          view.pending.clear();
        }
        view.tree = view.directory / "tree";
        for (const auto &[source, commit] : view.roots) {
          auto destination = view.tree / source.relative_path();
          if (!commit.empty()) {
            auto git = destination / ".git";
            if (!fs::is_directory(fs::symlink_status(git)) ||
                !fs::is_regular_file(fs::symlink_status(git / "config"))) {
              problem = "Git build copy has no private repository metadata";
              return false;
            }
            if (!runGit({"git", "--git-dir=" + git.string(), "config", "--file",
                         (git / "config").string(), "core.worktree",
                         destination.string()},
                        std::nullopt, problem))
              return false;
          }
          rebaseLinks(view.tree / source.relative_path(), view);
        }
      }
      for (auto &mount : plan.mounts)
        mount.source = rebound(mount.identity, mount.source);
      for (auto &mount : plan.hostMounts)
        mount.source = rebound(mount.identity, mount.source);
      for (auto &script : plan.scripts) {
        script.source = rebound(script.identity, script.source);
        script.directory = rebound(script.identity, script.directory);
      }
      for (auto &macro : plan.macros) {
        macro.source = rebound(macro.identity, macro.source);
        macro.directory = rebound(macro.identity, macro.directory);
      }
      plan.root = rebound(plan.rootIdentity, plan.root);
      for (const auto &script : plan.scripts) {
        auto work = fs::path(script.directory) / "build" / "nylon";
        for (const auto &name : {"build-script", "build-script.stdout", "out"})
          if (protectedPath(work / name)) {
            problem = "build-script output would overlap immutable Git source";
            return false;
          }
      }
      for (const auto &macro : plan.macros) {
        auto work = fs::path(macro.directory) / "build" / "nylon" / "macros";
        for (const auto &suffix : {"", ".request", ".response", ".stderr"})
          if (protectedPath(work / (macro.name + suffix))) {
            problem = "macro output would overlap immutable Git source";
            return false;
          }
      }
      return true;
    } catch (const fs::filesystem_error &error) {
      problem = error.what();
      return false;
    }
  }

  bool protects(const Options &options, const Diagnostics &diagnostics) const {
    Diagnostics none;
    for (const auto &package : origins)
      if (!package.gitRoot.empty() &&
          outputOverwritesSource(options, Source{package.gitRoot, ""}, none))
        return true;
    for (const auto &input : inputs)
      if (outputOverwritesSource(options, Source{input, ""}, none))
        return true;
    for (const auto &source : diagnostics.registeredSources())
      for (const auto &[key, view] : views)
        if (beneath(source.path, view.tree)) {
          auto original = fs::path(source.path).root_path() /
                          fs::path(source.path).lexically_relative(view.tree);
          if (outputOverwritesSource(options, Source{original.string(), ""},
                                     none))
            return true;
        }
    return false;
  }

private:
  struct View {
    bool host = false;
    fs::path directory, tree, pending;
    std::map<fs::path, std::string> roots;
    std::set<fs::path> outputs;
    int descriptor = -1;
    View() = default;
    View(const View &) = delete;
    View &operator=(const View &) = delete;
    ~View() {
      std::error_code ignored;
      if (!pending.empty())
        fs::remove_all(pending, ignored);
      if (descriptor >= 0) {
        flock(descriptor, LOCK_UN);
        close(descriptor);
      }
    }
  };
  View guard;
  std::map<std::string, View> views;
  std::vector<packages::Plan::PackageOrigin> origins;
  std::vector<std::string> inputs;

  const packages::Plan::PackageOrigin *
  origin(const std::string &identity) const {
    auto found =
        std::find_if(origins.begin(), origins.end(), [&](const auto &package) {
          return package.identity == identity;
        });
    return found == origins.end() ? nullptr : &*found;
  }

  static fs::path mapped(const fs::path &path, const View &view) {
    if (beneath(path, view.tree))
      return path;
    for (const auto &[source, commit] : view.roots)
      if (beneath(path, source))
        return view.tree / path.relative_path();
    std::error_code error;
    auto canonical = fs::weakly_canonical(path, error);
    if (!error)
      for (const auto &[source, commit] : view.roots)
        if (beneath(canonical, source))
          return view.tree / canonical.relative_path();
    return path;
  }

  std::string rebound(const std::string &identity, const fs::path &path) const {
    auto package = origin(identity);
    if (package)
      for (const auto &[key, view] : views)
        if (view.host == package->host)
          return mapped(path, view).string();
    return path.string();
  }

  static void directoryAt(const fs::path &path) {
    auto status = fs::symlink_status(path);
    if (!fs::is_directory(status)) {
      fs::remove_all(path);
      fs::create_directories(path);
    }
  }

  static void link(const fs::path &source, const fs::path &destination) {
    auto status = fs::symlink_status(destination);
    if (fs::is_symlink(status) && fs::read_symlink(destination) == source)
      return;
    fs::remove_all(destination);
    fs::create_symlink(source, destination);
  }

  static void mirror(const fs::path &source, const fs::path &destination,
                     const View &view) {
    if (view.roots.contains(source))
      return;
    directoryAt(destination);
    for (const auto &entry : fs::directory_iterator(source)) {
      bool branch = std::any_of(
          view.roots.begin(), view.roots.end(),
          [&](const auto &root) { return beneath(root.first, entry.path()); });
      auto child = destination / entry.path().filename();
      if (branch)
        mirror(entry.path(), child, view);
      else {
        auto target = entry.path();
        if (fs::is_symlink(entry.symlink_status())) {
          std::error_code error;
          auto canonical = fs::weakly_canonical(target, error);
          if (!error) {
            auto rebased = mapped(canonical, view);
            if (rebased != canonical)
              target = std::move(rebased);
            if (std::any_of(view.roots.begin(), view.roots.end(),
                            [&](const auto &root) {
                              return beneath(root.first, canonical);
                            }))
              target = view.tree / canonical.relative_path();
          }
        }
        link(target, child);
      }
    }
  }

  static void copyInputs(const fs::path &source, const fs::path &destination,
                         const View &view, const fs::path &root) {
    if (view.outputs.contains(source) ||
        (source != root && view.roots.contains(source)))
      return;
    auto status = fs::symlink_status(source);
    if (fs::is_directory(status)) {
      directoryAt(destination);
      for (const auto &entry : fs::directory_iterator(destination)) {
        auto original = source / entry.path().filename();
        bool retained = std::any_of(
            view.outputs.begin(), view.outputs.end(),
            [&](const auto &output) { return beneath(output, original); });
        if (!retained && !fs::exists(fs::symlink_status(original)))
          fs::remove_all(entry.path());
      }
      for (const auto &entry : fs::directory_iterator(source))
        copyInputs(entry.path(), destination / entry.path().filename(), view,
                   root);
    } else if (fs::is_regular_file(status)) {
      auto copied = fs::symlink_status(destination);
      if (!fs::is_regular_file(copied) ||
          fs::hard_link_count(destination) != 1 ||
          !sameContents(source, destination)) {
        fs::remove_all(destination);
        fs::copy_file(source, destination);
        copied = fs::symlink_status(destination);
      }
      if (copied.permissions() != status.permissions())
        fs::permissions(destination, status.permissions());
    } else {
      link(fs::is_symlink(status) ? fs::read_symlink(source) : source,
           destination);
    }
  }

  static bool sameContents(const fs::path &source,
                           const fs::path &destination) {
    if (fs::file_size(source) != fs::file_size(destination))
      return false;
    std::ifstream original(source, std::ios::binary);
    std::ifstream copied(destination, std::ios::binary);
    std::array<char, 1 << 16> left, right;
    while (original && copied) {
      original.read(left.data(), left.size());
      copied.read(right.data(), right.size());
      if (original.gcount() != copied.gcount() ||
          !std::equal(left.begin(), left.begin() + original.gcount(),
                      right.begin()))
        return false;
    }
    return original.eof() && copied.eof() && !original.bad() && !copied.bad();
  }

  static void rebaseLinks(const fs::path &directory, const View &view) {
    for (fs::recursive_directory_iterator it(directory), end; it != end; ++it) {
      if (it->path().filename() == ".git") {
        it.disable_recursion_pending();
        continue;
      }
      if (!fs::is_symlink(it->symlink_status()))
        continue;
      auto target = fs::read_symlink(it->path());
      if (target.is_absolute())
        link(mapped(target, view), it->path());
    }
  }
};

// Cache deletion always requires an explicit cache directory.
int clean(const Options &options) {
  namespace fs = std::filesystem;
  if (!options.cacheDir.empty()) {
    Options selected = options;
    selected.noCache = false;
    auto store = openStore(selected, false);
    if (!store) {
      std::cerr << "nylon: error[io]: no cache directory (use --cache-dir or "
                   "NYLON_CACHE_DIR) [N2209]\n";
      return 1;
    }
    std::string problem;
    auto removed = store->clear(options.dryRun, problem);
    if (!removed) {
      std::cerr << "nylon: error[io]: " << problem << " [N3148]\n";
      return 1;
    }
    std::cout << "nylon: cache " << store->root().generic_string() << ": "
              << (options.dryRun ? "would remove " : "removed ")
              << removed->entries << " entries, " << removed->blobs << " blobs, "
              << removed->bytes << " bytes\n";
    if (options.input.empty())
      return 0;
  }
  std::string problem;
  {
    fs::path directory(options.input.empty() ? "." : options.input);
    std::error_code error;
    if (directory.filename() == "nylon.pkg")
      directory = directory.has_parent_path() ? directory.parent_path() : fs::path(".");
    if (!fs::is_directory(directory, error)) {
      std::cerr << "nylon: error[io]: expected a package directory [N1460]\n";
      return 1;
    }
    if (fs::is_symlink(fs::symlink_status(directory / "build", error))) {
      std::cerr << "nylon: error[io]: package target is a symlink [N2308]\n";
      return 1;
    }
    auto generated = directory / "build" / "nylon";
    if (fs::is_symlink(fs::symlink_status(generated, error))) {
      std::cerr << "nylon: error[io]: output directory is a symlink [N2283]\n";
      return 1;
    }
    if (!fs::exists(generated, error))
      return error ? 1 : 0;
    PackageWorkCopies workCopies;
    if (!options.dryRun && !workCopies.lock(directory, problem)) {
      std::cerr << "nylon: error[io]: " << problem << " [N3160]\n";
      return 1;
    }
    if (fs::exists(generated, error)) {
      for (fs::directory_iterator it(generated, error), end; !error && it != end; it.increment(error)) {
        auto name = it->path().filename();
        if (it->is_symlink(error) ||
            (name != "bin" && name != "out" && name != "doc" && name != "macros" &&
             name != "package-work" && name != "build-script" && name != "build-script.stdout")) {
          std::cerr << "nylon: error[io]: unexpected output entry: " << name << " [N2735]\n";
          return 1;
        }
      }
      if (error)
        return 1;
      std::cout << "nylon: " << (options.dryRun ? "would remove " : "removed ")
                << generated.generic_string() << '\n';
      if (!options.dryRun)
        fs::remove_all(generated, error);
      if (error) {
        std::cerr << "nylon: error[io]: " << error.message() << " [N3169]\n";
        return 1;
      }
    }
  }
  return 0;
}

std::string lineAt(const std::string &text, std::size_t line) {
  std::size_t begin = 0;
  for (std::size_t index = 1; index < line && begin != std::string::npos;
       ++index) {
    begin = text.find('\n', begin);
    if (begin != std::string::npos)
      ++begin;
  }
  if (begin == std::string::npos || begin >= text.size())
    return "<end of file>";
  auto end = text.find('\n', begin);
  return text.substr(begin, end == std::string::npos ? end : end - begin);
}

// `nylon fmt FILE... [--check]`: rewrites each file in its canonical layout
// (atomically, only when it changes) or, with --check, lists the files that
// would change. A file that cannot be formatted safely is reported and left
// untouched. Exit status: 0 clean, 1 drift or an error.
int formatFiles(const Options &options) {
  namespace fs = std::filesystem;
  std::vector<std::string> inputs{options.input};
  inputs.insert(inputs.end(), options.moreInputs.begin(),
                options.moreInputs.end());
  int status = 0;
  for (const auto &input : inputs) {
    std::ifstream in(input, std::ios::binary);
    std::string text((std::istreambuf_iterator<char>(in)),
                     std::istreambuf_iterator<char>());
    if (!in && !in.eof()) {
      std::cerr << "nylon: error[io]: cannot read " << input << " [N0866]\n";
      status = 1;
      continue;
    }
    Source source{input, text};
    Diagnostics diagnostics;
    auto formatted =
        format(source, diagnostics, [](const Source &input, Diagnostics &sink) {
          SourceId next = input.id + 1;
          return expansion::expandMacros(input, sink, [&] { return next++; });
        });
    if (!formatted) {
      diagnostics.print(source, std::cerr);
      status = 1;
      continue;
    }
    if (*formatted == text)
      continue;
    if (options.check) {
      status = 1;
      auto limit = std::min(text.size(), formatted->size());
      std::size_t at = 0;
      while (at < limit && text[at] == (*formatted)[at])
        ++at;
      // The identical prefix has the same number of lines in both texts.
      auto line =
          1 + static_cast<std::size_t>(std::count(
                  text.begin(), text.begin() + static_cast<std::ptrdiff_t>(at),
                  '\n'));
      std::cout << input << ": would be reformatted (first difference at line "
                << line << ")\n- " << lineAt(text, line) << "\n+ "
                << lineAt(*formatted, line) << '\n';
      continue;
    }
    std::string temporary = input + ".nylon-fmt.XXXXXX";
    int descriptor = mkstemp(temporary.data());
    if (descriptor < 0) {
      std::cerr << "nylon: error[io]: cannot stage " << input << " [N0882]\n";
      status = 1;
      continue;
    }
    std::size_t written = 0;
    while (written < formatted->size()) {
      auto count = ::write(descriptor, formatted->data() + written,
                           formatted->size() - written);
      if (count < 0 && errno == EINTR)
        continue;
      if (count <= 0)
        break;
      written += static_cast<std::size_t>(count);
    }
    std::error_code error;
    auto permissions = fs::status(input, error).permissions();
    bool staged =
        written == formatted->size() && !error &&
        fchmod(descriptor, static_cast<mode_t>(permissions) & 07777) == 0;
    if (close(descriptor) != 0)
      staged = false;
    if (!staged) {
      std::cerr << "nylon: error[io]: cannot write " << input << " [N0894]\n";
      status = 1;
      fs::remove(temporary, error);
      continue;
    }
    fs::rename(temporary, input, error);
    if (error) {
      std::cerr << "nylon: error[io]: cannot replace " << input << ": "
                << error.message() << " [N0871]\n";
      status = 1;
      fs::remove(temporary, error);
      continue;
    }
    std::cout << "nylon: formatted " << input << '\n';
  }
  return status;
}

// Lint levels from the command line; `include` keeps findings out of the
// standard library, dependency packages and generated code.
lint::Configuration
lintConfiguration(const Options &options, const Diagnostics &diagnostics,
                  const std::string &rootPath,
                  const std::vector<resolution::Library::Package> &mounts) {
  namespace fs = std::filesystem;
  lint::Configuration configuration;
  for (const auto &[name, rule] : options.lintLevels) {
    auto level = name == "allow"  ? lint::Level::Allow
                 : name == "warn" ? lint::Level::Warn
                                  : lint::Level::Deny;
    if (rule == "warnings") {
      configuration.defaultLevel = level;
      continue;
    }
    configuration.levels[rule] = level;
  }
  auto canonical = [](const std::string &path) {
    std::error_code error;
    return fs::weakly_canonical(path, error);
  };
  auto inside = [](const fs::path &path, const fs::path &directory) {
    auto relative = path.lexically_relative(directory);
    return !relative.empty() && *relative.begin() != "..";
  };
  auto root = canonical(rootPath);
  std::vector<fs::path> external{canonical(options.libraryDirectory)};
  for (const auto &mount : mounts)
    external.push_back(canonical(mount.source).parent_path());
  configuration.include = [&diagnostics, root, external, inside,
                           canonical](Span span) {
    if (span.source == 0)
      return true;
    if (diagnostics.isGenerated(span.source))
      return false;
    for (const auto &source : diagnostics.registeredSources()) {
      if (source.id != span.source)
        continue;
      auto path = canonical(source.path);
      return std::none_of(
          external.begin(), external.end(), [&](const fs::path &directory) {
            return !directory.empty() && !inside(root, directory) &&
                   inside(path, directory);
          });
    }
    return true;
  };
  return configuration;
}

// Prints the findings with the front end's provenance rules; true when none is
// denied.
std::string jsonString(std::string_view value) {
  static constexpr char hex[] = "0123456789abcdef";
  std::string out = "\"";
  for (unsigned char c : value) {
    if (c == '"' || c == '\\') {
      out += '\\';
      out += static_cast<char>(c);
    } else if (c < 0x20) {
      out += "\\u00";
      out += hex[c >> 4];
      out += hex[c & 15];
    } else {
      out += static_cast<char>(c);
    }
  }
  return out + '"';
}

bool reportFindings(const std::vector<lint::Finding> &findings,
                    Diagnostics &diagnostics, const Source &source, bool json) {
  std::size_t warnings = 0, denied = 0;
  for (const auto &finding : findings) {
    if (json) {
      const Source *owner = &source;
      for (const auto &candidate : diagnostics.registeredSources())
        if (candidate.id == finding.span.source) {
          owner = &candidate;
          break;
        }
      std::cout << "{\"code\":" << jsonString(finding.rule) << ",\"level\":"
                << jsonString(finding.level == lint::Level::Deny ? "deny"
                                                                 : "warn")
                << ",\"span\":{\"file\":" << jsonString(owner->path)
                << ",\"begin\":" << finding.span.begin
                << ",\"end\":" << finding.span.end
                << "},\"message\":" << jsonString(finding.message) << "}\n";
      denied += finding.level == lint::Level::Deny;
      continue;
    }
    if (finding.level == lint::Level::Deny) {
      diagnostics.error(finding.rule, finding.span, finding.message);
      ++denied;
    } else {
      diagnostics.warning(finding.rule, finding.span, finding.message);
      ++warnings;
    }
  }
  if (json)
    return denied == 0;
  diagnostics.print(source, std::cerr);
  if (warnings || denied)
    std::cerr << "nylon: lint: " << warnings << " warning(s), " << denied
              << " denied finding(s)\n";
  return denied == 0;
}
} // namespace

packages::Request packageRequest(const Options &options) {
  packages::Request request;
  request.input = options.input;
  request.target = options.entry;
  request.includeDev = !options.harness.empty();
  request.features = options.features;
  request.defaultFeatures = options.defaultFeatures;
  request.locked = options.locked;
  request.offline = options.offline;
  request.registries = options.registries;
  request.gitCheckout = [&options](const std::string &url,
                                   const std::string &selector,
                                   const std::string &lockedCommit,
                                   bool offline, std::string &problem) {
    return checkoutGit(options, url, selector, lockedCommit, offline, problem);
  };
  return request;
}

int run(const Options &requested) try {
  if (!requested.sanitizerError.empty()) {
    std::cerr << "nylon: error[option]: " << requested.sanitizerError
              << " [" << catalogCode("option", requested.sanitizerError) << "]\n";
    return 2;
  }
  if (!requested.sanitizers.empty() && requested.command != "build" &&
      requested.command != "run" && requested.command != "test") {
    std::cerr << "nylon: error[option]: --sanitize is supported only by "
                 "build, run and test [N0454]\n";
    return 2;
  }
  if (requested.sanitizers.contains("undefined")) {
    std::cerr << "nylon: error[feature]: --sanitize undefined is not "
                 "implemented for emitted nylon IR; nylon already checks "
                 "integer overflow [N0457]\n";
    return 1;
  }
  if (requested.sanitizers.contains("address") &&
      requested.sanitizers.contains("thread")) {
    std::cerr << "nylon: error[feature]: --sanitize address and thread "
                 "cannot be combined [N0450]\n";
    return 1;
  }
  if (!requested.sanitizers.empty() && requested.command == "build" &&
      requested.emit == "ir") {
    std::cerr << "nylon: error[feature]: --sanitize requires LLVM "
                 "instrumentation and cannot be used with --emit ir [N0455]\n";
    return 1;
  }
  if (requested.command == "clean")
    return clean(requested);
  if (requested.command == "fmt")
    return formatFiles(requested);
  if (requested.command == "doc")
    return document(requested);
  if (requested.command == "run" || requested.command == "test" ||
      requested.command == "bench")
    return execute(requested);
  return build(requested, nullptr);
} catch (const metadata::InvalidMetadata &error) {
  std::cerr << "nylon: error[metadata]: " << error.what() << " [N3151]\n";
  return 1;
}

int build(const Options &requested,
          std::vector<Module::TestFunction> *discovered,
          std::vector<resolution::SourceModule> *sourceModules,
          const std::map<std::string, std::string> *sourceOverrides,
          std::set<std::string> *failurePhases) {
  if (failurePhases)
    failurePhases->clear();
  Options options = requested;
  if (options.command == "build" && options.output.empty()) {
    std::error_code error;
    fs::path source(options.input);
    bool package = fs::is_directory(source, error) || source.filename() == "nylon.pkg";
    auto root = fs::is_directory(source, error) ? source : source.parent_path();
    if (root.empty())
      root = ".";
    auto name = package ? fs::canonical(root, error).filename() : source.stem();
    if (error || name.empty() || name == "." || name == "..")
      return 1;
    auto dir = root / "build" / "nylon" / "bin";
    for (const auto &part : {root / "build", dir.parent_path(), dir, dir / name}) {
      if (fs::is_symlink(fs::symlink_status(part, error))) {
        std::cerr << "nylon: error[io]: output path contains a symlink [N2284]\n";
        return 1;
      }
    }
    fs::create_directories(dir, error);
    if (error) {
      std::cerr << "nylon: error[io]: " << error.message() << " [N3149]\n";
      return 1;
    }
    options.output = (dir / name).string();
  }
  std::optional<packages::Store> store;
  PackageWorkCopies workCopies;
  std::string input = options.input;
  std::string unitTestDirectory;
  std::vector<resolution::Library::Package> dependencies;
  std::vector<std::pair<std::string, std::string>> packageDependencies;
  std::vector<packages::Macro> macros;
  std::vector<packages::Mount> hostPackages;
  ScriptResults generated;
  std::set<std::string> rootFeatures =
      options.packageContext ? options.injectedFeatures
                             : std::set<std::string>(options.features.begin(),
                                                     options.features.end());
  if (options.packageContext) {
    dependencies = options.injectedPackages;
    packageDependencies = options.packageDependencies;
  }
  if (options.entryless && packageInput(options)) {
    std::cerr << "nylon: error[package]: --entryless is only supported for "
                 "standalone source files [N0448]\n";
    return 2;
  }
  if (packageInput(options)) {
    if (options.command != "build" && options.command != "check" &&
        options.command != "lint") {
      std::cerr << "nylon: error[package]: only 'check', 'lint' and 'build' "
                   "accept a package [N2254]\n";
      return 2;
    }
    Diagnostics planning;
    auto outcome = packages::plan(packageRequest(options), planning);
    if (!outcome.plan) {
      planning.print(outcome.fallback, std::cerr);
      return 1;
    }
    std::string workProblem;
    if (!workCopies.prepare(options, *outcome.plan, workProblem)) {
      std::cerr << "nylon: error[build]: cannot prepare package work: "
                << workProblem << " [N0858]\n";
      return 1;
    }
    if (options.unitTests) {
      auto directory = fs::path(options.input);
      if (directory.filename() == "nylon.pkg")
        directory = directory.parent_path();
      directory /= "tests";
      directory /= "unit";
      std::error_code error;
      if (fs::exists(directory, error))
        unitTestDirectory = directory.lexically_normal().generic_string();
      else if (error) {
        std::cerr << "nylon: error[io]: cannot inspect "
                  << directory.generic_string() << ": " << error.message()
                  << " [N0843]\n";
        return 1;
      }
    }
    input = outcome.plan->root;
    options.packageInstance = outcome.plan->rootIdentity;
    options.packageName = packages::moduleName(outcome.plan->package);
    options.library =
        outcome.plan->kind == "library" && options.harness.empty();
    if (!options.emitExplicit && options.harness.empty()) {
      options.emits = outcome.plan->emits;
      options.emit = outcome.plan->emits.front();
    }
    if (options.library && options.emit == "executable") {
      std::cerr << "nylon: error[package]: a library entry cannot emit an "
                   "executable [N0559]\n";
      return 1;
    }
    if (!options.library &&
        (options.emit == "static" || options.emit == "shared" ||
         options.emit == "package")) {
      std::cerr << "nylon: error[package]: library emission requires a "
                   "library entry [N2022]\n";
      return 1;
    }
    macros = outcome.plan->macros;
    packageDependencies = outcome.plan->dependencies;
    hostPackages = outcome.plan->hostMounts;
    if (!outcome.plan->scripts.empty()) {
      store = openStore(options);
      if (!runBuildScripts(options, *outcome.plan, store ? &*store : nullptr,
                           generated))
        return 1;
    }
    for (auto &macro : macros) {
      const auto &extra = generated.features[macro.identity];
      macro.features.insert(macro.features.end(), extra.begin(), extra.end());
    }
    for (const auto &mount : outcome.plan->mounts) {
      std::set<std::string> features(mount.features.begin(),
                                     mount.features.end());
      for (const auto &extra : generated.features[mount.identity])
        features.insert(extra);
      resolution::Library::Package dependency;
      dependency.name = mount.name;
      dependency.source = mount.source;
      dependency.module = mount.module;
      dependency.instanceIdentity = mount.identity;
      dependency.dependencies = mount.dependencies;
      dependency.features = std::move(features);
      dependencies.push_back(std::move(dependency));
    }
    for (auto &module : generated.modules)
      dependencies.push_back(std::move(module));
    rootFeatures = {outcome.plan->features.begin(),
                    outcome.plan->features.end()};
    for (const auto &extra : generated.features[outcome.plan->rootIdentity])
      rootFeatures.insert(extra);
    options.extraLibraries = std::move(generated.libraries);
  } else if (options.packageOptions) {
    std::cerr << "nylon: error[package]: --entry, --no-default-features, "
                 "--registry, --locked, --offline and --frozen need a package "
                 "directory or nylon.pkg [N0444]\n";
    return 2;
  }
  auto buffer = llvm::MemoryBuffer::getFile(input);
  if (!buffer) {
    std::cerr << "nylon: error[io]: cannot read " << input << ": "
              << buffer.getError().message() << " [N0866]\n";
    return 1;
  }
  if (!packageInput(options) &&
      (options.emit == "static" || options.emit == "shared" ||
       options.emit == "package"))
    options.library = true;
  if (options.entryless && options.command == "build")
    options.library = true;
  if (options.entryless && options.command == "build" &&
      options.emit == "executable") {
    std::cerr << "nylon: error[package]: --entryless cannot emit an "
                 "executable [N0446]\n";
    return 1;
  }
  auto requestsEmit = [&](const std::string &format) {
    return options.emit == format ||
           std::find(options.emits.begin(), options.emits.end(), format) !=
               options.emits.end();
  };
  if (options.command == "build" && options.freestanding &&
      (requestsEmit("executable") || requestsEmit("shared"))) {
    std::cerr << "nylon: error[feature]: freestanding builds emit static, "
                 "object, LLVM or IR output [N1550]\n";
    return 1;
  }
  if (options.command == "build" &&
      (options.emit == "package" ||
       std::find(options.emits.begin(), options.emits.end(), "package") !=
           options.emits.end())) {
    std::cerr
        << "nylon: error[feature]: compiled nylon package interfaces require "
           "the self-hosted compiler; source dependencies remain supported [N1003]\n";
    return 1;
  }
  std::error_code pathError;
  auto rootPath = std::filesystem::canonical(input, pathError);
  auto sourceText = (*buffer)->getBuffer().str();
  if (!pathError && sourceOverrides)
    if (auto replacement = sourceOverrides->find(rootPath.generic_string());
        replacement != sourceOverrides->end())
      sourceText = replacement->second;
  Source source{pathError ? input : rootPath.generic_string(),
                std::move(sourceText)};
  Diagnostics diagnostics;
  if (options.command == "tokens" || options.command == "syntax") {
    Module tree;
    if (options.command == "tokens")
      tree.tokens = tokenize(source, diagnostics);
    else
      tree = parse(source, diagnostics);
    inspect(tree);
    diagnostics.print(source, std::cerr);
    return diagnostics.empty() ? 0 : 1;
  }
  if (!targetFacts(options.target).initialProfile()) {
    diagnostics.error(
        "feature", {},
        "source compilation supports Darwin ARM64 and Linux x86-64 targets");
    diagnostics.print(source, std::cerr);
    return 1;
  }
  std::error_code libraryPathError;
  auto libraryPath =
      options.libraryDirectory.empty()
          ? fs::path{}
          : fs::weakly_canonical(options.libraryDirectory, libraryPathError);
  BuildInputs inputs(libraryPathError ? fs::path(options.libraryDirectory)
                                      : libraryPath);
  std::optional<ProcedureHost> procedural;
  if (!macros.empty()) {
    inputs.record(source);
    if (!store)
      store = openStore(options);
    procedural.emplace(options, std::move(macros), std::move(hostPackages),
                       std::move(generated), store ? &*store : nullptr, inputs);
    if (!procedural->prepare())
      return 1;
  }
  std::unique_ptr<CheckedLibraries> checkedCore;
  resolution::SourceProvider provider =
      [&](const std::string &path) -> std::optional<Source> {
    std::error_code error;
    bool exists = std::filesystem::exists(path, error);
    if (!exists && !error) {
      inputs.absent(path);
      return std::nullopt;
    }
    auto child = llvm::MemoryBuffer::getFile(path);
    if (!child) {
      diagnostics.error(
          "io", {}, "cannot read " + path + ": " + child.getError().message());
      return std::nullopt;
    }
    auto canonical = std::filesystem::canonical(path, error);
    if (error) {
      diagnostics.error("io", {},
                        "cannot identify " + path + ": " + error.message());
      return std::nullopt;
    }
    if (checkedCore && checkedCore->active() &&
        checkedCore->containsInput(canonical.generic_string())) {
      diagnostics.error(
          "metadata", {},
          "checked core source requested after its interface was mounted: " +
              canonical.generic_string());
      return std::nullopt;
    }
    auto text = (*child)->getBuffer().str();
    if (sourceOverrides)
      if (auto replacement = sourceOverrides->find(canonical.generic_string());
          replacement != sourceOverrides->end())
        text = replacement->second;
    Source loaded{canonical.generic_string(), std::move(text)};
    inputs.record(loaded, path);
    return loaded;
  };
  auto facts = targetFacts(options.target);
  expansion::Configuration configuration;
  configuration.os = facts.system == TargetSystem::Linux    ? "linux"
                     : facts.system == TargetSystem::Darwin ? "macos"
                                                            : "";
  configuration.arch = facts.arch == TargetArch::X86_64    ? "x86_64"
                       : facts.arch == TargetArch::Aarch64 ? "aarch64"
                                                           : "";
  configuration.family = configuration.os.empty() ? "" : "unix";
  configuration.endian = facts.littleEndian ? "little" : "big";
  configuration.pointerWidth = facts.pointerBits;
  configuration.targetFeatures = facts.baseline;
  configuration.features = std::move(rootFeatures);
  configuration.debugAssertions = options.profile != "release";
  auto mounts = dependencies;
  resolution::Library library;
  library.directory = options.libraryDirectory;
  library.freestanding = options.freestanding;
  library.rootIdentity = options.packageInstance;
  library.unitTestDirectory = std::move(unitTestDirectory);
  library.packages = std::move(dependencies);
  options.packageDependencies = packageDependencies;
  library.packageDependencies = std::move(packageDependencies);
  library.configuration = configuration;
  library.configuration.packageName = options.packageName;
  library.macroEnvironment = [&inputs](const std::string &name) {
    return inputs.environment(name);
  };
  library.included = [&inputs](const Source &included) {
    inputs.include(included);
  };
  if (options.harness == "test")
    library.harness = resolution::Library::Harness::Test;
  else if (options.harness == "bench")
    library.harness = resolution::Library::Harness::Bench;
  if (procedural)
    library.procedures = &procedural->procedures();
  auto cacheable = [&] {
    return options.command == "build" && !options.prepareShippedLibrary &&
           !options.debugInfo && options.emits.size() <= 1 &&
           (options.emit == "executable" || options.emit == "object");
  };
  auto consumerKey = [](std::string key, const std::string &checked) {
    if (checked.empty())
      return key;
    packages::Sha256 hash;
    hash.update("nylon-checked-library-consumer-1");
    hash.update(key);
    hash.update(checked);
    return hash.finish();
  };
  std::optional<std::string> traceKey;
  std::optional<std::string> recordedTrace;
  std::optional<std::string> corruptKey;
  std::string missedKey;
  packages::Store::Lease missedLease;
  if (!options.noCache && !sourceOverrides && !sourceModules && !procedural &&
      !discovered && !options.libraryDirectory.empty() && cacheable() &&
      !pathError) {
    if (!store)
      store = openStore(options);
    if (store) {
      packages::Sha256 hash;
      hash.update("nylon-build-trace-key-1");
      hash.update(inputs.key(options, mounts, configuration.features));
      hash.update(source.path);
      traceKey = "trace-" + hash.finish();
    }
  }
  if (traceKey) {
    std::unique_ptr<CheckedLibraries> shippedLibraries;
    std::map<std::string, std::string> shippedKeys;
    auto shipped = [&](const std::string &root) -> std::optional<std::string> {
      if (!shippedLibraries)
        shippedLibraries =
            CheckedLibraries::create(options, configuration, *store, facts,
                                     backend::evaluateNumeric, libraryPath);
      shippedLibraries->readShippedKeys(root, shippedKeys);
      auto found = shippedKeys.find(root);
      if (found == shippedKeys.end())
        return std::nullopt;
      return found->second;
    };
    auto trace = store->data(*traceKey, limits::sourceBytes);
    std::optional<BuildReplay> replayed;
    if (trace.status == packages::Store::Lookup::Hit) {
      recordedTrace = trace.bytes;
      replayed = inputs.replay(trace.bytes, shipped);
    }
    if (replayed) {
      auto key = consumerKey(
          replayed->inputs.key(options, mounts, configuration.features),
          replayed->checked);
      Diagnostics traced;
      SourceId id = 0;
      for (const auto &path : replayed->inputs.paths())
        traced.registerSource(
            std::make_shared<const Source>(Source{path, "", ++id}));
      if (!outputOverwritesSource(options, source, traced, true) &&
          !workCopies.protects(options, traced)) {
        auto lease = store->acquireLease(key);
        auto found = lease ? store->materialize(key, options.output)
                           : packages::Store::Lookup::Miss;
        if (found == packages::Store::Lookup::Hit) {
          if (options.explain)
            std::cerr << "nylon: cache hit " << key.substr(0, 12)
                      << ": compile and link skipped\n";
          return 0;
        }
        if (found == packages::Store::Lookup::Corrupt)
          corruptKey = key;
        if (lease) {
          missedKey = std::move(key);
          missedLease = std::move(lease);
        }
      }
    }
  }
  if (!procedural)
    inputs.record(source);
  auto traceUpdate = [&](const std::string &checked) {
    std::optional<std::string> trace;
    if (traceKey && (trace = inputs.trace(checked)) && trace == recordedTrace)
      trace.reset();
    return trace;
  };
  auto recordTrace = [&](const std::string &checked) {
    if (auto trace = traceUpdate(checked))
      store->putData(*traceKey, *trace);
  };
  SourceId nextSource = 1;
  if (!options.noCache && !sourceOverrides && !sourceModules && !procedural &&
      !options.libraryDirectory.empty() &&
      (options.command == "build" || options.command == "check")) {
    if (!store)
      store = openStore(options);
    if (store) {
      std::string error;
      checkedCore =
          CheckedLibraries::create(options, configuration, *store, facts,
                                   backend::evaluateNumeric, libraryPath);
      if (!checkedCore->mount(
              library, diagnostics,
              [&]() -> SourceId {
                if (nextSource == std::numeric_limits<SourceId>::max())
                  return 0;
                return nextSource++;
              },
              error)) {
        diagnostics.error("metadata", {}, error);
        diagnostics.print(source, std::cerr);
        return 1;
      }
    }
  }
  std::vector<resolution::SourceModule> loadedSources;
  resolution::SourcePackages sourcePackages;
  auto tree = resolution::load(source, provider, diagnostics, library,
                               sourceModules, &loadedSources, &sourcePackages);
  bool requireEntry =
      !options.freestanding && !options.library && !options.entryless;
  if (tree && requireEntry && !packageInput(options) &&
      (options.command == "check" ||
       (options.command == "build" && (options.emit == "llvm" ||
        options.emit == "ir" || options.emit == "object")))) {
    const auto &functions = tree->functions.localHeaders();
    requireEntry = std::any_of(
        functions.begin(), functions.end(),
        [](const auto &function) {
          return function.name == "main" && function.item.scope.empty();
        });
  }
  if (checkedCore)
    checkedCore->recordInputs(inputs);
  pipeline::PackageOwners packageOwners;
  if (checkedCore)
    packageOwners = checkedCore->packageOwners();
  std::map<std::string, std::vector<std::string>> packageSources;
  for (const auto &loaded : loadedSources)
    if (!loaded.packageIdentity.empty()) {
      packageOwners[loaded.source.id] = loaded.packageIdentity;
      packageSources[loaded.packageIdentity].push_back(loaded.source.path);
    }
  if (tree && discovered) {
    *discovered = tree->tests;
  }
  if (tree && options.command == "build" &&
      (outputOverwritesSource(options, source, diagnostics) ||
       workCopies.protects(options, diagnostics))) {
    std::cerr << "nylon: error[io]: output would overwrite the source [N2285]\n";
    return 1;
  }
  // Executables and objects are reused when every input of the build,
  // as gathered while loading, matches a stored result.
  std::optional<std::string> cacheKey;
  packages::Store::Lease cacheLease;
  auto linked = [](const auto &item) {
    return std::any_of(
        item.item.attributes.begin(), item.item.attributes.end(),
        [](const auto &attribute) { return attribute.name == "link"; });
  };
  bool externalLibraries =
      tree && (!options.extraLibraries.empty() ||
               std::any_of(tree->nativeDeclarations.begin(),
                           tree->nativeDeclarations.end(),
                           [](const auto &catalog) {
                             return catalog->hasExternalLibraries();
                           }) ||
               std::any_of(tree->functions.localHeaders().begin(),
                           tree->functions.localHeaders().end(), linked) ||
               std::any_of(tree->statics.localHeaders().begin(),
                           tree->statics.localHeaders().end(), linked));
  // `-g` builds are never cached: paths and the Darwin dSYM are outputs that
  // the cache does not store.
  std::string checkedKey;
  if (tree && cacheable() &&
      (options.emit != "executable" || !externalLibraries)) {
    if (!store)
      store = openStore(options);
    std::error_code error;
    auto sourcePath = std::filesystem::weakly_canonical(source.path, error);
    if (store && (error || sourcePath != std::filesystem::weakly_canonical(
                                             options.output, error))) {
      if (checkedCore && checkedCore->active())
        checkedKey = checkedCore->key();
      cacheKey = consumerKey(
          inputs.key(options, mounts, configuration.features), checkedKey);
      bool missed = missedLease && *cacheKey == missedKey;
      cacheLease =
          missed ? std::move(missedLease) : store->acquireLease(*cacheKey);
      missedLease = {};
      if (!cacheLease) {
        if (options.explain)
          std::cerr << "nylon: cache unavailable: could not acquire build "
                       "lease\n";
        cacheKey.reset();
      } else {
        auto found = missed ? packages::Store::Lookup::Miss
                            : store->materialize(*cacheKey, options.output);
        if (found == packages::Store::Lookup::Hit) {
          if (options.explain)
            std::cerr << "nylon: cache hit " << cacheKey->substr(0, 12)
                      << ": compile and link skipped\n";
          recordTrace(checkedKey.empty() ? "" : checkedCore->name());
          return 0;
        }
        if (options.explain)
          std::cerr << "nylon: cache "
                    << (found == packages::Store::Lookup::Corrupt ||
                                corruptKey == *cacheKey
                            ? "entry corrupt, rebuilding "
                            : "miss ")
                    << cacheKey->substr(0, 12) << '\n';
      }
    }
  }
  std::vector<lint::Finding> findings;
  pipeline::CheckedObserver observer;
  if (options.command == "lint") {
    auto configuration =
        lintConfiguration(options, diagnostics, source.path, mounts);
    observer = [&findings, configuration](const CheckedModule &checked) {
      findings = lint::run(checked, configuration);
    };
  }
  auto prepared =
      tree ? pipeline::prepare(std::move(*tree), diagnostics,
                               requireEntry, facts,
                               observer, packageOwners,
                               backend::evaluateNumeric, sourcePackages,
                               checkedCore ? checkedCore->importer()
                                           : pipeline::LibraryImporter{},
                               options.functionQueries.get())
           : std::nullopt;
  std::optional<std::optional<ir::VerifiedProgram>> libraryProgram;
  const ir::Program *nativeConsumer = nullptr;
  std::vector<PackageObject> nativeObjects;
  const bool checking = options.command == "check" || options.command == "lint";
  if (prepared && checking) {
    if (options.command == "lint")
      return reportFindings(findings, diagnostics, source,
                            options.format == "json")
                 ? 0
                 : 1;
    if (options.processExit) {
      if (checkedCore)
        checkedCore->releaseLeases();
      static const void *retained[2];
      retained[0] = checkedCore.release();
      retained[1] = new auto(std::move(*prepared));
    }
    return 0;
  }
  if (prepared && checkedCore && checkedCore->active() && store) {
    auto packageSources = checkedCore->packageSources();
    auto packageKeys = checkedCore->packageKeys();
    nativeObjects = libraryObjects(
        options, inputs, prepared->program(), packageSources, packageKeys,
        [&]() -> const ir::VerifiedProgram * {
          if (!libraryProgram) {
            Diagnostics libraryDiagnostics;
            if (!nativeConsumer) {
              libraryDiagnostics.error("internal", {},
                                       "native object demand is unavailable");
              libraryProgram.emplace(std::nullopt);
            } else
              libraryProgram.emplace(
                  options.prepareShippedLibrary
                      ? pipeline::compileLibrary(*prepared, libraryDiagnostics)
                      : pipeline::compileLibrary(*prepared, libraryDiagnostics,
                                                 *nativeConsumer));
            libraryDiagnostics.print(source, std::cerr);
          }
          return *libraryProgram ? &**libraryProgram : nullptr;
        });
  }
  auto program =
      prepared ? !nativeObjects.empty()
                     ? pipeline::compileWithLibraryObjects(
                           *prepared, diagnostics, options.profile == "release")
                     : pipeline::compile(*prepared, diagnostics)
               : std::nullopt;
  if (nativeObjects.empty()) {
    prepared.reset();
    tree.reset();
  }
  if (!program) {
    if (failurePhases)
      for (const auto &diagnostic : diagnostics.items)
        if (diagnostic.severity == "error")
          failurePhases->insert(diagnostic.phase);
    diagnostics.print(source, std::cerr);
    return 1;
  }
  nativeConsumer = &program->program();
  std::vector<PackageObject> packageObjects;
  const auto &irProgram = program->program();
  // Coroutine frames are built by whichever object first uses them, so their
  // bodies have no single owning object; such programs use one object.
  bool splitPackages =
      options.command == "build" && options.emit == "executable" &&
      options.emits.size() <= 1 && options.profile == "debug" &&
      !options.debugInfo && options.sanitizers.empty() &&
      options.harness.empty() && !options.freestanding &&
      !options.packageContext && irProgram.globalAssembly.empty() &&
      irProgram.coroutines.empty() && inputs.packageObjectsSafe() &&
      irProgram.functionPackages.size() == irProgram.functions.size() &&
      irProgram.staticPackages.size() == irProgram.statics.size();
  std::map<std::string, const resolution::Library::Package *> packagesById;
  if (splitPackages)
    for (const auto &mount : mounts) {
      auto identity = mount.module.empty() ? mount.name : mount.module;
      if (identity.empty() || !packagesById.emplace(identity, &mount).second ||
          !packageSources.contains(identity) ||
          packageSources[identity].empty())
        splitPackages = false;
    }
  std::set<std::string> nativeIdentities;
  for (const auto &obj : nativeObjects)
    nativeIdentities.insert(obj.identity);
  if (splitPackages) {
    for (const auto &owner : irProgram.functionPackages)
      if (!owner.empty() && !packagesById.contains(owner) &&
          !nativeIdentities.contains(owner)) {
        splitPackages = false;
        break;
      }
    for (const auto &owner : irProgram.staticPackages)
      if (!owner.empty() && !packagesById.contains(owner) &&
          !nativeIdentities.contains(owner)) {
        splitPackages = false;
        break;
      }
  }
  auto unstableRootReference = [&](int index) {
    if (index < 0 ||
        static_cast<std::size_t>(index) >= irProgram.functions.size())
      return true;
    auto functionIndex = static_cast<std::size_t>(index);
    if (!irProgram.functionPackages[functionIndex].empty())
      return false;
    const auto &function = irProgram.functions[functionIndex];
    return function.name.starts_with("<") ||
           (!function.externalName.empty() &&
            function.name.find(".<") != std::string::npos);
  };
  if (splitPackages) {
    for (std::size_t i = 0; i < irProgram.functions.size(); ++i) {
      if (irProgram.functionPackages[i].empty())
        continue;
      for (const auto &block : irProgram.functions[i].blocks)
        for (const auto &instruction : block.instructions) {
          if (instruction.callee >= 0 &&
              unstableRootReference(instruction.callee)) {
            splitPackages = false;
            break;
          }
          if (instruction.assembly)
            for (const auto &operand : instruction.assembly->operands)
              if (operand.mode == AssemblyMode::Sym &&
                  operand.symbolKind == AssemblyOperand::SymbolKind::Function &&
                  unstableRootReference(operand.symbol))
                splitPackages = false;
        }
    }
    std::function<bool(const StaticConstant &)> unstableConstant =
        [&](const StaticConstant &constant) {
          if (constant.kind == StaticConstant::Kind::Function &&
              unstableRootReference(constant.symbol))
            return true;
          return std::any_of(constant.fields.begin(), constant.fields.end(),
                             unstableConstant);
        };
    for (std::size_t i = 0; i < irProgram.statics.size(); ++i)
      if (!irProgram.staticPackages[i].empty() &&
          irProgram.statics[i].initializer &&
          unstableConstant(*irProgram.statics[i].initializer))
        splitPackages = false;
  }
  if (splitPackages) {
    std::map<std::string, std::string> objectKeys;
    std::map<std::string, unsigned char> visitState;
    std::vector<std::string> order;
    std::function<bool(const std::string &)> visit =
        [&](const std::string &identity) {
          if (visitState[identity] == 2)
            return true;
          if (visitState[identity] == 1)
            return false;
          visitState[identity] = 1;
          const auto *mount = packagesById.at(identity);
          std::vector<std::pair<std::string, std::string>> dependencyKeys;
          for (const auto &[alias, dependency] : mount->dependencies) {
            if (!packagesById.contains(dependency) || !visit(dependency))
              return false;
            dependencyKeys.emplace_back(alias, objectKeys.at(dependency));
          }
          auto key =
              inputs.packageObjectKey(identity, packageSources.at(identity),
                                      dependencyKeys, mount->features, options);
          if (!key)
            return false;
          objectKeys.emplace(identity, *key);
          visitState[identity] = 2;
          order.push_back(identity);
          return true;
        };
    for (const auto &[identity, mount] : packagesById) {
      (void)mount;
      if (!visit(identity)) {
        splitPackages = false;
        break;
      }
    }
    if (splitPackages)
      for (const auto &identity : order)
        packageObjects.push_back({identity, packagesById.at(identity)->source,
                                  objectKeys.at(identity)});
  }
  if (!splitPackages)
    packageObjects.clear();
  packageObjects.insert(packageObjects.end(),
                        std::make_move_iterator(nativeObjects.begin()),
                        std::make_move_iterator(nativeObjects.end()));
  int status = emit(options, source, *program, diagnostics, packageObjects,
                    store ? &*store : nullptr, [&]() { program.reset(); });
  if (status == 0 && cacheKey && store) {
    std::vector<packages::Store::Artifact> artifacts{
        {*cacheKey, options.output, options.emit == "executable"}};
    auto trace = traceUpdate(checkedKey.empty() ? "" : checkedCore->name());
    if (trace)
      artifacts.push_back({*traceKey, {}, false, *trace});
    bool stored = store->putMany(artifacts);
    if (options.explain)
      std::cerr << "nylon: cache " << (stored ? "stored " : "could not store ")
                << cacheKey->substr(0, 12) << '\n';
    std::error_code absolute;
    auto root = std::filesystem::absolute(source.path, absolute);
    if (!absolute) {
      packages::Sha256 project;
      for (const auto &field :
           {root.string(), options.profile, options.target, options.emit,
            std::string(options.library ? "library" : "executable"),
            std::string(options.freestanding ? "freestanding" : "hosted"),
            std::string(options.checks.value_or(options.profile != "release")
                            ? "checks"
                            : "wrap")}) {
        project.update(field);
        project.update(std::string_view("\0", 1));
      }
      for (const auto &sanitizer : options.sanitizers)
        project.update(sanitizer);
      // A feature selection is a distinct build of the same sources.
      auto features = options.features;
      std::sort(features.begin(), features.end());
      for (const auto &feature : features) {
        project.update(std::string_view("\0", 1));
        project.update(feature);
      }
      for (const auto &note :
           store->commitProject(project.finish(), root, *cacheKey))
        if (options.explain)
          std::cerr << "nylon: cache " << note << '\n';
    } else {
      for (const auto &note : store->prune(*cacheKey))
        if (options.explain)
          std::cerr << "nylon: cache " << note << '\n';
    }
  } else if (status == 0 && store && !packageObjects.empty()) {
    for (const auto &note : store->prune())
      if (options.explain)
        std::cerr << "nylon: cache " << note << '\n';
  }
  return status;
}
} // namespace nylon::driver
