import alloc.vec.List
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, FieldType, ProductId, SliceBacking, SliceElement, TypeId }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, ProductDemand, ValueType, checked_fact, child, integer, node }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.types.type_resolution.tuple_key_from_values
import super.super.store_support.{ store_types_compatible, store_unify }
import super.match_checks.{ static_bytes_field }
import super.variant_matching.{ tuple_has_placeholder }

pub parent fn join_branch_values<region r>(read context: Context<region r>, mut body: Body, left: ValueType?, right: ValueType?,
    span: Span): ValueType? throws CheckError {
    if let present(ValueType.Product(p1)) = left, let present(ValueType.Product(p2)) = right, !p1.is(p2),
        let present(joined) = try join_tuple_or_demand(context, mut body, p1, p2, span) {
        return present(joined)
    }
    if let present(ValueType.Optional(nylon_types.CopyPayload.Product(p1))) = left,
        let present(ValueType.Optional(nylon_types.CopyPayload.Product(p2))) = right, !p1.is(p2),
        let present(ValueType.Product(p)) = try join_tuple_or_demand(context, mut body, p1, p2, span) {
        return present(ValueType.Optional(nylon_types.CopyPayload.Product(p)))
    }
    try join_match(context, mut body, left, right, span)
}

fn rewrite_tuple_product<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target: ProductId): Unit {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    let target_kind = context.declarations[target.module_index].products[target.index].members.kind
    if !target_kind.is(NodeKind.Tuple) && !target_kind.is(NodeKind.TypeTuple) { return }
    let present(fact) = checked_fact(body, id) else { return }
    let present(ValueType.Product(old)) = fact.scalar else { return }
    if old.is(target) { return }
    let old_kind = context.declarations[old.module_index].products[old.index].members.kind
    if !old_kind.is(NodeKind.Tuple) && !old_kind.is(NodeKind.TypeTuple) { return }
    match item.kind {
        NodeKind.Tuple => {
            let fields = read context.layouts[target.module_index][target.index].fields
            if (item.children.end - item.children.begin) as usize != fields.len() { return }
            body.record(id, Fact(present(ValueType.Product(target)), present(Binding.Construct(target)), none))
            for i in 0usize..fields.len() {
                let elem_id = child(parsed, item, i as u32)
                let ftid = fields[i].field_type.id()
                if let present(cp) = context.types.store.optional_payload_of(DataType.Store(ftid)) {
                    rewrite_optional_branch(context, mut body, elem_id, cp)
                } else if context.types.store.is_optional(ftid) {
                    rewrite_store_optional_branch(context, mut body, elem_id, ftid)
                } else if let present(sub_p) = context.types.store.product_of(DataType.Store(ftid)) {
                    rewrite_tuple_product(context, mut body, elem_id, sub_p)
                }
            }
        },
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            if item.children.end > item.children.begin {
                rewrite_tuple_product(context, mut body, child(parsed, item, 0u32), target)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            if item.children.end > item.children.begin {
                rewrite_tuple_product(context, mut body, parsed.children[(item.children.end - 1u32) as usize], target)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_tuple_product(context, mut body, child(parsed, item, 1u32), target) }
            if count >= 3u32 { rewrite_tuple_product(context, mut body, child(parsed, item, 2u32), target) }
        },
        NodeKind.Match => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_tuple_product(context, mut body, child(parsed, arm, ac - 1u32), target) }
            }
        },
        _ => {}
    }
}

