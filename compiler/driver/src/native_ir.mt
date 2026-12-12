import alloc.string.{ String, new }
import alloc.vec.List
import core.fmt.Message
import core.text.Text
import std.macros.format
import mettle_ir.{ Arithmetic, Bitwise, Block, Comparison, Edge, Function, FunctionId, InvokeTarget,
    Operation, Program, Shift, Terminator, VerifiedProgram }
import mettle_types.{ AtomicOrdering, CopyPayload, DataType, EffectPayload, EnumId, EnumRepresentation,
    InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement,
    StaticInitializer, ThinPointer, TypeIdentity }

fn append_format(mut out: String, message: format Message): Unit {
    match capture out.write_fmt(message) {
        success(_) => {},
        failure(_) => core.panic.panic("native IR formatting failed")
    }
}

fn append_product_id(mut out: String, id: ProductId): Unit {
    let m = id.module_index
    let i = id.index
    append_format(mut out, f"product#{m}.{i}")
}

fn append_enum_id(mut out: String, id: EnumId): Unit {
    let m = id.module_index
    let i = id.index
    append_format(mut out, f"enum#{m}.{i}")
}

fn append_fn_id(mut out: String, id: FunctionId): Unit {
    let m = id.module_index
    let i = id.index
    append_format(mut out, f"@{m}.{i}")
}

fn append_bytes_escaped(mut out: String, read bytes: [u8]): Unit {
    let hex = "0123456789abcdef".as_bytes()
    out.push('"')
    for byte in bytes {
        if byte == b'"' { out.push_str("\\\"") }
        else if byte == b'\\' { out.push_str("\\\\") }
        else if byte == b'\n' { out.push_str("\\n") }
        else if byte == b'\r' { out.push_str("\\r") }
        else if byte == b'\t' { out.push_str("\\t") }
        else if byte >= 32u8 && byte < 127u8 { out.push(core.char.from_u32(byte as u32).or_panic()) }
        else {
            out.push_str("\\x")
            out.push(core.char.from_u32(hex[(byte >> 4u8) as usize] as u32).or_panic())
            out.push(core.char.from_u32(hex[(byte & 15u8) as usize] as u32).or_panic())
        }
    }
    out.push('"')
}

fn append_access(mut out: String, access: PointerAccess): Unit {
    match access {
        PointerAccess.Read => out.push_str("read"),
        PointerAccess.Mut => out.push_str("mut")
    }
}

fn append_backing(mut out: String, backing: SliceBacking): Unit {
    match backing {
        SliceBacking.Static => out.push_str("static"),
        SliceBacking.Anonymous => out.push_str("anon"),
        SliceBacking.Parameter(index) => append_format(mut out, f"param#{index}"),
        SliceBacking.Temporary(site) => append_format(mut out, f"temp#{site}")
    }
}

fn append_copy_payload(mut out: String, payload: CopyPayload): Unit {
    match payload {
        CopyPayload.Scalar(scalar) => out.push_str(scalar.spelling()),
        CopyPayload.Product(id) => append_product_id(mut out, id),
        CopyPayload.ReadProduct(id) => {
            out.push_str("read ")
            append_product_id(mut out, id)
        },
        CopyPayload.Enumeration(id) => append_enum_id(mut out, id),
        CopyPayload.ReadEnumeration(id) => {
            out.push_str("read ")
            append_enum_id(mut out, id)
        },
        CopyPayload.Callable(id) => append_format(mut out, f"callable#{id}"),
        CopyPayload.Text => out.push_str("Text"),
        CopyPayload.Erased(shape) => append_format(mut out, f"erased#{shape}"),
        CopyPayload.Store(id) => append_format(mut out, f"store#{id.index}")
    }
}

fn append_effect_payload(mut out: String, payload: EffectPayload): Unit {
    match payload {
        EffectPayload.Scalar(scalar) => out.push_str(scalar.spelling()),
        EffectPayload.Product(id) => append_product_id(mut out, id),
        EffectPayload.Enumeration(id) => append_enum_id(mut out, id),
        EffectPayload.Pointer(pointer) => append_pointer_type(mut out, pointer),
        EffectPayload.OptionalScalar(scalar) => {
            out.push_str(scalar.spelling())
            out.push('?')
        },
        EffectPayload.OptionalProduct(id) => {
            append_product_id(mut out, id)
            out.push('?')
        },
        EffectPayload.OptionalEnumeration(id) => {
            append_enum_id(mut out, id)
            out.push('?')
        },
        EffectPayload.Callable(id) => append_format(mut out, f"callable#{id}"),
        EffectPayload.OptionalCallable(id) => append_format(mut out, f"callable#{id}?"),
        EffectPayload.Text => out.push_str("Text"),
        EffectPayload.BorrowedBytes => out.push_str("read [u8]"),
        EffectPayload.ByteSlicePointer(access) => {
            out.push_str("ptr<")
            append_access(mut out, access)
            out.push_str(" [u8]>")
        },
        EffectPayload.Erased(shape) => append_format(mut out, f"erased#{shape}"),
        EffectPayload.OptionalErased(shape) => append_format(mut out, f"erased#{shape}?"),
        EffectPayload.Store(id) => append_format(mut out, f"store#{id.index}"),
        EffectPayload.OptionalStore(id) => append_format(mut out, f"store#{id.index}?")
    }
}

