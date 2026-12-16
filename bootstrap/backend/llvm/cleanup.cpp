#include "backend/llvm/cleanup.h"

#include "llvm/ADT/DenseMap.h"
#include "llvm/ADT/DenseSet.h"
#include "llvm/ADT/SmallPtrSet.h"
#include "llvm/IR/Intrinsics.h"
#include "llvm/Support/ErrorHandling.h"
#include <algorithm>
#include <limits>

namespace mettle::backend {
const ObjectLayout &LoweringContext::layout(Type type) {
  if (auto found = layouts.find(type.index()); found != layouts.end())
    return found->second;
  auto result = objectLayout(*program.types, type);
  if (!result)
    llvm::report_fatal_error("unresolved object layout reached LLVM");
  return layouts.emplace(type.index(), std::move(*result)).first->second;
}
std::uint64_t LoweringContext::alignment(Type type) {
  return layout(type).alignment;
}
bool LoweringContext::indirect(Type valueType) {
  if (!program.types->isProduct(valueType))
    return false;
  if (program.types->isOpaque(valueType))
    return indirect(program.types->product(valueType).fields[0].type);
  if (program.types->product(valueType).vector ||
      !program.types->isSized(valueType) ||
      program.types->pointerMetadata(valueType) != PointerMetadata::None)
    return false;
  if (auto found = indirects.find(valueType.index()); found != indirects.end())
    return found->second;
  return indirects
      .emplace(valueType.index(), layout(valueType).size > indirectThreshold)
      .first->second;
}
bool LoweringContext::needsDrop(Type valueType) {
  if (valueType.index() < builtinTypeCount)
    return false;
  if (auto found = dropsNeeded.find(valueType.index());
      found != dropsNeeded.end())
    return found->second;
  return dropsNeeded
      .emplace(valueType.index(), program.types->needsDrop(valueType))
      .first->second;
}
Type LoweringContext::fieldType(Type owner, unsigned field) {
  const auto &record = program.types->product(owner);
  return record.kind == AggregateKind::Array ? record.components[0]
                                             : record.fields.at(field).type;
}
std::uint64_t LoweringContext::fieldOffset(Type owner, unsigned field) {
  return program.types->compactArray(owner)
             ? field * layout(program.types->product(owner).components[0]).size
             : layout(owner).fields.at(field);
}
llvm::Value *LoweringContext::zero(Type valueType) {
  if (!indirect(valueType))
    return llvm::Constant::getNullValue(type(valueType));
  auto *storage = temporary(valueType);
  builder.CreateMemSet(storage, builder.getInt8(0), layout(valueType).size,
                       llvm::Align(alignment(valueType)));
  return storage;
}
llvm::Type *LoweringContext::storageType(Type valueType) {
  if (program.types->isOpaque(valueType))
    return storageType(program.types->product(valueType).fields[0].type);
  if (indirect(valueType))
    return layoutType(valueType);
  return valueType == Type::Bool ? builder.getInt8Ty() : type(valueType);
}
llvm::Value *LoweringContext::load(Type valueType, llvm::Value *address,
                                   llvm::Align alignment, bool isVolatile) {
  if (indirect(valueType)) {
    auto *copy = temporary(valueType);
    builder.CreateMemCpy(copy, copy->getAlign(), address, alignment,
                         layout(valueType).size, isVolatile);
    return copy;
  }
  auto *loaded =
      builder.CreateAlignedLoad(storageType(valueType), address, alignment);
  loaded->setVolatile(isVolatile);
  return loaded->getType() == type(valueType)
             ? loaded
             : builder.CreateTrunc(loaded, type(valueType));
}
void LoweringContext::store(Type valueType, llvm::Value *value,
                            llvm::Value *address, llvm::Align alignment,
                            bool isVolatile) {
  if (indirect(valueType)) {
    if (value == address && !isVolatile)
      return;
    builder.CreateMemMove(address, alignment, value,
                          llvm::Align(this->alignment(valueType)),
                          layout(valueType).size, isVolatile);
    return;
  }
  if (value->getType() != storageType(valueType))
    value = builder.CreateZExt(value, storageType(valueType));
  builder.CreateAlignedStore(value, address, alignment)
      ->setVolatile(isVolatile);
}
llvm::Type *LoweringContext::viewType(Type payload) {
  auto metadata = program.types->pointerMetadata(payload);
  if (metadata == PointerMetadata::ElementCount)
    return llvm::StructType::get(context,
                                 {builder.getPtrTy(), builder.getInt64Ty()});
  if (metadata == PointerMetadata::Witness)
    return llvm::StructType::get(
        context,
        {builder.getPtrTy(), builder.getInt64Ty(), builder.getPtrTy()});
  if (metadata == PointerMetadata::Dependent)
    llvm::report_fatal_error("uninstantiated pointer metadata reached LLVM");
  return builder.getPtrTy();
}
llvm::AllocaInst *LoweringContext::temporary(llvm::Type *type) {
  auto &entry = builder.GetInsertBlock()->getParent()->getEntryBlock();
  llvm::IRBuilder<> allocation(&entry, entry.begin());
  return allocation.CreateAlloca(type);
}
llvm::AllocaInst *LoweringContext::temporary(Type valueType) {
  auto *result = temporary(layoutType(valueType));
  result->setAlignment(llvm::Align(alignment(valueType)));
  return result;
}
llvm::Value *LoweringContext::fieldPointer(llvm::Value *address, Type owner,
                                           unsigned index) {
  if (program.types->isOpaque(owner))
    return address;
  if (customRepresentation(*program.types, owner))
    return builder.CreateGEP(builder.getInt8Ty(), address,
                             builder.getInt64(fieldOffset(owner, index)));
  return builder.CreateStructGEP(layoutType(owner), address, index);
}
llvm::Value *LoweringContext::construct(Type valueType,
                                        llvm::ArrayRef<llvm::Value *> values,
                                        unsigned selected) {
  if (!customRepresentation(*program.types, valueType) &&
      !indirect(valueType)) {
    auto *aggregate = type(valueType);
    std::vector<llvm::Value *> physicalValues;
    bool constant = true;
    for (unsigned i = 0; i < values.size(); ++i) {
      auto *physical =
          storageType(program.types->product(valueType).fields[i].type);
      auto *value = values[i]->getType() == physical
                        ? values[i]
                        : builder.CreateZExt(values[i], physical);
      constant &= llvm::isa<llvm::Constant>(value);
      physicalValues.push_back(value);
    }
    auto *record = llvm::dyn_cast<llvm::StructType>(aggregate);
    // Folding one insertvalue at a time rebuilds the constant per element.
    if (constant && record && record->getNumElements() == values.size()) {
      std::vector<llvm::Constant *> elements;
      for (auto *value : physicalValues)
        elements.push_back(llvm::cast<llvm::Constant>(value));
      return llvm::ConstantStruct::get(record, elements);
    }
    llvm::Value *result = llvm::Constant::getNullValue(aggregate);
    for (unsigned i = 0; i < physicalValues.size(); ++i)
      result = builder.CreateInsertValue(result, physicalValues[i], i);
    return result;
  }
  auto *storage = temporary(valueType);
  if (indirect(valueType))
    builder.CreateMemSet(storage, builder.getInt8(0), layout(valueType).size,
                         storage->getAlign());
  else
    builder.CreateStore(llvm::Constant::getNullValue(layoutType(valueType)),
                        storage);
  for (unsigned i = 0; i < values.size(); ++i) {
    auto field =
        program.types->product(valueType).layout.unionType ? selected : i;
    store(fieldType(valueType, field), values[i],
          fieldPointer(storage, valueType, field), llvm::Align(1));
  }
  return indirect(valueType)
             ? static_cast<llvm::Value *>(storage)
             : builder.CreateLoad(layoutType(valueType), storage);
}
llvm::Value *LoweringContext::extract(llvm::Value *value, Type owner,
                                      unsigned field) {
  if (program.types->isOpaque(owner))
    return value;
  if (indirect(owner)) {
    if (program.types->isSum(owner) && field == 0 &&
        !program.types->product(owner).layout.discriminants.empty())
      return enumTag(owner, value);
    return load(fieldType(owner, field), fieldPointer(value, owner, field),
                llvm::Align(1));
  }
  if (program.types->isSum(owner) && field == 0 &&
      !program.types->product(owner).layout.discriminants.empty()) {
    auto *storage = temporary(owner);
    builder.CreateStore(value, storage);
    return enumTag(owner, storage);
  }
  if (!customRepresentation(*program.types, owner)) {
    auto *result = builder.CreateExtractValue(value, field);
    auto *target = type(program.types->product(owner).fields[field].type);
    return result->getType() == target ? result
                                       : builder.CreateTrunc(result, target);
  }
  auto *storage = temporary(owner);
  builder.CreateStore(value, storage);
  return load(fieldType(owner, field), fieldPointer(storage, owner, field),
              llvm::Align(1));
}
llvm::Value *LoweringContext::enumTag(Type owner, llvm::Value *address,
                                      bool ordinal) {
  const auto &record = program.types->product(owner);
  const auto &representation = record.layout;
  if (representation.kind == LayoutKind::Transparent)
    return builder.getInt32(0);
  auto *tag = builder.CreateAlignedLoad(type(representation.tag), address,
                                        llvm::Align(1));
  if (!ordinal || representation.discriminants.empty())
    return tag;
  llvm::Value *result = llvm::PoisonValue::get(builder.getInt32Ty());
  for (std::size_t i = 0; i < representation.discriminants.size(); ++i) {
    const auto &value = representation.discriminants[i];
    llvm::APInt bits(
        integerWidth(representation.tag),
        llvm::ArrayRef<std::uint64_t>(value.magnitude)
            .take_front(integerWidth(representation.tag) > 64 ? 2 : 1));
    if (value.negative)
      bits = -bits;
    result = builder.CreateSelect(
        builder.CreateICmpEQ(tag, llvm::ConstantInt::get(context, bits)),
        builder.getInt32(i), result);
  }
  return result;
}
llvm::Value *LoweringContext::variant(Type owner, unsigned ordinal,
                                      llvm::ArrayRef<llvm::Value *> values) {
  const auto &record = program.types->product(owner);
  if (record.layout.discriminants.empty() &&
      (record.kind != AggregateKind::Enumeration ||
       fieldlessEnumeration(*program.types, owner))) {
    std::vector<llvm::Value *> fields;
    for (const auto &field : record.fields)
      fields.push_back(zero(field.type));
    fields[0] = builder.getInt32(ordinal);
    for (std::size_t i = 0; i < values.size(); ++i)
      fields[record.variants[ordinal].fields[i]] = values[i];
    return construct(owner, fields);
  }
  auto *storage = temporary(owner);
  if (indirect(owner))
    builder.CreateMemSet(storage, builder.getInt8(0), layout(owner).size,
                         storage->getAlign());
  else
    builder.CreateStore(llvm::Constant::getNullValue(layoutType(owner)),
                        storage);
  if (record.layout.kind != LayoutKind::Transparent) {
    const auto width = integerWidth(record.layout.tag);
    llvm::APInt bits(width, ordinal);
    if (!record.layout.discriminants.empty()) {
      const auto &discriminant = record.layout.discriminants[ordinal];
      bits = llvm::APInt(width,
                         llvm::ArrayRef<std::uint64_t>(discriminant.magnitude)
                             .take_front(width > 64 ? 2 : 1));
      if (discriminant.negative)
        bits = -bits;
    }
    builder.CreateAlignedStore(llvm::ConstantInt::get(context, bits), storage,
                               llvm::Align(1));
  }
  for (std::size_t i = 0; i < values.size(); ++i) {
    auto field = record.variants[ordinal].fields[i];
    store(record.fields[field].type, values[i],
          fieldPointer(storage, owner, field), llvm::Align(1));
  }
  return indirect(owner) ? static_cast<llvm::Value *>(storage)
                         : builder.CreateLoad(layoutType(owner), storage);
}
llvm::Type *LoweringContext::type(Type typeId) {
  return indirect(typeId) ? static_cast<llvm::Type *>(builder.getPtrTy())
                          : layoutType(typeId);
}
llvm::Type *LoweringContext::layoutType(Type typeId) {
  if (isInteger(typeId) || typeId == Type::Char)
    return builder.getIntNTy(integerWidth(typeId));
  if (isFloating(typeId))
    return typeId == Type::F32 ? builder.getFloatTy() : builder.getDoubleTy();
  if (typeId == Type::Bool)
    return builder.getInt1Ty();
  if (typeId == Type::Unit || typeId == Type::Never)
    return llvm::StructType::get(context);
  if (program.types->isOpaque(typeId))
    return layoutType(program.types->product(typeId).fields[0].type);
  if (program.types->isErased(typeId))
    return viewType(typeId);
  if (program.types->isView(typeId))
    return viewType(program.types->view(typeId).payload);
  if (program.types->isPointer(typeId))
    return viewType(program.types->pointer(typeId).payload);
  if (program.types->isSlice(typeId))
    return llvm::ArrayType::get(
        layoutType(program.types->slice(typeId).element), 0);
  if (program.types->isFunctionPointer(typeId))
    return builder.getPtrTy();
  if (program.types->isProduct(typeId) &&
      program.types->product(typeId).vector) {
    const auto &shape = *program.types->product(typeId).vector;
    return llvm::FixedVectorType::get(type(shape.element), shape.lanes);
  }
  if (customRepresentation(*program.types, typeId))
    return llvm::ArrayType::get(builder.getInt8Ty(), layout(typeId).size);
  if (auto found = products.find(typeId.index()); found != products.end())
    return found->second;
  if (program.types->product(typeId).kind == AggregateKind::Coroutine)
    return coroutine(typeId).structure();
  const auto &product = program.types->product(typeId);
  auto *result =
      llvm::StructType::create(context, "mettle.type." + product.name);
  products[typeId.index()] = result;
  std::vector<llvm::Type *> members;
  for (std::size_t field = 0; field < product.fields.size(); ++field) {
    auto member = product.fields[field].type;
    bool dynamicTail =
        field + 1 == product.fields.size() && !program.types->isSized(member) &&
        program.types->pointerMetadata(member) == PointerMetadata::Witness;
    members.push_back(dynamicTail ? llvm::ArrayType::get(builder.getInt8Ty(), 0)
                                  : storageType(member));
  }
  result->setBody(members);
  return result;
}

llvm::Type *LoweringContext::resultType(Type typeId) {
  return typeId == Type::Unit || typeId == Type::Never || indirect(typeId)
             ? builder.getVoidTy()
             : type(typeId);
}

llvm::FunctionCallee
LoweringContext::runtime(llvm::StringRef name, llvm::Type *result,
                         llvm::ArrayRef<llvm::Type *> parameters) {
  return module.getOrInsertFunction(
      name, llvm::FunctionType::get(result, parameters, false));
}

llvm::Function *LoweringContext::callback(const llvm::Twine &name,
                                          bool cleanup) {
  std::vector<llvm::Type *> parameters{builder.getPtrTy()};
  if (cleanup)
    parameters.push_back(builder.getInt32Ty());
  auto *function = llvm::Function::Create(
      llvm::FunctionType::get(builder.getVoidTy(), parameters, false),
      llvm::GlobalValue::InternalLinkage, name, module);
  function->setUWTableKind(llvm::UWTableKind::Default);
  if (freestanding)
    function->addFnAttr(llvm::Attribute::NoUnwind);
  return function;
}

unsigned CleanupFrame::addField(llvm::Type *type, std::uint64_t alignment) {
  auto natural = lowering.module.getDataLayout().getABITypeAlign(type).value();
  alignment = std::max(alignment, natural);
  auto offset = (frameSize + alignment - 1) & ~(alignment - 1);
  if (offset > frameSize)
    fields.push_back(
        llvm::ArrayType::get(lowering.builder.getInt8Ty(), offset - frameSize));
  unsigned index = fields.size();
  fields.push_back(type);
  frameSize =
      offset +
      lowering.module.getDataLayout().getTypeAllocSize(type).getFixedValue();
  frameAlignment = std::max(frameAlignment, alignment);
  return index;
}

unsigned CleanupFrame::addNode(const cleanup::Plan &sourcePlan, int place,
                               unsigned root, int parent,
                               std::vector<unsigned> path) {
  const auto &planned = sourcePlan.places[place];
  unsigned index = nodes.size();
  nodes.push_back({planned.type,
                   planned.destructor,
                   root,
                   addField(lowering.builder.getInt1Ty()),
                   parent,
                   path,
                   {}});
  nodes[index].nativeAction = planned.nativeAction;
  if (planned.destructor >= 0 || planned.nativeAction != NativeCleanup::None) {
    auto type = roots[root].type;
    auto alignment = lowering.alignment(type);
    for (auto field : path) {
      auto offset = lowering.layout(type).fields.at(field);
      if (offset)
        alignment = std::min(alignment, offset & (~offset + 1));
      type = lowering.program.types->product(type).fields[field].type;
    }
    if (alignment < lowering.alignment(planned.type)) {
      nodes[index].relocation = addField(lowering.layoutType(planned.type),
                                         lowering.alignment(planned.type));
      nodes[index].relocatedFlag = addField(lowering.builder.getInt1Ty());
    }
  }
  if (&sourcePlan == &plan)
    planNodes[place] = index;
  for (unsigned i = 0; i < planned.fields.size(); ++i) {
    auto childPath = path;
    childPath.push_back(
        sourcePlan.places[planned.fields[i]].place.fields.back().index);
    auto child = addNode(sourcePlan, planned.fields[i], root,
                         static_cast<int>(index), std::move(childPath));
    nodes[index].children.push_back(child);
  }
  return index;
}

unsigned CleanupFrame::addRoot(const cleanup::Plan &sourcePlan, int place,
                               int local) {
  const auto &planned = sourcePlan.places[place];
  auto type = planned.type;
  bool indirect = planned.indirect;
  unsigned root = roots.size();
  auto field = local >= 0 ? localFields[local]
                          : addField(indirect ? lowering.builder.getPtrTy()
                                              : lowering.layoutType(type),
                                     indirect ? 8 : lowering.alignment(type));
  roots.push_back({type, field, 0, local, indirect, planned.place});
  auto node = addNode(sourcePlan, place, root, -1, {});
  roots[root].node = node;
  return root;
}

CleanupFrame::CleanupFrame(LoweringContext &lowering,
                           const ir::Function &source,
                           const cleanup::Plan &plan, llvm::Function *wrapper)
    : CleanupFrame(lowering, source, plan, wrapper, wrapper->getName().str()) {}
CleanupFrame::CleanupFrame(LoweringContext &lowering,
                           const ir::Function &source,
                           const cleanup::Plan &plan, std::string name)
    : CleanupFrame(lowering, source, plan, nullptr, std::move(name)) {}
CleanupFrame::CleanupFrame(LoweringContext &lowering,
                           const ir::Function &source,
                           const cleanup::Plan &plan, llvm::Function *wrapper,
                           std::string name)
    : lowering(lowering), source(source), wrapper(wrapper),
      bodyFunction(lowering.callback(name + ".body")),
      cleanupFunction(lowering.callback(name + ".unwind", true)),
      frameType(llvm::StructType::create(lowering.context, name + ".frame")),
      name(name), plan(plan) {
  if (wrapper)
    if (auto *family = wrapper->getMetadata("mettle.codegen.family")) {
      bodyFunction->setMetadata("mettle.codegen.family", family);
      cleanupFunction->setMetadata("mettle.codegen.family", family);
    }
  std::vector<bool> bodyOnly(source.locals.size(), false);
  if (!source.coroutine) {
    std::unordered_map<int, std::vector<bool>> readParameters;
    auto readsArgument = [&](int callee, std::size_t parameter) {
      if (callee < 0)
        return false;
      auto found = readParameters.find(callee);
      if (found == readParameters.end()) {
        const auto &function = lowering.program.functions[callee];
        std::vector<bool> reads(function.parameters, false);
        if (!function.coroutine && !function.blocks.empty())
          for (std::size_t p = 0; p < function.parameters; ++p)
            reads[p] = function.locals[p].mode == ParameterMode::Read &&
                       !lowering.indirect(function.locals[p].type);
        for (const auto &block : function.blocks)
          for (const auto &instruction : block.instructions)
            if (instruction.place.root >= 0 &&
                static_cast<std::size_t>(instruction.place.root) <
                    reads.size() &&
                (instruction.op != ir::Op::Load ||
                 instruction.result.access != ir::Access::Owned ||
                 lowering.indirect(instruction.result.type)))
              reads[instruction.place.root] = false;
        found = readParameters.emplace(callee, std::move(reads)).first;
      }
      return parameter < found->second.size() && found->second[parameter];
    };
    llvm::DenseSet<int> escapingValues;
    for (const auto &block : source.blocks) {
      escapingValues.insert(block.exit.value.id);
      for (const auto &instruction : block.instructions) {
        escapingValues.insert(instruction.target.id);
        for (std::size_t p = 0; p < instruction.operands.size(); ++p)
          if (instruction.op != ir::Op::Activate &&
              (instruction.op != ir::Op::Call ||
               !readsArgument(instruction.callee, p)))
            escapingValues.insert(instruction.operands[p].id);
      }
    }
    bodyLocals.resize(source.locals.size());
    for (std::size_t i = source.parameters; i < source.locals.size(); ++i) {
      const auto &local = source.locals[i];
      bodyOnly[i] = local.storage == StorageDuration::Automatic &&
                    (source.variadicCursor < 0 ||
                     i != static_cast<std::size_t>(source.variadicCursor));
    }
    for (const auto &place : plan.places)
      if (place.place.root >= 0)
        bodyOnly[static_cast<std::size_t>(place.place.root)] = false;
    for (const auto &block : source.blocks)
      for (const auto &instruction : block.instructions) {
        int root = instruction.place.root;
        if (root < 0 || static_cast<std::size_t>(root) >= bodyOnly.size() ||
            !bodyOnly[root])
          continue;
        switch (instruction.op) {
        case ir::Op::Declare:
        case ir::Op::Load:
        case ir::Op::Store:
        case ir::Op::Move:
        case ir::Op::VariantTest:
          continue;
        case ir::Op::BorrowRead:
          if (!escapingValues.contains(instruction.result.id))
            continue;
          break;
        default:
          break;
        }
        bodyOnly[root] = false;
      }
    for (std::size_t i = source.parameters; i < source.locals.size(); ++i)
      if (bodyOnly[i] && lowering.indirect(source.locals[i].type))
        bodyOnly[i] = false;
  }
  locals.resize(source.locals.size(), std::numeric_limits<unsigned>::max());
  for (std::size_t i = 0; i < source.locals.size(); ++i) {
    const auto &local = source.locals[i];
    bool borrowed =
        local.storage == StorageDuration::Static ||
        (i < source.parameters && (local.mode == ParameterMode::Read ||
                                   local.mode == ParameterMode::Mut));
    localFields.push_back(
        bodyOnly[i] ? std::numeric_limits<unsigned>::max()
                    : addField(borrowed ? lowering.builder.getPtrTy()
                                        : lowering.storageType(local.type),
                               borrowed ? 8 : lowering.alignment(local.type)));
  }
  planNodes.resize(plan.places.size());
  std::vector<bool> children(plan.places.size(), false);
  for (const auto &place : plan.places)
    for (int child : place.fields)
      children[child] = true;
  for (unsigned i = 0; i < plan.places.size(); ++i)
    if (!children[i]) {
      const auto &place = plan.places[i].place;
      int local = place.fields.empty() ? place.root : -1;
      auto root = addRoot(plan, static_cast<int>(i), local);
      if (local >= 0)
        locals[local] = root;
    }
  resultField = addField(lowering.storageType(source.result),
                         lowering.alignment(source.result));
  if (source.trackCaller)
    callerField = addField(lowering.builder.getPtrTy(), 8);
  if (!lowering.freestanding) {
    std::vector<bool> seen(plan.scopes.size());
    for (const auto &block : source.blocks)
      for (const auto &instruction : block.instructions)
        if (instruction.op == ir::Op::ScopeExit &&
            !plan.scopes.at(instruction.number).empty()) {
          const auto scope = instruction.number;
          if (seen[scope]) {
            if (sharedScopeExits.empty())
              sharedScopeExits.resize(plan.scopes.size());
            auto *&callback = sharedScopeExits[scope];
            if (!callback) {
              callback = lowering.callback(name + ".scope");
              callback->addFnAttr(llvm::Attribute::NoInline);
              if (auto *family =
                      bodyFunction->getMetadata("mettle.codegen.family"))
                callback->setMetadata("mettle.codegen.family", family);
            }
          }
          seen[scope] = true;
        }
  }
  auto isFreshStore = [&](const ir::Instruction &declaration,
                          const ir::Instruction &store) {
    return declaration.op == ir::Op::Declare && store.op == ir::Op::Store &&
           declaration.place == store.place && store.place.fields.empty() &&
           static_cast<std::size_t>(store.place.root) >= source.parameters &&
           source.locals[store.place.root].storage ==
               StorageDuration::Automatic;
  };
  llvm::SmallPtrSet<const ir::Instruction *, 8> firstStores;
  for (const auto &block : source.blocks) {
    llvm::SmallDenseMap<int, llvm::SmallDenseSet<unsigned, 4>, 4> fresh;
    for (const auto &instruction : block.instructions) {
      const auto &place = instruction.place;
      if (place.root < static_cast<int>(source.parameters))
        continue;
      const auto &local = source.locals[place.root];
      if (instruction.op == ir::Op::Declare && place.fields.empty() &&
          local.storage == StorageDuration::Automatic &&
          lowering.needsDrop(local.type)) {
        fresh[place.root].clear();
        continue;
      }
      auto it = fresh.find(place.root);
      if (it == fresh.end())
        continue;
      if (instruction.op == ir::Op::Store) {
        if (place.fields.empty() && it->second.empty())
          firstStores.insert(&instruction);
        if (place.fields.size() == 1 &&
            place.fields.front().kind == Projection::Kind::Field &&
            !lowering.program.types->isSum(local.type)) {
          if (it->second.insert(place.fields.front().index).second)
            firstStores.insert(&instruction);
          continue;
        }
      }
      fresh.erase(it);
    }
  }
  std::vector<bool> unstaged(source.values);
  for (const auto &block : source.blocks) {
    const auto &instructions = block.instructions;
    for (std::size_t i = 1; i < instructions.size(); ++i) {
      const auto &store = instructions[i];
      const bool adjacent = i >= 2 && isFreshStore(instructions[i - 1], store);
      if (!adjacent && !firstStores.contains(&store))
        continue;
      const auto value = instructions[i - (adjacent ? 2 : 1)].result;
      if (value == store.operands[0] && value.access == ir::Access::Owned &&
          lowering.needsDrop(value.type))
        unstaged[value.id] = true;
    }
  }
  std::vector<bool> used(source.values);
  auto observeUse = [&](ir::Value value) {
    if (value.id < 0 || !unstaged[value.id])
      return;
    if (used[value.id])
      unstaged[value.id] = false;
    used[value.id] = true;
  };
  for (const auto &block : source.blocks) {
    for (const auto &instruction : block.instructions) {
      for (auto operand : instruction.operands)
        observeUse(operand);
      observeUse(instruction.target);
    }
    observeUse(block.exit.value);
  }
  ir::Function pendingSource{};
  std::vector<int> pendingIds;
  for (const auto &block : source.blocks)
    for (const auto &instruction : block.instructions)
      if (instruction.result.access == ir::Access::Owned &&
          instruction.result.id >= 0 && !unstaged[instruction.result.id] &&
          lowering.needsDrop(instruction.result.type)) {
        pendingSource.locals.push_back(
            {"pending",
             instruction.result.type,
             false,
             {},
             ParameterMode::Value,
             -2,
             static_cast<std::uint32_t>(pendingIds.size())});
        pendingIds.push_back(instruction.result.id);
      }
  // SSA ownership between a Move and its consumer is physical backend scratch.
  // Its hierarchy is still supplied by the compiler-owned cleanup planner.
  auto pendingPlan = cleanup::plan(pendingSource, *lowering.program.types);
  for (int place : pendingPlan.unwind) {
    auto id = pendingIds[pendingPlan.places[place].place.root];
    values.emplace(id, addRoot(pendingPlan, place));
  }
  for (const auto &block : source.blocks) {
    const ir::Instruction *previous = nullptr;
    for (const auto &instruction : block.instructions) {
      const auto *before = previous;
      previous = &instruction;
      if (instruction.op != ir::Op::Store)
        continue;
      if (firstStores.contains(&instruction) ||
          (before && isFreshStore(*before, instruction)))
        continue;
      auto type = *projectedType(*lowering.program.types,
                                 source.locals[instruction.place.root].type,
                                 instruction.place.fields);
      if (!lowering.needsDrop(type))
        continue;
      unsigned destination = planNodes[plan.indices.at(instruction.place)];
      auto pointer = addField(lowering.builder.getPtrTy());
      replacementIndices.emplace(&instruction, replacements.size());
      replacements.push_back({destination, pointer,
                              values.at(instruction.operands[0].id), nullptr,
                              nullptr});
    }
  }
  if (source.coroutine) {
    stateField = addField(lowering.builder.getInt32Ty());
    contextField = addField(lowering.builder.getPtrTy());
    // A suspension ends the body callback, so every value used outside its
    // defining block is kept in the frame. Phi operands are used at the end
    // of their predecessor.
    std::vector<int> defined(source.values, -1);
    for (std::size_t b = 0; b < source.blocks.size(); ++b)
      for (const auto &instruction : source.blocks[b].instructions)
        if (instruction.result.id >= 0)
          defined[instruction.result.id] = static_cast<int>(b);
    auto use = [&](const ir::Value &value, int block) {
      if (value.id < 0 || defined[value.id] == block ||
          spills.contains(value.id))
        return;
      spills.emplace(value.id, addField(lowering.storageType(value.type),
                                        lowering.alignment(value.type)));
    };
    for (std::size_t b = 0; b < source.blocks.size(); ++b) {
      int block = static_cast<int>(b);
      for (const auto &instruction : source.blocks[b].instructions) {
        if (instruction.op == ir::Op::Phi) {
          for (std::size_t i = 0; i < instruction.operands.size(); ++i)
            use(instruction.operands[i], instruction.predecessors[i]);
          continue;
        }
        for (const auto &operand : instruction.operands)
          use(operand, block);
        use(instruction.target, block);
      }
      use(source.blocks[b].exit.value, block);
    }
  }
  if (source.coroutine && size() > frameSize) {
    fields.push_back(
        llvm::ArrayType::get(lowering.builder.getInt8Ty(), size() - frameSize));
    frameSize = size();
  }
  frameType->setBody(fields);
  if (!source.coroutine)
    emitCallbacks();
}

void CleanupFrame::finishCallbacks() {
  if (!callbacksEmitted)
    emitCallbacks();
}

llvm::Value *CleanupFrame::field(unsigned index) {
  return lowering.builder.CreateStructGEP(frameType, frame, index);
}

llvm::Value *CleanupFrame::localStorage(std::size_t local) {
  auto index = localFields.at(local);
  if (index != std::numeric_limits<unsigned>::max())
    return field(index);
  auto *&storage = bodyLocals.at(local);
  if (!storage) {
    auto type = source.locals[local].type;
    storage = lowering.temporary(lowering.storageType(type));
    storage->setAlignment(llvm::Align(lowering.alignment(type)));
  }
  return storage;
}

llvm::Value *CleanupFrame::nodeAddress(unsigned node) {
  const auto &entry = nodes[node];
  const auto &root = roots[entry.root];
  llvm::Value *address;
  if (entry.parent >= 0) {
    address = nodeAddress(entry.parent);
    auto type = nodes[entry.parent].type;
    address = lowering.fieldAddress(address, type, entry.path.back());
  } else {
    address = field(root.field);
    if (root.indirect)
      address =
          lowering.builder.CreateLoad(lowering.builder.getPtrTy(), address);
  }
  if (entry.relocation >= 0)
    address = lowering.builder.CreateSelect(
        lowering.builder.CreateLoad(lowering.builder.getInt1Ty(),
                                    field(entry.relocatedFlag)),
        field(entry.relocation), address);
  return address;
}
llvm::Value *LoweringContext::fieldAddress(llvm::Value *address, Type &type,
                                           unsigned index) {
  auto &lowering = *this;
  auto &builder = lowering.builder;
  llvm::Value *length = nullptr, *witness = nullptr;
  auto metadata = lowering.program.types->pointerMetadata(type);
  if (metadata == PointerMetadata::ElementCount ||
      metadata == PointerMetadata::Witness) {
    auto *handle = builder.CreateAlignedLoad(lowering.viewType(type), address,
                                             llvm::Align(1));
    address = builder.CreateExtractValue(handle, 0);
    length = builder.CreateExtractValue(handle, 1);
    if (metadata == PointerMetadata::Witness)
      witness = builder.CreateExtractValue(handle, 2);
  }
  auto fieldType = lowering.program.types->product(type).fields[index].type;
  bool witnessTail = witness && lowering.program.types->pointerMetadata(
                                    fieldType) == PointerMetadata::Witness;
  if (witnessTail) {
    auto *zero = llvm::ConstantPointerNull::get(builder.getPtrTy());
    llvm::Value *offset =
        customRepresentation(*lowering.program.types, type)
            ? builder.getInt64(lowering.layout(type).fields.at(index))
            : builder.CreatePtrToInt(
                  builder.CreateGEP(
                      lowering.layoutType(type), zero,
                      {builder.getInt32(0), builder.getInt32(index)}),
                  builder.getInt64Ty());
    auto *alignmentSlot =
        builder.CreateGEP(builder.getPtrTy(), witness, builder.getInt32(2));
    auto *alignment = builder.CreatePtrToInt(
        builder.CreateLoad(builder.getPtrTy(), alignmentSlot),
        builder.getInt64Ty());
    llvm::Value *prefixAlignment =
        lowering.program.types->isErased(fieldType)
            ? builder.getInt64(1)
            : builder.getInt64(lowering.alignment(fieldType));
    alignment =
        builder.CreateSelect(builder.CreateICmpUGT(alignment, prefixAlignment),
                             alignment, prefixAlignment);
    auto *mask = builder.CreateSub(alignment, builder.getInt64(1));
    offset = builder.CreateAnd(builder.CreateAdd(offset, mask),
                               builder.CreateNot(mask));
    address = builder.CreateGEP(builder.getInt8Ty(), address, offset);
  } else if (!lowering.program.types->isOpaque(type))
    address = lowering.fieldPointer(address, type, index);
  type = fieldType;
  if (length && lowering.program.types->pointerMetadata(type) ==
                    PointerMetadata::ElementCount) {
    auto *handleType = lowering.viewType(type);
    llvm::Value *handle = llvm::UndefValue::get(handleType);
    handle = builder.CreateInsertValue(handle, address, 0);
    handle = builder.CreateInsertValue(handle, length, 1);
    auto *stored = lowering.temporary(handleType);
    builder.CreateStore(handle, stored);
    address = stored;
  }
  if (witnessTail) {
    auto *handleType = lowering.viewType(type);
    llvm::Value *handle = llvm::UndefValue::get(handleType);
    handle = builder.CreateInsertValue(handle, address, 0);
    handle = builder.CreateInsertValue(handle, length, 1);
    handle = builder.CreateInsertValue(handle, witness, 2);
    auto *stored = lowering.temporary(handleType);
    builder.CreateStore(handle, stored);
    address = stored;
  }
  return address;
}
llvm::Value *LoweringContext::projectField(llvm::Value *handle, Type owner,
                                           unsigned index) {
  auto *address = handle;
  if (program.types->pointerMetadata(owner) != PointerMetadata::None) {
    address = temporary(viewType(owner));
    builder.CreateStore(handle, address);
  }
  auto type = owner;
  auto *result = fieldAddress(address, type, index);
  return program.types->pointerMetadata(type) != PointerMetadata::None
             ? builder.CreateLoad(viewType(type), result)
             : result;
}

unsigned CleanupFrame::placeNode(const Place &place) const {
  auto found = plan.indices.find(place);
  return found == plan.indices.end() ? std::numeric_limits<unsigned>::max()
                                     : planNodes[found->second];
}

llvm::Value *CleanupFrame::address(const Place &place) {
  const auto &local = source.locals[place.root];
  llvm::Value *address =
      local.storage == StorageDuration::Static
          ? static_cast<llvm::Value *>(lowering.statics.at(local.staticIndex))
          : localStorage(place.root);
  if (static_cast<std::size_t>(place.root) < source.parameters &&
      (local.mode == ParameterMode::Read || local.mode == ParameterMode::Mut))
    address = lowering.builder.CreateLoad(lowering.builder.getPtrTy(), address);
  auto type = source.locals[place.root].type;
  for (auto projection : place.fields) {
    if (projection.kind == Projection::Kind::Slice) {
      const auto &array = lowering.program.types->product(type);
      auto *elements =
          llvm::ArrayType::get(lowering.storageType(array.components[0]),
                               *lowering.program.types->arrayLength(type));
      address = lowering.builder.CreateGEP(
          elements, address,
          {lowering.builder.getInt32(0),
           lowering.builder.getInt32(projection.index)});
      type = projection.type;
    } else if (projection.kind == Projection::Kind::Dereference) {
      auto payload = lowering.program.types->view(type).payload;
      if (lowering.program.types->pointerMetadata(payload) ==
          PointerMetadata::None)
        address = lowering.builder.CreateAlignedLoad(
            lowering.builder.getPtrTy(), address, llvm::Align(1));
      type = payload;
    } else {
      address = lowering.fieldAddress(address, type, projection.index);
    }
  }
  return address;
}
llvm::Align CleanupFrame::alignment(const Place &place) {
  auto type = source.locals.at(place.root).type;
  auto result = lowering.alignment(type);
  for (auto projection : place.fields) {
    if (projection.kind == Projection::Kind::Dereference) {
      type = lowering.program.types->view(type).payload;
      result = lowering.alignment(type);
    } else if (projection.kind == Projection::Kind::Slice) {
      auto element = lowering.program.types->product(type).components[0];
      auto offset =
          std::uint64_t{projection.index} * lowering.layout(element).size;
      if (offset)
        result = std::min(result, offset & (~offset + 1));
      type = projection.type;
    } else {
      auto offset = lowering.layout(type).fields.at(projection.index);
      if (offset)
        result = std::min(result, offset & (~offset + 1));
      type = lowering.program.types->product(type)
                 .fields.at(projection.index)
                 .type;
    }
  }
  return llvm::Align(result);
}

void CleanupFrame::set(unsigned node, bool initialized) {
  initialize(node, lowering.builder.getInt1(initialized));
}
void CleanupFrame::initialize(unsigned node, llvm::Value *initialized) {
  auto &builder = lowering.builder;
  builder.CreateStore(initialized, field(nodes[node].flag));
  if (nodes[node].relocation >= 0)
    builder.CreateStore(builder.getFalse(), field(nodes[node].relocatedFlag));
  if (nodes[node].children.empty())
    return;
  if (auto *constant = llvm::dyn_cast<llvm::ConstantInt>(initialized);
      constant && constant->isZero()) {
    for (auto child : nodes[node].children)
      initialize(child, initialized);
    return;
  }
  if (!lowering.program.types->isSum(nodes[node].type)) {
    for (auto child : nodes[node].children)
      initialize(child, initialized);
    return;
  }
  const auto &sum = lowering.program.types->product(nodes[node].type);
  auto *tag = lowering.enumTag(nodes[node].type, nodeAddress(node));
  for (auto child : nodes[node].children) {
    unsigned fieldIndex = nodes[child].path.back();
    if (fieldIndex == 0) {
      initialize(child, initialized);
      continue;
    }
    for (std::size_t variant = 0; variant < sum.variants.size(); ++variant) {
      const auto &variantFields = sum.variants[variant].fields;
      if (std::find(variantFields.begin(), variantFields.end(), fieldIndex) !=
          variantFields.end()) {
        initialize(child,
                   builder.CreateAnd(
                       initialized,
                       builder.CreateICmpEQ(tag, builder.getInt32(variant))));
        break;
      }
    }
  }
}

void CleanupFrame::updateParents(unsigned node) {
  for (int parent = nodes[node].parent; parent >= 0;
       parent = nodes[parent].parent) {
    llvm::Value *ready = lowering.builder.getTrue();
    if (lowering.program.types->isSum(nodes[parent].type)) {
      lowering.builder.CreateStore(lowering.builder.getFalse(),
                                   field(nodes[parent].flag));
      continue;
    }
    for (auto child : nodes[parent].children)
      ready = lowering.builder.CreateAnd(
          ready, lowering.builder.CreateLoad(lowering.builder.getInt1Ty(),
                                             field(nodes[child].flag)));
    lowering.builder.CreateStore(ready, field(nodes[parent].flag));
  }
}

void CleanupFrame::declare(const Place &place) {
  auto node = placeNode(place);
  if (node != std::numeric_limits<unsigned>::max())
    set(node, false);
}

void CleanupFrame::move(const Place &place) {
  auto node = placeNode(place);
  if (node == std::numeric_limits<unsigned>::max())
    return;
  set(node, false);
  updateParents(node);
}

void CleanupFrame::remember(ir::Value value, llvm::Value *result) {
  if (auto found = values.find(value.id); found != values.end()) {
    const auto &root = roots[found->second];
    lowering.store(root.type, result, field(root.field),
                   llvm::Align(lowering.alignment(root.type)));
    set(root.node, true);
  }
}

void CleanupFrame::consume(ir::Value value) {
  if (auto found = values.find(value.id); found != values.end())
    set(roots[found->second].node, false);
}

llvm::Value *CleanupFrame::hasLiveDrop(unsigned node) {
  auto &builder = lowering.builder;
  const auto &entry = nodes[node];
  llvm::Value *live =
      builder.CreateLoad(builder.getInt1Ty(), field(entry.flag));
  for (auto child : entry.children)
    live = builder.CreateOr(live, hasLiveDrop(child));
  return live;
}

llvm::Function *LoweringContext::dropGlue(Type valueType) {
  if (auto found = dropGlues.find(valueType.index()); found != dropGlues.end())
    return found->second;
  auto saved = builder.saveIP();
  auto *fnType = llvm::FunctionType::get(
      builder.getVoidTy(), {builder.getPtrTy(), builder.getInt32Ty()}, false);
  // Type indices can differ between cold and cached library imports.
  const auto ordinal = std::to_string(dropGlues.size());
  auto *fn = llvm::Function::Create(fnType, llvm::GlobalValue::InternalLinkage,
                                    "mettle.drop." + ordinal, &module);
  dropGlues.emplace(valueType.index(), fn);
  auto *entry = llvm::BasicBlock::Create(context, "entry", fn);
  builder.SetInsertPoint(entry);
  auto *addr = fn->getArg(0);
  auto *unwinding = fn->getArg(1);
  const auto &types = *program.types;
  if (!needsDrop(valueType)) {
    builder.CreateRetVoid();
    builder.restoreIP(saved);
    return fn;
  }
  const bool isProd = types.isProduct(valueType);
  const bool isCoroutine =
      isProd && types.product(valueType).kind == AggregateKind::Coroutine;
  const bool isVarArgs =
      isProd && types.product(valueType).kind == AggregateKind::VarArgs;
  const bool isSlice = types.isSlice(valueType);
  const bool skipFields =
      !isProd || isVarArgs || isCoroutine ||
      types.product(valueType).kind == AggregateKind::Uninit ||
      types.product(valueType).kind == AggregateKind::ManualDrop;
  const NativeCleanup nativeAction =
      isVarArgs ? NativeCleanup::VaListEnd
                : (isProd ? types.product(valueType).nativeCleanup
                          : NativeCleanup::None);
  const int destructor = isProd ? types.product(valueType).destructor : -1;

  struct Step {
    bool isDropGlue;
    std::function<void(llvm::Value *unw, llvm::BasicBlock *normalDest,
                       llvm::BasicBlock *unwindDest)>
        emit;
  };
  auto emitCallOrInvoke =
      [&](llvm::FunctionCallee callee, llvm::ArrayRef<llvm::Value *> args,
          llvm::BasicBlock *normalDest, llvm::BasicBlock *unwindDest) {
        if (unwindDest)
          builder.CreateInvoke(callee, normalDest, unwindDest, args);
        else {
          builder.CreateCall(callee, args);
          if (normalDest)
            builder.CreateBr(normalDest);
        }
      };
  auto makeFieldStep = [&](unsigned fieldIdx) -> Step {
    Type ftype = fieldType(valueType, fieldIdx);
    auto *childGlue = dropGlue(ftype);
    const bool wideParent =
        types.pointerMetadata(valueType) != PointerMetadata::None;
    std::uint64_t falign = alignment(valueType);
    std::uint64_t offset = fieldOffset(valueType, fieldIdx);
    if (offset)
      falign = std::min(falign, offset & (~offset + 1));
    bool needReloc = types.isSized(ftype) && falign < alignment(ftype);
    return Step{
        true, [=, this](llvm::Value *unw, llvm::BasicBlock *normalDest,
                        llvm::BasicBlock *unwindDest) {
          auto owner = valueType;
          auto *fptr = wideParent ? fieldAddress(addr, owner, fieldIdx)
                                  : fieldPointer(addr, owner, fieldIdx);
          if (needReloc) {
            auto *aligned = temporary(ftype);
            builder.CreateMemCpy(aligned, aligned->getAlign(), fptr,
                                 llvm::Align(falign), layout(ftype).size);
            fptr = aligned;
          }
          emitCallOrInvoke(childGlue, {fptr, unw}, normalDest, unwindDest);
        }};
  };
  auto emitSteps = [&](const std::vector<Step> &steps) {
    if (steps.empty()) {
      builder.CreateRetVoid();
      return;
    }
    if (freestanding) {
      for (const auto &step : steps)
        step.emit(unwinding, nullptr, nullptr);
      builder.CreateRetVoid();
      return;
    }
    if (steps.size() == 1 && steps[0].isDropGlue) {
      steps[0].emit(unwinding, nullptr, nullptr);
      builder.CreateRetVoid();
      return;
    }
    auto *pointer = builder.getPtrTy();
    auto *excType =
        llvm::StructType::get(context, {pointer, builder.getInt32Ty()});
    if (!fn->hasPersonalityFn())
      fn->setPersonalityFn(llvm::cast<llvm::Constant>(
          module
              .getOrInsertFunction(
                  "__gxx_personality_v0",
                  llvm::FunctionType::get(builder.getInt32Ty(), true))
              .getCallee()));
    auto *excSlot = temporary(excType);
    std::size_t m = steps.size();
    std::vector<llvm::BasicBlock *> normal(m + 1);
    for (std::size_t i = 0; i < m; ++i)
      normal[i] = llvm::BasicBlock::Create(context, "step", fn);
    normal[m] = llvm::BasicBlock::Create(context, "done", fn);
    auto *abortDirect = llvm::BasicBlock::Create(context, "abort.direct", fn);
    llvm::BasicBlock *abortLpad = nullptr;
    std::vector<llvm::BasicBlock *> unw(m, nullptr);
    llvm::BasicBlock *unwDone = nullptr;
    if (m > 1) {
      abortLpad = llvm::BasicBlock::Create(context, "abort.lpad", fn);
      for (std::size_t i = 1; i < m; ++i)
        unw[i] = llvm::BasicBlock::Create(context, "unw", fn);
      unwDone = llvm::BasicBlock::Create(context, "unw.done", fn);
    }
    builder.CreateBr(normal[0]);
    for (std::size_t i = 0; i < m; ++i) {
      auto *lpad = llvm::BasicBlock::Create(context, "lpad", fn);
      builder.SetInsertPoint(normal[i]);
      steps[i].emit(unwinding, normal[i + 1], lpad);
      builder.SetInsertPoint(lpad);
      auto *exc = builder.CreateLandingPad(excType, 0);
      exc->setCleanup(true);
      auto *already = builder.CreateICmpNE(unwinding, builder.getInt32(0));
      if (i + 1 == m) {
        auto *rethrow = llvm::BasicBlock::Create(context, "rethrow", fn);
        builder.CreateCondBr(already, abortDirect, rethrow);
        builder.SetInsertPoint(rethrow);
        builder.CreateResume(exc);
      } else {
        auto *beginUnw = llvm::BasicBlock::Create(context, "begin.unw", fn);
        builder.CreateCondBr(already, abortDirect, beginUnw);
        builder.SetInsertPoint(beginUnw);
        builder.CreateStore(exc, excSlot);
        builder.CreateCall(
            runtime("mettle_rt_unwind_begin", builder.getVoidTy(), {}));
        builder.CreateBr(unw[i + 1]);
      }
    }
    if (m > 1) {
      for (std::size_t i = 1; i < m; ++i) {
        builder.SetInsertPoint(unw[i]);
        steps[i].emit(builder.getInt32(1), i + 1 < m ? unw[i + 1] : unwDone,
                      abortLpad);
      }
      builder.SetInsertPoint(unwDone);
      builder.CreateCall(
          runtime("mettle_rt_unwind_end", builder.getVoidTy(), {}));
      builder.CreateResume(builder.CreateLoad(excType, excSlot));
      builder.SetInsertPoint(abortLpad);
      builder.CreateLandingPad(excType, 1)
          ->addClause(llvm::ConstantPointerNull::get(pointer));
      builder.CreateCall(
          runtime("mettle_rt_unwind_failed", builder.getVoidTy(), {}));
      builder.CreateUnreachable();
    }
    builder.SetInsertPoint(abortDirect);
    builder.CreateCall(
        runtime("mettle_rt_unwind_failed", builder.getVoidTy(), {}));
    builder.CreateUnreachable();
    builder.SetInsertPoint(normal[m]);
    builder.CreateRetVoid();
  };

  if (nativeAction == NativeCleanup::RefRelease ||
      nativeAction == NativeCleanup::RefMutRelease) {
    auto *counter = load(types.product(valueType).fields[0].type, addr,
                         llvm::Align(alignment(valueType)));
    auto *count = builder.CreateLoad(builder.getInt64Ty(), counter);
    builder.CreateStore(nativeAction == NativeCleanup::RefRelease
                            ? builder.CreateSub(count, builder.getInt64(1))
                            : builder.CreateAdd(count, builder.getInt64(1)),
                        counter);
  } else if (nativeAction == NativeCleanup::VaListEnd) {
    builder.CreateCall(
        llvm::Intrinsic::getOrInsertDeclaration(&module, llvm::Intrinsic::vaend,
                                                {builder.getPtrTy()}),
        {addr});
  }

  std::vector<Step> prefixSteps;
  if (isCoroutine) {
    auto *coroUnwind = coroutine(valueType).unwind();
    prefixSteps.push_back(Step{
        false, [=](llvm::Value *unw, llvm::BasicBlock *normalDest,
                   llvm::BasicBlock *unwindDest) {
          emitCallOrInvoke(coroUnwind, {addr, unw}, normalDest, unwindDest);
        }});
  }
  if (destructor >= 0) {
    auto parameter = program.functions[destructor].locals[0].type;
    auto *dtorFn = functions[destructor];
    prefixSteps.push_back(Step{
        false, [=, this](llvm::Value * /*unw*/, llvm::BasicBlock *normalDest,
                         llvm::BasicBlock *unwindDest) {
          llvm::Value *self = addr;
          if (types.isProduct(parameter) &&
              types.product(parameter).kind == AggregateKind::Pin) {
            auto *storage = temporary(parameter);
            builder.CreateStore(construct(parameter, {self}), storage);
            self = storage;
          }
          emitCallOrInvoke(dtorFn, {self}, normalDest, unwindDest);
        }});
  }
  if (isSlice) {
    auto element = types.slice(valueType).element;
    auto foundDrop =
        std::find_if(program.dynamicDropFunctions.begin(),
                     program.dynamicDropFunctions.end(),
                     [&](const auto &e) { return e.first == element; });
    if (foundDrop != program.dynamicDropFunctions.end()) {
      auto *dynFn = functions.at(static_cast<std::size_t>(foundDrop->second));
      prefixSteps.push_back(Step{
          false, [=, this](llvm::Value * /*unw*/, llvm::BasicBlock *normalDest,
                           llvm::BasicBlock *unwindDest) {
            auto *handle = builder.CreateAlignedLoad(viewType(valueType), addr,
                                                     llvm::Align(1));
            auto *data = builder.CreateExtractValue(handle, 0);
            auto *count = builder.CreateExtractValue(handle, 1);
            emitCallOrInvoke(dynFn, {data, count}, normalDest, unwindDest);
          }});
    }
  }

  if (!skipFields && types.isSum(valueType)) {
    const auto &sum = types.product(valueType);
    std::vector<std::pair<unsigned, std::vector<unsigned>>> droppableVariants;
    for (unsigned v = 0; v < sum.variants.size(); ++v) {
      std::vector<unsigned> fs;
      for (auto fieldIdx : sum.variants[v].fields)
        if (needsDrop(sum.fields[fieldIdx].type))
          fs.push_back(fieldIdx);
      if (!fs.empty())
        droppableVariants.push_back({v, std::move(fs)});
    }
    if (droppableVariants.empty()) {
      emitSteps(prefixSteps);
      builder.restoreIP(saved);
      return fn;
    }
    llvm::Function *payloadFn = nullptr;
    if (!prefixSteps.empty()) {
      payloadFn =
          llvm::Function::Create(fnType, llvm::GlobalValue::InternalLinkage,
                                 "mettle.drop.payload." + ordinal, &module);
      prefixSteps.push_back(Step{
          true, [=](llvm::Value *unw, llvm::BasicBlock *normalDest,
                    llvm::BasicBlock *unwindDest) {
            emitCallOrInvoke(payloadFn, {addr, unw}, normalDest, unwindDest);
          }});
      emitSteps(prefixSteps);
      auto *pEntry = llvm::BasicBlock::Create(context, "entry", payloadFn);
      builder.SetInsertPoint(pEntry);
      fn = payloadFn;
      addr = payloadFn->getArg(0);
      unwinding = payloadFn->getArg(1);
    }
    auto *tag = enumTag(valueType, addr);
    auto *done = llvm::BasicBlock::Create(context, "sum.done", fn);
    auto *sw = builder.CreateSwitch(tag, done, droppableVariants.size());
    for (const auto &[v, fs] : droppableVariants) {
      auto *vbb =
          llvm::BasicBlock::Create(context, "v." + std::to_string(v), fn);
      sw->addCase(builder.getInt32(v), vbb);
      builder.SetInsertPoint(vbb);
      std::vector<Step> vsteps;
      vsteps.reserve(fs.size());
      for (auto fieldIdx : fs)
        vsteps.push_back(makeFieldStep(fieldIdx));
      emitSteps(vsteps);
    }
    builder.SetInsertPoint(done);
    builder.CreateRetVoid();
    builder.restoreIP(saved);
    return dropGlues.at(valueType.index());
  }

  if (!skipFields) {
    const auto &fields = types.product(valueType).fields;
    for (unsigned i = 0; i < fields.size(); ++i)
      if (needsDrop(fields[i].type))
        prefixSteps.push_back(makeFieldStep(i));
  }
  emitSteps(prefixSteps);
  builder.restoreIP(saved);
  return fn;
}

void CleanupFrame::drop(unsigned node) {
  auto &builder = lowering.builder;
  const auto &entry = nodes[node];
  const auto &types = *lowering.program.types;
  const bool useGlue =
      entry.children.empty() && lowering.needsDrop(entry.type) &&
      (!types.isProduct(entry.type) ||
       entry.destructor == types.product(entry.type).destructor);
  if (useGlue) {
    auto *function = builder.GetInsertBlock()->getParent();
    auto *destroy =
        llvm::BasicBlock::Create(lowering.context, "drop", function);
    auto *next = llvm::BasicBlock::Create(lowering.context, "next", function);
    builder.CreateCondBr(
        builder.CreateLoad(builder.getInt1Ty(), field(entry.flag)), destroy,
        next);
    builder.SetInsertPoint(destroy);
    if (entry.relocation >= 0) {
      auto *relocate =
          llvm::BasicBlock::Create(lowering.context, "relocate", function);
      auto *ready =
          llvm::BasicBlock::Create(lowering.context, "aligned", function);
      builder.CreateCondBr(
          builder.CreateLoad(builder.getInt1Ty(), field(entry.relocatedFlag)),
          ready, relocate);
      builder.SetInsertPoint(relocate);
      builder.CreateMemCpy(
          field(entry.relocation), llvm::Align(lowering.alignment(entry.type)),
          nodeAddress(node), llvm::Align(1), lowering.layout(entry.type).size);
      builder.CreateStore(builder.getTrue(), field(entry.relocatedFlag));
      builder.CreateBr(ready);
      builder.SetInsertPoint(ready);
    }
    builder.CreateStore(builder.getFalse(), field(entry.flag));
    auto *unwinding = function->arg_size() > 1
                          ? static_cast<llvm::Value *>(function->getArg(1))
                          : builder.getInt32(0);
    builder.CreateCall(lowering.dropGlue(entry.type),
                       {nodeAddress(node), unwinding});
    builder.CreateBr(next);
    builder.SetInsertPoint(next);
    return;
  }
  const bool coroutine =
      types.isProduct(entry.type) &&
      types.product(entry.type).kind == AggregateKind::Coroutine;
  const bool dynamicDrop = types.isSlice(entry.type) &&
                           types.needsDrop(types.slice(entry.type).element);
  if (entry.relocation < 0 && entry.destructor < 0 &&
      entry.nativeAction == NativeCleanup::None && !coroutine && !dynamicDrop &&
      (!types.isSum(entry.type) || entry.children.empty())) {
    builder.CreateStore(builder.getFalse(), field(entry.flag));
    for (auto child : entry.children)
      drop(child);
    return;
  }
  auto *function = builder.GetInsertBlock()->getParent();
  auto *destroy = llvm::BasicBlock::Create(lowering.context, "drop", function);
  auto *next = llvm::BasicBlock::Create(lowering.context, "next", function);
  builder.CreateCondBr(
      builder.CreateLoad(builder.getInt1Ty(), field(entry.flag)), destroy,
      next);
  builder.SetInsertPoint(destroy);
  if (entry.relocation >= 0) {
    auto *relocate =
        llvm::BasicBlock::Create(lowering.context, "relocate", function);
    auto *ready =
        llvm::BasicBlock::Create(lowering.context, "aligned", function);
    builder.CreateCondBr(
        builder.CreateLoad(builder.getInt1Ty(), field(entry.relocatedFlag)),
        ready, relocate);
    builder.SetInsertPoint(relocate);
    // The aligned copy lives in the unwind frame, including after this
    // destructor panics and cleanup resumes with its remaining fields.
    builder.CreateMemCpy(
        field(entry.relocation), llvm::Align(lowering.alignment(entry.type)),
        nodeAddress(node), llvm::Align(1), lowering.layout(entry.type).size);
    builder.CreateStore(builder.getTrue(), field(entry.relocatedFlag));
    builder.CreateBr(ready);
    builder.SetInsertPoint(ready);
  }
  // A whole sum may have changed variant through a borrow since its flags were
  // derived, so its payload flags are re-derived from the current tag.
  if (lowering.program.types->isSum(entry.type))
    initialize(node, builder.getTrue());
  // Re-entry after a panic must never repeat an already-started destructor.
  builder.CreateStore(builder.getFalse(), field(entry.flag));
  if (entry.nativeAction == NativeCleanup::RefRelease ||
      entry.nativeAction == NativeCleanup::RefMutRelease) {
    auto *counter = lowering.load(
        lowering.program.types->product(entry.type).fields[0].type,
        nodeAddress(node), llvm::Align(lowering.alignment(entry.type)));
    auto *count = builder.CreateLoad(builder.getInt64Ty(), counter);
    builder.CreateStore(entry.nativeAction == NativeCleanup::RefRelease
                            ? builder.CreateSub(count, builder.getInt64(1))
                            : builder.CreateAdd(count, builder.getInt64(1)),
                        counter);
  } else if (entry.nativeAction == NativeCleanup::VaListEnd) {
    builder.CreateCall(
        llvm::Intrinsic::getOrInsertDeclaration(
            &lowering.module, llvm::Intrinsic::vaend, {builder.getPtrTy()}),
        {nodeAddress(node)});
  }
  if (coroutine) {
    // Dropping a state drops whatever its body frame still owns, at any
    // suspension point; the frame's flags make this exact.
    auto *unwinding = function->arg_size() > 1
                          ? static_cast<llvm::Value *>(function->getArg(1))
                          : builder.getInt32(0);
    builder.CreateCall(lowering.coroutine(entry.type).unwind(),
                       {nodeAddress(node), unwinding});
  }
  if (entry.destructor >= 0) {
    auto parameter =
        lowering.program.functions[entry.destructor].locals[0].type;
    auto *self = nodeAddress(node);
    if (lowering.program.types->isProduct(parameter) &&
        lowering.program.types->product(parameter).kind == AggregateKind::Pin) {
      auto *storage = lowering.temporary(parameter);
      builder.CreateStore(lowering.construct(parameter, {self}), storage);
      self = storage;
    }
    builder.CreateCall(lowering.functions[entry.destructor], {self});
  }
  if (dynamicDrop) {
    auto element = types.slice(entry.type).element;
    auto drop =
        std::find_if(lowering.program.dynamicDropFunctions.begin(),
                     lowering.program.dynamicDropFunctions.end(),
                     [&](const auto &entry) { return entry.first == element; });
    if (drop != lowering.program.dynamicDropFunctions.end()) {
      auto *handle = builder.CreateAlignedLoad(
          lowering.viewType(entry.type), nodeAddress(node), llvm::Align(1));
      auto *data = builder.CreateExtractValue(handle, 0);
      auto *count = builder.CreateExtractValue(handle, 1);
      builder.CreateCall(
          lowering.functions.at(static_cast<std::size_t>(drop->second)),
          {data, count});
    }
  }
  builder.CreateBr(next);
  builder.SetInsertPoint(next);
  for (auto child : entry.children)
    drop(child);
}

llvm::Function *CleanupFrame::dropCallback(unsigned node) {
  if (auto found = drops.find(node); found != drops.end())
    return found->second;
  auto saved = lowering.builder.saveIP();
  auto *savedFrame = frame;
  auto *callback = lowering.callback(name + ".drop", true);
  if (auto *family = bodyFunction->getMetadata("mettle.codegen.family"))
    callback->setMetadata("mettle.codegen.family", family);
  drops[node] = callback;
  frame = callback->getArg(0);
  lowering.builder.SetInsertPoint(
      llvm::BasicBlock::Create(lowering.context, "entry", callback));
  drop(node);
  lowering.builder.CreateRetVoid();
  frame = savedFrame;
  lowering.builder.restoreIP(saved);
  return callback;
}

void CleanupFrame::callDrop(unsigned node, llvm::Value *unwinding) {
  auto &builder = lowering.builder;
  const auto &entry = nodes[node];
  const auto &types = *lowering.program.types;
  if (entry.children.empty() && entry.relocation < 0 &&
      lowering.needsDrop(entry.type) &&
      (!types.isProduct(entry.type) ||
       entry.destructor == types.product(entry.type).destructor)) {
    auto *function = builder.GetInsertBlock()->getParent();
    auto *destroy =
        llvm::BasicBlock::Create(lowering.context, "drop", function);
    auto *next = llvm::BasicBlock::Create(lowering.context, "next", function);
    builder.CreateCondBr(
        builder.CreateLoad(builder.getInt1Ty(), field(entry.flag)), destroy,
        next);
    builder.SetInsertPoint(destroy);
    builder.CreateStore(builder.getFalse(), field(entry.flag));
    builder.CreateCall(lowering.dropGlue(entry.type),
                       {nodeAddress(node), unwinding});
    builder.CreateBr(next);
    builder.SetInsertPoint(next);
    return;
  }
  if (lowering.freestanding) {
    builder.CreateCall(dropCallback(node), {frame, unwinding});
    return;
  }
  builder.CreateCall(lowering.runtime("mettle_rt_cleanup", builder.getVoidTy(),
                                      {builder.getPtrTy(), builder.getPtrTy(),
                                       builder.getInt32Ty()}),
                     {frame, dropCallback(node), unwinding});
}

std::vector<unsigned> CleanupFrame::cleanupOrder() const {
  std::vector<unsigned> order;
  for (unsigned i = 0; i < roots.size(); ++i)
    if (roots[i].local < 0 && !roots[i].indirect)
      order.push_back(i);
  for (int node : plan.unwind)
    order.push_back(nodes[planNodes[node]].root);
  return order;
}

void CleanupFrame::emitReplacement(Replacement &replacement) {
  auto &builder = lowering.builder;
  replacement.destroy = dropCallback(replacement.destination);
  replacement.install = lowering.callback(name + ".install");
  frame = replacement.install->getArg(0);
  builder.SetInsertPoint(
      llvm::BasicBlock::Create(lowering.context, "entry", replacement.install));
  const auto &pending = roots[replacement.pending];
  auto *destination =
      builder.CreateLoad(builder.getPtrTy(), field(replacement.pointer));
  auto *value = lowering.load(pending.type, field(pending.field),
                              llvm::Align(lowering.alignment(pending.type)));
  lowering.store(pending.type, value, destination, llvm::Align(1));
  set(pending.node, false);
  set(replacement.destination, true);
  updateParents(replacement.destination);
  builder.CreateRetVoid();
  replacement.install->addFnAttr(llvm::Attribute::NoUnwind);
}

void CleanupFrame::emitCallbacks() {
  callbacksEmitted = true;
  auto saved = lowering.builder.saveIP();
  for (auto &replacement : replacements)
    emitReplacement(replacement);
  auto order = cleanupOrder();
  if (order.empty() && !source.coroutine && source.abi != "C" &&
      source.abi != "system") {
    cleanupFunction->eraseFromParent();
    cleanupFunction = nullptr;
  } else {
    frame = cleanupFunction->getArg(0);
    lowering.builder.SetInsertPoint(
        llvm::BasicBlock::Create(lowering.context, "entry", cleanupFunction));
    for (auto root : order)
      callDrop(roots[root].node, cleanupFunction->getArg(1));
    lowering.builder.CreateRetVoid();
  }
  frame = bodyFunction->getArg(0);
  lowering.builder.restoreIP(saved);
}

llvm::Value *CleanupFrame::callerLocation() {
  if (!source.trackCaller)
    llvm::report_fatal_error(
        "caller location requested from an untracked frame");
  return lowering.builder.CreateLoad(lowering.builder.getPtrTy(),
                                     field(callerField));
}

llvm::Value *CleanupFrame::createWrapper() {
  auto &builder = lowering.builder;
  builder.SetInsertPoint(
      llvm::BasicBlock::Create(lowering.context, "entry", wrapper));
  frame = builder.CreateAlloca(frameType, nullptr, "frame");
  llvm::cast<llvm::AllocaInst>(frame)->setAlignment(
      llvm::Align(frameAlignment));
  clearFlags();
  if (source.trackCaller)
    builder.CreateStore(
        wrapper->getArg(source.parameters + (source.variadicCursor >= 0)),
        field(callerField));
  if (source.variadicCursor >= 0) {
    auto *cursor = field(localFields[source.variadicCursor]);
    builder.CreateStore(llvm::Constant::getNullValue(lowering.layoutType(
                            source.locals[source.variadicCursor].type)),
                        cursor);
    builder.CreateCall(
        llvm::Intrinsic::getOrInsertDeclaration(
            &lowering.module, llvm::Intrinsic::vacopy, {builder.getPtrTy()}),
        {cursor, wrapper->getArg(source.parameters)});
    // The incoming cursor belongs to the physical entry that va_start it, which
    // also ends it once this call returns; the frame owns only the copy.
    if (locals[source.variadicCursor] != std::numeric_limits<unsigned>::max())
      set(roots[locals[source.variadicCursor]].node, true);
  }
  for (unsigned i = 0; i < source.parameters; ++i) {
    if (source.locals[i].mode == ParameterMode::Read ||
        source.locals[i].mode == ParameterMode::Mut)
      builder.CreateStore(wrapper->getArg(i), field(localFields[i]));
    else
      lowering.store(source.locals[i].type, wrapper->getArg(i),
                     field(localFields[i]),
                     llvm::Align(lowering.alignment(source.locals[i].type)));
    if (locals[i] != std::numeric_limits<unsigned>::max())
      set(roots[locals[i]].node, true);
  }
  bindStatics();
  auto *outerFrame = frame;
  if (lowering.freestanding || !cleanupFunction)
    builder.CreateCall(bodyFunction, {frame});
  else if (source.abi == "C" || source.abi == "system")
    builder.CreateCall(lowering.runtime("mettle_rt_run_c", builder.getVoidTy(),
                                        {builder.getPtrTy(), builder.getPtrTy(),
                                         builder.getPtrTy()}),
                       {frame, bodyFunction, cleanupFunction});
  else
    runWithCleanup();
  finishWrapper(outerFrame);
  frame = bodyFunction->getArg(0);
  return outerFrame;
}
// The body is an ordinary call; a panic leaving it runs the cleanup callback
// on the frame from a landing pad and continues propagating. Direct calls let
// the optimizer inline both callbacks and keep the frame out of memory.
void CleanupFrame::runWithCleanup() {
  auto &builder = lowering.builder;
  auto &context = lowering.context;
  auto *function = builder.GetInsertBlock()->getParent();
  auto *pointer = builder.getPtrTy();
  function->setPersonalityFn(llvm::cast<llvm::Constant>(
      lowering.module
          .getOrInsertFunction(
              "__gxx_personality_v0",
              llvm::FunctionType::get(builder.getInt32Ty(), true))
          .getCallee()));
  auto *done = llvm::BasicBlock::Create(context, "run.done", function);
  auto *unwinding = llvm::BasicBlock::Create(context, "run.unwind", function);
  auto *failed = llvm::BasicBlock::Create(context, "run.failed", function);
  auto *exception =
      llvm::StructType::get(context, {pointer, builder.getInt32Ty()});
  builder.CreateInvoke(bodyFunction, done, unwinding, {frame});
  builder.SetInsertPoint(unwinding);
  auto *pad = builder.CreateLandingPad(exception, 0);
  pad->setCleanup(true);
  builder.CreateCall(
      lowering.runtime("mettle_rt_unwind_begin", builder.getVoidTy(), {}));
  auto *resume = llvm::BasicBlock::Create(context, "run.resume", function);
  builder.CreateInvoke(cleanupFunction, resume, failed,
                       {frame, builder.getInt32(1)});
  builder.SetInsertPoint(failed);
  builder.CreateLandingPad(exception, 1)
      ->addClause(llvm::Constant::getNullValue(pointer));
  builder.CreateCall(
      lowering.runtime("mettle_rt_unwind_failed", builder.getVoidTy(), {}));
  builder.CreateUnreachable();
  builder.SetInsertPoint(resume);
  builder.CreateCall(
      lowering.runtime("mettle_rt_unwind_end", builder.getVoidTy(), {}));
  builder.CreateResume(pad);
  builder.SetInsertPoint(done);
}
void CleanupFrame::clearFlags() {
  auto &builder = lowering.builder;
  for (const auto &node : nodes) {
    builder.CreateStore(builder.getFalse(), field(node.flag));
    if (node.relocation >= 0)
      builder.CreateStore(builder.getFalse(), field(node.relocatedFlag));
  }
}
void CleanupFrame::bindStatics() {
  for (std::size_t i = 0; i < source.locals.size(); ++i)
    if (source.locals[i].storage == StorageDuration::Static) {
      lowering.builder.CreateStore(
          lowering.statics.at(source.locals[i].staticIndex),
          field(localFields[i]));
      if (locals[i] != std::numeric_limits<unsigned>::max())
        set(roots[locals[i]].node, true);
    }
}
// The unstarted state owns only the environment; it may be moved until it
// is first resumed, after which it is pinned.
void CleanupFrame::startCoroutine(llvm::Value *state,
                                  llvm::Value *environment) {
  auto *saved = frame;
  frame = state;
  clearFlags();
  lowering.builder.CreateStore(lowering.builder.getInt32(0), field(stateField));
  if (source.parameters == 1) {
    lowering.store(source.locals[0].type, environment, field(localFields[0]),
                   llvm::Align(lowering.alignment(source.locals[0].type)));
    if (locals[0] != std::numeric_limits<unsigned>::max())
      set(roots[locals[0]].node, true);
  }
  bindStatics();
  frame = saved;
}
llvm::Value *CleanupFrame::resumeCoroutine(llvm::Value *state,
                                           llvm::Value *context,
                                           Type optional) {
  auto &builder = lowering.builder;
  auto *saved = frame;
  frame = state;
  builder.CreateStore(context, field(contextField));
  if (lowering.freestanding || nodes.empty())
    builder.CreateCall(bodyFunction, {frame});
  else
    builder.CreateCall(lowering.runtime("mettle_rt_run", builder.getVoidTy(),
                                        {builder.getPtrTy(), builder.getPtrTy(),
                                         builder.getPtrTy()}),
                       {frame, bodyFunction, cleanupFunction});
  auto *function = builder.GetInsertBlock()->getParent();
  auto *ready = llvm::BasicBlock::Create(lowering.context, "ready", function);
  auto *pending =
      llvm::BasicBlock::Create(lowering.context, "pending", function);
  auto *join = llvm::BasicBlock::Create(lowering.context, "resumed", function);
  builder.CreateCondBr(
      builder.CreateICmpEQ(
          builder.CreateLoad(builder.getInt32Ty(), field(stateField)),
          builder.getInt32(complete)),
      ready, pending);
  builder.SetInsertPoint(ready);
  auto *value = lowering.variant(
      optional, 1,
      {lowering.load(source.result, field(resultField),
                     llvm::Align(lowering.alignment(source.result)))});
  auto *readyEnd = builder.GetInsertBlock();
  builder.CreateBr(join);
  builder.SetInsertPoint(pending);
  auto *none = lowering.variant(optional, 0, {});
  auto *pendingEnd = builder.GetInsertBlock();
  builder.CreateBr(join);
  builder.SetInsertPoint(join);
  auto *result = builder.CreatePHI(value->getType(), 2);
  result->addIncoming(value, readyEnd);
  result->addIncoming(none, pendingEnd);
  frame = saved;
  return result;
}
llvm::Value *CleanupFrame::variadicContext() {
  return field(localFields[source.variadicCursor]);
}

void CleanupFrame::finishWrapper(llvm::Value *outerFrame) {
  frame = outerFrame;
  if (source.result == Type::Never)
    lowering.builder.CreateUnreachable();
  else if (source.result == Type::Unit)
    lowering.builder.CreateRetVoid();
  else if (lowering.indirect(source.result)) {
    lowering.builder.CreateMemCpy(
        wrapper->getArg(wrapper->arg_size() - 1),
        llvm::Align(lowering.alignment(source.result)), field(resultField),
        llvm::Align(lowering.alignment(source.result)),
        lowering.layout(source.result).size);
    lowering.builder.CreateRetVoid();
  } else
    lowering.builder.CreateRet(
        lowering.load(source.result, field(resultField),
                      llvm::Align(lowering.alignment(source.result))));
}

void CleanupFrame::store(const ir::Instruction &instruction,
                         llvm::Value *value) {
  auto &builder = lowering.builder;
  if (auto found = replacementIndices.find(&instruction);
      found != replacementIndices.end()) {
    auto &replacement = replacements[found->second];
    builder.CreateStore(address(instruction.place), field(replacement.pointer));
    const auto &root = roots[nodes[replacement.destination].root];
    if (root.indirect && root.local < 0) {
      builder.CreateStore(address(root.place), field(root.field));
      set(root.node, true);
    }
    if (lowering.freestanding) {
      builder.CreateCall(replacement.destroy, {frame, builder.getInt32(0)});
      builder.CreateCall(replacement.install, {frame});
    } else
      builder.CreateCall(
          lowering.runtime(
              "mettle_rt_replace", builder.getVoidTy(),
              {builder.getPtrTy(), builder.getPtrTy(), builder.getPtrTy()}),
          {frame, replacement.destroy, replacement.install});
  } else {
    lowering.store(instruction.operands[0].type, value,
                   address(instruction.place), alignment(instruction.place));
    if (instruction.op == ir::Op::Store)
      consume(instruction.operands[0]);
    auto node = placeNode(instruction.place);
    if (node != std::numeric_limits<unsigned>::max()) {
      set(node, true);
      updateParents(node);
    }
  }
}

void CleanupFrame::scopeExit(int scope) {
  if (!sharedScopeExits.empty())
    if (auto *callback = sharedScopeExits[scope]) {
      auto &builder = lowering.builder;
      if (callback->empty()) {
        auto saved = builder.saveIP();
        auto *savedFrame = frame;
        frame = callback->getArg(0);
        builder.SetInsertPoint(
            llvm::BasicBlock::Create(lowering.context, "entry", callback));
        emitScopeExit(scope);
        builder.CreateRetVoid();
        frame = savedFrame;
        builder.restoreIP(saved);
      }
      builder.CreateCall(callback, {frame});
      return;
    }
  emitScopeExit(scope);
}

void CleanupFrame::emitScopeExit(int scope) {
  auto &builder = lowering.builder;
  for (int node : plan.scopes.at(scope)) {
    auto place = planNodes[node];
    if (lowering.freestanding) {
      callDrop(place, builder.getInt32(0));
      continue;
    }
    auto *function = builder.GetInsertBlock()->getParent();
    auto *active =
        llvm::BasicBlock::Create(lowering.context, "scope.drop", function);
    auto *next =
        llvm::BasicBlock::Create(lowering.context, "scope.next", function);
    builder.CreateCondBr(hasLiveDrop(place), active, next);
    builder.SetInsertPoint(active);
    auto *unwinding = builder.CreateCall(
        lowering.runtime("mettle_rt_panicking", builder.getInt32Ty(), {}));
    callDrop(place, unwinding);
    builder.CreateBr(next);
    builder.SetInsertPoint(next);
  }
}
void CleanupFrame::dropPlace(const Place &place) {
  auto node = placeNode(place);
  if (node == std::numeric_limits<unsigned>::max())
    return;
  const auto &root = roots[nodes[node].root];
  if (root.indirect && root.local < 0)
    lowering.builder.CreateStore(address(place), field(root.field));
  set(node, true);
  llvm::Value *unwinding = lowering.builder.getInt32(0);
  if (!lowering.freestanding)
    unwinding = lowering.builder.CreateCall(lowering.runtime(
        "mettle_rt_panicking", lowering.builder.getInt32Ty(), {}));
  callDrop(node, unwinding);
}

void CleanupFrame::returnValue(ir::Value value, llvm::Value *result) {
  if (source.result != Type::Unit && source.result != Type::Never) {
    lowering.store(source.result, result, field(resultField),
                   llvm::Align(lowering.alignment(source.result)));
    consume(value);
  }
  lowering.builder.CreateRetVoid();
}
} // namespace mettle::backend
