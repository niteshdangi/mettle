import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_types.{ DataType, Scalar, TypeStore }
import super.super.super.{ BodyFacts, CheckError, CheckPhase, Constant, SourceModule, node, source_file }
import super.{ EvalState, EvalValue, Value }
import super.eval_expressions.eval_constant

fn flatten(read store: TypeStore, ty: DataType, read value: EvalValue, mut output: List<(Scalar, u128)>, span: Span): Unit throws CheckError {
    if let present(scalar) = ty.scalar() {
        if let EvalValue.Bits(_, bits) | EvalValue.OpenInt(bits) = value {
            if (scalar.is(Scalar.Unit) && bits != 0u128) || (scalar.is(Scalar.Bool) && bits > 1u128) {
                throw CheckError(CheckPhase.Constant, span, "constant aggregate scalar does not match its storage")
            }
            output.push((scalar, bits))
            return
        }
        if let EvalValue.Unit = value, scalar.is(Scalar.Unit) {
            output.push((scalar, 0u128))
            return
        }
        throw CheckError(CheckPhase.Feature, span, "mutable aggregate static initializer requires scalar or aggregate storage")
    }
    if let present((element, count)) = store.array_parts(ty.id()) {
        match read value {
            EvalValue.Array(values) => {
                if values.len() as u64 != count { throw CheckError(CheckPhase.Constant, span, "constant aggregate length does not match") }
                for part in values.as_slice() { try flatten(store, DataType.Store(element), part, mut output, span) }
            },
            _ => { throw CheckError(CheckPhase.Feature, span, "mutable aggregate static initializer requires an array") }
        }
        return
    }
    if store.is_product(ty.id()) {
        match read value {
            EvalValue.Product(_, values, _) | EvalValue.Tuple(values) => {
                let fields = read store.product(ty.id()).fields
                if values.len() != fields.len() { throw CheckError(CheckPhase.Constant, span, "constant aggregate length does not match") }
                for index in 0usize..fields.len() {
                    try flatten(store, DataType.Store(fields[index].ty), values[index], mut output, span)
                }
            },
            _ => { throw CheckError(CheckPhase.Feature, span, "mutable aggregate static initializer requires a product") }
        }
        return
    }
    throw CheckError(CheckPhase.Feature, span, "mutable aggregate static initializer requires scalar or aggregate storage")
}

pub fn static_aggregate(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    read store: TypeStore, index: usize, ty: DataType): List<(Scalar, u128)> throws CheckError {
    var values = with_capacity<Value?>(declarations.len())
    var cache = with_capacity<EvalValue?>(declarations.len())
    var visiting = List<bool>()
    for _ in 0usize..declarations.len() { values.push(none); cache.push(none); visiting.push(false) }
    var state = EvalState(take values, take cache, take visiting, 2000000usize, false, List<(List<u8>, List<u8>)>())
    let declaration = declarations[index]
    let span = node(source_file(sources, declaration.module_index).syntax, declaration.initializer).span
    let value = try eval_constant(sources, declarations, bodies, mut state, index, span, 0usize)
    var output = List<(Scalar, u128)>()
    try flatten(store, ty, read value, mut output, span)
    take output
}
