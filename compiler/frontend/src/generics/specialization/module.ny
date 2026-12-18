import nylon_types.{ DataType, ProductId }
import super.super.{ FunctionId }

internal module unit_results;
internal module escaping_closures;
internal module substitution;
internal module tuple_results;
internal module type_helpers;
internal module call_arguments;
internal module closure_captures;
internal module callbacks;
internal module typed_calls;
internal module read_calls;
internal module interning;
internal module consuming_methods;

copy enum DirectCallbackTarget {
    Direct(FunctionId)
    ClosureEnv(ProductId, FunctionId, bool)
    // A function-pointer value: its callable type and result type.
    Value(DataType, DataType)
}