fn rewrite_optional_branch<region r>(read context: Context<region r>, mut body: Body, id: NodeId, cp: nylon_types.CopyPayload): Unit {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, id)
    let target_val = present(ValueType.Optional(cp))
    let fact_opt = checked_fact(body, id)
    if item.kind.is(NodeKind.None) {
        body.record(id, Fact(target_val, none, none))
        return
    }
    let (binding, integer) = if let present(fact) = fact_opt {
        let ok_scalar = match fact.scalar {
            present(ValueType.Optional(_)) => true,
            present(ValueType.Store(tid)) => context.types.store.is_unresolved_none(tid) || context.types.store.is_optional(tid),
            _ => false
        }
        if !ok_scalar { return }
        (fact.binding, fact.integer)
    } else {
        if !item.kind.is(NodeKind.Block) && !item.kind.is(NodeKind.Group) && !item.kind.is(NodeKind.Unsafe) { return }
        (none, none)
    }
    match item.kind {
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_optional_branch(context, mut body, child(parsed, item, 0u32), cp)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_optional_branch(context, mut body, parsed.children[(item.children.end - 1u32) as usize], cp)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(target_val, binding, integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_optional_branch(context, mut body, child(parsed, item, 1u32), cp) }
            if count >= 3u32 { rewrite_optional_branch(context, mut body, child(parsed, item, 2u32), cp) }
        },
        NodeKind.Match => {
            body.record(id, Fact(target_val, binding, integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_optional_branch(context, mut body, child(parsed, arm, ac - 1u32), cp) }
            }
        },
        NodeKind.Present => {
            body.record(id, Fact(target_val, binding, integer))
            if let nylon_types.CopyPayload.Product(sub_p) = cp {
                if item.children.end > item.children.begin {
                    rewrite_tuple_product(context, mut body, child(parsed, item, 0u32), sub_p)
                }
            }
        },
        NodeKind.Call => {
            let callee = node(parsed, child(parsed, item, 0u32))
            if callee.kind.is(NodeKind.Name) && read bytes[callee.span.begin as usize..callee.span.end as usize] == b"present" {
                body.record(id, Fact(target_val, binding, integer))
                if let nylon_types.CopyPayload.Product(sub_p) = cp {
                    let args = node(parsed, child(parsed, item, 1u32))
                    if args.children.end - args.children.begin == 1u32 {
                        rewrite_tuple_product(context, mut body, child(parsed, args, 0u32), sub_p)
                    }
                }
            }
        },
        _ => {}
    }
}

fn rewrite_store_optional_branch<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target_tid: TypeId): Unit {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    let target_val = present(ValueType.Store(target_tid))
    if item.kind.is(NodeKind.None) {
        body.record(id, Fact(target_val, none, none))
        return
    }
    let (binding, integer) = if let present(fact) = checked_fact(body, id) {
        let ok_scalar = match fact.scalar {
            present(ValueType.Store(tid)) => context.types.store.is_unresolved_none(tid) || context.types.store.is_optional(tid),
            _ => false
        }
        if !ok_scalar { return }
        (fact.binding, fact.integer)
    } else {
        if !item.kind.is(NodeKind.Block) && !item.kind.is(NodeKind.Group) && !item.kind.is(NodeKind.Unsafe) { return }
        (none, none)
    }
    match item.kind {
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_store_optional_branch(context, mut body, child(parsed, item, 0u32), target_tid)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_store_optional_branch(context, mut body, parsed.children[(item.children.end - 1u32) as usize], target_tid)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(target_val, binding, integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_store_optional_branch(context, mut body, child(parsed, item, 1u32), target_tid) }
            if count >= 3u32 { rewrite_store_optional_branch(context, mut body, child(parsed, item, 2u32), target_tid) }
        },
        NodeKind.Match => {
            body.record(id, Fact(target_val, binding, integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_store_optional_branch(context, mut body, child(parsed, arm, ac - 1u32), target_tid) }
            }
        },
        _ => {}
    }
}

fn expression_is_unresolved_none(read parsed: Parsed, id: NodeId): bool {
    let item = node(parsed, id)
    match item.kind {
        NodeKind.None => true,
        NodeKind.Group | NodeKind.Unsafe =>
            item.children.end > item.children.begin && expression_is_unresolved_none(parsed, child(parsed, item, 0u32)),
        NodeKind.Block =>
            item.children.end > item.children.begin &&
            expression_is_unresolved_none(parsed, parsed.children[(item.children.end - 1u32) as usize]),
        NodeKind.If => {
            let count = item.children.end - item.children.begin
            count >= 3u32 &&
                expression_is_unresolved_none(parsed, child(parsed, item, 1u32)) &&
                expression_is_unresolved_none(parsed, child(parsed, item, 2u32))
        },
        NodeKind.Match => {
            var any_arm = false
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac < 2u32 || !expression_is_unresolved_none(parsed, child(parsed, arm, ac - 1u32)) { return false }
                any_arm = true
            }
            any_arm
        },
        _ => false
    }
}

internal fn rewrite_branch_result<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target: ValueType): Unit {
    match target {
        ValueType.Product(p) => { rewrite_tuple_product(context, mut body, id, p) },
        ValueType.Optional(cp) => { rewrite_optional_branch(context, mut body, id, cp) },
        ValueType.Store(tid) => {
            if context.types.store.is_optional(tid) {
                rewrite_store_optional_branch(context, mut body, id, tid)
            }
        },
        _ => {}
    }
}

