import super.super.{ FunctionId, ValueType }

internal module constructors;
internal module direct_calls;
internal module target_resolution;
internal module generic_inference;
internal module generic_application;
internal module call_backing;
internal module argument_checks;
internal module static_methods;

copy enum DirectCallTarget { Resolved(FunctionId), Checked(ValueType?) }
