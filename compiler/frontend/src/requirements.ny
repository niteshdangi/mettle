import core.text.{ Text }
import nylon_foundation.Span
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.{ Body, CheckError, CheckPhase, CheckReason, ValueType }
import super.error_reporting.{ record_type_mismatch }
import super.syntax_access.{ unsupported_reason }

internal fn require_type(read store: nylon_types.TypeStore, mut body: Body, value: ValueType?, expected: ValueType, span: Span): Unit throws CheckError {
    let present(actual) = value else { return }
    if body.integers.unify(actual, expected) { return }
    if let ValueType.RegionProduct(id, backing) = expected {
        if let ValueType.RegionProduct(found, origin) = actual, id.is(found) {
            if backing.accepts(origin) { return }
            throw CheckError(CheckPhase.Region, span, "product borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal product type")
    }
    if expected.is_text() {
        if actual.is_text() {
            if expected.text_backing().or_panic().accepts(actual.text_backing().or_panic()) { return }
            if let ValueType.Text(SliceBacking.Static) = expected {
                throw CheckError(CheckPhase.Region, span, "borrowed Text does not have static backing storage")
            }
            throw CheckError(CheckPhase.Region, span, "Text borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected Text type")
    }
    if let ValueType.TrackedSlice(element, backing) = expected, !expected.is_plain_view() {
        if let present((found, origin)) = actual.slice(), element.is(found) {
            if backing.accepts(origin) || origin.is(SliceBacking.Anonymous) { return }
            throw CheckError(CheckPhase.Region, span, "slice borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected slice type")
    }
    if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = expected {
        if actual.is_byte_view() {
            throw CheckError(CheckPhase.Region, span, "borrowed byte slice does not have static backing storage")
        }
        throw CheckError(CheckPhase.Type, span, "expected a static read byte slice")
    }
    if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = expected {
        if actual.is_bytes() { return }
        if let ValueType.MutableBytes(_) = actual { return }
        if let ValueType.Array(a) = actual, a.element.is(Scalar.U8) { return }
    }
    if let ValueType.Product(a) = expected, let ValueType.ReadProduct(b) = actual, a.is(b) { return }
    if let ValueType.ReadProduct(a) = expected, let ValueType.Product(b) = actual, a.is(b) { return }
    if let ValueType.Product(a) = expected, let ValueType.ReadByteProduct(b) = actual, a.is(b) { return }
    if let ValueType.ReadByteProduct(a) = expected, let ValueType.Product(b) = actual, a.is(b) { return }
    if let ValueType.Product(a) = expected, let ValueType.RegionProduct(b, _) = actual, a.is(b) { return }
    if let ValueType.RegionProduct(a, _) = expected, let ValueType.Product(b) = actual, a.is(b) { return }
    if let ValueType.ReadProduct(a) = expected, let ValueType.ReadByteProduct(b) = actual, a.is(b) { return }
    if let ValueType.ReadByteProduct(a) = expected, let ValueType.ReadProduct(b) = actual, a.is(b) { return }
    if let ValueType.Optional(nylon_types.CopyPayload.Product(a)) = expected,
        let ValueType.Optional(nylon_types.CopyPayload.ReadProduct(b)) = actual, a.is(b) { return }
    if let ValueType.Optional(nylon_types.CopyPayload.ReadProduct(a)) = expected,
        let ValueType.Optional(nylon_types.CopyPayload.Product(b)) = actual, a.is(b) { return }
    if let ValueType.Optional(nylon_types.CopyPayload.Enumeration(a)) = expected,
        let ValueType.Optional(nylon_types.CopyPayload.ReadEnumeration(b)) = actual, a.is(b) { return }
    if let ValueType.Optional(nylon_types.CopyPayload.ReadEnumeration(a)) = expected,
        let ValueType.Optional(nylon_types.CopyPayload.Enumeration(b)) = actual, a.is(b) { return }
    if actual.is_bytes() || expected.is_bytes() {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected byte array or view type")
    }
    if expected.outcome().is_present() || actual.outcome().is_present() {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected Outcome type")
    }
    if let present(payload) = expected.optional(), body.integers.unify(actual, ValueType.from_data(store, store.copy_value_type(payload))) {
        throw unsupported_reason(span, CheckReason.UnsupportedOptionalPayload)
    }
    if expected.optional().is_present() || actual.optional().is_present() {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected optional type")
    }
    if let ValueType.Enumeration(_) = expected {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal enum type")
    }
    if let ValueType.Enumeration(_) = actual {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "unexpected nominal enum value")
    }
    if let ValueType.Product(_) = expected {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal product type")
    }
    if let ValueType.ReadByteProduct(_) = expected {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal readonly byte product")
    }
    if let ValueType.ByteSlicePointer(_) = expected {
        if actual.is_bytes() || actual.is_text() || actual.slice().is_present() { return }
        if let ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.MutableBytes(_) | ValueType.Array(_) = actual { return }
        if let ValueType.Store(tid) = actual, store.is_pointer(tid) { return }
    }
    if let ValueType.Store(etid) = expected, store.is_pointer(etid) {
        if let ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) = actual { return }
        if let ValueType.Store(atid) = actual, store.is_pointer(atid) {
            let ep = read store.pointer(etid)
            let ap = read store.pointer(atid)
            let e_mut = if let nylon_types.store.records.ParameterMode.Mut = ep.mode { true } else { false }
            let a_mut = if let nylon_types.store.records.ParameterMode.Mut = ap.mode { true } else { false }
            if (!e_mut || a_mut) && super.checking.store_support.store_types_storage_compatible(store, ap.payload, ep.payload) { return }
        }
        if let ValueType.DoublePointer(aa, inner_ptr) = actual {
            let ep = read store.pointer(etid)
            let e_mut = if let nylon_types.store.records.ParameterMode.Mut = ep.mode { true } else { false }
            let a_mut = if let PointerAccess.Mut = aa { true } else { false }
            let inner_tid = store.thin_pointer(inner_ptr).id()
            if (!e_mut || a_mut) && super.checking.store_support.store_types_storage_compatible(store, inner_tid, ep.payload) { return }
        }
    }
    if let ValueType.DoublePointer(ea, inner_ptr) = expected, let ValueType.Store(atid) = actual, store.is_pointer(atid) {
        let ap = read store.pointer(atid)
        let e_mut = if let PointerAccess.Mut = ea { true } else { false }
        let a_mut = if let nylon_types.store.records.ParameterMode.Mut = ap.mode { true } else { false }
        let inner_tid = store.thin_pointer(inner_ptr).id()
        if (!e_mut || a_mut) && super.checking.store_support.store_types_storage_compatible(store, ap.payload, inner_tid) { return }
    }
    if let ValueType.Product(_) = actual {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "expected a scalar, found a product")
    }
    if let ValueType.Callable(_) = expected {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected callable type")
    }
    if let ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) = expected {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected raw pointer type")
    }
    if let ValueType.Store(tid) = expected, store.is_pointer(tid) {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "value does not match the expected raw pointer type")
    }
    if let ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) = actual {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "expected a scalar, found a raw pointer")
    }
    if let ValueType.Store(tid) = actual, store.is_pointer(tid) {
        record_type_mismatch(mut body, expected, actual, span)
        throw CheckError(CheckPhase.Type, span, "expected a scalar, found a raw pointer")
    }
    if let ValueType.VaList = actual { throw CheckError(CheckPhase.Ownership, span, "a variadic cursor cannot escape its invocation") }
    if let present(exp_scalar) = body.integers.known_or_default(expected), let present(got_scalar) = body.integers.known_or_default(actual) {
        record_type_mismatch(mut body, ValueType.Concrete(exp_scalar), ValueType.Concrete(got_scalar), span)
        let (message, reason) = match (exp_scalar, got_scalar) {
            (Scalar.I32, Scalar.Bool) => ("expected i32, found bool", super.CheckReason.ScalarMismatch),
            (Scalar.I32, Scalar.Unit) => ("expected i32, found Unit", super.CheckReason.ScalarMismatch),
            (Scalar.Bool, Scalar.I32) => ("expected bool, found i32", super.CheckReason.ScalarMismatch),
            (Scalar.Bool, Scalar.Unit) => ("expected bool, found Unit", super.CheckReason.ScalarMismatch),
            (Scalar.Unit, Scalar.I32) => ("expected Unit, found i32", super.CheckReason.ScalarMismatch),
            (Scalar.Unit, Scalar.Bool) => ("expected Unit, found bool", super.CheckReason.ScalarMismatch),
            _ => ("scalar type does not match the expected type", super.CheckReason.ScalarMismatch)
        }
        throw CheckError(CheckPhase.Type, span, message, reason)
    }
    record_type_mismatch(mut body, expected, actual, span)
    throw CheckError(CheckPhase.Type, span, "value does not match the expected type")
}

