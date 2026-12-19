#include "diagnostics/codes.h"
#include "driver/output.h"
#include "backend/llvm/lower.h"
#include "backend/llvm/object.h"
#include "driver/cache.h"
#include "packages/sha256.h"
#include "support/limits.h"
#ifdef NYLON_CLANG_LINK_PLANNER
#include "clang/Basic/Diagnostic.h"
#include "clang/Driver/Compilation.h"
#include "clang/Driver/Driver.h"
#include "llvm/Support/VirtualFileSystem.h"
#endif
#ifdef NYLON_LLD_LINKER
#include "lld/Common/Driver.h"
#include "lld/Common/ErrorHandler.h"
#endif
#include "llvm/IR/DiagnosticInfo.h"
#include "llvm/IR/DiagnosticPrinter.h"
#include "llvm/IR/Verifier.h"
#include "llvm/Object/Archive.h"
#include "llvm/Object/ArchiveWriter.h"
#include "llvm/Support/Compression.h"
#include "llvm/Support/Endian.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/Program.h"
#include "llvm/Support/Threading.h"
#include "llvm/Support/raw_ostream.h"
#include "llvm/TargetParser/Triple.h"
#include "llvm/Transforms/Utils/Cloning.h"
#include <algorithm>
#include <cstdlib>
#include <deque>
#include <filesystem>
#include <fstream>
#include <future>
#include <iostream>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <sstream>
#include <system_error>
#include <unordered_map>
#ifdef __linux__
#include <sched.h>
#endif

#ifdef NYLON_LLD_LINKER
LLD_HAS_DRIVER(elf)
#endif

namespace nylon::driver {
namespace {
bool canOverlapNativeEmission() {
  if (!llvm::llvm_is_multithreaded())
    return false;
#ifdef __linux__
  cpu_set_t affinity;
  return sched_getaffinity(0, sizeof(affinity), &affinity) == 0 &&
         CPU_COUNT(&affinity) > 1;
#else
  return llvm::hardware_concurrency().compute_thread_count() > 1;
#endif
}

struct Temporary {
  llvm::SmallString<256> path;
  ~Temporary() {
    if (!path.empty())
      llvm::sys::fs::remove(path);
  }
  std::error_code create(const std::string &model) {
    return llvm::sys::fs::createUniqueFile(model, path);
  }
};
// A private directory beside the output, so the object and the linked file
// get fixed names: random names would reach the executable (the linker's
// code-signature identifier and UUID) and break reproducible builds.
struct TemporaryDirectory {
  llvm::SmallString<256> path;
  ~TemporaryDirectory() {
    if (!path.empty()) {
      std::error_code ignored;
      std::filesystem::remove_all(path.str().str(), ignored);
    }
  }
  std::error_code create(const std::string &prefix) {
    return llvm::sys::fs::createUniqueDirectory(prefix, path);
  }
};

struct BackendOutput {
  std::string diagnostics;
  bool failed = false;
  llvm::LLVMContext context;
  std::unique_ptr<llvm::Module> module;
  Temporary object;

