#include "semantics/checker.h"
#include "support/path.h"
#include "syntax/lexer.h"
#include "types/layout.h"

namespace nylon {
std::optional<std::string> Checker::staticInterfaceCall(Node &n,
                                                        bool reachable) {
  const auto &spelling = n.children[0]->text;
  auto separator = spelling.rfind("::");
  if (separator == std::string::npos)
    return std::nullopt;
  auto ownerSpelling = spelling.substr(0, separator);
  auto member = spelling.substr(separator + 2);
  Type self = builtinType(ownerSpelling);
  if (self == Type::Unknown) {
    auto found =
        typeNames.find(typeName(ownerSpelling, n.span, current->owner));
    TypeSyntax owner;
    owner.name = ownerSpelling;
    owner.arguments = n.children[0]->ownerGenericArguments;
    if (found == typeNames.end()) {
      if (owner.arguments.empty() &&
          !ownerSpelling.starts_with("core::sync::atomic::Atomic"))
        return std::nullopt;
      auto native = machineAnnotation(owner, n.span, current->owner);
      if (!native)
        return std::nullopt;
      self = *native;
    } else
      self = found->second;
    // A generic owner written with arguments (`Wrapping<i16>.default()`) is
    // the instance those arguments name.
    if (found != typeNames.end() && !owner.arguments.empty())
      self = annotation(owner, n.span, current->owner);
    if (self == Type::Unknown)
      return std::nullopt;
  }
  // Static intrinsics of the numeric types keep their machine meaning.
  if (isNumeric(self) &&
      (member.starts_with("from_") || member == "MIN" || member == "MAX"))
    return std::nullopt;
  std::optional<std::size_t> inherent;
  std::vector<Type> implementationArguments;
  interfaces::Solver inherentSolver(*checked.types, *checked.interfaceData,
                                    diagnostics, interfaceAssumptions(),
                                    regionEnvironment());
  const auto &database = std::as_const(*checked.interfaceData);
  const auto &inherentCandidates = receiverCandidates(member, false).inherent;
  for (auto index : inherentCandidates) {
    const auto &implementation = database.implementations[index];
    if (implementation.interfaceType != Type::Unknown)
      continue;
    auto method = implementation.inherent.find(member);
    if (method == implementation.inherent.end() ||
        module.functions[method->second.function].receiver != "static")
      continue;
    auto bindings = inherentSolver.applicable(implementation, self, n.span);
    if (!bindings)
      continue;
    if (inherent) {
      error("type", n.span, "ambiguous inherent associated function");
      return std::nullopt;
    }
    inherent = static_cast<std::size_t>(method->second.function);
    for (auto parameter : method->second.arguments)
      implementationArguments.push_back(
          inherentSolver.normalize(parameter, *bindings, n.span));
  }
  if (inherent) {
    facts(n).interfaceSelf = self;
    facts(n).implementationArguments = std::move(implementationArguments);
    return checked.function(*inherent).canonicalName;
  }
  // Arguments are checked once here; the call reuses their results.
  std::vector<Type> arguments;
  for (std::size_t i = 1; i < n.children.size(); ++i) {
    if (!n.children[i]->name.empty())
      return std::nullopt;
    auto variable = node(*n.children[i], reachable);
    reusedNodes.insert(n.children[i].get());
    arguments.push_back(inference.value(variable));
  }
  struct Candidate {
    Type bound;
    std::size_t method;
  };
  std::vector<Candidate> candidates;
  std::optional<interfaces::Solver> interfaceSolver;
  const auto &definitions = database.definitions;
  for (std::size_t d = 0; d < definitions.size(); ++d) {
    if (!database.definitionHasMethod(d, member))
      continue;
    const auto &definition = definitions[d];
    for (std::size_t m = 0; m < definition.methods.size(); ++m) {
      const auto &method = definition.methods[m];
      if (method.name != member || method.function < 0 ||
          module.functions[method.function].receiver != "static")
        continue;
      ErasedType descriptor{definition.name, static_cast<std::uint32_t>(d)};
      // An interface parameter is known when it is exactly the declared type
      // of the method's first parameter (From<T>.from(take value: T)).
      if (definition.parameters.size() == 1) {
        const auto &declared = module.functions[method.function].parameters;
        if (declared.empty() || arguments.empty() ||
            !declared[0].annotation.arguments.empty() ||
            declared[0].annotation.name !=
                checked.types->name(definition.parameters[0]))
          continue;
        auto argument = arguments[0];
        if (declared[0].mode != "read" && declared[0].mode != "mut")
          while (checked.types->isView(argument))
            argument = checked.types->view(argument).payload;
        descriptor.arguments.push_back(argument);
      } else if (!definition.parameters.empty())
        continue;
      auto bound = checked.types->erasedType(std::move(descriptor));
      if (!interfaceSolver)
        interfaceSolver.emplace(*checked.types, *checked.interfaceData,
                                diagnostics, interfaceAssumptions(),
                                regionEnvironment());
      if (interfaceSolver->prove({self, bound}, n.span, false))
        candidates.push_back({bound, m});
    }
  }
  if (candidates.size() != 1)
    return std::nullopt;
  const auto &chosen = candidates.front();
  const auto &definition =
      definitions[checked.types->erased(chosen.bound).declaration];
  facts(n).interfaceSelf = self;
  facts(n).interfaceType = chosen.bound;
  facts(n).interfaceMethod = static_cast<int>(chosen.method);
  return checked.function(definition.methods[chosen.method].function)
      .canonicalName;
}
bool Checker::formatMessage(Type type) const {
  return checked.types->isProduct(type) &&
         checked.types->product(type).name == "core::fmt::Message";
}
// Recipes may reach only `format` parameters: an f-string, a forwarded
// `format` parameter, or any other expression, which becomes the single hole
// of a recipe (a Text or String argument, say). Nothing else can hold one.
bool Checker::formatArguments(Node &n, const Function &callee,
                              std::size_t offset) {
  if (facts(callee).canonicalName == "core::panic::panic_fmt" &&
      n.children.size() > 1 && n.children[1].owns()) {
    const auto *literal = n.children[1].get();
    while ((literal->kind == Kind::Group || literal->kind == Kind::Block) &&
           literal->children.size() == 1 &&
           (literal->kind != Kind::Block || !literal->children[0]->semicolon))
      literal = literal->children[0].get();
    if (literal->kind == Kind::Text) {
      auto text = textLiteral(literal->text, diagnostics, literal->span);
      if (!text)
        return false;
      std::vector<std::unique_ptr<Node>> pieces, holes;
      std::string piece;
      auto finishPiece = [&] {
        auto node = std::make_unique<Node>();
        node->kind = Kind::Text;
        node->span = literal->span;
        node->text = quoteText(piece);
        pieces.push_back(std::move(node));
        piece.clear();
      };
      for (std::size_t at = 0; at < text->size(); ++at) {
        auto c = (*text)[at];
        if (c != '{' && c != '}') {
          piece += c;
          continue;
        }
        if (at + 1 < text->size() && (*text)[at + 1] == c) {
          piece += c;
          ++at;
          continue;
        }
        if (c == '{' && at + 1 < text->size() && (*text)[at + 1] == '}') {
          if (pieces.size() == n.children.size() - 2) {
            error("type", literal->span,
                  "formatted panic has more placeholders than arguments");
            return false;
          }
          finishPiece();
          ++at;
          continue;
        }
        if (c == '{' && text->find('}', at + 1) != std::string::npos)
          error("type", literal->span,
                "formatted panic supports only sequential '{}' placeholders");
        else
          error("type", literal->span,
                "unbalanced brace in formatted panic message");
        return false;
      }
      finishPiece();
      auto count = pieces.size() - 1;
      auto arguments = n.children.size() - 2;
      if (count != arguments) {
        error("type", literal->span,
              count > arguments
                  ? "formatted panic has more placeholders than arguments"
                  : "formatted panic has more arguments than placeholders");
        return false;
      }
      for (std::size_t i = 2; i < n.children.size(); ++i)
        if (!n.children[i].owns() || !n.children[i]->name.empty()) {
          error("type", literal->span,
                "formatted panic arguments must be positional");
          return false;
        }
      const auto span = n.children[1]->span;
      auto name = std::move(n.children[1]->name);
      auto nameContext = std::move(n.children[1]->fieldContext);
      auto nameSpan = n.children[1]->fieldSpan;
      for (std::size_t i = 2; i < n.children.size(); ++i)
        holes.push_back(n.children[i].release());
      auto recipe = formatRecipe(span, std::move(holes), std::move(pieces));
      recipe->name = std::move(name);
      recipe->fieldContext = std::move(nameContext);
      recipe->fieldSpan = nameSpan;
      for (auto *discarded = n.children[1].get(); discarded != literal;
           discarded = discarded->children[0].get())
        checked.nodes.erase(discarded);
      checked.nodes.erase(literal);
      n.children.resize(2);
      n.children[1] = NodeOwner(std::move(recipe));
    }
  }
  for (std::size_t i = 1; i < n.children.size(); ++i) {
    auto &argument = *n.children[i];
    std::size_t target = i - 1 + offset;
    if (!argument.name.empty())
      for (std::size_t j = 0; j < callee.parameters.size(); ++j)
        if (callee.parameters[j].name == argument.name)
          target = j;
    if (target >= callee.parameters.size() || !callee.parameters[target].format)
      continue;
    // Macro expansion may wrap a recipe in a group or a value-yielding block.
    auto *wrapped = &n.children[i];
    while (
        ((*wrapped)->kind == Kind::Group || (*wrapped)->kind == Kind::Block) &&
        (*wrapped)->children.size() == 1 &&
        ((*wrapped)->kind != Kind::Block ||
         !(*wrapped)->children[0]->semicolon))
      wrapped = &(*wrapped)->children[0];
    bool forwarded = false;
    if ((*wrapped)->kind == Kind::Name)
      for (auto scope = scopes.rbegin(); scope != scopes.rend(); ++scope)
        if (auto found =
                scope->find(nameKey((*wrapped)->text, (*wrapped)->context));
            found != scope->end()) {
          forwarded = formatVariables.contains(found->second.variable);
          break;
        }
    if (wrapped != &n.children[i] &&
        ((*wrapped)->label == formatRecipeLabel || forwarded)) {
      for (auto *discarded = &n.children[i]; discarded != wrapped;
           discarded = &(*discarded)->children[0])
        checked.nodes.erase(discarded->get());
      auto name = std::move(argument.name);
      auto nameContext = std::move(argument.fieldContext);
      auto nameSpan = argument.fieldSpan;
      auto inner = std::move(*wrapped);
      inner->name = std::move(name);
      inner->fieldContext = std::move(nameContext);
      inner->fieldSpan = nameSpan;
      n.children[i] = std::move(inner);
    }
    if (n.children[i]->label == formatRecipeLabel) {
      permittedRecipes.insert(n.children[i].get());
      continue;
    }
    if (forwarded) {
      permittedRecipes.insert(n.children[i].get());
      continue;
    }
    if (!n.children[i].owns())
      continue;
    const auto span = argument.span;
    auto label = std::move(argument.name);
    auto labelContext = std::move(argument.fieldContext);
    auto labelSpan = argument.fieldSpan;
    argument.name.clear();
    argument.fieldSpan = {};
    std::vector<std::unique_ptr<Node>> holes, pieces;
    for (int piece = 0; piece < 2; ++piece) {
      auto empty = std::make_unique<Node>();
      empty->kind = Kind::Text;
      empty->span = {span.begin, span.begin, span.source};
      empty->text = "\"\"";
      pieces.push_back(std::move(empty));
    }
    holes.push_back(n.children[i].release());
    auto recipe = formatRecipe(span, std::move(holes), std::move(pieces));
    recipe->name = std::move(label);
    recipe->fieldContext = std::move(labelContext);
    recipe->fieldSpan = labelSpan;
    permittedRecipes.insert(recipe.get());
    n.children[i] = NodeOwner(std::move(recipe));
  }
  return true;
}
int Checker::call(Node &n, bool reachable) {
  if (n.label == formatRecipeLabel && !permittedRecipes.contains(&n)) {
    error("type", n.span,
          "an f-string can only be passed to a 'format' parameter");
    return inference.fresh();
  }
  bool localCallee = false;
  for (const auto &scope : scopes)
    localCallee |=
        n.children[0]->kind == Kind::Name &&
        n.children[0]->annotation.form != TypeForm::Projection &&
        scope.contains(nameKey(n.children[0]->text, n.children[0]->context));
  if (n.children[0]->kind == Kind::Name &&
      n.children[0]->annotation.form != TypeForm::Projection &&
      staticName(n.children[0]->text, n.children[0]->span,
                 n.children[0]->context))
    localCallee = true;
  if (localCallee ||
      (n.children[0]->kind != Kind::Name && n.children[0]->kind != Kind::Field))
    return indirectCall(n, reachable);
  int result = inference.fresh();
  std::string name;
  std::size_t offset = 0;
  bool directDestructor = false;
  if (n.children[0]->kind == Kind::Field) {
    auto &member = *n.children[0];
    if (member.children[0]->kind == Kind::Name)
      permittedRecipes.insert(member.children[0].get());
    auto receiverErrors = diagnostics.items.size();
    auto receiver = node(*member.children[0], reachable);
    facts(member).effect = facts(*member.children[0]).effect;
    if (member.flag) {
      auto components =
          inference.components(receiver, AggregateKind::Optional, n.span);
      facts(n).optional = true;
      if (!components.empty())
        receiver = components[0];
    }
    fields(false);
    auto type = inference.value(receiver);
    auto before = diagnostics.items.size();
    auto selected = receiverMethod(type, n, reachable);
    if (selected) {
      name = checked.function(*selected).canonicalName;
      facts(n).method = true;
      offset = 1;
      directDestructor = module.functions[*selected].destructor;
    } else {
      if (diagnostics.items.size() != before)
        return result;
      if (auto primitive = machineCall(n, reachable, receiver))
        return *primitive;
      while (checked.types->isView(type)) {
        type = checked.types->view(type).payload;
        ++facts(n).dereferences;
      }
      if (!checked.types->isProduct(type)) {
        // A receiver that already failed to check is not reported again.
        if (diagnostics.items.size() == receiverErrors)
          error("type", n.span, "unresolved method for this receiver type");
        return result;
      }
      const auto &product = checked.types->product(type);
      auto inherent =
          (product.genericOrigin == Type::Unknown
               ? product.name
               : checked.types->product(product.genericOrigin).name) +
          "." + member.text;
      for (std::size_t field = 0;
           !names.contains(inherent) && field < product.fields.size(); ++field)
        if (product.fields[field].name == member.text) {
          auto callable = product.fields[field].type;
          while (checked.types->isView(callable))
            callable = checked.types->view(callable).payload;
          if (!checked.types->isCallable(callable))
            continue;
          visibleField(type, field, n.span, member.context);
          facts(member).field = static_cast<int>(field);
          facts(member).dereferences = facts(n).dereferences;
          facts(n).dereferences = 0;
          auto variable = inference.fresh(product.fields[field].type);
          nodeVariables[&member] = variable;
          auto result = indirectCall(n, reachable, variable);
          return facts(n).optional
                     ? inference.composite(AggregateKind::Optional, {result})
                     : result;
        }
      name = (product.genericOrigin == Type::Unknown
                  ? product.name
                  : checked.types->product(product.genericOrigin).name) +
             "." + member.text;
      directDestructor =
          member.text == "drop" && checked.types->product(type).hasDestructor;
      facts(n).method = true;
      offset = 1;
    }
  } else if (n.children[0]->kind == Kind::Name) {
    const auto &qualified = n.children[0]->annotation;
    if (qualified.form == TypeForm::Projection &&
        qualified.elements.size() == 2) {
      auto self = annotation(qualified.elements[0], n.span, current->owner);
      auto interface =
          interfaceBound(qualified.elements[1], n.span, current->owner, self);
      std::vector<RegionId> staticRegions;
      if (!interfaceObligation(self, interface, n.span, &staticRegions))
        return result;
      facts(n).selectionNeedsRegionProof = !staticRegions.empty();
      const auto &definition =
          checked.interfaceData
              ->definitions[checked.types->erased(interface).declaration];
      auto method = std::find_if(
          definition.methods.begin(), definition.methods.end(),
          [&](const auto &method) { return method.name == qualified.name; });
      if (method == definition.methods.end()) {
        error("name", n.span, "interface has no such associated function");
        return result;
      }
      facts(n).interfaceSelf = self;
      facts(n).interfaceType = interface;
      facts(n).interfaceMethod =
          static_cast<int>(method - definition.methods.begin());
      name = checked.function(method->function).canonicalName;
    } else
      name = callableName(n.children[0]->text, current->owner, n.span,
                          n.children[0]->context);
    const auto &spelling = n.children[0]->text;
    auto separator = spelling.rfind("::");
    if (separator != std::string::npos &&
        spelling.substr(separator + 2) == "drop") {
      auto owner =
          typeName(spelling.substr(0, separator), n.span, current->owner);
      auto type = typeNames.find(owner);
      directDestructor = type != typeNames.end() &&
                         checked.types->isProduct(type->second) &&
                         checked.types->product(type->second).hasDestructor;
    }
  } else {
    error("feature", n.span, "indirect calls are not implemented yet");
    return result;
  }
  if (directDestructor) {
    error("ownership", n.span, "cannot invoke a destructor directly");
    return result;
  }
  bool shadowed = false;
  for (const auto &scope : scopes)
    shadowed |=
        n.children[0]->kind == Kind::Name &&
        n.children[0]->annotation.form != TypeForm::Projection &&
        scope.contains(nameKey(n.children[0]->text, n.children[0]->context));
  if (shadowed) {
    error("type", n.span,
          "unresolved or non-callable function '" +
              displayPath(n.children[0]->text) + "'");
    return result;
  }
  if (n.children[0]->kind == Kind::Name)
    if (auto generic = genericConstruction(n, reachable, name))
      return *generic;
  if (n.children[0]->kind == Kind::Name && !names.contains(name))
    if (auto variant = variantCall(n, n.children[0]->text, reachable))
      return *variant;
  struct Argument {
    std::string_view name;
    Type type;
  };
  std::vector<Argument> signature;
  auto constructed = typeNames.find(name);
  if (constructed != typeNames.end() &&
      checked.types->isSum(constructed->second)) {
    if (!names.contains(name)) {
      error("type", n.span, "enum construction requires a named variant");
      return result;
    }
    constructed = typeNames.end();
  }
  if (constructed != typeNames.end() &&
      checked.types->isProduct(constructed->second)) {
    if (checked.types->product(constructed->second).kind ==
        AggregateKind::VarArgs) {
      error("type", n.span,
            "VaList construction requires a compiler-owned variadic frame");
      return result;
    }
    auto origin = checked.types->product(constructed->second).genericOrigin;
    if (origin == Type::Unknown)
      origin = constructed->second;
    if (constructors.contains(origin)) {
      GenericEnvironment environment;
      return genericCustomConstruction(n, reachable, origin,
                                       constructed->second, environment,
                                       constructed->second != origin);
    }
  }
  if (constructed != typeNames.end() &&
      checked.types->isProduct(constructed->second)) {
    facts(n).constructor = true;
    result = inference.fresh(constructed->second);
    for (const auto &field :
         checked.types->product(constructed->second).fields) {
      signature.push_back({field.name, field.type});
    }
    if (checked.types->product(constructed->second).layout.unionType) {
      if (n.children.size() != 2 || n.children[1]->name.empty()) {
        error("type", n.span,
              "union construction requires exactly one named field");
        return result;
      }
      auto selected = std::find_if(
          signature.begin(), signature.end(),
          [&](const auto &field) { return field.name == n.children[1]->name; });
      if (selected == signature.end()) {
        error("name", n.span, "unknown union constructor field");
        return result;
      }
      facts(n).field = selected - signature.begin();
      auto field = *selected;
      signature = {field};
    }
  } else {
    admitNative(name);
    auto found = names.find(name);
    if (found == names.end() && n.children[0]->kind == Kind::Name &&
        n.children[0]->annotation.form != TypeForm::Projection)
      if (auto resolved = staticInterfaceCall(n, reachable)) {
        admitNative(*resolved);
        found = names.find(name = *resolved);
      }
    if (found == names.end()) {
      if (auto primitive = targetCall(n, reachable))
        return *primitive;
      if (auto primitive = machineCall(n, reachable))
        return *primitive;
      // Ambiguous glob imports are diagnosed where the name is used.
      Diagnostics reason;
      checked.symbols->lookup(nameModule(n.span, n.children[0]->context),
                              n.children[0]->text, resolution::Namespace::Value,
                              n.span, &reason);
      if (!reason.items.empty() &&
          reason.items.front().message.starts_with("ambiguous import")) {
        error("name", n.span, reason.items.front().message);
        return result;
      }
      error("name", n.span,
            "unresolved or inaccessible function '" +
                displayPath(n.children[0]->text) + "'" +
                (current->owner.empty() &&
                         n.children[0]->text.starts_with("Self::")
                     ? "; 'Self' is only available inside a type or extend "
                       "body"
                     : ""),
            {}, DiagnosticCode::UnresolvedFunction);
      return result;
    }
    facts(n).callee = static_cast<int>(found->second);
    if (!formatArguments(n, module.functions[found->second], offset))
      return result;
    if (const auto &declared = module.functions[found->second];
        !declared.body.get() && !declared.foreignDeclaration &&
        !declared.interfaceOwner.empty() && declared.implementation < 0 &&
        facts(n).interfaceMethod < 0) {
      error("type", n.span,
            "an interface method without a body cannot be called through the "
            "interface name; call it as a method or as 'T.(" +
                displayPath(declared.interfaceOwner) + ")." +
                declared.name.substr(declared.name.rfind('.') + 1) + "'");
      return result;
    }
    requireFeatures(facts(module.functions[found->second]).targetFeatures,
                    n.span);
    // Compiler-built format recipes call the unsafe recipe constructors.
    if (module.functions[found->second].unsafeFunction &&
        n.label != formatInternalLabel && n.label != formatRecipeLabel)
      requireUnsafe(n.span);
    if (auto generic = genericCall(n, reachable, found->second, offset))
      return *generic;
    auto runtimeArgument = [](const GenericArgument &argument) {
      return argument.region.empty();
    };
    if (std::any_of(n.children[0]->genericArguments.begin(),
                    n.children[0]->genericArguments.end(), runtimeArgument) ||
        (facts(n).interfaceSelf == Type::Unknown &&
         std::any_of(n.children[0]->ownerGenericArguments.begin(),
                     n.children[0]->ownerGenericArguments.end(),
                     runtimeArgument)))
      error("type", n.span, "function does not accept generic arguments");
    auto &function = module.functions[found->second];
    if (facts(n).method && function.receiver == "mut")
      requireMutablePlace(*n.children[0]->children[0]);
    if (facts(n).interfaceMethod < 0 &&
        !checked.symbols->accessible(function.span, accessModule(n)))
      error("name", n.span,
            "private or restricted function '" + displayPath(function.name) +
                "' is inaccessible");
    if (!function.error.empty()) {
      facts(n).effect =
          annotation(function.error, function.span, function.owner);
      if (!effectContext)
        error("effects", n.span, "throwing call requires try or capture");
    }
    if (facts(n).method && function.receiver == "static")
      error("type", n.span,
            "static associated function requires a type-qualified call");
    if (function.destructor)
      error("ownership", n.span, "cannot invoke a destructor directly");
    facts(n).receiverReservation =
        facts(n).method && function.receiver == "mut";
    result = facts(function).result == Type::Unknown
                 ? functionVariables[&function]
                 : inference.fresh(facts(function).result);
    for (const auto &parameter : function.parameters)
      signature.push_back(
          {parameter.name,
           annotation(parameter.annotation, parameter.span, function.owner)});
  }
  const auto count = n.children.size() - 1;
  bool variadic =
      !facts(n).constructor && module.functions[facts(n).callee].variadic;
  if (variadic) {
    requireUnsafe(n.span);
    while (signature.size() < count + offset)
      signature.push_back({"", Type::Unknown});
  }
  if (facts(n).constructor && count + offset != signature.size())
    error("type", n.span,
          "argument count does not match '" + displayPath(name) + "'");
  std::vector<bool> used(signature.size());
  if (offset && !used.empty())
    used[0] = true;
  bool named = false, misbound = false;
  for (std::size_t i = 0; i < count; ++i) {
    auto &argument = *n.children[i + 1];
    auto contextualTarget = i + offset;
    if (!argument.name.empty())
      for (std::size_t j = 0; j < signature.size(); ++j)
        if (signature[j].name == argument.name)
          contextualTarget = j;
    if (contextualTarget < signature.size())
      contextualize(argument, signature[contextualTarget].type);
    if (!facts(n).constructor &&
        contextualTarget <
            module.functions[facts(n).callee].parameters.size() &&
        module.functions[facts(n).callee].parameters[contextualTarget].mode ==
            "mut")
      requireMutablePlace(argument);
    auto type = node(argument, reachable);
    fields(false);
    reachable &= facts(argument).flow.normal;
    std::size_t target = i + offset;
    bool misordered = false;
    if (!argument.name.empty()) {
      named = true;
      target = signature.size();
      for (std::size_t j = 0; j < signature.size(); ++j)
        if (signature[j].name == argument.name)
          target = j;
    } else if (named) {
      misbound = misordered = true;
      error("type", argument.span,
            "positional arguments must precede named arguments");
    }
    if (target >= signature.size()) {
      misbound = true;
      error("type", argument.span, "unknown or excess argument");
      facts(n).argumentOrder.push_back(0);
      continue;
    }
    if (facts(n).constructor)
      visibleField(constructed->second,
                   checked.types->product(constructed->second).layout.unionType
                       ? facts(n).field
                       : target,
                   argument.name.empty() ? n.children[0]->span
                                         : argument.fieldSpan,
                   argument.name.empty() ? n.children[0]->context
                                         : argument.fieldContext);
    if (used[target] && !misordered) {
      misbound = true;
      error("type", argument.span, "duplicate argument");
    }
    used[target] = true;
    facts(n).argumentOrder.push_back(target);
    if (variadic &&
        target >= module.functions[facts(n).callee].parameters.size()) {
      auto actual = inference.value(type);
      if (!cCompatible(*checked.types, actual))
        error("signature", argument.span,
              "variadic argument has no C-compatible representation");
      if (!checked.types->isCopy(actual) &&
          (argument.kind == Kind::Name || argument.kind == Kind::Field))
        error("ownership", argument.span,
              "variadic non-Copy arguments require explicit take");
      continue;
    }
    auto *argumentValue = &argument;
    while (argumentValue->kind == Kind::Group)
      argumentValue = argumentValue->children[0].get();
    if (facts(n).callee >= 0 &&
        static_cast<std::size_t>(facts(n).callee) < module.functions.size() &&
        target < module.functions[facts(n).callee].parameters.size() &&
        module.functions[facts(n).callee].parameters[target].mode == "take" &&
        !(argumentValue->kind == Kind::Unary && argumentValue->text == "take"))
      diagnoseBorrowedMatchMove(argument, type);
    if (!facts(n).constructor) {
      const auto &formal = module.functions[facts(n).callee].parameters[target];
      bool borrowed = formal.mode == "read" || formal.mode == "mut" ||
                      (formal.mode.empty() &&
                       !checked.types->isCopy(signature[target].type));
      auto mode =
          formal.mode == "mut" ? ParameterMode::Mut : ParameterMode::Read;
      if (borrowed &&
          borrowCoercion(argument, type, signature[target].type, mode))
        continue;
      auto actual = inference.value(type);
      if (borrowed && checked.types->isView(actual) &&
          checked.types->view(actual).payload == signature[target].type)
        type = inference.fresh(signature[target].type);
    }
    coerce(argument, type, inference.fresh(signature[target].type),
           argument.span);
  }
  if (!facts(n).constructor)
    completeArguments(n, module.functions[facts(n).callee], used, !misbound);
  if (facts(n).optional)
    return inference.composite(AggregateKind::Optional, {result});
  return result;
}

void Checker::deferField(FieldRequest request) {
  auto index = fieldRequests.size();
  if (request.origin != Type::Unknown)
    genericFieldRequests.insert(index);
  fieldRequests.push_back(std::move(request));
  readyFields.push_back(index);
}
void Checker::fields(bool final) {
  while (true) {
    while (fieldChanges) {
      auto variable = fieldChanges->next();
      if (!variable)
        break;
      auto waiting = waitingFields.find(*variable);
      if (waiting == waitingFields.end())
        continue;
      readyFields.insert(readyFields.end(), waiting->second.begin(),
                         waiting->second.end());
      waitingFields.erase(waiting);
    }
    if (waitingFields.empty())
      fieldChanges.reset();
    if (readyFields.empty())
      break;
    auto next = readyFields.front();
    readyFields.pop_front();
    auto request = fieldRequests[next];
    if (request.resolved)
      continue;
    int blocked = inference.representative(request.base);
    auto base = inference.value(request.base, &blocked);
    if (base == Type::Unknown) {
      if (!fieldChanges)
        fieldChanges.emplace(inference);
      waitingFields[blocked].push_back(next);
      continue;
    }
    fieldRequests[next].resolved = true;
    genericFieldRequests.erase(next);
    if (request.origin != Type::Unknown) {
      const auto &instance = checked.types->isProduct(base)
                                 ? checked.types->product(base)
                                 : checked.types->product(request.origin);
      if (!checked.types->isProduct(base) ||
          (base != request.origin && instance.genericOrigin != request.origin))
        error("type", request.node->span,
              "generic variant '" + request.node->text +
                  "' does not construct the expected type");
      else {
        auto *saved = genericEnvironment;
        genericEnvironment = request.environment;
        completeGenericUnitVariant(*request.node, base);
        genericEnvironment = saved;
      }
      continue;
    }
    if (base == Type::Never) {
      inference.equal(request.result, inference.fresh(Type::Never),
                      request.node->span);
      continue;
    }
    if (request.node->kind == Kind::Unary) {
      if (request.node->text == "*") {
        if (!checked.types->isView(base))
          error("type", request.node->span, "dereference requires a view");
        else
          inference.equal(request.result,
                          inference.fresh(checked.types->view(base).payload),
                          request.node->span);
      } else
        inference.equal(
            request.result,
            inference.fresh(checked.types->viewType(
                base, request.node->text == "read" ? ParameterMode::Read
                                                   : ParameterMode::Mut)),
            request.node->span);
      continue;
    }
    if (request.node->kind == Kind::Index) {
      while (checked.types->isView(base)) {
        base = checked.types->view(base).payload;
        ++facts(*request.node).dereferences;
      }
      const bool sliced = request.node->children[1]->kind == Kind::Range;
      if (sliced) {
        // A subslice is the unsized place `[T]`; `read`/`mut` borrow it.
        auto slice = base;
        if (!checked.types->isSlice(base) && checked.types->isProduct(base) &&
            checked.types->product(base).kind == AggregateKind::Array) {
          const auto &array = checked.types->product(base);
          slice = checked.types->sliceType(array.components[0]);
          facts(*request.node).rangeArrayCount =
              array.arrayCount == Type::Unknown
                  ? checked.types->constant(Type::I32, array.fields.size())
                  : array.arrayCount;
        } else if (!checked.types->isSlice(base)) {
          error("type", request.node->span,
                "range indexing requires an array, slice or a type "
                "implementing core.ops.IndexRange");
          continue;
        }
        inference.equal(request.result, inference.fresh(slice),
                        request.node->span);
        facts(*request.node).readView =
            checked.types->viewType(slice, ParameterMode::Read);
        facts(*request.node).mutView =
            checked.types->viewType(slice, ParameterMode::Mut);
        continue;
      }
      if (checked.types->isSlice(base)) {
        auto element = checked.types->slice(base).element;
        inference.equal(request.result, inference.fresh(element),
                        request.node->span);
        facts(*request.node).readView =
            checked.types->viewType(element, ParameterMode::Read);
        facts(*request.node).mutView =
            checked.types->viewType(element, ParameterMode::Mut);
        continue;
      }
      if (!checked.types->isProduct(base) ||
          checked.types->product(base).kind != AggregateKind::Array) {
        error("type", request.node->span, "indexing requires an array");
        continue;
      }
      const auto &array = checked.types->product(base);
      inference.equal(request.result, inference.fresh(array.components[0]),
                      request.node->span);
      facts(*request.node).readView =
          checked.types->viewType(array.components[0], ParameterMode::Read);
      facts(*request.node).mutView =
          checked.types->viewType(array.components[0], ParameterMode::Mut);
      const auto &index = *request.node->children[1];
      if (index.kind == Kind::Integer && array.arrayCount == Type::Unknown) {
        auto value =
            facts(index).numeric.value_or(integerLiteral(facts(index).number));
        if (value.negative || value.magnitude[1] ||
            value.magnitude[0] >= array.fields.size())
          error("type", index.span, "array index is out of bounds");
        else
          facts(*request.node).field = static_cast<int>(value.magnitude[0]);
      }
      continue;
    }
    while (checked.types->isView(base)) {
      base = checked.types->view(base).payload;
      ++facts(*request.node).dereferences;
    }
    if (!checked.types->isProduct(base)) {
      error("type", request.node->span,
            "field access requires a product value");
      continue;
    }
    const auto &product = checked.types->product(base);
    if (product.layout.unionType && !facts(*request.node).writeOnly &&
        !facts(*request.node).unsafeContext)
      error("unsafe", request.node->span,
            "reading a union field requires unsafe");
    if (checked.types->isSum(base)) {
      error("type", request.node->span,
            "variant payload requires pattern matching");
      continue;
    }
    int index = -1;
    for (std::size_t i = 0; i < product.fields.size(); ++i)
      if (product.fields[i].name == request.node->text)
        index = static_cast<int>(i);
    if (index < 0) {
      error("name", request.node->span,
            "unknown field '" + request.node->text + "'", {},
            DiagnosticCode::UnknownField);
      continue;
    }
    facts(*request.node).field = index;
    visibleField(base, static_cast<std::size_t>(index), request.node->span,
                 request.node->context);
    inference.equal(request.result, inference.fresh(product.fields[index].type),
                    request.node->span);
  }
  if (!final)
    return;
  std::set<int> poisonedRoots;
  for (auto variable : poisonedVariables)
    poisonedRoots.insert(inference.representative(variable));
  for (const auto &request : fieldRequests)
    if (!request.resolved && !inference.depends(request.base, poisonedRoots))
      error("type", request.node->span,
            request.origin != Type::Unknown
                ? "cannot infer generic arguments of variant '" +
                      request.node->text + "'; add ': Type' or <...>"
                : "cannot infer field source type; add ': Type'");
  fieldRequests.clear();
  genericFieldRequests.clear();
  readyFields.clear();
  waitingFields.clear();
  fieldChanges.reset();
}
} // namespace nylon
