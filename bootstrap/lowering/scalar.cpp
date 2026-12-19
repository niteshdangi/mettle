#include "lowering/builder.h"
#include "metadata/references.h"

namespace nylon::lowering {
using ir::Exit;
using ir::Op;
ir::Function Builder::run(const nylon::Function &source, std::size_t index) {
  auto abiResult = module.function(index).abiResult;
  if (source.asyncDefaultFutureInferred)
    abiResult = module.function(index).asyncDefaultBodyResult;
  function = {module.function(index).canonicalName,
              abiResult,
              source.parameters.size(),
              {},
              {},
              0};
  if (source.asyncDefaultFutureInferred)
    function.interfaceResult = module.function(index).abiResult;
  errorType = module.function(index).error;
  function.genericParameters = module.function(index).genericParameters;
  for (const auto &attribute : source.item.attributes)
    if (attribute.name == "track_caller")
      function.trackCaller = true;
    else if (attribute.name == "inline") {
      if (attribute.arguments.empty())
        function.inlineHint = ir::InlineHint::Hint;
      else {
        if (attribute.arguments.front().text == "always")
          function.inlineHint = ir::InlineHint::Always;
        else if (attribute.arguments.front().text == "never")
          function.inlineHint = ir::InlineHint::Never;
      }
    }
  function.unsafeFunction = source.unsafeFunction;
  function.abi = source.abi;
  function.variadic = source.variadic;
  function.floatingPolicy = module.function(index).floatingPolicy;
  function.variadicCursor = module.function(index).variadicCursor;
  function.targetFeatures = module.function(index).targetFeatures;
  function.foreignDeclaration = source.foreignDeclaration;
  function.externalName = module.function(index).externalName;
  function.exportedDefinition =
      source.body.get() && !function.externalName.empty();
  unsafeDepth = source.unsafeFunction ? 1 : 0;
  function.genericResultSources = module.function(index).genericResultSources;
  function.interfaceBounds = module.function(index).interfaceBounds;
  function.unpinBounds = module.function(index).unpinBounds;
  function.sizedBounds = module.function(index).sizedBounds;
  function.regionSignature = module.function(index).regionSignature;
  function.genericEqualities = module.function(index).genericEqualities;
  function.resultSources = module.function(index).resultSources;
  function.resultContents = module.function(index).resultContents;
  function.withinFlows = module.function(index).withinFlows;
  function.twoPhaseReceiver = source.receiver == "mut";
  function.span = source.span;

  for (const auto &local : module.function(index).locals)
    function.locals.push_back({local.name, local.type, local.mutableBinding,
                               local.span, local.mode, 0, 0, local.storage,
                               local.staticIndex});
  if (module.function(index).naked) {
    const Node *assembly = source.body.get();
    if (assembly->kind == Kind::Block)
      assembly = assembly->children[0].get();
    function.nakedAssembly = module.facts(*assembly).assembly;
    return std::move(function);
  }
  if (!source.body.get()) {
    if (source.foreignDeclaration)
      return std::move(function);
    function.declarationOnly = true;
    function.externalName = "<interface-declaration>";
    return std::move(function);
  }
  for (std::size_t p = 0; p < function.locals.size(); ++p) {
    function.locals[p].scope = p < function.parameters ? 0 : -1;
    function.locals[p].order =
        p < function.parameters ? static_cast<std::uint32_t>(p) : 0;
  }
  order = static_cast<std::uint32_t>(function.parameters);
  current = block();
  if (function.variadicCursor >= 0) {
    auto slot = function.variadicCursor;
    function.locals[slot].scope = 0;
    function.locals[slot].order = order++;
    emit({Op::Declare, {}, {}, {}, "", {slot, {}}, -1, 0, source.variadicSpan},
         Type::Unit);
    Instruction start{Op::Machine, {},         {},
                      {},          "va.start", {-1, {}},
                      -1,          0,          source.variadicSpan};
    start.typeArguments = {function.locals[slot].type};
    auto value = emit(std::move(start), function.locals[slot].type);
    emit({Op::Store,
          {},
          {value},
          {},
          "",
          {slot, {}},
          -1,
          0,
          source.variadicSpan},
         Type::Unit);
  }
  for (std::size_t p = 0; p < function.parameters; ++p)
    if (module.typeStore()->uninhabited(function.locals[p].type)) {
      terminate({Exit::Unreachable});
      return std::move(function);
    }
  for (std::size_t i = 0; i < source.parameters.size(); ++i)
    if (source.parameters[i].pattern) {
      Place place{static_cast<int>(i), {}};
      auto type = function.locals[i].type;
      auto mode = function.locals[i].mode;
      while (module.typeStore()->isView(type)) {
        const auto &view = module.typeStore()->view(type);
        mode = mode == ParameterMode::Read ? ParameterMode::Read : view.mode;
        type = view.payload;
        place.fields.push_back(Projection::dereference());
      }
      patternBind(*source.parameters[i].pattern, place, mode);
    }
  constructorSelfSlot = module.function(index).constructorSelfSlot;
  function.constructorSelfSlot = constructorSelfSlot;
  if (constructorSelfSlot >= 0) {
    function.locals[constructorSelfSlot].scope = 0;
    function.locals[constructorSelfSlot].order = order++;
    emit({Op::Declare,
          {},
          {},
          {},
          "",
          {constructorSelfSlot, {}},
          -1,
          0,
          source.span},
         Type::Unit);
    auto selfType = function.locals[constructorSelfSlot].type;
    if (module.typeStore()->product(selfType).fields.empty()) {
      auto empty =
          emit({Op::Construct, {}, {}, {}, "", {-1, {}}, -1, 0, source.span},
               selfType);
      emit({Op::Store,
            {},
            {empty},
            {},
            "",
            {constructorSelfSlot, {}},
            -1,
            0,
            source.span},
           Type::Unit);
    }
  }
  auto result = expression(*source.body);
  if (live()) {
    if (module.facts(*source.body).flow.normal) {
      auto span = source.body->span;
      if (source.body->kind == Kind::Block && !source.body->children.empty())
        span = source.body->children.back()->span;
      returnValue(result, span);
    }
  }
  finishControlFlow();
  return std::move(function);
}
void Builder::finishControlFlow() {
  std::vector<bool> reachable(function.blocks.size());
  std::vector<int> work{0};
  while (!work.empty()) {
    auto block = work.back();
    work.pop_back();
    if (block < 0 || static_cast<std::size_t>(block) >= reachable.size() ||
        reachable[block])
      continue;
    reachable[block] = true;
    const auto &exit = function.blocks[block].exit;
    if (continues(exit.kind) || exit.kind == Exit::Branch)
      work.push_back(exit.first);
    if (exit.kind == Exit::Branch)
      work.push_back(exit.second);
  }
  for (std::size_t i = 0; i < function.blocks.size(); ++i)
    if (function.blocks[i].exit.kind == Exit::None && !reachable[i])
      function.blocks[i].exit.kind = Exit::Unreachable;
}
int Builder::block() {
  if (function.blocks.size() >= limits::cfgBlocks)
    throw LoweringLimit("CFG block limit exceeded");
  function.blocks.emplace_back();
  return static_cast<int>(function.blocks.size() - 1);
}
bool Builder::live() {
  return function.blocks[current].exit.kind == Exit::None;
}
void Builder::terminate(Terminator exit) {
  function.blocks[current].exit = exit;
}
ir::Value Builder::emit(Instruction instruction, Type type, ir::Access access) {
  instruction.unsafeAllowed |= unsafeDepth != 0;
  instruction.scope = scopes.back();
  instruction.result = {function.values++, type, access};
  auto result = instruction.result;
  function.blocks[current].instructions.push_back(std::move(instruction));
  return result;
}
ir::Value Builder::constant(Type type, std::int32_t number) {
  Instruction instruction{Op::Constant, {}, {},     {}, "",
                          {-1, {}},     -1, number, {}};
  return emit(std::move(instruction), type);
}
ir::Value Builder::constant(Type type, const NumericLiteral &number) {
  Instruction instruction{Op::Constant, {}, {}, {}, "", {-1, {}}, -1, 0, {}};
  instruction.numeric = number;
  return emit(std::move(instruction), type);
}
ir::Value Builder::unit() { return live() ? constant(Type::Unit) : Value{}; }
void Builder::jump(int target) {
  if (live())
    terminate({Exit::Jump, {}, target});
}
void Builder::branch(const Node &condition, Value value, int a, int b) {
  if (!live())
    return;
  if (auto literal = booleanLiteral(condition))
    jump(*literal ? a : b);
  else
    terminate({Exit::Branch, value, a, b, condition.span});
}
ir::Value Builder::merge(Type type, const std::vector<Value> &values,
                         const std::vector<int> &blocks) {
  if (values.empty() || type == Type::Never) {
    terminate({Exit::Unreachable});
    return {};
  }
  if (type == Type::Unit)
    return unit();
  Instruction phi{Op::Phi, {}, values, blocks, "", {-1, {}}, -1, 0, {}};
  return emit(std::move(phi), type);
}
ir::Program lower(const CheckedModule &module, Diagnostics &diagnostics,
                  std::shared_ptr<const ImportedBodies> imported,
                  const std::map<std::size_t, ir::Function> *queries) {
  ir::Program result;
  if (imported && imported->headers.size() != imported->headerIndex->size()) {
    diagnostics.error("metadata", {},
                      "imported header inventory is incomplete");
    return result;
  }
  auto append = [&](ir::Function function, bool libraryBody,
                    std::optional<std::size_t> record) {
    result.libraryBodies.resize(result.functions.size());
    result.libraryBodies.push_back(libraryBody);
    result.lazyFunctionRecords.resize(result.functions.size());
    result.lazyFunctionRecords.push_back(record);
    result.functions.push_back(std::move(function));
  };
  auto deferredHeader =
      imported && !imported->headers.empty()
          ? std::make_shared<const TypeRecords<ir::Function, true>::Loader>(
                [imported](std::size_t record) {
                  auto result = imported->headers.at(record);
                  if (record < imported->headerIndex->size())
                    result.name = (*imported->headerIndex)[record].name;
                  return result;
                })
          : nullptr;
  auto takeRecord = [&](std::size_t record) {
    if (record >= imported->headers.size())
      throw metadata::InvalidMetadata("imported function record is absent");
    if (!result.functionIndex)
      result.functionIndex = imported->headerIndex;
    result.functionIndexRecords.resize(result.functions.size(), UINT32_MAX);
    result.functionIndexRecords.push_back(static_cast<std::uint32_t>(record));
    result.libraryBodies.resize(result.functions.size());
    result.libraryBodies.push_back(true);
    result.lazyFunctionRecords.resize(result.functions.size());
    result.lazyFunctionRecords.push_back(record);
    auto index = result.functions.size();
    result.functions.push_uninitialized();
    result.functions.defer(index, record, deferredHeader);
  };
  auto take = [&](const ir::Function &function,
                  std::optional<std::size_t> record = std::nullopt) {
    result.libraryBodies.resize(result.functions.size());
    result.libraryBodies.push_back(true);
    result.lazyFunctionRecords.resize(result.functions.size());
    result.lazyFunctionRecords.push_back(record);
    result.functions.push_shared({imported, &function});
  };
  result.types = module.typeStore();
  for (std::size_t i = 0; i < module.syntax().functions.size(); ++i)
    if ((!module.imported(i) || (queries && queries->contains(i))) &&
        !module.function(i).library.empty())
      result.libraries.push_back(module.function(i).library);
  std::size_t staticBegin = 0;
  if (imported &&
      imported->statics.size() != module.syntax().statics.nativeSize()) {
    diagnostics.error(
        "metadata", {},
        "imported static metadata does not match its declarations");
    return result;
  }
  if (imported &&
      imported->statics.size() == module.syntax().statics.nativeSize()) {
    result.statics = imported->statics;
    for (auto &storage : result.statics)
      storage.trustedInitializer = true;
    staticBegin = imported->statics.size();
  }
  for (std::size_t i = staticBegin; i < module.statics().size(); ++i) {
    const auto &facts = module.statics()[i];
    const auto &source = module.syntax().statics.header(i);
    result.statics.push_back(
        {facts.name, facts.externalName, facts.library, facts.type,
         source.mutableBinding, source.foreignDeclaration, source.span,
         facts.initializer
             ? std::make_shared<const StaticConstant>(*facts.initializer)
             : nullptr});
    if (!source.item.checkedImport && !facts.library.empty())
      result.libraries.push_back(facts.library);
  }
  result.target = module.target();
  result.globalAssembly = module.globalAssembly();
  try {
    for (std::size_t i = 0; i < module.syntax().functions.size(); ++i) {
      if (module.imported(i)) {
        if (queries)
          if (auto found = queries->find(i); found != queries->end()) {
            append(found->second, false, std::nullopt);
            continue;
          }
        if (deferredHeader)
          if (i < imported->functionRecords.size() &&
              imported->functionRecords[i]) {
            takeRecord(*imported->functionRecords[i]);
            continue;
          }
        auto found =
            imported ? imported->functions.find(i)
                     : std::map<std::size_t, ir::Function>::const_iterator{};
        if (!imported || found == imported->functions.end()) {
          diagnostics.error("metadata",
                            module.syntax().functions.header(i).span,
                            "imported function has no verified symbolic body");
          return result;
        }
        take(found->second, i < imported->functionRecords.size()
                                ? imported->functionRecords[i]
                                : std::nullopt);
      } else
        append(Builder(module, imported.get())
                   .run(module.syntax().functions[i], i),
               false, std::nullopt);
    }
    if (imported) {
      if (deferredHeader)
        for (const auto &[parameter, record] : imported->defaultRecords)
          takeRecord(record);
      else
        for (const auto &[parameter, function] : imported->defaults)
          take(function);
    }
    for (std::size_t i = module.syntax().functions.nativeSize();
         i < module.syntax().functions.size(); ++i)
      for (std::size_t p = 0;
           p < module.syntax().functions.header(i).parameters.size(); ++p)
        if (module.hasDefault(i, p)) {
          if (module.imported(i)) {
            if (deferredHeader)
              if (auto record = imported->defaultRecords.find({i, p});
                  record != imported->defaultRecords.end()) {
                takeRecord(record->second);
                continue;
              }
            if (!imported || !imported->defaults.contains({i, p})) {
              diagnostics.error(
                  "metadata", module.syntax().functions.header(i).span,
                  "imported default has no verified symbolic helper");
              return result;
            }
            auto record = imported->defaultRecords.find({i, p});
            take(imported->defaults.at({i, p}),
                 record == imported->defaultRecords.end()
                     ? std::nullopt
                     : std::optional(record->second));
          } else
            append(Builder(module, imported.get())
                       .runDefault(module.syntax().functions[i], i, p),
                   false, std::nullopt);
        }
    if (imported) {
      auto supportCount = deferredHeader ? imported->supportRecords.size()
                                         : imported->support.size();
      for (std::size_t i = 0; i < supportCount; ++i)
        if (deferredHeader && imported->supportRecords[i])
          takeRecord(*imported->supportRecords[i]);
        else
          take(imported->support.at(i), i < imported->supportRecords.size()
                                            ? imported->supportRecords[i]
                                            : std::nullopt);
      result.closureFunctions = imported->closureFunctions;
    }
    for (std::size_t i = 0; i < module.closures().size(); ++i) {
      if (module.closures()[i]->imported)
        continue;
      result.closureFunctions.push_back(
          static_cast<int>(result.functions.size()));
      append(Builder(module, imported.get()).runClosure(i), false,
             std::nullopt);
    }
    callableContracts(result);
  } catch (const LoweringLimit &error) {
    diagnostics.error("limit", {}, error.what());
  } catch (const metadata::InvalidMetadata &error) {
    diagnostics.error("metadata", {}, error.what());
  }
  return result;
}

} // namespace nylon::lowering