fn append_pointee(mut out: String, pointee: Pointee): Unit {
    match pointee {
        Pointee.Scalar(scalar) => out.push_str(scalar.spelling()),
        Pointee.Product(id) => append_product_id(mut out, id),
        Pointee.Enumeration(id) => append_enum_id(mut out, id),
        Pointee.OptionalScalar(scalar) => {
            out.push_str(scalar.spelling())
            out.push('?')
        },
        Pointee.OptionalProduct(id) => {
            append_product_id(mut out, id)
            out.push('?')
        },
        Pointee.OptionalReadProduct(id) => {
            out.push_str("read ")
            append_product_id(mut out, id)
            out.push('?')
        },
        Pointee.OptionalEnumeration(id) => {
            append_enum_id(mut out, id)
            out.push('?')
        },
        Pointee.OptionalReadEnumeration(id) => {
            out.push_str("read ")
            append_enum_id(mut out, id)
            out.push('?')
        },
        Pointee.OptionalCallable(id) => append_format(mut out, f"callable#{id}?"),
        Pointee.OptionalText => out.push_str("Text?"),
        Pointee.OptionalErased(shape) => append_format(mut out, f"erased#{shape}?"),
        Pointee.Array(a) => append_format(mut out, f"[{a.element.spelling()}; {a.count}]"),
        Pointee.Store(id) => append_format(mut out, f"store#{id.index}"),
        Pointee.OptionalStore(id) => append_format(mut out, f"store#{id.index}?")
    }
}

fn append_pointer_type(mut out: String, pointer: ThinPointer): Unit {
    out.push_str("ptr<")
    append_access(mut out, pointer.access)
    out.push(' ')
    append_pointee(mut out, pointer.pointee)
    out.push('>')
}

fn append_slice_element(mut out: String, element: SliceElement): Unit {
    match element {
        SliceElement.Byte => out.push_str("u8"),
        SliceElement.Product(id) => append_product_id(mut out, id),
        SliceElement.Scalar(scalar) => out.push_str(scalar.spelling()),
        SliceElement.Enumeration(id) => append_enum_id(mut out, id),
        SliceElement.Optional(payload) => {
            append_copy_payload(mut out, payload)
            out.push('?')
        },
        SliceElement.Text => out.push_str("Text"),
        SliceElement.Store(id) => append_format(mut out, f"store#{id.index}")
    }
}

fn append_outcome_type(mut out: String, outcome: OutcomeType): Unit {
    out.push_str("Outcome<")
    append_effect_payload(mut out, outcome.ok)
    out.push_str(", ")
    append_effect_payload(mut out, outcome.err)
    out.push('>')
}

fn append_data_type(mut out: String, ty: DataType): Unit {
    match ty {
        DataType.Scalar(scalar) => out.push_str(scalar.spelling()),
        DataType.Product(id) => append_product_id(mut out, id),
        DataType.RegionProduct(id, backing) => {
            append_product_id(mut out, id)
            out.push_str(" from ")
            append_backing(mut out, backing)
        },
        DataType.ExclusiveByteDescriptor(id, backing) => {
            out.push_str("byte-desc ")
            append_product_id(mut out, id)
            out.push_str(" from ")
            append_backing(mut out, backing)
        },
        DataType.Enumeration(id) => append_enum_id(mut out, id),
        DataType.Array(arr) => {
            let elem = arr.element.spelling()
            let count = arr.count
            append_format(mut out, f"[{elem}; {count}]")
        },
        DataType.ArrayPlace(arr) => {
            let elem = arr.element.spelling()
            let count = arr.count
            append_format(mut out, f"mut [{elem}; {count}]")
        },
        DataType.ReadArrayPlace(arr) => {
            let elem = arr.element.spelling()
            let count = arr.count
            append_format(mut out, f"read [{elem}; {count}]")
        },
        DataType.StaticBytes => out.push_str("static [u8]"),
        DataType.BorrowedBytes => out.push_str("read [u8]"),
        DataType.MutableBytes(backing) => {
            out.push_str("mut [u8] from ")
            append_backing(mut out, backing)
        },
        DataType.TrackedSlice(element, backing) => {
            out.push('[')
            append_slice_element(mut out, element)
            out.push_str("] from ")
            append_backing(mut out, backing)
        },
        DataType.BorrowedProducts(id) => {
            out.push_str("read [")
            append_product_id(mut out, id)
            out.push(']')
        },
        DataType.Pointer(pointer) => append_pointer_type(mut out, pointer),
        DataType.Callable(id) => append_format(mut out, f"callable#{id}"),
        DataType.Erased(shape) => append_format(mut out, f"erased#{shape}"),
        DataType.Store(id) => {
            let index = id.index
            append_format(mut out, f"store#{index}")
        },
        DataType.ScalarPlace(scalar) => {
            out.push_str("mut ")
            out.push_str(scalar.spelling())
        },
        DataType.ProductPlace(id) => {
            out.push_str("mut ")
            append_product_id(mut out, id)
        },
        DataType.ReadScalarPlace(scalar) => {
            out.push_str("read ")
            out.push_str(scalar.spelling())
        },
        DataType.ReadProductPlace(id) => {
            out.push_str("read ")
            append_product_id(mut out, id)
        },
        DataType.ReadEnumPlace(id) => {
            out.push_str("read ")
            append_enum_id(mut out, id)
        },
        DataType.Outcome(outcome) => append_outcome_type(mut out, outcome),
        DataType.Optional(payload) => {
            append_copy_payload(mut out, payload)
            out.push('?')
        },
        DataType.StaticText => out.push_str("static Text"),
        DataType.BorrowedText => out.push_str("read Text"),
        DataType.NamedText(index) => append_format(mut out, f"Text from param#{index}"),
        DataType.ReadByteProduct(id) => {
            out.push_str("read bytes ")
            append_product_id(mut out, id)
        },
        DataType.RawBytePointer(present(id)) => {
            out.push_str("raw-bytes ")
            append_product_id(mut out, id)
        },
        DataType.RawBytePointer(none) => out.push_str("raw-bytes"),
        DataType.ByteSlicePointer(access) => {
            out.push_str("ptr<")
            append_access(mut out, access)
            out.push_str(" [u8]>")
        },
        DataType.ReadAtomicPointer(scalar) => {
            out.push_str("atomic ")
            out.push_str(scalar.spelling())
        },
        DataType.AtomicOrdering => out.push_str("AtomicOrdering"),
        DataType.ReadOptionalCell(id) => {
            out.push_str("read cell ")
            append_product_id(mut out, id)
        },
        DataType.RawOptionalCell(id) => {
            out.push_str("cell ")
            append_product_id(mut out, id)
        }
    }
}