internal fn coerce_placeholder_value<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    actual: ValueType?, expected: ValueType): bool {
    let present(val) = actual else { return false }
    let store = read context.types.store
    match (val, expected) {
        (ValueType.Store(tid), ValueType.Optional(cp2)) => {
            if store.is_unresolved_none(tid) && expression_is_unresolved_none(context.source.syntax, id) {
                rewrite_optional_branch(context, mut body, id, cp2)
                return true
            }
            false
        },
        (ValueType.Store(tid), ValueType.Store(exp_tid)) => {
            if store.is_unresolved_none(tid) && store.is_optional(exp_tid) &&
                expression_is_unresolved_none(context.source.syntax, id) {
                rewrite_store_optional_branch(context, mut body, id, exp_tid)
                return true
            }
            false
        },
        (ValueType.Product(p1), ValueType.Product(p2)) => {
            if !p1.is(p2) && tuple_has_placeholder(context, actual) && join_tuple_products(context, p1, p2).is_present() {
                rewrite_tuple_product(context, mut body, id, p2)
                return true
            }
            false
        },
        (ValueType.Optional(cp1), ValueType.Optional(cp2)) => {
            if store.copy_value_type(cp1).is(store.copy_value_type(cp2)) { return false }
            let ok = match (cp1, cp2) {
                (nylon_types.CopyPayload.Product(p1), nylon_types.CopyPayload.Product(p2)) =>
                    tuple_has_placeholder(context, present(ValueType.Product(p1))) &&
                    join_tuple_products(context, p1, p2).is_present(),
                _ => false
            }
            if ok {
                rewrite_optional_branch(context, mut body, id, cp2)
                return true
            }
            false
        },
        _ => false
    }
}

fn field_to_tuple_value(read store: nylon_types.TypeStore, field: FieldType): ValueType? {
    let tid = field.id()
    let dt = DataType.Store(tid)
    if store.is_unresolved_none(tid) { return present(ValueType.Store(tid)) }
    if let present(s) = dt.scalar() { return present(ValueType.Concrete(s)) }
    if let present(p) = store.product_of(dt) { return present(ValueType.Product(p)) }
    if let present(p) = store.read_product_place(dt) { return present(ValueType.ReadProduct(p)) }
    if let present(p) = store.read_byte_product_of(dt) { return present(ValueType.ReadByteProduct(p)) }
    if let present((p, backing)) = store.region_product_of(dt) { return present(ValueType.RegionProduct(p, backing)) }
    if let present((p, backing)) = store.exclusive_byte_descriptor_of(dt) { return present(ValueType.ExclusiveByteDescriptor(p, backing)) }
    if let present(e) = store.enumeration_of(dt) { return present(ValueType.Enumeration(e)) }
    if let present(o) = store.outcome_of(dt) { return present(ValueType.Outcome(o)) }
    if let present(cp) = store.optional_payload_of(dt) { return present(ValueType.Optional(cp)) }
    if let present(backing) = store.text_backing_of(dt) { return present(ValueType.Text(backing)) }
    if let present((element, backing)) = store.tracked_slice_of(dt) { return present(ValueType.TrackedSlice(element, backing)) }
    if let present(backing) = store.mutable_bytes_of(dt) { return present(ValueType.MutableBytes(backing)) }
    if let present(access) = store.byte_slice_pointer_of(dt) { return present(ValueType.ByteSlicePointer(access)) }
    if static_bytes_field(store, field) { return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) }
    if !store.is_byte_tail_field(field) && !store.is_mutable_region_bytes_field(field) &&
        store.field_region_product_of(field).is_none() && store.field_erased_mut_write_of(field).is_none() &&
        store.field_erased_pointer_of(field).is_none() && store.field_slice_of(field).is_none() &&
        store.array_of(dt).is_none() && !store.is_callable(tid) {
        return present(ValueType.Store(tid))
    }
    none
}

