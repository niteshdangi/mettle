#pragma once
#include "diagnostics/codes.h"
#include "source/source.h"
#include <algorithm>
#include <functional>
#include <mutex>
#include <optional>
#include <ostream>
#include <ranges>
#include <set>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

namespace nylon {
struct DiagnosticMessage {
  std::string kind;
  std::optional<Span> span;
  std::string message;
};

struct Diagnostic {
  std::string phase;
  Span span;
  std::string message;
  // "error" or "warning"; only lint findings are warnings.
  std::string severity = "error";
  std::vector<DiagnosticMessage> related;
  DiagnosticCode code = DiagnosticCode::Uncoded;
};

// Provenance of a compiler-generated source (an attribute expansion). Spans
// inside it map back to the user syntax that requested or shaped the code, so
// a diagnostic in generated code reports the offending user declaration and
// the attribute that generated it.
struct Generation {
  struct Mapping {
    std::size_t begin = 0, end = 0;
    Span target;
    // Unchanged text copied from `target`: positions inside keep their offset
    // and no generation note is printed.
    bool exact = false;
    // A mapping with its own provenance (a macro expansion) overrides the
    // generation's origin and description.
    Span origin{};
    std::string description{};
    std::optional<SyntaxContextPtr> syntaxContext{};
  };
  SourceId source = 0;
  Span origin;
  std::string description;
  std::vector<Mapping> mappings;
};

class GenerationRecord {
public:
  GenerationRecord(Generation generation)
      : GenerationRecord(
            std::make_shared<const Generation>(std::move(generation))) {}
  GenerationRecord(std::shared_ptr<const Generation> generation)
      : id(generation->source), owned(std::move(generation)) {}
  GenerationRecord(SourceId source, std::function<Generation()> load)
      : id(source), deferred(std::make_shared<Deferred>(std::move(load))) {}
  SourceId source() const { return id; }
  const Generation &get() const {
    if (owned)
      return *owned;
    std::call_once(deferred->once,
                   [&] { deferred->value.emplace(deferred->load()); });
    return *deferred->value;
  }

private:
  struct Deferred {
    explicit Deferred(std::function<Generation()> load)
        : load(std::move(load)) {}
    std::function<Generation()> load;
    mutable std::once_flag once;
    mutable std::optional<Generation> value;
  };
  SourceId id;
  std::shared_ptr<const Generation> owned;
  std::shared_ptr<const Deferred> deferred;
};

class Diagnostics {
public:
  auto registeredSources() const {
    return sources |
           std::views::transform(
               [](const auto &source) -> const Source & { return *source; });
  }
  auto registeredGenerations() const {
    return generations | std::views::transform(
                             [](const auto &generation) -> const Generation & {
                               return generation.get();
                             });
  }
  void registerSource(std::shared_ptr<const Source> source) {
    if (std::none_of(sources.begin(), sources.end(), [&](const auto &entry) {
          return entry->id == source->id;
        }))
      sources.push_back(std::move(source));
  }
  std::uint64_t syntaxContextCount() const { return syntaxIdentity; }
  void reserveSyntaxContexts(std::uint64_t count) { syntaxIdentity += count; }
  class SourceContext {
  public:
    SourceContext(Diagnostics &diagnostics, const Source &source)
        : diagnostics(diagnostics), previous(diagnostics.currentSource) {
      diagnostics.currentSource = source.id;
      auto found = std::find_if(
          diagnostics.sources.begin(), diagnostics.sources.end(),
          [&](const auto &entry) { return entry->id == source.id; });
      if (found == diagnostics.sources.end())
        diagnostics.sources.push_back(std::make_shared<const Source>(source));
    }
    ~SourceContext() { diagnostics.currentSource = previous; }
    SourceContext(const SourceContext &) = delete;
    SourceContext &operator=(const SourceContext &) = delete;

