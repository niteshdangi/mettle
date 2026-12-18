import alloc.vec.{ List }
import core.text.Text
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId }
import nylon_types.{ Scalar, TypeIdentity }

internal module arithmetic;
internal module eval_values;
internal module lookup;
internal module eval_patterns;
internal module eval_expressions;
internal module eval_calls;
internal module eval_nodes;
internal module static_storage;
internal module eval_places;

pub copy enum Value { Bits(u128), Identity(TypeIdentity), Text(usize, Span) }

enum EvalValue {
    Bits(Scalar, u128),
    OpenInt(u128),
    Identity(TypeIdentity),
    Text(usize, Span),
    Bytes(List<u8>),
    Unit,
    Enum(usize, List<u8>, u128, List<EvalValue>),
    NamedEnum(usize, List<u8>, u128, List<List<u8>>, List<EvalValue>),
    Product(List<List<u8>>, List<EvalValue>, (usize, NodeId)?),
    Tuple(List<EvalValue>),
    Array(List<EvalValue>),
    Optional(bool, List<EvalValue>),
    Outcome(bool, List<EvalValue>),
    LocalView(bool, List<EvalValue>),
    Uninit,
    NullPtr,
    SlotPtr(bool, bool),
    BytePtr(bool, usize, List<u8>),
    UnsafeCellVal(bool, List<EvalValue>)
}

type EvalState {
    values: List<Value?>
    eval_cache: List<EvalValue?>
    visiting: List<bool>
    steps: usize
    panic_direct: bool
    type_env: List<(List<u8>, List<u8>)>
}
