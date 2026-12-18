import alloc.string.String
import alloc.vec.{ List }
import core.text.{ Text }
import nylon_types.{ EffectPayload, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import super.generics.materialization.type_encoding.{ append_usize_decimal }
import super.{ Body, CheckError, Context, ValueType }

internal fn format_product_name<region r>(read context: Context<region r>, id: ProductId, mut out: String): Unit {
    let header = read context.declarations[id.module_index].products[id.index]
    if let present(app) = header.application.as_view() {
        let origin = read context.declarations[app.origin.module_index].products[app.origin.index]
        if origin.name == b"Heap" && app.arguments.len() >= 1usize {
            let is_global = app.arguments.len() == 1usize || (app.arguments.len() == 2usize && {
                if let present(Pointee.Product(alloc_id)) = context.types.store.identity_pointee(app.arguments[1usize]) {
                    context.declarations[alloc_id.module_index].products[alloc_id.index].name == b"Global"
                } else { false }
            })
            if is_global {
                out.push_str("heap ")
                format_type_identity(context, app.arguments[0usize], mut out)
                return
            }
        }
        out.push_str(String.from_utf8_lossy(origin.name.as_slice()).as_text())
        if !app.arguments.is_empty() {
            out.push_str("<")
            for i in 0usize..app.arguments.len() {
                if i > 0usize { out.push_str(", ") }
                format_type_identity(context, app.arguments[i], mut out)
            }
            out.push_str(">")
        }
    } else {
        out.push_str(String.from_utf8_lossy(header.name.as_slice()).as_text())
    }
}

internal fn format_enum_name<region r>(read context: Context<region r>, id: EnumId, mut out: String): Unit {
    let header = read context.declarations[id.module_index].enumerations[id.index]
    if let present(app) = header.application.as_view() {
        let origin = read context.declarations[app.origin.module_index].enumerations[app.origin.index]
        out.push_str(String.from_utf8_lossy(origin.name.as_slice()).as_text())
        if !app.arguments.is_empty() {
            out.push_str("<")
            for i in 0usize..app.arguments.len() {
                if i > 0usize { out.push_str(", ") }
                format_type_identity(context, app.arguments[i], mut out)
            }
            out.push_str(">")
        }
    } else {
        out.push_str(String.from_utf8_lossy(header.name.as_slice()).as_text())
    }
}

internal fn format_pointee<region r>(read context: Context<region r>, pointee: Pointee, mut out: String): Unit {
    match pointee {
        Pointee.Scalar(scalar) => out.push_str(scalar.spelling()),
        Pointee.Product(id) => format_product_name(context, id, mut out),
        Pointee.Enumeration(id) => format_enum_name(context, id, mut out),
        Pointee.Array(array) => {
            out.push_str("[")
            out.push_str(array.element.spelling())
            out.push_str("; ")
            var digits = List<u8>()
            append_usize_decimal(mut digits, array.count)
            out.push_str(String.from_utf8_lossy(digits.as_slice()).as_text())
            out.push_str("]")
        },
        Pointee.Optional(payload) => { format_copy_payload(context, payload, mut out); out.push_str("?") },
        Pointee.Store(id) => out.push_str(String.from_utf8_lossy(context.types.store.name(id).as_slice()).as_text())
    }
}

internal fn format_type_identity<region r>(read context: Context<region r>, id: TypeIdentity, mut out: String): Unit {
    let store = read context.types.store
    let tid = id.id()
    if tid.is_unknown() { out.push_str("_"); return }
    if store.identity_is_text(id) { out.push_str("Text"); return }
    if store.identity_erased_shape(id).is_present() { out.push_str("any _"); return }
    if let present(pointee) = store.identity_slice_element(id) {
        out.push_str("["); format_pointee(context, pointee, mut out); out.push_str("]"); return
    }
    if let present(cp) = store.identity_optional_payload(id) {
        format_copy_payload(context, cp, mut out); out.push_str("?"); return
    }
    if let present(thin) = store.thin_pointer_parts(tid) {
        if let PointerAccess.Mut = thin.access { out.push_str("*mut ") } else { out.push_str("*const ") }
        format_pointee(context, thin.pointee, mut out)
    } else if let present(pointee) = store.identity_pointee(id) {
        format_pointee(context, pointee, mut out)
    } else {
        out.push_str(String.from_utf8_lossy(store.name(tid).as_slice()).as_text())
    }
}

internal fn format_copy_payload<region r>(read context: Context<region r>, payload: nylon_types.CopyPayload, mut out: String): Unit {
    match payload {
        nylon_types.CopyPayload.Scalar(scalar) => out.push_str(scalar.spelling()),
        nylon_types.CopyPayload.Product(id) => format_product_name(context, id, mut out),
        nylon_types.CopyPayload.ReadProduct(id) => { out.push_str("read "); format_product_name(context, id, mut out) },
        nylon_types.CopyPayload.Enumeration(id) => format_enum_name(context, id, mut out),
        nylon_types.CopyPayload.ReadEnumeration(id) => { out.push_str("read "); format_enum_name(context, id, mut out) },
        nylon_types.CopyPayload.Text => out.push_str("Text"),
        nylon_types.CopyPayload.Callable(_) => out.push_str("fn(...)"),
        nylon_types.CopyPayload.Erased(_) => out.push_str("any _"),
        nylon_types.CopyPayload.Store(tid) => {
            if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                if let PointerAccess.Mut = thin.access { out.push_str("*mut ") } else { out.push_str("*const ") }
                format_pointee(context, thin.pointee, mut out)
            } else {
                out.push_str(String.from_utf8_lossy(context.types.store.name(tid).as_slice()).as_text())
            }
        }
    }
}