  private:
    Diagnostics &diagnostics;
    SourceId previous;
  };
  void error(std::string phase, Span span, std::string message,
             std::vector<DiagnosticMessage> related = {},
             DiagnosticCode code = DiagnosticCode::Uncoded) {
    add("error", std::move(phase), span, std::move(message), std::move(related),
        code);
  }
  void warning(std::string phase, Span span, std::string message) {
    add("warning", std::move(phase), span, std::move(message), {});
  }
  void add(std::string severity, std::string phase, Span span,
           std::string message, std::vector<DiagnosticMessage> related = {},
           DiagnosticCode code = DiagnosticCode::Uncoded) {
    if (span.source == 0)
      span.source = currentSource;
    // A repeated report of the same fault at the same place adds no
    // information.
    if (!reported
             .emplace(span.source, span.begin, span.end, phase, severity,
                      message)
             .second)
      return;
    items.push_back({std::move(phase), span, std::move(message),
                     std::move(severity), std::move(related), code});
  }
  void generated(Generation generation) {
    generations.emplace_back(std::move(generation));
  }
  void generated(std::shared_ptr<const Generation> generation) {
    generations.emplace_back(std::move(generation));
  }
  void generated(GenerationRecord generation) {
    generations.push_back(std::move(generation));
  }
  // Drops sources and generations registered after the given counts, undoing
  // a registration batch that failed before it was published.
  void discardRegistrations(std::size_t sourceCount,
                            std::size_t generationCount) {
    sources.erase(sources.begin() + std::min(sources.size(), sourceCount),
                  sources.end());
    generations.erase(generations.begin() +
                          std::min(generations.size(), generationCount),
                      generations.end());
  }
  SyntaxContextPtr makeSyntaxContext(std::vector<std::string> scope,
                                     Span definition) {
    return std::make_shared<const SyntaxContext>(
        SyntaxContext{std::move(scope), definition, ++syntaxIdentity});
  }
  SyntaxContextPtr syntaxContext(Span span) const {
    for (std::size_t depth = 0; depth < generations.size(); ++depth) {
      const auto *generation = findGeneration(span.source);
      if (!generation)
        return {};
      auto mapping = std::upper_bound(
          (*generation).mappings.begin(), (*generation).mappings.end(),
          span.begin, [](std::size_t offset, const Generation::Mapping &entry) {
            return offset < entry.begin;
          });
      if (mapping == (*generation).mappings.begin())
        return {};
      --mapping;
      if (span.begin >= mapping->end)
        return {};
      if (mapping->syntaxContext)
        return *mapping->syntaxContext;
      if (!mapping->exact)
        return {};
      auto offset = span.begin - mapping->begin;
      span = mapping->target;
      span.begin += offset;
    }
    return {};
  }
  // True for the generated source of an attribute or macro expansion.
  bool isGenerated(SourceId id) const {
    return std::any_of(generations.begin(), generations.end(),
                       [&](const auto &entry) { return entry.source() == id; });
  }
  bool empty() const { return items.empty(); }
  std::size_t count() const { return items.size(); }
  void print(const Source &source, std::ostream &out) const {
    for (const auto &item : items) {
      const auto code = item.code == DiagnosticCode::Uncoded && item.severity == "error"
                            ? catalogCode(item.phase, item.message)
                            : diagnosticCode(item.code);
      auto message = item.message;
      if (!code.empty())
        message += " [" + std::string(code) + "]";
      const auto *generation = findGeneration(item.span.source);
      if (!generation) {
        printItem(sourceOf(source, item.span), item.span.begin,
                  item.severity + "[" + item.phase + "]", message, out);
        printRelated(source, item, out);
        continue;
      }
      auto target = (*generation).origin;
      auto origin = (*generation).origin;
      auto description = (*generation).description;
      bool exact = false;
      for (const auto &mapping : (*generation).mappings)
        if (mapping.begin <= item.span.begin && item.span.begin < mapping.end) {
          target = mapping.target;
          exact = mapping.exact;
          if (exact)
            target.begin += item.span.begin - mapping.begin;
          if (!mapping.description.empty()) {
            origin = mapping.origin;
            description = mapping.description;
          }
          break;
        }
      printItem(sourceOf(source, target), target.begin,
                item.severity + "[" + item.phase + "]", message, out);
      printRelated(source, item, out);
      if (!exact &&
          (target.begin != origin.begin || target.source != origin.source))
        printItem(sourceOf(source, origin), origin.begin, "note",
                  "in generated code for " + description, out);
    }
  }
  std::vector<Diagnostic> items;
  // Debug locations use the invocation for macro-produced tokens, while
  // unchanged copied text keeps its original offset.
  Span debugSpan(Span span) const {
    for (std::size_t depth = 0; depth < generations.size(); ++depth) {
      const auto *generation = findGeneration(span.source);
      if (!generation)
        break;
      auto next = (*generation).origin;
      auto mapping = std::upper_bound(
          (*generation).mappings.begin(), (*generation).mappings.end(),
          span.begin, [](std::size_t offset, const Generation::Mapping &entry) {
            return offset < entry.begin;
          });
      if (mapping != (*generation).mappings.begin()) {
        --mapping;
        if (span.begin < mapping->end) {
          if (mapping->exact) {
            next = mapping->target;
            next.begin += span.begin - mapping->begin;
          } else if (!mapping->description.empty()) {
            next = mapping->origin;
          } else {
            next = mapping->target;
          }
        }
      }
      span = next;
    }
    return span;
  }

private:
  SourceId currentSource = 0;
  std::uint64_t syntaxIdentity = 0;
  std::set<std::tuple<SourceId, std::size_t, std::size_t, std::string,
                      std::string, std::string>>
      reported;
  std::vector<std::shared_ptr<const Source>> sources;
  std::vector<GenerationRecord> generations;
  const Generation *findGeneration(SourceId source) const {
    auto found = std::find_if(
        generations.begin(), generations.end(),
        [&](const auto &entry) { return entry.source() == source; });
    return found == generations.end() ? nullptr : &found->get();
  }
  const Source &sourceOf(const Source &fallback, Span span) const {
    auto found =
        std::find_if(sources.begin(), sources.end(), [&](const auto &entry) {
          return entry->id == span.source;
        });
    return found == sources.end() ? fallback : **found;
  }
  void printRelated(const Source &fallback, const Diagnostic &diagnostic,
                    std::ostream &out) const {
    for (const auto &message : diagnostic.related) {
      if (!message.span) {
        out << message.kind << ": " << message.message << '\n';
        continue;
      }
      printItem(sourceOf(fallback, *message.span), message.span->begin,
                message.kind, message.message, out);
    }
  }
  static void printItem(const Source &source, std::size_t position,
                        const std::string &label, const std::string &message,
                        std::ostream &out) {
    const auto offset = std::min(position, source.text.size());
    std::size_t line = 1, start = 0, column = 1;
    for (std::size_t i = 0; i < offset; ++i) {
      if (source.text[i] == '\n') {
        ++line;
        start = i + 1;
        column = 1;
      } else if ((static_cast<unsigned char>(source.text[i]) & 0xc0) != 0x80) {
        ++column;
      }
    }
    auto end = source.text.find('\n', start);
    if (end == std::string::npos)
      end = source.text.size();
    out << source.path << ':' << line << ':' << column << ": " << label << ": "
        << message << '\n'
        << printableUtf8(
               std::string_view(source.text).substr(start, end - start))
        << '\n';
    for (std::size_t i = start; i < offset; ++i)
      if ((static_cast<unsigned char>(source.text[i]) & 0xc0) != 0x80)
        out << (source.text[i] == '\t' ? '\t' : ' ');
    out << '^' << '\n';
  }
};

} // namespace nylon
