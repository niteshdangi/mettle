import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import nylon_foundation.Span
import nylon_ir.borrow_ir.{ BorrowBlock, BorrowExit, BorrowFunction, BorrowInstruction, BorrowLocal, BorrowOp, BorrowTerminator, BorrowValue, Place, Projection, ValueAccess, projected_type }
import nylon_types.{ DataType }
import nylon_types.store.records.{ ParameterMode, TypeId }
import operator_lowering.{ literal }
import signature_building.{ type_id }

internal module signature_building;
internal module place_lowering;
internal module pattern_lowering;
internal module loop_lowering;
internal module builtin_calls;
internal module closure_lowering;
internal module view_tracking;
internal module invocations;
internal module operator_lowering;
internal module dispatch_lowering;
internal module program;

// Lowers checked bodies to the borrow IR, following bootstrap/lowering. A body
// using a construct not handled here is reported as a gap, never passed silently.
pub copy type Unsupported { pub span: Span; pub code: u32 }

const DEPTH_LIMIT: usize = 200usize

// `fields` leads from the local to what the name denotes: a capture lives in the environment.
type Named { name: List<u8>; local_id: usize; fields: List<Projection> }

type LoopTargets {
    header: usize
    done: usize
    depth: usize
    name: List<u8>
    values: List<BorrowValue>
    blocks: List<usize>
}

type Parameter { name: List<u8>; ty: TypeId; mode: ParameterMode }

// `result` is the whole outcome for a throwing function; `error` is unknown otherwise.
type Signature { parameters: List<Parameter>; result: TypeId; error: TypeId; has_receiver: bool; variadic: bool }

type Lowering {
    function: BorrowFunction
    current: usize
    live: bool
    scopes: List<usize>
    names: List<Named>
    loops: List<LoopTargets>
    order: u32
    depth: usize
    // Whether the place being lowered is about to be written or borrowed exclusively.
    exclusive: bool
    error: TypeId
    // Bodies of the closures met so far; closure `n` is function `closure_base + n`.
    closures: List<BorrowFunction>
    closure_base: usize
    closure_nodes: List<u32>
    closure_indices: List<usize>
    closure_signatures: List<Signature>
    // Names from this index on already have a local: a later or-alternative stores into it.
    reuse_from: usize?
}

