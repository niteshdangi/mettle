import super.super.{ FunctionId, ValueType }

internal module receiver_entry;
internal module structural_receivers;
internal module intrinsic_receivers;
internal module sort_calls;
internal module nominal_receivers;
internal module deref_support;
internal module non_nominal_receivers;
internal module scalar_receivers;

internal copy enum ReceiverCall { Checked(ValueType?), Resolve(FunctionId?, bool) }