internal fn join_tuple_products<region r>(read context: Context<region r>, left: ProductId, right: ProductId): ValueType? {
    let lk = context.declarations[left.module_index].products[left.index].members.kind
    let rk = context.declarations[right.module_index].products[right.index].members.kind
    if (!lk.is(NodeKind.Tuple) && !lk.is(NodeKind.TypeTuple)) || (!rk.is(NodeKind.Tuple) && !rk.is(NodeKind.TypeTuple)) {
        return none
    }
    let lf = read context.layouts[left.module_index][left.index].fields
    let rf = read context.layouts[right.module_index][right.index].fields
    if lf.len() != rf.len() { return none }
    let store = read context.types.store
    var l_ph = 0usize
    var r_ph = 0usize
    var l_only = false
    var r_only = false
    var merged = List<ValueType>()
    var can_merge = true
    for i in 0usize..lf.len() {
        let a = lf[i].field_type
        let b = rf[i].field_type
        let ax = a.id()
        let ay = b.id()
        let dtx = DataType.Store(ax)
        let dty = DataType.Store(ay)
        let a_ph = store.is_unresolved_none(ax)
        let b_ph = store.is_unresolved_none(ay)
        if a_ph { l_ph += 1usize }
        if b_ph { r_ph += 1usize }
        if a_ph && !b_ph { r_only = true }
        if b_ph && !a_ph { l_only = true }
        let ok = if a_ph && b_ph {
            true
        } else if a_ph {
            store.optional_payload_of(dty).is_present() || store.is_optional(ay)
        } else if b_ph {
            store.optional_payload_of(dtx).is_present() || store.is_optional(ax)
        } else if let present(ox) = store.optional_payload_of(dtx), let present(oy) = store.optional_payload_of(dty) {
            ox.same_value_type(oy)
        } else if let present(sx) = dtx.scalar(), let present(sy) = dty.scalar() {
            sx.is(sy)
        } else if let present(px) = store.product_of(dtx), let present(py) = store.product_of(dty) {
            px.is(py)
        } else if let present((px, acc_x)) = store.product_place(dtx), let present((py, acc_y)) = store.product_place(dty) {
            px.is(py) && (acc_x as u32) == (acc_y as u32)
        } else if let present(px) = store.read_byte_product_of(dtx), let present(py) = store.read_byte_product_of(dty) {
            px.is(py)
        } else if let present((px, bx)) = store.region_product_of(dtx), let present((py, by)) = store.region_product_of(dty) {
            px.is(py) && bx.is(by)
        } else if let present((px, bx)) = store.exclusive_byte_descriptor_of(dtx), let present((py, by)) = store.exclusive_byte_descriptor_of(dty) {
            px.is(py) && bx.is(by)
        } else if let present(ex) = store.enumeration_of(dtx), let present(ey) = store.enumeration_of(dty) {
            ex.is(ey)
        } else if let present(ocx) = store.outcome_of(dtx), let present(ocy) = store.outcome_of(dty) {
            ocx.is(ocy)
        } else if let present(bx) = store.text_backing_of(dtx), let present(by) = store.text_backing_of(dty) {
            bx.is(by) || (
                (if let SliceBacking.Static | SliceBacking.Anonymous = bx { true } else { false }) &&
                (if let SliceBacking.Static | SliceBacking.Anonymous = by { true } else { false })
            )
        } else if let present((ex, bx)) = store.tracked_slice_of(dtx), let present((ey, by)) = store.tracked_slice_of(dty) {
            ex.is(ey) && bx.is(by)
        } else if let present(bx) = store.mutable_bytes_of(dtx), let present(by) = store.mutable_bytes_of(dty) {
            bx.is(by)
        } else if store.field_slice_of(a).is_present() && store.field_slice_of(b).is_present() {
            static_bytes_field(store, a) && static_bytes_field(store, b)
        } else if let present(bax) = store.byte_slice_pointer_of(dtx), let present(bay) = store.byte_slice_pointer_of(dty) {
            (bax as u32) == (bay as u32)
        } else {
            store_types_compatible(store, ax, ay)
        }
        if !ok { return none }
        let a_static_text = if let present(SliceBacking.Static) = store.text_backing_of(dtx) { true } else { false }
        let b_anon_text = if let present(SliceBacking.Anonymous) = store.text_backing_of(dty) { true } else { false }
        let chosen = if a_ph { b }
            else if a_static_text && b_anon_text { b }
            else { a }
        if let present(c) = field_to_tuple_value(store, chosen) { merged.push(c) } else { can_merge = false }
    }
    if l_only && r_only && can_merge, let present(key) = tuple_key_from_values(store, merged.as_slice()) {
        if let present(found) = context.tuples.get(key) { return present(ValueType.Product(*found)) }
    }
    present(ValueType.Product(if r_ph < l_ph { right } else { left }))
}