fn append_type_identity(mut out: String, identity: TypeIdentity): Unit {
    match identity {
        TypeIdentity.Named(pointee) => append_pointee(mut out, pointee),
        TypeIdentity.Text => out.push_str("Text"),
        TypeIdentity.Slice(pointee) => {
            out.push('[')
            append_pointee(mut out, pointee)
            out.push(']')
        },
        TypeIdentity.Optional(pointee) => {
            append_pointee(mut out, pointee)
            out.push('?')
        },
        TypeIdentity.Pointer(access, pointee) => {
            out.push_str("ptr<")
            append_access(mut out, access)
            out.push(' ')
            append_pointee(mut out, pointee)
            out.push('>')
        },
        TypeIdentity.Erased | TypeIdentity.ErasedView(_) => out.push_str("any"),
        TypeIdentity.Store(id) => append_format(mut out, f"store#{id.index}")
    }
}

fn append_ordering(mut out: String, order: AtomicOrdering): Unit {
    match order {
        AtomicOrdering.Relaxed => out.push_str("relaxed"),
        AtomicOrdering.Release => out.push_str("release"),
        AtomicOrdering.Acquire => out.push_str("acquire"),
        AtomicOrdering.AcqRel => out.push_str("acq_rel"),
        AtomicOrdering.SeqCst => out.push_str("seq_cst")
    }
}

fn append_edge(mut out: String, read edge: Edge): Unit {
    let target = edge.block
    append_format(mut out, f"b{target}(")
    for i in 0usize..edge.arguments.len() {
        if i != 0usize { out.push_str(", ") }
        let arg = edge.arguments[i]
        append_format(mut out, f"%{arg}")
    }
    out.push(')')
}

fn append_slots(mut out: String, read slots: List<usize>): Unit {
    for i in 0usize..slots.len() {
        if i != 0usize { out.push_str(", ") }
        let s = slots[i]
        append_format(mut out, f"%{s}")
    }
}

fn append_optional_slots(mut out: String, read slots: List<usize?>): Unit {
    for i in 0usize..slots.len() {
        if i != 0usize { out.push_str(", ") }
        if let present(s) = slots[i] { append_format(mut out, f"%{s}") }
        else { out.push('_') }
    }
}

fn arithmetic_name(op: Arithmetic): read Text from static {
    match op {
        Arithmetic.Add => "add", Arithmetic.Subtract => "sub",
        Arithmetic.Multiply => "mul", Arithmetic.Divide => "div", Arithmetic.Remainder => "rem"
    }
}

fn comparison_name(op: Comparison): read Text from static {
    match op {
        Comparison.Equal => "eq", Comparison.NotEqual => "ne",
        Comparison.Less => "lt", Comparison.LessEqual => "le",
        Comparison.Greater => "gt", Comparison.GreaterEqual => "ge"
    }
}

fn bitwise_name(op: Bitwise): read Text from static {
    match op { Bitwise.And => "and", Bitwise.Or => "or", Bitwise.Xor => "xor" }
}

fn shift_name(op: Shift): read Text from static {
    match op { Shift.Left => "shl", Shift.Right => "shr" }
}

