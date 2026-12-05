#include "analysis/loans.h"
#include "analysis/origins.h"
#include "support/limits.h"
#include <algorithm>
#include <atomic>
#include <iterator>
#include <map>
#include <optional>
#include <ranges>
#include <set>
#include <stdexcept>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

namespace mettle::analysis {
namespace {
void join(Origins &a, const Origins &b) { a.insert(b.begin(), b.end()); }
void check(const ir::Function &function, const ir::Program &program,
           const OriginInfo &info, Diagnostics &diagnostics) {
  if (function.blocks.empty())
    return;
  auto overlapping = [&](const Place &first, const Place &second) {
    auto root = first.root >= 0 ? std::int64_t{first.root}
                                : -std::int64_t{first.root} - 1;
    if (root < 0 || static_cast<std::size_t>(root) >= function.locals.size())
      return overlaps(first, second);
    return overlaps(*program.types, function.locals[root].type, first, second);
  };
  auto overlapsLoans = [&](const Loan &first, const Loan &second) {
    if ((first.targets.empty() && first.frozen.empty()) ||
        (second.targets.empty() && second.frozen.empty()))
      return true;
    auto overlapsTargets = [&](const std::set<Target> &left,
                               const std::set<Target> &right) {
      for (const auto &a : left)
        for (const auto &b : right)
          if (a.place.root == b.place.root)
            return true;
      return false;
    };
    return overlapsTargets(first.targets, second.targets) ||
           overlapsTargets(first.targets, second.frozen) ||
           overlapsTargets(first.frozen, second.targets) ||
           overlapsTargets(first.frozen, second.frozen);
  };
  std::set<std::tuple<std::size_t, std::size_t, SourceId>> reported;
  for (const auto &[sources, span] : info.escapes) {
    // One report per escaping store, however many local loans back it.
    const auto escapes = [&] {
      for (auto id : ancestors(sources, info.loans))
        for (const auto &target : info.loans.at(id).targets)
          if (target.place.root >= 0 &&
              function.locals[target.place.root].storage !=
                  StorageDuration::Static)
            return true;
      return false;
    }();
    if (escapes && reported.emplace(span.begin, span.end, span.source).second)
      diagnostics.error(
          "ownership", span,
          "cannot store a view of local storage into caller-owned storage");
  }
  const auto count = function.blocks.size();
  std::vector<std::vector<int>> successors(count), predecessors(count);
  std::vector<bool> reachable(count);
  std::vector<int> work{0};
  while (!work.empty()) {
    auto b = work.back();
    work.pop_back();
    if (reachable[b])
      continue;
    reachable[b] = true;
    const auto &exit = function.blocks[b].exit;
    if (ir::continues(exit.kind) || exit.kind == ir::Exit::Branch)
      successors[b].push_back(exit.first);
    if (exit.kind == ir::Exit::Branch)
      successors[b].push_back(exit.second);
    for (auto next : successors[b]) {
      predecessors[next].push_back(b);
      work.push_back(next);
    }
  }
  Origins external;
  for (const auto &[id, loan] : info.loans) {
    (void)loan;
    external.insert(id);
  }
  for (const auto &block : info.points)
    for (const auto &[instruction, point] : block)
      for (auto id : point.defines)
        external.erase(id);
  const auto order = reversePostorder(function);
  std::vector<std::set<int>> liveValues(count);
  bool changed;
  do {
    changed = false;
    for (auto b : std::views::reverse(order)) {
      if (!reachable[b])
        continue;
      std::set<int> live;
      auto use = [&](ir::Value value) {
        if (value.id >= 0 && !info.value(value.id).empty())
          live.insert(value.id);
      };
      for (auto next : successors[b]) {
        live.insert(liveValues[next].begin(), liveValues[next].end());
        for (const auto &instruction : function.blocks[next].instructions)
          if (instruction.op == ir::Op::Phi)
            for (std::size_t operand = 0; operand < instruction.operands.size();
                 ++operand)
              if (instruction.predecessors[operand] == static_cast<int>(b))
                use(instruction.operands[operand]);
      }
      use(function.blocks[b].exit.value);
      const auto &instructions = function.blocks[b].instructions;
      for (std::size_t i = instructions.size(); i-- > 0;) {
        const auto &instruction = instructions[i];
        live.erase(instruction.result.id);
        if (instruction.op != ir::Op::Phi)
          for (auto operand : instruction.operands)
            use(operand);
        if (instruction.op == ir::Op::IndirectCall)
          use(instruction.target);
      }
      if (liveValues[b] != live) {
        liveValues[b] = std::move(live);
        changed = true;
      }
    }
  } while (changed);
  std::vector<Origins> availableIn(count), availableOut(count), activeIn(count),
      activeOut(count);
  std::vector<Origins> heldIn(count);
  for (std::size_t b = 0; b < count; ++b) {
    auto &held = heldIn[b];
    held = external;
    join(held, info.storedIn[b]);
    for (auto value : liveValues[b])
      for (const auto &[path, sources] : info.value(value)) {
        (void)path;
        join(held, sources);
      }
    for (const auto &instruction : function.blocks[b].instructions)
      if (instruction.op == ir::Op::Phi)
        for (auto operand : instruction.operands)
          for (const auto &[path, sources] : info.value(operand.id)) {
            (void)path;
            join(held, sources);
          }
    held = ancestors(std::move(held), info.loans);
  }
  std::vector<Origins> pendingIn(count), pendingOut(count);
  do {
    changed = false;
    for (auto b : order) {
      if (!reachable[b])
        continue;
      Origins available = b == 0 ? external : Origins{}, active, pending;
      for (auto p : predecessors[b]) {
        join(available, availableOut[p]);
        join(active, activeOut[p]);
        join(pending, pendingOut[p]);
      }
      availableIn[b] = available;
      activeIn[b] = active;
      pendingIn[b] = pending;
      for (std::size_t i = 0; i < function.blocks[b].instructions.size(); ++i) {
        join(available, info.point(b, i).defines);
        const auto &instruction = function.blocks[b].instructions[i];
        if (instruction.op == ir::Op::ReserveMut)
          for (auto id : info.point(b, i).defines) {
            active.erase(id);
            pending.insert(id);
          }
        if (instruction.op == ir::Op::Activate)
          for (auto operand : instruction.operands)
            for (const auto &[path, sources] : info.value(operand.id)) {
              (void)path;
              join(active, sources);
              for (auto id : sources)
                pending.erase(id);
            }
      }
      if (availableOut[b] != available || activeOut[b] != active ||
          pendingOut[b] != pending)
        changed = true;
      availableOut[b] = std::move(available);
      activeOut[b] = std::move(active);
      pendingOut[b] = std::move(pending);
    }
  } while (changed);
  for (std::size_t b = 0; b < count; ++b) {
    Origins available;
    std::set_intersection(availableIn[b].begin(), availableIn[b].end(),
                          heldIn[b].begin(), heldIn[b].end(),
                          std::inserter(available, available.end()));
    availableIn[b] = std::move(available);
    availableOut[b] = availableIn[b];
    for (const auto &[instruction, point] : info.points[b])
      join(availableOut[b], point.defines);
  }
  struct ActivationState {
    std::size_t instruction;
    Origins active, pending;
  };
  std::vector<std::vector<ActivationState>> activations(count);
  for (std::size_t b = 0; b < count; ++b) {
    auto active = activeIn[b], pending = pendingIn[b];
    for (std::size_t i = 0; i < function.blocks[b].instructions.size(); ++i) {
      const auto &instruction = function.blocks[b].instructions[i];
      if (instruction.op != ir::Op::ReserveMut &&
          instruction.op != ir::Op::Activate)
        continue;
      if (instruction.op == ir::Op::ReserveMut)
        for (auto id : info.point(b, i).defines) {
          active.erase(id);
          pending.insert(id);
        }
      if (instruction.op == ir::Op::Activate)
        for (auto operand : instruction.operands)
          for (const auto &[path, sources] : info.value(operand.id)) {
            (void)path;
            join(active, sources);
            for (auto id : sources)
              pending.erase(id);
          }
      if (i + 1 < function.blocks[b].instructions.size())
        activations[b].push_back({i + 1, active, pending});
    }
  }
  std::vector<std::map<int, std::size_t>> definitionCounts(count);
  for (std::size_t b = 0; b < count; ++b)
    for (const auto &[instruction, point] : info.points[b])
      for (auto id : point.defines)
        ++definitionCounts[b][id];
  // Rebuild point availability backward from the fixed-point block output,
  // instead of copying a full loan set into a snapshot for every instruction.
  auto rewindAvailability = [&](Origins &available,
                                std::map<int, std::size_t> &remaining,
                                std::size_t b, std::size_t i) {
    for (auto id : info.point(b, i).defines) {
      auto found = remaining.find(id);
      if (found != remaining.end() && --found->second == 0 &&
          !availableIn[b].contains(id))
        available.erase(id);
    }
  };
  auto retainAvailable = [](Origins &live, const Origins &available) {
    auto loan = live.begin();
    auto candidate = available.begin();
    while (loan != live.end() && candidate != available.end()) {
      if (*loan < *candidate)
        loan = live.erase(loan);
      else if (*candidate < *loan)
        ++candidate;
      else {
        ++loan;
        ++candidate;
      }
    }
    live.erase(loan, live.end());
  };
  auto before = [&](Origins live, const Origins &available, std::size_t b,
                    std::size_t i, bool includeParents) {
    retainAvailable(live, available);
    for (auto id : info.point(b, i).defines)
      live.erase(id);
    join(live, info.point(b, i).uses);
    if (includeParents)
      return ancestors(std::move(live), info.loans);
    return live;
  };
  std::vector<Origins> inputs(count), outputs(count), directInputs(count),
      directOutputs(count);
  do {
    changed = false;
    for (auto b : std::views::reverse(order)) {
      if (!reachable[b])
        continue;
      Origins live = info.returns[b], direct = info.returns[b];
      for (auto next : successors[b]) {
        join(live, inputs[next]);
        join(direct, directInputs[next]);
      }
      outputs[b] = ancestors(live, info.loans);
      directOutputs[b] = direct;
      Origins available = availableOut[b];
      auto remaining = definitionCounts[b];
      for (std::size_t i = function.blocks[b].instructions.size(); i-- > 0;) {
        live = before(std::move(live), available, b, i, true);
        direct = before(std::move(direct), available, b, i, false);
        rewindAvailability(available, remaining, b, i);
        if (live.size() > limits::activeLoans) {
          diagnostics.error("limit", function.blocks[b].instructions[i].span,
                            "active loan limit exceeded");
          return;
        }
      }
      if (inputs[b] != live) {
        inputs[b] = std::move(live);
        changed = true;
      }
      if (directInputs[b] != direct) {
        directInputs[b] = std::move(direct);
        changed = true;
      }
    }
  } while (changed);
  for (std::size_t b = 0; b < count; ++b) {
    if (!reachable[b])
      continue;
    for (auto id : strongAncestors(info.returns[b], info.loans))
      for (const auto &target : info.loans.at(id).targets) {
        if (target.place.root >= 0 &&
            function.locals[target.place.root].storage ==
                StorageDuration::Static)
          continue;
        auto source = info.externalSources.find(target.place.root);
        if (source == info.externalSources.end() ||
            std::find(function.resultSources.begin(),
                      function.resultSources.end(),
                      static_cast<std::size_t>(source->second)) ==
                function.resultSources.end())
          diagnostics.error("ownership", function.blocks[b].exit.span,
                            "returned view escapes local storage or its "
                            "declared input sources");
      }
    auto live = outputs[b], direct = directOutputs[b];
    Origins available = availableOut[b];
    auto remaining = definitionCounts[b];
    auto activationState = activations[b].size();
    for (std::size_t i = function.blocks[b].instructions.size(); i-- > 0;) {
      while (activationState &&
             activations[b][activationState - 1].instruction > i)
        --activationState;
      const auto &active = activationState
                               ? activations[b][activationState - 1].active
                               : activeIn[b];
      const auto &pending = activationState
                                ? activations[b][activationState - 1].pending
                                : pendingIn[b];
      const auto &instruction = function.blocks[b].instructions[i];
      const auto &point = info.point(b, i);
      if (instruction.op == ir::Op::Call ||
          instruction.op == ir::Op::IndirectCall ||
          instruction.op == ir::Op::CatchCall)
        for (auto operand : instruction.operands)
          for (const auto &[path, sources] : info.value(operand.id)) {
            (void)path;
            for (auto id : sources)
              if (info.loans.at(id).reserved &&
                  (pending.contains(id) || !active.contains(id)))
                diagnostics.error("internal", instruction.span,
                                  "receiver reservation was not activated on "
                                  "every incoming path");
          }
      Origins current;
      for (auto id : live)
        if (available.contains(id))
          current.insert(id);
      Origins introduced;
      for (auto id : point.defines)
        if (direct.contains(id) && !availableIn[b].contains(id) &&
            remaining.at(id) == 1)
          introduced.insert(id);
      if (!introduced.empty()) {
        auto priorDirect = direct;
        for (auto id : introduced)
          priorDirect.erase(id);
        const auto createdAncestors = ancestors(introduced, info.loans);
        const auto retained = ancestors(priorDirect, info.loans);
        std::erase_if(current, [&](int id) {
          return createdAncestors.contains(id) && !retained.contains(id);
        });
      }
      bool activation = instruction.op == ir::Op::Activate;
      bool reservation = instruction.op == ir::Op::ReserveMut;
      bool read = instruction.op == ir::Op::Load ||
                  instruction.op == ir::Op::VariantTest ||
                  instruction.op == ir::Op::BorrowRead ||
                  instruction.op == ir::Op::ViewRead || reservation;
      read |= instruction.op == ir::Op::ArrayBorrowRead;
      read |= instruction.op == ir::Op::SliceBorrowRead;
      read |= instruction.op == ir::Op::EraseView &&
              program.types->view(instruction.result.type).mode ==
                  ParameterMode::Read;
      bool write = instruction.op == ir::Op::Move ||
                   instruction.op == ir::Op::DropPlace ||
                   instruction.op == ir::Op::Store ||
                   instruction.op == ir::Op::StorageWrite ||
                   instruction.op == ir::Op::BorrowMut ||
                   instruction.op == ir::Op::ViewMut || activation;
      write |= instruction.op == ir::Op::ArrayBorrowMut;
      write |= instruction.op == ir::Op::SliceBorrowMut;
      write |= instruction.op == ir::Op::ArrayTake;
      write |= instruction.op == ir::Op::EraseView &&
               program.types->view(instruction.result.type).mode ==
                   ParameterMode::Mut;
      read |= instruction.op == ir::Op::UnsizeView &&
              program.types->view(instruction.result.type).mode ==
                  ParameterMode::Read;
      write |= instruction.op == ir::Op::UnsizeView &&
               program.types->view(instruction.result.type).mode ==
                   ParameterMode::Mut;
      read |= instruction.op == ir::Op::ErasedUpcast &&
              program.types->view(instruction.result.type).mode ==
                  ParameterMode::Read;
      write |= instruction.op == ir::Op::ErasedUpcast &&
               program.types->view(instruction.result.type).mode ==
                   ParameterMode::Mut;
      auto targets = point.targets;
      Origins activating;
      if (activation) {
        for (auto operand : instruction.operands)
          for (const auto &[path, sources] : info.value(operand.id)) {
            (void)path;
            join(activating, sources);
          }
        for (auto id : activating) {
          if (!info.loans.at(id).reserved || active.contains(id)) {
            diagnostics.error("internal", instruction.span,
                              "invalid receiver reservation activation");
            continue;
          }
          targets.insert(info.loans.at(id).targets.begin(),
                         info.loans.at(id).targets.end());
          for (auto target : info.loans.at(id).frozen) {
            target.authority.insert(id);
            targets.insert(std::move(target));
          }
        }
      }
      bool conflict = false;
      bool exclusiveConflict = false;
      auto dynamicPayload = [&](const Origins &sources) {
        for (auto source : ancestors(sources, info.loans))
          if (info.loans.at(source).interiorPayload)
            return true;
        return false;
      };
      // A loan that only keeps its container borrow unavailable does not
      // borrow the container's storage, so ending that storage is harmless
      // unless some other live loan depends on the borrow itself.
      auto shadowed = [&](int id) {
        for (auto other : current)
          if (other != id) {
            Origins start;
            for (auto parent : info.loans.at(other).parents)
              if (!info.loans.at(other).borrowed.contains(parent))
                start.insert(parent);
            if (strongAncestors(start, info.loans).contains(id))
              return false;
          }
        for (auto other : current)
          if (info.loans.at(other).borrowed.contains(id))
            return true;
        return false;
      };
      bool interiorRead = false;
      if (read && !write && instruction.place.root >= 0) {
        auto type = projectedType(*program.types,
                                  function.locals[instruction.place.root].type,
                                  instruction.place.fields);
        interiorRead =
            type && program.types->isProduct(*type) &&
            (program.types->product(*type).kind == AggregateKind::Cell ||
             program.types->product(*type).kind == AggregateKind::RefCell);
      }
      std::vector<Origins> accessAuthorities;
      if (!current.empty() && (read || write)) {
        accessAuthorities.reserve(targets.size());
        for (const auto &access : targets)
          accessAuthorities.push_back(ancestors(access.authority, info.loans));
      }
      for (auto id : current) {
        bool priorConflict = conflict;
        const auto &loan = info.loans.at(id);
        bool introduced = point.defines.contains(id) || activating.contains(id);
        bool exclusive = loan.mode == ParameterMode::Mut &&
                         (!loan.reserved || active.contains(id));
        if ((read || write) && !introduced) {
          std::size_t accessIndex = 0;
          for (const auto &access : targets) {
            const auto &authority = accessAuthorities[accessIndex++];
            if (authority.contains(id) ||
                disjointLoans(authority, id, info.loans))
              continue;
            for (const auto *referents : {&loan.targets, &loan.frozen})
              for (const auto &referent : *referents)
                if (overlapping(access.place, referent.place) &&
                    (write || exclusive ||
                     (reservation && loan.mode == ParameterMode::Mut))) {
                  // A shared cell handle freezes its lifetime, not its payload.
                  // Only a checked guard can authorize the interior write.
                  bool interior = loan.interiorRoot &&
                                  dynamicPayload(access.authority) &&
                                  containsPlace(referent.place, access.place);
                  interior |= interiorRead && dynamicPayload({id}) &&
                              containsPlace(access.place, referent.place);
                  if (!interior)
                    conflict = true;
                }
          }
        }
        for (const auto &dead : point.dead)
          for (const auto &referent : loan.targets)
            if (overlapping(dead, referent.place) && !shadowed(id))
              conflict = true;
        for (auto dropped : point.drops) {
          auto authority = ancestors({dropped}, info.loans);
          if (authority.contains(id) ||
              disjointLoans(authority, id, info.loans))
            continue;
          const auto &destructorLoan = info.loans.at(dropped);
          for (const auto &access : destructorLoan.targets)
            for (const auto &referent : loan.targets)
              if (overlapping(access.place, referent.place) &&
                  (destructorLoan.mode == ParameterMode::Mut || exclusive) &&
                  !(destructorLoan.interiorRoot && dynamicPayload({id}) &&
                    containsPlace(access.place, referent.place)))
                conflict = true;
        }
        // Intermediate ancestors can outlive a view solely through its
        // contents.
        for (auto moved : point.movedViews)
          if (direct.contains(id) && id != moved &&
              ancestors({id}, info.loans).contains(moved) &&
              overlapsLoans(loan, info.loans.at(moved)))
            conflict = true;
        if (conflict && !priorConflict)
          exclusiveConflict = loan.mode == ParameterMode::Mut;
      }
      // A loan a destructor effect creates here (writing a view into outer
      // storage) outlives the storage that dies at this same point.
      for (auto id : introduced)
        for (const auto &dead : point.dead)
          for (const auto &referent : info.loans.at(id).targets)
            if (overlapping(dead, referent.place))
              conflict = true;
      if (conflict)
        diagnostics.error(
            "ownership", instruction.span,
            std::string("access or storage conflicts with a live ") +
                (exclusiveConflict ? "exclusive" : "read") + " loan");
      live = before(std::move(live), available, b, i, true);
      direct = before(std::move(direct), available, b, i, false);
      rewindAvailability(available, remaining, b, i);
    }
  }
}
const ir::Function &withStaticOrigins(const ir::Function &source,
                                      const ir::Program &program,
                                      const EffectSummaries &summaries,
                                      std::optional<ir::Function> &expanded) {
  std::set<int> roots;
  std::vector<int> pending;
  const auto &initial = expanded ? *expanded : source;
  for (const auto &local : initial.locals)
    if (local.storage == StorageDuration::Static &&
        roots.insert(local.staticIndex).second)
      pending.push_back(local.staticIndex);

  auto include = [&](int identity) {
    if (!roots.insert(identity).second)
      return;
    const auto &storage =
        program.statics.at(static_cast<std::size_t>(identity));
    if (!expanded)
      expanded.emplace(source);
    if (expanded->locals.size() >= limits::locals)
      throw std::length_error("static storage root limit exceeded");
    expanded->locals.push_back(
        {storage.name, storage.type, storage.mutableBinding, storage.span,
         ParameterMode::Value, 0, 0, StorageDuration::Static, identity});
    pending.push_back(identity);
  };
  for (const auto &block : source.blocks)
    for (const auto &instruction : block.instructions)
      if (instruction.op == ir::Op::Call ||
          instruction.op == ir::Op::IndirectCall ||
          instruction.op == ir::Op::CatchCall)
        for (const auto &[path, places] :
             summaries[instruction.callee].staticReturns) {
          (void)path;
          for (const auto &place : places)
            include(place.root);
        }

  auto includeConstant = [&](auto &&self,
                             const StaticConstant &constant) -> void {
    if (!program.types->containsViews(constant.type, true))
      return;
    if (constant.kind == StaticConstant::Kind::Address &&
        program.types->isView(constant.type))
      include(constant.symbol);
    if (constant.kind == StaticConstant::Kind::Aggregate ||
        constant.kind == StaticConstant::Kind::Repeat)
      for (const auto &field : constant.fields)
        self(self, field);
  };
  for (std::size_t i = 0; i < pending.size(); ++i)
    if (const auto &storage =
            program.statics.at(static_cast<std::size_t>(pending[i]));
        storage.initializer)
      includeConstant(includeConstant, *storage.initializer);
  return expanded ? *expanded : source;
}

// Post-order position of every function in the call graph, callees first.
std::vector<std::size_t> calleeFirstRank(const ir::Program &program) {
  const auto count = program.functions.size();
  std::vector<std::size_t> rank(count, 0);
  std::vector<bool> seen(count, false);
  std::size_t next = 0;
  for (std::size_t f = 0; f < count; ++f)
    if (program.deferredFunctionIndex(f)) {
      seen[f] = true;
      rank[f] = next++;
    }
  for (std::size_t root = 0; root < count; ++root) {
    if (seen[root])
      continue;
    // Each frame is a function and the position of its next instruction.
    std::vector<std::tuple<std::size_t, std::size_t, std::size_t>> stack;
    seen[root] = true;
    stack.emplace_back(root, 0, 0);
    while (!stack.empty()) {
      auto &[f, block, instruction] = stack.back();
      const auto &blocks = program.functions[f].blocks;
      std::size_t callee = count;
      while (block < blocks.size() && callee == count) {
        if (instruction >= blocks[block].instructions.size()) {
          ++block;
          instruction = 0;
          continue;
        }
        const auto &current = blocks[block].instructions[instruction++];
        if ((current.op == ir::Op::Call || current.op == ir::Op::IndirectCall ||
             current.op == ir::Op::CatchCall) &&
            current.callee >= 0 &&
            static_cast<std::size_t>(current.callee) < count &&
            !seen[static_cast<std::size_t>(current.callee)])
          callee = static_cast<std::size_t>(current.callee);
      }
      if (callee != count) {
        seen[callee] = true;
        stack.emplace_back(callee, 0, 0);
      } else {
        rank[f] = next++;
        stack.pop_back();
      }
    }
  }
  return rank;
}
} // namespace
LoanResults
loans(const ir::Program &program, Diagnostics &diagnostics,
      const ir::Program *prepared, const LoanResults *previous,
      const std::vector<bool> *trusted,
      const std::function<std::optional<ir::Function>(std::size_t)> &loadBody,
      const std::vector<std::size_t> *seeds,
      const EffectSummaries::Loader &loadEffects) {
  LoanResults result;
  try {
    auto isTrusted = [&](std::size_t f) {
      return trusted && f < trusted->size() && (*trusted)[f];
    };
    EffectSummaries summaries(program.functions.size());
    std::vector<std::set<std::size_t>> dependents(program.functions.size());
    std::vector<bool> reusable(program.functions.size(), false),
        declared(program.functions.size(), false);
    if (seeds && previous)
      for (std::size_t f = 0;
           f < program.functions.size() && f < previous->analyzed.size(); ++f)
        if (previous->analyzed[f]) {
          reusable[f] = true;
          summaries.share(f, previous->effects[f]);
          summaries.setBodied(f, f < program.lazyFunctionRecords.size() &&
                                     program.lazyFunctionRecords[f]);
        }
    if (prepared && previous)
      for (std::size_t f = 0; f < program.declarationSources.size(); ++f)
        if (auto source = program.declarationSources[f];
            source && *source < previous->effects.size() &&
            *source < previous->analyzed.size() && previous->analyzed[*source])
          declared[f] = true;
    std::vector<bool> candidate(program.functions.size(), false);
    std::vector<std::vector<std::pair<std::size_t, std::size_t>>>
        candidateEdges(program.functions.size());
    std::vector<std::size_t> candidateSrc(program.functions.size(), 0);
    if (prepared && previous &&
        previous->effects.size() == prepared->functions.size()) {
      for (std::size_t f = 0; f < program.functions.size(); ++f) {
        if ((isTrusted(f) && program.deferredFunctionIndex(f)) || declared[f])
          continue;
        const auto &function = program.functions[f];
        if (f < program.sourceReuseSafe.size() && program.sourceReuseSafe[f] &&
            f < program.sourceFunctions.size() && program.sourceFunctions[f]) {
          std::size_t src = *program.sourceFunctions[f];
          if (src < prepared->functions.size() &&
              src < previous->analyzed.size() && previous->analyzed[src] &&
              std::none_of(
                  function.locals.begin(), function.locals.end(),
                  [](const auto &local) {
                    return local.storage == StorageDuration::Static;
                  })) {
            const auto &edges = program.sourceCallEdges[f];
            bool edgesOk = true;
            for (auto [oldC, newC] : edges)
              if (newC >= program.functions.size() ||
                  (oldC != std::numeric_limits<std::size_t>::max() &&
                   (oldC >= previous->effects.size() ||
                    !previous->effects[oldC]))) {
                edgesOk = false;
                break;
              }
            if (edgesOk) {
              candidate[f] = true;
              candidateSrc[f] = src;
              candidateEdges[f] = edges;
              summaries.share(f, previous->effects[src]);
              for (auto [oldC, newC] : candidateEdges[f])
                dependents[newC].insert(f);
            }
          }
        } else if (f < prepared->functions.size() &&
                   f < previous->analyzed.size() && previous->analyzed[f] &&
                   function == prepared->functions[f] &&
                   std::none_of(
                       function.locals.begin(), function.locals.end(),
                       [](const auto &local) {
                         return local.storage == StorageDuration::Static;
                       })) {
          candidate[f] = true;
          candidateSrc[f] = f;
          summaries.share(f, previous->effects[f]);
          for (const auto &block : function.blocks)
            for (const auto &instruction : block.instructions)
              if (instruction.callee >= 0) {
                candidateEdges[f].emplace_back(
                    static_cast<std::size_t>(instruction.callee),
                    static_cast<std::size_t>(instruction.callee));
                dependents[static_cast<std::size_t>(instruction.callee)].insert(
                    f);
              }
        }
        if (!candidate[f])
          for (const auto &block : function.blocks)
            for (const auto &instruction : block.instructions)
              if (instruction.callee >= 0)
                dependents.at(instruction.callee).insert(f);
      }
    }
    for (std::size_t f = 0; f < declared.size(); ++f)
      if (declared[f]) {
        reusable[f] = true;
        summaries.share(f, previous->effects[*program.declarationSources[f]]);
        summaries.setBodied(f, true);
      }
    const auto rank = calleeFirstRank(program);
    std::set<std::pair<std::size_t, std::size_t>> pending;
    std::vector<bool> scheduled(program.functions.size(), false);
    if (loadEffects)
      summaries.persisted([&](std::size_t f) -> std::optional<FunctionEffects> {
        if (!isTrusted(f) || reusable[f] || candidate[f] || scheduled[f])
          return std::nullopt;
        return loadEffects(f);
      });
    if (seeds) {
      for (auto f : *seeds)
        if (!reusable[f] && !candidate[f] && !scheduled[f] &&
            !summaries.load(f)) {
          pending.emplace(rank[f], f);
          scheduled[f] = true;
        }
    } else
      for (std::size_t f = 0; f < program.functions.size(); ++f)
        if (!reusable[f] && !candidate[f] && !isTrusted(f)) {
          pending.emplace(rank[f], f);
          scheduled[f] = true;
        }
    std::map<std::size_t, std::optional<ir::Function>> expanded, bodies;
    std::map<std::size_t, OriginInfo> infos;
    std::size_t steps = 0;
    auto drainWorklist = [&]() {
      while (!pending.empty()) {
        auto f = pending.begin()->second;
        pending.erase(pending.begin());
        bool loaded = false;
        if (loadBody && !bodies[f] && isTrusted(f) &&
            f < program.lazyFunctionRecords.size() &&
            program.lazyFunctionRecords[f] &&
            program.functions[f].blocks.empty())
          if ((bodies[f] = loadBody(f)) && !bodies[f]->blocks.empty()) {
            summaries.setBodied(f, true);
            loaded = true;
          }
        std::set<std::size_t> reads;
        summaries.record(&reads);
        auto &function =
            withStaticOrigins(bodies[f] ? *bodies[f] : program.functions[f],
                              program, summaries, expanded[f]);
        auto info = origins(function, program, summaries);
        summaries.record(nullptr);
        for (auto callee : reads) {
          dependents[callee].insert(f);
          if (!scheduled[callee] && !reusable[callee] && !candidate[callee] &&
              !summaries.supplied(callee)) {
            scheduled[callee] = true;
            pending.emplace(rank[callee], callee);
          }
        }
        const bool stable = info.effects == summaries.get(f);
        if (!stable || loaded) {
          if (++steps > limits::activeLoans)
            throw std::length_error("view effect analysis limit exceeded");
          summaries.set(f, info.effects);
          for (auto dependent : dependents[f]) {
            if (candidate[dependent]) {
              candidate[dependent] = false;
              scheduled[dependent] = true;
            }
            pending.emplace(rank[dependent], dependent);
          }
        }
        if (!isTrusted(f))
          infos.insert_or_assign(f, std::move(info));
      }
    };
    drainWorklist();
    if (prepared && previous) {
      bool invalidated = true;
      while (invalidated) {
        invalidated = false;
        for (std::size_t f = 0; f < candidate.size(); ++f) {
          if (!candidate[f])
            continue;
          for (auto [oldC, newC] : candidateEdges[f]) {
            const bool changed =
                oldC == std::numeric_limits<std::size_t>::max()
                    ? summaries.get(newC) != FunctionEffects{}
                    : summaries.get(newC) != *previous->effects[oldC];
            if (changed) {
              candidate[f] = false;
              scheduled[f] = true;
              pending.emplace(rank[f], f);
              invalidated = true;
              break;
            }
          }
        }
        if (invalidated)
          drainWorklist();
      }
      for (std::size_t f = 0; f < candidate.size(); ++f)
        if (candidate[f]) {
          reusable[f] = true;
          ++result.reusedFunctions;
        }
    }
    std::vector<std::size_t> checkList;
    checkList.reserve(infos.size());
    for (const auto &[f, info] : infos)
      checkList.push_back(f);
    const unsigned hw = std::thread::hardware_concurrency();
    const unsigned workers =
        checkList.size() >= 16 && hw > 1
            ? std::min<unsigned>(hw, static_cast<unsigned>(checkList.size()))
            : 1u;
    if (workers <= 1) {
      for (auto f : checkList)
        check(expanded[f] ? *expanded[f] : program.functions[f], program,
              infos.at(f), diagnostics);
    } else {
      std::vector<Diagnostics> perFn(checkList.size());
      std::atomic<std::size_t> next{0};
      std::vector<std::thread> threads;
      threads.reserve(workers);
      for (unsigned w = 0; w < workers; ++w)
        threads.emplace_back([&]() {
          while (true) {
            std::size_t slot = next.fetch_add(1, std::memory_order_relaxed);
            if (slot >= checkList.size())
              break;
            auto f = checkList[slot];
            auto itExp = expanded.find(f);
            const auto &fn = (itExp != expanded.end() && itExp->second)
                                 ? *itExp->second
                                 : program.functions[f];
            check(fn, program, infos.at(f), perFn[slot]);
          }
        });
      for (auto &t : threads)
        t.join();
      for (auto &d : perFn)
        for (auto &item : d.items)
          diagnostics.items.push_back(std::move(item));
    }
    if (diagnostics.empty()) {
      result.analyzed.assign(program.functions.size(), true);
      for (std::size_t f = 0; f < program.functions.size(); ++f)
        result.analyzed[f] = reusable[f] || scheduled[f] || !isTrusted(f) ||
                             summaries.supplied(f);
      result.effects.reserve(program.functions.size());
      for (std::size_t f = 0; f < program.functions.size(); ++f)
        result.effects.push_back(summaries.shared(f));
    }
  } catch (const std::length_error &error) {
    diagnostics.error("limit", {}, error.what());
  }
  return result;
}
} // namespace mettle::analysis
