import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId }
import nylon_types.{ Scalar }
import super.interfaces

internal module registration;
internal module markers_bounds;
internal module typed_witnesses;
internal module pattern_matching;
internal module generic_extensions;
internal module coherence;

copy enum UnwindMarker { UnwindSafe, RefUnwindSafe }

extend UnwindMarker {
    fn bit(): u8 {
        match self {
            UnwindMarker.UnwindSafe => 1u8,
            UnwindMarker.RefUnwindSafe => 2u8
        }
    }
}

copy enum AssociatedMarker { Copy, Transferable, Shareable, Sized, Unpin }

copy type AssociatedMarkerRequirement { slot: usize; marker: AssociatedMarker }

copy type BorrowedAssociatedRequirement { slot: usize; contract: interfaces.InterfaceId; member_slot: usize }

internal copy type InterfaceDefault {
    definition: interfaces.InterfaceId
    instance: usize
    target: interfaces.Target
    declaration: NodeId
    generic_witness: bool
}

enum CoherenceTerm {
    Var(usize),
    Scalar(Scalar),
    Text,
    Product(usize, usize, List<usize>),
    Enum(usize, usize, List<usize>),
    Callable(u8, List<usize>, usize),
    Tuple(List<usize>),
    Slice(usize),
    Array(usize, List<u8>),
    Optional(usize),
    Pointer(u8, usize),
    Borrow(u8, usize),
    Opaque(List<u8>)
}

copy enum CoherenceBound {
    FunctionPointer,
    Copy,
    // The contract and the term of its first type argument (`U: From<T>`).
    Interface(usize, usize, usize?)
}

type CoherenceImpl {
    owner: usize
    span: Span
    is_library: bool
    var_begin: usize
    var_end: usize
    terms: List<usize>
}

copy enum CoherenceMatch { Proven, Disproven, Recursive, DepthLimit }
