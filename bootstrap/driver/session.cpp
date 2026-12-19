#include "driver/session.h"
#include "diagnostics/codes.h"
#include "driver/cache.h"
#include "driver/checked_library.h"
#include "driver/options.h"
#include "lsp/json.h"
#include "support/limits.h"
#include <array>
#include <cerrno>
#include <cstdio>
#include <exception>
#include <iostream>
#include <limits>
#include <memory>
#include <system_error>
#ifdef _WIN32
#include <io.h>
#else
#include <unistd.h>
#endif

namespace nylon::driver {
namespace {
#ifdef _WIN32
constexpr auto descriptor = &_fileno;
constexpr auto duplicate = &_dup;
constexpr auto replace = &_dup2;
constexpr auto closeDescriptor = &_close;
#else
constexpr auto descriptor = &fileno;
constexpr auto duplicate = &dup;
constexpr auto replace = &dup2;
constexpr auto closeDescriptor = &close;
#endif

int redirect(int from, int to) {
  int result;
  do {
    result = replace(from, to);
  } while (result < 0 && errno == EINTR);
  return result;
}

class CapturedStream {
public:
  explicit CapturedStream(std::FILE *stream)
      : stream(stream), file(std::tmpfile(), &std::fclose) {
    if (!file)
      throw std::system_error(errno, std::generic_category(),
                              "cannot capture compiler output");
    do {
      previous = duplicate(descriptor(stream));
    } while (previous < 0 && errno == EINTR);
    if (previous < 0)
      throw std::system_error(errno, std::generic_category(),
                              "cannot preserve compiler output");
    if (redirect(descriptor(file.get()), descriptor(stream)) < 0) {
      auto failure = errno;
      closeDescriptor(previous);
      throw std::system_error(failure, std::generic_category(),
                              "cannot redirect compiler output");
    }
  }
  ~CapturedStream() {
    std::fflush(stream);
    if (redirect(previous, descriptor(stream)) < 0)
      std::terminate();
    closeDescriptor(previous);
  }
  CapturedStream(const CapturedStream &) = delete;
  CapturedStream &operator=(const CapturedStream &) = delete;
  std::string contents() {
    if (std::fflush(stream) || std::fseek(file.get(), 0, SEEK_SET))
      throw std::system_error(errno, std::generic_category(),
                              "cannot read compiler output");
    std::string result;
    std::array<char, 4096> bytes;
    while (auto count = std::fread(bytes.data(), 1, bytes.size(), file.get()))
      result.append(bytes.data(), count);
    if (std::ferror(file.get()))
      throw std::system_error(errno, std::generic_category(),
                              "cannot read compiler output");
    return result;
  }

private:
  std::FILE *stream;
  std::unique_ptr<std::FILE, decltype(&std::fclose)> file;
  int previous = -1;
};

int compile(const lsp::Json &request,
            const std::shared_ptr<LibraryQueries> &queries,
            const std::shared_ptr<pipeline::FunctionQueries> &functions) {
  auto arguments = request.find("arguments");
  auto values = arguments ? arguments->asArray() : nullptr;
  if (!values || values->empty() ||
      values->size() >=
          static_cast<std::size_t>(std::numeric_limits<int>::max())) {
    std::cerr
        << "nylon: error[request]: expected a nonempty arguments array [N1459]\n";
    return 2;
  }
  std::vector<std::string> strings{"nylon"};
  for (const auto &value : *values) {
    auto text = value.asString();
    if (!text || text->find('\0') != std::string::npos) {
      std::cerr
          << "nylon: error[request]: arguments must be strings without NUL [N0644]\n";
      return 2;
    }
    strings.push_back(*text);
  }
  if (strings[1] != "check" && strings[1] != "build") {
    std::cerr << "nylon: error[request]: resident requests support check and "
                 "build [N2463]\n";
    return 2;
  }
  std::vector<char *> argv;
  for (auto &value : strings)
    argv.push_back(value.data());
  argv.push_back(nullptr);
  auto selected = options(static_cast<int>(strings.size()), argv.data());
  if (!selected) {
    std::cerr << "nylon: invalid arguments; use --help\n";
    return 2;
  }
  selected->libraryQueries = queries;
  if (!selected->noCache)
    selected->functionQueries = functions;
  resetRuntimeIdentity();
  return run(*selected);
}
} // namespace

CompilationSession::CompilationSession()
    : queries(std::make_shared<LibraryQueries>()),
      functions(std::make_shared<pipeline::FunctionQueries>()) {
  (void)compilerIdentity();
}

lsp::Json CompilationSession::request(const lsp::Json &request) {
  std::string standardOutput, standardError;
  int status = 2;
  const auto previousHits = queries->hits();
  const auto previousFunctions = functions->hits();
  const auto previousInstances = functions->specializationHits();
  {
    std::cout.flush();
    std::cerr.flush();
    CapturedStream outputCapture(stdout), errorCapture(stderr);
    if (request.type() != lsp::Json::Type::Object) {
      std::cerr
          << "nylon: error[request]: expected one JSON object per line [N1499]\n";
    } else {
      try {
        status = compile(request, queries, functions);
      } catch (const std::exception &error) {
        std::cerr << "nylon: error[internal]: " << error.what() << " ["
                  << nylon::catalogCode("internal", error.what()) << "]\n";
        status = 1;
      }
    }
    std::cout.flush();
    std::cerr.flush();
    standardOutput = outputCapture.contents();
    standardError = errorCapture.contents();
  }
  auto id = request.find("id");
  return lsp::Json::object(
      {{"id", id ? *id : lsp::Json{}},
       {"status", lsp::Json::integer(status)},
       {"stdout", lsp::Json::string(std::move(standardOutput))},
       {"stderr", lsp::Json::string(std::move(standardError))},
       {"queryHits", lsp::Json::integer(queries->hits() - previousHits)},
       {"functionQueryHits",
        lsp::Json::integer(functions->hits() - previousFunctions)},
       {"instanceQueryHits",
        lsp::Json::integer(functions->specializationHits() -
                           previousInstances)}});
}

int compilationServer(std::istream &input, std::ostream &output) {
  CompilationSession session;
  std::string line;
  while (std::getline(input, line)) {
    auto request = line.size() <= limits::sourceBytes ? lsp::Json::parse(line)
                                                      : std::nullopt;
    output << session.request(request.value_or(lsp::Json{})).dump() << '\n'
           << std::flush;
    if (!output)
      return 1;
  }
  return input.bad() ? 1 : 0;
}
} // namespace nylon::driver