extend Lowering {
    mut fn block(): usize {
        self.function.blocks.push(BorrowBlock(List<BorrowInstruction>(),
            BorrowTerminator(BorrowExit.None, none, 0usize, 0usize, Span(0u32, 0u32, 0u32))))
        self.function.blocks.len() - 1usize
    }

    fn scope(): usize { self.scopes[self.scopes.len() - 1usize] }

    mut fn open_scope(): usize {
        let id = self.function.scope_parents.len()
        self.function.scope_parents.push(present(self.scope()))
        self.scopes.push(id + 0usize)
        id
    }

    mut fn new_id(): usize {
        let id = self.function.values
        self.function.values += 1usize
        id
    }

    mut fn emit(op: BorrowOp, ty: TypeId, access: ValueAccess, take operands: List<BorrowValue>, take place: Place?,
        span: Span): BorrowValue {
        let result = BorrowValue(present(self.new_id()), ty, access)
        if self.live {
            let scope = self.scope()
            self.function.blocks[self.current].instructions.push(BorrowInstruction(op, result, take operands, take place,
                none, span, scope, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(), TypeId.unknown(), false,
                TypeId.unknown(), TypeId.unknown(), none))
        }
        result
    }

    mut fn last(): usize { self.function.blocks[self.current].instructions.len() - 1usize }

    mut fn unit(read types: nylon_types.TypeStore, span: Span): BorrowValue {
        self.emit(BorrowOp.Constant, type_id(DataType.from_scalar(nylon_types.Scalar.Unit)), ValueAccess.Owned,
            List<BorrowValue>(), none, span)
    }

    // Each byte text literal gets its own static storage root, typed as its own array.
    mut fn literal_local(index: usize, ty: TypeId, span: Span): usize {
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(b"<literal>".to_vec(), ty, false, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    // Memory reached through a raw pointer: static storage that may be written, one local per use.
    mut fn unchecked_local(index: usize, ty: TypeId, span: Span): usize {
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(b"<pointee>".to_vec(), ty, true, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    mut fn static_local(index: usize, ty: TypeId, mut_storage: bool, span: Span): usize {
        for slot in 0usize..self.function.locals.len() {
            if self.function.locals[slot].static_storage && self.function.locals[slot].static_index == index {
                if mut_storage { self.function.locals[slot].mutable_binding = true }
                return slot + 0usize
            }
        }
        let id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(List<u8>(), ty, mut_storage, span, ParameterMode.Value, 0usize, 0u32, true, index))
        id
    }

    mut fn terminate(kind: BorrowExit, value: BorrowValue?, first: usize, second: usize, span: Span): Unit {
        if !self.live { return }
        self.function.blocks[self.current].exit = BorrowTerminator(kind, value, first, second, span)
        self.live = false
    }

    mut fn jump(target: usize, span: Span): Unit { self.terminate(BorrowExit.Jump, none, target, 0usize, span) }

    mut fn enter(block: usize): Unit {
        self.current = block
        self.live = true
    }

    mut fn scope_exit(read types: nylon_types.TypeStore, scope: usize, span: Span): Unit {
        if !self.live { return }
        let _ = self.emit(BorrowOp.ScopeExit, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(), none, span)
        let at = self.last()
        self.function.blocks[self.current].instructions[at].number = scope as i64
    }

    mut fn exit_to(read types: nylon_types.TypeStore, depth: usize, span: Span): Unit {
        var index = self.scopes.len()
        while index > depth {
            index -= 1usize
            self.scope_exit(types, self.scopes[index], span)
        }
    }

    mut fn close_scope(read types: nylon_types.TypeStore, span: Span): Unit {
        let scope = self.scope()
        self.scope_exit(types, scope, span)
        let _ = self.scopes.pop()
    }

    mut fn declare(take name: List<u8>, ty: TypeId, mutable_binding: bool, span: Span): usize {
        let local_id = self.function.locals.len()
        self.function.locals.push(BorrowLocal(name.as_slice().to_vec(), ty, mutable_binding, span, ParameterMode.Value,
            self.scope(), self.order, false, 0usize))
        self.order += 1u32
        self.names.push(Named(take name, local_id + 0usize, List<Projection>()))
        let _ = self.emit(BorrowOp.Declare, TypeId.unknown(), ValueAccess.Owned, List<BorrowValue>(),
            present(Place.of_local(local_id)), span)
        local_id
    }

    mut fn store(take place: Place, value: BorrowValue, span: Span): Unit {
        var operands = List<BorrowValue>()
        { let copied0 = value; operands.push(copied0) }
        let _ = self.emit(BorrowOp.Store, TypeId.unknown(), ValueAccess.Owned, take operands, present(take place), span)
    }

    fn lookup(read name: List<u8>): Place? {
        var index = self.names.len()
        while index > 0usize {
            index -= 1usize
            if self.names[index].name.as_slice() == name.as_slice() {
                var place = Place.of_local(self.names[index].local_id + 0usize)
                for position in 0usize..self.names[index].fields.len() { place.project(self.names[index].fields[position]) }
                return present(take place)
            }
        }
        none
    }

    fn place_type(read types: nylon_types.TypeStore, read place: Place): TypeId? {
        if place.root < 0i64 { return none }
        projected_type(types, self.function.locals[place.root as usize].ty, place.fields.as_slice())
    }
}

type Context {
    signatures: List<Signature>
    offsets: List<usize>
    // Per erased shape, each method's signature without its receiver.
    erased: List<List<Signature>>
    // The static that stands for byte text literals, after the program's own statics.
    literal_static: usize
    // Maps synthetic core.cell.{RefCell, Ref, RefMut} product TypeIds to structural AggregateKind types.
    cell_remap: Map<u32, TypeId>
    // Signatures of async poll bodies; a call to one passes the pinned future and the context.
    polls: Set<usize>
}