internal fn format_effect_payload<region r>(read context: Context<region r>, payload: nylon_types.EffectPayload, mut out: String): Unit {
    match payload {
        nylon_types.EffectPayload.Value(inner) => format_copy_payload(context, inner, mut out),
        nylon_types.EffectPayload.Optional(inner) => { format_copy_payload(context, inner, mut out); out.push_str("?") },
        nylon_types.EffectPayload.ByteSlicePointer(access) => {
            if let PointerAccess.Mut = access { out.push_str("*mut [u8]") } else { out.push_str("*const [u8]") }
        },
        nylon_types.EffectPayload.BorrowedBytes => out.push_str("read [u8]")
    }
}

internal fn format_value_type<region r>(read context: Context<region r>, mut body: Body, ty: ValueType, mut out: String): bool {
    if let present(scalar) = body.integers.known_or_default(ty) {
        out.push_str(scalar.spelling())
        return true
    }
    match ty {
        ValueType.Product(id) => { format_product_name(context, id, mut out); true },
        ValueType.ReadProduct(id) => { format_product_name(context, id, mut out); true },
        ValueType.MutReceiverResult(id) => { format_product_name(context, id, mut out); true },
        ValueType.ReadByteProduct(id) => { format_product_name(context, id, mut out); true },
        ValueType.RegionProduct(id, _) => { format_product_name(context, id, mut out); true },
        ValueType.Enumeration(id) => { format_enum_name(context, id, mut out); true },
        ValueType.Optional(payload) => { format_copy_payload(context, payload, mut out); out.push_str("?"); true },
        ValueType.Outcome(outcome) => {
            out.push_str("Outcome<")
            format_effect_payload(context, outcome.ok, mut out)
            out.push_str(", ")
            format_effect_payload(context, outcome.err, mut out)
            out.push_str(">")
            true
        },
        ValueType.Text(SliceBacking.Anonymous) => { out.push_str("read Text"); true },
        ValueType.Text(SliceBacking.Static) => { out.push_str("read Text"); true },
        ValueType.Text(SliceBacking.Parameter(_)) => { out.push_str("read Text"); true },
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => { out.push_str("read [u8]"); true },
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => { out.push_str("read [u8]"); true },
        ValueType.MutableBytes(_) => { out.push_str("mut [u8]"); true },
        ValueType.Store(tid) => {
            if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                if let PointerAccess.Mut = thin.access { out.push_str("*mut ") } else { out.push_str("*const ") }
                format_pointee(context, thin.pointee, mut out)
                true
            } else { false }
        },
        ValueType.ByteSlicePointer(access) => {
            if let PointerAccess.Mut = access { out.push_str("*mut [u8]") } else { out.push_str("*const [u8]") }
            true
        },
        ValueType.Array(arr) => {
            out.push_str("[")
            out.push_str(arr.element.spelling())
            out.push_str("]")
            true
        },
        _ => false
    }
}

// A demand that only interns a type cannot fail; this gives its capture block a typed throwing expression.
internal fn demand_materialized(): Unit throws CheckError {}

internal fn format_type_mismatch<region r>(read context: Context<region r>, mut body: Body,
    expected: ValueType, actual: ValueType, mut out: String): Unit {
    var want = alloc.string.from_text("")
    var got = alloc.string.from_text("")
    if !format_value_type(context, mut body, expected, mut want) { return }
    if !format_value_type(context, mut body, actual, mut got) { return }
    if want.as_text() == got.as_text() { return }
    out.push_str("expected ")
    out.push_str(want.as_text())
    out.push_str(", found ")
    out.push_str(got.as_text())
}