internal fn join_tuple_or_demand<region r>(read context: Context<region r>, mut body: Body, left: ProductId, right: ProductId,
    span: Span): ValueType? throws CheckError {
    let joined = join_tuple_products(context, left, right)
    if let present(ValueType.Product(_)) = joined, tuple_has_placeholder(context, joined) {
        let lf = read context.layouts[left.module_index][left.index].fields
        let rf = read context.layouts[right.module_index][right.index].fields
        if lf.len() == rf.len() {
            let store = read context.types.store
            var l_only = false
            var r_only = false
            var merged = List<ValueType>()
            var ok = true
            for i in 0usize..lf.len() {
                let a = lf[i].field_type
                let b = rf[i].field_type
                let ax = a.id()
                let ay = b.id()
                let a_ph = store.is_unresolved_none(ax)
                let b_ph = store.is_unresolved_none(ay)
                if a_ph && !b_ph { r_only = true }
                if b_ph && !a_ph { l_only = true }
                if let present(c) = field_to_tuple_value(store, if a_ph { b } else { a }) { merged.push(c) } else { ok = false }
            }
            if l_only && r_only && ok {
                let missing = if let present(key) = tuple_key_from_values(store, merged.as_slice()) {
                    context.tuples.get(key).is_none()
                } else { true }
                if missing {
                    let parsed = read context.source.syntax
                    let left_decl = context.declarations[left.module_index].products[left.index].declaration
                    let right_decl = context.declarations[right.module_index].products[right.index].declaration
                    let (target_mod, target_decl) = if left.module_index == context.owner.module_index &&
                        (node(parsed, left_decl).kind.is(NodeKind.Tuple) || node(parsed, left_decl).kind.is(NodeKind.TypeTuple)) {
                        (left.module_index, left_decl)
                    } else if right.module_index == context.owner.module_index &&
                        (node(parsed, right_decl).kind.is(NodeKind.Tuple) || node(parsed, right_decl).kind.is(NodeKind.TypeTuple)) {
                        (right.module_index, right_decl)
                    } else {
                        (left.module_index, left_decl)
                    }
                    body.product_demand = present(ProductDemand.TupleExpr(target_mod, target_decl, take merged, span))
                    throw unsupported_reason(span, CheckReason.TupleDemand)
                }
            }
        }
    }
    joined
}

internal fn join_view_types(read store: nylon_types.TypeStore, left: ValueType, right: ValueType): ValueType? {
    if let ValueType.Store(tid) = left, store.is_unresolved_none(tid) {
        match right {
            ValueType.Optional(_) | ValueType.ByteSlicePointer(_) => { return present(right) },
            ValueType.Store(rtid) => {
                if store.is_optional(rtid) || store.is_unresolved_none(rtid) { return present(right) }
            },
            _ => {}
        }
    }
    if let ValueType.Store(tid) = right, store.is_unresolved_none(tid) {
        match left {
            ValueType.Optional(_) | ValueType.ByteSlicePointer(_) => { return present(left) },
            ValueType.Store(ltid) => {
                if store.is_optional(ltid) || store.is_unresolved_none(ltid) { return present(left) }
            },
            _ => {}
        }
    }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(left) }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.Product(b) = right, a.is(b) { return present(left) }
    if let ValueType.Product(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.ReadProduct(b) = right, a.is(b) { return present(left) }
    if let ValueType.ReadProduct(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.Product(a) = left, let ValueType.ReadProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.ReadProduct(a) = left, let ValueType.Product(b) = right, a.is(b) { return present(left) }
    if let ValueType.RegionProduct(id, a) = left, let ValueType.RegionProduct(found, b) = right, id.is(found) {
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        if let (SliceBacking.Temporary(_), _) | (_, SliceBacking.Temporary(_)) = (a, b) { return none }
        return present(ValueType.RegionProduct(id, SliceBacking.Anonymous))
    }
    if left.is_text() && right.is_text() {
        let a = left.text_backing().or_panic()
        let b = right.text_backing().or_panic()
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        return present(ValueType.Text(SliceBacking.Anonymous))
    }
    if left.is_bytes() && right.is_bytes() && (left.is_byte_view() || right.is_byte_view()) {
        if let present(a) = left.byte_backing(), let present(b) = right.byte_backing() {
            if a.accepts(b) { return present(left) }
            if b.accepts(a) { return present(right) }
        }
        if let ValueType.ByteArray(_) = left { return present(right) }
        if let ValueType.ByteArray(_) = right { return present(left) }
        return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
    }
    none
}

fn join_match<region r>(read context: Context<region r>, mut body: Body, result: ValueType?, branch: ValueType?, span: Span): ValueType? throws CheckError {
    let present(value) = branch else { return result }
    let present(previous) = result else { return branch }
    if store_unify(context, mut body, previous, value) { return result }
    if store_unify(context, mut body, value, previous) { return branch }
    let joined = join_view_types(context.types.store, previous, value)
    if joined.is_present() { return joined }
    throw CheckError(CheckPhase.Type, span, "match arms must have the same result type")
}
