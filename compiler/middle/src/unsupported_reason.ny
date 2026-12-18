// Why lowering rejected a construct. Carried by `LoweringError.Unsupported` so every
// rejection names the rule it hit instead of one generic message.
pub copy enum UnsupportedReason {
    ArrayElementPayload,
    LoopExitFallthrough,
    CoroutineStoredType,
    CoroutineCarryRestore,
    CoroutineAwaitField,
    ExpressionKind,
    OrderingEnumMissing,
    ProductMissing,
    LayoutUnavailable,
    ComparisonOperand,
    HashWriterScalar,
    HashZeroWidth,
    HashListElement,
    HashOperand,
    DestructorProduct,
    ViewLayoutSize,
    FieldIndex,
    TextIteratorReceiver,
    OwnedPlaceBorrow,
    NestedOptionalPattern,
    OperatorSpelling,
    StoragePlaceSteps,
    OwnedFieldOfDestructor,
    UnsizeOwnedField,
    UnsizePointee,
    EmptyUnion,
    UnionFieldPlace,
    ReadPlaceInitialization,
    ZeroValueType
}

extend UnsupportedReason {
    pub fn message(): read Text from static {
        match self {
            UnsupportedReason.ArrayElementPayload => "native lowering does not support array elements without a copy payload",
            UnsupportedReason.LoopExitFallthrough => "native lowering does not support a loop exit path that falls through",
            UnsupportedReason.CoroutineStoredType => "native lowering cannot store this parameter or carry type in a coroutine",
            UnsupportedReason.CoroutineCarryRestore => "native lowering cannot restore this owned value from a coroutine carry",
            UnsupportedReason.CoroutineAwaitField => "native lowering cannot find the awaited field of this coroutine",
            UnsupportedReason.ExpressionKind => "native lowering does not support this expression form",
            UnsupportedReason.OrderingEnumMissing => "native lowering could not find the Ordering enum needed for this comparison",
            UnsupportedReason.ProductMissing => "native lowering could not resolve the product type needed here",
            UnsupportedReason.LayoutUnavailable => "native lowering needs a layout that this type does not have",
            UnsupportedReason.ComparisonOperand => "native lowering does not support comparing operands of this type",
            UnsupportedReason.HashWriterScalar => "native lowering does not support hashing into a writer of this scalar type",
            UnsupportedReason.HashZeroWidth => "native lowering does not support hashing a zero-width integer",
            UnsupportedReason.HashListElement => "native lowering does not support hashing a list of this element type",
            UnsupportedReason.HashOperand => "native lowering does not support hashing a value of this type",
            UnsupportedReason.DestructorProduct => "native lowering does not support this operation on a product with a destructor",
            UnsupportedReason.ViewLayoutSize => "native lowering expects a two-word product for this view conversion",
            UnsupportedReason.FieldIndex => "native lowering found a field index outside the product",
            UnsupportedReason.TextIteratorReceiver => "native lowering does not support this text iterator receiver",
            UnsupportedReason.OwnedPlaceBorrow => "native lowering cannot borrow an owned place of this type",
            UnsupportedReason.NestedOptionalPattern => "native lowering only supports a name or wildcard inside an optional pattern",
            UnsupportedReason.OperatorSpelling => "native lowering does not support this binary operator on this type",
            UnsupportedReason.StoragePlaceSteps => "native lowering found no projection step for this storage place",
            UnsupportedReason.OwnedFieldOfDestructor => "native lowering cannot project an owned field out of a product with a destructor",
            UnsupportedReason.UnsizeOwnedField => "native lowering cannot unsize a product whose non-first field owns a value",
            UnsupportedReason.UnsizePointee => "native lowering does not support unsizing this pointee",
            UnsupportedReason.EmptyUnion => "native lowering does not support a union without fields",
            UnsupportedReason.UnionFieldPlace => "native lowering cannot form a place for this union field",
            UnsupportedReason.ReadPlaceInitialization => "native lowering cannot initialize a result field from a read place",
            UnsupportedReason.ZeroValueType => "native lowering has no zero value for this type"
        }
    }
}