  void captureDiagnostics() {
    context.setDiagnosticHandlerCallBack(
        [](const llvm::DiagnosticInfo *diagnostic, void *opaque) {
          auto &state = *static_cast<BackendOutput *>(opaque);
          llvm::raw_string_ostream text(state.diagnostics);
          llvm::DiagnosticPrinterRawOStream printer(text);
          diagnostic->print(printer);
          text << '\n';
          state.failed |= diagnostic->getSeverity() == llvm::DS_Error;
        },
        this);
  }
};

bool sameRuntimeTarget(llvm::StringRef requested, llvm::StringRef runtime) {
  const llvm::Triple a(llvm::Triple::normalize(requested)),
      b(llvm::Triple::normalize(runtime));
  return a.getArch() == b.getArch() && a.getVendor() == b.getVendor() &&
         a.getOS() == b.getOS() && a.getEnvironment() == b.getEnvironment() &&
         a.getOSVersion() == b.getOSVersion();
}

std::string runtimePath(const Options &options) {
  if (options.sanitizers.contains("address"))
    return NYLON_RUNTIME_ASAN_PATH;
  if (options.sanitizers.contains("thread"))
    return NYLON_RUNTIME_TSAN_PATH;
  return NYLON_RUNTIME_PATH;
}

// Reports why the runtime library and native link are unavailable, if so.
std::optional<std::string> linkUnavailable(const Options &options,
                                           std::string &compiler,
                                           bool needsLinker = true) {
  const auto runtime = runtimePath(options);
  if (!sameRuntimeTarget(options.target, NYLON_RUNTIME_TARGET))
    return std::string("runtime is built for ") + NYLON_RUNTIME_TARGET +
           "; use --emit object and link with a target runtime";
  if (!llvm::sys::fs::exists(runtime))
    return std::string("runtime library ") + runtime + " is missing";
  if (!needsLinker)
    return std::nullopt;
  auto found = llvm::sys::findProgramByName(options.cc);
  if (!found)
    return "cannot find selected C++ linker";
  compiler = *found;
  return std::nullopt;
}

#ifdef NYLON_CLANG_LINK_PLANNER
std::optional<std::vector<std::string>>
planNativeLink(llvm::StringRef target, llvm::StringRef lld,
               llvm::ArrayRef<std::string> arguments) {
  for (const char *name :
       {"CCC_OVERRIDE_OPTIONS", "CC_PRINT_OPTIONS", "CC_PRINT_HEADERS",
        "CC_PRINT_HEADERS_FORMAT", "CC_LOG_DIAGNOSTICS", "CC_PRINT_PROC_STAT",
        "CC_PRINT_INTERNAL_STAT", "FORCE_CLANG_DIAGNOSTICS_CRASH"})
    if (std::getenv(name))
      return std::nullopt;
  llvm::SmallString<256> canonical;
  if (llvm::sys::fs::real_path(arguments.front(), canonical) ||
      llvm::sys::path::parent_path(canonical) !=
          llvm::sys::path::parent_path(arguments.front()))
    return std::nullopt;
  clang::DiagnosticConsumer messages;
  clang::DiagnosticOptions diagnosticOptions;
  clang::DiagnosticsEngine diagnostics(clang::DiagnosticIDs::create(),
                                       diagnosticOptions, &messages, false);
  clang::driver::Driver driver(canonical, target, diagnostics);
  auto mode = clang::driver::ToolChain::getTargetAndModeFromProgramName(
      arguments.front());
  if (!mode.DriverMode ||
      llvm::StringRef(mode.DriverMode) != "--driver-mode=g++")
    return std::nullopt;
  driver.setTargetAndMode(mode);
  llvm::SmallVector<const char *, 24> argv{arguments.front().c_str(),
                                           mode.DriverMode};
  for (const auto &argument : arguments.drop_front())
    argv.push_back(argument.c_str());
  std::unique_ptr<clang::driver::Compilation> plan(
      driver.BuildCompilation(argv));
  if (!plan || plan->containsError() || messages.getNumWarnings() ||
      messages.getNumErrors() || !driver.getConfigFiles().empty() ||
      plan->getJobs().size() != 1)
    return std::nullopt;
  const auto &job = *plan->getJobs().begin();
  if (job.getExecutable() != lld)
    return std::nullopt;
  std::vector<std::string> result{job.getExecutable()};
  for (const char *argument : job.getArguments())
    result.emplace_back(argument);
  llvm::SmallVector<llvm::StringRef, 24> refs;
  for (const auto &argument : result)
    refs.push_back(argument);
  if (!llvm::sys::commandLineFitsWithinSystemLimits(lld, refs))
    return std::nullopt;
  return result;
}
#endif

#ifdef NYLON_LLD_LINKER
int linkInProcess(llvm::ArrayRef<std::string> arguments) {
  static std::mutex mutex;
  std::lock_guard lock(mutex);
  std::vector<const char *> refs;
  for (const auto &argument : arguments)
    refs.push_back(argument.c_str());
  std::string output, diagnostic;
  llvm::raw_string_ostream out(output), error(diagnostic);
  const lld::DriverDef drivers[] = {{lld::Gnu, &lld::elf::link}};
  const auto result = lld::lldMain(refs, out, error, drivers);
  std::cout << output;
  std::cerr << diagnostic;
  if (!result.canRunAgain) {
    std::cerr << "nylon: error[link]: embedded linker cannot recover [N1347]\n";
    std::cout.flush();
    std::cerr.flush();
    lld::exitLld(result.retCode ? result.retCode : 1);
  }
  return result.retCode;
}
#endif

int ioFailure(const std::string &action, const std::error_code &error) {
  std::cerr << "nylon: error[io]: " << action << ": " << error.message()
            << " [" << catalogCode("io", action) << "]\n";
  return 1;
}

std::string artifactSuffix(const std::string &format,
                           const llvm::Triple &target) {
  return format == "static"   ? ".a"
         : format == "shared" ? (target.isOSDarwin() ? ".dylib" : ".so")
         : format == "object" ? ".o"
         : format == "llvm"   ? ".ll"
         : format == "ir"     ? ".ir"
                              : "";
}

constexpr llvm::StringLiteral compressedArchiveMagic("nylon-ar-zstd");
constexpr auto compressedArchiveHeaderSize =
    compressedArchiveMagic.size() + sizeof(std::uint64_t);

llvm::Expected<packages::Store::Lookup>
restoreUnitArchive(packages::Store &store, const std::string &key,
                   const std::filesystem::path &path) {
  auto found = store.mapped(key, std::string().max_size());
  if (found.status != packages::Store::Lookup::Hit)
    return found.status;
  auto mapped = found.mapping->bytes();
  llvm::StringRef bytes(mapped.data(), mapped.size());
  std::unique_ptr<llvm::WritableMemoryBuffer> expanded;
  if (bytes.consume_front(compressedArchiveMagic)) {
    if (bytes.size() < sizeof(std::uint64_t) ||
        !llvm::compression::zstd::isAvailable())
      return packages::Store::Lookup::Corrupt;
    auto size = llvm::support::endian::read64le(bytes.data());
    if (size <= compressedArchiveHeaderSize || size > limits::sourceBytes)
      return packages::Store::Lookup::Corrupt;
    auto payload = bytes.drop_front(sizeof(size));
    expanded = llvm::WritableMemoryBuffer::getNewUninitMemBuffer(size);
    if (!expanded)
      return llvm::createStringError(
          std::make_error_code(std::errc::not_enough_memory),
          "cannot allocate cached object archive");
    std::size_t decoded = size;
    if (auto error = llvm::compression::zstd::decompress(
            llvm::arrayRefFromStringRef(payload),
            reinterpret_cast<std::uint8_t *>(expanded->getBufferStart()),
            decoded)) {
      llvm::consumeError(std::move(error));
      return packages::Store::Lookup::Corrupt;
    }
    if (decoded != size)
      return packages::Store::Lookup::Corrupt;
    bytes = {expanded->getBufferStart(), decoded};
  }
  std::error_code error;
  llvm::raw_fd_ostream out(path.string(), error, llvm::sys::fs::OF_None);
  if (!error) {
    out << bytes;
    out.close();
    error = out.error();
    out.clear_error();
  }
  if (error)
    return llvm::createStringError(error,
                                   "cannot restore cached object archive");
  return found.status;
}

bool storeObjectArtifacts(packages::Store &store,
                          std::vector<packages::Store::Artifact> artifacts) {
  if (!llvm::compression::zstd::isAvailable())
    return store.putMany(artifacts);
  std::map<std::filesystem::path, llvm::SmallVector<std::uint8_t, 0>>
      compressed;
  for (auto &artifact : artifacts) {
    if (artifact.file.extension() != ".a")
      continue;
    auto [entry, fresh] = compressed.try_emplace(artifact.file);
    auto &bytes = entry->second;
    if (fresh) {
      auto buffer =
          llvm::MemoryBuffer::getFile(artifact.file.string(), false, false);
      if (!buffer)
        return false;
      const auto archive = (*buffer)->getBuffer();
      if (archive.size() <= limits::sourceBytes) {
        llvm::compression::zstd::compress(
            llvm::arrayRefFromStringRef(archive), bytes,
            llvm::compression::zstd::BestSpeedCompression);
        if (compressedArchiveHeaderSize + bytes.size() < archive.size()) {
          bytes.insert(bytes.begin(), compressedArchiveHeaderSize, 0);
          std::copy(compressedArchiveMagic.begin(),
                    compressedArchiveMagic.end(), bytes.begin());
          llvm::support::endian::write64le(
              bytes.data() + compressedArchiveMagic.size(), archive.size());
        } else
          bytes.clear();
      }
    }
    if (!bytes.empty()) {
      artifact.bytes = {reinterpret_cast<const char *>(bytes.data()),
                        bytes.size()};
      artifact.file.clear();
    }
  }
  return store.putMany(artifacts);
}

llvm::Error emitUnitArchive(llvm::Module &module, const Options &options,
                            llvm::StringRef output,
                            const std::filesystem::path &directory,
                            const std::string &identity, packages::Store *store,
                            std::vector<packages::Store::Artifact> &artifacts,
                            std::ostream &explain) {
  packages::Sha256 namespaceHash;
  for (const auto &field : {std::string("nylon-object-units-3"), identity,
                            module.getSourceFileName()}) {
    namespaceHash.update(field);
    namespaceHash.update(std::string_view("\0", 1));
  }
  const auto symbolNamespace = namespaceHash.finish();
  packages::Sha256 bucketHash;
  for (const auto &field :
       {symbolNamespace, compilerIdentity(), options.target, options.profile,
        std::to_string(
            options.checks.value_or(options.profile != "release"))}) {
    bucketHash.update(field);
    bucketHash.update(std::string_view("\0", 1));
  }
  const auto bucketKey = "unit-" + bucketHash.finish();
  const auto previousPath = directory / (bucketKey + ".a");
  std::unique_ptr<llvm::MemoryBuffer> previousBuffer;
  std::unique_ptr<llvm::object::Archive> previousArchive;
  std::unordered_map<std::string, llvm::NewArchiveMember> previous;
  auto found = store ? restoreUnitArchive(*store, bucketKey, previousPath)
                     : llvm::Expected<packages::Store::Lookup>(
                           packages::Store::Lookup::Miss);
  if (!found)
    return found.takeError();
  if (*found == packages::Store::Lookup::Corrupt && options.explain)
    explain << "nylon: machine unit cache " << identity
            << " entry corrupt, rebuilding\n";
  if (*found == packages::Store::Lookup::Hit) {
    auto buffer = llvm::MemoryBuffer::getFile(previousPath.string());
    if (!buffer)
      return llvm::createStringError(buffer.getError(),
                                     "cannot read object unit cache");
    previousBuffer = std::move(*buffer);
    auto archive =
        llvm::object::Archive::create(previousBuffer->getMemBufferRef());
    if (!archive)
      llvm::consumeError(archive.takeError());
    else {
      previousArchive = std::move(*archive);
      llvm::Error error = llvm::Error::success();
      for (const auto &child : previousArchive->children(error)) {
        auto member = llvm::NewArchiveMember::getOldMember(child, true);
        if (!member) {
          llvm::consumeError(member.takeError());
          previous.clear();
          break;
        }
        previous.emplace(member->MemberName.str(), std::move(*member));
      }
      if (error) {
        llvm::consumeError(std::move(error));
        previous.clear();
      }
    }
  }
  std::vector<std::optional<llvm::NewArchiveMember>> reusedMembers;
  std::deque<std::string> memberNames;
  std::size_t reused = 0, generated = 0;
  if (auto error = nylon::backend::emitObjectUnits(
          module, options.target, symbolNamespace, options.profile == "release",
          [&](llvm::StringRef bitcode, nylon::backend::ObjectUnitKind kind)
              -> llvm::Expected<std::string> {
            packages::Sha256 hash;
            hash.update(bucketKey);
            if (kind == nylon::backend::ObjectUnitKind::Unoptimized)
              hash.update("nylon-unoptimized-object-unit-1");
            hash.update(bitcode);
            memberNames.push_back(
                (kind != nylon::backend::ObjectUnitKind::Optimized
                     ? "retained-"
                     : "") +
                hash.finish() + ".o");
            if (auto found = previous.find(memberNames.back());
                found != previous.end()) {
              reusedMembers.push_back(std::move(found->second));
              ++reused;
              return std::string();
            }
            reusedMembers.emplace_back();
            ++generated;
            return (directory / memberNames.back()).string();
          }))
    return error;
  std::vector<llvm::NewArchiveMember> members;
  members.reserve(reusedMembers.size());
  for (std::size_t index = 0; index < reusedMembers.size(); ++index) {
    if (reusedMembers[index]) {
      members.push_back(std::move(*reusedMembers[index]));
      continue;
    }
    auto member = llvm::NewArchiveMember::getFile(
        (directory / memberNames[index]).string(), true);
    if (!member)
      return member.takeError();
    member->MemberName = memberNames[index];
    members.push_back(std::move(*member));
  }
  std::error_code openError;
  llvm::raw_fd_ostream stream(output, openError, llvm::sys::fs::OF_None);
  if (openError)
    return llvm::createStringError(openError, "cannot create object archive");
  auto archiveError = llvm::writeArchiveToStream(
      stream, members, llvm::SymtabWritingMode::NormalSymtab,
      llvm::object::Archive::getDefaultKindForTriple(
          llvm::Triple(options.target)),
      true, false);
  stream.close();
  if (stream.has_error()) {
    auto writeError = stream.error();
    stream.clear_error();
    return llvm::joinErrors(
        std::move(archiveError),
        llvm::createStringError(writeError, "cannot write object archive"));
  }
  if (archiveError)
    return archiveError;
  if (store)
    artifacts.push_back({bucketKey, output.str(), false});
  if (options.explain)
    explain << "nylon: machine unit cache " << identity << " reused " << reused
            << " generated " << generated << '\n';
  return llvm::Error::success();
}

llvm::Expected<bool> retainedArchive(llvm::StringRef path) {
  auto buffer = llvm::MemoryBuffer::getFile(path);
  if (!buffer)
    return llvm::createStringError(buffer.getError(),
                                   "cannot read native unit archive");
  auto archive = llvm::object::Archive::create((*buffer)->getMemBufferRef());
  if (!archive)
    return archive.takeError();
  llvm::Error error = llvm::Error::success();
  bool retained = false;
  for (const auto &child : (*archive)->children(error)) {
    auto name = child.getName();
    if (!name) {
      llvm::consumeError(std::move(error));
      return name.takeError();
    }
    retained = name->starts_with("retained-");
    break;
  }
  if (error)
    return std::move(error);
  return retained;
}
} // namespace

std::vector<PackageObject> libraryObjects(
    const Options &options, const BuildInputs &inputs,
    const ir::Program &program,
    const std::map<std::string, std::vector<std::string>> &packageSources,
    const std::map<std::string, std::string> &packageKeys,
    const std::function<const ir::VerifiedProgram *()> &library) {
  if (options.command != "build" || options.emit != "executable" ||
      options.emits.size() > 1 || options.library ||
      (options.profile != "debug" && options.profile != "release") ||
      options.debugInfo || !options.sanitizers.empty() ||
      !options.harness.empty() || options.freestanding ||
      options.packageContext || !program.globalAssembly.empty() ||
      !inputs.packageObjectsSafe() ||
      program.functionPackages.size() != program.functions.size() ||
      program.staticPackages.size() != program.statics.size() ||
      program.libraryBodies.size() < program.functions.size())
    return {};
  auto owned = [&](const std::string &owner) {
    return owner.empty() || packageSources.contains(owner);
  };
  if (!std::all_of(program.functionPackages.begin(),
                   program.functionPackages.end(), owned) ||
      !std::all_of(program.staticPackages.begin(), program.staticPackages.end(),
                   owned))
    return {};
  for (std::size_t i = 0; i < program.functionPackages.size(); ++i)
    if (!program.functionPackages[i].empty()) {
      if (!program.libraryBodies[i])
        return {};
      if (const auto *index = program.deferredFunctionIndex(i)) {
        if (index->hasVariadicCursor ||
            (index->hasAbi && !index->hasExternalName))
          return {};
        continue;
      }
      const auto &function = program.functions[i];
      if (function.variadicCursor >= 0 ||
          (!function.abi.empty() && function.externalName.empty()))
        return {};
    }
  std::vector<PackageObject> objects;
  // Objects reference each other's bodies, so all link together.
  for (const auto &[identity, sources] : packageSources) {
    auto key = packageKeys.find(identity);
    if (!identity.starts_with("native:") || sources.empty() ||
        key == packageKeys.end() || key->second.empty())
      return {};
    packages::Sha256 hash;
    for (const auto &field : {std::string("nylon-library-object-3"),
                              compilerIdentity(), identity, key->second}) {
      hash.update(field);
      hash.update(std::string_view("\0", 1));
    }
    // Panic locations embed the library's source paths.
    for (const auto &path : sources) {
      hash.update(path);
      hash.update(std::string_view("\0", 1));
    }
    objects.push_back(
        {identity, sources.front(), "pkg-" + hash.finish(), library});
  }
  return objects;
}

bool outputOverwritesSource(const Options &options, const Source &source,
                            const Diagnostics &diagnostics,
                            bool requireSeparateLibrary) {
  namespace fs = std::filesystem;
  const llvm::Triple target(options.target);
  auto formats = options.emits;
  if (formats.empty())
    formats.push_back(options.emit);
  auto within = [](const fs::path &path, const fs::path &root) {
    auto relative = path.lexically_relative(root);
    return !relative.empty() && *relative.begin() != "..";
  };
  std::error_code error;
  fs::path library;
  if (!options.libraryDirectory.empty())
    library = fs::weakly_canonical(options.libraryDirectory, error);
  if (error)
    library.clear();
  struct Destination {
    fs::path path, canonical;
    bool resolved = false, librarySeparate = false;
  };
  std::vector<Destination> destinations;
  auto add = [&](fs::path path) {
    Destination destination;
    destination.path = std::move(path);
    std::error_code error;
    destination.canonical = fs::weakly_canonical(destination.path, error);
    destination.resolved = !error;
    if (destination.resolved && !library.empty()) {
      auto links = fs::hard_link_count(destination.canonical, error);
      destination.librarySeparate =
          (!error ? links <= 1
                  : !requireSeparateLibrary ||
                        error == std::errc::no_such_file_or_directory) &&
          !within(destination.canonical, library) &&
          !within(library, destination.canonical);
    }
    destinations.push_back(std::move(destination));
  };
  for (const auto &format : formats) {
    fs::path destination = options.output;
    if (formats.size() > 1)
      destination += artifactSuffix(format, target);
    add(destination);
    if (options.debugInfo && target.isOSDarwin() &&
        (format == "executable" || format == "shared"))
      add(destination.string() + ".dSYM");
  }
  if (requireSeparateLibrary &&
      std::any_of(destinations.begin(), destinations.end(),
                  [](const Destination &destination) {
                    return !destination.librarySeparate;
                  }))
    return true;
  auto aliases = [&](const std::string &input, const Destination &destination) {
    if (destination.librarySeparate) {
      fs::path path(input);
      if (path.is_absolute() && path == path.lexically_normal() &&
          within(path, library))
        return false;
    }
    std::error_code error;
    if (fs::equivalent(input, destination.path, error))
      return true;
    if (!destination.resolved)
      return false;
    error.clear();
    auto canonical = fs::weakly_canonical(input, error);
    if (error)
      return false;
    if (canonical == destination.canonical)
      return true;
    if (fs::is_directory(canonical, error) &&
        within(destination.canonical, canonical))
      return true;
    return within(canonical, destination.canonical);
  };
  auto conflict = [&](const std::string &input) {
    return std::any_of(destinations.begin(), destinations.end(),
                       [&](const Destination &destination) {
                         return aliases(input, destination);
                       });
  };
  if (conflict(source.path))
    return true;
  for (const auto &input : diagnostics.registeredSources())
    if (!input.path.empty() && input.path != source.path &&
        conflict(input.path))
      return true;
  return false;
}

static int emitOne(const Options &options, const Source &source,
                   const ir::VerifiedProgram &program,
                   const Diagnostics &diagnostics,
                   const std::vector<PackageObject> &packageObjects,
                   packages::Store *store,
                   BackendOutput *sharedBackend = nullptr,
                   const std::function<void()> &releaseProgram = {}) {
  std::error_code fileError;
  auto inputPath = std::filesystem::weakly_canonical(source.path, fileError);
  if (!fileError && inputPath == std::filesystem::weakly_canonical(
                                     options.output, fileError)) {
    std::cerr << "nylon: error[io]: output would overwrite the source [N2285]\n";
    return 1;
  }
  std::string linker;
  const bool nativeLink =
      options.emit == "executable" || options.emit == "shared";
  const bool archive = options.emit == "static";
  if (nativeLink || (archive && !options.freestanding))
    if (auto reason = linkUnavailable(options, linker, nativeLink)) {
      std::cerr << "nylon: error[link]: " << *reason << " ["
                << catalogCode("link", *reason) << "]\n";
      return 1;
    }
  Temporary output;
  if (auto error = output.create(options.output + ".nylon-%%%%%%")) {
    std::cerr << "nylon: error[io]: cannot create output beside "
              << options.output << ": " << error.message() << " [N0812]\n";
    return 1;
  }
  bool release = options.profile == "release";
  bool checked = options.checks.value_or(!release);
  if (options.emit == "ir") {
    std::ostringstream stream;
    nylon::ir::print(program.program(), stream);
    llvm::raw_fd_ostream out(output.path, fileError);
    if (fileError)
      return ioFailure("cannot open " + options.output, fileError);
    out << stream.str();
    out.close();
    if (out.has_error()) {
      auto writeError = out.error();
      out.clear_error();
      return ioFailure("cannot write " + options.output, writeError);
    }
  } else {
    std::optional<BackendOutput> localBackend;
    if (!sharedBackend)
      localBackend.emplace();
    auto &backend = sharedBackend ? *sharedBackend : *localBackend;
    auto &context = backend.context;
    backend.captureDiagnostics();
    auto target = llvm::Triple(llvm::Triple::normalize(options.target));
    auto facts = targetFacts(options.target);
    if (program.program().target.arch != facts.arch ||
        program.program().target.system != facts.system ||
        program.program().target.pointerBits != facts.pointerBits ||
        program.program().target.baseline != facts.baseline) {
      std::cerr
          << "nylon: error[internal]: checked target facts disagree with "
             "the selected backend target [N0945]\n";
      return 1;
    }
    bool foreign = false, foreignUnwind = false;
    for (const auto &function : program.program().functions) {
      foreign |= !function.abi.empty();
      foreignUnwind |= function.abi == "C-unwind";
      for (const auto &block : function.blocks)
        for (const auto &instruction : block.instructions)
          if (program.program().types->isFunctionPointer(
                  instruction.indirectType)) {
            const auto &abi =
                program.program().types->callable(instruction.indirectType).abi;
            foreign |= !abi.empty();
            foreignUnwind |= abi == "C-unwind";
          }
    }
    if (foreign &&
        !((target.getArch() == llvm::Triple::x86_64 && target.isOSLinux()) ||
          (target.getArch() == llvm::Triple::aarch64 && target.isOSDarwin()))) {
      std::cerr << "nylon: error[feature]: this C ABI implementation supports "
                   "Linux x86-64 and Darwin ARM64 [N2589]\n";
      return 1;
    }
    if (options.freestanding && foreignUnwind) {
      std::cerr << "nylon: error[feature]: freestanding abort mode cannot "
                   "require a foreign unwind runtime [N1549]\n";
      return 1;
    }
    if (auto error = nylon::backend::checkTargetLayout(
            *program.program().types, options.target)) {
      std::cerr << "nylon: error[internal]: "
                << llvm::toString(std::move(error)) << " [N3187]\n";
      return 1;
    }
    // The comp_dir is the root source's directory, never a temporary path.
    nylon::backend::DebugInfoRequest debugRequest{
        {},
        std::filesystem::path(source.path).parent_path().string(),
        [&diagnostics](Span span) { return diagnostics.debugSpan(span); }};
    debugRequest.sources.reserve(diagnostics.registeredSources().size());
    for (const auto &input : diagnostics.registeredSources())
      debugRequest.sources.push_back(&input);
    const bool splitPackages = !packageObjects.empty();
    const bool privateRoot =
        release && splitPackages &&
        std::all_of(packageObjects.begin(), packageObjects.end(),
                    [](const auto &package) {
                      return package.identity.starts_with("native:");
                    });
    if (!backend.module) {
      if (options.explain)
        std::cerr << "nylon: backend lowering " << options.target << '\n';
      backend.module = nylon::backend::lower(
          program, context, checked, options.target, options.freestanding,
          options.debugInfo && options.emit != "ir" ? &debugRequest : nullptr,
          options.sanitizers.contains("address"),
          options.sanitizers.contains("thread"),
          {splitPackages,
           {},
           !options.library,
           false,
           privateRoot,
           options.emit != "executable" ||
               std::any_of(
                   options.emits.begin(), options.emits.end(),
                   [](const auto &format) { return format != "executable"; }) ||
               !options.extraLibraries.empty() ||
               options.cc != NYLON_CXX_PATH || !options.sysroot.empty()},
          &debugRequest);
    }
    auto &module = backend.module;
    module->setSourceFileName(source.path);
    module->setTargetTriple(
        llvm::Triple(llvm::Triple::normalize(options.target)));
    if ((options.emit == "llvm" || sharedBackend) &&
        llvm::verifyModule(*module, &llvm::errs())) {
      std::cerr << "nylon: error[internal]: invalid generated LLVM module [N1898]\n";
      return 1;
    }
    if (options.emit == "llvm") {
      auto instrumented =
          !options.sanitizers.empty() ? llvm::CloneModule(*module) : nullptr;
      auto &printed = instrumented ? *instrumented : *module;
      if (auto error = nylon::backend::instrumentModule(
              printed, options.sanitizers.contains("address"),
              options.sanitizers.contains("thread"))) {
        std::cerr << "nylon: error[backend]: "
                  << llvm::toString(std::move(error)) << " [N3147]\n";
        return 1;
      }
      llvm::raw_fd_ostream out(output.path, fileError);
      if (fileError)
        return ioFailure("cannot open " + options.output, fileError);
      printed.print(out, nullptr);
      out.close();
      if (out.has_error()) {
        auto writeError = out.error();
        out.clear_error();
        return ioFailure("cannot write " + options.output, writeError);
      }
    } else {
      TemporaryDirectory work;
      std::string objectPath = output.path.str().str(), linked;
      std::filesystem::path directory;
      if (nativeLink || archive) {
        std::error_code absoluteError;
        const auto beside =
            std::filesystem::absolute(options.output, absoluteError).string();
        if (auto error = work.create(beside + ".nylon-link"))
          return ioFailure(
              "cannot create link directory beside " + options.output, error);
        directory = std::filesystem::path(work.path.str().str());
        objectPath = (directory / "main.o").string();
        linked = (directory / std::filesystem::path(options.output).filename())
                     .string();
      }
      std::vector<std::string> packagePaths;
      std::vector<packages::Store::Artifact> packageArtifacts;
      std::vector<std::pair<const PackageObject *, std::string>>
          packagesToStore;
      const bool rootUnits = options.emit == "executable" &&
                             options.emits.size() <= 1 && !options.debugInfo &&
                             options.sanitizers.empty() &&
                             program.program().globalAssembly.empty();
      std::optional<bool> overlapNative;
      struct NativeObject {
        std::unique_ptr<BackendOutput> backend;
        std::string path, key;
        const PackageObject *package;
        const ir::VerifiedProgram *source;
      };
      std::vector<NativeObject> nativeObjects;
      std::optional<std::set<std::pair<std::string_view, std::string_view>>>
          nativeDemand;
      if (rootUnits)
        objectPath = (directory / "main.a").string();
      const bool reusedObject = !backend.object.path.empty();
      std::vector<packages::Store::Artifact> rootArtifacts;
      std::ostringstream rootLog;
      auto emitRoot = [&]() -> llvm::Error {
        if (reusedObject)
          return llvm::Error::success();
        if (options.explain)
          rootLog << "nylon: backend object " << options.target << '\n';
        auto generated = sharedBackend ? llvm::CloneModule(*module) : nullptr;
        auto &lowered = generated ? *generated : *module;
        if (rootUnits)
          return emitUnitArchive(lowered, options, objectPath, directory,
                                 "root", store, rootArtifacts, rootLog);
        return nylon::backend::emitObject(
            lowered, options.target,
            sharedBackend ? backend.object.path.str()
                          : llvm::StringRef(objectPath),
            release, options.sanitizers.contains("address"),
            options.sanitizers.contains("thread"));
      };
      std::future<std::string> rootEmission;
      if (release && rootUnits && store && !sharedBackend &&
          !packageObjects.empty() &&
          llvm::all_of(packageObjects,
                       [](const PackageObject &package) {
                         return package.identity.starts_with("native:");
                       }) &&
          canOverlapNativeEmission()) {
        overlapNative = true;
        rootEmission = std::async(std::launch::async,
                                  [&] { return llvm::toString(emitRoot()); });
      }
      for (std::size_t i = 0; i < packageObjects.size(); ++i) {
        const auto &package = packageObjects[i];
        const bool native = package.identity.starts_with("native:");
        std::string packageKey = package.key;
        if (native && !options.prepareShippedLibrary) {
          if (!nativeDemand) {
            auto &demand = nativeDemand.emplace();
            const auto &consumer = program.program();
            for (std::size_t function = 0; function < consumer.functions.size();
                 ++function)
              if (function < consumer.functionPackages.size() &&
                  consumer.functionPackages[function].starts_with("native:"))
                demand.emplace(consumer.functions[function].name,
                               consumer.functions[function].externalName);
          }
          packages::Sha256 key;
          key.update("nylon-demanded-native-object-2");
          key.update(package.key);
          for (const auto &[name, symbol] : *nativeDemand) {
            key.update(std::string_view("\0", 1));
            key.update(name);
            key.update(std::string_view("\0", 1));
            key.update(symbol);
          }
          packageKey = "pkg-" + key.finish();
        }
        const auto cacheLabel =
            native ? "library object cache " : "package object cache ";
        const auto cacheIdentity =
            native ? package.identity.substr(7) : package.identity;
        auto packagePath = (directory / ("package-" + std::to_string(i) +
                                         (native ? ".a" : ".o")))
                               .string();
        bool reused = false;
        if (store) {
          auto found =
              native ? restoreUnitArchive(*store, package.key, packagePath)
                     : llvm::Expected<packages::Store::Lookup>(
                           store->materialize(packageKey, packagePath));
          if (found && packageKey != package.key) {
            if (*found == packages::Store::Lookup::Hit)
              packageKey = package.key;
            else {
              if (*found == packages::Store::Lookup::Corrupt && options.explain)
                std::cerr << "nylon: " << cacheLabel
                          << "entry corrupt, rebuilding " << cacheIdentity
                          << '\n';
              found = restoreUnitArchive(*store, packageKey, packagePath);
            }
          }
          if (!found) {
            std::cerr << "nylon: error[cache]: "
                      << llvm::toString(found.takeError()) << " [N3159]\n";
            return 1;
          }
          if (*found == packages::Store::Lookup::Hit) {
            reused = true;
            if (options.explain)
              std::cerr << "nylon: " << cacheLabel << "hit " << cacheIdentity
                        << " " << packageKey.substr(4, 12) << '\n';
          } else if (options.explain) {
            std::cerr << "nylon: " << cacheLabel
                      << (*found == packages::Store::Lookup::Corrupt
                              ? "entry corrupt, rebuilding "
                              : "miss ")
                      << cacheIdentity << " " << packageKey.substr(4, 12)
                      << '\n';
          }
        } else if (options.explain) {
          std::cerr << "nylon: " << cacheLabel << "miss " << cacheIdentity
                    << " (disabled)\n";
        }
        if (!reused) {
          const auto *source = &program;
          if (package.library && !(source = package.library())) {
            std::cerr << "nylon: error[internal]: cannot specialize library "
                         "package "
                      << cacheIdentity << " [N0880]\n";
            return 1;
          }
          if (native && options.explain)
            std::cerr << "nylon: native code demand "
                      << source->program().functions.size() << " functions\n";
          if (native && rootUnits && !overlapNative.has_value())
            overlapNative = canOverlapNativeEmission();
          auto nativeBackend = native && overlapNative.value_or(false)
                                   ? std::make_unique<BackendOutput>()
                                   : nullptr;
          if (nativeBackend) {
            nativeBackend->captureDiagnostics();
            nativeObjects.push_back({std::move(nativeBackend), packagePath,
                                     packageKey, &package, source});
            packagePaths.push_back(std::move(packagePath));
            continue;
          }
          auto dependency = nylon::backend::lower(
              *source, context, checked, options.target, options.freestanding,
              nullptr, false, false,
              {true, package.identity, false, bool(package.library)},
              &debugRequest);
          dependency->setSourceFileName(package.source);
          dependency->setTargetTriple(
              llvm::Triple(llvm::Triple::normalize(options.target)));
          auto emitDependency = [&]() {
            if (native)
              return emitUnitArchive(*dependency, options, packagePath,
                                     directory, package.identity, store,
                                     packageArtifacts, std::cerr);
            return nylon::backend::emitObject(*dependency, options.target,
                                               packagePath, false);
          };
          if (auto error = emitDependency()) {
            std::cerr << "nylon: error[backend]: package " << cacheIdentity
                      << ": " << llvm::toString(std::move(error)) << " [N2309]\n";
            return 1;
          }
          if (backend.failed) {
            std::cerr << "nylon: error[assembly]: target assembly/code "
                         "generation rejected package '"
                      << package.identity << "': [N2566]\n"
                      << backend.diagnostics;
            return 1;
          }
          if (store) {
            packageArtifacts.push_back({packageKey, packagePath, false});
            packagesToStore.emplace_back(&package, packageKey);
          }
        }
        packagePaths.push_back(std::move(packagePath));
      }
      if (!reusedObject && sharedBackend)
        if (auto error =
                backend.object.create(options.output + ".nylon-object-%%%%%%"))
          return ioFailure("cannot stage reusable object", error);
      std::vector<packages::Store::Artifact> nativeArtifacts;
      std::ostringstream nativeLog;
      std::future<int> nativeEmission;
      if (!nativeObjects.empty())
        nativeEmission = std::async(std::launch::async, [&] {
          for (auto &entry : nativeObjects) {
            const auto &identity = entry.package->identity;
            entry.backend->module = nylon::backend::lower(
                *entry.source, entry.backend->context, checked, options.target,
                options.freestanding, nullptr, false, false,
                {true, identity, false, bool(entry.package->library)},
                &debugRequest);
            entry.backend->module->setSourceFileName(entry.package->source);
            entry.backend->module->setTargetTriple(
                llvm::Triple(llvm::Triple::normalize(options.target)));
            if (auto error = emitUnitArchive(
                    *entry.backend->module, options, entry.path, directory,
                    identity, store, nativeArtifacts, nativeLog)) {
              nativeLog << "nylon: error[backend]: package "
                        << identity.substr(7) << ": "
                        << llvm::toString(std::move(error)) << " [N2309]\n";
              return 1;
            }
            if (entry.backend->failed) {
              nativeLog << "nylon: error[assembly]: target assembly/code "
                           "generation rejected package '"
                        << identity.substr(7) << "': [N2566]\n"
                        << entry.backend->diagnostics;
              return 1;
            }
            if (store)
              nativeArtifacts.push_back({entry.key, entry.path, false});
          }
          return 0;
        });
      const auto linkLibraries = program.program().libraries;
      if (!sharedBackend && nativeObjects.empty() && releaseProgram)
        releaseProgram();
      auto rootError = rootEmission.valid() ? rootEmission.get()
                                            : llvm::toString(emitRoot());
      packageArtifacts.insert(packageArtifacts.end(),
                              std::make_move_iterator(rootArtifacts.begin()),
                              std::make_move_iterator(rootArtifacts.end()));
      if (nativeEmission.valid()) {
        const auto status = nativeEmission.get();
        std::cerr << nativeLog.str();
        if (status)
          return status;
        if (store) {
          packageArtifacts.insert(
              packageArtifacts.end(),
              std::make_move_iterator(nativeArtifacts.begin()),
              std::make_move_iterator(nativeArtifacts.end()));
          for (const auto &entry : nativeObjects)
            packagesToStore.emplace_back(entry.package, entry.key);
        }
      }
      if (options.explain)
        std::cerr << rootLog.str();
      if (!rootError.empty()) {
        std::cerr << "nylon: error[backend]: " << rootError << " [N3184]\n";
        return 1;
      }
      if (backend.failed) {
        std::cerr << "nylon: error[assembly]: target assembly/code generation "
                     "rejected the program: [N2565]\n"
                  << backend.diagnostics;
        return 1;
      }
      if (!sharedBackend)
        backend.module.reset();
      if (sharedBackend && !rootUnits) {
        std::error_code error;
        std::filesystem::copy_file(
            backend.object.path.str().str(), objectPath,
            std::filesystem::copy_options::overwrite_existing, error);
        if (error)
          return ioFailure("cannot stage object output", error);
      }
      if (archive) {
        std::vector<llvm::NewArchiveMember> members;
        auto object = llvm::NewArchiveMember::getFile(objectPath, true);
        if (!object) {
          std::cerr << "nylon: error[io]: "
                    << llvm::toString(object.takeError()) << " [N3158]\n";
          return 1;
        }
        object->MemberName = "main.o";
        members.push_back(std::move(*object));
        std::unique_ptr<llvm::MemoryBuffer> runtimeBuffer;
        std::unique_ptr<llvm::object::Archive> runtimeArchive;
        if (!options.freestanding) {
          auto buffer = llvm::MemoryBuffer::getFile(runtimePath(options));
          if (!buffer)
            return ioFailure("cannot read runtime archive", buffer.getError());
          runtimeBuffer = std::move(*buffer);
          auto runtime =
              llvm::object::Archive::create(runtimeBuffer->getMemBufferRef());
          if (!runtime) {
            std::cerr << "nylon: error[link]: "
                      << llvm::toString(runtime.takeError()) << " [N3163]\n";
            return 1;
          }
          runtimeArchive = std::move(*runtime);
          llvm::Error error = llvm::Error::success();
          for (const auto &child : runtimeArchive->children(error)) {
            auto member = llvm::NewArchiveMember::getOldMember(child, true);
            if (!member) {
              llvm::consumeError(std::move(error));
              std::cerr << "nylon: error[link]: "
                        << llvm::toString(member.takeError()) << " [N3168]\n";
              return 1;
            }
            members.push_back(std::move(*member));
          }
          if (error) {
            std::cerr << "nylon: error[link]: "
                      << llvm::toString(std::move(error)) << " [N3152]\n";
            return 1;
          }
        }
        if (auto error = llvm::writeArchive(
                output.path, members, llvm::SymtabWritingMode::NormalSymtab,
                llvm::object::Archive::getDefaultKindForTriple(target), true,
                false)) {
          std::cerr << "nylon: error[link]: "
                    << llvm::toString(std::move(error)) << " [N3175]\n";
          return 1;
        }
      } else if (nativeLink) {
        std::vector<std::string> arguments{linker,
                                           "--target=" + options.target};
        std::string bundledLld;
        if (options.emit == "shared")
          arguments.push_back(target.isOSDarwin() ? "-dynamiclib" : "-shared");
        if (options.emit == "shared" && target.isOSDarwin())
          arguments.push_back(
              "-Wl,-install_name,@rpath/" +
              std::filesystem::path(options.output).filename().string());
        if (target.isOSBinFormatELF() && (rootUnits || !packagePaths.empty()))
          arguments.push_back("-Wl,--start-group");
        auto addInput = [&](const std::string &path, bool archiveInput) {
          bool whole = false;
          if (archiveInput) {
            auto retained = retainedArchive(path);
            if (!retained) {
              std::cerr << "nylon: error[link]: "
                        << llvm::toString(retained.takeError()) << " [N3171]\n";
              return false;
            }
            whole = *retained;
          }
          if (whole && target.isOSDarwin())
            arguments.insert(arguments.end(),
                             {"-Xlinker", "-force_load", "-Xlinker", path});
          else {
            if (whole && target.isOSBinFormatELF())
              arguments.push_back("-Wl,--whole-archive");
            arguments.push_back(path);
            if (whole && target.isOSBinFormatELF())
              arguments.push_back("-Wl,--no-whole-archive");
          }
          return true;
        };
        if (!addInput(objectPath, rootUnits))
          return 1;
        for (std::size_t index = 0; index < packagePaths.size(); ++index)
          if (!addInput(packagePaths[index],
                        packageObjects[index].identity.starts_with("native:")))
            return 1;
        arguments.push_back(runtimePath(options));
        if (target.isOSBinFormatELF() && (rootUnits || !packagePaths.empty()))
          arguments.push_back("-Wl,--end-group");
        arguments.push_back("-o");
        arguments.push_back(linked);
        if (!options.sysroot.empty())
          arguments.push_back("--sysroot=" + options.sysroot);
        for (const auto &library : linkLibraries)
          arguments.push_back("-l" + library);
        for (const auto &library : options.extraLibraries)
          arguments.push_back("-l" + library);
        if (llvm::Triple(options.target).isOSLinux()) {
          arguments.push_back("-fuse-ld=lld");
          if (options.cc == NYLON_CXX_PATH) {
            auto directory =
                std::filesystem::path(linker).parent_path().string();
            if (auto lld =
                    llvm::sys::findProgramByName("ld.lld", {directory})) {
              bundledLld = *lld;
              arguments.push_back("--ld-path=" + bundledLld);
            }
          }
          arguments.push_back("-pthread");
        }
        if (options.emit == "executable") {
          if (target.isOSBinFormatELF())
            arguments.push_back("-Wl,--gc-sections");
          else if (target.isOSDarwin())
            arguments.push_back("-Wl,-dead_strip");
        }
        if (options.sanitizers.contains("address")) {
          arguments.push_back("-fsanitize=address");
          arguments.push_back("-fno-sanitize-recover=all");
          arguments.push_back("-fno-omit-frame-pointer");
        } else if (options.sanitizers.contains("thread")) {
          arguments.push_back("-fsanitize=thread");
          arguments.push_back("-fno-sanitize-recover=all");
          arguments.push_back("-fno-omit-frame-pointer");
        }
#if NYLON_RUNTIME_SANITIZED
        else {
          arguments.push_back("-fsanitize=address,undefined");
          arguments.push_back("-fno-sanitize-recover=all");
        }
#endif
        if (target.isOSLinux() && options.emit == "executable")
          arguments.push_back("-Wl,--as-needed");
#ifdef NYLON_CLANG_LINK_PLANNER
        if (!bundledLld.empty() && options.emit == "executable" &&
            options.sysroot.empty() && options.sanitizers.empty())
          if (auto plan = planNativeLink(options.target, bundledLld, arguments))
            arguments = std::move(*plan);
#endif
        int linkStatus;
#ifdef NYLON_LLD_LINKER
        if (!bundledLld.empty() && arguments.front() == bundledLld)
          linkStatus = linkInProcess(arguments);
        else
#endif
        {
          std::vector<llvm::StringRef> refs(arguments.begin(), arguments.end());
          const auto linkLog = linked + ".link.log";
          const std::optional<llvm::StringRef> redirects[] = {
              std::nullopt, std::nullopt, llvm::StringRef(linkLog)};
          linkStatus = llvm::sys::ExecuteAndWait(refs.front(), refs,
                                                 std::nullopt, redirects);
          if (std::ifstream log(linkLog); log)
            if (std::ostringstream text; text << log.rdbuf())
              std::cerr << text.str();
          std::error_code ignored;
          std::filesystem::remove(linkLog, ignored);
        }
        if (linkStatus != 0) {
          std::cerr << "nylon: error[link]: native link failed [N2184]\n";
          return 1;
        }
        if (options.debugInfo && llvm::Triple(options.target).isOSDarwin()) {
          // ld64 only records a debug map to the temporary main.o, which is
          // deleted below; dsymutil folds the DWARF into OUTPUT.dSYM first.
          std::string tool;
          auto dir = std::filesystem::path(linker).parent_path().string();
          if (!dir.empty())
            if (auto found = llvm::sys::findProgramByName("dsymutil", {dir}))
              tool = *found;
          if (tool.empty())
            if (auto found = llvm::sys::findProgramByName("dsymutil"))
              tool = *found;
          if (tool.empty()) {
            std::cerr << "nylon: warning[debug]: dsymutil not found; the "
                         "executable has no debug symbols\n";
          } else {
            const auto bundle = options.output + ".dSYM";
            std::vector<llvm::StringRef> symbolArguments{tool, linked, "-o",
                                                         bundle};
            if (llvm::sys::ExecuteAndWait(tool, symbolArguments) != 0) {
              std::cerr << "nylon: error[debug]: dsymutil failed [N1239]\n";
              return 1;
            }
          }
        }
        if (auto error = llvm::sys::fs::rename(linked, output.path))
          return ioFailure("cannot move linked output", error);
      }
      if (store && !packageArtifacts.empty()) {
        bool stored = storeObjectArtifacts(*store, std::move(packageArtifacts));
        if (options.explain)
          for (const auto &[package, key] : packagesToStore)
            std::cerr << "nylon: "
                      << (package->identity.starts_with("native:")
                              ? "library object cache "
                              : "package object cache ")
                      << (stored ? "stored " : "could not store ")
                      << (package->identity.starts_with("native:")
                              ? package->identity.substr(7)
                              : package->identity)
                      << " " << key.substr(4, 12) << '\n';
      }
    }
  }
  if (auto error = llvm::sys::fs::rename(output.path, options.output)) {
    std::cerr << "nylon: error[io]: cannot publish output: " << error.message()
              << " [N0861]\n";
    return 1;
  }
  output.path.clear();
  return 0;
}

int emit(const Options &options, const Source &source,
         const ir::VerifiedProgram &program, const Diagnostics &diagnostics,
         const std::vector<PackageObject> &packageObjects,
         packages::Store *store, std::function<void()> releaseProgram) {
  if (outputOverwritesSource(options, source, diagnostics)) {
    std::cerr << "nylon: error[io]: output would overwrite the source [N2285]\n";
    return 1;
  }
  const llvm::Triple target(options.target);
  const bool debugBundle =
      options.debugInfo && target.isOSDarwin() &&
      (options.emit == "executable" || options.emit == "shared");
  if (options.emits.size() <= 1 && !debugBundle)
    return emitOne(options, source, program, diagnostics, packageObjects,
                   store, nullptr, releaseProgram);
  namespace fs = std::filesystem;
  TemporaryDirectory work;
  if (auto error = work.create(options.output + ".nylon-outputs"))
    return ioFailure("cannot stage requested outputs", error);
  const fs::path directory(work.path.str().str());
  std::error_code directoryError;
  fs::create_directory(directory / "outputs", directoryError);
  if (!directoryError)
    fs::create_directory(directory / "backups", directoryError);
  if (directoryError)
    return ioFailure("cannot prepare output staging", directoryError);
  struct Artifact {
    fs::path destination, staged, backup;
    bool existed = false, directory = false;
  };
  std::vector<Artifact> artifacts;
  BackendOutput backend;
  auto formats = options.emits;
  if (formats.empty())
    formats.push_back(options.emit);
  for (const auto &format : formats) {
    const auto suffix =
        formats.size() > 1 ? artifactSuffix(format, target) : "";
    Artifact artifact;
    artifact.destination = options.output + suffix;
    artifact.staged = directory / "outputs" / artifact.destination.filename();
    artifact.backup =
        directory / "backups" / ("backup-" + std::to_string(artifacts.size()));
    std::error_code error;
    if (fs::equivalent(source.path, artifact.destination, error)) {
      std::cerr << "nylon: error[io]: output would overwrite the source [N2285]\n";
      return 1;
    }
    error.clear();
    artifact.existed = fs::exists(artifact.destination, error);
    if (error)
      return ioFailure("cannot inspect output", error);
    if (artifact.existed) {
      fs::copy_file(artifact.destination, artifact.backup, error);
      if (error)
        return ioFailure("cannot preserve existing output", error);
    }
    Options selected = options;
    selected.emit = format;
    selected.output = artifact.staged.string();
    if (int status = emitOne(selected, source, program, diagnostics, {}, store,
                             &backend))
      return status;
    artifacts.push_back(std::move(artifact));
    const auto bundle = selected.output + ".dSYM";
    if (fs::exists(bundle, error)) {
      Artifact symbols;
      symbols.staged = bundle;
      symbols.destination = options.output + suffix + std::string(".dSYM");
      symbols.backup = directory / "backups" /
                       ("backup-" + std::to_string(artifacts.size()));
      symbols.existed = fs::exists(symbols.destination, error);
      if (error)
        return ioFailure("cannot inspect debug bundle", error);
      symbols.directory = true;
      artifacts.push_back(std::move(symbols));
    }
    if (error)
      return ioFailure("cannot inspect staged debug bundle", error);
  }
  for (std::size_t i = 0; i < artifacts.size(); ++i) {
    const auto &artifact = artifacts[i];
    std::error_code error;
    bool savedDirectory = false;
    if (artifact.directory && artifact.existed) {
      error = llvm::sys::fs::rename(artifact.destination.string(),
                                    artifact.backup.string());
      savedDirectory = !error;
    }
    if (!error)
      error = llvm::sys::fs::rename(artifact.staged.string(),
                                    artifact.destination.string());
    if (error) {
      for (std::size_t j = 0; j <= i; ++j) {
        std::error_code restore;
        const auto &previous = artifacts[j];
        if (j == i && previous.directory && !savedDirectory)
          continue;
        if (previous.directory && previous.existed) {
          fs::remove_all(previous.destination, restore);
          if (!restore)
            fs::rename(previous.backup, previous.destination, restore);
        } else if (previous.existed)
          fs::copy_file(previous.backup, previous.destination,
                        fs::copy_options::overwrite_existing, restore);
        else
          fs::remove(previous.destination, restore);
        if (restore)
          ioFailure("cannot restore " + previous.destination.string(), restore);
      }
      return ioFailure("cannot publish " + artifact.destination.string(),
                       error);
    }
  }
  return 0;
}
} // namespace nylon::driver
