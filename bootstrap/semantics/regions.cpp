#include "semantics/checker.h"
#include "semantics/region_solver.h"
#include "support/limits.h"
#include "support/path.h"
#include <algorithm>
#include <functional>
#include <regex>
#include <set>
#include <stdexcept>
#include <unordered_set>

namespace mettle {
std::vector<LexicalNameSyntax> resultSourceNames(const TypeSyntax &result,
                                                 const TypeSyntax &error) {
  std::vector<LexicalNameSyntax> names;
  std::set<std::pair<std::string, std::uint64_t>> seen;
  auto collect = [&](auto &&self, const TypeSyntax &syntax) -> void {
    for (const auto &name : syntax.sources)
      if (seen.emplace(name.spelling, name.context ? name.context->identity : 0)
              .second)
        names.push_back(name);
    if (syntax.nested)
      self(self, *syntax.nested);
    for (const auto &element : syntax.elements)
      self(self, element);
    for (const auto &argument : syntax.arguments)
      if (argument.type)
        self(self, *argument.type);
  };
  collect(collect, result);
  collect(collect, error);
  return names;
}
Type Checker::annotation(const TypeSyntax &syntax, Span span,
                         std::string_view owner) {
  if (auto imported = importedAnnotation(syntax))
    return *imported;
  if (syntax.empty())
    return Type::Unknown;
  if (syntax.form == TypeForm::Pinned) {
    const auto &element = syntax.elements.at(0);
    if (element.form == TypeForm::Owner) {
      // A pinned owner is its own allocation-library type with the owner's
      // layout; weak handles do not own the payload and cannot pin it.
      const char *pinnedOwner =
          element.ownerKind == OwnerKind::Heap          ? "alloc::boxed::Pinned"
          : element.ownerKind == OwnerKind::Shared      ? "alloc::arc::Pinned"
          : element.ownerKind == OwnerKind::LocalShared ? "alloc::rc::Pinned"
                                                        : nullptr;
      if (!pinnedOwner) {
        error("type", span, "weak handles cannot be pinned");
        return Type::Unknown;
      }
      if (annotation(*element.nested, span, owner) == Type::Unknown)
        return Type::Unknown;
      TypeSyntax nominal;
      nominal.name = pinnedOwner;
      GenericArgument argument;
      argument.type = element.nested;
      argument.span = span;
      nominal.arguments.push_back(std::move(argument));
      return annotation(nominal, span, owner);
    }
    auto value = annotation(element, span, owner);
    if (!checked.types->isView(value)) {
      error("type", span,
            "pinned requires a view or an owner; write `pinned heap T`, "
            "`pinned shared T` or `pinned local shared T` for owned storage");
      return Type::Unknown;
    }
    return checked.types->structural(AggregateKind::Pin, {value});
  }
  if (syntax.form == TypeForm::Owner) {
    auto payload = annotation(*syntax.nested, span, owner);
    if (payload == Type::Unknown)
      return Type::Unknown;
    TypeSyntax nominal;
    switch (syntax.ownerKind) {
    case OwnerKind::Heap:
      nominal.name = "alloc::boxed::Heap";
      break;
    case OwnerKind::Shared:
      nominal.name = "alloc::arc::Shared";
      break;
    case OwnerKind::LocalShared:
      nominal.name = "alloc::rc::LocalShared";
      break;
    case OwnerKind::Weak:
      nominal.name = "alloc::arc::Weak";
      break;
    case OwnerKind::LocalWeak:
      nominal.name = "alloc::rc::Weak";
      break;
    }
    GenericArgument argument;
    argument.type = syntax.nested;
    argument.span = span;
    nominal.arguments.push_back(std::move(argument));
    return annotation(nominal, span, owner);
  }
  if (syntax.form == TypeForm::Pointer)
    return checked.types->pointerType(
        annotation(syntax.elements.at(0), span, owner),
        syntax.name == "mut" ? ParameterMode::Mut : ParameterMode::Read);
  if (auto primitive = machineAnnotation(syntax, span, owner))
    return *primitive;
  if (syntax.form == TypeForm::Callable) {
    if (semanticAnnotationDepth)
      return callableRegionAnnotation(syntax, span, owner);
    auto depth = annotationRegionScopes.size();
    if (depth && syntax.callable && !syntax.callable->regions.empty()) {
      auto scope = annotationRegionScopes.back();
      for (const auto &name : syntax.callable->regions)
        scope.names[nameKey(name)] = RegionId::Unspecified;
      annotationRegionScopes.push_back(std::move(scope));
    }
    struct Scope {
      std::vector<AnnotationRegions> &scopes;
      std::size_t depth;
      ~Scope() { scopes.resize(depth); }
    } scope{annotationRegionScopes, depth};
    return callableAnnotation(syntax, span, owner);
  }
  if (auto interface = interfaceAnnotation(syntax, span, owner)) {
    if (checked.types->isConstant(*interface)) {
      error("type", span, "an associated constant cannot be used as a type");
      return Type::Unknown;
    }
    if (!syntax.view.empty())
      *interface = checked.types->viewType(
          *interface,
          syntax.view == "read" ? ParameterMode::Read : ParameterMode::Mut,
          annotationRegion(syntax, span));
    if (annotationRegionScopes.empty())
      semanticRegionAnnotations[&syntax] = *interface;
    return annotationRegionScopes.empty()
               ? checked.types->eraseRegions(*interface)
               : *interface;
  }
  if (syntax.form == TypeForm::Slice)
    return checked.types->sliceType(
        annotation(syntax.elements.at(0), span, owner));
  if (syntax.form != TypeForm::Named) {
    std::vector<Type> components;
    if (syntax.form == TypeForm::Optional)
      components.push_back(annotation(*syntax.nested, span, owner));
    else
      for (const auto &element : syntax.elements)
        components.push_back(annotation(element, span, owner));
    if (syntax.form == TypeForm::Array && syntax.countExpression) {
      auto count = constantType(*syntax.countExpression);
      if (count != Type::Unknown) {
        if (!isInteger(checked.types->parameter(count).valueType)) {
          error("type", span, "array length requires an integer constant");
          return Type::Unknown;
        }
        auto value = checked.types->scalarConstantValue(count);
        if (value && (value->negative || value->magnitude[1])) {
          error("limit", span, "array length limit exceeded");
          return Type::Unknown;
        }
        return checked.types->arrayType(components.at(0), count);
      }
      return Type::Unknown;
    }
    auto kind = syntax.form == TypeForm::Optional  ? AggregateKind::Optional
                : syntax.form == TypeForm::Outcome ? AggregateKind::Outcome
                : syntax.form == TypeForm::Tuple   ? AggregateKind::Tuple
                                                   : AggregateKind::Array;
    return checked.types->structural(kind, std::move(components), syntax.count);
  }
  if (syntax.nested) {
    auto payload = annotation(*syntax.nested, span, owner);
    return syntax.view.empty()
               ? payload
               : checked.types->viewType(payload,
                                         syntax.view == "read"
                                             ? ParameterMode::Read
                                             : ParameterMode::Mut,
                                         annotationRegion(syntax, span));
  }
  if (auto generic = genericAnnotation(syntax, span, owner))
    return implementationsRegistered && !genericDepth &&
                   !collectingInterfaceAssumptions
               ? normalizeGenericType(*generic, {}, span)
               : *generic;
  auto resolved = typeName(syntax.name, span, owner, syntax.context);
  if (!typeNames.contains(resolved))
    if (auto alias = aliases.find(resolved); alias != aliases.end()) {
      auto errorsBefore = reportedErrors;
      resolveAlias(alias->second, aliasDepth);
      // The alias already reported why it has no target.
      if (reportedErrors != errorsBefore && !typeNames.contains(resolved))
        return Type::Unknown;
    }
  if (auto type = typeNames.find(resolved); type != typeNames.end()) {
    if (!syntax.view.empty())
      return checked.types->viewType(type->second,
                                     syntax.view == "read" ? ParameterMode::Read
                                                           : ParameterMode::Mut,
                                     annotationRegion(syntax, span));
    return type->second;
  }
  static const std::regex unsupported("([iu](8|16|32|64|128|size)|f(32|64))");
  error(std::regex_match(syntax.name, unsupported) ? "feature" : "name", span,
        "unresolved or inaccessible type '" + displayPath(syntax.name) + "'",
        vocabularyHelp(syntax.name));
  return Type::Unknown;
}
Type Checker::semanticAnnotation(const TypeSyntax &syntax, Span span,
                                 std::string_view owner) {
  ++semanticAnnotationDepth;
  struct Scope {
    unsigned &depth;
    ~Scope() { --depth; }
  } scope{semanticAnnotationDepth};
  return annotation(syntax, span, owner);
}
std::vector<RegionId>
Checker::pushRegionParameters(const std::vector<GenericParameter> &parameters,
                              Span span) {
  AnnotationRegions scope;
  if (!annotationRegionScopes.empty()) {
    scope.names = annotationRegionScopes.back().names;
    scope.environment = annotationRegionScopes.back().environment;
  } else if (current) {
    const auto &outer = functionRegions(*current);
    scope.names = outer.names;
    scope.environment = outer.environment;
  }
  scope.scope =
      checked.types->regions().binder(scope.environment.universe, true);
  scope.environment.universe = scope.scope.universe;
  std::set<NameKey> names;
  for (const auto &parameter : parameters) {
    if (parameter.kind != GenericParameterKind::Region)
      continue;
    if (!names.insert(nameKey(parameter.name, parameter.context)).second)
      error("name", span,
            "duplicate region parameter '" + parameter.name + "'");
    auto identity = checked.types->regions().rigid(scope.scope, parameter.name);
    scope.names[nameKey(parameter.name, parameter.context)] = identity;
    scope.parameters.push_back(identity);
  }
  annotationRegionScopes.push_back(std::move(scope));
  for (const auto &parameter : parameters) {
    if (parameter.kind != GenericParameterKind::Region)
      continue;
    for (const auto &bound : parameter.bounds) {
      TypeSyntax source;
      source.sources.push_back({bound.name, span, bound.context});
      annotationRegionScopes.back().environment.assumptions.push_back(
          {annotationRegionScopes.back().names.at(
               nameKey(parameter.name, parameter.context)),
           annotationRegion(source, span)});
    }
  }
  return annotationRegionScopes.back().parameters;
}
void Checker::popRegionParameters() {
  if (annotationRegionScopes.empty())
    throw std::logic_error("unbalanced annotation region scope");
  annotationRegionScopes.pop_back();
}
const RegionEnvironment &Checker::regionEnvironment() const {
  if (!annotationRegionScopes.empty())
    return annotationRegionScopes.back().environment;
  if (current)
    if (auto found = functionRegionScopes.find(current);
        found != functionRegionScopes.end())
      return found->second.environment;
  return emptyRegionEnvironment;
}
void Checker::commitRegionEnvironment(RegionEnvironment environment) {
  if (!annotationRegionScopes.empty()) {
    annotationRegionScopes.back().environment = std::move(environment);
    return;
  }
  if (current)
    if (auto found = functionRegionScopes.find(current);
        found != functionRegionScopes.end()) {
      found->second.environment = std::move(environment);
      return;
    }
  emptyRegionEnvironment = std::move(environment);
}
RegionId Checker::annotationRegion(const TypeSyntax &syntax, Span span) {
  if (annotationRegionScopes.empty())
    return RegionId::Unspecified;
  auto &scope = annotationRegionScopes.back();
  if (syntax.sources.empty()) {
    if (scope.fallback != RegionId::Unspecified)
      return scope.fallback;
    if (scope.boundElision) {
      auto region = checked.types->regions().bound(scope.scope, "<elided>");
      scope.parameters.push_back(region);
      return region;
    }
    return checked.types->regions().inference(scope.scope);
  }
  std::vector<RegionId> sources;
  for (const auto &source : syntax.sources) {
    if (source.spelling == "static")
      sources.push_back(RegionId::Static);
    else if (auto found = scope.names.find(nameKey(source));
             found != scope.names.end())
      sources.push_back(found->second);
    else {
      error("name", span,
            "unknown associated region '" + source.spelling + "'");
      sources.push_back(RegionId::Unspecified);
    }
  }
  return checked.types->regions().intersection(std::move(sources));
}
RegionId Checker::regionReference(const LexicalNameSyntax &name, Span span) {
  if (name.spelling == "static")
    return RegionId::Static;
  const AnnotationRegions *scope = nullptr;
  if (!annotationRegionScopes.empty())
    scope = &annotationRegionScopes.back();
  else if (current)
    scope = &functionRegions(*current);
  if (scope)
    if (auto found = scope->names.find(nameKey(name));
        found != scope->names.end())
      return found->second;
  if (current && !annotationRegionScopes.empty())
    if (const auto &outer = functionRegions(*current);
        outer.names.contains(nameKey(name)))
      return outer.names.at(nameKey(name));
  for (std::size_t i = 0; i < module.functions.size(); ++i) {
    if (module.functions.native(i) && !module.functions.isMaterialized(i))
      continue;
    const auto &header = module.functions.header(i);
    if (header.span.source != span.source || header.span.begin > span.begin ||
        span.end > header.span.end)
      continue;
    const auto &function = module.functions[i];
    if (&function != current &&
        functionRegions(function).names.contains(nameKey(name))) {
      return functionRegions(function).names.at(nameKey(name));
    }
  }
  error("name", span, "unknown region argument '" + name.spelling + "'");
  return RegionId::Unspecified;
}
void Checker::assumeRegionConstraints(
    const std::vector<GenericConstraint> &constraints, Span span) {
  if (annotationRegionScopes.empty())
    return;
  auto &scope = annotationRegionScopes.back();
  for (const auto &constraint : constraints) {
    auto subject = scope.names.find(
        nameKey(constraint.subject.name, constraint.subject.context));
    if (subject == scope.names.end())
      continue;
    for (const auto &bound : constraint.bounds)
      scope.environment.assumptions.push_back(
          {subject->second,
           regionReference({bound.name, span, bound.context}, span)});
  }
}
Checker::AnnotationRegions
Checker::importedRegions(const DeclarationRegions &declaration) {
  AnnotationRegions result;
  result.names = declaration.names;
  result.parameters = declaration.parameters;
  result.environment.assumptions = declaration.assumptions;
  if (result.parameters.empty()) {
    result.scope = checked.types->regions().binder();
  } else {
    const auto &region =
        checked.types->regions().get(result.parameters.front());
    result.scope = {region.binder, region.universe};
    result.environment.universe = region.universe;
  }
  return result;
}

Checker::AnnotationRegions &Checker::functionRegions(const Function &function) {
  if (auto found = functionRegionScopes.find(&function);
      found != functionRegionScopes.end())
    return found->second;
  if (imported(function.span)) {
    const auto &contract = checked.importedDeclarations->functions
                               .at(module.functions.indexOf(&function))
                               ->materialize();
    return functionRegionScopes
        .emplace(&function, importedRegions(contract.contract().regions))
        .first->second;
  }
  AnnotationRegions scope;
  // A closure inherits its parent's regions; its copied generic parameters
  // name the same regions and are not new declarations.
  std::set<NameKey> inherited;
  if (auto closure = closureFunctions.find(&function);
      closure != closureFunctions.end()) {
    if (const auto *parent = checked.closureBodies[closure->second]->parent) {
      scope = functionRegions(*parent);
      for (const auto &[name, region] : scope.names)
        inherited.insert(name);
    }
  }
  scope.scope = checked.types->regions().binder(scope.environment.universe);
  auto add = [&](const std::vector<GenericParameter> &parameters,
                 const std::vector<GenericConstraint> &constraints) {
    for (const auto &parameter : parameters) {
      if (parameter.kind != GenericParameterKind::Region ||
          inherited.contains(nameKey(parameter.name, parameter.context)))
        continue;
      auto identity =
          checked.types->regions().bound(scope.scope, parameter.name);
      if (!scope.names
               .emplace(nameKey(parameter.name, parameter.context), identity)
               .second)
        error("name", function.span,
              "duplicate region parameter '" + parameter.name + "'");
      else
        scope.parameters.push_back(identity);
    }
    auto reference = [&](const TypeSyntax &name) {
      if (name.name == "static")
        return RegionId::Static;
      if (auto found = scope.names.find(nameKey(name.name, name.context));
          found != scope.names.end())
        return found->second;
      error("name", function.span,
            "unknown outlives region '" + name.name + "'");
      return RegionId::Unspecified;
    };
    for (const auto &parameter : parameters)
      if (parameter.kind == GenericParameterKind::Region)
        for (const auto &bound : parameter.bounds)
          scope.environment.assumptions.push_back(
              {scope.names.at(nameKey(parameter.name, parameter.context)),
               reference(bound)});
    for (const auto &constraint : constraints)
      if (auto found = scope.names.find(
              nameKey(constraint.subject.name, constraint.subject.context));
          found != scope.names.end())
        for (const auto &bound : constraint.bounds)
          scope.environment.assumptions.push_back(
              {found->second, reference(bound)});
  };
  bool copiedParameters =
      function.implicitGenericParameters != 0 &&
      (function.implementation >= 0 || !function.interfaceOwner.empty());
  if (copiedParameters)
    add(function.genericParameters, function.constraints);
  if (!copiedParameters && function.implementation >= 0 &&
      static_cast<std::size_t>(function.implementation) <
          module.implementations.size()) {
    const auto &owner = module.implementations[function.implementation];
    add(owner.genericParameters, owner.constraints);
  } else if (function.implementation < 0 && !function.interfaceOwner.empty()) {
    auto name = typeName(function.interfaceOwner, function.span);
    auto declaration = interfaceNames.find(name);
    if (declaration != interfaceNames.end()) {
      auto i = declaration->second;
      const auto &header = module.interfaces.header(i);
      if (header.name == function.interfaceOwner ||
          definitionName(header.span, header.name) ==
              typeName(function.interfaceOwner, function.span)) {
        const auto &owner = module.interfaces[i];
        if (copiedParameters)
          add({}, owner.constraints);
        else
          add(owner.genericParameters, owner.constraints);
      }
    }
  } else if (!copiedParameters && !function.owner.empty()) {
    // The resolved definition wins over a same-spelled type of another module.
    const auto qualified = typeName(function.owner, function.span);
    const Module::Product *selected = nullptr;
    const auto &owners = productsNamed(qualified);
    if (!owners.empty())
      selected = owners.front();
    if (!selected)
      for (std::size_t i = module.products.nativeSize();
           i < module.products.size(); ++i)
        if (module.products.header(i).name == function.owner) {
          selected = &module.products[i];
          break;
        }
    if (selected)
      add(selected->genericParameters, selected->constraints);
  }
  if (!copiedParameters)
    add(function.genericParameters, function.constraints);
  for (const auto &name : function.regions)
    if (std::none_of(function.genericParameters.begin(),
                     function.genericParameters.end(),
                     [&](const auto &parameter) {
                       return parameter.kind == GenericParameterKind::Region &&
                              parameter.name == name;
                     }) &&
        !scope.names.contains(nameKey(name, function.lexicalContext))) {
      auto identity = checked.types->regions().bound(scope.scope, name);
      scope.names.emplace(nameKey(name, function.lexicalContext), identity);
      scope.parameters.push_back(identity);
    }
  return functionRegionScopes.emplace(&function, std::move(scope))
      .first->second;
}
namespace {
bool namesRegion(const TypeSyntax &type) {
  if (!type.regions.empty() || (type.nested && namesRegion(*type.nested)))
    return true;
  for (const auto &element : type.elements)
    if (namesRegion(element))
      return true;
  for (const auto &argument : type.arguments)
    if (!argument.region.empty() ||
        (argument.type && namesRegion(*argument.type)))
      return true;
  return false;
}

using LexicalName = std::pair<std::string, std::uint64_t>;
LexicalName lexicalName(std::string_view name,
                        const SyntaxContextPtr &context) {
  return {std::string(name), context ? context->identity : 0};
}
LexicalName lexicalName(const LexicalNameSyntax &name) {
  return lexicalName(name.spelling, name.context);
}

struct RegionContext {
  RegionScope scope;
  RegionEnvironment environment;
  std::map<LexicalName, RegionId> names;
  std::map<LexicalName, Type> types;
  std::map<Type, Type> arguments{};
};
struct RegionSignature {
  RegionContext context;
  std::vector<Type> parameters;
  std::vector<RegionId> backing;
  Type result = Type::Unknown;
  Type error = Type::Unknown;
  std::vector<RegionId> quantified;
  std::vector<RegionOutlives> obligations;
  bool strict = false;
  Span span;
};
struct RegionSeed {
  RegionScope scope;
  RegionEnvironment environment;
  std::map<LexicalName, RegionId> names;
  std::vector<RegionId> parameters;
};
class RegionPass {
public:
  RegionPass(
      const Module &module, FunctionFactsTable &functions,
      std::unordered_map<const Node *, NodeFacts> &nodes,
      const std::unordered_map<const Pattern *, PatternFacts> &patterns,
      const std::unordered_map<const Node *, IterationPlan> &iterations,
      const std::vector<std::unique_ptr<ClosureFacts>> &closures,
      TypeStore &types, Diagnostics &diagnostics,
      interfaces::Database &interfaceData,
      std::vector<std::pair<Type, const Module::Product *>> products,
      const std::vector<RegionContract> &contracts,
      const std::unordered_map<const TypeSyntax *, Type> &annotations,
      const std::map<Type, LexicalName> &genericNames,
      std::map<std::size_t, RegionSeed> seeds,
      const ImportedDeclarations *imports,
      std::function<Type(
          Type, bool, std::span<const TypeBinding>, std::size_t, Span,
          const RegionEnvironment &, const std::function<Type(Type, Span)> &,
          const std::function<Type(Type, const TypeSyntax &, Span)> &)>
          normalizeContract,
      std::function<Type(Type, Type, std::size_t, Span,
                         const RegionEnvironment &)>
          eraseContract,
      std::function<bool(Type, interfaces::Property, std::size_t, Span,
                         const RegionEnvironment &)>
          propertyContract)
      : module(module), functions(functions), nodes(nodes), patterns(patterns),
        iterations(iterations), closures(closures), types(types),
        store(types.regions()), solver(store), relations(types, solver),
        diagnostics(diagnostics), interfaceData(interfaceData),
        products(std::move(products)), contracts(contracts),
        annotations(annotations), genericNames(genericNames),
        seeds(std::move(seeds)), imports(imports),
        normalizeContract(std::move(normalizeContract)),
        eraseContract(std::move(eraseContract)),
        propertyContract(std::move(propertyContract)),
        callableContracts(interfaceData.callableContracts) {}
  void run();

private:
  const Module &module;
  FunctionFactsTable &functions;
  std::unordered_map<const Node *, NodeFacts> &nodes;
  const std::unordered_map<const Pattern *, PatternFacts> &patterns;
  const std::unordered_map<const Node *, IterationPlan> &iterations;
  const std::vector<std::unique_ptr<ClosureFacts>> &closures;
  TypeStore &types;
  RegionStore &store;
  RegionSolver solver;
  RegionTypeSolver relations;
  Diagnostics &diagnostics;
  interfaces::Database &interfaceData;
  std::vector<std::pair<Type, const Module::Product *>> products;
  const std::vector<RegionContract> &contracts;
  const std::unordered_map<const TypeSyntax *, Type> &annotations;
  const std::map<Type, LexicalName> &genericNames;
  bool matchesGeneric(Type type, std::string_view name,
                      const SyntaxContextPtr &context) const {
    auto found = genericNames.find(type);
    return found != genericNames.end() &&
           found->second == lexicalName(name, context);
  }
  std::map<std::size_t, RegionSeed> seeds;
  const ImportedDeclarations *imports;
  std::optional<std::size_t>
  interfaceDeclaration(const Function &function) const {
    if (imports && imports->catalog) {
      std::string canonical;
      if (function.interfaceOwner.find("::") == std::string::npos)
        for (const auto &part : function.item.scope) {
          if (!canonical.empty())
            canonical += "::";
          canonical += part;
        }
      if (!canonical.empty())
        canonical += "::";
      canonical += function.interfaceOwner;
      if (auto native = imports->catalog->namedType(canonical);
          native && native->first == 2)
        return native->second;
    }
    for (std::size_t i = module.interfaces.nativeSize();
         i < module.interfaces.size(); ++i)
      if (module.interfaces.header(i).name == function.interfaceOwner)
        return i;
    return std::nullopt;
  }
  std::function<Type(
      Type, bool, std::span<const TypeBinding>, std::size_t, Span,
      const RegionEnvironment &, const std::function<Type(Type, Span)> &,
      const std::function<Type(Type, const TypeSyntax &, Span)> &)>
      normalizeContract;
  std::function<Type(Type, Type, std::size_t, Span, const RegionEnvironment &)>
      eraseContract;
  std::function<bool(Type, interfaces::Property, std::size_t, Span,
                     const RegionEnvironment &)>
      propertyContract;
  std::map<std::size_t, RegionSignature> signatures;
  RegionSignature &signatureFor(std::size_t index) {
    auto [found, inserted] = signatures.try_emplace(index);
    auto &signature = found->second;
    if (!inserted)
      return signature;
    const auto &syntax = module.functions.at(index);
    signature.span = syntax.span;
    if (!syntax.item.checkedImport)
      return signature;
    const auto &contract =
        types.callable(std::as_const(functions)[index].regionSignature);
    auto &context = signature.context;
    if (auto seed = seeds.find(index); seed != seeds.end()) {
      context.scope = seed->second.scope;
      context.environment = std::move(seed->second.environment);
      context.names = std::move(seed->second.names);
    } else {
      const auto &regions = imports->functions.at(index)->contract().regions;
      context.names = regions.names;
      context.environment.assumptions = regions.assumptions;
      if (regions.parameters.empty())
        context.scope = store.binder();
      else {
        const auto &region = store.get(regions.parameters.front());
        context.scope = {region.binder, region.universe};
        context.environment.universe = region.universe;
      }
    }
    signature.quantified = contract.regionParameters;
    signature.obligations = contract.regionRequirements;
    signature.backing = contract.parameterRegions;
    signature.result = contract.result;
    signature.error = contract.error;
    for (const auto &parameter : contract.parameters)
      signature.parameters.push_back(parameter.type);
    return signature;
  }
  RegionSignature *current = nullptr;
  const FunctionFacts *currentFacts = nullptr;
  std::size_t currentFunction = 0;
  std::vector<Type> locals;
  std::vector<RegionId> storage;
  std::unordered_map<const Node *, Type> expressions;
  std::unordered_map<const Node *, Type> expressionErrors;
  std::unordered_map<const Node *, Type> expectedTypes;
  std::unordered_map<const Node *, Type> callableAdaptations;
  std::unordered_map<const Node *, Type> capturingTypes;
  std::unordered_map<std::uint32_t, CallableType> closureDescriptors;
  std::vector<Type> *inferredReturns = nullptr;
  unsigned captureDepth = 0;
  // Locals of the current closure that hold a copied access-parameter
  // reference.
  std::map<std::size_t, ParameterMode> copiedAccess;
  std::vector<Type> decorating;
  std::vector<Type> substituting;
  std::vector<Type> wellformedActive;
  std::vector<RegionId> protectedInference;
  std::vector<std::pair<Type, Type>> inferringTypes;
  std::vector<std::pair<Type, Type>> inferringArguments;
  using NominalKey = std::tuple<Type, std::vector<RegionId>, std::vector<Type>>;
  struct NominalRegion {
    Type type;
    unsigned state = 0;
  };
  std::map<NominalKey, NominalRegion> nominalRegions;
  OverlayMap<Type, Type> &callableContracts;
  const NodeFacts &facts(const Node &node) const { return nodes.at(&node); }
  Type originalType(const Node &node) const {
    if (facts(node).opaqueSource != Type::Unknown)
      return facts(node).opaqueSource;
    if (facts(node).erasedSource != Type::Unknown)
      return facts(node).erasedSource;
    if (facts(node).ownerUnsizeSource != Type::Unknown)
      return facts(node).ownerUnsizeSource;
    if (facts(node).unsizedSource != Type::Unknown)
      return facts(node).unsizedSource;
    if (facts(node).reborrowSource != Type::Unknown)
      return facts(node).reborrowSource;
    return facts(node).type;
  }
  void error(Span span, std::string message, bool limit = false) {
    diagnostics.error(limit ? "limit" : "region", span, std::move(message));
  }
  RegionId source(const LexicalNameSyntax &name, const RegionContext &context,
                  Span span);
  RegionId sources(const TypeSyntax &syntax, RegionContext &context, Span span,
                   RegionId fallback);
  // `heap T from r` parses its clause onto the payload; for a plain payload it
  // names the owner's backing region, while an erased payload's clause bounds
  // its hidden borrows instead.
  const TypeSyntax &backingSyntax(const TypeSyntax &annotation, Type type) {
    if (annotation.form != TypeForm::Owner || !annotation.sources.empty() ||
        !annotation.nested || !types.isProduct(type) ||
        types.product(type).genericArguments.empty() ||
        types.isErased(types.product(type).genericArguments.front()))
      return annotation;
    return *annotation.nested;
  }
  void declare(RegionContext &context,
               const std::vector<LexicalNameSyntax> &names, Span span,
               std::vector<RegionId> *quantified = nullptr);
  void assumptions(const RegionContext &context,
                   const std::vector<GenericParameter> &parameters,
                   const std::vector<GenericConstraint> &constraints, Span span,
                   std::vector<RegionOutlives> &result);
  const Module::Product *declaration(Type type) const;
  Type decorate(Type type, const TypeSyntax &syntax, RegionContext &context,
                Span span, RegionId fallback = RegionId::Unspecified,
                bool stored = false);
  Type inferred(Type type, RegionId region);
  Type replace(Type type,
               const std::vector<std::pair<RegionId, RegionId>> &map);
  RegionId replace(RegionId region,
                   const std::vector<std::pair<RegionId, RegionId>> &map);
  void infer(Type actual, Type formal,
             std::vector<std::pair<RegionId, RegionId>> &bindings);
  void infer(RegionId actual, RegionId formal,
             std::vector<std::pair<RegionId, RegionId>> &bindings);
  bool require(Type actual, Type expected, Span span, bool enforce = false,
               Type contract = Type::Unknown);
  void requireArgument(Type actual, Type expected, bool exclusive, Span span,
                       bool enforce, Type contract = Type::Unknown);
  void require(RegionId longer, RegionId shorter, Span span);
  Type merge(Type left, Type right, Span span);
  RegionId backing(const Node &node);
  Type expression(const Node &node);
  Type call(const Node &node, bool operatorIndex = false);
  Type receiver(Type actual, RegionId &location, const ReceiverPlan &plan,
                Span span, bool bounded = false);
  Type closure(const Node &node);
  void expectType(const Node &node, Type expected);
  void pattern(const Pattern &pattern, Type type, RegionId region);
  void resultSources(std::size_t index);
  std::vector<RegionId> contained(Type type) const;
  void withinFlows(std::size_t index);
  Type signatureType(std::size_t index);
  Type normalize(Type type, std::span<const TypeBinding> bindings,
                 std::size_t function, Span span,
                 const RegionEnvironment &environment,
                 bool callableSignature = true);
  Type normalizeValue(Type type, Span span);
  Type callableBound(Type type, RegionContext &context, Span span);
  void withinBounds(const std::vector<GenericParameter> &parameters,
                    const std::vector<GenericConstraint> &constraints,
                    const std::vector<TypeBinding> &arguments,
                    const RegionContext &declaration,
                    const std::vector<std::pair<RegionId, RegionId>> &bindings,
                    Span span);
  void callableArguments(const std::vector<GenericParameter> &parameters,
                         const std::vector<GenericConstraint> &constraints,
                         const std::vector<TypeBinding> &arguments,
                         RegionContext &declaration, RegionContext &caller,
                         Span span,
                         std::vector<std::pair<RegionId, RegionId>> &bindings);
  void inferArguments(Type pattern, Type actual,
                      std::vector<TypeBinding> &bindings,
                      std::set<Type> &inferred, const std::set<Type> &fixed,
                      Span span);
  Type unsized(Type source, Type target);
  // An array argument the checker unsized to a slice formal.
  Type unsizedArgument(Type actual, Type formal) {
    return types.isSlice(formal) && types.isProduct(actual) &&
                   types.product(actual).kind == AggregateKind::Array
               ? unsized(actual, formal)
               : actual;
  }
  Type erased(Type source, Type target, Span span);
  void wellformed(Type type, Span span, bool indirect = false,
                  bool tail = false, unsigned depth = 0);
};
RegionId RegionPass::source(const LexicalNameSyntax &name,
                            const RegionContext &context, Span span) {
  if (name.spelling == "static")
    return RegionId::Static;
  auto found = context.names.find(lexicalName(name));
  if (found != context.names.end())
    return found->second;
  error(span, "unknown region or view source '" + name.spelling + "'");
  return RegionId::Unspecified;
}
RegionId RegionPass::sources(const TypeSyntax &syntax, RegionContext &context,
                             Span span, RegionId fallback) {
  if (syntax.sources.empty())
    return fallback;
  std::vector<RegionId> dependencies;
  for (const auto &name : syntax.sources)
    dependencies.push_back(source(name, context, span));
  return store.intersection(std::move(dependencies));
}
void RegionPass::declare(RegionContext &context,
                         const std::vector<LexicalNameSyntax> &names, Span span,
                         std::vector<RegionId> *quantified) {
  for (const auto &name : names) {
    auto region = store.bound(context.scope, name.spelling);
    if (!context.names.emplace(lexicalName(name), region).second)
      error(span, "duplicate region parameter '" + name.spelling + "'");
    else if (quantified)
      quantified->push_back(region);
  }
}
void RegionPass::assumptions(const RegionContext &context,
                             const std::vector<GenericParameter> &parameters,
                             const std::vector<GenericConstraint> &constraints,
                             Span span, std::vector<RegionOutlives> &result) {
  auto add = [&](const LexicalNameSyntax &name,
                 const std::vector<TypeSyntax> &bounds) {
    auto found = context.names.find(lexicalName(name));
    if (found == context.names.end())
      return;
    for (const auto &bound : bounds)
      result.push_back({found->second, source({bound.name, span, bound.context},
                                              context, span)});
  };
  for (const auto &parameter : parameters)
    if (parameter.kind == GenericParameterKind::Region)
      add({parameter.name, parameter.nameSpan, parameter.context},
          parameter.bounds);
  for (const auto &constraint : constraints)
    add({constraint.subject.name, constraint.span, constraint.subject.context},
        constraint.bounds);
}
const Module::Product *RegionPass::declaration(Type type) const {
  while (types.isProduct(type)) {
    const auto &record = types.product(type);
    auto next = record.regionOrigin != Type::Unknown ? record.regionOrigin
                                                     : record.genericOrigin;
    if (next == Type::Unknown)
      break;
    type = next;
  }
  for (const auto &[identity, syntax] : products)
    if (identity == type)
      return &module.products[module.products.indexOf(syntax)];
  if (imports && imports->catalog && types.isProduct(type) &&
      types.product(type).regionPattern != Type::Unknown)
    if (auto entry = imports->catalog->namedType(types.name(type));
        entry && entry->first == 0)
      return &module.products[entry->second];
  return nullptr;
}
Type RegionPass::decorate(Type type, const TypeSyntax &syntax,
                          RegionContext &context, Span span, RegionId fallback,
                          bool stored) {
  bool boundParameter = false;
  if (auto found = annotations.find(&syntax); found != annotations.end()) {
    type = found->second;
    boundParameter = syntax.form == TypeForm::Named && !syntax.nested &&
                     types.isParameter(type) &&
                     context.arguments.contains(type);
    if (!context.arguments.empty()) {
      std::vector<TypeBinding> bindings;
      for (const auto &[parameter, argument] : context.arguments)
        bindings.push_back({parameter, argument});
      type = types.substitute(type, bindings);
    }
  }
  if (type == Type::Unknown || type == Type::Never)
    return type;
  if (!types.isView(type) && !syntax.sources.empty())
    fallback = sources(syntax, context, span, fallback);
  if (boundParameter)
    return type;
  if (syntax.form == TypeForm::Named && !syntax.name.empty()) {
    auto found = context.types.find(lexicalName(syntax.name, syntax.context));
    if (found != context.types.end() && !syntax.nested)
      return found->second;
  }
  if (types.isErased(type)) {
    auto descriptor = types.erased(type);
    auto nested = context;
    for (std::size_t i = 0;
         i < syntax.binders.size() && i < descriptor.regionParameters.size();
         ++i)
      nested.names[lexicalName(syntax.binders[i])] =
          descriptor.regionParameters[i];
    const auto &definition =
        std::as_const(interfaceData).definitions[descriptor.declaration];
    std::size_t position = 0;
    for (const auto &argument : syntax.arguments) {
      if (!argument.region.empty())
        continue;
      if (argument.binding.empty()) {
        if (argument.type && position < descriptor.arguments.size())
          descriptor.arguments[position] =
              decorate(descriptor.arguments[position], *argument.type, nested,
                       argument.span, fallback, stored);
        ++position;
      } else if (argument.type) {
        for (auto &binding : descriptor.associated)
          for (const auto &item : definition.associated)
            if (binding.parameter == item.parameter &&
                item.name == argument.binding)
              binding.argument =
                  decorate(binding.argument, *argument.type, nested,
                           argument.span, fallback, stored);
      }
    }
    if (auto self = context.arguments.find(definition.self);
        self != context.arguments.end()) {
      const auto &declaration = module.interfaces[descriptor.declaration];
      nested.types[lexicalName("Self", declaration.nameContext)] = self->second;
      const auto supplied = position;
      position = 0;
      std::size_t region = 0;
      for (const auto &parameter : declaration.genericParameters) {
        if (parameter.kind == GenericParameterKind::Region) {
          if (region < descriptor.regionArguments.size())
            nested.names[lexicalName(parameter.name, parameter.context)] =
                descriptor.regionArguments[region++];
          continue;
        }
        if (position >= descriptor.arguments.size() ||
            position >= definition.parameters.size())
          break;
        if (position >= supplied && !parameter.defaultType.empty())
          descriptor.arguments[position] =
              decorate(descriptor.arguments[position], parameter.defaultType,
                       nested, span, fallback, stored);
        nested.arguments[definition.parameters[position]] =
            descriptor.arguments[position];
        nested.types[lexicalName(parameter.name, parameter.context)] =
            descriptor.arguments[position];
        ++position;
      }
    }
    return types.erasedType(std::move(descriptor));
  }
  if (types.isPointer(type)) {
    auto record = types.pointer(type);
    auto payload = syntax.elements.empty() ? TypeSyntax{} : syntax.elements[0];
    return types.pointerType(
        decorate(record.payload, payload, context, span, fallback, false),
        record.mode);
  }
  if (types.isView(type)) {
    auto record = types.view(type);
    const auto &payload = syntax.nested ? *syntax.nested : TypeSyntax{};
    auto region = sources(
        syntax, context, span,
        record.region == RegionId::Unspecified ? fallback : record.region);
    if (region == RegionId::Unspecified) {
      if (stored)
        diagnostics.error(
            "type", span,
            "nested stored view field requires a declared region source");
      region = store.inference(context.scope);
    }
    record.payload =
        decorate(record.payload, payload, context, span, region, stored);
    return types.viewType(record.payload, record.mode, region);
  }
  if (types.isFunctionPointer(type) && syntax.callable) {
    auto descriptor = types.callable(type);
    if (descriptor.parameters.size() != syntax.callable->parameters.size()) {
      error(span, "incompatible callable bound parameter counts");
      return type;
    }
    auto nested = context;
    nested.scope = store.binder(context.scope.universe);
    nested.environment.universe = nested.scope.universe;
    const auto checkedRegions = descriptor.regionParameters;
    const auto checkedParameters = descriptor.parameterRegions;
    descriptor.regionParameters.clear();
    descriptor.parameterRegions.clear();
    // Regions the checker already quantified are renamed into this binder, so
    // elided results keep naming their parameter.
    std::vector<RegionBinding> renamed;
    for (const auto &name : syntax.callable->regions) {
      auto region = store.bound(nested.scope, name.spelling);
      nested.names[lexicalName(name)] = region;
      descriptor.regionParameters.push_back(region);
      for (auto checked : checkedRegions)
        if (store.get(checked).name == name.spelling)
          renamed.push_back({checked, region});
    }
    descriptor.regionUniverse = nested.scope.universe;
    for (std::size_t i = 0; i < descriptor.parameters.size(); ++i) {
      auto region = sources(syntax.callable->parameters[i].annotation, nested,
                            span, store.bound(nested.scope, "<parameter>"));
      descriptor.parameterRegions.push_back(region);
      if (!syntax.callable->parameters[i].name.empty())
        nested.names[lexicalName(
            syntax.callable->parameters[i].name,
            syntax.callable->parameters[i].annotation.context)] = region;
      // As for function parameters, an elided payload region of a
      // `read`/`mut` parameter is its own quantified region.
      auto payloadRegion = region;
      bool viewed = !types.isView(descriptor.parameters[i].type) &&
                    (descriptor.parameters[i].mode == ParameterMode::Read ||
                     descriptor.parameters[i].mode == ParameterMode::Mut);
      if (viewed)
        payloadRegion = store.bound(nested.scope, "<elided>");
      descriptor.parameters[i].type =
          decorate(descriptor.parameters[i].type,
                   syntax.callable->parameters[i].annotation, nested, span,
                   payloadRegion, stored);
      if (viewed) {
        auto used = contained(descriptor.parameters[i].type);
        if (std::find(used.begin(), used.end(), payloadRegion) != used.end())
          descriptor.regionParameters.push_back(payloadRegion);
      }
      if ((descriptor.parameters[i].mode == ParameterMode::Read ||
           descriptor.parameters[i].mode == ParameterMode::Mut ||
           types.containsViews(descriptor.parameters[i].type)) &&
          store.get(region).kind == RegionKind::Bound &&
          store.get(region).binder == nested.scope.binder &&
          std::find(descriptor.regionParameters.begin(),
                    descriptor.regionParameters.end(),
                    region) == descriptor.regionParameters.end())
        descriptor.regionParameters.push_back(region);
      if (i < checkedParameters.size())
        renamed.push_back({checkedParameters[i], region});
    }
    descriptor.result = types.substituteRegions(descriptor.result, renamed);
    descriptor.error = types.substituteRegions(descriptor.error, renamed);
    descriptor.result = decorate(
        descriptor.result, syntax.callable->result, nested, span,
        descriptor.parameterRegions.size() == 1 ? descriptor.parameterRegions[0]
                                                : fallback,
        stored);
    descriptor.error = decorate(
        descriptor.error, syntax.callable->error, nested, span,
        descriptor.parameterRegions.size() == 1 ? descriptor.parameterRegions[0]
                                                : fallback,
        stored);
    descriptor.abiResult = descriptor.result;
    return types.callableType(std::move(descriptor));
  }
  if (types.isSlice(type)) {
    const auto &element =
        syntax.elements.empty() ? TypeSyntax{} : syntax.elements[0];
    return types.sliceType(decorate(types.slice(type).element, element, context,
                                    span, fallback, stored));
  }
  if (!types.isProduct(type))
    return type;
  if (types.product(type).kind == AggregateKind::Ref ||
      types.product(type).kind == AggregateKind::RefMut) {
    auto kind = types.product(type).kind;
    auto owner = types.view(types.product(type).components[0]).payload;
    auto payload = types.product(owner)
                       .fields[cellPayloadField(types.product(owner).kind)]
                       .type;
    const auto *argument =
        syntax.arguments.empty() ? nullptr : syntax.arguments[0].type.get();
    payload = decorate(payload, argument ? *argument : TypeSyntax{}, context,
                       span, fallback, stored);
    auto lifetime = sources(syntax, context, span, fallback);
    if (lifetime == RegionId::Unspecified) {
      if (stored)
        diagnostics.error(
            "type", span,
            "stored borrow guard requires a declared region source");
      lifetime = store.inference(context.scope);
    }
    return types.structural(
        kind,
        {types.viewType(types.structural(AggregateKind::RefCell, {payload}),
                        ParameterMode::Read, lifetime)});
  }
  if (decorating.size() > limits::typeDepth) {
    error(span, "region well-formedness nesting limit exceeded", true);
    return type;
  }
  decorating.push_back(type);
  const auto kind = types.product(type).kind;
  const auto arrayCount = types.product(type).arrayCount;
  const auto fieldCount = types.product(type).fields.size();
  std::vector<TypeField> fields;
  std::vector<RegionId> arguments;
  Type result = Type::Unknown;
  if (const auto *product = declaration(type)) {
    fields = types.product(type).fields;
    auto origin = type;
    while (types.product(origin).regionOrigin != Type::Unknown)
      origin = types.product(origin).regionOrigin;
    if (types.product(origin).genericOrigin != Type::Unknown)
      origin = types.product(origin).genericOrigin;
    auto nested = context;
    auto declaredRegions =
        regionNames(product->genericParameters, product->regions, product->span,
                    product->nameContext);
    for (const auto &name : declaredRegions)
      nested.names.erase(lexicalName(name));
    std::vector<LexicalNameSyntax> suppliedRegions = syntax.regions;
    if (suppliedRegions.empty())
      for (const auto &argument : syntax.arguments)
        if (!argument.region.empty())
          suppliedRegions.push_back(argument.region);
    if (!suppliedRegions.empty() &&
        suppliedRegions.size() != declaredRegions.size()) {
      error(span, "region argument count does not match type '" +
                      product->name + "'");
    }
    for (std::size_t i = 0; i < declaredRegions.size(); ++i) {
      auto argument =
          i < suppliedRegions.size() ? source(suppliedRegions[i], context, span)
          : fallback != RegionId::Unspecified ? fallback
                                              : store.inference(context.scope);
      arguments.push_back(argument);
      nested.names[lexicalName(declaredRegions[i])] = argument;
    }
    // `pinned heap T` keeps the owner syntax (and possibly its sources) one
    // level down.
    const TypeSyntax *owner = syntax.form == TypeForm::Owner ? &syntax
                              : syntax.form == TypeForm::Pinned &&
                                      !syntax.elements.empty() &&
                                      syntax.elements[0].form == TypeForm::Owner
                                  ? &syntax.elements[0]
                                  : nullptr;
    std::size_t argumentIndex = 0, typeIndex = 0;
    std::vector<Type> typeArguments;
    auto parameters = types.product(origin).genericParameters;
    const auto genericArguments = types.product(type).genericArguments;
    for (const auto &parameter : product->genericParameters) {
      if (parameter.kind == GenericParameterKind::Region)
        continue;
      while (argumentIndex < syntax.arguments.size() &&
             !syntax.arguments[argumentIndex].region.empty())
        ++argumentIndex;
      if (typeIndex < parameters.size()) {
        auto argument = typeIndex < genericArguments.size()
                            ? genericArguments[typeIndex]
                            : parameters[typeIndex];
        if (auto actual = context.arguments.find(parameters[typeIndex]);
            actual != context.arguments.end())
          argument = actual->second;
        else if (argumentIndex < syntax.arguments.size() &&
                 syntax.arguments[argumentIndex].type) {
          const auto &argumentSyntax = *syntax.arguments[argumentIndex].type;
          argument = decorate(argument, argumentSyntax, context, span, fallback,
                              stored);
          // An erased handle payload (`Heap<any I from r>`) is bounded like
          // `heap any I`: by its `from` sources, else by nothing borrowed.
          if (types.isErased(argument) &&
              !ownerSpelling(types.product(origin).name).empty())
            argument = types.erasedBound(
                argument, !argumentSyntax.sources.empty()
                              ? sources(argumentSyntax, context, span, fallback)
                          : !syntax.sources.empty()
                              ? sources(syntax, context, span, fallback)
                              : RegionId::Static);
        } else if (owner && typeIndex == 0 && owner->nested) {
          // An owned erased payload is bounded by the owner's `from`
          // sources; without them it holds no borrow.
          auto bound = fallback;
          if (!owner->nested->sources.empty())
            bound = sources(*owner->nested, context, span, fallback);
          else if (owner != &syntax && !owner->sources.empty())
            bound = sources(*owner, context, span, fallback);
          else if (syntax.sources.empty())
            bound = RegionId::Static;
          bool erasedPayload = types.isErased(argument);
          argument = decorate(argument, *owner->nested, context, span,
                              erasedPayload ? bound : fallback, stored);
          if (erasedPayload && types.isErased(argument))
            argument = types.erasedBound(argument, bound);
        } else if (!parameter.defaultType.empty())
          // A defaulted argument names the product's own region parameters.
          argument = decorate(argument, parameter.defaultType, nested, span,
                              fallback, stored);
        else
          argument = inferred(argument, store.inference(context.scope));
        nested.types[lexicalName(parameter.name, parameter.context)] = argument;
        nested.arguments[parameters[typeIndex]] = argument;
        typeArguments.push_back(argument);
      }
      ++typeIndex;
      ++argumentIndex;
    }
    auto base = type;
    while (types.product(base).regionOrigin != Type::Unknown)
      base = types.product(base).regionOrigin;
    NominalKey key{base, arguments, typeArguments};
    auto found = nominalRegions.find(key);
    if (found != nominalRegions.end() && found->second.state != 0) {
      decorating.pop_back();
      return found->second.type;
    }
    if (found == nominalRegions.end()) {
      auto shell = types.regionalShell(base, arguments, typeArguments,
                                       types.product(origin).regionPattern);
      found =
          nominalRegions.emplace(std::move(key), NominalRegion{shell}).first;
    }
    found->second.state = 1;
    result = found->second.type;
    nested
        .types[lexicalName("Self", diagnostics.syntaxContext(product->span))] =
        result;
    std::size_t field = product->enumeration ? 1 : 0;
    auto member = [&](const Parameter &parameter) {
      if (field < fields.size()) {
        fields[field].type = decorate(fields[field].type, parameter.annotation,
                                      nested, parameter.span, fallback, true);
        ++field;
      }
    };
    if (product->enumeration) {
      for (const auto &variant : product->variants)
        for (const auto &parameter : variant.fields)
          member(parameter);
    } else
      for (const auto &parameter : product->fields)
        member(parameter);
    std::vector<RegionOutlives> obligations;
    assumptions(nested, product->genericParameters, product->constraints, span,
                obligations);
    for (const auto &edge : obligations) {
      auto answer =
          solver.outlives(edge.longer, edge.shorter, context.environment);
      if (answer != RegionAnswer::Proven)
        error(span,
              "type region arguments do not satisfy declared outlives "
              "constraints",
              answer == RegionAnswer::Inconclusive);
    }
    types.defineProduct(result, std::move(fields));
    found->second.state = 2;
    std::vector<TypeBinding> bindings;
    for (std::size_t i = 0; i < parameters.size() && i < typeArguments.size();
         ++i)
      bindings.push_back({parameters[i], typeArguments[i]});
    std::vector<std::pair<RegionId, RegionId>> regions;
    callableArguments(product->genericParameters, product->constraints,
                      bindings, nested, context, span, regions);
    if (!regions.empty())
      result = replace(result, regions);
    decorating.pop_back();
    return result;
  } else {
    const auto payloads = types.product(type).components;
    if (payloads.empty() || kind == AggregateKind::Opaque)
      fields = types.product(type).fields;
    std::vector<Type> components;
    for (std::size_t index = 0; index < payloads.size(); ++index) {
      const TypeSyntax *element = nullptr;
      if (syntax.form == TypeForm::Optional && syntax.nested)
        element = syntax.nested.get();
      else if (!syntax.elements.empty())
        element =
            &syntax.elements[kind == AggregateKind::Array
                                 ? 0
                                 : std::min(index, syntax.elements.size() - 1)];
      else if (index < syntax.arguments.size() && syntax.arguments[index].type)
        element = syntax.arguments[index].type.get();
      // `AtomicPtr<T>` names the pointee, not the pointer payload itself.
      TypeSyntax pointerPayload;
      if (kind == AggregateKind::Atomic && element &&
          types.isPointer(payloads[index])) {
        pointerPayload.form = TypeForm::Pointer;
        pointerPayload.elements.push_back(*element);
        element = &pointerPayload;
      }
      components.push_back(decorate(payloads[index],
                                    element ? *element : TypeSyntax{}, context,
                                    span, fallback, stored));
    }
    if (!components.empty() && kind != AggregateKind::Opaque) {
      result = kind == AggregateKind::Array && arrayCount != Type::Unknown
                   ? types.arrayType(components[0], arrayCount)
                   : types.structural(kind, std::move(components),
                                      static_cast<std::uint32_t>(fieldCount));
    } else {
      for (auto &field : fields)
        if (field.name != "<tag>")
          field.type = decorate(field.type, TypeSyntax{}, context, span,
                                fallback, stored);
    }
  }
  decorating.pop_back();
  return result == Type::Unknown
             ? types.regionalProduct(type, std::move(fields),
                                     std::move(arguments))
             : result;
}
Type RegionPass::inferred(Type type, RegionId region) {
  if (!requiresRegionProof(type, types))
    return type;
  if (std::find(decorating.begin(), decorating.end(), type) != decorating.end())
    return type;
  decorating.push_back(type);
  auto result = type;
  if (types.isView(type)) {
    auto view = types.view(type);
    result = types.viewType(inferred(view.payload, region), view.mode, region);
  } else if (types.isProduct(type)) {
    const auto &record = types.product(type);
    const auto kind = record.kind;
    const auto count = record.arrayCount;
    const auto fieldCount = record.fields.size();
    if (kind == AggregateKind::VarArgs && record.name == "core::ffi::VaList") {
      result = types.regionalProduct(type, record.fields, {region});
    } else if (kind == AggregateKind::Array && !record.components.empty()) {
      auto element = inferred(record.components[0], region);
      result = count == Type::Unknown ? types.structural(AggregateKind::Array,
                                                         {element}, fieldCount)
                                      : types.arrayType(element, count);
    } else if (!record.components.empty() && kind != AggregateKind::Opaque &&
               !declaration(type)) {
      // Structural aggregates carry their payloads as components, as in
      // `decorate`.
      auto components = record.components;
      for (auto &component : components)
        component = inferred(component, region);
      result = types.structural(kind, std::move(components),
                                static_cast<std::uint32_t>(fieldCount));
    } else {
      auto fields = record.fields;
      for (auto &field : fields)
        field.type = inferred(field.type, region);
      result = types.regionalProduct(type, std::move(fields), {});
    }
  }
  decorating.pop_back();
  return result;
}
RegionId
RegionPass::replace(RegionId region,
                    const std::vector<std::pair<RegionId, RegionId>> &map) {
  for (const auto &[parameter, argument] : map)
    if (parameter == region)
      return argument;
  const auto &record = store.get(region);
  if (record.kind == RegionKind::Intersection) {
    auto sources = record.sources;
    for (auto &source : sources)
      source = replace(source, map);
    return store.intersection(std::move(sources));
  }
  return region;
}
Type RegionPass::replace(
    Type type, const std::vector<std::pair<RegionId, RegionId>> &map) {
  if (map.empty())
    return type;
  if (!types.isFunctionPointer(type)) {
    std::vector<RegionBinding> bindings;
    for (const auto &[parameter, argument] : map)
      bindings.push_back({parameter, argument});
    return types.substituteRegions(type, bindings);
  }
  if (std::find(substituting.begin(), substituting.end(), type) !=
      substituting.end())
    return type;
  substituting.push_back(type);
  auto result = type;
  if (types.isProjection(type)) {
    std::vector<RegionBinding> bindings;
    for (const auto &[parameter, argument] : map)
      bindings.push_back({parameter, argument});
    result = types.substituteRegions(type, bindings);
  } else if (types.isView(type)) {
    auto view = types.view(type);
    result = types.viewType(replace(view.payload, map), view.mode,
                            replace(view.region, map));
  } else if (types.isProduct(type)) {
    auto record = types.product(type);
    for (auto &field : record.fields)
      field.type = replace(field.type, map);
    for (auto &argument : record.regionArguments)
      argument = replace(argument, map);
    auto origin =
        record.regionOrigin == Type::Unknown ? type : record.regionOrigin;
    result = types.regionalProduct(origin, std::move(record.fields),
                                   std::move(record.regionArguments));
  } else if (types.isFunctionPointer(type)) {
    auto descriptor = types.callable(type);
    for (auto &parameter : descriptor.parameters)
      parameter.type = replace(parameter.type, map);
    descriptor.result = replace(descriptor.result, map);
    descriptor.error = replace(descriptor.error, map);
    for (auto &region : descriptor.parameterRegions)
      region = replace(region, map);
    for (auto &requirement : descriptor.regionRequirements) {
      requirement.longer = replace(requirement.longer, map);
      requirement.shorter = replace(requirement.shorter, map);
    }
    descriptor.abiResult = descriptor.result;
    result = types.callableType(std::move(descriptor));
  }
  substituting.pop_back();
  return result;
}
void RegionPass::infer(RegionId actual, RegionId formal,
                       std::vector<std::pair<RegionId, RegionId>> &bindings) {
  if (store.get(formal).kind != RegionKind::Inference ||
      actual == RegionId::Unspecified ||
      std::find(protectedInference.begin(), protectedInference.end(), actual) !=
          protectedInference.end())
    return;
  for (auto &binding : bindings)
    if (binding.first == formal) {
      binding.second = store.intersection({binding.second, actual});
      return;
    }
  bindings.emplace_back(formal, actual);
}
void RegionPass::infer(Type actual, Type formal,
                       std::vector<std::pair<RegionId, RegionId>> &bindings) {
  if (actual == formal)
    return;
  auto pair = std::pair{actual, formal};
  if (std::find(inferringTypes.begin(), inferringTypes.end(), pair) !=
      inferringTypes.end())
    // A cycle through a recursive type (a function-pointer result naming its
    // own aggregate) revisits a pair whose bindings are already being
    // collected by the active frame; repeating it adds nothing.
    return;
  inferringTypes.push_back(pair);
  struct Pop {
    std::vector<std::pair<Type, Type>> &active;
    ~Pop() { active.pop_back(); }
  } pop{inferringTypes};
  if (types.isView(actual) && types.isView(formal)) {
    auto from = types.view(actual), to = types.view(formal);
    infer(from.region, to.region, bindings);
    infer(from.payload, to.payload, bindings);
  } else if (types.isErased(actual) && types.isErased(formal)) {
    const auto from = types.erased(actual), to = types.erased(formal);
    if (from.declaration == to.declaration) {
      if (from.bound != RegionId::Unspecified &&
          to.bound != RegionId::Unspecified)
        infer(from.bound, to.bound, bindings);
      for (std::size_t p = 0;
           p < from.regionArguments.size() && p < to.regionArguments.size();
           ++p)
        infer(from.regionArguments[p], to.regionArguments[p], bindings);
      for (std::size_t p = 0;
           p < from.arguments.size() && p < to.arguments.size(); ++p)
        infer(from.arguments[p], to.arguments[p], bindings);
    }
  } else if (types.isSlice(formal)) {
    // Slices and the arrays unsized into them bind through their elements.
    auto element = types.slice(formal).element;
    if (types.isSlice(actual))
      infer(types.slice(actual).element, element, bindings);
    else if (types.isProduct(actual) &&
             types.product(actual).kind == AggregateKind::Array &&
             types.product(actual).components.size() == 1)
      infer(types.product(actual).components[0], element, bindings);
  } else if (types.isProduct(actual) && types.isProduct(formal)) {
    auto from = types.product(actual), to = types.product(formal);
    if (from.kind == AggregateKind::Array && to.kind == AggregateKind::Array &&
        from.components.size() == 1 && to.components.size() == 1) {
      infer(from.components[0], to.components[0], bindings);
      return;
    }
    // Same nominal origins keep their region arguments aligned even when a
    // specialization has a different erased region pattern.
    const bool sameOrigin = from.regionOrigin != Type::Unknown &&
                            from.regionOrigin == to.regionOrigin;
    const bool samePattern = from.regionPattern != Type::Unknown &&
                             from.regionPattern == to.regionPattern;
    if ((sameOrigin || samePattern) &&
        from.regionArguments.size() == to.regionArguments.size() &&
        from.genericArguments.size() == to.genericArguments.size()) {
      for (std::size_t i = 0; i < from.regionArguments.size(); ++i)
        infer(from.regionArguments[i], to.regionArguments[i], bindings);
      for (std::size_t i = 0; i < from.genericArguments.size(); ++i)
        infer(from.genericArguments[i], to.genericArguments[i], bindings);
      return;
    }
    if (from.fields.size() == to.fields.size())
      for (std::size_t i = 0; i < from.fields.size(); ++i)
        infer(from.fields[i].type, to.fields[i].type, bindings);
  } else if (types.isFunctionPointer(actual) &&
             types.isFunctionPointer(formal)) {
    auto from = types.callable(actual), to = types.callable(formal);
    auto protectedCount = protectedInference.size();
    protectedInference.insert(protectedInference.end(),
                              from.regionParameters.begin(),
                              from.regionParameters.end());
    for (std::size_t i = 0;
         i < from.parameters.size() && i < to.parameters.size(); ++i) {
      infer(from.parameters[i].type, to.parameters[i].type, bindings);
      if (i < from.parameterRegions.size() && i < to.parameterRegions.size())
        infer(from.parameterRegions[i], to.parameterRegions[i], bindings);
    }
    infer(from.result, to.result, bindings);
    infer(from.error, to.error, bindings);
    protectedInference.resize(protectedCount);
  }
}
// `contract` is the declared type before call-site region bindings: a region
// inferred as `static` from an argument is not a declared `static` contract.
bool RegionPass::require(Type actual, Type expected, Span span, bool enforce,
                         Type contract) {
  bool callable = types.isFunctionPointer(expected);
  auto dependencies =
      contained(contract == Type::Unknown ? expected : contract);
  bool staticContract = std::find(dependencies.begin(), dependencies.end(),
                                  RegionId::Static) != dependencies.end();
  if (!current->strict && !enforce && !callable && !staticContract)
    return true;
  actual = normalizeValue(actual, span);
  expected = normalizeValue(expected, span);
  auto result =
      relations.coerce(actual, expected, current->context.environment);
  if (result != RegionAnswer::Proven && !callable) {
    // Either side may hold the inference regions a coercion must bind.
    std::vector<std::pair<RegionId, RegionId>> bindings;
    infer(actual, expected, bindings);
    infer(expected, actual, bindings);
    auto environment = current->context.environment;
    bool valid = !bindings.empty();
    for (const auto &[variable, value] : bindings)
      valid &= solver.instantiate(variable, value, environment) ==
               RegionAnswer::Proven;
    if (valid) {
      result = relations.coerce(actual, expected, environment);
      if (result == RegionAnswer::Proven)
        current->context.environment = std::move(environment);
    }
  }
  if (result != RegionAnswer::Proven) {
    diagnostics.error(
        result == RegionAnswer::Inconclusive ? "limit" : "region", span,
        result == RegionAnswer::Inconclusive
            ? "region constraint solving is inconclusive"
        : relations.erasedBoundRejected()
            ? "erased owner payload view does not outlive the expected "
              "from sources"
            : "view region or invariant payload does not satisfy its "
              "declared relationship");
  }
  return result == RegionAnswer::Proven;
}
// An exclusive argument is invariant: the reverse relation is checked only
// once the forward one holds, so a violation is reported a single time.
void RegionPass::requireArgument(Type actual, Type expected, bool exclusive,
                                 Span span, bool enforce, Type contract) {
  if (require(actual, expected, span, enforce, contract) && exclusive)
    require(expected, actual, span, enforce, contract);
}
void RegionPass::require(RegionId longer, RegionId shorter, Span span) {
  auto result = solver.outlives(longer, shorter, current->context.environment);
  if (result != RegionAnswer::Proven)
    error(span,
          result == RegionAnswer::Inconclusive
              ? "outlives constraint solving is inconclusive"
              : "viewed source does not outlive the required region",
          result == RegionAnswer::Inconclusive);
}
Type RegionPass::merge(Type left, Type right, Span span) {
  if (left == right || right == Type::Never)
    return left;
  if (left == Type::Never)
    return right;
  if (types.isView(left) && types.isView(right)) {
    auto a = types.view(left), b = types.view(right);
    auto payload = a.payload;
    if (a.mode == ParameterMode::Mut) {
      require(a.payload, b.payload, span);
      require(b.payload, a.payload, span);
    } else
      payload = merge(a.payload, b.payload, span);
    return types.viewType(payload, a.mode,
                          store.intersection({a.region, b.region}));
  }
  if (types.isProduct(left) && types.isProduct(right)) {
    auto a = types.product(left), b = types.product(right);
    if (a.kind == AggregateKind::Array && b.kind == AggregateKind::Array &&
        a.arrayCount == b.arrayCount && a.fields.size() == b.fields.size()) {
      auto element = merge(a.components[0], b.components[0], span);
      return a.arrayCount == Type::Unknown
                 ? types.structural(AggregateKind::Array, {element},
                                    a.fields.size())
                 : types.arrayType(element, a.arrayCount);
    }
    if (a.fields.size() == b.fields.size()) {
      for (std::size_t i = 0; i < a.fields.size(); ++i)
        a.fields[i].type = merge(a.fields[i].type, b.fields[i].type, span);
      auto regions = a.regionArguments;
      if (regions.size() == b.regionArguments.size())
        for (std::size_t i = 0; i < regions.size(); ++i)
          regions[i] = store.intersection({regions[i], b.regionArguments[i]});
      return types.regionalProduct(left, std::move(a.fields),
                                   std::move(regions));
    }
  }
  return left;
}
RegionId RegionPass::backing(const Node &node) {
  if (node.kind == Kind::Group || node.kind == Kind::Field ||
      node.kind == Kind::Index) {
    auto type = expression(*node.children[0]);
    if (types.isView(type))
      return types.view(type).region;
    return backing(*node.children[0]);
  }
  if (node.kind == Kind::Unary && (node.text == "read" || node.text == "mut"))
    return backing(*node.children[0]);
  if (node.kind == Kind::Unary && node.text == "*") {
    auto type = expression(*node.children[0]);
    if (types.isView(type))
      return types.view(type).region;
    // A dereferenced raw pointer is unbounded: the unsafe code asserts that
    // the referent lives as long as the borrow it creates.
    if (types.isPointer(type))
      return RegionId::Static;
  }
  if (facts(node).slot >= 0 &&
      static_cast<std::size_t>(facts(node).slot) < storage.size())
    return storage[facts(node).slot];
  return store.local(current->context.scope);
}
void RegionPass::pattern(const Pattern &syntax, Type type, RegionId region) {
  auto found = patterns.find(&syntax);
  if (found == patterns.end())
    return;
  type = normalizeValue(type, syntax.span);
  if (found->second.slot >= 0 &&
      static_cast<std::size_t>(found->second.slot) < locals.size()) {
    auto slot = static_cast<std::size_t>(found->second.slot);
    locals[slot] = type;
    if (currentFacts->locals[slot].patternView)
      locals[slot] = types.viewType(
          type, types.view(currentFacts->locals[slot].type).mode, region);
    storage[slot] = region;
  }
  for (std::size_t i = 0; i < syntax.children.size(); ++i) {
    if (syntax.kind == PatternKind::Or || syntax.kind == PatternKind::At) {
      pattern(syntax.children[i], type, region);
      continue;
    }
    auto child = type;
    while (types.isView(child))
      child = types.view(child).payload;
    if (types.isProduct(child)) {
      auto field = i < found->second.fields.size()
                       ? found->second.fields[i]
                       : static_cast<std::uint32_t>(i);
      if (field < types.product(child).fields.size())
        child = types.product(child).fields[field].type;
    }
    pattern(syntax.children[i], child, region);
  }
}
Type RegionPass::receiver(Type actual, RegionId &location,
                          const ReceiverPlan &plan, Span span, bool bounded) {
  // The plan was made on the checked type, where a closure argument is only
  // its callable; the same nominal instance still names the plan's source.
  auto sameSource = [&](auto &&self, Type left, Type right) -> bool {
    left = types.eraseRegions(left);
    right = types.eraseRegions(right);
    if (left == right)
      return true;
    if (types.isView(left) && types.isView(right))
      return types.view(left).mode == types.view(right).mode &&
             self(self, types.view(left).payload, types.view(right).payload);
    return types.isProduct(left) && types.isProduct(right) &&
           types.product(left).genericOrigin != Type::Unknown &&
           types.product(left).genericOrigin ==
               types.product(right).genericOrigin;
  };
  while (types.isView(actual) && !sameSource(sameSource, actual, plan.source)) {
    location = types.view(actual).region;
    actual = types.view(actual).payload;
    bounded = true;
  }
  for (const auto &step : plan.steps) {
    if (step.kind == ReceiverStep::Kind::Borrow) {
      actual = types.viewType(actual, step.mode, location);
      bounded = true;
      continue;
    }
    if (step.kind == ReceiverStep::Kind::Native) {
      if (!types.isView(actual)) {
        error(span, "receiver plan requires a view at its native dereference");
        return inferred(plan.target, location);
      }
      const auto view = types.view(actual);
      location = bounded && view.mode == ParameterMode::Mut
                     ? store.intersection({location, view.region})
                     : view.region;
      actual = view.payload;
      bounded = true;
      continue;
    }
    if (step.kind == ReceiverStep::Kind::Unsize) {
      actual = unsized(actual, step.target);
      bounded = true;
      continue;
    }
    if (step.kind == ReceiverStep::Kind::Erase) {
      actual = erased(actual, step.target, span);
      bounded = true;
      continue;
    }
    if (step.callee < 0 ||
        static_cast<std::size_t>(step.callee) >= module.functions.size()) {
      error(span, "receiver projection has no checked signature");
      return inferred(plan.target, location);
    }
    auto callee = static_cast<std::size_t>(step.callee);
    const auto &signature = signatureFor(callee);
    if (signature.parameters.size() != 1 || signature.backing.empty()) {
      error(span, "receiver projection has an incompatible checked signature");
      return inferred(plan.target, location);
    }
    std::vector<std::pair<RegionId, RegionId>> substitution, bindings;
    for (auto region : signature.quantified)
      substitution.emplace_back(region,
                                store.inference(current->context.scope));
    for (auto region : signature.backing)
      if (store.get(region).kind == RegionKind::Bound &&
          std::none_of(substitution.begin(), substitution.end(),
                       [&](auto entry) { return entry.first == region; }))
        substitution.emplace_back(region,
                                  store.inference(current->context.scope));
    std::vector<TypeBinding> typesBound;
    for (std::size_t i = 0; i < functions[callee].genericParameters.size() &&
                            i < step.typeArguments.size();
         ++i)
      typesBound.push_back(
          {functions[callee].genericParameters[i], step.typeArguments[i]});
    std::set<Type> inferredParameters, fixedParameters;
    inferArguments(signature.parameters[0], actual, typesBound,
                   inferredParameters, fixedParameters, span);
    auto descriptor = types.substitute(
        replace(signatureType(callee), substitution), typesBound);
    descriptor = normalize(descriptor, {}, currentFunction, span,
                           current->context.environment);
    const auto call = types.callable(descriptor);
    auto formal = call.parameters[0].type;
    infer(actual, formal, bindings);
    infer(location, replace(signature.backing[0], substitution), bindings);
    for (std::size_t pass = 0; pass <= signature.obligations.size(); ++pass) {
      bool changed = false;
      for (auto edge : signature.obligations) {
        auto shorter = replace(edge.shorter, substitution);
        auto longer = replace(replace(edge.longer, substitution), bindings);
        if (store.get(shorter).kind == RegionKind::Inference &&
            store.get(longer).kind != RegionKind::Inference) {
          auto previous = replace(shorter, bindings);
          infer(longer, shorter, bindings);
          changed |= previous != replace(shorter, bindings);
        }
      }
      if (!changed)
        break;
    }
    for (const auto &[variable, value] : bindings) {
      auto environment = current->context.environment;
      auto answer = solver.instantiate(variable, value, environment);
      if (answer != RegionAnswer::Proven)
        error(span, "receiver projection region would escape its binder",
              answer == RegionAnswer::Inconclusive);
    }
    for (auto edge : signature.obligations)
      require(replace(replace(edge.longer, substitution), bindings),
              replace(replace(edge.shorter, substitution), bindings), span);
    require(location,
            replace(replace(signature.backing[0], substitution), bindings),
            span);
    formal = replace(formal, bindings);
    require(actual, formal, span, true);
    if (step.mode == ParameterMode::Mut)
      require(formal, actual, span, true);
    auto result = replace(call.result, bindings);
    if (!types.isView(result)) {
      error(span, "receiver projection does not return a view");
      return inferred(plan.target, location);
    }
    const auto view = types.view(result);
    location = view.region;
    actual = view.payload;
    bounded = true;
  }
  return actual;
}
Type RegionPass::call(const Node &node, bool operatorIndex) {
  const bool receiverCall = facts(node).method || operatorIndex;
  const auto parameterForArgument = [&](std::size_t argument) {
    if (operatorIndex)
      return argument + 1;
    return argument < facts(node).argumentOrder.size()
               ? facts(node).argumentOrder[argument]
               : argument;
  };
  std::optional<Type> methodReceiver;
  RegionId methodLocation = RegionId::Unspecified;
  if (receiverCall && !node.children.empty() &&
      (operatorIndex || !node.children[0]->children.empty())) {
    const auto &syntax =
        operatorIndex ? *node.children[0] : *node.children[0]->children[0];
    auto actual = expression(syntax);
    methodLocation = backing(syntax);
    if (facts(node).optional) {
      while (types.isView(actual)) {
        methodLocation = types.view(actual).region;
        actual = types.view(actual).payload;
      }
      if (types.isProduct(actual) &&
          types.product(actual).kind == AggregateKind::Optional &&
          types.product(actual).fields.size() > 1)
        actual = types.product(actual).fields[1].type;
      if (actual == Type::Never && facts(node).receiverPlan)
        actual = inferred(facts(node).receiverPlan->source, methodLocation);
    }
    if (facts(node).receiverPlan)
      actual = receiver(actual, methodLocation, *facts(node).receiverPlan,
                        node.span);
    methodReceiver = actual;
  }
  std::vector<std::pair<RegionId, RegionId>> argumentRegions;
  if (facts(node).callee >= 0 &&
      static_cast<std::size_t>(facts(node).callee) < module.functions.size()) {
    const auto &signature = signatureFor(facts(node).callee);
    for (auto region : signature.quantified)
      argumentRegions.emplace_back(region,
                                   store.inference(current->context.scope));
    std::vector<TypeBinding> checkedArguments;
    const auto &generics =
        functions[static_cast<std::size_t>(facts(node).callee)]
            .genericParameters;
    for (std::size_t i = 0;
         i < generics.size() && i < facts(node).typeArguments.size(); ++i)
      checkedArguments.push_back({generics[i], facts(node).typeArguments[i]});
    for (std::size_t i = 1; i < node.children.size(); ++i) {
      auto parameter = operatorIndex ? i
                       : i - 1 < facts(node).argumentOrder.size()
                           ? facts(node).argumentOrder[i - 1]
                           : i - 1;
      if (parameter >= signature.parameters.size())
        continue;
      auto formal = signature.parameters[parameter];
      if (types.isParameter(formal) &&
          types.parameter(formal).callableConstraint == Type::Unknown &&
          facts(*node.children[i]).callableCoercion != Type::Unknown)
        continue;
      // A higher-ranked callable bound gives the closure its binder.
      if (types.isParameter(formal) &&
          types.parameter(formal).callableConstraint != Type::Unknown) {
        const auto &callee = module.functions[facts(node).callee];
        const TypeSyntax *found = nullptr;
        auto scan = [&](const std::vector<TypeSyntax> &bounds) {
          for (const auto &bound : bounds)
            if (bound.form == TypeForm::Callable && bound.callable)
              found = &bound;
        };
        for (const auto &generic : callee.genericParameters)
          if (matchesGeneric(formal, generic.name, generic.context))
            scan(generic.bounds);
        for (const auto &constraint : callee.constraints)
          if (matchesGeneric(formal, constraint.subject.name,
                             constraint.subject.context))
            scan(constraint.bounds);
        if (found) {
          auto context = signature.context;
          formal = decorate(types.parameter(formal).callableConstraint, *found,
                            context, node.span);
        }
      }
      // The checked arguments are region-erased; a closure's expected
      // signature must name the region-bearing types already known here.
      auto refined = checkedArguments;
      // A receiver embeds its closures' own types, which the checked argument
      // only knows as callables, so it is matched by nominal origin.
      auto refine = [&](Type known, bool byOrigin) {
        const Type given = known;
        while (types.isView(known))
          known = types.view(known).payload;
        if (!types.isProduct(known))
          return;
        const auto erased = types.eraseRegions(known);
        const auto origin = types.product(known).genericOrigin;
        auto matches = [&](Type candidate) {
          return types.isProduct(candidate) &&
                 (types.eraseRegions(candidate) == erased ||
                  (byOrigin && origin != Type::Unknown &&
                   types.product(candidate).genericOrigin == origin));
        };
        for (auto &binding : refined) {
          if (binding.argument == known || binding.argument == given)
            continue;
          if (matches(binding.argument))
            binding.argument = known;
          else if (types.isView(binding.argument) && types.isView(given) &&
                   types.view(binding.argument).mode ==
                       types.view(given).mode &&
                   matches(types.view(binding.argument).payload))
            binding.argument = given;
        }
      };
      if (methodReceiver)
        refine(*methodReceiver, true);
      for (std::size_t earlier = 1; earlier < i; ++earlier)
        if (node.children[earlier]->kind != Kind::Closure)
          refine(expression(*node.children[earlier]), false);
      expectType(*node.children[i],
                 replace(types.substitute(formal, refined), argumentRegions));
    }
  } else if (facts(node).indirect) {
    auto callable = expression(*node.children[0]);
    while (types.isView(callable))
      callable = types.view(callable).payload;
    if (facts(node).receiverPlan)
      callable = facts(node).receiverPlan->target;
    if (types.isCallable(callable)) {
      auto descriptor = types.callable(callable);
      if (auto found = closureDescriptors.find(callable.index());
          found != closureDescriptors.end())
        descriptor = found->second;
      for (std::size_t i = 1;
           i < node.children.size() && i <= descriptor.parameters.size(); ++i)
        expectType(*node.children[i], descriptor.parameters[i - 1].type);
    }
  }
  std::vector<Type> arguments;
  std::vector<RegionId> argumentLocations;
  for (std::size_t i = 1; i < node.children.size(); ++i) {
    auto actual = expression(*node.children[i]);
    auto location = backing(*node.children[i]);
    if (facts(*node.children[i]).borrowConversion)
      actual =
          receiver(actual, location, *facts(*node.children[i]).borrowConversion,
                   node.children[i]->span);
    arguments.push_back(actual);
    argumentLocations.push_back(location);
  }
  if (facts(node).machineOperation == "mem.replace") {
    auto payload = arguments.at(0);
    if (types.isView(payload))
      payload = types.view(payload).payload;
    require(arguments.at(1), payload, node.span);
    return payload;
  }
  if (facts(node).machineOperation == "mem.swap") {
    auto left = arguments.at(0), right = arguments.at(1);
    if (types.isView(left))
      left = types.view(left).payload;
    if (types.isView(right))
      right = types.view(right).payload;
    requireArgument(left, right, true, node.span, true);
    return Type::Unit;
  }
  if (facts(node).machineOperation.starts_with("pin.")) {
    auto method = std::string_view(facts(node).machineOperation).substr(4);
    auto validate = [&](Type subject) {
      if (types.isUnpin(subject))
        return;
      if (!propertyContract(subject, interfaces::Property::Unpin,
                            currentFunction, node.span,
                            current->context.environment))
        diagnostics.error("type", node.span,
                          "unsatisfied Unpin condition after region checking");
      nodes.at(&node).unpinRequirements = {subject};
    };
    if (method == "inline")
      return types.structural(
          AggregateKind::Pin,
          {types.viewType(arguments.at(0), ParameterMode::Mut,
                          store.local(current->context.scope))});
    if (method == "new" || method == "new_unchecked") {
      auto view = arguments.at(0);
      if (method == "new")
        validate(types.view(view).payload);
      return types.structural(AggregateKind::Pin, {view});
    }
    auto owner = methodReceiver.value_or(Type::Unknown);
    while (types.isView(owner))
      owner = types.view(owner).payload;
    if (!types.isProduct(owner) ||
        types.product(owner).kind != AggregateKind::Pin)
      return originalType(node);
    auto view = types.product(owner).fields[0].type;
    auto payload = types.view(view).payload;
    if (method == "get_mut" || method == "into_inner")
      validate(payload);
    if (method == "into_inner" || method == "into_inner_unchecked")
      return view;
    if (method.starts_with("project.") && types.isProduct(payload))
      payload = types.product(payload).fields.at(facts(node).field).type;
    auto result = originalType(node);
    bool wrapped = types.isProduct(result);
    auto mode =
        types.view(wrapped ? types.product(result).fields[0].type : result)
            .mode;
    auto projected = types.viewType(payload, mode, types.view(view).region);
    return wrapped ? types.structural(AggregateKind::Pin, {projected})
                   : projected;
  }
  if (facts(node).machineOperation == "va.copy") {
    auto cursor = methodReceiver.value_or(arguments.empty() ? Type::Unknown
                                                            : arguments[0]);
    while (types.isView(cursor))
      cursor = types.view(cursor).payload;
    return cursor;
  }
  // Storage wrappers are transparent to regions: `new` holds its argument, an
  // argument-free constructor holds no live view (so any region, `static`,
  // describes it), and unwrapping yields the receiver's own payload.
  if (facts(node).machineOperation.starts_with("storage.")) {
    auto method = std::string_view(facts(node).machineOperation).substr(8);
    if (method == "from_mut" && arguments.size() == 1 &&
        types.isView(arguments[0])) {
      const auto view = types.view(arguments[0]);
      return types.viewType(
          types.structural(AggregateKind::UnsafeCell, {view.payload}),
          ParameterMode::Mut, view.region);
    }
    if (!methodReceiver && types.isProduct(originalType(node))) {
      if (method == "new" && arguments.size() == 1)
        return types.structural(types.product(originalType(node)).kind,
                                {arguments[0]});
      if (arguments.empty() && (method == "uninit" || method == "zeroed"))
        return inferred(originalType(node), RegionId::Static);
    }
    if (methodReceiver) {
      auto owner = *methodReceiver;
      auto location = methodLocation;
      while (types.isView(owner)) {
        location = types.view(owner).region;
        owner = types.view(owner).payload;
      }
      if (types.isProduct(owner) && !types.product(owner).components.empty()) {
        auto payload = types.product(owner).components[0];
        if (method == "assume_init" || method == "into_inner")
          return payload;
        if (method == "get_ref" || method == "assume_init_ref")
          return types.viewType(payload, ParameterMode::Read, location);
        if (method == "get_mut" || method == "assume_init_mut")
          return types.viewType(payload, ParameterMode::Mut, location);
      }
    }
  }
  if (facts(node).machineOperation.starts_with("cell.")) {
    auto method = std::string_view(facts(node).machineOperation).substr(5);
    if (method == "new")
      return types.structural(types.product(originalType(node)).kind,
                              {arguments.at(0)});
    auto owner = methodReceiver.value_or(Type::Unknown);
    while (types.isView(owner)) {
      methodLocation = types.view(owner).region;
      owner = types.view(owner).payload;
    }
    if (!types.isProduct(owner))
      return originalType(node);
    auto kind = types.product(owner).kind;
    bool guard = kind == AggregateKind::Ref || kind == AggregateKind::RefMut;
    if (guard && (method == "clone" || method == "split_token_unchecked"))
      return types.structural(kind, {types.product(owner).components[0]});
    if (guard && method == "project_unchecked") {
      auto source = types.product(owner).components[0];
      auto payload = types.pointer(arguments.at(0)).payload;
      return types.structural(
          kind,
          {types.viewType(types.structural(AggregateKind::RefCell, {payload}),
                          ParameterMode::Read, types.view(source).region)});
    }
    auto cell =
        guard ? types.view(types.product(owner).components[0]).payload : owner;
    auto payload = types.product(cell)
                       .fields[cellPayloadField(types.product(cell).kind)]
                       .type;
    if (method == "get_ref" || method == "get_mut")
      return types.viewType(payload,
                            method == "get_mut" ? ParameterMode::Mut
                                                : ParameterMode::Read,
                            methodLocation);
    if (method == "as_ptr")
      return types.pointerType(payload, ParameterMode::Mut);
    if (method == "get" || method == "into_inner")
      return payload;
    if (method == "replace" || method == "set") {
      require(arguments.at(0), payload, node.span);
      return method == "replace" ? payload : Type::Unit;
    }
    if (method == "swap") {
      auto other = arguments.at(0);
      while (types.isView(other))
        other = types.view(other).payload;
      require(other, cell, node.span);
      return Type::Unit;
    }
    if (method == "try_borrow_unguarded")
      return types.structural(
          AggregateKind::Outcome,
          {types.viewType(payload, ParameterMode::Read, methodLocation),
           types.structural(AggregateKind::BorrowError, {})});
    bool exclusive = method.ends_with("_mut");
    auto result = types.structural(
        exclusive ? AggregateKind::RefMut : AggregateKind::Ref,
        {types.viewType(cell, ParameterMode::Read, methodLocation)});
    if (method.starts_with("try_"))
      result = types.structural(
          AggregateKind::Outcome,
          {result, types.structural(exclusive ? AggregateKind::BorrowMutError
                                              : AggregateKind::BorrowError,
                                    {})});
    return result;
  }
  if (facts(node).indirect) {
    auto callable = expression(*node.children[0]);
    while (types.isView(callable))
      callable = types.view(callable).payload;
    if (facts(node).receiverPlan)
      callable = facts(node).receiverPlan->target;
    if (types.isParameter(callable) && types.isCallable(callable))
      callable = callableBound(callable, current->context, node.span);
    if (!types.isCallable(callable))
      return facts(node).type;
    auto descriptor = types.callable(callable);
    bool semanticClosure = false;
    if (auto found = closureDescriptors.find(callable.index());
        found != closureDescriptors.end()) {
      descriptor = found->second;
      semanticClosure = true;
    }
    std::vector<std::pair<RegionId, RegionId>> substitution, bindings;
    std::vector<RegionOutlives> argumentLifetimes;
    for (auto parameter : descriptor.regionParameters)
      substitution.emplace_back(parameter,
                                store.inference(current->context.scope));
    for (auto &formal : descriptor.parameters)
      formal.type = replace(formal.type, substitution);
    descriptor.result = replace(descriptor.result, substitution);
    descriptor.error = replace(descriptor.error, substitution);
    for (auto &region : descriptor.parameterRegions)
      region = replace(region, substitution);
    for (std::size_t i = 0;
         i < arguments.size() && i < descriptor.parameters.size(); ++i) {
      auto actual = arguments[i];
      auto region = argumentLocations[i];
      bool borrowed = descriptor.parameters[i].mode == ParameterMode::Read ||
                      descriptor.parameters[i].mode == ParameterMode::Mut;
      if (!facts(*node.children[i + 1]).borrowConversion && borrowed &&
          types.isView(actual) &&
          !types.isView(descriptor.parameters[i].type)) {
        region = types.view(actual).region;
        actual = types.view(actual).payload;
      }
      infer(actual, descriptor.parameters[i].type, bindings);
      if (i < descriptor.parameterRegions.size())
        infer(region, descriptor.parameterRegions[i], bindings);
      if (borrowed && i < descriptor.parameterRegions.size())
        argumentLifetimes.push_back({region, descriptor.parameterRegions[i]});
    }
    for (const auto &[variable, value] : bindings) {
      auto environment = current->context.environment;
      auto answer = solver.instantiate(variable, value, environment);
      if (answer != RegionAnswer::Proven)
        error(node.span,
              "higher-ranked callable region would escape its binder",
              answer == RegionAnswer::Inconclusive);
    }
    for (const auto &edge : argumentLifetimes)
      require(edge.longer, replace(edge.shorter, bindings), node.span);
    for (const auto &requirement : descriptor.regionRequirements) {
      auto longer =
          replace(replace(requirement.longer, substitution), bindings);
      auto shorter =
          replace(replace(requirement.shorter, substitution), bindings);
      require(longer, shorter, node.span);
    }
    for (std::size_t i = 0;
         i < arguments.size() && i < descriptor.parameters.size(); ++i) {
      auto actual = arguments[i];
      if (!facts(*node.children[i + 1]).borrowConversion &&
          (descriptor.parameters[i].mode == ParameterMode::Read ||
           descriptor.parameters[i].mode == ParameterMode::Mut) &&
          types.isView(actual) && !types.isView(descriptor.parameters[i].type))
        actual = types.view(actual).payload;
      requireArgument(actual, replace(descriptor.parameters[i].type, bindings),
                      descriptor.parameters[i].mode == ParameterMode::Mut,
                      node.children[i + 1]->span,
                      !descriptor.regionParameters.empty());
    }
    if (descriptor.parameterRegions.empty() && !semanticClosure) {
      std::vector<RegionId> sources;
      for (auto index : descriptor.resultSources)
        if (index < arguments.size()) {
          auto nested = contained(arguments[index]);
          sources.insert(sources.end(), nested.begin(), nested.end());
          sources.push_back(backing(*node.children[index + 1]));
        }
      return inferred(facts(node).type,
                      sources.empty() ? store.local(current->context.scope)
                                      : store.intersection(std::move(sources)));
    }
    expressionErrors[&node] = replace(descriptor.error, bindings);
    return replace(descriptor.result, bindings);
  }
  if (facts(node).callee < 0) {
    auto result = originalType(node);
    const auto &operation = facts(node).machineOperation;
    if (operation == "ptr.as_ref" || operation == "ptr.as_mut" ||
        operation == "ptr.as_ref_unchecked" ||
        operation == "ptr.as_mut_unchecked") {
      auto pointer = methodReceiver.value_or(Type::Unknown);
      while (types.isView(pointer))
        pointer = types.view(pointer).payload;
      auto region = store.local(current->context.scope);
      const auto &provided = node.children[0]->genericArguments;
      if (!provided.empty() && !provided[0].region.empty())
        region = source(provided[0].region, current->context, node.span);
      auto view = types.viewType(types.pointer(pointer).payload,
                                 operation == "ptr.as_mut" ||
                                         operation == "ptr.as_mut_unchecked"
                                     ? ParameterMode::Mut
                                     : ParameterMode::Read,
                                 region);
      return operation.ends_with("_unchecked")
                 ? view
                 : types.structural(AggregateKind::Optional, {view});
    }
    if (facts(node).machineOperation == "intrinsics.type_name")
      return result;
    if (facts(node).machineOperation == "intrinsics.caller_location") {
      const auto &arguments = node.children[0]->genericArguments;
      if (arguments.size() == 1 && arguments[0].type)
        return decorate(result, *arguments[0].type, current->context,
                        node.span);
    }
    if (facts(node).machineOperation == "ptr.cast" && types.isPointer(result)) {
      const auto &arguments = node.children[0]->genericArguments;
      if (arguments.size() == 1 && arguments[0].type) {
        const auto pointer = types.pointer(result);
        return types.pointerType(decorate(pointer.payload, *arguments[0].type,
                                          current->context, node.span),
                                 pointer.mode);
      }
    }
    if (facts(node).variant >= 0 && types.isProduct(result)) {
      auto record = types.product(result);
      auto variant = static_cast<std::size_t>(facts(node).variant);
      if (variant < record.variants.size()) {
        auto fields = record.fields;
        for (auto &field : fields)
          if (field.name != "<tag>")
            field.type = Type::Never;
        for (std::size_t i = 0;
             i < arguments.size() && i < record.variants[variant].fields.size();
             ++i)
          fields[record.variants[variant].fields[i]].type = arguments[i];
        return types.regionalProduct(result, std::move(fields), {});
      }
    }
    if (!facts(node).constructor || !types.isProduct(result))
      return inferred(result, store.local(current->context.scope));
    const auto *product = declaration(result);
    if (!product)
      return inferred(result, store.local(current->context.scope));
    auto context = current->context;
    TypeSyntax syntax;
    std::vector<LexicalNameSyntax> explicitRegions;
    const auto &provided = node.children[0]->ownerGenericArguments.empty()
                               ? node.children[0]->genericArguments
                               : node.children[0]->ownerGenericArguments;
    for (const auto &argument : provided)
      if (!argument.region.empty())
        explicitRegions.push_back(argument.region);
    std::size_t regionIndex = 0;
    for (const auto &name : product->regions) {
      auto variable =
          regionIndex < explicitRegions.size()
              ? source(explicitRegions[regionIndex], context, node.span)
              : store.inference(context.scope);
      ++regionIndex;
      auto internal =
          "<" + name + ".inferred." + std::to_string(variable.index()) + ">";
      context.names[lexicalName(internal, {})] = variable;
      syntax.regions.push_back({internal, node.span, {}});
    }
    auto origin = result;
    while (types.product(origin).regionOrigin != Type::Unknown)
      origin = types.product(origin).regionOrigin;
    if (types.product(origin).genericOrigin != Type::Unknown)
      origin = types.product(origin).genericOrigin;
    const auto pattern = types.product(origin);
    const auto instance = types.product(result);
    std::vector<TypeBinding> typeArguments;
    for (std::size_t i = 0; i < pattern.genericParameters.size() &&
                            i < instance.genericArguments.size();
         ++i)
      typeArguments.push_back(
          {pattern.genericParameters[i], instance.genericArguments[i]});
    std::set<Type> inferred, fixed;
    std::size_t argumentIndex = 0;
    for (const auto &argument : provided) {
      if (!argument.region.empty())
        continue;
      if (argumentIndex >= typeArguments.size())
        break;
      auto &binding = typeArguments[argumentIndex++];
      if (argument.type) {
        binding.argument = decorate(binding.argument, *argument.type,
                                    current->context, argument.span);
        fixed.insert(binding.parameter);
      }
    }
    for (std::size_t i = 0; i < arguments.size(); ++i) {
      auto target = i < facts(node).argumentOrder.size()
                        ? facts(node).argumentOrder[i]
                        : i;
      if (target < pattern.fields.size())
        inferArguments(pattern.fields[target].type, arguments[i], typeArguments,
                       inferred, fixed, node.span);
    }
    for (const auto &binding : typeArguments)
      context.arguments[binding.parameter] = binding.argument;
    auto formal = decorate(result, syntax, context, node.span);
    auto fields = types.product(formal).fields;
    std::vector<std::pair<RegionId, RegionId>> bindings;
    for (std::size_t i = 0; i < arguments.size(); ++i) {
      auto target = i < facts(node).argumentOrder.size()
                        ? facts(node).argumentOrder[i]
                        : i;
      if (target < fields.size())
        infer(arguments[i], fields[target].type, bindings);
    }
    formal = replace(formal, bindings);
    fields = types.product(formal).fields;
    for (std::size_t i = 0; i < arguments.size(); ++i) {
      auto target = i < facts(node).argumentOrder.size()
                        ? facts(node).argumentOrder[i]
                        : i;
      if (target < fields.size())
        require(arguments[i], fields[target].type, node.children[i + 1]->span);
    }
    return formal;
  }
  auto callee = static_cast<std::size_t>(facts(node).callee);
  if (callee >= module.functions.size())
    return inferred(facts(node).type, store.local(current->context.scope));
  const auto &signature = signatureFor(callee);
  const auto &declaration = module.functions[callee];
  auto substitution = argumentRegions;
  std::vector<std::pair<RegionId, RegionId>> bindings;
  std::vector<std::pair<RegionId, RegionId>> explicitRegions;
  std::size_t regionIndex = 0;
  if (!operatorIndex) {
    for (const auto &argument : node.children[0]->genericArguments) {
      if (argument.region.empty())
        continue;
      if (regionIndex >= declaration.regions.size()) {
        error(argument.span, "excess explicit region arguments");
        break;
      }
      auto declaredRegions = regionNames(
          declaration.genericParameters, declaration.regions, declaration.span,
          declaration.lexicalContext, declaration.implicitGenericParameters);
      const auto &name = declaredRegions[regionIndex++];
      if (auto found = signature.context.names.find(lexicalName(name));
          found != signature.context.names.end())
        explicitRegions.emplace_back(
            found->second,
            source(argument.region, current->context, argument.span));
    }
  }
  for (auto region : signature.quantified) {
    auto explicitArgument =
        std::find_if(explicitRegions.begin(), explicitRegions.end(),
                     [&](const auto &entry) { return entry.first == region; });
    auto existing =
        std::find_if(substitution.begin(), substitution.end(),
                     [&](const auto &entry) { return entry.first == region; });
    if (existing != substitution.end()) {
      if (explicitArgument != explicitRegions.end())
        existing->second = explicitArgument->second;
    } else {
      substitution.emplace_back(region,
                                explicitArgument == explicitRegions.end()
                                    ? store.inference(current->context.scope)
                                    : explicitArgument->second);
    }
  }
  std::vector<std::pair<LexicalName, RegionId>> receiverOwnerRegions;
  if (receiverCall) {
    // Extension-owner regions are implicit method arguments, not call-site
    // generic arguments.
    auto instantiateOwnerRegions =
        [&](const std::vector<GenericParameter> &parameters,
            const std::vector<LexicalNameSyntax> &targetRegions) {
          // A covariant read-view reborrow cannot shorten the owner's nominal
          // region argument used by a method-level bound.
          auto actualReceiver = *methodReceiver;
          while (types.isView(actualReceiver))
            actualReceiver = types.view(actualReceiver).payload;
          auto formalReceiver = signature.parameters.empty()
                                    ? Type::Unknown
                                    : signature.parameters[0];
          while (types.isView(formalReceiver))
            formalReceiver = types.view(formalReceiver).payload;
          const ProductType *actualProduct = nullptr;
          const ProductType *formalProduct = nullptr;
          if (types.isProduct(actualReceiver) &&
              types.isProduct(formalReceiver)) {
            actualProduct = &types.product(actualReceiver);
            formalProduct = &types.product(formalReceiver);
          }
          const bool sameReceiverType =
              actualProduct && formalProduct &&
              ((formalProduct->regionOrigin != Type::Unknown &&
                formalProduct->regionOrigin == actualProduct->regionOrigin) ||
               (formalProduct->regionPattern != Type::Unknown &&
                formalProduct->regionPattern ==
                    actualProduct->regionPattern)) &&
              formalProduct->regionArguments.size() ==
                  actualProduct->regionArguments.size();
          for (const auto &parameter : parameters) {
            if (parameter.kind != GenericParameterKind::Region)
              continue;
            auto found = signature.context.names.find(
                lexicalName(parameter.name, parameter.context));
            if (found == signature.context.names.end())
              continue;
            auto argument = RegionId::Unspecified;
            auto targetRegion = std::find_if(
                targetRegions.begin(), targetRegions.end(),
                [&](const auto &name) {
                  return lexicalName(name) ==
                         lexicalName(parameter.name, parameter.context);
                });
            if (actualProduct && targetRegion != targetRegions.end()) {
              auto index = static_cast<std::size_t>(targetRegion -
                                                    targetRegions.begin());
              if (index < actualProduct->regionArguments.size())
                argument = actualProduct->regionArguments[index];
            }
            if (argument == RegionId::Unspecified && sameReceiverType) {
              for (std::size_t i = 0; i < formalProduct->regionArguments.size();
                   ++i)
                if (formalProduct->regionArguments[i] == found->second) {
                  argument = actualProduct->regionArguments[i];
                  break;
                }
            }
            if (argument != RegionId::Unspecified)
              receiverOwnerRegions.emplace_back(
                  lexicalName(parameter.name, parameter.context), argument);
            if (argument == RegionId::Unspecified)
              argument = store.inference(current->context.scope);
            auto existing =
                std::find_if(substitution.begin(), substitution.end(),
                             [&](const auto &entry) {
                               return entry.first == found->second;
                             });
            if (existing == substitution.end())
              substitution.emplace_back(found->second, argument);
            else if (store.get(existing->second).kind == RegionKind::Inference)
              existing->second = argument;
          }
        };
    const auto &method = module.functions[callee];
    if (method.implementation >= 0 &&
        static_cast<std::size_t>(method.implementation) <
            module.implementations.size()) {
      const auto &implementation =
          module.implementations[method.implementation];
      instantiateOwnerRegions(implementation.genericParameters,
                              implementation.target.regions);
    } else if (!method.interfaceOwner.empty()) {
      if (auto owner = interfaceDeclaration(method))
        instantiateOwnerRegions(module.interfaces[*owner].genericParameters,
                                {});
    }
  }
  for (auto region : signature.backing)
    if (store.get(region).kind == RegionKind::Bound &&
        std::none_of(substitution.begin(), substitution.end(),
                     [&](const auto &entry) { return entry.first == region; }))
      substitution.emplace_back(region,
                                store.inference(current->context.scope));
  auto formals = signature.parameters;
  auto result = replace(signature.result, substitution);
  Type errorType = Type::Unknown;
  for (auto &formal : formals)
    formal = replace(formal, substitution);
  std::vector<TypeBinding> typeBindings;
  for (std::size_t i = 0; i < functions[callee].genericParameters.size() &&
                          i < facts(node).typeArguments.size();
       ++i)
    typeBindings.push_back(
        {functions[callee].genericParameters[i], facts(node).typeArguments[i]});
  std::set<Type> inferredParameters;
  std::set<Type> fixedParameters;
  if (!receiverCall && !declaration.interfaceOwner.empty() &&
      !typeBindings.empty() && !node.children.empty()) {
    const auto &callee = *node.children[0];
    if (callee.annotation.form == TypeForm::Projection &&
        callee.annotation.elements.size() == 2) {
      typeBindings[0].argument =
          decorate(typeBindings[0].argument, callee.annotation.elements[0],
                   current->context, node.span);
      if (types.isErased(facts(node).interfaceType)) {
        auto interface =
            decorate(facts(node).interfaceType, callee.annotation.elements[1],
                     current->context, node.span);
        const auto arguments = types.erased(interface).arguments;
        for (std::size_t i = 0;
             i < arguments.size() && i + 1 < typeBindings.size(); ++i) {
          typeBindings[i + 1].argument = arguments[i];
          fixedParameters.insert(typeBindings[i + 1].parameter);
        }
        if (facts(node).selectionNeedsRegionProof) {
          std::vector<interfaces::Obligation> assumptions;
          for (const auto &[type, bound] : currentFacts->interfaceBounds)
            assumptions.push_back({type, bound});
          interfaces::Solver proof(types, interfaceData, diagnostics,
                                   std::move(assumptions),
                                   current->context.environment);
          proof.setEqualities(currentFacts->genericEqualities);
          std::vector<RegionId> staticRegions;
          proof.collectStaticRegions(&staticRegions);
          const auto subject = typeBindings[0].argument;
          const bool holds =
              proof.prove({subject, interface}, node.span, false);
          for (auto region : staticRegions)
            require(region, RegionId::Static, node.span);
          if (!holds)
            error(node.span,
                  "interface bound does not hold after region inference: " +
                      displayType(types, subject) + " requires " +
                      displayType(types, interface));
        }
      }
    } else if (!callee.ownerGenericArguments.empty()) {
      TypeSyntax owner;
      owner.arguments = callee.ownerGenericArguments;
      typeBindings[0].argument = decorate(typeBindings[0].argument, owner,
                                          current->context, node.span);
    }
  }
  std::vector<const GenericParameter *> explicitParameters;
  for (std::size_t i = declaration.implicitGenericParameters;
       i < declaration.genericParameters.size(); ++i)
    if (declaration.genericParameters[i].kind != GenericParameterKind::Region)
      explicitParameters.push_back(&declaration.genericParameters[i]);
  std::size_t explicitIndex = 0;
  if (!operatorIndex && !node.children.empty())
    for (const auto &argument : node.children[0]->genericArguments) {
      if (!argument.region.empty())
        continue;
      auto found = typeBindings.end();
      if (declaration.constructor) {
        if (explicitIndex >= typeBindings.size())
          break;
        found = typeBindings.begin() + explicitIndex++;
      } else {
        if (explicitIndex >= explicitParameters.size())
          break;
        const auto &parameter = *explicitParameters[explicitIndex++];
        found = std::find_if(typeBindings.begin(), typeBindings.end(),
                             [&](const TypeBinding &binding) {
                               return types.name(binding.parameter) ==
                                      parameter.name;
                             });
      }
      if (found == typeBindings.end())
        continue;
      auto &binding = *found;
      if (argument.type) {
        binding.argument =
            decorate(binding.argument, *argument.type, current->context,
                     argument.span, RegionId::Unspecified);
        fixedParameters.insert(binding.parameter);
      }
    }
  // The receiver binds the callee's type parameters like any other argument,
  // so a view inside `T?` keeps its region in `take fn unwrap(): T`.
  if (receiverCall && methodReceiver && !formals.empty()) {
    auto actual = *methodReceiver;
    const auto mode = functions[callee].locals[0].mode;
    auto parameter = types.substitute(formals[0], typeBindings);
    if (!facts(node).receiverPlan &&
        (mode == ParameterMode::Read || mode == ParameterMode::Mut) &&
        !types.isView(parameter))
      while (types.isView(actual))
        actual = types.view(actual).payload;
    inferArguments(formals[0], actual, typeBindings, inferredParameters,
                   fixedParameters, node.span);
  }
  for (std::size_t i = 0; i < arguments.size(); ++i) {
    auto parameter = parameterForArgument(i);
    if (parameter >= formals.size())
      continue;
    // A borrowed parameter receives the referent of an explicit view, so a
    // generic parameter binds to the payload rather than the view itself.
    auto actual = arguments[i];
    auto mode = functions[callee].locals[parameter].mode;
    auto bound = types.substitute(formals[parameter], typeBindings);
    if (!facts(*node.children[i + 1]).borrowConversion &&
        (mode == ParameterMode::Read || mode == ParameterMode::Mut) &&
        types.isView(actual) && !types.isView(bound))
      actual = types.view(actual).payload;
    inferArguments(formals[parameter], actual, typeBindings, inferredParameters,
                   fixedParameters, node.span);
  }
  if (auto expected = expectedTypes.find(&node);
      expected != expectedTypes.end())
    inferArguments(signature.result, expected->second, typeBindings,
                   inferredParameters, fixedParameters, node.span);
  for (const auto &bound : facts(node).deferredInterfaceBounds) {
    auto subject = types.substitute(bound.subject, typeBindings);
    auto required = types.substitute(bound.interfaceType, typeBindings);
    if (!types.isErased(required) || types.erased(required).associated.empty())
      continue;
    std::vector<interfaces::Obligation> assumptions;
    for (const auto &[type, interface] : currentFacts->interfaceBounds)
      assumptions.push_back({type, interface});
    interfaces::Solver proof(types, interfaceData, diagnostics,
                             std::move(assumptions),
                             current->context.environment);
    proof.setEqualities(currentFacts->genericEqualities);
    auto implemented = proof.implementedInterface(subject, required, node.span);
    if (!implemented)
      continue;
    const auto patterns = types.erased(bound.interfaceType).associated;
    const auto actuals = types.erased(*implemented).associated;
    for (const auto &pattern : patterns)
      for (const auto &actual : actuals)
        if (pattern.parameter == actual.parameter)
          inferArguments(pattern.argument, actual.argument, typeBindings,
                         inferredParameters, fixedParameters, node.span);
  }
  for (auto &formal : formals)
    formal = types.substitute(formal, typeBindings);
  result = types.substitute(result, typeBindings);
  {
    auto descriptor = types.callable(types.substitute(
        replace(signatureType(callee), substitution), typeBindings));
    auto normalized = types.callable(
        normalize(types.callableType(std::move(descriptor)), {},
                  currentFunction, node.span, current->context.environment));
    for (std::size_t i = 0;
         i < formals.size() && i < normalized.parameters.size(); ++i)
      formals[i] = normalized.parameters[i].type;
    result = normalized.result;
    errorType = normalized.error;
  }
  std::optional<RegionContext> declarationContext;
  if (!typeBindings.empty() || !declaration.constraints.empty() ||
      !receiverOwnerRegions.empty() ||
      !facts(node).deferredInterfaceBounds.empty()) {
    declarationContext = signature.context;
    for (auto &[name, region] : declarationContext->names)
      region = replace(region, substitution);
  }
  if (!typeBindings.empty())
    callableArguments(declaration.genericParameters, declaration.constraints,
                      typeBindings, *declarationContext, current->context,
                      node.span, bindings);
  std::vector<RegionOutlives> argumentLifetimes;
  auto argument = [&](std::size_t parameter, Type actual, const Node &,
                      RegionId lifetime, bool converted) {
    if (parameter >= formals.size())
      return;
    bool borrowed =
        functions[callee].locals[parameter].mode == ParameterMode::Read ||
        functions[callee].locals[parameter].mode == ParameterMode::Mut;
    if (!converted && borrowed && types.isView(actual) &&
        !types.isView(formals[parameter])) {
      lifetime = types.view(actual).region;
      actual = types.view(actual).payload;
      if (receiverCall && parameter == 0)
        while (types.isView(actual)) {
          lifetime = store.intersection({lifetime, types.view(actual).region});
          actual = types.view(actual).payload;
        }
    }
    if (receiverCall && parameter == 0)
      for (unsigned hidden = 0; hidden < facts(node).hiddenReceiver; ++hidden)
        if (types.isOpaque(actual) && !types.product(actual).fields.empty())
          actual = types.product(actual).fields[0].type;
    actual = unsizedArgument(actual, formals[parameter]);
    infer(actual, formals[parameter], bindings);
    infer(lifetime, replace(signature.backing[parameter], substitution),
          bindings);
    if (borrowed)
      argumentLifetimes.push_back(
          {lifetime, replace(signature.backing[parameter], substitution)});
  };
  if (receiverCall && !formals.empty())
    argument(0, *methodReceiver,
             operatorIndex ? *node.children[0] : *node.children[0]->children[0],
             methodLocation, facts(node).receiverPlan.has_value());
  for (std::size_t i = 0; i < arguments.size(); ++i) {
    auto target = parameterForArgument(i);
    argument(target, arguments[i], *node.children[i + 1], argumentLocations[i],
             facts(*node.children[i + 1]).borrowConversion.has_value());
  }
  // A region named only by a where-equality, as `r` in
  // `where Self.Item = read T from r`, is bound by the normalized projection.
  // Checked equalities follow the declaration's equality constraints in order.
  {
    const auto &equalities = functions[callee].genericEqualities;
    std::size_t index = 0;
    for (const auto &constraint : declaration.constraints) {
      if (!constraint.equality)
        continue;
      if (index >= equalities.size())
        break;
      const auto &equality = equalities[index++];
      auto probe = types.callable(signatureType(callee));
      if (probe.parameters.empty())
        break;
      probe.parameters.resize(1);
      probe.parameters[0].type = types.substitute(
          replace(equality.parameter, substitution), typeBindings);
      probe.result =
          types.substitute(decorate(equality.argument, *constraint.equality,
                                    *declarationContext, node.span),
                           typeBindings);
      auto normalized = types.callable(
          normalize(types.callableType(std::move(probe)), {}, currentFunction,
                    node.span, current->context.environment));
      infer(normalized.parameters[0].type, normalized.result, bindings);
    }
  }
  for (std::size_t pass = 0; pass <= signature.obligations.size(); ++pass) {
    bool changed = false;
    for (const auto &edge : signature.obligations) {
      auto shorter = replace(edge.shorter, substitution);
      auto longer = replace(replace(edge.longer, substitution), bindings);
      bool unbound = std::none_of(
          bindings.begin(), bindings.end(),
          [&](const auto &entry) { return entry.first == shorter; });
      if (store.get(shorter).kind == RegionKind::Inference &&
          store.get(longer).kind != RegionKind::Inference) {
        auto previous = replace(shorter, bindings);
        auto candidate =
            unbound ? longer : store.intersection({previous, longer});
        if (unbound || candidate != previous) {
          infer(longer, shorter, bindings);
          changed = true;
        }
      }
    }
    if (!changed)
      break;
  }
  for (const auto &[variable, value] : bindings) {
    auto environment = current->context.environment;
    auto answer = solver.instantiate(variable, value, environment);
    if (answer != RegionAnswer::Proven)
      error(node.span, "higher-ranked region would escape its binder",
            answer == RegionAnswer::Inconclusive);
  }
  for (const auto &edge : signature.obligations)
    require(replace(replace(edge.longer, substitution), bindings),
            replace(replace(edge.shorter, substitution), bindings), node.span);
  for (const auto &edge : argumentLifetimes)
    require(edge.longer, replace(edge.shorter, bindings), node.span);
  // `withinBounds` substitutes the declaration context through `bindings`.
  // Bridge owner regions using that context's resolved key, rather than only
  // the signature-context key used by `substitution`.
  for (const auto &[name, region] : receiverOwnerRegions) {
    auto found = declarationContext->names.find(name);
    if (found == declarationContext->names.end())
      continue;
    auto existing =
        std::find_if(bindings.begin(), bindings.end(), [&](const auto &entry) {
          return entry.first == found->second;
        });
    if (existing == bindings.end()) {
      if (found->second != region)
        bindings.emplace_back(found->second, region);
    } else {
      existing->second = region;
    }
  }
  auto boundBindings = typeBindings;
  bool capturing = false;
  for (std::size_t i = 0; i < arguments.size(); ++i) {
    auto environment = capturingTypes.find(node.children[i + 1].get());
    auto parameter = parameterForArgument(i);
    if (environment == capturingTypes.end() ||
        parameter >= signature.parameters.size())
      continue;
    for (auto &binding : boundBindings)
      if (binding.parameter == signature.parameters[parameter]) {
        binding.argument = environment->second;
        capturing = true;
      }
  }
  if (capturing)
    capturingTypes[&node] =
        replace(types.substitute(replace(signature.result, substitution),
                                 boundBindings),
                bindings);
  if (!typeBindings.empty())
    withinBounds(declaration.genericParameters, declaration.constraints,
                 boundBindings, *declarationContext, bindings, node.span);
  for (const auto &bound : facts(node).deferredInterfaceBounds) {
    auto subject =
        replace(types.substitute(bound.subject, boundBindings), bindings);
    auto required = bound.property == interfaces::Property::Interface
                        ? decorate(bound.interfaceType, bound.syntax,
                                   *declarationContext, node.span)
                        : Type::Unknown;
    required = replace(types.substitute(required, typeBindings), bindings);
    std::vector<interfaces::Obligation> assumptions;
    for (const auto &[type, interface] : currentFacts->interfaceBounds)
      assumptions.push_back({type, interface});
    interfaces::Solver proof(types, interfaceData, diagnostics,
                             std::move(assumptions),
                             current->context.environment);
    proof.setEqualities(currentFacts->genericEqualities);
    std::vector<RegionId> staticRegions;
    proof.collectStaticRegions(&staticRegions);
    const bool holds =
        proof.prove({subject, required, bound.property}, node.span, false);
    for (auto region : staticRegions)
      require(region, RegionId::Static, node.span);
    if (!holds)
      error(node.span,
            "interface bound does not hold after region inference: " +
                displayType(types, subject) + " requires " +
                displayType(types, required));
  }
  nodes.at(&node).deferredInterfaceBoundsChecked = true;
  if (receiverCall && !formals.empty()) {
    auto actual = *methodReceiver;
    while (!facts(node).receiverPlan && types.isView(actual) &&
           !types.isView(formals[0]))
      actual = types.view(actual).payload;
    for (unsigned hidden = 0; hidden < facts(node).hiddenReceiver; ++hidden)
      if (types.isOpaque(actual) && !types.product(actual).fields.empty())
        actual = types.product(actual).fields[0].type;
    auto expected = replace(formals[0], bindings);
    requireArgument(actual, expected,
                    functions[callee].locals[0].mode == ParameterMode::Mut,
                    node.span, signature.strict, formals[0]);
  }
  for (std::size_t i = 0; i < arguments.size(); ++i) {
    auto target = parameterForArgument(i);
    if (target >= formals.size())
      continue;
    auto actual = arguments[i];
    // An operand the checker left untyped (an index range) holds no views.
    if (actual == Type::Unknown)
      continue;
    bool borrowed =
        functions[callee].locals[target].mode == ParameterMode::Read ||
        functions[callee].locals[target].mode == ParameterMode::Mut;
    if (!facts(*node.children[i + 1]).borrowConversion && borrowed &&
        types.isView(actual) && !types.isView(formals[target]))
      actual = types.view(actual).payload;
    actual = unsizedArgument(actual, formals[target]);
    requireArgument(actual, replace(formals[target], bindings),
                    functions[callee].locals[target].mode == ParameterMode::Mut,
                    node.children[i + 1]->span,
                    signature.strict || !fixedParameters.empty(),
                    formals[target]);
  }
  // A result region that no argument constrains can only denote storage that
  // outlives the call (or, for an unsafe callee, a lifetime its caller
  // asserts), so the caller may pick any region: `static` coerces to all.
  for (auto region : contained(result))
    if (std::any_of(
            substitution.begin(), substitution.end(),
            [&](const auto &entry) { return entry.second == region; }) &&
        std::none_of(bindings.begin(), bindings.end(),
                     [&](const auto &entry) { return entry.first == region; }))
      bindings.emplace_back(region, RegionId::Static);
  expressionErrors[&node] = replace(errorType, bindings);
  return replace(result, bindings);
}
void RegionPass::expectType(const Node &node, Type expected) {
  if (facts(node).callableCoercion != Type::Unknown)
    callableAdaptations[&node] = expected;
  if (node.kind == Kind::Closure || node.kind == Kind::Call ||
      facts(node).ownerUnsizeSource != Type::Unknown ||
      facts(node).erasedSource != Type::Unknown)
    expectedTypes[&node] = expected;
  else if (node.kind == Kind::Group)
    expectType(*node.children[0], expected);
  else if (node.kind == Kind::Block && !node.children.empty())
    expectType(*node.children.back(), expected);
  else if (node.kind == Kind::If)
    for (std::size_t i = 1; i < node.children.size(); ++i)
      expectType(*node.children[i], expected);
  else if (node.kind == Kind::Match)
    for (std::size_t i = 1; i < node.children.size(); ++i)
      expectType(*node.children[i]->children.back(), expected);
  else if ((node.kind == Kind::Tuple || node.kind == Kind::Array) &&
           types.isProduct(expected)) {
    auto fields = types.product(expected).fields;
    for (std::size_t i = 0; i < node.children.size() && i < fields.size(); ++i)
      expectType(*node.children[i], fields[i].type);
  }
}
Type RegionPass::closure(const Node &node) {
  if (facts(node).closure < 0 ||
      static_cast<std::size_t>(facts(node).closure) >= closures.size())
    return facts(node).type;
  auto &checked = *closures[facts(node).closure];
  std::optional<CallableType> expected;
  Type expectedType = Type::Unknown;
  if (auto found = expectedTypes.find(&node);
      found != expectedTypes.end() && types.isFunctionPointer(found->second)) {
    expectedType = found->second;
    expected = types.callable(expectedType);
  }
  auto outerLocals = std::move(locals);
  auto outerStorage = std::move(storage);
  auto outerExpressions = std::move(expressions);
  auto *outer = current;
  auto *outerFacts = currentFacts;
  auto *outerReturns = inferredReturns;
  auto outerCaptureDepth = captureDepth;
  captureDepth = 0;
  auto outerCopiedAccess = std::move(copiedAccess);
  copiedAccess.clear();
  RegionSignature nested;
  nested.span = node.span;
  nested.context = outer->context;
  nested.context.scope =
      store.binder(outer->context.scope.universe,
                   expected && !expected->regionParameters.empty());
  nested.context.environment.universe = nested.context.scope.universe;
  nested.strict = outer->strict || expected.has_value();
  std::vector<RegionBinding> substitution;
  if (expected) {
    for (std::size_t i = 0; i < expected->regionParameters.size(); ++i) {
      auto rigid = store.rigid(nested.context.scope, "<closure-universal>");
      substitution.push_back({expected->regionParameters[i], rigid});
    }
    for (auto &parameter : expected->parameters)
      parameter.type = types.substituteRegions(parameter.type, substitution);
    for (auto &region : expected->parameterRegions)
      region = store.substitute(region, substitution);
    expected->result = types.substituteRegions(expected->result, substitution);
    expected->error = types.substituteRegions(expected->error, substitution);
  }
  current = &nested;
  currentFacts = &checked.function;
  locals.clear();
  storage.clear();
  expressions.clear();
  for (const auto &local : checked.function.locals) {
    auto lifetime = local.storage == StorageDuration::Static
                        ? RegionId::Static
                        : store.local(nested.context.scope);
    storage.push_back(lifetime);
    locals.push_back(inferred(local.type, lifetime));
  }
  std::vector<TypeField> captures;
  for (const auto &capture : checked.captures) {
    if (capture.source.root < 0 ||
        static_cast<std::size_t>(capture.source.root) >= outerLocals.size())
      continue;
    auto root = static_cast<std::size_t>(capture.source.root);
    auto captured =
        projectedType(types, outerLocals[root], capture.source.fields);
    auto type = captured.value_or(capture.type);
    // Moving an access parameter copies its reference, which keeps the
    // parameter's source region instead of the closure environment's.
    auto accessMode = ParameterMode::Value;
    if (auto copied = outerCopiedAccess.find(root);
        copied != outerCopiedAccess.end())
      accessMode = copied->second;
    else if (outerFacts && root < outerFacts->locals.size())
      accessMode = outerFacts->locals[root].mode;
    const bool copiesReference =
        node.flag && !types.isView(type) &&
        (accessMode == ParameterMode::Read || accessMode == ParameterMode::Mut);
    auto lifetime = copiesReference ? outerStorage[root]
                    : node.flag
                        ? store.bound(nested.context.scope, "<environment>")
                        : outerStorage[root];
    if (capture.proxy.root >= 0 &&
        static_cast<std::size_t>(capture.proxy.root) < locals.size()) {
      locals[capture.proxy.root] = outerLocals[root];
      storage[capture.proxy.root] = lifetime;
      if (copiesReference)
        copiedAccess[static_cast<std::size_t>(capture.proxy.root)] = accessMode;
    }
    if (!node.flag)
      type = types.viewType(type,
                            capture.mode == ParameterMode::Mut
                                ? ParameterMode::Mut
                                : ParameterMode::Read,
                            lifetime);
    else if (copiesReference)
      type = types.viewType(type, accessMode, outerStorage[root]);
    captures.push_back({"<capture>", type});
  }
  for (std::size_t i = 0; i < node.parameters.size(); ++i) {
    const auto &parameter = node.parameters[i];
    auto lifetime = expected && i < expected->parameterRegions.size()
                        ? expected->parameterRegions[i]
                        : store.bound(nested.context.scope, parameter.name);
    if (!parameter.annotation.sources.empty())
      lifetime = sources(parameter.annotation, nested.context, parameter.span,
                         lifetime);
    nested.backing.push_back(lifetime);
    nested.context.names[lexicalName(parameter.name, parameter.context)] =
        lifetime;
    auto type = expected && parameter.annotation.empty() &&
                        i < expected->parameters.size()
                    ? expected->parameters[i].type
                    : decorate(checked.function.locals[i + 1].type,
                               parameter.annotation, nested.context,
                               parameter.span, lifetime);
    // Regions the annotation leaves elided come from the expected signature.
    if (expected && i < expected->parameters.size() &&
        !parameter.annotation.empty() && parameter.annotation.sources.empty()) {
      auto wanted =
          normalizeValue(expected->parameters[i].type, parameter.span);
      if (types.eraseRegions(type) == types.eraseRegions(wanted))
        type = wanted;
    }
    nested.parameters.push_back(type);
    locals[i + 1] = type;
    storage[i + 1] = lifetime;
    if (expected && i < expected->parameters.size()) {
      require(expected->parameters[i].type, type, parameter.span, true);
      if (i < expected->parameterRegions.size())
        require(expected->parameterRegions[i], lifetime, parameter.span);
    }
  }
  nested.result =
      expected && node.annotation.empty() ? expected->result
      : node.annotation.empty()
          ? Type::Unknown
          : decorate(checked.function.result, node.annotation, nested.context,
                     node.span,
                     nested.backing.size() == 1 ? nested.backing[0]
                                                : RegionId::Unspecified);
  nested.error = expected && node.error.empty()
                     ? expected->error
                     : decorate(checked.function.error, node.error,
                                nested.context, node.span);
  std::vector<Type> returns;
  inferredReturns = nested.result == Type::Unknown ? &returns : nullptr;
  expectType(*node.children[0], nested.result);
  auto body = expression(*node.children[0]);
  if (facts(*node.children[0]).flow.normal) {
    if (inferredReturns)
      returns.push_back(body);
    else
      require(body, nested.result, node.span, expected.has_value());
  }
  if (inferredReturns && !returns.empty()) {
    nested.result = returns[0];
    for (std::size_t i = 1; i < returns.size(); ++i)
      nested.result = merge(nested.result, returns[i], node.span);
  }
  if (expected)
    require(nested.result, expected->result, node.span, true);
  if (checked.function.resultSources.empty() &&
      !types.containsViews(checked.function.abiResult) &&
      types.containsViews(checked.function.abiResult, true)) {
    auto required = contained(nested.result);
    auto errors = contained(nested.error);
    required.insert(required.end(), errors.begin(), errors.end());
    std::erase_if(required, [](auto region) {
      return region == RegionId::Static || region == RegionId::Unspecified;
    });
    auto carries = [&](Type type) {
      if (!types.containsViews(type, true))
        return false;
      for (auto region : contained(type))
        for (auto wanted : required)
          if (solver.outlives(region, wanted, nested.context.environment) ==
              RegionAnswer::Proven)
            return true;
      return false;
    };
    auto add = [&](std::size_t source, ParameterMode mode) {
      auto &sources = checked.function.resultSources;
      if (std::find(sources.begin(), sources.end(), source) != sources.end())
        return;
      sources.push_back(source);
      auto &contents = checked.function.resultContents;
      if (source &&
          (mode == ParameterMode::Read || mode == ParameterMode::Mut) &&
          std::find(contents.begin(), contents.end(), source) == contents.end())
        contents.push_back(source);
    };
    for (std::size_t p = 0; p < nested.parameters.size(); ++p)
      if (carries(nested.parameters[p]))
        add(p + 1, checked.function.locals[p + 1].mode);
    auto descriptor = types.callable(checked.type);
    for (const auto &capture : captures)
      if (carries(capture.type)) {
        add(0, descriptor.environmentMode);
        break;
      }
    descriptor.resultSources.clear();
    descriptor.resultFromEnvironment = false;
    for (auto source : checked.function.resultSources)
      if (source)
        descriptor.resultSources.push_back(source - 1);
      else
        descriptor.resultFromEnvironment = true;
    auto fields = types.product(checked.type).fields;
    types.defineClosure(checked.type, std::move(fields), std::move(descriptor));
  }
  auto environmentType = types.regionalProduct(checked.type, captures, {});
  if (expected && !captures.empty())
    capturingTypes[&node] = environmentType;
  auto result = expectedType;
  if (!expected) {
    result = environmentType;
    auto descriptor = types.callable(checked.type);
    descriptor.result = nested.result;
    descriptor.abiResult = nested.result;
    descriptor.parameterRegions = nested.backing;
    descriptor.regionParameters.clear();
    for (std::size_t i = 0; i < nested.parameters.size(); ++i) {
      descriptor.parameters[i].type = nested.parameters[i];
      if (store.get(nested.backing[i]).binder == nested.context.scope.binder)
        descriptor.regionParameters.push_back(nested.backing[i]);
    }
    descriptor.regionUniverse = nested.context.scope.universe;
    closureDescriptors[result.index()] = std::move(descriptor);
  }
  CallableType proofContext;
  proofContext.result = nested.result;
  proofContext.error = nested.error;
  proofContext.abiResult =
      nested.error == Type::Unknown
          ? nested.result
          : types.structural(AggregateKind::Outcome,
                             {nested.result, nested.error});
  const bool environment = !checked.captures.empty();
  if (environment) {
    proofContext.parameters.push_back(
        {environmentType, checked.function.locals[0].mode, "<environment>"});
    proofContext.parameterRegions.push_back(storage[0]);
  }
  for (std::size_t p = 0; p < nested.parameters.size(); ++p) {
    proofContext.parameters.push_back({nested.parameters[p],
                                       checked.function.locals[p + 1].mode,
                                       node.parameters[p].name});
    proofContext.parameterRegions.push_back(nested.backing[p]);
  }
  for (auto source : checked.function.resultSources)
    proofContext.resultSources.push_back(source - !environment);
  proofContext.regionUniverse = nested.context.scope.universe;
  proofContext.regionRequirements = nested.context.environment.assumptions;
  closures[facts(node).closure]->function.regionSignature =
      types.callableType(std::move(proofContext));
  current = outer;
  currentFacts = outerFacts;
  inferredReturns = outerReturns;
  captureDepth = outerCaptureDepth;
  copiedAccess = std::move(outerCopiedAccess);
  locals = std::move(outerLocals);
  storage = std::move(outerStorage);
  expressions = std::move(outerExpressions);
  return result;
}
Type RegionPass::expression(const Node &node) {
  if (auto found = expressions.find(&node); found != expressions.end())
    return found->second;
  auto type = originalType(node);
  switch (node.kind) {
  case Kind::For:
    if (auto plan = iterations.find(&node); plan != iterations.end()) {
      type = expression(*plan->second.elaboration);
      break;
    }
    for (const auto &child : node.children)
      expression(*child);
    break;
  case Kind::Name:
    if (facts(node).slot >= 0 &&
        static_cast<std::size_t>(facts(node).slot) < locals.size()) {
      auto slot = static_cast<std::size_t>(facts(node).slot);
      type = locals[slot];
      if (currentFacts->locals[slot].patternView && types.isView(type))
        type = types.view(type).payload;
    } else if (facts(node).callee >= 0 &&
               static_cast<std::size_t>(facts(node).callee) <
                   module.functions.size() &&
               types.isFunctionPointer(type)) {
      auto callee = static_cast<std::size_t>(facts(node).callee);
      type = signatureType(callee);
      std::vector<TypeBinding> bindings;
      for (std::size_t i = 0; i < functions[callee].genericParameters.size() &&
                              i < facts(node).typeArguments.size();
           ++i)
        bindings.push_back({functions[callee].genericParameters[i],
                            facts(node).typeArguments[i]});
      std::size_t argumentIndex = 0;
      std::vector<std::pair<RegionId, RegionId>> explicitRegions;
      std::size_t regionIndex = 0;
      for (const auto &argument : node.genericArguments) {
        if (!argument.region.empty()) {
          if (regionIndex < module.functions[callee].regions.size()) {
            auto declaredRegions = regionNames(
                module.functions[callee].genericParameters,
                module.functions[callee].regions, module.functions[callee].span,
                module.functions[callee].lexicalContext,
                module.functions[callee].implicitGenericParameters);
            const auto &name = declaredRegions[regionIndex++];
            if (auto found =
                    signatureFor(callee).context.names.find(lexicalName(name));
                found != signatureFor(callee).context.names.end())
              explicitRegions.emplace_back(
                  found->second,
                  source(argument.region, current->context, argument.span));
          }
          continue;
        }
        if (argumentIndex < bindings.size() && argument.type)
          bindings[argumentIndex].argument =
              decorate(bindings[argumentIndex].argument, *argument.type,
                       current->context, argument.span);
        ++argumentIndex;
      }
      type = types.substitute(type, bindings);
      if (!explicitRegions.empty()) {
        type = replace(type, explicitRegions);
        auto descriptor = types.callable(type);
        std::erase_if(descriptor.regionParameters, [&](auto parameter) {
          return std::any_of(
              explicitRegions.begin(), explicitRegions.end(),
              [&](const auto &binding) { return binding.first == parameter; });
        });
        type = types.callableType(std::move(descriptor));
      }
    }
    break;
  case Kind::Group:
  case Kind::Unsafe:
    type = expression(*node.children[0]);
    break;
  case Kind::Text:
    type = inferred(type, RegionId::Static);
    break;
  case Kind::Unary:
    if (node.text == "read" || node.text == "mut") {
      auto operand = expression(*node.children[0]);
      auto mode =
          node.text == "read" ? ParameterMode::Read : ParameterMode::Mut;
      // Borrowing a view the checker already resolved to a single view is a
      // reborrow of its referent, not a view of the view.
      if (types.isView(operand) && types.isView(facts(node).type) &&
          !types.isView(types.view(facts(node).type).payload))
        type = types.viewType(types.view(operand).payload, mode,
                              types.view(operand).region);
      else
        type = types.viewType(operand, mode, backing(*node.children[0]));
    } else if (node.text == "*") {
      auto operand = expression(*node.children[0]);
      if (types.isView(operand) || types.isPointer(operand))
        type = types.view(operand).payload;
    } else if (node.text == "take")
      type = expression(*node.children[0]);
    else
      for (const auto &child : node.children)
        expression(*child);
    break;
  case Kind::Field:
  case Kind::Index: {
    auto base = expression(*node.children[0]);
    if (node.kind == Kind::Index && facts(node).receiverPlan &&
        facts(node).indexView == Type::Unknown) {
      auto location = backing(*node.children[0]);
      base = receiver(base, location, *facts(node).receiverPlan, node.span);
    }
    while (types.isView(base))
      base = types.view(base).payload;
    if (node.kind == Kind::Index && facts(node).indexView != Type::Unknown) {
      if (facts(node).callee >= 0) {
        auto indexed = call(node, true);
        if (types.isView(indexed))
          type = types.view(indexed).payload;
        else if (types.isView(facts(node).indexView))
          type = types.view(facts(node).indexView).payload;
      } else if (types.isView(facts(node).indexView)) {
        type = types.view(facts(node).indexView).payload;
      }
    } else if (node.kind == Kind::Index &&
               node.children[1]->kind == Kind::Range && types.isSlice(type)) {
      if (types.isSlice(base))
        type = base;
      else if (types.isProduct(base) &&
               types.product(base).kind == AggregateKind::Array)
        type = unsized(base, type);
    } else if (types.isProduct(base) && facts(node).field >= 0 &&
               static_cast<std::size_t>(facts(node).field) <
                   types.product(base).fields.size())
      type = types.product(base).fields[facts(node).field].type;
    else if (types.isSlice(base) && node.children[1]->kind != Kind::Range)
      type = types.slice(base).element;
    for (std::size_t i = 1; i < node.children.size(); ++i)
      if (node.children[i]->kind == Kind::Range)
        for (const auto &bound : node.children[i]->children)
          expression(*bound);
      else
        expression(*node.children[i]);
    break;
  }
  case Kind::Call:
    type = call(node);
    if (facts(node).optional && types.isProduct(facts(node).type)) {
      auto fields = types.product(facts(node).type).fields;
      if (fields.size() > 1)
        fields[1].type = type;
      type = types.regionalProduct(facts(node).type, std::move(fields), {});
    }
    break;
  case Kind::None:
    if (types.isProduct(type)) {
      auto fields = types.product(type).fields;
      for (auto &field : fields)
        if (field.name != "<tag>")
          field.type = Type::Never;
      type = types.regionalProduct(type, std::move(fields), {});
    }
    break;
  case Kind::Variant: {
    auto payload = expression(*node.children[0]);
    if (types.isProduct(type)) {
      auto record = types.product(type);
      auto variant = static_cast<std::size_t>(facts(node).variant);
      auto fields = record.fields;
      for (auto &field : fields)
        if (field.name != "<tag>")
          field.type = Type::Never;
      if (variant < record.variants.size() &&
          !record.variants[variant].fields.empty())
        fields[record.variants[variant].fields[0]].type = payload;
      type = types.regionalProduct(type, std::move(fields), {});
    }
    break;
  }
  case Kind::Throw:
    if (!node.children.empty()) {
      auto error = expression(*node.children[0]);
      expressionErrors[&node] = error;
      if (!captureDepth && current->error != Type::Unknown)
        require(error, current->error, node.span);
    }
    break;
  case Kind::Try:
    type = expression(*node.children[0]);
    if (facts(node).outcomePropagation && types.isProduct(type) &&
        types.product(type).kind == AggregateKind::Outcome &&
        types.product(type).fields.size() > 2) {
      auto fields = types.product(type).fields;
      auto error = fields[2].type;
      type = fields[1].type;
      expressionErrors[&node] = error;
      if (!captureDepth && current->error != Type::Unknown)
        require(error, current->error, node.span);
    } else if (!captureDepth && current->error != Type::Unknown)
      if (auto found = expressionErrors.find(node.children[0].get());
          found != expressionErrors.end() && found->second != Type::Unknown)
        require(found->second, current->error, node.span);
    break;
  case Kind::Capture: {
    ++captureDepth;
    auto success = expression(*node.children[0]);
    --captureDepth;
    if (types.isProduct(type)) {
      auto fields = types.product(type).fields;
      if (fields.size() > 1)
        fields[1].type = success;
      if (fields.size() > 2)
        if (auto found = expressionErrors.find(node.children[0].get());
            found != expressionErrors.end())
          fields[2].type = found->second;
      type = types.regionalProduct(type, std::move(fields), {});
    }
    break;
  }
  case Kind::Binding: {
    if (node.children.empty()) {
      auto slot = facts(node).slot;
      if (slot >= 0 && !node.annotation.empty())
        locals[slot] = decorate(currentFacts->locals[slot].type,
                                node.annotation, current->context, node.span);
      break;
    }
    auto slot = facts(node).slot;
    std::optional<Type> declared;
    if (!node.annotation.empty()) {
      declared = decorate(slot >= 0 ? currentFacts->locals[slot].type
                                    : facts(*node.children[0]).type,
                          node.annotation, current->context, node.span);
      expectType(*node.children[0], *declared);
    }
    auto actual = expression(*node.children[0]);
    if (!node.patterns.empty()) {
      pattern(node.patterns[0], actual, backing(*node.children[0]));
      break;
    }
    auto expected = node.annotation.empty() ? actual : *declared;
    if (!node.annotation.empty()) {
      std::vector<std::pair<RegionId, RegionId>> bindings;
      infer(actual, expected, bindings);
      expected = replace(expected, bindings);
      require(actual, expected, node.span);
    }
    if (slot >= 0 && static_cast<std::size_t>(slot) < locals.size())
      locals[slot] = expected;
    break;
  }
  case Kind::Assign: {
    auto expected = expression(*node.children[0]);
    expectType(*node.children[1], expected);
    require(expression(*node.children[1]), expected, node.span);
  } break;
  case Kind::Return:
    if (!node.children.empty()) {
      expectType(*node.children[0], current->result);
      auto actual = expression(*node.children[0]);
      if (inferredReturns)
        inferredReturns->push_back(actual);
      else
        require(actual, current->result, node.span);
    }
    break;
  case Kind::Block:
    for (const auto &child : node.children) {
      auto value = expression(*child);
      if (!isStatement(child->kind) && !child->semicolon)
        type = value;
      else
        type = facts(node).type;
    }
    break;
  case Kind::Condition:
    if (node.patterns.empty())
      expression(*node.children[0]);
    else
      pattern(node.patterns[0], expression(*node.children[0]),
              backing(*node.children[0]));
    break;
  case Kind::ConditionChain:
    for (const auto &condition : node.children)
      expression(*condition);
    break;
  case Kind::If:
    if (!node.patterns.empty())
      pattern(node.patterns[0], expression(*node.children[0]),
              backing(*node.children[0]));
    else
      expression(*node.children[0]);
    if (node.children.size() >= 3)
      type = merge(expression(*node.children[1]), expression(*node.children[2]),
                   node.span);
    else if (node.children.size() >= 2)
      expression(*node.children[1]);
    break;
  case Kind::Match: {
    auto input = expression(*node.children[0]);
    auto region = backing(*node.children[0]);
    type = Type::Never;
    for (std::size_t i = 1; i < node.children.size(); ++i) {
      const auto &arm = *node.children[i];
      if (!arm.patterns.empty())
        pattern(arm.patterns[0], input, region);
      if (arm.flag)
        expression(*arm.children[0]);
      type = merge(type, expression(*arm.children.back()), arm.span);
    }
    break;
  }
  case Kind::Array: {
    if (!types.isProduct(type))
      break;
    const auto &record = types.product(type);
    const auto count = record.arrayCount;
    const auto fieldCount = record.fields.size();
    auto element = node.children.empty()
                       ? inferred(record.components[0],
                                  store.local(current->context.scope))
                       : expression(*node.children[0]);
    for (std::size_t i = 1; !node.flag && i < node.children.size(); ++i)
      element =
          merge(element, expression(*node.children[i]), node.children[i]->span);
    type = count == Type::Unknown
               ? types.structural(AggregateKind::Array, {element}, fieldCount)
               : types.arrayType(element, count);
    break;
  }
  case Kind::Tuple: {
    if (!types.isProduct(type))
      break;
    auto fields = types.product(type).fields;
    for (std::size_t i = 0; i < fields.size(); ++i) {
      if (i < node.children.size())
        fields[i].type = expression(*node.children[i]);
    }
    type = types.regionalProduct(type, std::move(fields), {});
    break;
  }
  case Kind::Closure:
    type = closure(node);
    break;
  default:
    for (const auto &child : node.children)
      expression(*child);
    if (types.containsViews(type))
      type = inferred(type, store.local(current->context.scope));
    break;
  }
  if (node.kind != Kind::Capture)
    for (const auto &child : node.children)
      if (auto found = expressionErrors.find(child.get());
          found != expressionErrors.end() && found->second != Type::Unknown) {
        if (auto own = expressionErrors.find(&node);
            own != expressionErrors.end() && own->second != Type::Unknown)
          own->second = merge(own->second, found->second, node.span);
        else
          expressionErrors[&node] = found->second;
      }
  if (facts(node).opaqueSource != Type::Unknown) {
    auto target = facts(node).rebuiltType;
    if (types.isOpaque(target)) {
      auto fields = types.product(target).fields;
      if (!fields.empty())
        fields[0].type = type;
      type = types.regionalProduct(target, std::move(fields), {});
    }
  }
  if (facts(node).viewConversion) {
    auto location = backing(node);
    type = receiver(type, location, *facts(node).viewConversion, node.span);
    type = types.viewType(type, types.view(facts(node).conversionView).mode,
                          location);
  }
  if (facts(node).unsizedSource != Type::Unknown)
    type = unsized(type, facts(node).rebuiltType);
  if ((node.kind == Kind::Name || node.kind == Kind::Field) &&
      facts(node).variant >= 0 && types.isProduct(type)) {
    auto record = types.product(type);
    auto variant = static_cast<std::size_t>(facts(node).variant);
    if (variant < record.variants.size() &&
        record.variants[variant].fields.empty()) {
      for (auto &field : record.fields)
        if (field.name != "<tag>")
          field.type = Type::Never;
      type = types.regionalProduct(type, std::move(record.fields), {});
    }
  }
  if (facts(node).reborrowSource != Type::Unknown && types.isView(type)) {
    auto source = types.view(type);
    type = types.viewType(source.payload, ParameterMode::Read, source.region);
  }
  if (facts(node).erasedSource != Type::Unknown) {
    type = erased(type, facts(node).rebuiltType, node.span);
  }
  if (facts(node).ownerUnsizeSource != Type::Unknown) {
    auto target = facts(node).rebuiltType;
    if (auto expected = expectedTypes.find(&node);
        expected != expectedTypes.end() &&
        types.eraseRegions(expected->second) == types.eraseRegions(target))
      target = expected->second;
    if (types.isProduct(type) && types.isProduct(target) &&
        !types.product(type).genericArguments.empty() &&
        !types.product(target).genericArguments.empty()) {
      auto sourceArguments = types.product(type).genericArguments;
      auto sourcePayload = sourceArguments.front();
      auto targetPayload = types.product(target).genericArguments.front();
      auto payload = targetPayload;
      auto tail =
          types.erasedTail(types.eraseRegions(sourcePayload), targetPayload);
      if (types.isErased(targetPayload) && tail &&
          tail->second == targetPayload) {
        // The erased payload is bounded by every borrow it hides; the
        // expected type's `from` sources are checked against that bound.
        std::vector<RegionId> borrows;
        // A borrow whose region was not resolved here is at most local.
        for (auto region : contained(sourcePayload))
          if (region == RegionId::Unspecified)
            borrows.push_back(store.local(current->context.scope));
          else if (region != RegionId::Static)
            borrows.push_back(region);
        auto wanted = types.erased(targetPayload).bound;
        const auto &signature = signatureFor(currentFunction);
        const auto &declaration = module.functions[currentFunction];
        for (auto parameter : types.typeParameters(sourcePayload)) {
          if (!types.isParameter(parameter) ||
              propertyContract(parameter, interfaces::Property::Static,
                               currentFunction, node.span,
                               current->context.environment))
            continue;
          std::vector<RegionId> bounds;
          for (std::size_t p = 0; p < signature.parameters.size(); ++p) {
            const auto &syntax = backingSyntax(
                declaration.parameters[p].annotation, signature.parameters[p]);
            if (syntax.sources.empty())
              continue;
            auto subject = signature.parameters[p];
            while (types.isView(subject))
              subject = types.view(subject).payload;
            if (subject == parameter || subject == sourcePayload)
              bounds.push_back(signature.backing[p]);
          }
          auto bound = bounds.empty() ? store.local(current->context.scope)
                                      : bounds.front();
          for (auto candidate : bounds) {
            auto environment = current->context.environment;
            if (wanted != RegionId::Unspecified &&
                solver.outlives(candidate, wanted, environment) ==
                    RegionAnswer::Proven) {
              bound = candidate;
              break;
            }
          }
          if (bound != RegionId::Static)
            borrows.push_back(bound);
        }
        auto bound = borrows.empty()       ? RegionId::Static
                     : borrows.size() == 1 ? borrows.front()
                                           : store.intersection(borrows);
        payload = types.erasedBound(targetPayload, bound);
        if (wanted != RegionId::Unspecified &&
            store.get(wanted).kind != RegionKind::Inference) {
          const auto span = node.kind == Kind::Block && !node.children.empty()
                                ? node.children.back()->span
                                : node.span;
          require(payload, targetPayload, span, true);
          payload = targetPayload;
        }
      } else if (!types.isErased(targetPayload))
        payload = unsized(sourcePayload, targetPayload);
      auto origin = types.product(target).genericOrigin;
      if (origin != Type::Unknown) {
        auto parameters = types.product(origin).genericParameters;
        auto context = current->context;
        for (std::size_t i = 0;
             i < parameters.size() && i < sourceArguments.size(); ++i)
          context.arguments[parameters[i]] =
              i == 0 ? payload : sourceArguments[i];
        target = decorate(target, TypeSyntax{}, context, node.span,
                          RegionId::Unspecified, false);
      }
    }
    type = target;
  }
  if (facts(node).callableCoercion != Type::Unknown) {
    auto adaptation = callableAdaptations.find(&node);
    if (types.isCallable(type)) {
      auto descriptor = types.callable(type);
      if (auto found = closureDescriptors.find(type.index());
          found != closureDescriptors.end())
        descriptor = found->second;
      auto source = types.callableType(std::move(descriptor));
      if (adaptation == callableAdaptations.end())
        type = source;
      else if (types.isFunctionPointer(adaptation->second)) {
        require(source, adaptation->second, node.span, true);
        type = adaptation->second;
      }
    }
  }
  for (auto injection : facts(node).injections) {
    auto fields = types.product(injection).fields;
    if (fields.size() > 1)
      fields[1].type = type;
    type = types.regionalProduct(injection, std::move(fields), {});
  }
  expressions[&node] = type;
  return type;
}
void RegionPass::resultSources(std::size_t index) {
  auto &facts = functions[index];
  const auto &syntax = module.functions[index];
  auto carriesBorrow = [&](Type type) {
    auto regions = contained(type);
    return std::any_of(regions.begin(), regions.end(), [](auto region) {
      return region != RegionId::Static && region != RegionId::Unspecified;
    });
  };
  std::vector<std::size_t> eligible;
  for (std::size_t i = 0; i < syntax.parameters.size(); ++i)
    if (facts.locals[i].mode == ParameterMode::Read ||
        facts.locals[i].mode == ParameterMode::Mut ||
        types.containsViews(signatureFor(index).parameters[i]) ||
        carriesBorrow(signatureFor(index).parameters[i]) ||
        (types.isParameter(signatureFor(index).parameters[i]) &&
         !syntax.parameters[i].annotation.sources.empty()))
      eligible.push_back(i);
  // An async call's future holds its borrowed inputs until it is dropped.
  if (syntax.asynchronous) {
    facts.resultSources = eligible;
    return;
  }
  // Sources written on views nested in optional, tuple and outcome results
  // declare the same relationship as a top-level `from` clause.
  auto declaredSources = resultSourceNames(syntax.annotation, syntax.error);
  std::set<std::size_t> carried, borrowed, named;
  auto add = [&](std::size_t parameter) {
    if (std::find(facts.resultSources.begin(), facts.resultSources.end(),
                  parameter) == facts.resultSources.end())
      facts.resultSources.push_back(parameter);
  };
  if (!carriesBorrow(signatureFor(index).result) &&
      !carriesBorrow(signatureFor(index).error) && declaredSources.empty()) {
    if (types.containsViews(signatureFor(index).result, true) ||
        types.containsViews(signatureFor(index).error, true)) {
      for (auto parameter : facts.genericResultSources)
        if (types.containsViews(signatureFor(index).parameters[parameter],
                                true)) {
          add(parameter);
          if (facts.locals[parameter].mode == ParameterMode::Read ||
              facts.locals[parameter].mode == ParameterMode::Mut)
            facts.resultContents.push_back(parameter);
        }
      auto erasedContents = [&](Type root) {
        std::set<Type> payloads, visited;
        auto visit = [&](auto &&self, Type type) -> void {
          if (!visited.insert(type).second || types.isView(type))
            return;
          if (types.isErased(type)) {
            payloads.insert(type);
            return;
          }
          if (types.isSlice(type)) {
            self(self, types.slice(type).element);
            return;
          }
          if (!types.isProduct(type))
            return;
          const auto &record = types.product(type);
          if (record.genericOrigin != Type::Unknown) {
            auto spelling =
                ownerSpelling(types.product(record.genericOrigin).name);
            if (!spelling.empty()) {
              if (spelling != "weak" && spelling != "local weak" &&
                  !record.genericArguments.empty())
                self(self, record.genericArguments.front());
              return;
            }
          }
          if (record.kind == AggregateKind::Array && !record.components.empty())
            self(self, record.components[0]);
          else if (record.kind == AggregateKind::Coroutine &&
                   record.components.size() > 1)
            self(self, record.components[1]);
          else
            for (const auto &field : record.fields)
              self(self, field.type);
        };
        visit(visit, root);
        return payloads;
      };
      auto payloads = erasedContents(signatureFor(index).result);
      auto errorPayloads = erasedContents(signatureFor(index).error);
      payloads.insert(errorPayloads.begin(), errorPayloads.end());
      if (!payloads.empty())
        for (std::size_t p = 0; p < syntax.parameters.size(); ++p) {
          auto mode = facts.locals[p].mode;
          if (mode != ParameterMode::Take && mode != ParameterMode::Value)
            continue;
          auto inputPayloads =
              erasedContents(signatureFor(index).parameters[p]);
          if (std::any_of(inputPayloads.begin(), inputPayloads.end(),
                          [&](Type type) { return payloads.contains(type); }))
            add(p);
        }
    }
    return;
  }
  if (syntax.constructor) {
    facts.resultSources = eligible;
    return;
  }
  if (!declaredSources.empty()) {
    for (const auto &name : declaredSources) {
      if (name.spelling == "static") {
        for (auto p : eligible) {
          auto candidates = contained(signatureFor(index).parameters[p]);
          candidates.push_back(signatureFor(index).backing[p]);
          if (std::find(candidates.begin(), candidates.end(),
                        RegionId::Static) != candidates.end()) {
            add(p);
            named.insert(p);
          }
        }
        continue;
      }
      auto found = std::find_if(
          syntax.parameters.begin(), syntax.parameters.end(),
          [&](const auto &parameter) {
            return lexicalName(parameter.name, parameter.context) ==
                   lexicalName(name);
          });
      if (found != syntax.parameters.end()) {
        auto p = static_cast<std::size_t>(found - syntax.parameters.begin());
        if (std::find(eligible.begin(), eligible.end(), p) != eligible.end()) {
          add(p);
          named.insert(p);
        } else
          error(syntax.span, "view result source is not viewed input storage");
        continue;
      }
      bool patternBinding = false;
      for (const auto &[slot, parameter] : facts.parameterBindings)
        if (lexicalName(facts.locals[slot].name, facts.locals[slot].context) ==
            lexicalName(name)) {
          add(parameter);
          named.insert(parameter);
          patternBinding = true;
        }
      if (patternBinding)
        continue;
      auto region = signatureFor(index).context.names.find(lexicalName(name));
      if (region == signatureFor(index).context.names.end()) {
        error(syntax.span,
              "unknown view result source '" + name.spelling + "'");
        continue;
      }
      for (auto p : eligible) {
        auto proves = [&](RegionId candidate) {
          return solver.outlives(candidate, region->second,
                                 signatureFor(index).context.environment) ==
                 RegionAnswer::Proven;
        };
        bool inside = false;
        for (auto candidate : contained(signatureFor(index).parameters[p]))
          inside |= proves(candidate);
        if (proves(signatureFor(index).backing[p]))
          borrowed.insert(p);
        if (inside || borrowed.contains(p)) {
          add(p);
          if (inside)
            carried.insert(p);
        }
      }
    }
  } else if (signatureFor(index).strict || namesRegion(syntax.annotation)) {
    auto required = contained(signatureFor(index).result);
    auto errorRegions = contained(signatureFor(index).error);
    required.insert(required.end(), errorRegions.begin(), errorRegions.end());
    for (auto region : required)
      for (auto p : eligible) {
        for (auto candidate : contained(signatureFor(index).parameters[p]))
          if (solver.outlives(candidate, region,
                              signatureFor(index).context.environment) ==
              RegionAnswer::Proven) {
            add(p);
            carried.insert(p);
          }
        if (solver.outlives(signatureFor(index).backing[p], region,
                            signatureFor(index).context.environment) ==
            RegionAnswer::Proven) {
          add(p);
          borrowed.insert(p);
        }
      }
    if (facts.resultSources.empty() &&
        std::any_of(required.begin(), required.end(), [&](auto region) {
          return region != RegionId::Static &&
                 std::find(signatureFor(index).quantified.begin(),
                           signatureFor(index).quantified.end(),
                           region) == signatureFor(index).quantified.end();
        }))
      diagnostics.error("ownership", syntax.span,
                        "view result has no eligible input source");
  } else if (eligible.size() == 1)
    facts.resultSources = eligible;
  else if (eligible.size() > 1)
    diagnostics.error(
        "type", syntax.span,
        "ambiguous view result requires an explicit from relationship");
  else
    diagnostics.error("ownership", syntax.span,
                      "view result has no eligible input source");
  for (auto p : carried)
    if (!borrowed.contains(p) && !named.contains(p))
      facts.resultContents.push_back(p);
}
std::vector<RegionId> RegionPass::contained(Type type) const {
  std::vector<RegionId> result;
  std::vector<Type> active;
  auto visit = [&](auto &&self, Type nested) -> void {
    if (std::find(active.begin(), active.end(), nested) != active.end())
      return;
    active.push_back(nested);
    if (types.isView(nested)) {
      auto region = types.view(nested).region;
      if (std::find(result.begin(), result.end(), region) == result.end())
        result.push_back(region);
      self(self, types.view(nested).payload);
    } else if (types.isSlice(nested))
      self(self, types.slice(nested).element);
    else if (types.isErased(nested)) {
      const auto &record = types.erased(nested);
      for (auto region : record.regionArguments)
        if (std::find(result.begin(), result.end(), region) == result.end())
          result.push_back(region);
      if (record.bound != RegionId::Unspecified &&
          std::find(result.begin(), result.end(), record.bound) == result.end())
        result.push_back(record.bound);
      for (auto argument : record.arguments)
        self(self, argument);
      for (const auto &binding : record.associated)
        self(self, binding.argument);
    } else if (types.isProduct(nested)) {
      const auto &record = types.product(nested);
      if (record.kind == AggregateKind::VarArgs)
        for (auto region : record.regionArguments)
          if (std::find(result.begin(), result.end(), region) == result.end())
            result.push_back(region);
      if (record.kind == AggregateKind::Array && !record.components.empty())
        self(self, record.components[0]);
      else if (record.kind == AggregateKind::Coroutine &&
               record.components.size() > 1)
        self(self, record.components[1]);
      else
        for (const auto &field : record.fields)
          self(self, field.type);
      for (auto argument : record.genericArguments)
        self(self, argument);
    }
    active.pop_back();
  };
  visit(visit, type);
  return result;
}
void RegionPass::wellformed(Type type, Span span, bool indirect, bool tail,
                            unsigned depth) {
  if (type == Type::Unknown)
    return;
  if (std::find(wellformedActive.begin(), wellformedActive.end(), type) !=
      wellformedActive.end())
    return;
  wellformedActive.push_back(type);
  struct Pop {
    std::vector<Type> &active;
    ~Pop() { active.pop_back(); }
  } pop{wellformedActive};
  if (depth > limits::typeDepth) {
    error(span, "unsized well-formedness nesting limit exceeded", true);
    return;
  }
  if (!types.isSized(type) && !indirect && !tail &&
      !(current &&
        propertyContract(type, interfaces::Property::Sized, currentFunction,
                         span, current->context.environment)))
    diagnostics.error(
        "type", span,
        types.isParameter(type)
            ? "by-value use of a possibly unsized type parameter requires a "
              "Sized bound; an interface's 'Self' is unsized unless declared "
              "'interface Name: Sized'"
            : "unsized value requires a view or a metadata-supporting owner");
  if (types.isView(type)) {
    wellformed(types.view(type).payload, span, true, false, depth + 1);
    return;
  }
  if (types.isSlice(type)) {
    if (!types.isSized(types.slice(type).element))
      diagnostics.error("type", span, "slice element requires Sized");
    return;
  }
  if (!types.isProduct(type))
    return;
  auto record = types.product(type);
  if (record.kind == AggregateKind::Array && !record.components.empty()) {
    wellformed(record.components[0], span, false, false, depth + 1);
    return;
  }
  if (!types.isSized(type) && !types.isSymbolic(type) &&
      types.pointerMetadata(type) != PointerMetadata::ElementCount &&
      types.pointerMetadata(type) != PointerMetadata::Witness)
    diagnostics.error(
        "feature", span,
        "unsized aggregate tails require metadata-bearing layout lowering");
  for (std::size_t i = 0; i < record.fields.size(); ++i) {
    auto allowedTail = (record.kind == AggregateKind::Product ||
                        record.kind == AggregateKind::Tuple ||
                        record.kind == AggregateKind::ManualDrop ||
                        record.kind == AggregateKind::UnsafeCell ||
                        record.kind == AggregateKind::Cell ||
                        record.kind == AggregateKind::RefCell) &&
                       i + 1 == record.fields.size();
    wellformed(record.fields[i].type, span, false, allowedTail, depth + 1);
  }
}
Type RegionPass::erased(Type source, Type target, Span span) {
  if (types.isView(source) && types.isView(target)) {
    const auto from = types.view(source), to = types.view(target);
    return types.viewType(erased(from.payload, to.payload, span), to.mode,
                          from.region);
  }
  if (types.isErased(target)) {
    if (types.isView(source))
      source = types.view(source).payload;
    auto result = eraseContract(source, target, currentFunction, span,
                                current->context.environment);
    return types.isErased(source)
               ? types.erasedBound(result, types.erased(source).bound)
               : result;
  }
  if (types.isProduct(source) && types.isProduct(target)) {
    const auto &actual = types.product(source);
    const auto &wanted = types.product(target);
    if (wanted.fields.size() == actual.fields.size() &&
        !wanted.fields.empty()) {
      auto fields = wanted.fields;
      for (std::size_t p = 0; p + 1 < fields.size(); ++p)
        fields[p].type = actual.fields[p].type;
      auto payload = actual.fields.back().type;
      auto regions = actual.regionArguments;
      fields.back().type = erased(payload, fields.back().type, span);
      return types.regionalProduct(target, std::move(fields),
                                   std::move(regions));
    }
  }
  return target;
}

Type RegionPass::unsized(Type source, Type target) {
  if (types.isView(source) && types.isSlice(target)) {
    const auto actual = types.view(source);
    if (types.isProduct(actual.payload) &&
        types.product(actual.payload).kind == AggregateKind::Array)
      return types.viewType(unsized(actual.payload, target), actual.mode,
                            actual.region);
  }
  if (types.isView(source) && types.isView(target)) {
    const auto actual = types.view(source), wanted = types.view(target);
    if (wanted.mode == ParameterMode::Mut &&
        actual.mode != ParameterMode::Mut) {
      error(current->span,
            "unsizing cannot upgrade read access to mutable access");
      return source;
    }
    return types.viewType(unsized(actual.payload, wanted.payload), wanted.mode,
                          actual.region);
  }
  if (types.isSlice(target) && types.isProduct(source) &&
      types.product(source).kind == AggregateKind::Array) {
    const auto &actual = types.product(source);
    auto element =
        actual.fields.empty() ? actual.components[0] : actual.fields[0].type;
    return types.sliceType(element);
  }
  if (types.isProduct(source) && types.isProduct(target)) {
    const auto &actual = types.product(source);
    const auto &wanted = types.product(target);
    if (wanted.fields.size() == actual.fields.size() &&
        !wanted.fields.empty()) {
      auto fields = wanted.fields;
      for (std::size_t i = 0; i + 1 < fields.size(); ++i)
        fields[i].type = actual.fields[i].type;
      auto payload = actual.fields.back().type;
      fields.back().type = unsized(payload, fields.back().type);
      return types.regionalProduct(target, std::move(fields),
                                   types.product(target).regionArguments);
    }
  }
  return source == target ? source : target;
}
Type RegionPass::signatureType(std::size_t index) {
  const auto &signature = signatureFor(index);
  CallableType descriptor;
  for (std::size_t i = 0; i < signature.parameters.size(); ++i)
    descriptor.parameters.push_back(
        {signature.parameters[i], functions[index].locals[i].mode,
         module.functions[index].parameters[i].name});
  descriptor.parameterRegions = signature.backing;
  descriptor.regionParameters = signature.quantified;
  descriptor.regions = module.functions[index].regions;
  for (auto region : signature.backing)
    if (store.get(region).kind == RegionKind::Bound &&
        std::find(descriptor.regionParameters.begin(),
                  descriptor.regionParameters.end(),
                  region) == descriptor.regionParameters.end())
      descriptor.regionParameters.push_back(region);
  descriptor.regionUniverse = signature.context.scope.universe;
  descriptor.result = signature.result;
  descriptor.error = signature.error;
  descriptor.abiResult = signature.result;
  descriptor.resultSources = functions[index].resultSources;
  descriptor.regionRequirements = signature.obligations;
  return types.callableType(std::move(descriptor));
}
void RegionPass::inferArguments(Type pattern, Type actual,
                                std::vector<TypeBinding> &bindings,
                                std::set<Type> &inferred,
                                const std::set<Type> &fixed, Span span) {
  if (actual == Type::Never)
    return;
  for (auto &binding : bindings)
    if (binding.parameter == pattern) {
      if (!fixed.contains(pattern))
        binding.argument = inferred.insert(pattern).second
                               ? actual
                               : merge(binding.argument, actual, span);
      return;
    }
  if (pattern == actual)
    return;
  auto pair = std::pair{pattern, actual};
  if (std::find(inferringArguments.begin(), inferringArguments.end(), pair) !=
      inferringArguments.end())
    return;
  inferringArguments.push_back(pair);
  struct Pop {
    std::vector<std::pair<Type, Type>> &active;
    ~Pop() { active.pop_back(); }
  } pop{inferringArguments};
  auto infer = [&](Type left, Type right) {
    inferArguments(left, right, bindings, inferred, fixed, span);
  };
  if (types.isView(pattern) && types.isView(actual))
    infer(types.view(pattern).payload, types.view(actual).payload);
  else if (types.isSlice(pattern)) {
    auto element = types.slice(pattern).element;
    if (types.isSlice(actual))
      infer(element, types.slice(actual).element);
    else if (types.isProduct(actual) &&
             types.product(actual).kind == AggregateKind::Array &&
             types.product(actual).components.size() == 1)
      infer(element, types.product(actual).components[0]);
  } else if (types.isProduct(pattern) && types.isProduct(actual)) {
    const auto left = types.product(pattern), right = types.product(actual);
    auto arguments = left.genericArguments.empty() ? left.genericParameters
                                                   : left.genericArguments;
    if (!arguments.empty() &&
        arguments.size() == right.genericArguments.size()) {
      for (std::size_t i = 0; i < arguments.size(); ++i)
        infer(arguments[i], right.genericArguments[i]);
    } else if (left.kind == AggregateKind::Array && !left.components.empty() &&
               left.components.size() == right.components.size()) {
      for (std::size_t i = 0; i < left.components.size(); ++i)
        infer(left.components[i], right.components[i]);
    } else if (left.fields.size() == right.fields.size())
      for (std::size_t i = 0; i < left.fields.size(); ++i)
        infer(left.fields[i].type, right.fields[i].type);
  } else if (types.isFunctionPointer(pattern) &&
             types.isFunctionPointer(actual)) {
    const auto left = types.callable(pattern), right = types.callable(actual);
    for (std::size_t i = 0;
         i < left.parameters.size() && i < right.parameters.size(); ++i)
      infer(left.parameters[i].type, right.parameters[i].type);
    infer(left.result, right.result);
    infer(left.error, right.error);
  }
}
// A `Within<region r>` bound states that everything the generic argument
// borrows outlives `r`. The library interface has a blanket implementation, so
// this is the only place the obligation is enforced.
// A `Within<region s>` bound lets the callee retain a value of its type
// parameter for as long as `s`, typically inside storage reachable from a
// parameter that carries `s`. Local regions do not distinguish scopes here, so
// the retention is recorded for the loan analysis, which ties the argument's
// loans to the views of every parameter that carries `s`.
void RegionPass::withinFlows(std::size_t index) {
  const auto &declaration = module.functions[index];
  auto &flows = functions[index].withinFlows;
  auto record = [&](const std::string &subject, const SyntaxContextPtr &context,
                    const TypeSyntax &bound) {
    const auto separator = bound.name.rfind("::");
    const auto name = separator == std::string::npos
                          ? bound.name
                          : bound.name.substr(separator + 2);
    if (name != "Within" || bound.arguments.size() != 1 ||
        bound.arguments[0].region.empty())
      return;
    auto found =
        current->context.names.find(lexicalName(bound.arguments[0].region));
    if (found == current->context.names.end() ||
        found->second == RegionId::Static)
      return;
    const auto parameters =
        std::min(declaration.parameters.size(), current->parameters.size());
    for (std::size_t source = 0; source < parameters; ++source) {
      auto type = functions[index].locals[source].type;
      if (!types.isParameter(type) || !matchesGeneric(type, subject, context))
        continue;
      for (std::size_t target = 0; target < parameters; ++target) {
        if (target == source)
          continue;
        auto regions = contained(current->parameters[target]);
        if (current->backing[target] != found->second &&
            std::find(regions.begin(), regions.end(), found->second) ==
                regions.end())
          continue;
        std::pair<std::size_t, std::size_t> flow{source, target};
        if (std::find(flows.begin(), flows.end(), flow) == flows.end())
          flows.push_back(flow);
      }
    }
  };
  for (const auto &parameter : declaration.genericParameters)
    if (parameter.kind == GenericParameterKind::Type)
      for (const auto &bound : parameter.bounds)
        record(parameter.name, parameter.context, bound);
  for (const auto &constraint : declaration.constraints)
    for (const auto &bound : constraint.bounds)
      record(constraint.subject.name, constraint.subject.context, bound);
}
void RegionPass::withinBounds(
    const std::vector<GenericParameter> &parameters,
    const std::vector<GenericConstraint> &constraints,
    const std::vector<TypeBinding> &arguments, const RegionContext &declaration,
    const std::vector<std::pair<RegionId, RegionId>> &bindings, Span span) {
  auto enforce = [&](Type argument, const TypeSyntax &bound) {
    const auto separator = bound.name.rfind("::");
    const auto name = separator == std::string::npos
                          ? bound.name
                          : bound.name.substr(separator + 2);
    if (name != "Within" || bound.arguments.size() != 1 ||
        bound.arguments[0].region.empty())
      return;
    auto found = declaration.names.find(lexicalName(bound.arguments[0].region));
    if (found == declaration.names.end())
      return;
    auto limit = replace(found->second, bindings);
    // A higher-ranked `r` lives only for one call of the callee, so a region
    // from an enclosing universe already outlives it.
    auto enclosing = [&](auto &&self, RegionId region) -> bool {
      const auto &source = store.get(region);
      if (source.kind == RegionKind::Intersection)
        return std::all_of(source.sources.begin(), source.sources.end(),
                           [&](auto nested) { return self(self, nested); });
      const auto &target = store.get(limit);
      return target.kind == RegionKind::Rigid &&
             source.universe != target.universe &&
             store.ancestor(source.universe, target.universe);
    };
    for (auto region : contained(argument))
      if (!enclosing(enclosing, region))
        require(region, limit, span);
  };
  for (const auto &parameter : parameters) {
    if (parameter.kind != GenericParameterKind::Type)
      continue;
    auto binding = std::find_if(
        arguments.begin(), arguments.end(), [&](const auto &entry) {
          return types.isParameter(entry.parameter) &&
                 matchesGeneric(entry.parameter, parameter.name,
                                parameter.context);
        });
    if (binding == arguments.end() || binding->argument == binding->parameter)
      continue;
    for (const auto &bound : parameter.bounds)
      enforce(binding->argument, bound);
    for (const auto &constraint : constraints)
      if (lexicalName(constraint.subject.name, constraint.subject.context) ==
          lexicalName(parameter.name, parameter.context))
        for (const auto &bound : constraint.bounds)
          enforce(binding->argument, bound);
  }
}
void RegionPass::callableArguments(
    const std::vector<GenericParameter> &parameters,
    const std::vector<GenericConstraint> &constraints,
    const std::vector<TypeBinding> &arguments, RegionContext &declaration,
    RegionContext &caller, Span span,
    std::vector<std::pair<RegionId, RegionId>> &bindings) {
  for (const auto &parameter : parameters) {
    if (parameter.kind != GenericParameterKind::Type)
      continue;
    auto binding = std::find_if(
        arguments.begin(), arguments.end(), [&](const auto &entry) {
          return types.isParameter(entry.parameter) &&
                 matchesGeneric(entry.parameter, parameter.name,
                                parameter.context);
        });
    if (binding == arguments.end())
      continue;
    std::vector<const TypeSyntax *> bounds;
    for (const auto &bound : parameter.bounds)
      bounds.push_back(&bound);
    for (const auto &constraint : constraints)
      if (lexicalName(constraint.subject.name, constraint.subject.context) ==
          lexicalName(parameter.name, parameter.context))
        for (const auto &bound : constraint.bounds)
          bounds.push_back(&bound);
    for (const auto *bound : bounds) {
      if (bound->form != TypeForm::Callable)
        continue;
      auto constraint = types.parameter(binding->parameter).callableConstraint;
      if (constraint == Type::Unknown)
        continue;
      auto expected = types.substitute(
          decorate(constraint, *bound, declaration, span), arguments);
      if (binding->argument == binding->parameter)
        continue;
      auto actual = callableBound(binding->argument, caller, span);
      if (!types.isCallable(actual)) {
        error(span,
              "generic argument does not satisfy its callable region contract");
        continue;
      }
      if (current) {
        actual =
            normalize(actual, {}, currentFunction, span, caller.environment);
        expected =
            normalize(expected, {}, currentFunction, span, caller.environment);
      }
      infer(actual, expected, bindings);
      auto answer = relations.coerce(actual, replace(expected, bindings),
                                     caller.environment);
      if (answer != RegionAnswer::Proven)
        error(span,
              answer == RegionAnswer::Inconclusive
                  ? "quantified callable region solving is inconclusive"
                  : "generic callable argument violates its declared "
                    "relationship",
              answer == RegionAnswer::Inconclusive);
    }
  }
}
Type RegionPass::normalizeValue(Type type, Span span) {
  if (type.index() < builtinTypeCount)
    return type;
  return normalize(type, {}, currentFunction, span,
                   current->context.environment, false);
}
Type RegionPass::normalize(Type type, std::span<const TypeBinding> bindings,
                           std::size_t function, Span span,
                           const RegionEnvironment &environment,
                           bool callableSignature) {
  return normalizeContract(
      type, callableSignature, bindings, function, span, environment,
      [&](Type parameter, Span location) {
        if (auto found = callableContracts.find(parameter);
            found != callableContracts.end())
          return found->second;
        const auto &source = signatureFor(function).context;
        RegionContext context{source.scope, environment, source.names,
                              source.types, source.arguments};
        return callableBound(parameter, context, location);
      },
      [&](Type value, const TypeSyntax &syntax, Span location) {
        const auto &source = signatureFor(function).context;
        RegionContext context{source.scope, environment, source.names,
                              source.types, source.arguments};
        return decorate(value, syntax, context, location);
      });
}
Type RegionPass::callableBound(Type type, RegionContext &context, Span span) {
  if (auto found = closureDescriptors.find(type.index());
      found != closureDescriptors.end())
    return types.callableType(found->second);
  if (auto found = callableContracts.find(type);
      found != callableContracts.end())
    return found->second;
  if (!types.isParameter(type) || !types.isCallable(type))
    return type;
  auto declared = [&](const std::vector<GenericParameter> &parameters,
                      const std::vector<GenericConstraint> &constraints)
      -> const TypeSyntax * {
    for (const auto &parameter : parameters)
      if (matchesGeneric(type, parameter.name, parameter.context))
        for (const auto &bound : parameter.bounds)
          if (bound.form == TypeForm::Callable)
            return &bound;
    for (const auto &constraint : constraints)
      if (matchesGeneric(type, constraint.subject.name,
                         constraint.subject.context))
        for (const auto &bound : constraint.bounds)
          if (bound.form == TypeForm::Callable)
            return &bound;
    return nullptr;
  };
  if (currentFunction < module.functions.size()) {
    const auto &function = module.functions[currentFunction];
    auto bound = declared(function.genericParameters, function.constraints);
    if (!bound && function.implementation >= 0) {
      const auto &owner = module.implementations[function.implementation];
      bound = declared(owner.genericParameters, owner.constraints);
    }
    if (!bound)
      for (const auto &[identity, owner] : products)
        if (owner->name == function.owner ||
            types.name(identity) == function.owner) {
          const auto &syntax = module.products[module.products.indexOf(owner)];
          bound = declared(syntax.genericParameters, syntax.constraints);
          break;
        }
    if (!bound && !function.interfaceOwner.empty())
      if (auto declaration = interfaceDeclaration(function)) {
        const auto &owner = module.interfaces[*declaration];
        bound = declared(owner.genericParameters, owner.constraints);
      }
    if (bound)
      return decorate(types.parameter(type).callableConstraint, *bound, context,
                      span);
  }
  error(span, "cannot establish the declared quantified callable bound", true);
  return type;
}
void RegionPass::run() {
  std::vector<RegionContext> productContexts;
  for (const auto &[identity, product] : products) {
    if (product->item.checkedImport) {
      productContexts.emplace_back(RegionContext{store.binder(), {}, {}, {}});
      continue;
    }
    auto context = RegionContext{store.binder(), {}, {}, {}};
    auto declaredRegions =
        regionNames(product->genericParameters, product->regions, product->span,
                    product->nameContext);
    declare(context, declaredRegions, product->span);
    assumptions(context, product->genericParameters, product->constraints,
                product->span, context.environment.assumptions);
    std::vector<RegionId> regions;
    for (const auto &name : declaredRegions)
      regions.push_back(context.names.at(lexicalName(name)));
    auto arguments = types.product(identity).genericParameters;
    auto shell = types.regionalShell(identity, regions, arguments);
    types.setRegionPattern(shell, shell);
    types.setRegionPattern(identity, shell);
    nominalRegions.emplace(NominalKey{identity, regions, arguments},
                           NominalRegion{shell});
    productContexts.push_back(std::move(context));
  }
  for (std::size_t i = 0; i < products.size(); ++i) {
    const auto &[identity, product] = products[i];
    if (product->item.checkedImport)
      continue;
    auto &context = productContexts[i];
    TypeSyntax syntax;
    syntax.regions = regionNames(product->genericParameters, product->regions,
                                 product->span, product->nameContext);
    decorate(identity, syntax, context, product->span);
    wellformed(identity, product->span, true);
  }
  std::vector<std::pair<const interfaces::Implementation *, RegionContext>>
      ruleContexts;
  auto decorateRule = [&](interfaces::Implementation &rule) {
    if (rule.declaration >= module.implementations.size())
      return;
    const auto &syntax = module.implementations[rule.declaration];
    if (syntax.item.checkedImport)
      return;
    RegionContext context{store.binder(), {}, {}, {}};
    if (!rule.regions.empty()) {
      const auto &region = store.get(rule.regions[0]);
      context.scope = {region.binder, region.universe};
    }
    context.environment.universe = context.scope.universe;
    context.environment.assumptions = rule.regionRequirements;
    std::size_t region = 0, type = 0;
    for (const auto &parameter : syntax.genericParameters)
      if (parameter.kind == GenericParameterKind::Region) {
        if (region < rule.regions.size())
          context.names[lexicalName(parameter.name, parameter.context)] =
              rule.regions[region++];
      } else if (type < rule.parameters.size()) {
        auto identity = rule.parameters[type++];
        context.types[lexicalName(parameter.name, parameter.context)] =
            identity;
        context.arguments[identity] = identity;
      }
    for (const auto &parameter : syntax.genericParameters) {
      if (parameter.kind != GenericParameterKind::Type)
        continue;
      auto identity =
          context.types.at(lexicalName(parameter.name, parameter.context));
      auto remember = [&](const TypeSyntax &bound) {
        if (bound.form == TypeForm::Callable)
          callableContracts[identity] =
              decorate(types.parameter(identity).callableConstraint, bound,
                       context, syntax.span);
      };
      for (const auto &bound : parameter.bounds)
        remember(bound);
      for (const auto &constraint : syntax.constraints)
        if (lexicalName(constraint.subject.name, constraint.subject.context) ==
            lexicalName(parameter.name, parameter.context))
          for (const auto &bound : constraint.bounds)
            remember(bound);
    }
    rule.target = decorate(rule.target, syntax.target, context, syntax.span);
    // Associated values naming a region-parameterized type carry their region
    // arguments, so projections substitute family regions into them.
    if (!types.isErased(rule.interfaceType))
      return;
    const auto &definition =
        std::as_const(interfaceData)
            .definitions[types.erased(rule.interfaceType).declaration];
    context.arguments[definition.self] = rule.target;
    rule.interfaceType =
        decorate(rule.interfaceType, syntax.interface, context, syntax.span);
    for (auto &[ordinal, value] : rule.associated) {
      if (ordinal >= definition.associated.size() ||
          !types.isProduct(value.value))
        continue;
      const auto *provided = [&]() -> const Module::Associated * {
        for (const auto &candidate : syntax.associated)
          if (candidate.name == definition.associated[ordinal].name &&
              !candidate.constant && !candidate.value.empty())
            return &candidate;
        return nullptr;
      }();
      const auto *owner = declaration(value.value);
      if (!provided || !owner || owner->regions.empty())
        continue;
      auto family = context;
      std::size_t familyRegion = 0, familyType = 0;
      for (const auto &parameter : provided->genericParameters)
        if (parameter.kind == GenericParameterKind::Region) {
          if (familyRegion < value.regions.size())
            family.names[lexicalName(parameter.name, parameter.context)] =
                value.regions[familyRegion++];
        } else if (familyType < value.parameters.size()) {
          auto identity = value.parameters[familyType++];
          family.types[lexicalName(parameter.name, parameter.context)] =
              identity;
          family.arguments[identity] = identity;
        }
      family.environment.assumptions.insert(
          family.environment.assumptions.end(),
          value.regionRequirements.begin(), value.regionRequirements.end());
      if (familyRegion != 0) {
        const auto &region = store.get(value.regions[0]);
        family.scope = {region.binder, region.universe};
        family.environment.universe = region.universe;
      }
      value.value =
          decorate(value.value, provided->value, family, provided->span);
    }
    ruleContexts.emplace_back(&rule, std::move(context));
  };
  std::vector<const interfaces::Implementation *> implementationRules(
      module.implementations.size());
  for (std::size_t i = 0; i < interfaceData.implementations.size(); ++i) {
    if (interfaceData.importedImplementation(i))
      continue;
    decorateRule(interfaceData.implementations[i]);
    const auto &rule = std::as_const(interfaceData).implementations[i];
    if (rule.declaration < implementationRules.size())
      implementationRules[rule.declaration] = &rule;
  }
  for (const auto &[origin, index] :
       interfaceData.unpinImplementations.entries()) {
    if (!interfaceData.unpinImplementations.isImported(index) &&
        !interfaceData.unpinImplementations.at(origin).checkedImport)
      decorateRule(interfaceData.unpinImplementations[origin]);
  }
  for (const auto &[key, index] :
       interfaceData.structuralDeclarations.entries()) {
    if (!interfaceData.structuralDeclarations.isImported(index) &&
        !interfaceData.structuralDeclarations.at(key)
             .implementation.checkedImport)
      decorateRule(interfaceData.structuralDeclarations[key].implementation);
  }
  if (!diagnostics.empty())
    return;
  auto callableContract = [&](Type type) {
    if (auto found = callableContracts.find(type);
        found != callableContracts.end())
      return found->second;
    return types.isCallable(type) ? types.callableType(types.callable(type))
                                  : Type::Unknown;
  };
  for (const auto &[rule, context] : ruleContexts) {
    interfaces::Solver proof(types, interfaceData, diagnostics,
                             rule->requirements, context.environment);
    proof.setEqualities(rule->equalities);
    proof.setCallableProof([&](Type parameter, Type actual,
                               const std::vector<TypeBinding> &arguments,
                               std::span<const RegionBinding> bindings,
                               Span span) {
      auto expected = types.substituteRegions(
          types.substitute(callableContract(parameter), arguments), bindings);
      expected = proof.normalize(expected, {}, span);
      actual = proof.normalize(callableContract(actual), {}, span);
      if (!types.satisfiesCallable(types.eraseRegions(actual),
                                   types.eraseRegions(expected)))
        return false;
      RegionSolver regions(store);
      RegionTypeSolver contracts(types, regions);
      return contracts.coerce(actual, expected, context.environment) ==
             RegionAnswer::Proven;
    });
    proof.wellFormedInterface(rule->target, rule->interfaceType,
                              module.implementations[rule->declaration].span);
  }
  if (!diagnostics.empty())
    return;
  for (std::size_t i = module.functions.nativeSize();
       i < module.functions.size(); ++i) {
    if (module.functions.header(i).item.checkedImport)
      continue;
    const auto &syntax = module.functions[i];
    auto &signature = signatureFor(i);
    signature.strict =
        !syntax.regions.empty() ||
        ((!syntax.interfaceOwner.empty() || syntax.implementation >= 0) &&
         !seeds[i].parameters.empty());
    auto &context = signature.context;
    context.scope = seeds[i].scope;
    context.environment = std::move(seeds[i].environment);
    context.names = std::move(seeds[i].names);
    signature.quantified = std::move(seeds[i].parameters);
    current = &signature;
    currentFunction = i;
    wellformed(functions[i].result, syntax.span);
    signature.obligations = context.environment.assumptions;
    for (std::size_t p = 0; p < syntax.parameters.size(); ++p) {
      wellformed(functions[i].locals[p].type, syntax.parameters[p].span,
                 functions[i].locals[p].mode == ParameterMode::Read ||
                     functions[i].locals[p].mode == ParameterMode::Mut);
      auto region = store.bound(context.scope, syntax.parameters[p].name);
      const auto &backed = backingSyntax(syntax.parameters[p].annotation,
                                         functions[i].locals[p].type);
      if (!backed.sources.empty() && !types.isView(functions[i].locals[p].type))
        region = sources(backed, context, syntax.parameters[p].span, region);
      context.names.emplace(
          lexicalName(syntax.parameters[p].name, syntax.parameters[p].context),
          region);
      signature.backing.push_back(region);
    }
    for (std::size_t p = 0; p < syntax.parameters.size(); ++p) {
      const auto *annotation = &syntax.parameters[p].annotation;
      auto type = functions[i].locals[p].type;
      if (syntax.parameters[p].name == "self" && syntax.implementation >= 0) {
        annotation = &module.implementations[syntax.implementation].target;
        // An explicit pinned receiver adds a borrow even when its target is
        // already pinned.
        if ((annotation->form != TypeForm::Pinned ||
             (syntax.explicitReceiver &&
              syntax.parameters[p].annotation.form == TypeForm::Pinned)) &&
            types.isProduct(type) &&
            types.product(type).kind == AggregateKind::Pin &&
            types.isView(types.product(type).fields[0].type)) {
          auto view = types.view(types.product(type).fields[0].type);
          auto region = view.region == RegionId::Unspecified
                            ? signature.backing[p]
                            : view.region;
          if (region == RegionId::Unspecified)
            region = store.inference(context.scope);
          auto payload = decorate(view.payload, *annotation, context,
                                  syntax.parameters[p].span, region);
          signature.parameters.push_back(
              types.structural(AggregateKind::Pin,
                               {types.viewType(payload, view.mode, region)}));
          continue;
        }
      }
      // An elided region argument of a `read`/`mut` parameter's payload is
      // its own quantified region, outliving the parameter's view region, so
      // reborrows of nested views satisfy the invariant payload.
      auto fallback = signature.backing[p];
      bool viewed = !types.isView(type) &&
                    (functions[i].locals[p].mode == ParameterMode::Read ||
                     functions[i].locals[p].mode == ParameterMode::Mut);
      if (viewed)
        fallback = store.bound(context.scope, "<elided>");
      signature.parameters.push_back(decorate(
          type, *annotation, context, syntax.parameters[p].span, fallback));
      if (viewed) {
        auto used = contained(signature.parameters.back());
        if (std::find(used.begin(), used.end(), fallback) != used.end())
          signature.quantified.push_back(fallback);
      }
      // `Self` names the receiver's target with its declared region arguments,
      // not a fresh instance at the annotation's fallback region.
      if (syntax.parameters[p].name == "self" && syntax.implementation >= 0) {
        auto self = signature.parameters.back();
        if (types.isView(self))
          self = types.view(self).payload;
        if (types.isProduct(self))
          context.types[lexicalName("Self", syntax.lexicalContext)] = self;
      }
    }
    for (std::size_t p = 0; p < signature.parameters.size(); ++p)
      for (auto region : contained(signature.parameters[p]))
        context.environment.assumptions.push_back(
            {region, signature.backing[p]});
    for (const auto &[slot, parameter] : functions[i].parameterBindings)
      context.names.emplace(lexicalName(functions[i].locals[slot].name,
                                        functions[i].locals[slot].context),
                            signature.backing[parameter]);
    RegionId fallback = RegionId::Unspecified;
    std::vector<RegionId> eligible;
    for (std::size_t p = 0; p < syntax.parameters.size(); ++p)
      if (functions[i].locals[p].mode == ParameterMode::Read ||
          functions[i].locals[p].mode == ParameterMode::Mut ||
          types.containsViews(signature.parameters[p]))
        eligible.push_back(types.isView(signature.parameters[p])
                               ? types.view(signature.parameters[p]).region
                               : signature.backing[p]);
    if (eligible.size() == 1)
      fallback = eligible[0];
    signature.result = decorate(functions[i].result, syntax.annotation, context,
                                syntax.span, fallback);
    signature.error = decorate(functions[i].error, syntax.error, context,
                               syntax.span, fallback);
  }
  if (!diagnostics.empty())
    return;
  auto inferredAsyncBodyResult = [&](std::size_t index, RegionContext &context,
                                     RegionId fallback) {
    const auto &syntax = module.functions[index];
    if (!syntax.asyncDefaultFutureInferred ||
        syntax.asyncDefaultBodyResult.form != TypeForm::Opaque)
      return signatureFor(index).result;
    auto selected = interfaceDeclaration(syntax);
    if (!selected)
      return signatureFor(index).result;
    const auto declaration = *selected;
    const auto *owner = &module.interfaces[declaration];
    if (declaration >= interfaceData.definitions.size())
      return signatureFor(index).result;
    const auto &definition =
        std::as_const(interfaceData).definitions[declaration];
    auto family =
        std::find_if(definition.associated.begin(), definition.associated.end(),
                     [&](const auto &candidate) {
                       return candidate.name == syntax.asyncFuture;
                     });
    auto familySyntax =
        std::find_if(owner->associated.begin(), owner->associated.end(),
                     [&](const auto &candidate) {
                       return candidate.name == syntax.asyncFuture;
                     });
    if (family == definition.associated.end() ||
        familySyntax == owner->associated.end() ||
        family->defaultValue == Type::Unknown)
      return signatureFor(index).result;

    auto future = family->defaultValue;
    std::vector<TypeBinding> typeBindings;
    std::size_t type = 0;
    auto bindType = [&](Type parameter) {
      if (type < functions[index].genericParameters.size())
        typeBindings.push_back(
            {parameter, functions[index].genericParameters[type++]});
    };
    bindType(definition.self);
    std::size_t parameter = 0;
    for (const auto &generic : owner->genericParameters)
      if (generic.kind != GenericParameterKind::Region &&
          parameter < definition.parameters.size()) {
        bindType(definition.parameters[parameter]);
        ++parameter;
      }
    parameter = 0;
    for (const auto &generic : familySyntax->genericParameters)
      if (generic.kind != GenericParameterKind::Region &&
          parameter < family->parameters.size()) {
        bindType(family->parameters[parameter]);
        ++parameter;
      }
    future = types.substitute(future, typeBindings);

    std::vector<RegionBinding> regionBindings;
    std::size_t region = 0;
    for (const auto &generic : owner->genericParameters)
      if (generic.kind == GenericParameterKind::Region &&
          region < definition.regions.size()) {
        auto found =
            context.names.find(lexicalName(generic.name, generic.context));
        if (found != context.names.end())
          regionBindings.push_back({definition.regions[region], found->second});
        ++region;
      }
    region = 0;
    for (const auto &generic : familySyntax->genericParameters)
      if (generic.kind == GenericParameterKind::Region &&
          region < family->regions.size()) {
        auto found =
            context.names.find(lexicalName(generic.name, generic.context));
        if (found != context.names.end())
          regionBindings.push_back({family->regions[region], found->second});
        ++region;
      }
    // The checker leaves captured access-parameter views unregioned; they
    // follow the same single-source elision as the declared result.
    if (fallback != RegionId::Unspecified)
      regionBindings.push_back({RegionId::Unspecified, fallback});
    future = types.substituteRegions(future, regionBindings);
    // The coroutine closure is a generic argument of the future state.
    if (types.isProduct(future) &&
        types.product(future).genericOrigin != Type::Unknown) {
      auto record = types.product(future);
      for (auto &argument : record.genericArguments)
        argument = types.substituteRegions(argument, regionBindings);
      future = types.instantiateProduct(record.genericOrigin,
                                        std::move(record.genericArguments));
    }
    return decorate(future, TypeSyntax{}, context, syntax.span, fallback);
  };
  for (std::size_t i = module.functions.nativeSize();
       i < module.functions.size(); ++i) {
    if (module.functions.header(i).item.checkedImport)
      continue;
    currentFunction = i;
    current = &signatureFor(i);
    currentFacts = &functions[i];
    expressions.clear();
    locals.clear();
    storage.clear();
    for (const auto &local : functions[i].locals) {
      storage.push_back(local.storage == StorageDuration::Static
                            ? RegionId::Static
                            : store.local(current->context.scope));
      locals.push_back(inferred(local.type, storage.back()));
    }
    for (std::size_t local = module.functions[i].parameters.size();
         local < functions[i].locals.size(); ++local)
      wellformed(functions[i].locals[local].type,
                 functions[i].locals[local].span);
    for (std::size_t p = 0; p < current->parameters.size(); ++p) {
      locals[p] = current->parameters[p];
      storage[p] = current->backing[p];
      if (module.functions[i].parameters[p].pattern)
        pattern(*module.functions[i].parameters[p].pattern, locals[p],
                storage[p]);
    }
    resultSources(i);
    functions[i].regionSignature = signatureType(i);
    withinFlows(i);
    for (const auto &parameter : module.functions[i].parameters)
      if (parameter.defaultValue.get())
        expression(*parameter.defaultValue);
    if (!module.functions[i].body.get())
      continue;
    auto bodyResult = current->result;
    if (module.functions[i].asyncDefaultFutureInferred) {
      std::vector<RegionId> eligible;
      for (std::size_t p = 0; p < current->parameters.size(); ++p)
        if (functions[i].locals[p].mode == ParameterMode::Read ||
            functions[i].locals[p].mode == ParameterMode::Mut ||
            types.containsViews(current->parameters[p]))
          eligible.push_back(types.isView(current->parameters[p])
                                 ? types.view(current->parameters[p]).region
                                 : current->backing[p]);
      auto fallback =
          eligible.size() == 1 ? eligible.front() : RegionId::Unspecified;
      bodyResult = inferredAsyncBodyResult(i, current->context, fallback);
    }
    expectType(*module.functions[i].body, bodyResult);
    auto result = expression(*module.functions[i].body);
    if (module.functions[i].asyncDefaultFutureInferred &&
        types.isProduct(result) && types.isProduct(bodyResult) &&
        types.product(result).genericOrigin != Type::Unknown &&
        types.product(result).genericOrigin ==
            types.product(bodyResult).genericOrigin) {
      // The coroutine closure is the body just analysed, so its environment
      // is what the declared default future names; only its other arguments
      // carry the declared relationships.
      auto record = types.product(bodyResult);
      const auto &actual = types.product(result).genericArguments;
      if (actual.size() == record.genericArguments.size()) {
        for (std::size_t a = 0; a < actual.size(); ++a)
          if (types.isFunctionPointer(actual[a]))
            record.genericArguments[a] = actual[a];
        bodyResult = types.instantiateProduct(
            record.genericOrigin, std::move(record.genericArguments));
      }
    }
    if (facts(*module.functions[i].body).flow.normal &&
        !module.functions[i].constructor)
      require(result, bodyResult, module.functions[i].body->span);
  }
  for (const auto &[node, facts] : nodes)
    if (!facts.deferredInterfaceBounds.empty() &&
        !facts.deferredInterfaceBoundsChecked)
      diagnostics.error("internal", node->span,
                        "deferred interface bound was not region-checked");
  for (const auto &contract : contracts) {
    if (contract.implementation >= module.functions.size() ||
        contract.declaration >= module.functions.size()) {
      diagnostics.error("internal", contract.span,
                        "region contract references a missing declaration");
      continue;
    }
    current = &signatureFor(contract.implementation);
    currentFunction = contract.implementation;
    currentFacts = &functions[contract.implementation];
    auto actual = types.callable(signatureType(contract.implementation));
    auto expected = types.callable(signatureType(contract.declaration));
    auto fixedOwnerRegions = [&](std::size_t index, CallableType &descriptor) {
      const auto &syntax = module.functions[index];
      const auto receiverRegions =
          descriptor.parameters.empty()
              ? std::vector<RegionId>{}
              : contained(descriptor.parameters[0].type);
      for (std::size_t parameter = 0;
           parameter < syntax.implicitGenericParameters &&
           parameter < syntax.genericParameters.size();
           ++parameter)
        if (syntax.genericParameters[parameter].kind ==
            GenericParameterKind::Region) {
          const auto &generic = syntax.genericParameters[parameter];
          auto region = signatureFor(index).context.names.find(
              lexicalName(generic.name, generic.context));
          if (region != signatureFor(index).context.names.end()) {
            // A backing-only owner region still quantifies the method's borrow.
            if (syntax.implementation >= 0 && !syntax.parameters.empty() &&
                syntax.parameters[0].name == "self" &&
                !descriptor.parameterRegions.empty() &&
                descriptor.parameterRegions[0] == region->second &&
                std::find(receiverRegions.begin(), receiverRegions.end(),
                          region->second) == receiverRegions.end())
              continue;
            std::erase(descriptor.regionParameters, region->second);
          }
        }
    };
    fixedOwnerRegions(contract.implementation, actual);
    fixedOwnerRegions(contract.declaration, expected);
    auto bindings = contract.bindings;
    const auto &implementation = module.functions[contract.implementation];
    if (implementation.implementation >= 0 &&
        !functions[contract.declaration].genericParameters.empty()) {
      const auto &target =
          module.implementations[implementation.implementation].target;
      for (auto &binding : bindings)
        if (binding.parameter ==
            functions[contract.declaration].genericParameters[0])
          binding.argument = decorate(binding.argument, target,
                                      current->context, contract.span);
    }
    if (!module.functions[contract.implementation].parameters.empty() &&
        module.functions[contract.implementation].parameters[0].name ==
            "self" &&
        !module.functions[contract.declaration].parameters.empty() &&
        module.functions[contract.declaration].parameters[0].name == "self" &&
        !functions[contract.declaration].genericParameters.empty()) {
      // `Self` is the receiver's region-decorated type; for a pinned
      // receiver, the payload of its pinned view.
      auto self = actual.parameters[0].type;
      if (module.functions[contract.declaration]
                  .parameters[0]
                  .annotation.form == TypeForm::Pinned &&
          types.isProduct(self) &&
          types.product(self).kind == AggregateKind::Pin)
        self = types.isView(types.product(self).fields[0].type)
                   ? types.view(types.product(self).fields[0].type).payload
                   : Type::Unknown;
      if (self != Type::Unknown) {
        for (auto &binding : bindings)
          if (binding.parameter ==
              functions[contract.declaration].genericParameters[0])
            binding.argument = self;
        // `Self` carries the receiver's elided regions, which the method
        // quantifies; the declaration must quantify them too.
        for (auto region : contained(self))
          if (std::find(actual.regionParameters.begin(),
                        actual.regionParameters.end(),
                        region) != actual.regionParameters.end() &&
              std::find(expected.regionParameters.begin(),
                        expected.regionParameters.end(),
                        region) == expected.regionParameters.end())
            expected.regionParameters.push_back(region);
      }
    }
    auto providedType = types.callableType(std::move(actual));
    auto requiredType = types.callableType(std::move(expected));
    if (implementation.implementation >= 0) {
      const auto &syntax =
          module.implementations[implementation.implementation];
      std::vector<RegionId> arguments;
      for (const auto &argument : syntax.interface.arguments)
        if (!argument.region.empty())
          arguments.push_back(
              source(argument.region, current->context, contract.span));
      std::vector<std::pair<RegionId, RegionId>> regions;
      const auto &declaration = module.functions[contract.declaration];
      std::size_t argument = 0;
      for (std::size_t parameter = 0;
           parameter < declaration.implicitGenericParameters &&
           parameter < declaration.genericParameters.size();
           ++parameter)
        if (declaration.genericParameters[parameter].kind ==
                GenericParameterKind::Region &&
            argument < arguments.size()) {
          const auto &generic = declaration.genericParameters[parameter];
          regions.emplace_back(
              signatureFor(contract.declaration)
                  .context.names.at(lexicalName(generic.name, generic.context)),
              arguments[argument++]);
        }
      requiredType = replace(requiredType, regions);
      std::size_t typeArgument = 1;
      for (const auto &supplied : syntax.interface.arguments) {
        if (!supplied.region.empty())
          continue;
        if (supplied.type &&
            typeArgument <
                functions[contract.declaration].genericParameters.size())
          for (auto &binding : bindings)
            if (binding.parameter ==
                functions[contract.declaration].genericParameters[typeArgument])
              binding.argument = decorate(binding.argument, *supplied.type,
                                          current->context, supplied.span);
        ++typeArgument;
      }
      const auto *rule = implementationRules[implementation.implementation];
      if (rule && types.isErased(rule->interfaceType) &&
          typeArgument - 1 <
              types.erased(rule->interfaceType).arguments.size() &&
          !functions[contract.declaration].genericParameters.empty()) {
        const auto &definition =
            interfaceData
                .definitions[types.erased(rule->interfaceType).declaration];
        auto context = current->context;
        for (const auto &binding : bindings)
          if (binding.parameter ==
              functions[contract.declaration].genericParameters[0])
            context.arguments[definition.self] = binding.argument;
        auto scoped = decorate(rule->interfaceType, syntax.interface, context,
                               contract.span);
        std::vector<RegionBinding> interfaceRegions;
        const auto declaredRegions = types.erased(scoped).regionArguments;
        for (std::size_t r = 0;
             r < declaredRegions.size() && r < arguments.size(); ++r)
          interfaceRegions.push_back({declaredRegions[r], arguments[r]});
        scoped = types.substituteRegions(scoped, interfaceRegions);
        const auto defaultArguments = types.erased(scoped).arguments;
        for (std::size_t p = typeArgument - 1;
             p < defaultArguments.size() &&
             p + 1 < functions[contract.declaration].genericParameters.size();
             ++p)
          for (auto &binding : bindings)
            if (binding.parameter ==
                functions[contract.declaration].genericParameters[p + 1])
              binding.argument = defaultArguments[p];
      }
    }
    require(normalize(providedType, {}, contract.implementation, contract.span,
                      current->context.environment),
            normalize(requiredType, bindings, contract.implementation,
                      contract.span, current->context.environment),
            contract.span, true);
  }
}
} // namespace
namespace {
bool hasProjection(const TypeSyntax &syntax) {
  if (syntax.form == TypeForm::Projection ||
      syntax.name.find("::") != std::string::npos)
    return true;
  if (syntax.nested && hasProjection(*syntax.nested))
    return true;
  for (const auto &element : syntax.elements)
    if (hasProjection(element))
      return true;
  for (const auto &argument : syntax.arguments)
    if (argument.type && hasProjection(*argument.type))
      return true;
  if (syntax.callable) {
    if (hasProjection(syntax.callable->result) ||
        hasProjection(syntax.callable->error))
      return true;
    for (const auto &parameter : syntax.callable->parameters)
      if (hasProjection(parameter.annotation))
        return true;
  }
  return false;
}
} // namespace
void Checker::resolveRegionProjections() {
  auto *saved = current;
  auto *environment = genericEnvironment;
  for (auto &function : module.functions.local()) {
    if (imported(function.span))
      continue;
    current = &function;
    genericBindings(function);
    if (hasProjection(function.annotation) &&
        !checked.types->isOpaque(
            inference.value(functionVariables.at(&function)))) {
      auto result =
          annotation(function.annotation, function.span, function.owner);
      inference.set(functionVariables.at(&function), result);
      facts(function).diverges = result == Type::Never;
    }
    if (hasProjection(function.error))
      facts(function).error =
          annotation(function.error, function.span, function.owner);
  }
  current = saved;
  genericEnvironment = environment;
}
void Checker::checkRegions() {
  if (!annotationRegionScopes.empty()) {
    error("internal", {},
          "annotation region scope escaped declaration checking");
    return;
  }
  checkingInterfaces = *checked.interfaceData;
  if (checked.importedDeclarations) {
    const auto &imports = *checked.importedDeclarations;
    auto finalized = imports.database;
    auto append = [](auto &target, const auto &current, std::size_t prefix) {
      for (std::size_t i = prefix; i < current.size(); ++i)
        target.push_back(current[i]);
    };
    const auto &current = *checked.interfaceData;
    for (std::size_t i = 0; i < finalized.implementations.size(); ++i)
      if (current.implementations.isMaterialized(i) &&
          finalized.implementationDeclaration(i) !=
              current.implementationDeclaration(i))
        finalized.implementations[i].declaration =
            current.implementationDeclaration(i);
    append(finalized.definitions, current.definitions,
           imports.checkingDatabase.definitions.size());
    append(finalized.implementations, current.implementations,
           imports.checkingDatabase.implementations.size());
    append(finalized.projections, current.projections,
           imports.checkingDatabase.projections.size());
    finalized.unpinImplementations.insertLocal(current.unpinImplementations);
    finalized.structuralDeclarations.insertLocal(
        current.structuralDeclarations);
    finalized.argumentsReady = current.argumentsReady;
    const bool receiverIndexChanged =
        finalized.importedDefinitions != current.importedDefinitions ||
        finalized.importedImplementations != current.importedImplementations;
    *checked.interfaceData = std::move(finalized);
    if (receiverIndexChanged) {
      receiverImplementationCandidates.clear();
      receiverInterfaceChildren.clear();
      indexedReceiverImplementations = 0;
      indexedReceiverDefinitions = 0;
      receiverInterfacesReady = false;
    }
  }
  std::vector<std::pair<Type, const Module::Product *>> products;
  std::map<std::size_t, RegionSeed> seeds;
  auto *saved = current;
  auto *savedEnvironment = genericEnvironment;
  for (std::size_t index = 0; index < module.functions.size(); ++index) {
    if (module.functions.native(index) ||
        imported(module.functions.header(index).span)) {
      if (!module.functions.isMaterialized(index))
        continue;
      const auto &function = module.functions[index];
      if (auto found = functionRegionScopes.find(&function);
          found != functionRegionScopes.end()) {
        const auto &scope = found->second;
        seeds.emplace(index, RegionSeed{scope.scope, scope.environment,
                                        scope.names, scope.parameters});
      }
      continue;
    }
    const auto &function = module.functions[index];
    current = &function;
    genericBindings(function);
    const auto &scope = functionRegions(function);
    seeds.emplace(index, RegionSeed{scope.scope, scope.environment, scope.names,
                                    scope.parameters});
    annotationRegionScopes.push_back(scope);
    for (const auto &parameter : function.parameters)
      if (!imported(function.span) && hasProjection(parameter.annotation))
        semanticRegionAnnotations[&parameter.annotation] =
            annotation(parameter.annotation, parameter.span, function.owner);
    annotationRegionScopes.pop_back();
  }
  current = saved;
  genericEnvironment = savedEnvironment;
  if (!diagnostics.empty())
    return;
  for (const auto &product : module.products.localHeaders())
    products.emplace_back(
        typeNames.at(definitionName(product.span, product.name)), &product);
  const auto &database = std::as_const(*checked.interfaceData);
  std::vector<std::size_t> implementationRules(module.implementations.size(),
                                               database.implementations.size());
  for (std::size_t rule = 0; rule < database.implementations.size(); ++rule) {
    if (database.importedImplementation(rule))
      continue;
    auto declaration = database.implementationDeclaration(rule);
    if (declaration < implementationRules.size() &&
        implementationRules[declaration] == database.implementations.size())
      implementationRules[declaration] = rule;
  }
  RegionPass(
      module, checked.functions, checked.nodes, checked.patterns,
      checked.iterations, checked.closureBodies, *checked.types, diagnostics,
      *checked.interfaceData, std::move(products), regionContracts,
      semanticRegionAnnotations, genericNames, std::move(seeds),
      checked.importedDeclarations.get(),
      [&](Type signature, bool callableSignature,
          std::span<const TypeBinding> bindings, std::size_t implementation,
          Span span, const RegionEnvironment &environment,
          const std::function<Type(Type, Span)> &callableContract,
          const std::function<Type(Type, const TypeSyntax &, Span)>
              &decorateBound) {
        auto *saved = current;
        auto *savedEnvironment = genericEnvironment;
        current = &module.functions[implementation];
        genericBindings(*current);
        const auto annotationDepth = annotationRegionScopes.size();
        annotationRegionScopes.push_back(functionRegions(*current));
        struct AnnotationScope {
          std::vector<AnnotationRegions> &scopes;
          std::size_t depth;
          ~AnnotationScope() { scopes.resize(depth); }
        } annotationScope{annotationRegionScopes, annotationDepth};
        std::vector<TypeBinding> substitutions(bindings.begin(),
                                               bindings.end());
        // The implementation's own requirements keep their declared regions;
        // they precede the region-erased method bounds so associated
        // projections such as `Item = read T from r` normalize with `r`.
        std::vector<interfaces::Obligation> assumptions;
        if (current->implementation >= 0) {
          const auto index = static_cast<std::size_t>(current->implementation);
          const auto &syntax = module.implementations[index];
          const auto &database = std::as_const(*checked.interfaceData);
          auto rule = implementationRules.at(index);
          if (rule == database.implementations.size()) {
            error("internal", span, "missing implementation region context");
            current = saved;
            genericEnvironment = savedEnvironment;
            return Type::Unknown;
          }
          const auto &compiled = database.implementations[rule];
          const auto &names = functionRegions(*current).names;
          std::vector<RegionBinding> ownerRegions;
          std::size_t ordinal = 0;
          for (const auto &parameter : syntax.genericParameters)
            if (parameter.kind == GenericParameterKind::Region &&
                ordinal < compiled.regions.size()) {
              if (auto found =
                      names.find(nameKey(parameter.name, parameter.context));
                  found != names.end())
                ownerRegions.push_back(
                    {compiled.regions[ordinal], found->second});
              ++ordinal;
            }
          for (auto &binding : substitutions)
            binding.argument = checked.types->substituteRegions(
                binding.argument, ownerRegions);
          // The rule was elaborated in the implementation's own generic
          // environment; rebind its parameters to this method's identities.
          std::vector<TypeBinding> ownerTypes;
          for (auto parameter : compiled.parameters)
            if (auto key = genericNames.find(parameter);
                key != genericNames.end())
              if (auto found = genericEnvironment->names.find(key->second);
                  found != genericEnvironment->names.end() &&
                  found->second != parameter)
                ownerTypes.push_back({parameter, found->second});
          for (auto requirement : compiled.requirements) {
            requirement.subject = checked.types->substituteRegions(
                checked.types->substitute(requirement.subject, ownerTypes),
                ownerRegions);
            if (requirement.interfaceType != Type::Unknown)
              requirement.interfaceType = checked.types->substituteRegions(
                  checked.types->substitute(requirement.interfaceType,
                                            ownerTypes),
                  ownerRegions);
            assumptions.push_back(requirement);
          }
        }
        for (auto &assumption : interfaceAssumptions(nullptr, decorateBound))
          assumptions.push_back(assumption);
        signature = checked.types->substitute(signature, substitutions);
        std::optional<CallableType> descriptor;
        if (callableSignature)
          descriptor = checked.types->callable(signature);
        auto regions = environment;
        if (descriptor)
          regions.assumptions.insert(regions.assumptions.end(),
                                     descriptor->regionRequirements.begin(),
                                     descriptor->regionRequirements.end());
        interfaces::Solver solver(*checked.types, *checked.interfaceData,
                                  diagnostics, std::move(assumptions),
                                  std::move(regions));
        solver.setCallableProof([&](Type parameter, Type actual,
                                    const std::vector<TypeBinding> &arguments,
                                    std::span<const RegionBinding> bindings,
                                    Span location) {
          auto expected = checked.types->substituteRegions(
              checked.types->substitute(callableContract(parameter, location),
                                        arguments),
              bindings);
          expected = solver.normalize(expected, {}, location);
          actual = solver.normalize(callableContract(actual, location), {},
                                    location);
          // Erased ABI/capability compatibility does not replace region proof.
          if (!checked.types->satisfiesCallable(
                  checked.types->eraseRegions(actual),
                  checked.types->eraseRegions(expected)))
            return false;
          RegionSolver regions(checked.types->regions());
          RegionTypeSolver contracts(*checked.types, regions);
          return contracts.coerce(actual, expected, environment) ==
                 RegionAnswer::Proven;
        });
        Type normalized;
        if (descriptor) {
          for (auto &parameter : descriptor->parameters)
            parameter.type = solver.normalize(parameter.type, {}, span);
          descriptor->result = solver.normalize(descriptor->result, {}, span);
          descriptor->error = solver.normalize(descriptor->error, {}, span);
          descriptor->abiResult =
              solver.normalize(descriptor->abiResult, {}, span);
          normalized = checked.types->callableType(std::move(*descriptor));
        } else
          normalized = solver.normalize(signature, {}, span);
        current = saved;
        genericEnvironment = savedEnvironment;
        return normalized;
      },
      [&](Type actual, Type target, std::size_t function, Span span,
          const RegionEnvironment &environment) {
        // A generic source is erased under the enclosing function's bounds.
        std::vector<interfaces::Obligation> assumptions;
        const auto &context = checked.function(function);
        for (auto [type, bound] : context.interfaceBounds)
          assumptions.push_back({type, bound});
        for (const auto &[type, declared] : context.interfaceBounds)
          if (type == actual)
            for (auto bound :
                 interfaces::hierarchy(*checked.types, *checked.interfaceData,
                                       actual, declared, span, diagnostics))
              if (checked.types->eraseRegions(bound) ==
                  checked.types->eraseRegions(target))
                return bound;
        interfaces::Solver solver(*checked.types, *checked.interfaceData,
                                  diagnostics, std::move(assumptions),
                                  environment);
        solver.setEqualities(context.genericEqualities);
        if (checked.types->isErased(actual))
          for (auto bound :
               interfaces::hierarchy(*checked.types, *checked.interfaceData,
                                     actual, actual, span, diagnostics))
            if (checked.types->eraseRegions(bound) ==
                checked.types->eraseRegions(target))
              return bound;
        if (auto bound = solver.implementedInterface(actual, target, span))
          return *bound;
        error("region", span,
              "erased receiver does not satisfy its declared region contract");
        return target;
      },
      [&](Type subject, interfaces::Property property, std::size_t function,
          Span span, const RegionEnvironment &regions) {
        auto *saved = current;
        auto *savedEnvironment = genericEnvironment;
        current = &module.functions.at(function);
        genericBindings(*current);
        annotationRegionScopes.push_back(functionRegions(*current));
        auto assumptions = interfaceAssumptions();
        annotationRegionScopes.pop_back();
        current = saved;
        genericEnvironment = savedEnvironment;
        const auto &context = checked.function(function);
        interfaces::Solver solver(*checked.types, *checked.interfaceData,
                                  diagnostics, std::move(assumptions), regions);
        solver.setEqualities(context.genericEqualities);
        return solver.prove({subject, Type::Unknown, property}, span, false);
      })
      .run();
}
} // namespace mettle