fn append_operation(mut out: String, read op: Operation): Unit {
    match op {
        Operation.Integer(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"const {s} {val}")
        },
        Operation.TypeIdentity(id) => {
            out.push_str("type_id ")
            append_type_identity(mut out, id)
        },
        Operation.Boolean(val) => {
            let b = if val { "true" } else { "false" }
            append_format(mut out, f"const bool {b}")
        },
        Operation.Unit => out.push_str("const Unit"),
        Operation.BlackBox(ty, val) => {
            out.push_str("black_box ")
            append_data_type(mut out, ty)
            append_format(mut out, f" %{val}")
        },
        Operation.EnumVariant(id, tag) => {
            out.push_str("enum_variant ")
            append_enum_id(mut out, id)
            append_format(mut out, f" {tag}")
        },
        Operation.EnumTest(id, tag, val) => {
            out.push_str("enum_test ")
            append_enum_id(mut out, id)
            append_format(mut out, f" {tag} %{val}")
        },
        Operation.ConstructVariant(id, variant, args) => {
            out.push_str("construct_variant ")
            append_enum_id(mut out, id)
            append_format(mut out, f"#{variant}(")
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.Parameter(idx) => append_format(mut out, f"param {idx}"),
        Operation.LocalStorage(ty, idx) => {
            out.push_str("local_storage ")
            append_data_type(mut out, ty)
            append_format(mut out, f" @{idx}")
        },
        Operation.StaticAddress(id) => {
            let idx = id.index
            append_format(mut out, f"static_addr @static{idx}")
        },
        Operation.LoadStorage(place) => append_format(mut out, f"load %{place}"),
        Operation.StoreStorage(place, val) => append_format(mut out, f"store %{place}, %{val}"),
        Operation.ProjectOptionalCell(val) => append_format(mut out, f"project_opt_cell %{val}"),
        Operation.ReplaceOptionalCell(id, place, val) => {
            out.push_str("replace_opt_cell ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{place}, %{val}")
        },
        Operation.AtomicOrder(order) => {
            out.push_str("atomic_order ")
            append_ordering(mut out, order)
        },
        Operation.AtomicLoad(place, order) => append_format(mut out, f"atomic_load %{place}, %{order}"),
        Operation.AtomicCompareExchange(place, expected, desired, succ, fail) =>
            append_format(mut out, f"atomic_cmpxchg %{place}, %{expected}, %{desired}, %{succ}, %{fail}"),
        Operation.ConstructArray(arr, vals) => {
            let elem = arr.element.spelling()
            let cnt = arr.count
            append_format(mut out, f"array [{elem}; {cnt}](")
            append_slots(mut out, vals)
            out.push(')')
        },
        Operation.RepeatArray(arr, val) => {
            let elem = arr.element.spelling()
            let cnt = arr.count
            append_format(mut out, f"repeat [{elem}; {cnt}] %{val}")
        },
        Operation.IndexArray(arr, base, idx, sc) => {
            let elem = arr.element.spelling()
            let s = sc.spelling()
            append_format(mut out, f"index_array {elem} %{base}[%{idx}: {s}]")
        },
        Operation.IntegerBigEndianBytes(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"be_bytes {s} %{val}")
        },
        Operation.InitOwned(root, val) => append_format(mut out, f"init_owned root#{root}, %{val}"),
        Operation.MoveOwned(root) => append_format(mut out, f"move_owned root#{root}"),
        Operation.BorrowOwned(root, mutable) => {
            let mode = if mutable { "mut" } else { "read" }
            append_format(mut out, f"borrow_owned {mode} root#{root}")
        },
        Operation.DropOwned(root) => append_format(mut out, f"drop_owned root#{root}"),
        Operation.SplitOwned(id, root, fields) => {
            out.push_str("split_owned ")
            append_product_id(mut out, id)
            append_format(mut out, f" root#{root} (")
            append_optional_slots(mut out, fields)
            out.push(')')
        },
        Operation.OwnedOptionalPresent(root) => append_format(mut out, f"owned_opt_present root#{root}"),
        Operation.StoreOptionalField(id, root, member, val) => {
            out.push_str("store_opt_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} root#{root}, ")
            if let present(v) = val { append_format(mut out, f"%{v}") } else { out.push_str("none") }
        },
        Operation.BorrowOptionalField(id, root, member) => {
            out.push_str("borrow_opt_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} root#{root}")
        },
        Operation.DropOptionalField(id, root, member) => {
            out.push_str("drop_opt_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} root#{root}")
        },
        Operation.ProjectStorage(id, member, place) => {
            out.push_str("project_storage ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} %{place}")
        },
        Operation.LoadField(id, member, val) => {
            out.push_str("load_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} %{val}")
        },
        Operation.ProjectByteTail(id, val) => {
            out.push_str("project_byte_tail ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{val}")
        },
        Operation.ProjectOptionalField(id, field_id, root, member) => {
            out.push_str("project_opt_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} (")
            append_product_id(mut out, field_id)
            append_format(mut out, f") root#{root}")
        },
        Operation.ByteFromRef(val) => append_format(mut out, f"byte_from_ref %{val}"),
        Operation.ByteTransmute(id, val) => {
            out.push_str("byte_transmute ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{val}")
        },
        Operation.ByteReborrow(id, val) => {
            out.push_str("byte_reborrow ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{val}")
        },
        Operation.Arithmetic(kind, sc, lhs, rhs) => {
            let k = arithmetic_name(kind)
            let s = sc.spelling()
            append_format(mut out, f"{k}.{s} %{lhs}, %{rhs}")
        },
        Operation.Float(sc, bits) => {
            let s = sc.spelling()
            append_format(mut out, f"float {s} bits({bits})")
        },
        Operation.Negate(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"neg.{s} %{val}")
        },
        Operation.TrailingZeros(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"cttz.{s} %{val}")
        },
        Operation.WrappingSub(sc, lhs, rhs) => {
            let s = sc.spelling()
            append_format(mut out, f"wrapping_sub.{s} %{lhs}, %{rhs}")
        },
        Operation.WrappingAdd(sc, lhs, rhs) => {
            let s = sc.spelling()
            append_format(mut out, f"wrapping_add.{s} %{lhs}, %{rhs}")
        },
        Operation.WrappingMul(sc, lhs, rhs) => {
            let s = sc.spelling()
            append_format(mut out, f"wrapping_mul.{s} %{lhs}, %{rhs}")
        },
        Operation.RotateRight(sc, lhs, rhs) => {
            let s = sc.spelling()
            append_format(mut out, f"rotr.{s} %{lhs}, %{rhs}")
        },
        Operation.Bitwise(kind, sc, lhs, rhs) => {
            let k = bitwise_name(kind)
            let s = sc.spelling()
            append_format(mut out, f"{k}.{s} %{lhs}, %{rhs}")
        },
        Operation.Shift(kind, sc, rsc, lhs, rhs) => {
            let k = shift_name(kind)
            let s = sc.spelling()
            let rs = rsc.spelling()
            append_format(mut out, f"{k}.{s} %{lhs}, %{rhs}: {rs}")
        },
        Operation.Compare(kind, sc, lhs, rhs) => {
            let k = comparison_name(kind)
            let s = sc.spelling()
            append_format(mut out, f"cmp.{k}.{s} %{lhs}, %{rhs}")
        },
        Operation.Cast(from, to, val) => {
            let f = from.spelling()
            let t = to.spelling()
            append_format(mut out, f"cast {f} -> {t} %{val}")
        },
        Operation.NullPointer(pt) => {
            out.push_str("null ")
            append_pointer_type(mut out, pt)
        },
        Operation.PointerEqual(eq, lhs, rhs) => {
            let op = if eq { "ptr_eq" } else { "ptr_ne" }
            append_format(mut out, f"{op} %{lhs}, %{rhs}")
        },
        Operation.PointerAdd(sc, base, offset) => {
            let s = sc.spelling()
            append_format(mut out, f"ptr_add.{s} %{base}, %{offset}")
        },
        Operation.PointerCast(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"ptr_cast.{s} %{val}")
        },
        Operation.PointerReadUnaligned(sc, val) => {
            let s = sc.spelling()
            append_format(mut out, f"ptr_read_unaligned.{s} %{val}")
        },
        Operation.Ext(ext) => {
            let k = ext.kind
            let fl = ext.flags
            let a = ext.a
            let b = ext.b
            let c = ext.c
            out.push_str("ext#")
            append_format(mut out, f"{k}(flags={fl}, ")
            append_data_type(mut out, ext.decode_type())
            append_format(mut out, f", %{a}, %{b}, %{c})")
        },
        Operation.ByteSliceToRaw(acc, val) => {
            out.push_str("slice_to_raw ")
            append_access(mut out, acc)
            append_format(mut out, f" %{val}")
        },
        Operation.RawToByteSlice(val) => append_format(mut out, f"raw_to_slice %{val}"),
        Operation.FunctionAddress(id, contract) => {
            out.push_str("fn_addr ")
            append_fn_id(mut out, id)
            append_format(mut out, f" callable#{contract}")
        },
        Operation.EraseView(table, place) => {
            let shape = table.shape
            append_format(mut out, f"erase %{place} erased#{shape}")
        },
        Operation.ErasedData(subject, _) => append_format(mut out, f"erased_data %{subject}"),
        Operation.ErasedSize(subject) => append_format(mut out, f"erased_size %{subject}"),
        Operation.ErasedAlign(subject) => append_format(mut out, f"erased_align %{subject}"),
        Operation.ErasedDrop(subject) => append_format(mut out, f"erased_drop %{subject}"),
        Operation.ErasedCall(subject, method, args) => {
            append_format(mut out, f"erased_call %{subject} method#{method}(")
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.ErasedUpcast(subject, parent) => append_format(mut out, f"erased_upcast %{subject} parent#{parent}"),
        Operation.IndirectCall(callee, contract, args, has_err) => {
            let mode = if has_err { "indirect_capture_call" } else { "indirect_call" }
            append_format(mut out, f"{mode} %{callee} callable#{contract}(")
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.Call(id, args) => {
            out.push_str("call ")
            append_fn_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.RawWitnessCall(id, witness, args) => {
            out.push_str("witness_call ")
            append_fn_id(mut out, id)
            append_format(mut out, f" witness=%{witness}(")
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.CaptureCall(id, args) => {
            out.push_str("capture_call ")
            append_fn_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.CallVariadic(id, args, vtypes) => {
            out.push_str("call_variadic ")
            append_fn_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push_str("; ")
            for i in 0usize..vtypes.len() {
                if i != 0usize { out.push_str(", ") }
                append_data_type(mut out, vtypes[i])
            }
            out.push(')')
        },
        Operation.CallWithArrays(id, args, arrays) => {
            out.push_str("call_with_arrays ")
            append_fn_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            for arr in arrays.as_slice() {
                let pos = arr.position
                append_format(mut out, f"; arg#{pos}: [")
                append_slots(mut out, arr.values)
                out.push(']')
            }
            out.push(')')
        },
        Operation.ConstructOutcome(outcome, is_err, val) => {
            let tag = if is_err { "failure" } else { "success" }
            append_format(mut out, f"construct_outcome {tag} ")
            append_outcome_type(mut out, outcome)
            append_format(mut out, f" %{val}")
        },
        Operation.ConstructOptional(payload, val) => {
            out.push_str("construct_optional ")
            append_copy_payload(mut out, payload)
            if let present(v) = val { append_format(mut out, f" present(%{v})") }
            else { out.push_str(" none") }
        },
        Operation.Construct(id, args) => {
            out.push_str("construct ")
            append_product_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.ConstructStorage(id, args) => {
            out.push_str("construct_storage ")
            append_product_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push(')')
        },
        Operation.InitializeResultField(id, member, val) => {
            out.push_str("init_result_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} %{val}")
        },
        Operation.ReadResultField(id, member) => {
            out.push_str("read_result_field ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member}")
        },
        Operation.FinishResult => out.push_str("finish_result"),
        Operation.Project(id, member, val) => {
            out.push_str("project ")
            append_product_id(mut out, id)
            append_format(mut out, f".{member} %{val}")
        },
        Operation.StaticView(bytes, is_text) => {
            let kind = if is_text { "static_text" } else { "static_bytes" }
            append_format(mut out, f"{kind} ")
            append_bytes_escaped(mut out, bytes.as_slice())
        },
        Operation.StaticArrayIndex(array, idx, sc) => {
            let s = sc.spelling()
            append_format(mut out, f"static_array_index @static_array{array}[%{idx}: {s}]")
        },
        Operation.StaticArrayView(array) => append_format(mut out, f"static_array_view @static_array{array}"),
        Operation.SliceLength(val) => append_format(mut out, f"slice_len %{val}"),
        Operation.SliceIndex(base, idx, sc, ty, place) => {
            let s = sc.spelling()
            let kind = if place { "slice_index_place" } else { "slice_index" }
            append_format(mut out, f"{kind} %{base}[%{idx}: {s}]: ")
            append_data_type(mut out, ty)
        },
        Operation.SliceRange(base, start, end, inclusive, ty) => {
            let dots = if inclusive { "..=" } else { ".." }
            append_format(mut out, f"slice_range %{base}[%{start}{dots}")
            if let present(e) = end { append_format(mut out, f"%{e}") }
            out.push_str("]: ")
            append_data_type(mut out, ty)
        },
        Operation.StackSlice(site, id, vals) => {
            append_format(mut out, f"stack_slice temp#{site} ")
            append_product_id(mut out, id)
            out.push('(')
            append_slots(mut out, vals)
            out.push(')')
        },
        Operation.SliceLiteral(elem, vals) => {
            out.push_str("slice_literal [")
            append_slice_element(mut out, elem)
            out.push_str("](")
            append_slots(mut out, vals)
            out.push(')')
        },
        Operation.CallerLocation(id) => {
            out.push_str("caller_location ")
            append_product_id(mut out, id)
        },
        Operation.ByteArrayView(site, place, len, writable, desc) => {
            let mode = if writable { "mut" } else { "read" }
            append_format(mut out, f"byte_array_view {mode} temp#{site} %{place}[0..{len}]")
            if let present(id) = desc {
                out.push_str(" desc=")
                append_product_id(mut out, id)
            }
        },
        Operation.ByteSliceReborrow(site, val, writable, desc) => {
            let mode = if writable { "mut" } else { "read" }
            append_format(mut out, f"byte_slice_reborrow {mode} temp#{site} %{val}")
            if let present(id) = desc {
                out.push_str(" desc=")
                append_product_id(mut out, id)
            }
        },
        Operation.TextBytes(val) => append_format(mut out, f"text_bytes %{val}"),
        Operation.ByteParts(id, val) => {
            out.push_str("byte_parts ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{val}")
        },
        Operation.InlineAssembly(asm) => {
            let inputs = asm.inputs.len()
            let outputs = asm.outputs.len()
            append_format(mut out, f"asm(inputs={inputs}, outputs={outputs})")
        },
        Operation.AssemblyOutput(inst, idx) => append_format(mut out, f"asm_output %{inst}.{idx}")
    }
}

fn append_invoke_target(mut out: String, read target: InvokeTarget): Unit {
    match target {
        InvokeTarget.Direct(id) => append_fn_id(mut out, id),
        InvokeTarget.DirectOwned(id, ok, err) => {
            out.push_str("owned ")
            append_fn_id(mut out, id)
            out.push_str(" (ok=")
            if let present(r) = ok { append_format(mut out, f"root#{r}") } else { out.push('_') }
            out.push_str(", err=")
            if let present(r) = err { append_format(mut out, f"root#{r}") } else { out.push('_') }
            out.push(')')
        },
        InvokeTarget.Indirect(callee, contract) => append_format(mut out, f"indirect %{callee} callable#{contract}")
    }
}

fn append_terminator(mut out: String, read terminator: Terminator): Unit {
    match terminator {
        Terminator.Return(val) => append_format(mut out, f"return %{val}"),
        Terminator.Raise(val) => append_format(mut out, f"raise %{val}"),
        Terminator.Jump(edge) => {
            out.push_str("jump ")
            append_edge(mut out, edge)
        },
        Terminator.Branch(cond, yes, no) => {
            append_format(mut out, f"branch %{cond} -> ")
            append_edge(mut out, yes)
            out.push_str(", ")
            append_edge(mut out, no)
        },
        Terminator.Abort => out.push_str("abort"),
        Terminator.Panic(msg) => append_format(mut out, f"panic %{msg}"),
        Terminator.CallNever(id, args, _, _) => {
            out.push_str("call_never ")
            append_fn_id(mut out, id)
            out.push('(')
            append_slots(mut out, args)
            out.push(')')
        },
        Terminator.Invoke(target, args, ok, err, _) => {
            out.push_str("invoke ")
            append_invoke_target(mut out, target)
            out.push('(')
            append_slots(mut out, args)
            out.push_str(") -> ok: ")
            if let present(edge) = ok.as_view() { append_edge(mut out, edge) } else { out.push_str("none") }
            out.push_str(", err: ")
            append_edge(mut out, err)
        },
        Terminator.SwitchOutcome(outcome, val, ok, err) => {
            out.push_str("switch_outcome ")
            append_outcome_type(mut out, outcome)
            append_format(mut out, f" %{val} -> ")
            append_edge(mut out, ok)
            out.push_str(", ")
            append_edge(mut out, err)
        },
        Terminator.SwitchOptional(payload, val, some, none_edge) => {
            out.push_str("switch_optional ")
            append_copy_payload(mut out, payload)
            append_format(mut out, f" %{val} -> ")
            append_edge(mut out, some)
            out.push_str(", ")
            append_edge(mut out, none_edge)
        },
        Terminator.SwitchOwnedOutcome(outcome, root, ok_r, err_r, ok, err) => {
            out.push_str("switch_owned_outcome ")
            append_outcome_type(mut out, outcome)
            append_format(mut out, f" root#{root} -> ")
            if let present(r) = ok_r { append_format(mut out, f"root#{r} ") }
            append_edge(mut out, ok)
            out.push_str(", ")
            if let present(r) = err_r { append_format(mut out, f"root#{r} ") }
            append_edge(mut out, err)
        },
        Terminator.SwitchOwnedOptional(payload, root, out_r, some, none_edge) => {
            out.push_str("switch_owned_optional ")
            append_copy_payload(mut out, payload)
            append_format(mut out, f" root#{root} (out=root#{out_r}) -> ")
            append_edge(mut out, some)
            out.push_str(", ")
            append_edge(mut out, none_edge)
        },
        Terminator.BranchVariant(id, tag, val, yes, no) => {
            out.push_str("branch_variant ")
            append_enum_id(mut out, id)
            append_format(mut out, f"#{tag} %{val} -> ")
            append_edge(mut out, yes)
            out.push_str(", ")
            append_edge(mut out, no)
        },
        Terminator.BranchOwnedVariant(id, tag, root, fields, yes, no) => {
            out.push_str("branch_owned_variant ")
            append_enum_id(mut out, id)
            append_format(mut out, f"#{tag} root#{root} (")
            append_optional_slots(mut out, fields)
            out.push_str(") -> ")
            append_edge(mut out, yes)
            out.push_str(", ")
            append_edge(mut out, no)
        },
        Terminator.BranchReadVariant(id, tag, val, yes, no) => {
            out.push_str("branch_read_variant ")
            append_enum_id(mut out, id)
            append_format(mut out, f"#{tag} %{val} -> ")
            append_edge(mut out, yes)
            out.push_str(", ")
            append_edge(mut out, no)
        },
        Terminator.BranchOptionalCell(id, val, yes, no) => {
            out.push_str("branch_opt_cell ")
            append_product_id(mut out, id)
            append_format(mut out, f" %{val} -> ")
            append_edge(mut out, yes)
            out.push_str(", ")
            append_edge(mut out, no)
        }
    }
}

pub parent fn format_native_ir(read verified: VerifiedProgram): String {
    let program = verified.program()
    var out = new()
    if let present(entry) = program.entry {
        out.push_str("entry ")
        append_fn_id(mut out, entry)
        out.push('\n')
    }
    for index in 0usize..program.static_arrays.len() {
        let array = read program.static_arrays[index]
        let elem = array.element.spelling()
        let count = array.values.len()
        let kind = if array.static_storage { "static_array" } else { "const_array" }
        append_format(mut out, f"{kind} @static_array{index}: [{elem}; {count}]\n")
    }
    for index in 0usize..program.statics.len() {
        append_format(mut out, f"static @static{index}: ")
        match program.statics[index].initializer {
            StaticInitializer.Scalar(sc, val) | StaticInitializer.MutableScalar(sc, val) => {
                let s = sc.spelling()
                append_format(mut out, f"{s} = {val}")
            },
            StaticInitializer.AtomicNull(sc) => {
                let s = sc.spelling()
                append_format(mut out, f"atomic {s} = null")
            },
            StaticInitializer.EmptyOptionalCell(id) => {
                out.push_str("cell ")
                append_product_id(mut out, id)
                out.push_str(" = none")
            }
        }
        out.push('\n')
    }
    for index in 0usize..program.callables.len() {
        let sig = read program.callables[index]
        append_format(mut out, f"callable#{index}(")
        for p in 0usize..sig.parameters.len() {
            if p != 0usize { out.push_str(", ") }
            append_data_type(mut out, sig.parameters[p])
        }
        out.push_str("): ")
        if let present(outcome) = sig.outcome { append_outcome_type(mut out, outcome) }
        else { out.push_str(sig.result.spelling()) }
        if let present(err) = sig.error {
            out.push_str(" throws ")
            append_copy_payload(mut out, err)
        }
        if sig.unsafe_call { out.push_str(" unsafe") }
        out.push('\n')
    }
    for module_index in 0usize..program.modules.len() {
        let module_ir = read program.modules[module_index]
        for index in 0usize..module_ir.products.len() {
            let present(item) = module_ir.products[index].as_view() else { continue }
            append_format(mut out, f"type product#{module_index}.{index} {{")
            for f in 0usize..item.fields.len() {
                if f != 0usize { out.push_str(", ") }
                append_data_type(mut out, item.fields[f])
            }
            out.push('}')
            if item.copyable { out.push_str(" copy") }
            if item.byte_tail { out.push_str(" byte_tail") }
            if let present(dest) = item.destructor {
                out.push_str(" drop=")
                append_fn_id(mut out, dest)
            }
            out.push('\n')
        }
        for index in 0usize..module_ir.enumerations.len() {
            let present(item) = module_ir.enumerations[index].as_view() else { continue }
            let count = item.variants.len()
            append_format(mut out, f"enum enum#{module_index}.{index} variants={count}")
            if item.copyable { out.push_str(" copy") }
            out.push('\n')
        }
        for function_index in 0usize..module_ir.functions.len() {
            let function = read module_ir.functions[function_index]
            append_format(mut out, f"fn @{module_index}.{function_index}(")
            for p in 0usize..function.parameters.len() {
                if p != 0usize { out.push_str(", ") }
                append_format(mut out, f"p{p}: ")
                append_data_type(mut out, function.parameters[p])
            }
            out.push_str("): ")
            append_data_type(mut out, function.result)
            if let present(err) = function.error {
                out.push_str(" throws ")
                append_data_type(mut out, err)
            }
            if let present(c_sym) = function.c_symbol.as_view() {
                out.push_str(" extern ")
                append_bytes_escaped(mut out, c_sym.name.as_slice())
            }
            if function.track_caller { out.push_str(" track_caller") }
            if function.unsafe_call { out.push_str(" unsafe") }
            match function.inline_hint {
                InlineHint.Default => {},
                InlineHint.Hint => out.push_str(" inline(hint)"),
                InlineHint.Always => out.push_str(" inline(always)"),
                InlineHint.Never => out.push_str(" inline(never)")
            }
            if function.blocks.is_empty() {
                out.push_str(";\n")
                continue
            }
            out.push_str(" {\n")
            for r in 0usize..function.owned.len() {
                let root = function.owned[r]
                append_format(mut out, f"  owned root#{r}: ")
                append_data_type(mut out, root.value_type)
                if let present(p) = root.parameter { append_format(mut out, f" = p{p}") }
                out.push('\n')
            }
            for block_id in 0usize..function.blocks.len() {
                let block = read function.blocks[block_id]
                append_format(mut out, f"  b{block_id}(")
                for bp in 0usize..block.parameters.len() {
                    if bp != 0usize { out.push_str(", ") }
                    append_format(mut out, f"%{bp}: ")
                    append_data_type(mut out, block.parameters[bp])
                }
                out.push_str("):\n")
                let base = block.parameters.len()
                for idx in 0usize..block.instructions.len() {
                    let slot = base + idx
                    append_format(mut out, f"    %{slot} = ")
                    append_operation(mut out, block.instructions[idx].operation)
                    out.push('\n')
                }
                out.push_str("    ")
                append_terminator(mut out, block.terminator)
                out.push('\n')
            }
            out.push_str("}\n")
        }
    }
    out
}