internal fn value_field_type(read store: nylon_types.TypeStore, field: FieldType, span: Span,
    preserve_backing: bool = false): ValueType throws CheckError {
    if store.is_byte_tail_field(field) {
        return ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
    }
    if store.is_mutable_region_bytes_field(field) {
        return ValueType.MutableBytes(SliceBacking.Anonymous)
    }
    if let present((target, _, access)) = store.field_region_product_of(field) {
        return if let PointerAccess.Read = access { ValueType.ReadProduct(target) } else { ValueType.Product(target) }
    }
    if let present((target, _)) = store.field_erased_mut_write_of(field) {
        return ValueType.Product(target)
    }
    if let present((access, shape)) = store.field_erased_pointer_of(field) {
        return ValueType.ErasedPointer(access, shape)
    }
    if let present((pointee, backing)) = store.field_slice_of(field) {
        return match backing {
            SliceBacking.Static => {
                let Pointee.Scalar(Scalar.U8) = pointee else { throw unsupported_reason(span, CheckReason.UnsupportedSliceBacking) }
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)
            },
            SliceBacking.Parameter(_) | SliceBacking.Anonymous => {
                let present(element) = SliceElement.from_pointee(pointee) else { throw unsupported_reason(span, CheckReason.UnsupportedSliceBacking) }
                ValueType.TrackedSlice(element, SliceBacking.Anonymous)
            },
            _ => throw unsupported_reason(span, CheckReason.UnsupportedSliceBacking)
        }
    }
    let id = field.id()
    let dt = DataType.Store(id)
    if store.is_unresolved_none(id) { return ValueType.Store(id) }
    if let present(scalar) = dt.scalar() { return ValueType.Concrete(scalar) }
    if let present(array) = store.array_of(dt) { return ValueType.Array(array) }
    if let present(pid) = store.product_of(dt) { return ValueType.Product(pid) }
    if let present(pid) = store.read_product_place(dt) { return ValueType.ReadProduct(pid) }
    if let present(pid) = store.read_byte_product_of(dt) { return ValueType.ReadByteProduct(pid) }
    if let present((pid, backing)) = store.region_product_of(dt) { return ValueType.RegionProduct(pid, backing) }
    if let present((pid, backing)) = store.exclusive_byte_descriptor_of(dt) { return ValueType.ExclusiveByteDescriptor(pid, backing) }
    if let present(eid) = store.enumeration_of(dt) { return ValueType.Enumeration(eid) }
    if let present(backing) = store.text_backing_of(dt) {
        if preserve_backing { return ValueType.Text(backing) }
        return match backing {
            SliceBacking.Static => ValueType.Text(SliceBacking.Static),
            SliceBacking.Anonymous | SliceBacking.Parameter(0usize) => ValueType.Text(SliceBacking.Anonymous),
            _ => throw unsupported_reason(span, CheckReason.UnsupportedTextBacking)
        }
    }
    if let present((element, backing)) = store.tracked_slice_of(dt) {
        return ValueType.TrackedSlice(element, backing)
    }
    if let present(backing) = store.mutable_bytes_of(dt) {
        return ValueType.MutableBytes(backing)
    }
    if let present(payload) = store.optional_payload_of(dt) { return ValueType.Optional(payload) }
    if let present(outcome) = store.outcome_of(dt) { return ValueType.Outcome(outcome) }
    if let present(cid) = store.callable_of(dt) { return ValueType.Callable(cid) }
    if let present(access) = store.byte_slice_pointer_of(dt) { return ValueType.ByteSlicePointer(access) }
    ValueType.Store(id)
}
