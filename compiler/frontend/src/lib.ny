import alloc.hash_map.{ Map, Set };
import alloc.string.String;
import alloc.vec.{ List, with_capacity };
import alloc.vec_deque;
import core.iter.Iterator;
import core.text.{ FromStr, Text, from_utf8_unchecked };
import nylon_foundation.Span;
import nylon_syntax.{ IndexRange, NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ CallableSignature, CSymbol, DataType, EffectPayload, EnumId, EnumRepresentation, FieldType, InlineHint,
    ObjectLayout, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import nylon_types.store.records.TypeId;
import types.type_registry.{ TypeRegistry, annotate_modules, check_interface_arguments, declare_nominals, define_nominals, link_all };

module declaration;
module checking;
module types;
module resolution;
module interface_solving;
pub module assembly;
pub module generics;

import declaration.constants;
import declaration.declaration_signatures.resolve_signatures;
import interface_solving.interfaces;
import interface_solving.interface_conformance.materialize_regional_witness;
import generics.specialization.specialize_consuming_method;
import types.type_resolution.{ collect_callable_types, collect_erased_types, record_callable_annotations, copy_payload_from_pointee, fill_erased_shapes, tuple_key, tuple_key_from_values };
import types.layouts.layout_products;
import resolution.imports.collect_scopes;
import checking.loans.{ LoanMode, PlacePath, PlaceRoot };
pub import declaration.source_items.{ active_items, prepare_test_functions, imported_module_candidates, module_declarations, refresh_inline_items,
    library_references };
pub import resolution.expansion.expand_modules;
import declaration.declaration_syntax.{ bare_signature, const_array_count, constructor_header, enumeration, function_attributes, generic_parameter,
    item_visibility, parameter_annotation, scalar_array_annotation, signature_header, signature_syntax, thin_pointer_access,
    tracking_requires_native };
pub import declaration.declaration_syntax.explicit_receiver;
import types.nominal_types.{ annotation_nominal, atomic_annotation, atomic_scalar_field, byte_slice_annotation, byte_slice_parameter,
    canonical_format_message, check_template_field, concrete_nominal, field_effect_payload, optional_cell_annotation,
    product_field_type, product_member, product_pointee, read_product_type, receiver_borrow_product, ref_cell_application,
    region_product_type, region_product_type_mut, signature_type, single_read_payload, sourced_borrow, thin_pointee };
pub import types.nominal_types.receiver_borrow_payload;
import generics.applications.{ all_default_parameters, binary_product_key, collect_product_applications, intern_enum_application,
    intern_product_application, intern_ref_cell };
import generics.generic_bodies.{ check_generic_body, check_generic_product_and_extension_methods, generic_type_argument, require_call_safety };
import resolution.name_lookup.{ constant_target, constructor_target, declared_module, function_target, generated_constructor, implicit_module,
    imported_module, inherent_instance_target, inherent_method_declaration, inside_module, module_path_target, module_step,
    module_target, mounted_module, parent_scope, ref_cell_new_root, static_method_path, visible_at, visible_inherent_method,
    visible_nominal };
pub import resolution.name_lookup.shadows_library;
import resolution.intrinsics.{ atomic_null_initializer, atomic_path, byte_pointer_intrinsic, caller_location, check_pointer_method,
    empty_cell_initializer, intrinsic_path, macro_reference_scope, operator_span, pointer_method, type_query, unshadowed_core };
import generics.obligations.{ check_generic_alias_bounds, check_generic_extension_region_constraints, dependent_enum_instance, dependent_enum_type, dependent_product_instance, dependent_product_type,
    nominal_bound, require_nominal_argument_bounds,
    resolve_generic_obligations };
import types.layout_queries.{ field_layout, object_layout };
import generics.specialization.{ bound_instance_method, checked_type_identity, default_witness_method, generic_call_argument,
    enum_witness_method, intern_specialization, named_type_identity, scalar_witness_method, specialize_call, specialize_read_call, specialize_typed_call,
    substitute, type_query_annotation };
import checking.places.{ cell_payload, cell_result_match, checked_fact, checked_place, constructor_field, consuming_operand, field_value_base,
    loan_place, optional_cell_deref, optional_cell_match, owned_product_field_place, place_is_borrowed, product_field,
    receiver_loan_initializer, require_borrow_field, require_cell_result_source,
    take_owned_place, ungroup };
import checking.arguments.{ call_argument, check_slice_range, format_argument, place_argument, raw_witness_call, readonly_array,
    record_read_wrappers };
import checking.body_checking.{ check_body, check_body_reporting, check_body_with_detail, infer_body_result, expression, finish_expression, tagged_expression };
pub import checking.body_checking.{ literal_condition, loop_label };
import declaration.declarations.{ check_foreign_symbols, collect, resolve_defaults };
import generics.materialization.{ append_usize_decimal, encode_hash_type, has_generic_extension_member, materialize_binary_product, materialize_escaping_closure,
    materialize_generic_apply_product, materialize_generic_enum_member, materialize_generic_member, materialize_generic_slice_member, materialize_generic_scalar_member, materialize_generic_optional_member, materialize_generic_outcome_member, materialize_ref_cell, materialize_tuple, materialize_tuple_expr,
    materialize_multi_generic, materialize_multi_generic_enum, materialize_unary_default, materialize_unary_enum_default,
    prematerialize_specialized_body_types };

pub copy enum CheckPhase { CapturedFormat, Feature, Lex, Name, Type, Signature, Attribute, Macro, Constant, Parse, Limit, Unsafe, Ownership, Effects, Region, Assembly, Alignment }

pub copy type CheckError {
    pub phase: CheckPhase
    pub span: Span
    pub message: read Text from static
}

// An error reported beside others: checking goes on past an error in one independent item
// (a function body, a constant), so each keeps the detail its own check left.
pub type ReportedError {
    pub error: CheckError
    pub detail: String
}

fn same_error(first: CheckError, second: CheckError): bool {
    first.span.source == second.span.source && first.span.begin == second.span.begin &&
        first.span.end == second.span.end && first.message == second.message
}

// Records an error of one item with the detail its check left, clearing that detail for the next
// item. A repeat of an error already recorded (the same failure reached again) is dropped.
fn record_error(mut reported: List<ReportedError>, error: CheckError, mut detail: String): Unit {
    let text = core.mem.replace(mut detail, alloc.string.from_text(""))
    for index in 0usize..reported.len() {
        if same_error(reported[index].error, error) { return }
    }
    reported.push(ReportedError(error, take text))
}

// The error thrown once checking stops after recording errors. Every recorded error travels in the
// caller's `extra` list with its own detail; the seed compiler tracks a recorded error as a view of
// the list, so a recorded error is never itself returned or thrown.
pub fn several_errors(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "several errors were reported")
}

pub fn is_several_errors(error: CheckError): bool {
    if let CheckPhase.Feature = error.phase { error.message == "several errors were reported" } else { false }
}

// Moves every recorded error, with its detail, to the end of `extra`, in the order recorded. The
// records are moved whole: an error copied out of the list would be tracked as a view of it.
fn move_reported(mut reported: List<ReportedError>, mut extra: List<ReportedError>): Unit {
    extra.append(mut reported)
}

// The report of a specialization nested past the limit, naming the generic function instantiated.
fn specialization_limit_detail(read sources: List<SourceModule>, read declarations: List<Declarations>,
    module_index: usize, index: usize, read reason: Text): String {
    var out = alloc.string.from_text(reason)
    out.push_str(" while instantiating '")
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, declarations[module_index].function_headers[index].declaration)
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Name) {
            let spelled = bytes[part.span.begin as usize..part.span.end as usize].to_vec()
            out.push_str(String.from_utf8_lossy(spelled.as_slice()).as_text())
            break
        }
    }
    out.push_str("'")
    out
}

// Whether a place's pointee is a slice: a `[T]` view stays a view, not a thin pointer.
fn is_slice_pointee(read store: nylon_types.TypeStore, pointee: Pointee): bool {
    if let Pointee.Store(placed) = pointee { return store.is_slice(placed) }
    false
}

copy type TypeMismatch { span: Span; expected: ValueType; actual: ValueType }

fn record_type_mismatch(mut body: Body, expected: ValueType, actual: ValueType, span: Span): Unit {
    body.mismatch = present(TypeMismatch(span, expected, actual))
}

fn format_product_name<region r>(read context: Context<region r>, id: ProductId, mut out: String): Unit {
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

fn format_enum_name<region r>(read context: Context<region r>, id: EnumId, mut out: String): Unit {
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

fn format_pointee<region r>(read context: Context<region r>, pointee: Pointee, mut out: String): Unit {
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

fn format_type_identity<region r>(read context: Context<region r>, id: TypeIdentity, mut out: String): Unit {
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

fn format_copy_payload<region r>(read context: Context<region r>, payload: nylon_types.CopyPayload, mut out: String): Unit {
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

fn format_effect_payload<region r>(read context: Context<region r>, payload: nylon_types.EffectPayload, mut out: String): Unit {
    match payload {
        nylon_types.EffectPayload.Value(inner) => format_copy_payload(context, inner, mut out),
        nylon_types.EffectPayload.Optional(inner) => { format_copy_payload(context, inner, mut out); out.push_str("?") },
        nylon_types.EffectPayload.ByteSlicePointer(access) => {
            if let PointerAccess.Mut = access { out.push_str("*mut [u8]") } else { out.push_str("*const [u8]") }
        },
        nylon_types.EffectPayload.BorrowedBytes => out.push_str("read [u8]")
    }
}

fn format_value_type<region r>(read context: Context<region r>, mut body: Body, ty: ValueType, mut out: String): bool {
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
fn demand_materialized(): Unit throws CheckError {}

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

pub type Function {
    pub declaration: NodeId
    pub body: NodeId
    pub result: DataType
    pub parameters: List<DataType>
    pub exported: bool
    pub local_count: usize
    pub inline_hint: InlineHint
    pub unsafe_call: bool
    pub track_caller: bool
    pub c_symbol: CSymbol?
    pub error: DataType?
    pub defaults: DefaultArguments?
    pub result_source: usize?
    pub format_parameters: List<usize>
}

extend Function {
    pub fn is_c_import(): bool { self.c_symbol.is_present() && self.body.index == self.declaration.index }
}

pub copy type DefaultArguments { pub first_parameter: usize; pub first_helper: usize }

// `Optional(payload)` owns the members of `extend<T> T?` materialized for that payload type, and
// `Outcome(outcome)` those of `extend<T, E> (Outcome<T, E>)` for that outcome type.
copy enum InherentOwner { Product(ProductId), Enumeration(EnumId), Scalar(Scalar), Text, Slice(TypeId), Optional(TypeId), Outcome(TypeId) }
copy type MethodReceiver { owner: InherentOwner; annotation: NodeId?; access: interfaces.Receiver }

type FunctionHeader {
    declaration: NodeId
    body: NodeId
    result: NodeId
    parameters: List<NodeId>
    visibility: ModuleVisibility
    inline_hint: InlineHint
    unsafe_call: bool
    track_caller: bool
    c_symbol: CSymbol?
    generics: GenericSignature?
    error: NodeId?
    method_receiver: MethodReceiver?
    region_binder: NodeId?
    constructor: ProductId?
    asynchronous: bool
    variadic_cursor: List<u8>?
}

pub enum AsyncKind {
    Constructor(ProductId, FunctionId),
    Poll(ProductId, EnumId, DataType?, List<DataType>, DataType)
}

pub copy type FunctionId { pub module_index: usize; pub index: usize }

copy type FunctionDeclaration { module_index: usize; index: usize }
copy enum GenericPayload { Concrete(EffectPayload), Parameter(usize) }

extend GenericPayload {
    fn is(other: GenericPayload): bool {
        match (self, other) {
            (GenericPayload.Parameter(a), GenericPayload.Parameter(b)) => a == b,
            (GenericPayload.Concrete(a), GenericPayload.Concrete(b)) => a.same_value_type(b),
            _ => false
        }
    }
}

copy enum CallbackOutput { Parameter(usize), Scalar(Scalar), Deferred(NodeId) }
copy type CallbackBound { inputs: NodeId; output: CallbackOutput; taking: bool; mutable: bool }

copy enum GenericType {
    ReadInterface(interfaces.InterfaceId),
    DeferredResult(NodeId), TupleResult(NodeId), DependentProduct(ProductId, usize), DependentProduct2(ProductId, Scalar, usize), CopyProductParameter(ProductId, usize),
    DependentEnumeration(EnumId, usize),
    DeferredOutcome(usize, NodeId), Outcome(usize, EffectPayload), CapturedOutcome(GenericPayload, GenericPayload),
    DeferredParameter(NodeId, bool), DeferredMutParameter(NodeId), MutDependentProduct(ProductId, usize),
    DeferredFormatParameter(NodeId, Span), FormatMessage(ProductId),
    RefCell(usize), OptionalRefCell(usize, usize), RefCellParameter(usize, usize), ReadRefCell(usize, usize),
    DirectCallback(usize, CallbackBound), BorrowedProduct(ProductId, usize), BorrowedMutProduct(ProductId, usize),
    BorrowedText(usize), BorrowedBytes(usize),
    ConstArray(Scalar, usize, u8), FixedArray(nylon_types.ScalarArray), ByteHalves(usize, bool), ByteView(usize, bool),
    Store(TypeId)
}
copy enum GenericArgument { Store(TypeId), DirectCallback(FunctionId), Constant(Scalar, u128) }

extend GenericArgument {
    fn identity(read store: nylon_types.TypeStore): TypeIdentity? {
        if let GenericArgument.Store(id) = self { present(TypeIdentity.Store(id)) } else { none }
    }

    fn find_identity(read store: nylon_types.TypeStore): TypeIdentity? {
        if let GenericArgument.Store(id) = self { present(TypeIdentity.Store(id)) } else { none }
    }

    fn key(): (usize, usize, usize) {
        match self {
            GenericArgument.Store(id) => (18usize, id.index as usize, 0usize),
            GenericArgument.DirectCallback(target) => (10usize, target.module_index, target.index),
            GenericArgument.Constant(scalar, bits) => (1000usize + scalar as usize, bits as usize, (bits >> 64u32) as usize)
        }
    }
}
type GenericLocal { name: List<u8>; value: GenericType; writable: bool }
type GenericLoop {
    slots: usize
    continues: List<bool>?
    breaks: List<bool>?
}
type GenericCapture { error: GenericType?; slots: List<bool> }
type GenericMoves {
    slots: List<bool>
    locals: List<GenericLocal>
    unsafe_context: bool
    origins: List<List<usize>>
    product_demand: ProductDemand?
    loops: List<GenericLoop>
    captures: List<GenericCapture>
}

extend GenericMoves {
    mut fn bind(take name: List<u8>, value: GenericType, writable: bool = false): Unit {
        self.locals.push(GenericLocal(take name, value, writable))
        self.slots.push(false)
    }

    mut fn restore(mark: usize): Unit {
        while self.locals.len() > mark {
            let _ = self.locals.pop()
            let _ = self.slots.pop()
        }
    }

    fn find_local(read spelling: [u8]): usize? {
        for offset in 0usize..self.locals.len() {
            let index = self.locals.len() - offset - 1usize
            if self.locals[index].name.as_slice() == spelling { return present(index) }
        }
        none
    }

    mut fn borrow_origin(root: usize): usize {
        let index = self.origins.len()
        self.origins.push(alloc.vec.from_array([root]))
        index
    }

    mut fn join_borrow(id: ProductId, left: usize, right: usize): GenericType {
        if left == right { return GenericType.BorrowedProduct(id, left) }
        var roots = self.origins[left].as_slice().to_vec()
        for root in self.origins[right].as_slice() {
            if !roots.contains(root) { roots.push(root) }
        }
        let index = self.origins.len()
        self.origins.push(take roots)
        GenericType.BorrowedProduct(id, index)
    }

    fn require_live_view(value: GenericType, scope: usize, span: Span): Unit throws CheckError {
        if let present(origin) = generic_borrow_source(value) {
            for slot in self.origins[origin].as_slice() {
                if slot >= scope || self.slots[slot] {
                    throw CheckError(CheckPhase.Region, span, "borrowed product outlives its source")
                }
            }
        }
    }

    mut fn require_exclusive_view(root: usize, span: Span): Unit throws CheckError {
        let _ = span
        let base = self.slots.len() - self.locals.len()
        for index in 0usize..self.locals.len() {
            let slot = base + index
            if self.slots[slot] { continue }
            if let present(origin) = generic_borrow_source(self.locals[index].value),
                self.origins[origin].contains(root) {
                self.slots[slot] = true
            }
        }
    }

    mut fn loop_transfer(breaking: bool, span: Span): Unit throws CheckError {
        if self.loops.is_empty() { throw CheckError(CheckPhase.Type, span, "loop transfer outside a loop") }
        let index = self.loops.len() - 1usize
        let slots = self.loops[index].slots
        let snapshot = self.slots.as_slice()[..slots].to_vec()
        let prior = if breaking { core.mem.replace(mut self.loops[index].breaks, none) }
            else { core.mem.replace(mut self.loops[index].continues, none) }
        let updated = match take prior {
            present(state) => {
                var state = take state
                let _ = merge_generic_slots(mut state, snapshot)
                take state
            },
            none => take snapshot
        }
        if breaking { self.loops[index].breaks = present(take updated) }
        else { self.loops[index].continues = present(take updated) }
    }
}

fn generic_borrow_source(value: GenericType): usize? {
    match value {
        GenericType.BorrowedProduct(_, origin) | GenericType.BorrowedMutProduct(_, origin) => present(origin),
        GenericType.BorrowedText(origin) => present(origin),
        GenericType.BorrowedBytes(origin) => present(origin),
        _ => none
    }
}

fn merge_generic_slots(mut destination: List<bool>, read source: List<bool>): bool {
    var changed = false
    for index in 0usize..destination.len() {
        if source[index] && !destination[index] {
            destination[index] = true
            changed = true
        }
    }
    changed
}
copy type RegionalEquality { pointee: TypeIdentity; region_slot: usize }

type InterfaceRequirement {
    subject: usize
    contract: interfaces.InterfaceId
    positional: List<usize>
    concrete_positional: Map<usize, Pointee>
    equalities: Map<usize, Pointee>
    read_equalities: Map<usize, RegionalEquality>
    param_equalities: Map<usize, usize>
}

copy enum AssociatedEquality { Associated(usize), Concrete(Pointee) }
type AssociatedRequirement { slot: usize; contract: interfaces.InterfaceId; equalities: Map<usize, AssociatedEquality> }

enum GenericObligations { Unresolved(List<NodeId>), Resolved(List<InterfaceRequirement>) }

type GenericBounds { static_bound: NodeId?; unsized: bool; nominal: GenericObligations; callback: CallbackBound?; copyable: bool; transferable: bool; shareable: bool; thin: bool; unpin: bool; freeze: bool }

copy type ConstParameter { scalar: Scalar; default_value: NodeId? }

type GenericSignature {
    implicit_read: bool
    constant: bool
    regions: List<List<u8>>
    names: List<List<u8>>
    bounds: List<GenericBounds>
    const_parameters: Map<usize, ConstParameter>
    parameters: List<GenericType>
    takes: List<bool>
    result: GenericType
    error: GenericType?
}
enum SpecializationArguments {
    Explicit(List<GenericArgument>, DataType?, DataType?, usize?, ValueType?), ReadProducts(List<DataType>),
    ConsumingMethod(NodeId, ProductId, ProductId, ProductId, interfaces.InterfaceId, usize, Map<List<u8>, usize>)
}
copy enum SpecializedEffect { Plain, FunctionAddress, ErasedWriteSink(ProductId, usize), ConsumingReceiver, Propagate(DataType), Capture(OutcomeType) }
type Specialization { call: NodeId; declaration: FunctionDeclaration; arguments: SpecializationArguments; effect: SpecializedEffect }
type DefinitionWork { id: FunctionId; arguments: List<GenericArgument> }
copy type BinaryProductDemand { origin: ProductId; first: ProductId; second: ProductId; span: Span }

enum ProductDemand {
    Binary(BinaryProductDemand), RefCell(usize, Pointee, Span), Tuple(usize, NodeId, List<ValueType>),
    TupleExpr(usize, NodeId, List<ValueType>, Span),
    ArrayType(nylon_types.ScalarArray, Span),
    StoredArray(TypeId, usize, Span),
    OutcomeType(nylon_types.OutcomeType, Span),
    GenericMethod(ProductId, List<u8>, Span), GenericConstructor(ProductId, Span),
    GenericEnumMethod(EnumId, List<u8>, Span),
    GenericSliceMethod(TypeId, List<u8>, Span), GenericScalarMethod(Scalar, List<u8>, Span),
    GenericOptionalMethod(TypeId, List<u8>, Span), GenericOutcomeMethod(TypeId, List<u8>, Span),
    RegionalWitness(interfaces.InterfaceId, ProductId, Span),
    DefaultProduct(usize, ProductId, Span), GenericApplyProduct(usize, NodeId, Span), UnaryDefault(ProductId, GenericArgument, Span),
    MultiGeneric(usize, ProductId, List<TypeIdentity>, Span),
    MultiGenericEnum(usize, EnumId, List<TypeIdentity>, Span),
    UnaryEnumDefault(EnumId, GenericArgument, Span),
    EscapingClosure(FunctionDeclaration, NodeId, List<GenericArgument>, List<ClosureCaptureSpec>, List<List<u8>>, List<DataType>, DataType, bool, Span)
}
type ClosureCaptureSpec {
    name: List<u8>
    ty: DataType
    writable: bool
}
type ClosureDemand {
    expression: NodeId
    body: NodeId
    result: DataType
    contract: usize?
    captures: List<ClosureCaptureSpec>
    param_names: List<List<u8>>
    param_types: List<DataType>
    env_closure: bool
    taking: bool
}

pub copy type ClosureCapture {
    pub closure: NodeId
    pub parameter: bool
    pub source: usize
    pub slot: usize
    pub owned: bool
}
alias BinaryProductKey = (usize, (usize, usize, usize), (usize, usize, usize))
enum CheckedDefinition { Body(BodyFacts, usize, List<Specialization>), Product(ProductDemand), Closure(ClosureDemand) }

pub copy enum Binding {
    // Erased dispatch: receiver shape, the shape declaring the method, and its slot there.
    ErasedCall(usize, usize, usize),
    Closure(bool, bool, usize?), ClosureCall(NodeId), OptionalCallableLocal(usize, usize), MutableAlias(usize),
    Function(FunctionId), ValueReceiverCall(FunctionId), ThrowingCall(FunctionId, DataType, bool),
    EnumComparison(FunctionId),
    Parameter(usize), Local(usize), Loop(NodeId), Abort, BlackBox(NodeId), NumericCast(NodeId), Constant(usize), DiscardPlace,
    ConstantText(usize, Span), StaticScalar(usize), StaticAtomic(usize), AtomicOrder(nylon_types.AtomicOrdering),
    AtomicLoad(NodeId), AtomicCompareExchange(NodeId),
    ReadOptionalCell(CellSource, ProductId), OptionalCellArgument(CellSource, ProductId), OptionalCellParameter(usize, ProductId),
    ReplaceOptionalCell(CellSource, ProductId),
    ConstantArrayIndex(usize), StaticArrayView(usize), ArrayIndex(bool), MutableSliceIndex,
    ArrayTryFrom(ProductId, TypeId, usize, NodeId),
    Construct(ProductId), ConstructRefCell(ProductId), Project(ProductId, usize), ProjectPlace(ProductId, usize), BorrowReceiver(NodeId), SliceLength(bool),
    PartitionPoint(NodeId, usize, ProductId?),
    SortSlice(NodeId, usize, Pointee, bool, bool, bool, Scalar?),
    RetainCollection(NodeId, usize, Pointee, bool, bool),
    ResizeWith(NodeId, NodeId, ProductId, Pointee, FunctionId),
    ByteWindows(NodeId, NodeId),
    IteratorLoop(FunctionId, usize?),
    IterableLoop(FunctionId, FunctionId, usize?),
    InitializeResultField(ProductId, usize), ReadResultField(ProductId, usize),
    TextBytes(NodeId), ByteParts(NodeId, ProductId), FormatLiteral(FunctionId),
    FormatRecipe(FunctionId, FunctionId, FunctionId, ProductId), ErasedWriteSink(ProductId, FunctionId, usize),
    SliceRange(NodeId?, NodeId?, bool), CallerLocation(ProductId), TypeIdentity(TypeIdentity), TypeName(TypeIdentity),
    NullPointer, PointerAdd, PointerCast, PointerReadUnaligned, ByteFromRef(NodeId), ByteTransmute(NodeId, ProductId),
    ByteSliceToRaw(NodeId, PointerAccess), RawToByteSlice(NodeId),
    ByteReborrow(NodeId, ProductId, usize?), IntegerMethod(IntegerMethod), IntegerBigEndianBytes, EnumVariant(u128), PatternVariant(u128),
    ConstructVariant(usize), PayloadPattern(usize, u32), ReadMatchPlace(NodeId), ArrayArgument(NodeId), ScopedArray(NodeId),
    ByteArrayArgument(bool, ProductId?), ByteSliceReborrow(usize, bool, ProductId?),
    FunctionAddress(FunctionId), IndirectCall(IndirectEffect), LoadField(ProductId, usize), RawWitnessCall(FunctionId, NodeId, usize),
    DirectCallbackArgument, DirectCallbackParameter(FunctionId),
    ClosureConstruct(ProductId), ClosureEnvCall(FunctionId),
    CaptureCall(FunctionId, OutcomeType, bool), UnwrapOutcome, Await(FunctionId, ProductId),
    TaggedPattern(bool, usize?), TuplePattern, OptionalPattern(usize?), OptionalCheck(NodeId, bool), OptionalUnwrap(NodeId), OptionalOr(NodeId, NodeId), OptionalMember(NodeId, ProductId, usize), OptionalClone(NodeId, FunctionId), OutcomeCheck(NodeId, bool), OutcomeUnwrap(NodeId), EnumCast(EnumId), LetElse, TakeLocal(usize),
    TakeOwned(bool, usize), TakeProductField(bool, usize, usize, bool),
    Ext(u8, u8, NodeId, NodeId, NodeId), ListIndex(ProductId), ToVec(FunctionId, NodeId), ClonedToVec(FunctionId, FunctionId, NodeId),
    HashWrite(FunctionId, NodeId, NodeId), MapIndex(FunctionId, NodeId, NodeId),
    OptionalFieldCell(usize, NodeId, NodeId), ScalarMethod(u8, NodeId, NodeId, NodeId),
    ScalarMulAdd(NodeId, NodeId, NodeId, NodeId), AsciiCase(bool, NodeId),
    TextSplit(u8, NodeId, NodeId), TextIterNext(NodeId), SizeOfVal(u8, NodeId)
}

pub copy enum IndirectEffect { Plain, Capture, Propagate(DataType) }

pub copy enum IntegerMethod { TrailingZeros, WrappingAdd, WrappingSub, WrappingMul, RotateRight }

extend IntegerMethod {
    pub fn operand_type(scalar: Scalar): Scalar? {
        match self {
            IntegerMethod.TrailingZeros => none,
            IntegerMethod.RotateRight => present(Scalar.U32),
            IntegerMethod.WrappingAdd | IntegerMethod.WrappingSub | IntegerMethod.WrappingMul => present(scalar)
        }
    }

    pub fn result_type(scalar: Scalar): Scalar {
        if let IntegerMethod.TrailingZeros = self { Scalar.U32 } else { scalar }
    }
}

pub copy enum CellSource { Static(usize), Parameter(usize) }

pub copy enum MutArgument { Local(usize, Span), Parameter(usize), Temporary(NodeId), Projected(NodeId), StaticScalar(usize, Scalar), AtomicPlace(NodeId) }

pub copy type Expression {
    pub scalar: Scalar?
    pub binding: Binding?
    pub integer: u128?
    pub product: ProductId?
    pub view: DataType?
    pub pointer: nylon_types.ThinPointer?
    pub enumeration: EnumId?
    pub outcome: OutcomeType?
    pub optional: nylon_types.CopyPayload?
    pub callable: usize?
}

pub type BodyFacts {
    pub captures: List<ClosureCapture>
    first: usize
    expressions: List<Expression?>
    mutable_arguments: Map<u32, MutArgument>
    erasures: Map<u32, ErasedArgument>
    addressed_locals: Set<usize>
    addressed_parameters: Set<usize>
    taken_places: Set<(bool, usize)>
    pub pending_arrays: List<(usize, nylon_types.ScalarArray)>
    pub pending_slices: List<(usize, ValueType)>
    pub variadic_cursor: usize?
}

extend BodyFacts {
    pub static fn empty(): BodyFacts {
        BodyFacts(List<ClosureCapture>(), 0usize, List<Expression?>(), Map<u32, MutArgument>(), Map<u32, ErasedArgument>(),
            Set<usize>(), Set<usize>(), Set<(bool, usize)>(), List<(usize, nylon_types.ScalarArray)>(), List<(usize, ValueType)>(), none)
    }

    pub fn expression(id: NodeId): Expression? {
        let index = id.index as usize
        if index < self.first || index - self.first >= self.expressions.len() { return none }
        self.expressions[index - self.first]
    }

    pub fn first_node(): usize { self.first }
    pub fn expression_count(): usize { self.expressions.len() }

    pub fn mutable_argument(id: NodeId): MutArgument? {
        if let present(argument) = self.mutable_arguments.get(id.index) { present(*argument) } else { none }
    }

    pub fn erasure(id: NodeId): (read ErasedArgument from self)? { self.erasures.get(id.index) }

    pub fn local_is_addressed(index: usize): bool { self.addressed_locals.contains(index) }
    pub fn parameter_is_addressed(index: usize): bool { self.addressed_parameters.contains(index) }
    pub fn has_place_takes(): bool { !self.taken_places.is_empty() }
    pub fn local_is_taken(index: usize): bool { self.taken_places.contains((false, index)) }
    pub fn parameter_is_taken(index: usize): bool { self.taken_places.contains((true, index)) }

    pub fn split_tuple_places(): List<(bool, usize)> {
        var result = List<(bool, usize)>()
        for entry in self.expressions.as_slice() {
            if let present(fact) = entry, let present(Binding.TakeProductField(parameter, index, _, true)) = fact.binding {
                result.push((parameter, index))
            }
        }
        result
    }

    mut fn resolve_constants(read values: List<constants.Value?>): Unit {
        for index in 0usize..self.expressions.len() {
            if let present(fact) = self.expressions[index], let present(Binding.Constant(target)) = fact.binding {
                let present(value) = values[target] else { continue }
                let (binding, bits) = match value {
                    constants.Value.Bits(bits) => (fact.binding, present(bits)),
                    constants.Value.Identity(identity) => (present(Binding.TypeIdentity(identity)), none),
                    constants.Value.Text(owner, span) => (present(Binding.ConstantText(owner, span)), none)
                }
                self.expressions[index] = present(Expression(fact.scalar, binding, bits, none, fact.view, none, none, none, none, none))
            }
        }
    }

    mut fn set_call(id: NodeId, binding: Binding): Unit {
        let index = id.index as usize - self.first
        let present(fact) = self.expressions[index] else { panic("missing checked call") }
        self.expressions[index] = present(Expression(fact.scalar, present(binding), fact.integer,
            fact.product, fact.view, fact.pointer, fact.enumeration, fact.outcome, fact.optional, fact.callable))
    }

    mut fn resolve_pending(mut store: nylon_types.TypeStore): Unit {
        for (index, array) in self.pending_arrays.as_slice() {
            if let present(fact) = self.expressions[index] {
                let dt = store.array_data(array)
                self.expressions[index] = present(Expression(fact.scalar, fact.binding, fact.integer,
                    fact.product, present(dt), fact.pointer, fact.enumeration, fact.outcome, fact.optional, fact.callable))
            }
        }
        self.pending_arrays.clear()
        for (index, val) in self.pending_slices.as_slice() {
            if let present(fact) = self.expressions[index] {
                let dt: DataType? = match val {
                    ValueType.RegionProduct(id, backing) => present(store.region_product(id, backing)),
                    ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteArray(_) => present(store.tracked_slice(SliceElement.Byte, SliceBacking.Static)),
                    ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)),
                    ValueType.MutableBytes(backing) => present(store.mutable_bytes(backing)),
                    ValueType.ExclusiveByteDescriptor(id, backing) => present(store.exclusive_byte_descriptor(id, backing)),
                    ValueType.TrackedSlice(element, backing) => present(store.tracked_slice(element, backing)),
                    ValueType.Text(SliceBacking.Static) => present(store.text_data(SliceBacking.Static)),
                    ValueType.Text(SliceBacking.Anonymous) => present(store.text_data(SliceBacking.Anonymous)),
                    ValueType.Text(SliceBacking.Parameter(p)) => present(store.text_data(SliceBacking.Parameter(p))),
                    ValueType.Text(SliceBacking.Temporary(_)) => present(store.text_data(SliceBacking.Anonymous)),
                    ValueType.DoublePointer(access, inner) => {
                        let inner_id = store.thin_pointer(inner).id()
                        let mode = if let PointerAccess.Mut = access { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
                        present(DataType.Store(store.pointer_type(inner_id, mode)))
                    },
                    _ => none
                }
                if let present(resolved) = dt {
                    self.expressions[index] = present(Expression(fact.scalar, fact.binding, fact.integer,
                        fact.product, present(resolved), fact.pointer, fact.enumeration, fact.outcome, fact.optional, fact.callable))
                }
            }
        }
        self.pending_slices.clear()
    }
}

pub type ProductField {
    pub name: List<u8>
    pub field_type: FieldType
    pub offset: u64
    pub exported: bool
    pub declaration: NodeId
}

pub type Product {
    pub declaration: NodeId
    pub name: List<u8>
    pub fields: List<ProductField>
    pub layout: ObjectLayout?
    pub c_layout: bool
    pub copyable: bool
    pub exported: bool
    pub value_eligible: bool
    pub read_eligible: bool
    pub region_field: usize?
    pub generic_template: bool
    pub destructor: FunctionId?
}

pub type EnumVariant {
    pub name: List<u8>
    pub discriminant_bits: u128
    pub fields: IndexRange
    pub types: List<DataType>
}

type EnumApplication {
    origin: EnumId
    arguments: List<TypeIdentity>
    span: Span
}

pub type Enumeration {
    pub declaration: NodeId
    pub name: List<u8>
    pub variants: List<EnumVariant>
    pub representation: EnumRepresentation
    pub copyable: bool
    visibility: ModuleVisibility
    pub variant_indices: Map<List<u8>, usize>
    pub has_payloads: bool
    payload_layout: ObjectLayout?
    pub value_eligible: bool
    pub regions: Map<List<u8>, usize>
    type_parameter: SyntaxNode?
    parameters: List<ProductParameter>
    application: EnumApplication?
}

pub type CheckedConstantArray {
    pub declaration: usize
    pub element: Scalar
    pub values: List<u128>
    pub span: Span
    pub static_storage: bool
}

pub copy enum FunctionBodyState {
    Checked,
    Cached,
    Deferred,
    DeclarationOnly
}

pub type CheckedModule {
    pub constant_arrays: List<CheckedConstantArray>
    pub statics: List<(nylon_types.StaticInitializer, Span)>
    pub callables: List<CallableSignature>
    pub functions: List<Function>
    pub products: List<Product>
    pub enumerations: List<Enumeration>
    pub bodies: List<BodyFacts>
    pub body_states: List<FunctionBodyState>
    pub async_functions: Map<usize, AsyncKind>
    pub entry: usize?
    pub erased_shapes: List<nylon_types.ErasedShape>
    pub types: nylon_types.TypeStore
    pub constant_helpers: Map<usize, FunctionId>
    pub closure_envs: Map<usize, ProductId>
}

pub type SourceFile {
    pub bytes: List<u8>
    pub syntax: Parsed
    pub macro_references: List<(u32, usize)>
}

pub type SourceModule {
    pub content: SourceFile?
    pub file: usize
    pub modules: Map<List<u8>, ModuleLink>
    pub package_index: usize
    pub parent: usize?
    pub items: List<ActiveItem>
}

pub fn source_file<region r>(read sources: List<SourceModule> from r, index: usize): read SourceFile from r {
    sources[sources[index].file].content.as_view().or_panic()
}

pub copy enum ModuleVisibility { Private, Parent, Internal, Public }
extend ModuleVisibility {
    fn exported(): bool { if let ModuleVisibility.Public = self { true } else { false } }
}
pub copy type ModuleLink { pub index: usize; pub visibility: ModuleVisibility }

pub copy type ActiveItem { pub id: NodeId; offset: u32; test_entry: bool }

pub type TestFunction {
    pub path: List<List<u8>>
    pub span: Span
    pub bench: bool
    pub ignored: bool
    pub should_panic: bool
    pub fallible: bool
    pub ignore_reason: List<u8>
    pub panic_message: List<u8>
}

pub type ModuleDeclaration {
    pub name: List<u8>
    pub span: Span
    pub visibility: ModuleVisibility
    pub body: NodeId?
}

pub copy enum LibraryRoot { Core, Alloc, Std }

extend LibraryRoot {
    pub fn spelling(): read Text from static {
        match self { LibraryRoot.Core => "core", LibraryRoot.Alloc => "alloc", LibraryRoot.Std => "std" }
    }
}

fn library_root(read spelling: [u8]): LibraryRoot? {
    let bytes = read spelling[..]
    if bytes == b"core" { present(LibraryRoot.Core) }
    else if bytes == b"alloc" { present(LibraryRoot.Alloc) }
    else if bytes == b"std" { present(LibraryRoot.Std) }
    else { none }
}

copy type AliasId { module_index: usize; index: usize }
copy enum AliasState { Unseen, Visiting, Resolved(Pointee), ResolvedBorrow(PointerAccess, Pointee) }
copy type TypeAlias { declaration: NodeId; target: NodeId; visibility: ModuleVisibility; state: AliasState }

copy enum NominalType { Product(ProductId), Enumeration(EnumId), Interface(interfaces.InterfaceId), Alias(AliasId), Text }

extend NominalType {
    fn is(other: NominalType): bool {
        match self {
            NominalType.Product(left) => if let NominalType.Product(right) = other { left.is(right) } else { false },
            NominalType.Enumeration(left) => if let NominalType.Enumeration(right) = other {
                left.module_index == right.module_index && left.index == right.index
            } else { false },
            NominalType.Interface(left) => if let NominalType.Interface(right) = other {
                left.module_index == right.module_index && left.index == right.index
            } else { false },
            NominalType.Alias(left) => if let NominalType.Alias(right) = other {
                left.module_index == right.module_index && left.index == right.index
            } else { false },
            NominalType.Text => if let NominalType.Text = other { true } else { false }
        }
    }

    fn pointee(span: Span): Pointee throws CheckError {
        match self {
            NominalType.Product(id) => Pointee.Product(id),
            NominalType.Enumeration(id) => Pointee.Enumeration(id),
            NominalType.Interface(_) | NominalType.Alias(_) | NominalType.Text => throw unsupported(span)
        }
    }

    fn visibility(read declarations: List<Declarations>): ModuleVisibility {
        match self {
            NominalType.Product(id) => declarations[id.module_index].products[id.index].visibility,
            NominalType.Enumeration(id) => declarations[id.module_index].enumerations[id.index].visibility,
            NominalType.Interface(id) => declarations[id.module_index].interfaces.visibility(id.index),
            NominalType.Alias(id) => declarations[id.module_index].aliases[id.index].visibility,
            NominalType.Text => ModuleVisibility.Public
        }
    }
}

copy type Imported {
    namespace: usize?
    function: FunctionDeclaration?
    nominal: NominalType?
    constant: usize?
    namespace_origin: u32
    function_origin: u32
    nominal_origin: u32
    constant_origin: u32
    namespace_exported: bool
    function_exported: bool
    nominal_exported: bool
    constant_exported: bool
    namespace_public_target: bool
    macro_link: MacroLink?
    macro_origin: u32
}

copy type MacroId { module_index: usize; declaration: NodeId; exported: bool; parent_visible: bool }
copy type MacroLink { target: MacroId; exported: bool; ambiguous: bool; denied: bool }

copy type ImportItem { id: NodeId; offset: u32; exported: bool }
copy type ConstantArrayElements { start: usize; count: usize; declaration: Span; static_storage: bool; repeat: bool }
copy enum ConstantType { Scalar(Scalar), StaticText(NodeId), StaticScalar(Scalar, usize), StaticAtomic(Scalar, usize), StaticOptionalCell(NodeId, usize), StaticProduct(NodeId, Span), Deferred(NodeId) }
copy type Constant { module_index: usize; initializer: NodeId; ty: ConstantType; visibility: ModuleVisibility; elements: ConstantArrayElements?; is_static: bool; mutable: bool }

extend ConstantType {
    fn value_type(): ValueType {
        match self {
            ConstantType.Scalar(scalar) | ConstantType.StaticScalar(scalar, _) => ValueType.Concrete(scalar),
            ConstantType.StaticText(_) => ValueType.Text(SliceBacking.Static),
            ConstantType.StaticAtomic(scalar, _) => ValueType.AtomicPlace(scalar),
            ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) =>
                panic("deferred constant is not a scalar constant value")
        }
    }

    fn scalar(): Scalar {
        let ConstantType.Scalar(scalar) = self else { panic("missing scalar constant type") }
        scalar
    }
}

type ProductParameter { name: List<u8>; bound: SyntaxNode?; default_type: SyntaxNode?; unsized: bool }

type ProductApplication {
    origin: ProductId
    arguments: List<TypeIdentity>
    fields: List<ProductField>
    span: Span
}

type ProductHeader {
    declaration: NodeId
    name: List<u8>
    members: SyntaxNode
    regions: Map<List<u8>, usize>
    parameters: List<ProductParameter>
    destructor: NodeId?
    destructor_function: FunctionId?
    c_layout: bool
    copyable: bool
    visibility: ModuleVisibility
    application: ProductApplication?
    tuple_fields: List<ProductField>?
    unwind_denials: u8
}

extend ProductHeader {
    fn readable_storage(): bool {
        !self.c_layout && self.regions.is_empty()
    }
}

type Declarations {
    functions: List<Function>
    view_sources: Map<u32, Set<usize>>
    closure_bodies: Map<(usize, u32), FunctionId>
    function_headers: List<FunctionHeader>
    definition_ids: List<usize?>
    parameter_owners: List<usize>
    products: List<ProductHeader>
    product_applications: Map<u32, ProductId>
    enum_applications: Map<u32, EnumId>
    unary_product_instances: Map<(usize, (usize, usize, usize)), ProductId>
    binary_product_instances: Map<BinaryProductKey, ProductId>
    binary_product_store_instances: Map<(usize, u32, u32), ProductId>
    unary_enum_instances: Map<(usize, (usize, usize, usize)), EnumId>
    ref_cells: Map<(usize, usize, usize), ProductId>
    enumerations: List<Enumeration>
    aliases: List<TypeAlias>
    type_names: Map<List<u8>, NominalType>
    callable_types: Map<u32, usize>
    callables: List<CallableSignature>
    names: Map<List<u8>, usize>
    constant_names: Map<List<u8>, usize>
    parameters: List<Map<List<u8>, usize>>
    imports: Map<List<u8>, Imported>
    import_items: List<ImportItem>
    macros: Map<List<u8>, MacroId>
    interfaces: interfaces.Table
    implementations: List<interfaces.Implementation>
    nominal_implementations: List<ActiveItem>
    inherent_extensions: List<ActiveItem>
    generic_extensions: List<ActiveItem>
    inherent_methods: Map<(u8, usize, List<u8>), FunctionDeclaration>
    inherent_constants: Map<(u8, usize, List<u8>), usize>
    constructors: Map<usize, FunctionDeclaration>
    interface_defaults: Map<usize, (interfaces.InterfaceId, usize)>
    coroutines: Map<usize, (FunctionId, EnumId, DataType)>
    async_functions: Map<usize, AsyncKind>
    member_substitutions: Map<usize, Map<List<u8>, TypeIdentity>>
    foreign_statics: List<(NodeId, List<u8>, bool, NodeId)>
    variadic_cursors: Map<usize, List<u8>>
    // Span begin of an outermost written type -> its TypeStore identity (types/type_registry.ny).
    typed_annotations: Map<u32, TypeId>
    // Span begin of an `any I` node -> its program-wide erased shape (types/type_resolution.ny).
    erased_types: Map<u32, usize>
    // Module 0 only: the erased shapes, and the interface (module, index) behind each.
    erased_shapes: List<nylon_types.ErasedShape>
    erased_interfaces: List<(usize, usize)>
    closure_envs: Map<(usize, u32), (ProductId, FunctionId)>
    closure_product_fns: Map<usize, FunctionId>
    closure_fn_captures: Map<usize, (ProductId, List<ClosureCaptureSpec>)>
    closure_fn_envs: Map<usize, ProductId>
    escaping_closures: Map<(usize, List<(usize, usize, usize)>), (NodeId, ProductId, FunctionId)>
    // Header index of a generic member materialized from a generic extension (`extend<T> T?`) ->
    // the extension's parameters as the receiver fixes them; each instance's body inherits them.
    header_substitutions: Map<usize, Map<List<u8>, TypeIdentity>>
}

copy enum ValueType {
    Closure(NodeId),
    Concrete(Scalar), Integer(usize), Product(ProductId), ReadProduct(ProductId), MutReceiverResult(ProductId), Enumeration(EnumId),
    MutableBytes(SliceBacking), ByteArray(usize), ConstantArray(usize), Array(nylon_types.ScalarArray),
    DoublePointer(PointerAccess, nylon_types.ThinPointer), ByteSlicePointer(PointerAccess),
    Outcome(OutcomeType), Optional(nylon_types.CopyPayload), Text(SliceBacking), ReadByteProduct(ProductId),
    RawBytePointer(ProductId?, usize?), Callable(usize), RegionProduct(ProductId, SliceBacking),
    ExclusiveByteDescriptor(ProductId, SliceBacking), TrackedSlice(SliceElement, SliceBacking),
    AtomicPlace(Scalar), AtomicOrdering, VaList,
    // A view of an erased (`any I`) value: its erased shape.
    Erased(usize), ErasedPointer(PointerAccess, usize),
    // The expected result of a body whose declared result is a scalar view (`read S from self`,
    // `mut S from self`): the result expression must yield the place, not a loaded copy.
    ScalarView(Scalar, bool),
    // A type represented directly in the compilation's TypeStore (strangler migration to TypeId).
    Store(nylon_types.TypeId)
}

extend ValueType {
    fn receiver_borrow_operand(): ValueType? {
        match self {
            ValueType.ReadProduct(id) => present(ValueType.Product(id)),
            ValueType.ReadByteProduct(_) => present(self),
            ValueType.ScalarView(scalar, _) => present(ValueType.Concrete(scalar)),
            _ => none
        }
    }

    // The value a body must produce for a declared result: scalar views keep their place.
    static fn body_result(read store: nylon_types.TypeStore, value: DataType): ValueType {
        if let present((scalar, access)) = store.scalar_place(value) { return ValueType.ScalarView(scalar, if let PointerAccess.Mut = access { true } else { false }) }
        ValueType.from_result(store, value)
    }

    static fn from_result(read store: nylon_types.TypeStore, value: DataType): ValueType {
        if let present(id) = store.read_product_place(value) { return ValueType.ReadProduct(id) }
        if let present(id) = store.mut_product_place(value) { return ValueType.MutReceiverResult(id) }
        ValueType.from_data(store, value)
    }

    static fn from_data(read store: nylon_types.TypeStore, value: DataType): ValueType {
        if let present((id, backing)) = store.exclusive_byte_descriptor_of(value) { ValueType.ExclusiveByteDescriptor(id, backing) }
        else if let present((id, backing)) = store.region_product_of(value) { ValueType.RegionProduct(id, backing) }
        else if let present((element, backing)) = store.tracked_slice_of(value) { ValueType.TrackedSlice(element, backing) }
        else if let present(backing) = store.text_backing_of(value) {
            if let SliceBacking.Temporary(_) = backing { ValueType.Text(SliceBacking.Anonymous) } else { ValueType.Text(backing) }
        } else if let present(backing) = store.mutable_bytes_of(value) { ValueType.MutableBytes(backing) }
        else if let present((scalar, _)) = store.scalar_place(value) { ValueType.Concrete(scalar) } else if let present((array, _)) = store.array_place(value) { ValueType.Array(array) } else if let present((id, _)) = store.product_place(value) { ValueType.Product(id) } else if let present((id, _)) = store.enumeration_place(value) { ValueType.Enumeration(id) } else if let present((pointee, access)) = store.place_of(value), !is_slice_pointee(store, pointee), let present(tid) = store.find_thin_pointer(nylon_types.ThinPointer(access, pointee)) { ValueType.Store(tid) } else if let present(id) = store.product_of(value) { ValueType.Product(id) } else if let present(id) = store.enumeration_of(value) { ValueType.Enumeration(id) } else if let present(array) = store.array_of(value) { ValueType.Array(array) } else if let present(payload) = store.optional_payload_of(value) { ValueType.Optional(payload) } else if let present(outcome) = store.outcome_of(value) { ValueType.Outcome(outcome) } else if store.is_ordering(value) { ValueType.AtomicOrdering } else if store.is_va_list(value) { ValueType.VaList } else if let present(sc) = store.read_atomic_of(value) { ValueType.AtomicPlace(sc) } else if let present(acc) = store.byte_slice_pointer_of(value) { ValueType.ByteSlicePointer(acc) } else if let present(id) = store.read_byte_product_of(value) { ValueType.ReadByteProduct(id) } else if let present(id) = store.raw_byte_pointer_product(value) { ValueType.RawBytePointer(present(id), none) } else if store.is_raw_byte_pointer(value) { ValueType.RawBytePointer(none, none) } else if let present(id) = store.callable_of(value) { ValueType.Callable(id) } else if let present(shape) = store.erased_of(value) { ValueType.Erased(shape) } else if store.optional_cell_of(value).is_present() { panic("owned optional cell is an internal storage operand") } else { ValueType.from_value(value) }
    }

    // A value type for any data type that is not a store place or thin pointer.
    static fn from_value(value: DataType): ValueType {
        if let present(scalar) = value.scalar() { return ValueType.Concrete(scalar) }
        let id = value.id()
        ValueType.Store(id)
    }

    fn is_non_scalar(): bool {
        match self {
            ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.ExclusiveByteDescriptor(_, _) => true,
            ValueType.RawBytePointer(_, _) | ValueType.Callable(_) | ValueType.Closure(_) => true,
            ValueType.Erased(_) | ValueType.ErasedPointer(_, _) | ValueType.Store(_) => true,
            ValueType.Enumeration(_) | ValueType.Outcome(_) | ValueType.Optional(_) => true,
            ValueType.ConstantArray(_) | ValueType.Array(_) => true,
            ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) | ValueType.ByteArray(_) | ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) => true,
            ValueType.Text(_) | ValueType.AtomicPlace(_) | ValueType.AtomicOrdering | ValueType.VaList => true,
            _ => false
        }
    }

    // `[u8] from static`, `read [u8]` and `read [P]`: the views that had dedicated ValueType variants before slices moved onto TrackedSlice.
    fn is_plain_view(): bool {
        match self {
            ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => true,
            ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) => true,
            _ => false
        }
    }

    fn is_bytes(): bool {
        match self {
            ValueType.ByteArray(_) => true,
            _ => self.is_byte_view()
        }
    }

    fn is_byte_view(): bool {
        self.byte_backing().is_present()
    }

    fn byte_backing(): SliceBacking? {
        if let present((SliceElement.Byte, backing)) = self.slice() { present(backing) } else { none }
    }

    fn slice(): (SliceElement, SliceBacking)? {
        match self {
            ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => present((SliceElement.Byte, SliceBacking.Static)),
            ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => present((SliceElement.Byte, SliceBacking.Anonymous)),
            ValueType.TrackedSlice(SliceElement.Product(id), SliceBacking.Anonymous) => present((SliceElement.Product(id), SliceBacking.Anonymous)),
            ValueType.TrackedSlice(element, backing) => present((element, backing)),
            _ => none
        }
    }

    fn text_backing(): SliceBacking? {
        if let ValueType.Text(backing) = self { present(backing) } else { none }
    }

    fn is_text(): bool {
        match self { ValueType.Text(_) => true, _ => false }
    }

    fn slice_element(read store: nylon_types.TypeStore): ValueType? {
        if let ValueType.MutableBytes(_) = self { return present(ValueType.Concrete(Scalar.U8)) }
        if let present((element, _)) = self.slice() { present(ValueType.from_data(store, store.slice_element_value_type(element))) }
        else if self.is_bytes() { present(ValueType.Concrete(Scalar.U8)) }
        else { none }
    }

    fn outcome(): OutcomeType? {
        if let ValueType.Outcome(outcome) = self { present(outcome) } else { none }
    }

    fn optional(): nylon_types.CopyPayload? {
        if let ValueType.Optional(payload) = self { present(payload) } else { none }
    }
}
copy type Fact { scalar: ValueType?; binding: Binding?; integer: u128? }
copy type Literal { id: NodeId; operand: NodeId; magnitude: u128 }
copy type IntegerType { parent: usize; size: usize; scalar: Scalar? }
type IntegerTypes { entries: List<IntegerType> }

copy type Local {
    scalar: ValueType?
    binding: Binding
    writable: bool
}

copy type Shadow {
    symbol: usize
    previous: usize
}

copy type LoopScope {
    id: NodeId
    label_node: NodeId?
    result: ValueType?
    exits: bool
    in_range: bool
}

type Body {
    captures: List<ClosureCapture>
    checking_closure: bool
    first: usize
    expressions: List<Fact?>
    integers: IntegerTypes
    literals: List<Literal>
    negations: List<NodeId>
    c_varargs: List<(Span, ValueType)>
    specializations: List<Specialization>
    product_demand: ProductDemand?
    closure_demand: ClosureDemand?
    cell_return_match: NodeId?
    cell_arm_sources: Map<usize, usize>
    symbols: Map<List<u8>, usize>
    visible: List<usize>
    bindings: List<Local>
    shadows: List<Shadow>
    binary: List<NodeId>
    loops: List<LoopScope>
    loop_isolation: usize?
    local_count: usize
    required_constant: bool
    unsafe_context: bool
    default_argument: bool
    view_arguments: Map<(u32, usize), NodeId>
    receiver_loan_initializer: NodeId?
    receiver_loan_locals: Set<usize>
    mutable_arguments: Map<u32, MutArgument>
    erasures: Map<u32, ErasedArgument>
    addressed_locals: Set<usize>
    addressed_parameters: Set<usize>
    taken_places: Set<(bool, usize)>
    delayed_locals: Set<usize>
    read_enum_bindings: Set<usize>
    mut_slice_locals: Set<usize>
    mut_slice_nodes: Set<u32>
    safe_view_locals: Set<usize>
    safe_view_nodes: Set<u32>
    scoped_slice_capture: NodeId?
    propagating: bool
    effect: DataType?
    asynchronous: bool
    inferring_result: bool
    detail: String
    mismatch: TypeMismatch?
    // Whether an error in a statement of the function's own body block is recorded in `recovered`
    // and the next statement checked, so the body reports each independent error.
    recovering: bool
    recovered: List<ReportedError>
    // The operand type of the first `return` seen while inferring an omitted result.
    inferred_return: ValueType?
}

type CheckedPlace { path: PlacePath; target: Local; read_only: bool; borrowed_field: bool; view_field: bool }

fn place_key(binding: Binding): PlaceRoot? {
    match binding {
        Binding.Local(index) | Binding.MutableAlias(index) => present(PlaceRoot(false, index)),
        Binding.Parameter(index) => present(PlaceRoot(true, index)),
        _ => none
    }
}

extend Body {
    mut fn add_effect(error: DataType, span: Span): Unit throws CheckError {
        if error.is_scalar(Scalar.Never) {
            if self.effect.is_none() { self.effect = present(error) }
            return
        }
        if let present(previous) = self.effect, previous.is_scalar(Scalar.Never) { self.effect = none }
        if let present(previous) = self.effect, !previous.is(error) {
            throw CheckError(CheckPhase.Effects, span, "expression combines incompatible typed failure types")
        }
        self.effect = present(error)
    }

    mut fn record(id: NodeId, fact: Fact): Unit {
        let slot = id.index as usize - self.first
        if fact.binding.is_none(), let present(prev) = self.expressions[slot],
            let present(Binding.Construct(prod)) = prev.binding {
            self.expressions[slot] = present(Fact(fact.scalar, present(Binding.Construct(prod)), fact.integer))
            return
        }
        self.expressions[slot] = present(fact)
    }

}

extend IntegerTypes {
    mut fn fresh(): ValueType {
        let index = self.entries.len()
        self.entries.push(IntegerType(index, 1usize, none))
        ValueType.Integer(index)
    }

    mut fn root_of(index: usize): usize {
        var root = index
        while self.entries[root].parent != root {
            let parent = self.entries[root].parent
            let grandparent = self.entries[parent].parent
            self.entries[root].parent = grandparent
            root = grandparent
        }
        root
    }

    fn peek_known(value: ValueType): Scalar? {
        if let ValueType.Integer(index) = value {
            var cur = index
            while self.entries[cur].parent != cur {
                cur = self.entries[cur].parent
            }
            self.entries[cur].scalar
        } else { none }
    }

    mut fn known(value: ValueType): Scalar? {
        match value {
            ValueType.Concrete(scalar) => present(scalar),
            ValueType.ScalarView(scalar, _) => present(scalar),
            ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.ExclusiveByteDescriptor(_, _) => none,
            ValueType.RawBytePointer(_, _) | ValueType.Callable(_) | ValueType.Closure(_) => none,
            ValueType.Erased(_) | ValueType.ErasedPointer(_, _) | ValueType.Store(_) => none,
            ValueType.Enumeration(_) | ValueType.Outcome(_) | ValueType.Optional(_) => none,
            ValueType.ConstantArray(_) | ValueType.Array(_) => none,
            ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) | ValueType.ByteArray(_) | ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) => none,
            ValueType.Text(_) => none,
            ValueType.AtomicPlace(_) | ValueType.AtomicOrdering | ValueType.VaList => none,
            ValueType.Integer(index) => {
                let root = self.root_of(index)
                self.entries[root].scalar
            }
        }
    }

    mut fn known_or_default(value: ValueType): Scalar? {
        if let present(scalar) = self.known(value) { return present(scalar) }
        if let ValueType.Integer(_) = value { return present(Scalar.I32) }
        none
    }

    mut fn constrain_integer(index: usize, scalar: Scalar): bool {
        if scalar.integer_width() == 0u32 { return false }
        let root = self.root_of(index)
        if let present(previous) = self.entries[root].scalar { return previous.is(scalar) }
        self.entries[root].scalar = present(scalar)
        true
    }

    mut fn unify(left: ValueType, right: ValueType): bool {
        match (left, right) {
            (ValueType.ScalarView(a, left_mut), ValueType.ScalarView(b, right_mut)) => a.is(b) && left_mut == right_mut,
            (ValueType.ScalarView(a, _), ValueType.Concrete(b)) | (ValueType.Concrete(b), ValueType.ScalarView(a, _)) => a.is(b),
            (ValueType.ScalarView(scalar, _), ValueType.Integer(index)) | (ValueType.Integer(index), ValueType.ScalarView(scalar, _)) => self.constrain_integer(index, scalar),
            (ValueType.Concrete(a), ValueType.Concrete(b)) => a.is(b),
            (ValueType.Concrete(scalar), ValueType.Integer(index)) => self.constrain_integer(index, scalar),
            (ValueType.Integer(index), ValueType.Concrete(scalar)) => self.constrain_integer(index, scalar),
            (ValueType.Product(a), ValueType.Product(b)) => a.is(b),
            (ValueType.RegionProduct(a, x), ValueType.RegionProduct(b, y)) => a.is(b) && x.is(y),
            (ValueType.RegionProduct(_, _), _) | (_, ValueType.RegionProduct(_, _)) => false,
            (ValueType.ExclusiveByteDescriptor(a, x), ValueType.ExclusiveByteDescriptor(b, y)) => a.is(b) && x.is(y),
            (ValueType.ExclusiveByteDescriptor(_, _), _) | (_, ValueType.ExclusiveByteDescriptor(_, _)) => false,
            (ValueType.TrackedSlice(a, x), ValueType.TrackedSlice(b, y)) => a.is(b) && x.is(y),
            (ValueType.TrackedSlice(_, _), _) | (_, ValueType.TrackedSlice(_, _)) => false,
            (ValueType.ReadProduct(a), ValueType.ReadProduct(b)) => a.is(b),
            (ValueType.MutReceiverResult(a), ValueType.MutReceiverResult(b)) => a.is(b),
            (ValueType.MutReceiverResult(_), _) | (_, ValueType.MutReceiverResult(_)) => false,
            (ValueType.ReadProduct(_), _) | (_, ValueType.ReadProduct(_)) => false,
            (ValueType.ReadByteProduct(a), ValueType.ReadByteProduct(b)) => a.is(b),
            (ValueType.ReadByteProduct(_), _) | (_, ValueType.ReadByteProduct(_)) => false,
            (ValueType.RawBytePointer(_, _), _) | (_, ValueType.RawBytePointer(_, _)) => false,
            (ValueType.Enumeration(a), ValueType.Enumeration(b)) => a.is(b),
            (ValueType.Outcome(a), ValueType.Outcome(b)) => a.is(b),
            (ValueType.Optional(a), ValueType.Optional(b)) => a.same_value_type(b),
            (ValueType.Optional(_), _) | (_, ValueType.Optional(_)) => false,
            (ValueType.Outcome(_), _) | (_, ValueType.Outcome(_)) => false,
            (ValueType.MutableBytes(a), ValueType.MutableBytes(b)) => a.is(b),
            (ValueType.MutableBytes(_), _) | (_, ValueType.MutableBytes(_)) => false,
            (ValueType.Text(left), ValueType.Text(right)) => left.is(right),
            (ValueType.Text(_), _) | (_, ValueType.Text(_)) => false,
            (ValueType.ByteArray(a), ValueType.ByteArray(b)) => a == b,
            (ValueType.ConstantArray(a), ValueType.ConstantArray(b)) => a == b,
            (ValueType.ConstantArray(_), _) | (_, ValueType.ConstantArray(_)) => false,
            (ValueType.Array(a), ValueType.Array(b)) => a.is(b),
            (ValueType.Array(_), _) | (_, ValueType.Array(_)) => false,
            (ValueType.Closure(a), ValueType.Closure(b)) => a.index == b.index,
            (ValueType.Closure(_), _) | (_, ValueType.Closure(_)) => false,
            (ValueType.ErasedPointer(a, x), ValueType.ErasedPointer(b, y)) => a as u8 == b as u8 && x == y,
            (ValueType.ErasedPointer(_, _), _) | (_, ValueType.ErasedPointer(_, _)) => false,
            (ValueType.Erased(a), ValueType.Erased(b)) => a == b,
            (ValueType.Erased(_), _) | (_, ValueType.Erased(_)) => false,
            (ValueType.Store(a), ValueType.Store(b)) => a.index == b.index,
            (ValueType.Store(_), _) | (_, ValueType.Store(_)) => false,
            (ValueType.Callable(a), ValueType.Callable(b)) => a == b,
            (ValueType.Callable(_), _) | (_, ValueType.Callable(_)) => false,
            (ValueType.DoublePointer(aa, ap), ValueType.DoublePointer(ba, bp)) => (aa as u32) == (ba as u32) && ap.is(bp),
            (ValueType.AtomicPlace(a), ValueType.AtomicPlace(b)) => a.is(b),
            (ValueType.AtomicOrdering, ValueType.AtomicOrdering) => true,
            (ValueType.VaList, ValueType.VaList) => true,
            (ValueType.AtomicPlace(_) | ValueType.AtomicOrdering | ValueType.VaList, _) | (_, ValueType.AtomicPlace(_) | ValueType.AtomicOrdering | ValueType.VaList) => false,
            (ValueType.ByteSlicePointer(a), ValueType.ByteSlicePointer(b)) => a as u32 == b as u32,
            (ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_), _) | (_, ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_)) => false,
            (ValueType.ByteArray(_), _) | (_, ValueType.ByteArray(_)) => false,
            (ValueType.Product(_), _) | (_, ValueType.Product(_)) => false,
            (ValueType.Enumeration(_), _) | (_, ValueType.Enumeration(_)) => false,
            (ValueType.Integer(a), ValueType.Integer(b)) => {
                var a_root = self.root_of(a)
                var b_root = self.root_of(b)
                if a_root == b_root { return true }
                if self.entries[a_root].size < self.entries[b_root].size {
                    let swap = a_root
                    a_root = b_root
                    b_root = swap
                }
                let a_type = self.entries[a_root].scalar
                let b_type = self.entries[b_root].scalar
                if let present(a_scalar) = a_type, let present(b_scalar) = b_type, !a_scalar.is(b_scalar) {
                    return false
                }
                self.entries[b_root].parent = a_root
                let size = self.entries[b_root].size
                self.entries[a_root].size += size
                if a_type.is_none() { self.entries[a_root].scalar = b_type }
                true
            }
        }
    }
}

type Context<region r> {
    source: read SourceFile from r
    sources: read List<SourceModule> from r
    owner: FunctionId
    declarations: read List<Declarations> from r
    layouts: read List<List<ProductState>> from r
    constants: read List<Constant> from r
    mounts: read Map<List<u8>, usize> from r
    package_mounts: read List<Map<List<u8>, usize>> from r
    libraries: read Map<List<u8>, usize> from r
    type_arguments: read [GenericArgument] from r
    tuples: read Map<List<u32>, ProductId> from r
    // The compilation's TypeStore with every nominal and written type registered.
    types: read TypeRegistry from r
}

extend<region r> Context<region r> {
    fn owns_value(value: ValueType?): bool {
        match value {
            present(ValueType.Product(id) | ValueType.RegionProduct(id, _)) =>
                !self.declarations[id.module_index].products[id.index].copyable,
            present(ValueType.Enumeration(id)) => !self.declarations[id.module_index].enumerations[id.index].copyable,
            present(ValueType.Store(tid)) => !self.types.store.is_copy(tid),
            // An optional read view (`(read P from r)?`) is a copyable view, never an owner of P.
            present(ValueType.Optional(nylon_types.CopyPayload.ReadProduct(_))) => false,
            present(ValueType.Optional(nylon_types.CopyPayload.ReadEnumeration(_))) => false,
            present(ValueType.Optional(payload)) => self.owns_value(present(ValueType.from_data(self.types.store, self.types.store.copy_value_type(payload)))),
            present(ValueType.Outcome(outcome)) =>
                self.owns_value(present(ValueType.from_data(self.types.store, self.types.store.effect_value_type(outcome.ok)))) ||
                self.owns_value(present(ValueType.from_data(self.types.store, self.types.store.effect_value_type(outcome.err)))),
            _ => false
        }
    }

    fn format_parameter(binding: Binding): bool {
        if let Binding.Parameter(index) = binding {
            let function = read self.declarations[self.owner.module_index].functions[self.owner.index]
            for slot in function.format_parameters.as_slice() {
                if slot == index { return true }
            }
        }
        false
    }

    // A closure environment passed by value to a callback parameter (`read f: F`, `mut f: F`,
    // `take f: F`) belongs to the callee, which borrows it exclusively to call a closure whose
    // invoke function takes its environment as `mut`. The closure's own invoke function is excluded.
    fn closure_env_parameter(parameter: DataType): bool {
        if self.declarations[self.owner.module_index].closure_fn_envs.get(self.owner.index).is_present() { return false }
        let present(env) = self.types.store.product_of(parameter) else { return false }
        self.declarations[env.module_index].closure_product_fns.get(env.index).is_present()
    }

    // Whether the parameter at `index` (the receiver first, if the function has one) is declared `mut`.
    fn declared_mut_parameter(index: usize): bool {
        let scope = read self.declarations[self.owner.module_index]
        if self.owner.index >= scope.parameter_owners.len() { return false }
        let origin = scope.parameter_owners[self.owner.index]
        if origin >= scope.function_headers.len() { return false }
        let header = read scope.function_headers[origin]
        var position = index
        if let present(mr) = header.method_receiver {
            if index == 0usize {
                return if let interfaces.Receiver.Mut = mr.access { true } else { false }
            }
            position = index - 1usize
        }
        if position >= header.parameters.len() { return false }
        let parsed = read self.source.syntax
        let parameter_id = header.parameters[position]
        if (parameter_id.index as usize) >= parsed.nodes.len() { return false }
        let parameter = node(parsed, parameter_id)
        let present(operation) = parameter.operation else { return false }
        if (operation as usize) >= parsed.tokens.len() { return false }
        let word = parsed.tokens[operation as usize].span
        let bytes = self.source.bytes.as_slice()
        read bytes[word.begin as usize..word.end as usize] == b"mut"
    }

    fn declared_error(): DataType? {
        let scope = read self.declarations[self.owner.module_index]
        if let present(kind) = scope.async_functions.get(self.owner.index) {
            match kind {
                AsyncKind.Poll(_, _, error, _, _) => { return error },
                _ => {}
            }
        }
        scope.functions[self.owner.index].error
    }

    fn declared_result(): DataType {
        let scope = read self.declarations[self.owner.module_index]
        if let present(kind) = scope.async_functions.get(self.owner.index) {
            match kind {
                AsyncKind.Poll(_, _, _, _, result) => { return result },
                _ => {}
            }
        }
        scope.functions[self.owner.index].result
    }

    fn resolve(read body: Body, read spelling: List<u8>): Local? {
        if body.required_constant { return none }
        if let present(symbol) = body.symbols.get(spelling) {
            let visible = body.visible[*symbol]
            if visible != 0usize { return present(body.bindings[visible - 1usize]) }
        }
        let scope = read self.declarations[self.owner.module_index]
        let origin = scope.parameter_owners[self.owner.index]
        let present(index) = scope.parameters[origin].get(spelling) else { return none }
        let index = *index
        if !self.type_arguments.is_empty() && origin < scope.function_headers.len() {
            let header = read scope.function_headers[origin]
            let param_idx: usize? = if header.method_receiver.is_present() {
                if index > 0usize { present(index - 1usize) } else { none }
            } else { present(index) }
            if let present(pidx) = param_idx,
                let present(sig) = header.generics.as_view(),
                pidx < sig.parameters.len(),
                let GenericType.DirectCallback(slot, _) = sig.parameters[pidx],
                slot < self.type_arguments.len(),
                let GenericArgument.DirectCallback(target) = self.type_arguments[slot] {
                return present(Local(none, Binding.DirectCallbackParameter(target), false))
            }
        }
        var async_param: DataType? = none
        if let present(kind) = scope.async_functions.get(self.owner.index) {
            match kind {
                AsyncKind.Poll(_, _, _, params, _) => {
                    if index >= params.len() { return none }
                    async_param = present(params[index])
                },
                _ => {}
            }
        }
        let parameter = if let present(found_param) = async_param {
            found_param
        } else {
            let parameters = read scope.functions[self.owner.index].parameters
            if index >= parameters.len() { return none }
            parameters[index]
        }
        if let present((payload, cell_access)) = self.types.store.optional_cell_of(parameter), let PointerAccess.Read = cell_access {
            return present(Local(none, Binding.OptionalCellParameter(index, payload), false))
        }
        let exclusive_descriptor = self.types.store.exclusive_byte_descriptor_of(parameter).is_present()
        let anon_mut_bytes = self.types.store.mutable_bytes_of(parameter).is_present() ||
            (if let present(PointerAccess.Mut) = self.types.store.byte_slice_pointer_of(parameter) { true } else { false })
        // `mut xs: [T]` shares the tracked slice type of `read xs: [T]`; its declaration makes it writable.
        let mut_tracked_slice = self.types.store.tracked_slice_of(parameter).is_present() && self.declared_mut_parameter(index)
        present(Local(present(ValueType.from_data(self.types.store, parameter)), Binding.Parameter(index),
            anon_mut_bytes || exclusive_descriptor || mut_tracked_slice || self.closure_env_parameter(parameter) ||
                (self.types.store.stored_type(parameter).is_present() && !self.types.store.is_read_place(parameter))))
    }
}

fn unsupported(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "native semantic checking does not support this construct yet")
}

fn node(read parsed: Parsed, id: NodeId): SyntaxNode {
    parsed.nodes[id.index as usize]
}

fn child(read parsed: Parsed, parent: SyntaxNode, index: u32): NodeId {
    if index >= parent.children.end - parent.children.begin {
        panic("syntax child index out of range")
    }
    parsed.children[(parent.children.begin + index) as usize]
}

fn name(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): List<u8> throws CheckError {
    let present(identifier) = parsed.tokens[item.tokens.begin as usize].identifier(bytes) else {
        throw unsupported(item.span)
    }
    identifier
}

fn root_node(read parsed: Parsed): SyntaxNode throws CheckError {
    let present(root_id) = parsed.root else { throw unsupported(Span(0, 0, 0)) }
    let root = node(parsed, root_id)
    if parsed.diagnostics.error_count != 0 { throw unsupported(root.span) }
    root
}

internal fn scalar_type(read bytes: [u8], annotation: SyntaxNode): Scalar throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported(annotation.span)
    }
    try scalar_spelling(bytes, annotation.span)
}

fn scalar_spelling(read bytes: [u8], span: Span): Scalar throws CheckError {
    let present(scalar) = primitive_scalar(read bytes[span.begin as usize..span.end as usize]) else {
        throw unsupported(span)
    }
    scalar
}

fn primitive_scalar(read spelling: [u8]): Scalar? {
    if read spelling == b"bool" { present(Scalar.Bool) }
    else if read spelling == b"char" { present(Scalar.Char) }
    else if read spelling == b"Unit" { present(Scalar.Unit) }
    else if read spelling == b"f32" { present(Scalar.F32) }
    else if read spelling == b"f64" { present(Scalar.F64) }
    else { integer_type(spelling) }
}

fn floating_literal(read spelling: [u8], expected: ValueType?, span: Span): (Scalar, u64) throws CheckError {
    var end = spelling.len()
    var suffix: Scalar? = none
    if end >= 3usize && spelling[end - 3usize] == b'f' {
        if spelling[end - 2usize] == b'3' && spelling[end - 1usize] == b'2' {
            suffix = present(Scalar.F32)
            end -= 3usize
        } else if spelling[end - 2usize] == b'6' && spelling[end - 1usize] == b'4' {
            suffix = present(Scalar.F64)
            end -= 3usize
        }
    }
    let scalar = if let present(explicit) = suffix { explicit }
        else if let present(ValueType.Concrete(Scalar.F32)) = expected { Scalar.F32 }
        else { Scalar.F64 }
    var clean = with_capacity<u8>(end)
    for index in 0usize..end {
        let byte = spelling[index]
        if byte == b'_' { continue }
        clean.push(byte)
    }
    let text = unsafe { from_utf8_unchecked(clean.as_slice()) }
    if scalar.is(Scalar.F32) {
        let success(value) = capture f32.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F32, value.to_bits() as u64)
    } else {
        let success(value) = capture f64.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F64, value.to_bits())
    }
}

type ProductApplications {
    indices: Map<(usize, usize, List<(usize, usize, usize)>), ProductId>
    pending: List<List<ProductHeader>>
    tuples: Map<List<u32>, ProductId>
    fields: List<(ProductId, usize)>
    enum_indices: Map<(usize, usize, List<(usize, usize, usize)>), EnumId>
    enum_pending: List<List<Enumeration>>
    enum_variants: List<(EnumId, usize)>
}

fn integer_type(read spelling: [u8]): Scalar? {
    if read spelling == b"i32" { present(Scalar.I32) }
    else if read spelling == b"i8" { present(Scalar.I8) }
    else if read spelling == b"i16" { present(Scalar.I16) }
    else if read spelling == b"i64" { present(Scalar.I64) }
    else if read spelling == b"i128" { present(Scalar.I128) }
    else if read spelling == b"isize" { present(Scalar.Isize) }
    else if read spelling == b"u8" { present(Scalar.U8) }
    else if read spelling == b"u16" { present(Scalar.U16) }
    else if read spelling == b"u32" { present(Scalar.U32) }
    else if read spelling == b"u64" { present(Scalar.U64) }
    else if read spelling == b"u128" { present(Scalar.U128) }
    else if read spelling == b"usize" { present(Scalar.Usize) }
    else { none }
}

fn integer_magnitude(read bytes: [u8], span: Span): (usize, u128) throws CheckError {
    var position = 0usize
    var radix = 10u128
    if bytes.len() >= 2usize && bytes[0] == b'0' {
        radix = match bytes[1] {
            b'x' => 16u128, b'o' => 8u128, b'b' => 2u128, _ => 10u128
        }
        if radix != 10u128 { position = 2usize }
    }
    var magnitude = 0u128
    var needs_digit = true
    var has_digit = false
    let maximum = 340282366920938463463374607431768211455u128
    let limit = maximum / radix
    let last_digit = maximum % radix
    while position < bytes.len() {
        let byte = bytes[position]
        if byte == b'_' {
            if radix == 10u128 && needs_digit {
                throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
            }
            needs_digit = true
            position += 1usize
            continue
        }
        let digit = if byte >= b'0' && byte <= b'9' { (byte - b'0') as u128 }
            else if radix == 16u128 && byte >= b'a' && byte <= b'f' { (byte - b'a') as u128 + 10u128 }
            else if radix == 16u128 && byte >= b'A' && byte <= b'F' { (byte - b'A') as u128 + 10u128 }
            else { break }
        if digit >= radix { throw CheckError(CheckPhase.Lex, span, "malformed integer literal") }
        if magnitude > limit || (magnitude == limit && digit > last_digit) {
            throw CheckError(CheckPhase.Type, span, "integer literal exceeds 128 bits")
        }
        magnitude = magnitude * radix + digit
        needs_digit = false
        has_digit = true
        position += 1usize
    }
    if radix == 10u128 && needs_digit {
        throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
    }
    if !has_digit { throw CheckError(CheckPhase.Lex, span, "integer literal requires digits") }
    (position, magnitude)
}

fn integer(read bytes: [u8], span: Span): (Scalar?, u128) throws CheckError {
    let (position, magnitude) = try integer_magnitude(bytes, span)
    if position == bytes.len() { return (none, magnitude) }
    let suffix = read bytes[position..bytes.len()]
    if let present(scalar) = integer_type(suffix) { return (present(scalar), magnitude) }
    if suffix == b"i128" || suffix == b"u128" {
        throw unsupported(span)
    }
    throw CheckError(CheckPhase.Lex, span, "malformed integer literal")
}

copy type LayoutValue {
    key: (usize, usize, usize)
    layout: ObjectLayout
    copyable: bool
}

type GenericLayouts {
    indices: Map<(usize, usize, List<(usize, usize, usize)>), usize>
    values: List<LayoutValue?>
}

fn require_type(read store: nylon_types.TypeStore, mut body: Body, value: ValueType?, expected: ValueType, span: Span): Unit throws CheckError {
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
        throw unsupported(span)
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
            if (!e_mut || a_mut) && checking.store_support.store_types_storage_compatible(store, ap.payload, ep.payload) { return }
        }
        if let ValueType.DoublePointer(aa, inner_ptr) = actual {
            let ep = read store.pointer(etid)
            let e_mut = if let nylon_types.store.records.ParameterMode.Mut = ep.mode { true } else { false }
            let a_mut = if let PointerAccess.Mut = aa { true } else { false }
            let inner_tid = store.thin_pointer(inner_ptr).id()
            if (!e_mut || a_mut) && checking.store_support.store_types_storage_compatible(store, inner_tid, ep.payload) { return }
        }
    }
    if let ValueType.DoublePointer(ea, inner_ptr) = expected, let ValueType.Store(atid) = actual, store.is_pointer(atid) {
        let ap = read store.pointer(atid)
        let e_mut = if let PointerAccess.Mut = ea { true } else { false }
        let a_mut = if let nylon_types.store.records.ParameterMode.Mut = ap.mode { true } else { false }
        let inner_tid = store.thin_pointer(inner_ptr).id()
        if (!e_mut || a_mut) && checking.store_support.store_types_storage_compatible(store, ap.payload, inner_tid) { return }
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
        let message = match (exp_scalar, got_scalar) {
            (Scalar.I32, Scalar.Bool) => "expected i32, found bool",
            (Scalar.I32, Scalar.Unit) => "expected i32, found Unit",
            (Scalar.Bool, Scalar.I32) => "expected bool, found i32",
            (Scalar.Bool, Scalar.Unit) => "expected bool, found Unit",
            (Scalar.Unit, Scalar.I32) => "expected Unit, found i32",
            (Scalar.Unit, Scalar.Bool) => "expected Unit, found bool",
            _ => "scalar type does not match the expected type"
        }
        throw CheckError(CheckPhase.Type, span, message)
    }
    record_type_mismatch(mut body, expected, actual, span)
    throw CheckError(CheckPhase.Type, span, "value does not match the expected type")
}

fn value_field_type(read store: nylon_types.TypeStore, field: FieldType, span: Span,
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
                let Pointee.Scalar(Scalar.U8) = pointee else { throw unsupported(span) }
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)
            },
            SliceBacking.Parameter(_) | SliceBacking.Anonymous => {
                let present(element) = SliceElement.from_pointee(pointee) else { throw unsupported(span) }
                ValueType.TrackedSlice(element, SliceBacking.Anonymous)
            },
            _ => throw unsupported(span)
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
            _ => throw unsupported(span)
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

extend InherentOwner {
    fn identity(): (usize, u8, usize) {
        match self {
            InherentOwner.Product(id) => (id.module_index, 0u8, id.index),
            InherentOwner.Enumeration(id) => (id.module_index, 1u8, id.index),
            InherentOwner.Scalar(scalar) => (0usize, 2u8, scalar as usize),
            InherentOwner.Text => (0usize, 3u8, 0usize),
            InherentOwner.Slice(element) => (0usize, 4u8, element.index as usize),
            InherentOwner.Optional(payload) => (0usize, 5u8, payload.index as usize),
            InherentOwner.Outcome(outcome) => (0usize, 6u8, outcome.index as usize)
        }
    }
}

extend Body {
    mut fn restore_scope(mark: usize): Unit {
        while self.shadows.len() > mark {
            let shadow = self.shadows.pop().or_panic()
            self.visible[shadow.symbol] = shadow.previous
        }
    }

    mut fn bind_local(take identifier: List<u8>, entry: Local): Unit {
        let symbol = if let present(slot) = self.symbols.get(identifier) { *slot } else {
            let _ = self.symbols.insert(take identifier, self.visible.len())
            self.visible.push(0usize)
            self.visible.len() - 1usize
        }
        self.shadows.push(Shadow(symbol, self.visible[symbol]))
        self.bindings.push(entry)
        self.visible[symbol] = self.bindings.len()
    }
}

extend Body {

}

fn byte_input_source(read bytes: [u8], read parsed: Parsed, read body: Body, id: NodeId): usize? throws CheckError {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0u32)
            continue
        }
        if item.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, item)
            if read bytes[access.begin as usize..access.end as usize] != b"read" { return none }
            cursor = child(parsed, item, 0u32)
            continue
        }
        let present(fact) = checked_fact(body, cursor) else { return none }
        match fact.binding {
            present(Binding.Parameter(index)) => { return present(index) },
            present(Binding.SliceRange(_, _, _)) => { cursor = child(parsed, item, 0u32) },
            _ => { return none }
        }
    }
}

copy enum ArrayOperand { None, Index, ReadArgument }

type ProductState {
    fields: List<ProductField>
    layout: ObjectLayout?
    entered: bool
    value_eligible: bool
    read_eligible: bool
    region_field: usize?
}

fn has_byte_tail(read store: nylon_types.TypeStore, read state: ProductState): bool {
    !state.fields.is_empty() && store.is_byte_tail_field(state.fields[0usize].field_type)
}

fn ref_cell_payload(read store: nylon_types.TypeStore, read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): Pointee? {
    let cells = read declarations[id.module_index].ref_cells
    if cells.is_empty() { return none }
    let fields = read layouts[id.module_index][id.index].fields
    if fields.len() != 2usize { return none }
    let ftid = fields[1usize].field_type.id()
    let dt = DataType.Store(ftid)
    let payload = if let present(scalar) = dt.scalar() {
        Pointee.Scalar(scalar)
    } else if let present(product) = store.product_of(dt) {
        Pointee.Product(product)
    } else if let present(enumeration) = store.enumeration_of(dt) {
        Pointee.Enumeration(enumeration)
    } else if store.array_parts(ftid).is_present() {
        store.pointee_form(ftid)
    } else { return none }
    if let present(cell) = cells.get(payload.identity_key()), cell.is(id) { return present(payload) }
    if let present(cell) = cells.get(Pointee.Store(ftid).identity_key()), cell.is(id) { return present(payload) }
    none
}

fn ref_cell_instance(read store: nylon_types.TypeStore, read declarations: List<Declarations>, owner: usize, argument: GenericArgument): ProductId? {
    let GenericArgument.Store(tid) = argument else { return none }
    let present(payload) = store.identity_pointee(TypeIdentity.Store(tid)) else { return none }
    let present(cell) = declarations[owner].ref_cells.get(payload.identity_key()) else { return none }
    present(*cell)
}

fn owned_effect_payload(read declarations: List<Declarations>, read layouts: List<List<ProductState>>,
    payload: EffectPayload, structural: bool, mut seen: Set<(usize, usize)>, mut pending: List<ProductId>): bool {
    match payload {
        EffectPayload.Value(nylon_types.CopyPayload.Scalar(scalar)) => !scalar.is(Scalar.Never),
        EffectPayload.Value(nylon_types.CopyPayload.Product(target)) => {
            if layouts[target.module_index][target.index].value_eligible { true }
            else if structural {
                if seen.insert((target.module_index, target.index)) { pending.push(target) }
                true
            } else { false }
        },
        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        _ => true
    }
}

fn owned_product_value(read store: nylon_types.TypeStore, read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): bool {
    var pending = List<ProductId>()
    var seen = Set<(usize, usize)>()
    var product = id
    while true {
        let header = read declarations[product.module_index].products[product.index]
        let state = read layouts[product.module_index][product.index]
        if header.copyable || !state.read_eligible || state.layout.is_none() { return false }
        let structural = (header.application.is_present() && header.destructor.is_none()) ||
            header.members.kind.is(NodeKind.TypeTuple) ||
            ref_cell_payload(store, declarations, layouts, product).is_present()
        for member in state.fields.as_slice() {
            let supported = if store.field_erased_pointer_of(member.field_type).is_present() {
                true
            } else if let present((_, 0usize, _)) = store.field_region_product_of(member.field_type) {
                true
            } else if let present((_, 0usize)) = store.field_erased_mut_write_of(member.field_type) {
                true
            } else if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Static)) = store.field_slice_of(member.field_type) {
                true
            } else if store.is_byte_tail_field(member.field_type) || store.is_mutable_region_bytes_field(member.field_type) ||
                store.field_region_product_of(member.field_type).is_present() ||
                store.field_erased_mut_write_of(member.field_type).is_present() ||
                store.field_slice_of(member.field_type).is_present() {
                false
            } else {
                let ftid = member.field_type.id()
                let dt = DataType.Store(ftid)
                if let present(scalar) = dt.scalar() {
                    !scalar.is(Scalar.Never)
                } else if store.is_text_data(dt) {
                    match store.text_backing_of(dt) {
                        present(SliceBacking.Static) | present(SliceBacking.Anonymous) | present(SliceBacking.Parameter(0usize)) => true,
                        _ => false
                    }
                } else if store.is_callable(ftid) || store.optional_payload_of(dt).is_present() ||
                    store.array_of(dt).is_present() || store.byte_slice_pointer_of(dt).is_present() {
                    true
                } else if let present(target) = store.product_of(dt) {
                    if layouts[target.module_index][target.index].value_eligible { true }
                    else {
                        if seen.insert((target.module_index, target.index)) { pending.push(target) }
                        true
                    }
                } else if let present(outcome) = store.outcome_of(dt) {
                    owned_effect_payload(declarations, layouts, outcome.ok, structural, mut seen, mut pending) &&
                    owned_effect_payload(declarations, layouts, outcome.err, structural, mut seen, mut pending)
                } else if let present(target) = store.enumeration_of(dt) {
                    let e = read declarations[target.module_index].enumerations[target.index]
                    (e.copyable && e.value_eligible) || (!e.copyable && e.payload_layout.is_present())
                } else {
                    true
                }
            }
            if !supported { return false }
        }
        let present(next) = pending.pop() else { return true }
        product = next
    }
}

// With NYLON_TIMINGS set, prints the time since `clock` for one checking phase and restarts it.
pub fn phase_time(read phase: Text, mut clock: std.time.Instant): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_TIMINGS")).is_none() { return }
    let millis = clock.elapsed().as_millis()
    std.io.eprint(f"timing: {phase} {millis} ms\n")
    clock = std.time.now()
}

fn inferred_result_data(mut registry: TypeRegistry, inferred: ValueType?): DataType? {
    match inferred {
        present(ValueType.Concrete(scalar)) => present(DataType.from_scalar(scalar)),
        present(ValueType.Product(pid)) => present(registry.store.product_data(pid)),
        present(ValueType.Enumeration(eid)) => present(registry.store.enumeration_data(eid)),
        present(ValueType.Optional(payload)) => present(registry.store.optional_data(payload)),
        present(ValueType.Outcome(outcome)) => present(registry.store.outcome_data(outcome)),
        present(ValueType.Array(array)) => present(registry.store.array_data(array)),
        present(ValueType.Text(SliceBacking.Temporary(_))) => present(registry.store.text_data(SliceBacking.Anonymous)),
        present(ValueType.Text(backing)) => present(registry.store.text_data(backing)),
        present(ValueType.MutableBytes(backing)) => present(registry.store.mutable_bytes(backing)),
        present(ValueType.TrackedSlice(element, backing)) => present(registry.store.tracked_slice(element, backing)),
        present(ValueType.ByteArray(_)) => present(registry.store.tracked_slice(SliceElement.Byte, SliceBacking.Static)),
        present(ValueType.RegionProduct(pid, backing)) => present(registry.store.region_product(pid, backing)),
        present(ValueType.ExclusiveByteDescriptor(pid, backing)) => present(registry.store.exclusive_byte_descriptor(pid, backing)),
        present(ValueType.Callable(cid)) => present(registry.store.callable_data(cid)),
        present(ValueType.DoublePointer(access, inner)) => {
            let inner_id = registry.store.thin_pointer(inner).id()
            let mode = if let PointerAccess.Mut = access { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
            present(DataType.Store(registry.store.pointer_type(inner_id, mode)))
        },
        present(ValueType.ByteSlicePointer(access)) => present(registry.store.byte_slice_pointer(access)),
        present(ValueType.Erased(shape)) => present(registry.store.erased_data(shape)),
        present(ValueType.AtomicOrdering) => present(registry.store.ordering_data()),
        present(ValueType.AtomicPlace(sc)) => present(registry.store.read_atomic_pointer(sc)),
        present(ValueType.ReadProduct(pid)) => present(registry.store.place(Pointee.Product(pid), PointerAccess.Read)),
        present(ValueType.MutReceiverResult(pid)) => present(registry.store.place(Pointee.Product(pid), PointerAccess.Mut)),
        present(ValueType.ReadByteProduct(pid)) => present(registry.store.read_byte_product(pid)),
        present(ValueType.RawBytePointer(pid, _)) => present(registry.store.raw_byte_pointer(pid)),
        present(ValueType.ScalarView(sc, m)) => present(registry.store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read })),
        present(ValueType.Store(tid)) => present(if let present(sc) = checking.store_support.store_scalar(tid) { DataType.from_scalar(sc) } else { DataType.Store(tid) }),
        _ => none
    }
}

// An `async fn` with no declared result has the type its body yields. Its `Poll` enum was built
// with `Unit`, so the payload is filled in once the body has been inferred.
fn infer_async_results(read sources: List<SourceModule>, mut declarations: List<Declarations>, mut product_states: List<List<ProductState>>,
    read constant_items: List<Constant>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut applications: ProductApplications, read library_packages: Set<usize>, mut registry: TypeRegistry): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        for index in 0usize..declarations[owner].functions.len() {
            var coroutine: ProductId? = none
            var poll: EnumId? = none
            var parameters = List<DataType>()
            if let present(kind) = declarations[owner].async_functions.get(index) {
                match kind {
                    AsyncKind.Poll(found, enumeration, error, params, result) => {
                        if error.is_none() && result.is_scalar(Scalar.Unit) {
                            coroutine = present(found)
                            poll = present(enumeration)
                            for parameter in params.as_slice() { let held = parameter; parameters.push(held) }
                        }
                    },
                    _ => {}
                }
            }
            let present(coroutine_id) = coroutine else { continue }
            let present(poll_id) = poll else { continue }
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            if header.result.index != header.body.index { continue }
            var demands = List<ProductDemand>()
            let inferred = {
                let arguments = List<GenericArgument>()
                let context = Context(source_file(sources, owner), read sources, FunctionId(owner, index), read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let function = read declarations[owner].functions[index]
                match capture infer_body_result(context, function.body, function.unsafe_call, mut demands, true) {
                    success(found) => found,
                    failure(_) => none
                }
            }
            let present(output) = inferred_result_data(mut registry, inferred) else { continue }
            if output.is_scalar(Scalar.Unit) { continue }
            let owned = if let present(p) = registry.store.product_of(output) {
                !declarations[p.module_index].products[p.index].copyable
            } else if let present(e) = registry.store.enumeration_of(output) {
                !declarations[e.module_index].enumerations[e.index].copyable
            } else { false }
            declarations[poll_id.module_index].enumerations[poll_id.index].variants[0usize].types[0usize] = output
            declarations[poll_id.module_index].enumerations[poll_id.index].copyable = !owned
            let coroutine_key = coroutine_id.index + 0usize
            let _ = declarations[owner].coroutines.insert(coroutine_key, (FunctionId(owner, index), poll_id, output))
            let _ = declarations[owner].async_functions.insert(index,
                AsyncKind.Poll(coroutine_id, poll_id, none, take parameters, output))
            if let present(poll_type) = registry.store.enumeration_id_type(poll_id) {
                let fields = alloc.vec.from_array([nylon_types.store.records.TypeField.named(b"0", output.id())])
                let variants = alloc.vec.from_array([
                    nylon_types.store.records.VariantType.named(b"Ready", [0u32]),
                    nylon_types.store.records.VariantType.named(b"Pending", List<u32>().as_slice())
                ])
                registry.store.define_enumeration(poll_type, take variants, take fields)
            }
        }
    }
}

// Functions written without a result type take it from their body (the seed's
// inferFunctionResult). Callees may be inferred too, so this repeats until no result changes,
// which reaches the result the seed gets by inferring callees first. A body that cannot be
// checked yet keeps Unit here; checking it for real reports its error.
fn infer_results(read sources: List<SourceModule>, mut declarations: List<Declarations>, mut product_states: List<List<ProductState>>,
    read constant_items: List<Constant>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut applications: ProductApplications, read library_packages: Set<usize>, mut registry: TypeRegistry): Set<(usize, usize)> throws CheckError {
    var failed = Set<(usize, usize)>()
    var candidates = List<FunctionId>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        for index in 0usize..declarations[owner].functions.len() {
            let function = read declarations[owner].functions[index]
            if function.is_c_import() || declarations[owner].async_functions.contains_key(index) { continue }
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            let header_syntax = read source_file(sources, owner).syntax
            let opaque = node(header_syntax, header.result).kind.is(NodeKind.TypeOpaque)
            if header.body.index != function.body.index || (header.result.index != header.body.index && !opaque) { continue }
            if !function.result.is_scalar(Scalar.Unit) { continue }
            let syntax = read source_file(sources, owner).syntax
            if !node(syntax, function.declaration).kind.is(NodeKind.Function) { continue }
            candidates.push(FunctionId(owner, index))
        }
    }
    // Results start at Never (no value yet), so a call to a function whose result is still being
    // inferred, as in mutual recursion, does not decide the caller's result.
    for id in candidates.as_slice() {
        declarations[id.module_index].functions[id.index].result = DataType.from_scalar(Scalar.Never)
    }
    let max_rounds = candidates.len() * 2usize + 2usize
    // A body whose value is a tuple with no product yet (`fn pair() { (1, 2) }`) is inferred again
    // once the tuple is materialized, as checking it would; those rounds are bounded separately.
    let materialize_limit = candidates.len() * 4usize + 8usize
    var materialized = 0usize
    var round = 0usize
    while !candidates.is_empty() && round < max_rounds {
        round += 1usize
        var changed = false
        var retry = false
        for id in candidates.as_slice() {
            var demands = List<ProductDemand>()
            let inferred = {
                let arguments = List<GenericArgument>()
                let context = Context(source_file(sources, id.module_index), read sources, FunctionId(id.module_index, id.index), read declarations,
                    read product_states, read constant_items, read mounts[sources[id.module_index].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let function = read declarations[id.module_index].functions[id.index]
                match capture infer_body_result(context, function.body, function.unsafe_call, mut demands) {
                    success(result) => {
                        let _ = failed.remove((id.module_index, id.index))
                        result
                    },
                    failure(_) => {
                        let _ = failed.insert((id.module_index, id.index))
                        none
                    }
                }
            }
            if materialized < materialize_limit {
                let demand = demands.pop()
                match take demand {
                    present(request) => {
                        match take request {
                            ProductDemand.TupleExpr(t_owner, tuple_id, components, span) => {
                                match capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                                    mut registry, mut applications, t_owner, tuple_id, components.as_slice(), span) {
                                    success(_) => {
                                        link_all(sources, declarations, libraries, mut registry)
                                        materialized += 1usize
                                        retry = true
                                    },
                                    failure(_) => {}
                                }
                            },
                            ProductDemand.EscapingClosure(declaration, literal, arguments, captures, names, types, result, taking, span) => {
                                match capture materialize_escaping_closure(sources, mut declarations, mut product_states, mounts, libraries,
                                    mut registry, declaration, literal, arguments, captures, names, types, result, taking, span) {
                                    success(_) => {
                                        link_all(sources, declarations, libraries, mut registry)
                                        materialized += 1usize
                                        retry = true
                                    },
                                    failure(_) => {}
                                }
                            },
                            _ => {}
                        }
                    },
                    none => {}
                }
            }
            let inferred_data = inferred_result_data(mut registry, inferred)
            let result = if let present(found) = inferred_data { found } else { DataType.from_scalar(Scalar.Unit) }
            if !declarations[id.module_index].functions[id.index].result.is(result) {
                declarations[id.module_index].functions[id.index].result = result
                changed = true
            }
        }
        if !changed && !retry { break }
        if retry { round -= 1usize }
        if round == max_rounds {
            let first = candidates[0usize]
            let span = node(source_file(sources, first.module_index).syntax, declarations[first.module_index].functions[first.index].declaration).span
            throw CheckError(CheckPhase.Type, span, "cyclic return type inference")
        }
    }
    failed
}

pub copy type QueryStats {
    pub library_import_hits: usize
    pub library_function_hits: usize
    pub function_hits: usize
    pub instance_hits: usize
}

fn set_body_state(mut body_states: List<List<FunctionBodyState>>, owner: usize, index: usize, state: FunctionBodyState): Unit {
    while body_states[owner].len() <= index {
        body_states[owner].push(FunctionBodyState.Deferred)
    }
    body_states[owner][index] = state
}

type FunctionQueryEntry {
    body_hash: u64
    eligible: bool
    callees: List<(usize, usize)>
}

type InstanceQueryEntry {
    callees: List<(usize, usize)>
    spec_callees: List<(usize, bool, usize, List<(usize, usize, usize)>)>
}

pub type QuerySnapshot {
    decl_fingerprint: u64
    library_digests: Map<List<u8>, u64>
    functions: Map<(usize, usize), FunctionQueryEntry>
    instances: Map<(usize, bool, usize, List<(usize, usize, usize)>), InstanceQueryEntry>
}

extend QuerySnapshot {
    pub fn function_keys(): List<(usize, usize)> {
        var out = List<(usize, usize)>()
        for k in self.functions.keys() {
            out.push((k.0 + 0usize, k.1 + 0usize))
        }
        out
    }

    pub fn instance_keys(): List<(usize, bool, usize, List<(usize, usize, usize)>)> {
        var out = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
        for k in self.instances.keys() {
            out.push(clone_spec_key(k))
        }
        out
    }

    pub mut fn remove_function(module_index: usize, fn_index: usize): Unit {
        let _ = self.functions.remove((module_index + 0usize, fn_index + 0usize))
    }

    pub mut fn remove_instance(read key: (usize, bool, usize, List<(usize, usize, usize)>)): Unit {
        let _ = self.instances.remove(key)
    }
}

pub type QueryCache {
    snapshot: QuerySnapshot?
}

extend QueryCache {
    pub static fn new(): QueryCache {
        QueryCache(none)
    }

    pub mut fn commit(take next: QuerySnapshot): Unit {
        self.snapshot = present(take next)
    }
}

fn qhash_u64(seed: u64, value: u64): u64 {
    var hash = seed
    var remaining = value
    for _ in 0usize..8usize {
        hash = (hash ^ (remaining & 255u64)).wrapping_mul(1099511628211u64)
        remaining = remaining >> 8u64
    }
    hash
}

fn qhash_bytes(seed: u64, read bytes: [u8]): u64 {
    var hash = seed
    for b in bytes {
        hash = (hash ^ (b as u64)).wrapping_mul(1099511628211u64)
    }
    hash
}

fn clone_spec_key(read key: (usize, bool, usize, List<(usize, usize, usize)>)): (usize, bool, usize, List<(usize, usize, usize)>) {
    (key.0, key.1, key.2, key.3.as_slice().to_vec())
}

fn clone_fn_entry(read entry: FunctionQueryEntry): FunctionQueryEntry {
    FunctionQueryEntry(entry.body_hash, entry.eligible, entry.callees.as_slice().to_vec())
}

fn clone_inst_entry(read entry: InstanceQueryEntry): InstanceQueryEntry {
    var specs = with_capacity<(usize, bool, usize, List<(usize, usize, usize)>)>(entry.spec_callees.len())
    for item in entry.spec_callees.as_slice() {
        specs.push(clone_spec_key(item))
    }
    InstanceQueryEntry(entry.callees.as_slice().to_vec(), take specs)
}

fn is_const_fn_decl(read bytes: [u8], read parsed: Parsed, decl_id: NodeId): bool {
    let decl = node(parsed, decl_id)
    let count = decl.children.end - decl.children.begin
    var offset = 0u32
    while offset < count {
        let part = node(parsed, child(parsed, decl, offset))
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) {
            offset += 1u32
            continue
        }
        if part.kind.is(NodeKind.Modifier) {
            if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { return true }
            offset += 1u32
            continue
        }
        break
    }
    false
}

fn has_global_asm_items(read sources: List<SourceModule>): bool {
    for si in 0usize..sources.len() {
        let sf = source_file(sources, si)
        let bytes = sf.bytes.as_slice()
        for item in sources[si].items.as_slice() {
            let n = node(sf.syntax, item.id)
            if n.kind.is(NodeKind.Assembly) { return true }
            if n.kind.is(NodeKind.MacroInvocation) {
                let text = read bytes[n.span.begin as usize..n.span.end as usize]
                if text.len() >= 10usize {
                    var pos = 0usize
                    while pos + 10usize <= text.len() {
                        if read text[pos..pos + 10usize] == b"global_asm" { return true }
                        pos += 1usize
                    }
                }
            }
        }
    }
    false
}

fn append_excluded_span(mut map: Map<usize, List<(usize, usize)>>, key: usize, span: (usize, usize)): Unit {
    let s0 = span.0
    let s1 = span.1
    let present(list) = map.get_mut(key + 0usize) else {
        var list = List<(usize, usize)>()
        list.push((s0 + 0usize, s1 + 0usize))
        let _ = map.insert(key + 0usize, take list)
        return
    }
    list.push((s0 + 0usize, s1 + 0usize))
}

fn append_reverse_dep(mut map: Map<(usize, usize), List<(usize, usize)>>, key: (usize, usize), caller: (usize, usize)): Unit {
    let k0 = key.0
    let k1 = key.1
    let c0 = caller.0
    let c1 = caller.1
    let present(list) = map.get_mut((k0 + 0usize, k1 + 0usize)) else {
        var list = List<(usize, usize)>()
        list.push((c0 + 0usize, c1 + 0usize))
        let _ = map.insert((k0 + 0usize, k1 + 0usize), take list)
        return
    }
    list.push((c0 + 0usize, c1 + 0usize))
}

fn append_spec_rev_dep(mut map: Map<(usize, bool, usize, List<(usize, usize, usize)>), List<(usize, bool, usize, List<(usize, usize, usize)>)>>,
    read key: (usize, bool, usize, List<(usize, usize, usize)>),
    take caller: (usize, bool, usize, List<(usize, usize, usize)>)): Unit {
    let present(list) = map.get_mut(key) else {
        var list = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
        list.push(take caller)
        let _ = map.insert(clone_spec_key(key), take list)
        return
    }
    list.push(take caller)
}

fn span_less(a: (usize, usize), b: (usize, usize)): bool {
    a.0 < b.0 || (a.0 == b.0 && a.1 < b.1)
}

fn sift_down_spans(mut spans: List<(usize, usize)>, start: usize, end: usize): Unit {
    var root = start
    while root * 2usize + 1usize < end {
        let left = root * 2usize + 1usize
        var swap_idx = root
        if span_less(spans[swap_idx], spans[left]) {
            swap_idx = left
        }
        let right = left + 1usize
        if right < end && span_less(spans[swap_idx], spans[right]) {
            swap_idx = right
        }
        if swap_idx == root { return }
        let tmp = spans[root]
        spans[root] = spans[swap_idx]
        spans[swap_idx] = tmp
        root = swap_idx
    }
}

fn sort_spans_heapsort(mut spans: List<(usize, usize)>): Unit {
    let n = spans.len()
    if n < 2usize { return }
    var start = n / 2usize
    while start > 0usize {
        start -= 1usize
        sift_down_spans(mut spans, start, n)
    }
    var end = n
    while end > 1usize {
        end -= 1usize
        let tmp = spans[0usize]
        spans[0usize] = spans[end]
        spans[end] = tmp
        sift_down_spans(mut spans, 0usize, end)
    }
}

fn compute_library_digests(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Map<List<u8>, u64> {
    var file_hashes = Map<usize, u64>()
    var digests = Map<List<u8>, u64>()
    for lib_name in libraries.keys() {
        let present(root_ref) = libraries.get(lib_name) else { continue }
        let root_idx = *root_ref
        if root_idx >= sources.len() { continue }
        let pkg = sources[root_idx].package_index
        var h = 14695981039346656037u64
        h = qhash_bytes(h, lib_name.as_slice())
        h = qhash_u64(h, root_idx as u64)
        h = qhash_u64(h, pkg as u64)
        if pkg < mounts.len() {
            let m = read mounts[pkg]
            var m_acc = 0u64
            for mk in m.keys() {
                if let present(mv) = m.get(mk) {
                    let eh = qhash_u64(qhash_bytes(14695981039346656037u64, mk.as_slice()), (*mv) as u64)
                    m_acc = m_acc ^ eh
                }
            }
            h = qhash_u64(h, m.len() as u64)
            h = qhash_u64(h, m_acc)
        }
        for si in 0usize..sources.len() {
            if sources[si].package_index != pkg { continue }
            let fidx = sources[si].file
            let fh = if let present(existing) = file_hashes.get(fidx + 0usize) {
                *existing
            } else {
                let computed = qhash_bytes(14695981039346656037u64, source_file(sources, si).bytes.as_slice())
                let _ = file_hashes.insert(fidx + 0usize, computed + 0u64)
                computed + 0u64
            }
            h = qhash_u64(h, si as u64)
            h = qhash_u64(h, (fidx + 0usize) as u64)
            h = qhash_u64(h, fh)
            let parent_idx = if let present(pv) = sources[si].parent { pv } else { 0usize }
            h = qhash_u64(h, parent_idx as u64)
            h = qhash_u64(h, sources[si].items.len() as u64)
        }
        let _ = digests.insert(lib_name.as_slice().to_vec(), h)
    }
    digests
}

fn compute_decl_fingerprint(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>, read library_packages: Set<usize>,
    read declarations: List<Declarations>, read cur_lib_digests: Map<List<u8>, u64>,
    read eligible_concrete: Set<(usize, usize)>, config_fingerprint: u64): u64 {
    var h = 14695981039346656037u64
    h = qhash_u64(h, config_fingerprint)
    h = qhash_u64(h, if executable { 1u64 } else { 0u64 })
    h = qhash_u64(h, sources.len() as u64)
    var lib_acc = 0u64
    for lk in cur_lib_digests.keys() {
        if let present(lh) = cur_lib_digests.get(lk) {
            let eh = qhash_u64(qhash_bytes(14695981039346656037u64, lk.as_slice()), *lh)
            lib_acc = lib_acc ^ eh
        }
    }
    h = qhash_u64(h, cur_lib_digests.len() as u64)
    h = qhash_u64(h, lib_acc)
    h = qhash_u64(h, mounts.len() as u64)
    for mi in 0usize..mounts.len() {
        let m = read mounts[mi]
        var m_acc = 0u64
        for mk in m.keys() {
            if let present(mv) = m.get(mk) {
                let eh = qhash_u64(qhash_bytes(14695981039346656037u64, mk.as_slice()), (*mv) as u64)
                m_acc = m_acc ^ eh
            }
        }
        h = qhash_u64(h, m.len() as u64)
        h = qhash_u64(h, m_acc)
    }
    // Collect eligible non-library function body spans per physical file so edits inside eligible
    // function bodies do not perturb the declaration-context fingerprint, while every byte outside
    // those bodies (declarations, signatures, types, imports, constants, generic templates, etc.)
    // is hashed verbatim.
    var excluded_by_file = Map<usize, List<(usize, usize)>>()
    for owner in 0usize..sources.len() {
        let is_lib = library_packages.contains(sources[owner].package_index)
        let sf = source_file(sources, owner)
        h = qhash_u64(h, sources[owner].package_index as u64)
        h = qhash_u64(h, sources[owner].file as u64)
        let owner_parent = if let present(pv) = sources[owner].parent { pv } else { 0usize }
        h = qhash_u64(h, owner_parent as u64)
        h = qhash_u64(h, sources[owner].items.len() as u64)
        h = qhash_u64(h, declarations[owner].products.len() as u64)
        h = qhash_u64(h, declarations[owner].enumerations.len() as u64)
        h = qhash_u64(h, declarations[owner].functions.len() as u64)
        h = qhash_u64(h, declarations[owner].async_functions.len() as u64)
        for fi in 0usize..declarations[owner].functions.len() {
            let f = read declarations[owner].functions[fi]
            h = qhash_u64(h, f.parameters.len() as u64)
            for pty in f.parameters.as_slice() {
                h = qhash_u64(h, pty.id().index as u64)
            }
            h = qhash_u64(h, f.result.id().index as u64)
            if let present(ety) = f.error {
                h = qhash_u64(h, 1u64)
                h = qhash_u64(h, ety.id().index as u64)
            } else {
                h = qhash_u64(h, 0u64)
            }
            h = qhash_u64(h, if f.unsafe_call { 1u64 } else { 0u64 })
            h = qhash_u64(h, if f.is_c_import() { 1u64 } else { 0u64 })
            if !is_lib && eligible_concrete.contains((owner, fi)) {
                let bspan = node(sf.syntax, f.body).span
                let b = bspan.begin as usize
                let e = bspan.end as usize
                if b < e && e <= sf.bytes.len() {
                    let fidx = sources[owner].file
                    append_excluded_span(mut excluded_by_file, fidx + 0usize, (b, e))
                }
            }
        }
    }
    var hashed_files = Set<usize>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        let fidx = sources[owner].file
        if !hashed_files.insert(fidx + 0usize) { continue }
        let bytes = source_file(sources, owner).bytes.as_slice()
        h = qhash_u64(h, (fidx + 0usize) as u64)
        var spans = if let present(list) = excluded_by_file.get(fidx + 0usize) { list.as_slice().to_vec() } else { List<(usize, usize)>() }
        sort_spans_heapsort(mut spans)
        var cursor = 0usize
        for sp in spans.as_slice() {
            let b = sp.0
            let e = sp.1
            if b >= cursor && e <= bytes.len() {
                h = qhash_bytes(h, read bytes[cursor..b])
                h = qhash_u64(h, 254u64)
                cursor = e
            }
        }
        if cursor <= bytes.len() {
            h = qhash_bytes(h, read bytes[cursor..bytes.len()])
        }
        h = qhash_u64(h, 255u64)
    }
    h
}

pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    var detail = alloc.string.from_text("")
    try check_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn check_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    let empty_queries = QueryCache.new()
    var reported = List<ReportedError>()
    let (modules, _, _, _, _) = try check_modules_impl(sources, mounts, executable, mut detail, libraries, false, 0u64, empty_queries,
        false, mut reported)
    take modules
}

// Checks as check_modules_with_detail does, going on past an error in one function body or constant
// to report the others. When only one error stopped checking it is thrown as before, its detail in
// `detail`. When errors were recorded, several_errors() is thrown and every error, each with its own
// detail, is left in `extra` in the order found.
pub fn check_modules_reporting(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, mut extra: List<ReportedError>,
    read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    let empty_queries = QueryCache.new()
    var reported = List<ReportedError>()
    let (modules, _, _, _, _) = match take capture check_modules_impl(sources, mounts, executable, mut detail, libraries, false, 0u64,
        empty_queries, true, mut reported) {
        success(result) => take result,
        failure(error) => {
            if reported.is_empty() { throw error }
            // A failure after recorded errors is reported after them unless it repeats one.
            if !is_several_errors(error) { record_error(mut reported, error, mut detail) }
            let span = reported[0usize].error.span
            move_reported(mut reported, mut extra)
            throw several_errors(span)
        }
    }
    take modules
}

pub fn check_modules_with_queries(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize>,
    config_fingerprint: u64, read queries: QueryCache): (List<CheckedModule>, QuerySnapshot, QueryStats, Set<(usize, usize)>, Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>) throws CheckError {
    var reported = List<ReportedError>()
    let (modules, snapshot_opt, stats, reused_fns, spec_keys_by_fn) = try check_modules_impl(sources, mounts, executable, mut detail, libraries,
        true, config_fingerprint, queries, false, mut reported)
    (take modules, snapshot_opt.or_panic(), stats, take reused_fns, take spec_keys_by_fn)
}

// With `recover` false every error is thrown at once, as it is found, and nothing is recorded. With
// `recover` true an error in one function body or constant is recorded in `reported` with its detail
// and the other items are still checked; checking stops before constant evaluation (and again after
// it) when errors were recorded, throwing several_errors().
fn check_modules_impl(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: String, read libraries: Map<List<u8>, usize>,
    record_queries: bool, config_fingerprint: u64, read queries: QueryCache,
    recover: bool, mut reported: List<ReportedError>): (List<CheckedModule>, QuerySnapshot?, QueryStats, Set<(usize, usize)>, Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>) throws CheckError {
    if sources.is_empty() { throw unsupported(Span(0, 0, 0)) }
    var clock = std.time.now()
    var registry = TypeRegistry.new(sources.len())
    let (scopes, raw_constant_items) = try collect_scopes(mut registry.store, sources, mounts, libraries, false)
    phase_time("scopes", mut clock)
    var declarations = take scopes
    var constant_items = take raw_constant_items
    // Erased shapes first: owner applications over `any I` (`heap any I`) carry their shape.
    collect_erased_types(sources, mut declarations, mounts, libraries)
    declare_nominals(sources, declarations, mut registry)
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    registry.store.intern_native_views()
    var applications = try collect_product_applications(sources, mut declarations, mounts, libraries, constant_items, mut registry)
    link_all(sources, declarations, libraries, mut registry)
    try define_nominals(sources, declarations, mounts, libraries, mut registry)
    try annotate_modules(sources, declarations, mounts, libraries, mut registry)
    // Interface arguments of each implementation against the interface's declared parameters; each
    // implementation's error is its own, so the others are still checked.
    for owner in 0usize..declarations.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_mounts = read mounts[sources[owner].package_index]
        for implementation_index in 0usize..declarations[owner].nominal_implementations.len() {
            let extension = declarations[owner].nominal_implementations[implementation_index]
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if offset + 1u32 >= item.children.end - item.children.begin { continue }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            match capture check_interface_arguments(sources, declarations, package_mounts, libraries, mut registry,
                owner, contract, item.span) {
                success(_) => {},
                failure(error) => {
                    if !recover { throw error }
                    record_error(mut reported, error, mut detail)
                }
            }
        }
    }
    // Interface bounds of the generic types a generic alias applies, for every argument it admits.
    for owner in 0usize..declarations.len() {
        for alias_index in 0usize..declarations[owner].aliases.len() {
            match capture check_generic_alias_bounds(sources, declarations, mounts, libraries, AliasId(owner, alias_index)) {
                success(_) => {},
                failure(error) => {
                    if !recover { throw error }
                    record_error(mut reported, error, mut detail)
                }
            }
        }
    }
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    registry.store.intern_native_views()
    collect_callable_types(mut registry.store, sources, mut declarations, mounts, libraries)
    for owner in 0usize..declarations.len() {
        declarations[owner].typed_annotations = core.mem.replace(mut registry.annotations[owner], Map<u32, TypeId>())
    }
    record_callable_annotations(mut registry.store, sources, mut declarations)
    var product_states = try layout_products(sources, mut declarations, mounts, libraries, mut registry.store)
    phase_time("types and layouts", mut clock)
    try resolve_signatures(mut registry.store, sources, mut declarations, mut constant_items, mut product_states, mounts, libraries)
    registry.store.intern_native_views()
    phase_time("signatures", mut clock)
    match capture resolve_defaults(mut registry.store, sources, mut declarations, product_states) {
        success(_) => {},
        failure(error) => { throw error }
    }
    match capture check_foreign_symbols(sources, declarations) {
        success(_) => {},
        failure(error) => { throw error }
    }
    var library_packages = Set<usize>()
    var lib_roots = libraries.values()
    while let present(root) = lib_roots.next() {
        let pkg = sources[*root].package_index
        if pkg != sources[0usize].package_index { let _ = library_packages.insert(pkg) }
    }
    let uninferred = try infer_results(sources, mut declarations, mut product_states, constant_items, mounts, libraries, mut applications, library_packages, mut registry)
    try infer_async_results(sources, mut declarations, mut product_states, constant_items, mounts, libraries, mut applications, library_packages, mut registry)
    fill_erased_shapes(sources, mut declarations)
    // Filling adds the parent shapes an upcast passes through; each needs its native type too.
    for shape in 0usize..declarations[0usize].erased_shapes.len() {
        let _ = registry.store.register_native_erased(shape)
    }
    try check_opaque_results(registry.store, sources, declarations, mounts, libraries)
    var pending = vec_deque.new<DefinitionWork>()
    for owner in 0usize..sources.len() {
        if library_packages.contains(sources[owner].package_index) { continue }
        let count = declarations[owner].function_headers.len()
        for index in 0usize..count {
            loop {
                let demand = {
                    let scope = read declarations[owner]
                    let header = read scope.function_headers[index]
                    if let present(signature) = header.generics.as_view() {
                        let arguments = List<GenericArgument>()
                        let context = Context(source_file(sources, owner), read sources, FunctionId(owner, index), read declarations,
                            read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                            arguments.as_slice(), read applications.tuples, read registry)
                        try check_generic_body(context, header, signature, scope.parameters[index])
                    } else { none }
                }
                match take demand {
                    none => { break },
                    present(ProductDemand.UnaryDefault(origin, argument, span)) => {
                        try materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, present(argument), span, owner)
                        link_all(sources, declarations, libraries, mut registry)
                        if dependent_product_instance(declarations, origin, argument).is_none() { throw unsupported(span) }
                    },
                    present(ProductDemand.MultiGeneric(scope, origin, args, span)) => {
                        try materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span)
                        link_all(sources, declarations, libraries, mut registry)
                        if !declarations[scope].product_applications.contains_key(span.begin) { throw unsupported(span) }
                    },
                    present(ProductDemand.MultiGenericEnum(scope, origin, args, span)) => {
                        try materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.UnaryEnumDefault(origin, argument, span)) => {
                        try materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, argument, span)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.GenericMethod(product, name, span)) => {
                        try materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, name, false, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (0u8, product.index, name.as_slice().to_vec())
                        if !declarations[product.module_index].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericEnumMethod(target, name, span)) => {
                        try materialize_generic_enum_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, target, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (1u8, target.index, name.as_slice().to_vec())
                        if !declarations[target.module_index].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericSliceMethod(element, name, span)) => {
                        try materialize_generic_slice_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, element, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (4u8, element.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericOptionalMethod(payload, name, span)) => {
                        try materialize_generic_optional_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, payload, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (5u8, payload.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericOutcomeMethod(outcome, name, span)) => {
                        try materialize_generic_outcome_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, outcome, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (6u8, outcome.index as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericScalarMethod(scalar, name, span)) => {
                        try materialize_generic_scalar_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, scalar, name, span)
                        link_all(sources, declarations, libraries, mut registry)
                        let key = (2u8, scalar as usize, name.as_slice().to_vec())
                        if !declarations[0usize].inherent_methods.contains_key(key) { throw unsupported(span) }
                    },
                    present(ProductDemand.GenericApplyProduct(scope, callee_id, span)) => {
                        let empty_env = Map<List<u8>, TypeIdentity>()
                        try materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, callee_id, span, empty_env)
                        link_all(sources, declarations, libraries, mut registry)
                        if !declarations[scope].product_applications.contains_key(span.begin) &&
                            !declarations[scope].enum_applications.contains_key(span.begin) { throw unsupported(span) }
                    },
                    present(ProductDemand.ArrayType(array, _)) => {
                        let _ = registry.store.array_data(array)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.StoredArray(element, count, _)) => {
                        let length = registry.store.constant(TypeId.usize(), count as i64)
                        let _ = registry.store.array_type(element, length)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(ProductDemand.OutcomeType(outcome, _)) => {
                        let _ = registry.store.outcome_data(outcome)
                        link_all(sources, declarations, libraries, mut registry)
                    },
                    present(_) => { panic("invalid generic body product demand") }
                }
            }
        }
    }
    try check_generic_extension_region_constraints(sources, declarations, mounts, libraries, library_packages)
    try check_generic_product_and_extension_methods(sources, declarations, mounts, libraries)
    if executable, let present(main) = declarations[0].names.get(b"main".to_vec()),
        let present(index) = declarations[0].definition_ids[*main],
        uninferred.contains((0usize, index)) {
        // A body that could not be inferred is checked against i32, so its own error is the one
        // reported, as the seed reports it, rather than the entry signature.
        declarations[0].functions[index].result = DataType.from_scalar(Scalar.I32)
    }
    let no_type_arguments = List<GenericArgument>()
    var initializers = with_capacity<BodyFacts>(constant_items.len())
    var deferred_helpers = List<(usize, usize, DataType, NodeId, usize)>()
    for cidx in 0usize..constant_items.len() {
        let constant = constant_items[cidx]
        if let ConstantType.StaticProduct(ann_id, _) | ConstantType.Deferred(ann_id) = constant.ty, !constant.elements.is_present() {
            let is_static_product = if let ConstantType.StaticProduct(_, _) = constant.ty { true } else { false }
            let owner = constant.module_index
            let annotation = node(source_file(sources, owner).syntax, ann_id)
            let sig_res = capture signature_type(registry.store, sources, declarations, product_states,
                mounts[sources[owner].package_index], libraries, owner, annotation, true, true, false, true)
            let dt_opt: DataType? = match sig_res {
                success(dt) => present(dt),
                failure(err) => {
                    if !is_static_product { throw err }
                    none
                }
            }
            if let present(dt) = dt_opt {
                let expected_vt = ValueType.from_data(registry.store, dt)
                var req_const = true
                var resolved_helper = false
                var attempts = 0usize
                while attempts < 64usize {
                    attempts += 1usize
                    let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                        read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                        no_type_arguments.as_slice(), read applications.tuples, read registry)
                    match take capture check_body_with_detail(context, constant.initializer, expected_vt, req_const, false, false, mut detail) {
                        success(definition) => {
                            match take definition {
                                CheckedDefinition.Body(facts, locals, _) => {
                                    var facts = take facts
                                    facts.resolve_pending(mut registry.store)
                                    deferred_helpers.push((cidx, owner, dt, constant.initializer, locals))
                                    initializers.push(take facts)
                                    resolved_helper = true
                                    break
                                },
                                CheckedDefinition.Product(request) => {
                                    let mat = match take request {
                                        ProductDemand.Binary(req) =>
                                            capture materialize_binary_product(sources, mut declarations, mut product_states, mounts, libraries, mut registry, mut applications, req),
                                        ProductDemand.RefCell(core, payload, span) =>
                                            capture materialize_ref_cell(sources, mut declarations, mut product_states, mounts, libraries, mut registry, core, payload, span),
                                        ProductDemand.Tuple(t_owner, t_ann, components) =>
                                            capture materialize_tuple(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, t_owner, t_ann, components.as_slice()),
                                        ProductDemand.TupleExpr(t_owner, tuple_id, components, span) =>
                                            capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, t_owner, tuple_id, components.as_slice(), span),
                                        ProductDemand.GenericApplyProduct(scope, callee_id, span) =>
                                            capture materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, callee_id, span, Map<List<u8>, TypeIdentity>()),
                                        ProductDemand.DefaultProduct(scope, origin, span) =>
                                            capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, none, span, scope),
                                        ProductDemand.UnaryDefault(origin, argument, span) =>
                                            capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, present(argument), span, owner),
                                        ProductDemand.MultiGeneric(scope, origin, args, span) =>
                                            capture materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, origin, take args, span),
                                        ProductDemand.MultiGenericEnum(scope, origin, args, span) =>
                                            capture materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, scope, origin, take args, span),
                                        ProductDemand.UnaryEnumDefault(origin, argument, span) =>
                                            capture materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                                                mut registry, mut applications, origin, argument, span),
                                        ProductDemand.EscapingClosure(_, _, _, _, _, _, _, _, span) =>
                                            throw CheckError(CheckPhase.Constant, span, "closure is not allowed in deferred constant initializer"),
                                        ProductDemand.GenericMethod(_, _, span) | ProductDemand.GenericEnumMethod(_, _, span) | ProductDemand.GenericSliceMethod(_, _, span) | ProductDemand.GenericScalarMethod(_, _, span) | ProductDemand.GenericOptionalMethod(_, _, span) | ProductDemand.GenericOutcomeMethod(_, _, span) | ProductDemand.GenericConstructor(_, span) | ProductDemand.RegionalWitness(_, _, span) | ProductDemand.ArrayType(_, span) | ProductDemand.StoredArray(_, _, span) | ProductDemand.OutcomeType(_, span) =>
                                            throw CheckError(CheckPhase.Constant, span, "unresolved demand in deferred constant initializer")
                                    }
                                    if let failure(err) = mat { throw err }
                                    link_all(sources, declarations, libraries, mut registry)
                                    continue
                                },
                                CheckedDefinition.Closure(request) => {
                                    throw CheckError(CheckPhase.Constant, node(source_file(sources, owner).syntax, request.expression).span,
                                        "closure is not allowed in deferred constant initializer")
                                }
                            }
                        },
                        failure(error) => {
                            if let CheckPhase.Type = error.phase {
                                throw error
                            }
                            if is_static_product && req_const {
                                detail = alloc.string.from_text("")
                                req_const = false
                                continue
                            }
                            throw error
                        }
                    }
                }
                if resolved_helper { continue }
                throw CheckError(CheckPhase.Constant, annotation.span, "deferred constant initializer did not converge")
            }
            initializers.push(BodyFacts.empty())
            continue
        }
        if constant.elements.is_present() || (if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) = constant.ty { true } else { false }) {
            initializers.push(BodyFacts.empty())
            continue
        }
        let owner = constant.module_index
        if let ConstantType.StaticText(id) = constant.ty {
            let annotation = node(source_file(sources, owner).syntax, id)
            let ty = try signature_type(registry.store, sources, declarations, product_states, mounts[sources[owner].package_index],
                libraries, owner, annotation, true, true)
            if !ty.is(registry.store.text_data(SliceBacking.Static)) { throw unsupported(annotation.span) }
        }
        let definition = {
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let checked = capture check_body_with_detail(context, constant.initializer, constant.ty.value_type(), true, false, false, mut detail)
            match take checked {
                success(definition) => take definition,
                failure(error) => {
                    // A literal of another type is not a validated initializer shape either.
                    let initializer = node(source_file(sources, owner).syntax, constant.initializer)
                    let mistyped_literal = (if let CheckPhase.Type = error.phase { true } else { false }) &&
                        error.span.begin == initializer.span.begin && error.span.end == initializer.span.end &&
                        (initializer.kind.is(NodeKind.Boolean) || initializer.kind.is(NodeKind.Integer) ||
                         initializer.kind.is(NodeKind.Floating) || initializer.kind.is(NodeKind.Character) ||
                         initializer.kind.is(NodeKind.Byte) || initializer.kind.is(NodeKind.Text))
                    if (if let CheckPhase.Feature = error.phase { error.message == "unsupported expression in native required constant" } else { false }) ||
                        (if let CheckPhase.Constant = error.phase { error.message == "non-const function cannot be called in a constant expression" } else { false }) ||
                        mistyped_literal {
                        detail = alloc.string.from_text("")
                        if !recover {
                            if constant.is_static {
                                throw CheckError(CheckPhase.Constant, error.span, "static initializer requires a validated constant expression")
                            }
                            throw CheckError(CheckPhase.Constant, error.span, "constant initializer requires a validated constant expression")
                        }
                        let shown = if constant.is_static {
                            CheckError(CheckPhase.Constant, error.span, "static initializer requires a validated constant expression")
                        } else {
                            CheckError(CheckPhase.Constant, error.span, "constant initializer requires a validated constant expression")
                        }
                        record_error(mut reported, shown, mut detail)
                    } else {
                        if !recover { throw error }
                        record_error(mut reported, error, mut detail)
                    }
                    // The error is this constant's own: the remaining items are still checked.
                    initializers.push(BodyFacts.empty())
                    continue
                }
            }
        }
        let CheckedDefinition.Body(facts, _, _) = take definition else {
            throw unsupported(node(source_file(sources, owner).syntax, constant.initializer).span)
        }
        var facts = take facts
        facts.resolve_pending(mut registry.store)
        initializers.push(take facts)
    }
    var enqueued = Set<(usize, usize)>()
    var instances = Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>()
    var bodies = with_capacity<List<BodyFacts>>(sources.len())
    var body_states = with_capacity<List<FunctionBodyState>>(sources.len())
    var counts = with_capacity<List<usize>>(sources.len())
    for owner in 0usize..sources.len() {
        let count = declarations[owner].functions.len()
        let is_lib = library_packages.contains(sources[owner].package_index)
        var owner_bodies = with_capacity<BodyFacts>(count)
        var owner_states = with_capacity<FunctionBodyState>(count)
        var owner_counts = with_capacity<usize>(count)
        for index in 0usize..count {
            owner_bodies.push(BodyFacts.empty())
            let is_decl_only = declarations[owner].functions[index].is_c_import() || (if let present(kind) = declarations[owner].async_functions.get(index) {
                match kind { AsyncKind.Constructor(_, _) => true, _ => false }
            } else { false })
            owner_states.push(if is_decl_only { FunctionBodyState.DeclarationOnly } else { FunctionBodyState.Deferred })
            owner_counts.push(0usize)
            if !is_lib {
                let fn_decl = node(source_file(sources, owner).syntax, declarations[owner].functions[index].declaration)
                let fn_bytes = source_file(sources, owner).bytes.as_slice()
                var is_test_fn = false
                for ai in fn_decl.children.begin..fn_decl.children.end {
                    let ch = node(source_file(sources, owner).syntax, source_file(sources, owner).syntax.children[ai as usize])
                    if !ch.kind.is(NodeKind.Attribute) { break }
                    let attr_id = node(source_file(sources, owner).syntax, child(source_file(sources, owner).syntax, ch, 0u32))
                    let asp = read fn_bytes[attr_id.span.begin as usize..attr_id.span.end as usize]
                    if asp == b"test" || asp == b"bench" { is_test_fn = true; break }
                }
                if !is_test_fn {
                    let _ = enqueued.insert((owner, index))
                    pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
                }
            }
        }
        bodies.push(take owner_bodies)
        body_states.push(take owner_states)
        counts.push(take owner_counts)
    }
    // Functions named only by a static or constant initializer (a function-pointer table such as core's
    // no-op waker vtable) are never demanded by a checked body, so lazy library checking would leave them
    // bodiless and the IR verifier rejects their addresses. Demand them here.
    for init_facts in initializers.as_slice() {
        for entry in init_facts.expressions.as_slice() {
            if let present(expr) = entry {
                let ref_fn = match expr.binding {
                    present(Binding.Function(t) | Binding.EnumComparison(t)) => present(t),
                    present(Binding.ValueReceiverCall(t)) => present(t),
                    present(Binding.ThrowingCall(t, _, _)) => present(t),
                    present(Binding.CaptureCall(t, _, _)) => present(t),
                    present(Binding.FunctionAddress(t)) => present(t),
                    _ => none
                }
                if let present(t) = ref_fn {
                    if t.module_index < body_states.len() && t.index < body_states[t.module_index].len() &&
                        enqueued.insert((t.module_index, t.index)) {
                        pending.push_back(DefinitionWork(t, List<GenericArgument>()))
                    }
                }
            }
        }
    }
    if record_queries {
        var declared_product_counts = with_capacity<usize>(sources.len())
        var declared_enum_counts = with_capacity<usize>(sources.len())
        for owner in 0usize..sources.len() {
            declared_product_counts.push(declarations[owner].products.len())
            declared_enum_counts.push(declarations[owner].enumerations.len())
        }
        registry.store.seal_declared_nominals(declared_product_counts.as_slice(), declared_enum_counts.as_slice())
    }
    phase_time("defaults and setup", mut clock)
    var query_stats = QueryStats(0usize, 0usize, 0usize, 0usize)
    var cur_lib_digests = Map<List<u8>, u64>()
    var eligible_concrete = Set<(usize, usize)>()
    var cur_body_hashes = Map<(usize, usize), u64>()
    var decl_fingerprint = 0u64
    var can_reuse = false
    var reusable_lib_pkgs = Set<usize>()
    var reused_lib_pkgs = Set<usize>()
    var dirty_fns = Set<(usize, usize)>()
    var reusable_instances = Set<(usize, bool, usize, List<(usize, usize, usize)>)>()
    var reused_spec_keys = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
    var new_instance_keys = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    var all_instance_keys = Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>()
    var reused_fns = Set<(usize, usize)>()
    var had_side_effects = Set<(usize, usize)>()
    var next_functions = Map<(usize, usize), FunctionQueryEntry>()
    var next_instances = Map<(usize, bool, usize, List<(usize, usize, usize)>), InstanceQueryEntry>()
    if record_queries {
        let has_global_asm = has_global_asm_items(sources)
        var destructor_set = Set<(usize, usize)>()
        for m in 0usize..declarations.len() {
            for p in 0usize..declarations[m].products.len() {
                if let present(dtor) = declarations[m].products[p].destructor_function {
                    let _ = destructor_set.insert((dtor.module_index, dtor.index))
                }
            }
        }
        for owner in 0usize..sources.len() {
            let sf = source_file(sources, owner)
            let bytes = sf.bytes.as_slice()
            for fi in 0usize..declarations[owner].functions.len() {
                let f = read declarations[owner].functions[fi]
                let bspan = node(sf.syntax, f.body).span
                let b = bspan.begin as usize
                let e = bspan.end as usize
                let bhash = if b <= e && e <= bytes.len() {
                    qhash_bytes(14695981039346656037u64, read bytes[b..e])
                } else { 0u64 }
                let _ = cur_body_hashes.insert((owner, fi), bhash)
                let po = declarations[owner].parameter_owners[fi]
                let has_generics = po < declarations[owner].function_headers.len() &&
                    declarations[owner].function_headers[po].generics.is_present()
                let is_ctor = node(sf.syntax, f.declaration).kind.is(NodeKind.Constructor)
                let is_eligible = !has_global_asm && !f.is_c_import() &&
                    !declarations[owner].async_functions.contains_key(fi) &&
                    !is_ctor && !destructor_set.contains((owner, fi)) &&
                    f.defaults.is_none() && !has_generics &&
                    !is_const_fn_decl(bytes, sf.syntax, f.declaration) &&
                    b < e && e <= bytes.len()
                if is_eligible {
                    let _ = eligible_concrete.insert((owner, fi))
                }
            }
        }
        cur_lib_digests = compute_library_digests(sources, mounts, libraries)
        decl_fingerprint = compute_decl_fingerprint(sources, mounts, executable, libraries,
            library_packages, declarations, cur_lib_digests, eligible_concrete, config_fingerprint)
        if let present(prev) = queries.snapshot.as_view(), !has_global_asm && prev.decl_fingerprint == decl_fingerprint {
            can_reuse = true
            for lk in cur_lib_digests.keys() {
                if let present(cur_h) = cur_lib_digests.get(lk),
                    let present(prev_h) = prev.library_digests.get(lk),
                    *cur_h == *prev_h {
                    if let present(root_ref) = libraries.get(lk), *root_ref < sources.len() {
                        let _ = reusable_lib_pkgs.insert(sources[*root_ref].package_index)
                    }
                }
            }
            var bfs = List<(usize, usize)>()
            for fn_key_ref in cur_body_hashes.keys() {
                let k0 = fn_key_ref.0
                let k1 = fn_key_ref.1
                let cur_h = *cur_body_hashes.get((k0 + 0usize, k1 + 0usize)).or_panic()
                let is_clean = if let present(pe) = prev.functions.get((k0 + 0usize, k1 + 0usize)) {
                    pe.eligible && pe.body_hash == cur_h && eligible_concrete.contains((k0 + 0usize, k1 + 0usize))
                } else { false }
                if !is_clean && dirty_fns.insert((k0 + 0usize, k1 + 0usize)) {
                    bfs.push((k0 + 0usize, k1 + 0usize))
                }
            }
            for prev_key_ref in prev.functions.keys() {
                let k0 = prev_key_ref.0
                let k1 = prev_key_ref.1
                if !cur_body_hashes.contains_key((k0 + 0usize, k1 + 0usize)) && dirty_fns.insert((k0 + 0usize, k1 + 0usize)) {
                    bfs.push((k0 + 0usize, k1 + 0usize))
                }
            }
            // Build reverse dependency graph and transitively invalidate all callers of dirty functions.
            var reverse_deps = Map<(usize, usize), List<(usize, usize)>>()
            for caller_ref in prev.functions.keys() {
                let c0 = caller_ref.0
                let c1 = caller_ref.1
                if let present(pe) = prev.functions.get((c0 + 0usize, c1 + 0usize)) {
                    for callee in pe.callees.as_slice() {
                        append_reverse_dep(mut reverse_deps, (callee.0 + 0usize, callee.1 + 0usize), (c0 + 0usize, c1 + 0usize))
                    }
                }
            }
            var bfs_head = 0usize
            while bfs_head < bfs.len() {
                let d0 = bfs[bfs_head].0
                let d1 = bfs[bfs_head].1
                bfs_head += 1usize
                if let present(callers) = reverse_deps.get((d0 + 0usize, d1 + 0usize)) {
                    for caller in callers.as_slice() {
                        let c0 = caller.0
                        let c1 = caller.1
                        if dirty_fns.insert((c0 + 0usize, c1 + 0usize)) {
                            bfs.push((c0 + 0usize, c1 + 0usize))
                        }
                    }
                }
            }
            // Compute clean reusable specialization instances via O(V + E) reverse-dependency BFS.
            var dirty_specs = Set<(usize, bool, usize, List<(usize, usize, usize)>)>()
            var spec_bfs = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
            var spec_rev_deps = Map<(usize, bool, usize, List<(usize, usize, usize)>), List<(usize, bool, usize, List<(usize, usize, usize)>)>>()
            for sk in prev.instances.keys() {
                if let present(ie) = prev.instances.get(sk) {
                    var is_dirty = false
                    for c in ie.callees.as_slice() {
                        if dirty_fns.contains((c.0, c.1)) { is_dirty = true; break }
                    }
                    for sc in ie.spec_callees.as_slice() {
                        if !prev.instances.contains_key(sc) {
                            is_dirty = true
                        } else {
                            append_spec_rev_dep(mut spec_rev_deps, sc, clone_spec_key(sk))
                        }
                    }
                    if is_dirty && dirty_specs.insert(clone_spec_key(sk)) {
                        spec_bfs.push(clone_spec_key(sk))
                    }
                }
            }
            var sbfs_head = 0usize
            while sbfs_head < spec_bfs.len() {
                let cur_sk = clone_spec_key(spec_bfs[sbfs_head])
                sbfs_head += 1usize
                if let present(parents) = spec_rev_deps.get(cur_sk) {
                    for parent_sk in parents.as_slice() {
                        if dirty_specs.insert(clone_spec_key(parent_sk)) {
                            spec_bfs.push(clone_spec_key(parent_sk))
                        }
                    }
                }
            }
            for sk in prev.instances.keys() {
                if !dirty_specs.contains(sk) {
                    let _ = reusable_instances.insert(clone_spec_key(sk))
                }
            }
        }
    }
    // How many generic specializations deep each instance was first reached: a specialization that
    // grows its own type arguments (`deep(Wrap(value))` inside `deep<T>`) never reaches a fixed point.
    var specialization_depths = Map<(usize, usize), usize>()
    while !pending.is_empty() {
        let work = pending.pop_front().or_panic()
        let id = work.id
        let _ = enqueued.insert((id.module_index, id.index))
        let arguments = take work.arguments
        let owner = id.module_index
        // After an error only the package's own bodies are checked for further errors: library
        // bodies reached from it report nothing of the package's own.
        if !reported.is_empty() && library_packages.contains(sources[owner].package_index) { continue }
        if record_queries && can_reuse && arguments.is_empty() &&
            eligible_concrete.contains((owner, id.index)) && !dirty_fns.contains((owner, id.index)) {
            if let present(prev) = queries.snapshot.as_view(), let present(pe) = prev.functions.get((owner, id.index)) {
                let is_lib_fn = library_packages.contains(sources[owner].package_index)
                if !is_lib_fn || reusable_lib_pkgs.contains(sources[owner].package_index) {
                    let first_reuse = reused_fns.insert((owner + 0usize, id.index + 0usize))
                    set_body_state(mut body_states, owner, id.index, FunctionBodyState.Cached)
                    var lib_walk = List<(usize, usize)>()
                    for callee in pe.callees.as_slice() {
                        let c0 = callee.0
                        let c1 = callee.1
                        if dirty_fns.contains((c0 + 0usize, c1 + 0usize)) && enqueued.insert((c0 + 0usize, c1 + 0usize)) {
                            pending.push_back(DefinitionWork(FunctionId(c0 + 0usize, c1 + 0usize), List<GenericArgument>()))
                        } else if c0 < sources.len() && reusable_lib_pkgs.contains(sources[c0].package_index) &&
                            prev.functions.contains_key((c0 + 0usize, c1 + 0usize)) && reused_fns.insert((c0 + 0usize, c1 + 0usize)) {
                            set_body_state(mut body_states, c0, c1, FunctionBodyState.Cached)
                            query_stats.library_function_hits += 1usize
                            if reused_lib_pkgs.insert(sources[c0].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                            lib_walk.push((c0 + 0usize, c1 + 0usize))
                        }
                    }
                    var lw_head = 0usize
                    while lw_head < lib_walk.len() {
                        let l0 = lib_walk[lw_head].0
                        let l1 = lib_walk[lw_head].1
                        lw_head += 1usize
                        if let present(lpe) = prev.functions.get((l0 + 0usize, l1 + 0usize)) {
                            for lcallee in lpe.callees.as_slice() {
                                let lc0 = lcallee.0
                                let lc1 = lcallee.1
                                if lc0 < sources.len() && reusable_lib_pkgs.contains(sources[lc0].package_index) &&
                                    prev.functions.contains_key((lc0 + 0usize, lc1 + 0usize)) && reused_fns.insert((lc0 + 0usize, lc1 + 0usize)) {
                                    set_body_state(mut body_states, lc0, lc1, FunctionBodyState.Cached)
                                    query_stats.library_function_hits += 1usize
                                    if reused_lib_pkgs.insert(sources[lc0].package_index + 0usize) {
                                        query_stats.library_import_hits += 1usize
                                    }
                                    lib_walk.push((lc0 + 0usize, lc1 + 0usize))
                                }
                            }
                        }
                    }
                    let _ = next_functions.insert((owner + 0usize, id.index + 0usize), clone_fn_entry(pe))
                    if first_reuse {
                        if is_lib_fn {
                            query_stats.library_function_hits += 1usize
                            if reused_lib_pkgs.insert(sources[owner].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                        } else {
                            query_stats.function_hits += 1usize
                        }
                    }
                    continue
                }
            }
        }
        let is_decl_only_fn = declarations[owner].functions[id.index].is_c_import() || (if let present(kind) = declarations[owner].async_functions.get(id.index) {
            match kind { AsyncKind.Constructor(_, _) => true, _ => false }
        } else { false })
        if !is_decl_only_fn {
            let origin_hdr = declarations[owner].parameter_owners[id.index]
            let has_region_binder = origin_hdr < declarations[owner].function_headers.len() &&
                declarations[owner].function_headers[origin_hdr].region_binder.is_present()
            if !arguments.is_empty() || declarations[owner].member_substitutions.contains_key(id.index) || has_region_binder {
                if prematerialize_specialized_body_types(sources, mut declarations, mut product_states, mounts, libraries,
                    mut registry, mut applications, id, arguments.as_slice()) {
                    link_all(sources, declarations, libraries, mut registry)
                }
            }
        }
        let checked = {
            let function = read declarations[owner].functions[id.index]
            if is_decl_only_fn {
                CheckedDefinition.Body(BodyFacts.empty(), 0usize, List<Specialization>())
            } else {
                let context = Context(source_file(sources, owner), read sources, id, read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples, read registry)
                let (expected, asynchronous) = if let present(kind) = declarations[owner].async_functions.get(id.index) {
                    match kind {
                        AsyncKind.Poll(_, _, _, _, body_result) => (ValueType.from_result(registry.store, body_result), true),
                        _ => (ValueType.Concrete(Scalar.Unit), false)
                    }
                } else {
                    let expected = if node(context.source.syntax, function.declaration).kind.is(NodeKind.Constructor) {
                        ValueType.Concrete(Scalar.Unit)
                    } else { ValueType.body_result(registry.store, generics.specialization.specialized_body_result(context, function.result)) }
                    (expected, false)
                }
                var more = List<ReportedError>()
                match take capture check_body_reporting(context, function.body, expected, false, function.unsafe_call, asynchronous,
                    mut detail, mut more, recover) {
                    success(d) => take d,
                    failure(error) => {
                        if !recover { throw error }
                        // An error in one body does not stop checking the other bodies; checking
                        // stops before constant evaluation, which needs every body. A body with
                        // several statement errors throws several_errors() and leaves them in `more`.
                        if !is_several_errors(error) { record_error(mut reported, error, mut detail) }
                        while !more.is_empty() {
                            var head = more.remove(0usize)
                            record_error(mut reported, head.error, mut head.detail)
                        }
                        continue
                    }
                }
            }
        }
        let (facts, count, requests) = match take checked {
            CheckedDefinition.Body(facts, count, requests) => (take facts, count, take requests),
            CheckedDefinition.Product(request) => {
                let mat = match take request {
                    ProductDemand.Binary(request) =>
                        capture materialize_binary_product(sources, mut declarations, mut product_states, mounts, libraries, mut registry, mut applications, request),
                    ProductDemand.EscapingClosure(declaration, literal, arguments, captures, names, types, result, taking, span) => capture {
                        let target = try materialize_escaping_closure(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, declaration, literal, arguments, captures, names, types, result, taking, span)
                        if enqueued.insert((target.module_index, target.index)) {
                            pending.push_back(DefinitionWork(target, List<GenericArgument>()))
                        }
                    },
                    ProductDemand.RefCell(core, payload, span) =>
                        capture materialize_ref_cell(sources, mut declarations, mut product_states, mounts, libraries, mut registry, core, payload, span),
                    ProductDemand.Tuple(owner, annotation, components) =>
                        capture materialize_tuple(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, owner, annotation, components.as_slice()),
                    ProductDemand.TupleExpr(owner, tuple_id, components, span) =>
                        capture materialize_tuple_expr(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, owner, tuple_id, components.as_slice(), span),
                    ProductDemand.ArrayType(array, _) => capture {
                        let _ = registry.store.array_data(array)
                        try demand_materialized()
                    },
                    ProductDemand.StoredArray(element, count, _) => capture {
                        let length = registry.store.constant(TypeId.usize(), count as i64)
                        let _ = registry.store.array_type(element, length)
                        try demand_materialized()
                    },
                    ProductDemand.OutcomeType(outcome, _) => capture {
                        let _ = registry.store.outcome_data(outcome)
                        try demand_materialized()
                    },
                    ProductDemand.GenericApplyProduct(scope, callee_id, span) => {
                        var outer_env = Map<List<u8>, TypeIdentity>()
                        if !arguments.is_empty() {
                            let po = declarations[owner].parameter_owners[id.index]
                            if po < declarations[owner].function_headers.len(),
                                let present(gs) = declarations[owner].function_headers[po].generics.as_view() {
                                for gi in 0usize..gs.names.len() {
                                    if gi < arguments.len(), let present(id_ty) = arguments[gi].identity(mut registry.store) {
                                        let _ = outer_env.insert(gs.names[gi].as_slice().to_vec(), id_ty)
                                    }
                                }
                            }
                        }
                        if let present(subs) = declarations[owner].member_substitutions.get(id.index) {
                            var sit = subs.keys()
                            while let present(sk) = sit.next() {
                                if let present(sv) = subs.get(*sk) {
                                    let _ = outer_env.insert(sk.as_slice().to_vec(), *sv)
                                }
                            }
                        }
                        capture materialize_generic_apply_product(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, callee_id, span, outer_env)
                    },
                    ProductDemand.GenericMethod(product, method_name, span) =>
                        capture materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, method_name, false, span),
                    ProductDemand.GenericEnumMethod(target, method_name, span) =>
                        capture materialize_generic_enum_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, target, method_name, span),
                    ProductDemand.GenericSliceMethod(element, method_name, span) =>
                        capture materialize_generic_slice_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, element, method_name, span),
                    ProductDemand.GenericOptionalMethod(payload, method_name, span) =>
                        capture materialize_generic_optional_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, payload, method_name, span),
                    ProductDemand.GenericOutcomeMethod(outcome, method_name, span) =>
                        capture materialize_generic_outcome_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, outcome, method_name, span),
                    ProductDemand.GenericScalarMethod(scalar, method_name, span) =>
                        capture materialize_generic_scalar_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, scalar, method_name, span),
                    ProductDemand.GenericConstructor(product, span) =>
                        capture materialize_generic_member(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, mut pending, product, b"".to_vec(), true, span),
                    ProductDemand.RegionalWitness(contract, product, span) => capture {
                        let (implementation_owner, first) = try materialize_regional_witness(sources, mut declarations,
                            mut product_states, mounts, libraries, mut registry, mut applications, contract, product, span)
                        if !library_packages.contains(sources[implementation_owner].package_index) {
                            for function in first..declarations[implementation_owner].functions.len() {
                                if enqueued.insert((implementation_owner, function)) {
                                    pending.push_back(DefinitionWork(FunctionId(implementation_owner, function), List<GenericArgument>()))
                                }
                            }
                        }
                    },
                    ProductDemand.DefaultProduct(scope, origin, span) =>
                        capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, none, span, scope),
                    ProductDemand.UnaryDefault(origin, argument, span) =>
                        capture materialize_unary_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, present(argument), span, owner),
                    ProductDemand.MultiGeneric(scope, origin, args, span) =>
                        capture materialize_multi_generic(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span),
                    ProductDemand.MultiGenericEnum(scope, origin, args, span) =>
                        capture materialize_multi_generic_enum(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, scope, origin, take args, span),
                    ProductDemand.UnaryEnumDefault(origin, argument, span) =>
                        capture materialize_unary_enum_default(sources, mut declarations, mut product_states, mounts, libraries,
                            mut registry, mut applications, origin, argument, span)
                }
                match mat {
                    success(_) => {
                        if record_queries {
                            let _ = had_side_effects.insert((id.module_index, id.index))
                        }
                        link_all(sources, declarations, libraries, mut registry)
                        pending.push_front(DefinitionWork(id, take arguments))
                        continue
                    },
                    failure(error) => {
                        throw error
                    }
                }
            },
            CheckedDefinition.Closure(request) => {
                if record_queries {
                    let _ = had_side_effects.insert((id.module_index, id.index))
                }
                let index = declarations[owner].functions.len()
                let parameter_owner = declarations[owner].parameters.len()
                declarations[owner].parameter_owners.push(parameter_owner)
                var names = Map<List<u8>, usize>()
                var inputs = List<DataType>()
                var env_product: ProductId? = none
                if request.env_closure {
                    let env_span = node(source_file(sources, owner).syntax, request.expression).span
                    var cap_types = with_capacity<DataType>(request.captures.len())
                    for ci in 0usize..request.captures.len() { cap_types.push(request.captures[ci].ty) }
                    let (env_id, copyable) = try generics.materialization.materialize_closure_env(
                        sources, mut declarations, mut product_states, mounts, libraries, mut registry,
                        owner, request.expression, cap_types.as_slice(), env_span)
                    env_product = present(env_id)
                    let env_param = if request.taking || copyable {
                        registry.store.product_data(env_id)
                    } else {
                        registry.store.place(Pointee.Product(env_id), PointerAccess.Mut)
                    }
                    inputs.push(env_param)
                    for pi in 0usize..request.param_types.len() {
                        if pi < request.param_names.len() {
                            let _ = names.insert(request.param_names[pi].as_slice().to_vec(), pi + 1usize)
                        }
                        let pt = request.param_types[pi]
                        inputs.push(pt)
                    }
                } else if let present(contract) = request.contract {
                    let src = source_file(sources, owner)
                    let syntax = read src.syntax
                    let closure = node(syntax, request.expression)
                    let offset = node(syntax, child(syntax, closure, 0u32)).kind.is(NodeKind.Modifier) as u32
                    let params = node(syntax, child(syntax, closure, offset))
                    let expected = read declarations[0usize].callables[contract]
                    for position in 0usize..expected.parameters.len() {
                        let param = node(syntax, child(syntax, params, position as u32))
                        let identifier = node(syntax, child(syntax, param, 0u32))
                        let key = try name(src.bytes.as_slice(), syntax, identifier)
                        let input = expected.parameters[position]
                        let _ = names.insert(take key, position)
                        inputs.push(input)
                    }
                }
                declarations[owner].parameters.push(take names)
                declarations[owner].functions.push(Function(request.expression, request.body, request.result, take inputs,
                    false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
                if let present(parent_subs) = declarations[owner].member_substitutions.get(id.index) {
                    var copy_subs = Map<List<u8>, TypeIdentity>()
                    var sit = parent_subs.keys()
                    while let present(sk) = sit.next() {
                        if let present(sv) = parent_subs.get(*sk) {
                            let _ = copy_subs.insert(sk.as_slice().to_vec(), *sv)
                        }
                    }
                    let _ = declarations[owner].member_substitutions.insert(index + 0usize, take copy_subs)
                }
                let key = (id.index, request.expression.index)
                let invoke_id = FunctionId(owner, index)
                if let present(env_id) = env_product {
                    let env_mod = env_id.module_index
                    let env_idx = env_id.index
                    let _ = declarations[owner].closure_envs.insert(key, (ProductId(env_mod, env_idx), FunctionId(owner, index)))
                    let _ = declarations[owner].closure_product_fns.insert(env_idx + 0usize, FunctionId(owner, index))
                    let _ = declarations[owner].closure_fn_captures.insert(index + 0usize, (ProductId(env_mod, env_idx), take request.captures))
                    let _ = declarations[owner].closure_fn_envs.insert(index + 0usize, ProductId(env_mod, env_idx))
                } else {
                    let _ = declarations[owner].closure_bodies.insert(key, FunctionId(owner, index))
                }
                let _ = enqueued.insert((owner, index))
                pending.push_back(DefinitionWork(invoke_id, List<GenericArgument>()))
                pending.push_front(DefinitionWork(id, take arguments))
                continue
            }
        }
        var facts = take facts
        facts.resolve_pending(mut registry.store)
        let had_requests = !requests.is_empty()
        var fn_callees = List<(usize, usize)>()
        var fn_callee_seen = Set<(usize, usize)>()
        // An async constructor has no body of its own: its body is the poll function, so reaching one reaches the other.
        let ctor_poll: FunctionId? = if let present(kind) = declarations[owner].async_functions.get(id.index) {
            match kind { AsyncKind.Constructor(_, poll) => present(poll), _ => none }
        } else { none }
        if let present(poll) = ctor_poll {
            if record_queries && cur_body_hashes.contains_key((poll.module_index, poll.index)) &&
                fn_callee_seen.insert((poll.module_index, poll.index)) {
                fn_callees.push((poll.module_index, poll.index))
            }
            if enqueued.insert((poll.module_index, poll.index)) {
                pending.push_back(DefinitionWork(poll, List<GenericArgument>()))
            }
        }
        var fn_spec_callees = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
        let caller_depth = if let present(depth) = specialization_depths.get((owner, id.index)) { *depth } else { 0usize }
        for request in take requests {
            let call = request.call
            let effect = request.effect
            let generic_module = request.declaration.module_index
            let generic_index = request.declaration.index
            let known_functions = declarations[generic_module].functions.len()
            let prev_reused_len = reused_spec_keys.len()
            let target = try intern_specialization(mut registry.store, take request, sources, product_states,
                mut declarations, mut instances, mut pending, record_queries, reusable_instances, mut reused_spec_keys, mut new_instance_keys)
            if target.module_index == generic_module && target.index >= known_functions {
                // A specialization that pairs its own type argument doubles the type's name at every
                // step, long before the nesting limit is reached.
                let products = declarations[owner].products.len()
                if products > 0usize && declarations[owner].products[products - 1usize].name.len() > (1usize << 20usize) {
                    detail = specialization_limit_detail(sources, declarations, generic_module, generic_index,
                        "generic specialization type grows beyond the compiler size limit")
                    throw CheckError(CheckPhase.Limit, node(source_file(sources, owner).syntax, call).span,
                        "generic specialization type grows beyond the compiler size limit")
                }
                let depth = caller_depth + 1usize
                if depth > 128usize {
                    detail = specialization_limit_detail(sources, declarations, generic_module, generic_index,
                        "generic specialization nesting limit exceeded")
                    throw CheckError(CheckPhase.Limit, node(source_file(sources, owner).syntax, call).span,
                        "generic specialization nesting limit exceeded")
                }
                let _ = specialization_depths.insert((target.module_index, target.index), depth)
            }
            let _ = enqueued.insert((target.module_index, target.index))
            if record_queries {
                if reused_spec_keys.len() > prev_reused_len {
                    let rk = clone_spec_key(reused_spec_keys[reused_spec_keys.len() - 1usize])
                    let _ = reused_fns.insert((target.module_index + 0usize, target.index + 0usize))
                    set_body_state(mut body_states, target.module_index, target.index, FunctionBodyState.Cached)
                    if target.module_index < sources.len() && library_packages.contains(sources[target.module_index].package_index) &&
                        reused_lib_pkgs.insert(sources[target.module_index].package_index + 0usize) {
                        query_stats.library_import_hits += 1usize
                    }
                    if let present(prev) = queries.snapshot.as_view(), let present(ie) = prev.instances.get(rk) {
                        for ic in ie.callees.as_slice() {
                            if ic.0 < sources.len() && library_packages.contains(sources[ic.0].package_index) &&
                                reused_lib_pkgs.insert(sources[ic.0].package_index + 0usize) {
                                query_stats.library_import_hits += 1usize
                            }
                        }
                    }
                    let _ = all_instance_keys.insert((target.module_index, target.index), clone_spec_key(rk))
                    fn_spec_callees.push(take rk)
                } else if let present(nk) = new_instance_keys.get((target.module_index, target.index)) {
                    let _ = all_instance_keys.insert((target.module_index, target.index), clone_spec_key(nk))
                    fn_spec_callees.push(clone_spec_key(nk))
                } else if let present(ek) = all_instance_keys.get((target.module_index, target.index)) {
                    fn_spec_callees.push(clone_spec_key(ek))
                } else {
                    let _ = had_side_effects.insert((id.module_index, id.index))
                }
            }
            let binding = match effect {
                SpecializedEffect.Plain => if node(source_file(sources, owner).syntax, call).kind.is(NodeKind.GenericApply) {
                    Binding.FunctionAddress(target)
                } else { Binding.Function(target) },
                SpecializedEffect.FunctionAddress => Binding.FunctionAddress(target),
                SpecializedEffect.ErasedWriteSink(sink_id, param_idx) => Binding.ErasedWriteSink(sink_id, target, param_idx),
                SpecializedEffect.ConsumingReceiver => Binding.ValueReceiverCall(target),
                SpecializedEffect.Propagate(error) => Binding.ThrowingCall(target, error, false),
                SpecializedEffect.Capture(outcome) => Binding.CaptureCall(target, outcome, false)
            }
            facts.set_call(call, binding)
        }
        {
            var prod_queue = List<ProductId>()
            var seen_prods = Set<(usize, usize)>()
            for entry in facts.expressions.as_slice() {
                if let present(expr) = entry {
                    let ref_fn = match expr.binding {
                        present(Binding.Function(t) | Binding.EnumComparison(t)) => present(t),
                        present(Binding.ValueReceiverCall(t)) => present(t),
                        present(Binding.ClosureEnvCall(t)) => present(t),
                        present(Binding.ThrowingCall(t, _, _)) => present(t),
                        present(Binding.CaptureCall(t, _, _)) => present(t),
                        present(Binding.FunctionAddress(t)) => present(t),
                        present(Binding.FormatLiteral(t)) => present(t),
                        present(Binding.ErasedWriteSink(_, t, _)) => present(t),
                        present(Binding.RawWitnessCall(t, _, _)) => present(t),
                        present(Binding.Await(t, _)) => present(t),
                        present(Binding.IteratorLoop(t, _)) => present(t),
                        present(Binding.ResizeWith(_, _, _, _, t)) => present(t),
                        _ => none
                    }
                    if let present(t) = ref_fn {
                        if record_queries && cur_body_hashes.contains_key((t.module_index, t.index)) &&
                            fn_callee_seen.insert((t.module_index, t.index)) {
                            fn_callees.push((t.module_index, t.index))
                        }
                        if enqueued.insert((t.module_index, t.index)) {
                            pending.push_back(DefinitionWork(t, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.FormatRecipe(m_fn, tf_fn, p_fn, _)) = expr.binding {
                        for fn_id in [m_fn, tf_fn, p_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.IterableLoop(make_fn, next_fn, _)) = expr.binding {
                        for fn_id in [make_fn, next_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.ToVec(push_fn, _)) = expr.binding {
                        if record_queries && cur_body_hashes.contains_key((push_fn.module_index, push_fn.index)) &&
                            fn_callee_seen.insert((push_fn.module_index, push_fn.index)) {
                            fn_callees.push((push_fn.module_index, push_fn.index))
                        }
                        if enqueued.insert((push_fn.module_index, push_fn.index)) {
                            pending.push_back(DefinitionWork(push_fn, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.ClonedToVec(push_fn, clone_fn, _)) = expr.binding {
                        for fn_id in [push_fn, clone_fn] {
                            if record_queries && cur_body_hashes.contains_key((fn_id.module_index, fn_id.index)) &&
                                fn_callee_seen.insert((fn_id.module_index, fn_id.index)) {
                                fn_callees.push((fn_id.module_index, fn_id.index))
                            }
                            if enqueued.insert((fn_id.module_index, fn_id.index)) {
                                pending.push_back(DefinitionWork(fn_id, List<GenericArgument>()))
                            }
                        }
                    }
                    if let present(Binding.HashWrite(wf, _, _) | Binding.MapIndex(wf, _, _)) = expr.binding {
                        if record_queries && cur_body_hashes.contains_key((wf.module_index, wf.index)) &&
                            fn_callee_seen.insert((wf.module_index, wf.index)) {
                            fn_callees.push((wf.module_index, wf.index))
                        }
                        if enqueued.insert((wf.module_index, wf.index)) {
                            pending.push_back(DefinitionWork(wf, List<GenericArgument>()))
                        }
                    }
                    if let present(Binding.Construct(p) | Binding.ConstructRefCell(p) | Binding.ResizeWith(_, _, p, _, _)) = expr.binding,
                        seen_prods.insert((p.module_index, p.index)) {
                        prod_queue.push(p)
                    }
                    if let present(p) = expr.product, seen_prods.insert((p.module_index, p.index)) {
                        prod_queue.push(p)
                    }
                }
            }
            let fn_sig = read declarations[owner].functions[id.index]
            if let present(p) = registry.store.product_or_place(fn_sig.result),
                seen_prods.insert((p.module_index, p.index)) {
                prod_queue.push(p)
            }
            for param_ty in fn_sig.parameters.as_slice() {
                if let present(p) = registry.store.product_or_place(param_ty),
                    seen_prods.insert((p.module_index, p.index)) {
                    prod_queue.push(p)
                }
            }
            while let present(p) = prod_queue.pop() {
                if let present(dtor) = declarations[p.module_index].products[p.index].destructor_function {
                    if record_queries && cur_body_hashes.contains_key((dtor.module_index, dtor.index)) &&
                        fn_callee_seen.insert((dtor.module_index, dtor.index)) {
                        fn_callees.push((dtor.module_index, dtor.index))
                    }
                    if enqueued.insert((dtor.module_index, dtor.index)) {
                        pending.push_back(DefinitionWork(dtor, List<GenericArgument>()))
                    }
                }
                for field in product_states[p.module_index][p.index].fields.as_slice() {
                    let ftid = field.field_type.id()
                    if let present(sub) = registry.store.product_of(DataType.Store(ftid)),
                        seen_prods.insert((sub.module_index, sub.index)) {
                        prod_queue.push(sub)
                    }
                }
            }
        }
        if record_queries {
            if let present(cur_h) = cur_body_hashes.get((owner, id.index)) {
                let fn_eligible = eligible_concrete.contains((owner, id.index)) &&
                    !had_side_effects.contains((owner, id.index)) && !had_requests
                let _ = next_functions.insert((owner, id.index),
                    FunctionQueryEntry(*cur_h, fn_eligible, take fn_callees))
            } else if let present(sk) = new_instance_keys.get((owner, id.index)) {
                if !had_side_effects.contains((owner, id.index)) {
                    let _ = next_instances.insert(clone_spec_key(sk),
                        InstanceQueryEntry(take fn_callees, take fn_spec_callees))
                }
            }
        }
        while bodies[owner].len() <= id.index {
            bodies[owner].push(BodyFacts.empty())
            counts[owner].push(0usize)
        }
        bodies[owner][id.index] = take facts
        set_body_state(mut body_states, owner, id.index,
            if is_decl_only_fn { FunctionBodyState.DeclarationOnly } else { FunctionBodyState.Checked })
        counts[owner][id.index] = count
    }
    for owner in 0usize..sources.len() {
        let total = declarations[owner].functions.len()
        while bodies[owner].len() < total {
            bodies[owner].push(BodyFacts.empty())
            counts[owner].push(0usize)
        }
        while body_states[owner].len() < total {
            body_states[owner].push(FunctionBodyState.Deferred)
        }
    }
    phase_time("check bodies", mut clock)
    if !reported.is_empty() { throw several_errors(reported[0usize].error.span) }
    var evaluation_errors = List<CheckError>()
    let values = try constants.evaluate(sources, constant_items, initializers, recover, mut evaluation_errors)
    for index in 0usize..evaluation_errors.len() {
        record_error(mut reported, evaluation_errors[index], mut detail)
    }
    if !reported.is_empty() { throw several_errors(reported[0usize].error.span) }
    var constant_arrays = List<CheckedConstantArray>()
    var statics = List<(nylon_types.StaticInitializer, Span)>()
    for index in 0usize..constant_items.len() {
        let constant = constant_items[index]
        if let ConstantType.StaticScalar(scalar, _) = constant.ty {
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            let present(constants.Value.Bits(bits)) = values[index] else { throw unsupported(span) }
            let static_init = if constant.mutable {
                nylon_types.StaticInitializer.MutableScalar(scalar, bits)
            } else {
                nylon_types.StaticInitializer.Scalar(scalar, bits)
            }
            statics.push((static_init, span))
        }
        if let ConstantType.StaticAtomic(scalar, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            try atomic_null_initializer(context, constant.initializer, scalar)
            statics.push((nylon_types.StaticInitializer.AtomicNull(scalar), node(context.source.syntax, constant.initializer).span))
        }
        if let ConstantType.StaticOptionalCell(annotation, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let payload = try cell_payload(context, owner, annotation)
            try empty_cell_initializer(context, constant.initializer)
            statics.push((nylon_types.StaticInitializer.EmptyOptionalCell(payload), node(context.source.syntax, constant.initializer).span))
        }
        if let ConstantType.StaticProduct(annotation_id, decl_span) = constant.ty, !constant.mutable {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples, read registry)
            let annotation = node(context.source.syntax, annotation_id)
            let product = if let present(applied) = declarations[owner].product_applications.get(annotation.span.begin) {
                present(*applied)
            } else {
                let head = if annotation.kind.is(NodeKind.TypeApply) { node(context.source.syntax, child(context.source.syntax, annotation, 0u32)) } else { annotation }
                if let success(present(NominalType.Product(found))) = capture annotation_nominal(sources, declarations,
                    mounts[sources[owner].package_index], libraries, owner, head) { present(found) } else { none }
            }
            if let present(product) = product {
                let origin = if let present(app) = declarations[product.module_index].products[product.index].application.as_view() { app.origin } else { product }
                let bare_unsafe_cell = if let present(core_root) = libraries.get(b"core".to_vec()),
                    let present(cell) = declared_module(sources, *core_root, b"cell".to_vec()),
                    origin.module_index == cell.index {
                    declarations[origin.module_index].products[origin.index].name.as_slice() == b"UnsafeCell"
                } else { false }
                if !bare_unsafe_cell, let present(pid) = registry.store.product_id_type(product),
                    generics.obligations.thread_denied(context, GenericArgument.Store(pid), true) {
                    throw CheckError(CheckPhase.Type, decl_span, "immutable static storage requires a Shareable type")
                }
            }
        }
        if let present(array) = constant.elements {
            var elements = with_capacity<u128>(array.count)
            if array.repeat {
                let present(value) = values[array.start] else { panic("missing evaluated array element") }
                let constants.Value.Bits(bits) = value else {
                    let syntax = read source_file(sources, constant.module_index).syntax
                    throw unsupported(node(syntax, constant_items[array.start].initializer).span)
                }
                for _ in 0usize..array.count { elements.push(bits + 0u128) }
            } else {
                for position in array.start..array.start + array.count {
                    let present(value) = values[position] else { panic("missing evaluated array element") }
                    let constants.Value.Bits(bits) = value else {
                        let syntax = read source_file(sources, constant.module_index).syntax
                        throw unsupported(node(syntax, constant_items[position].initializer).span)
                    }
                    elements.push(bits)
                }
            }
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            constant_arrays.push(CheckedConstantArray(index, constant.ty.scalar(), take elements, span, array.static_storage))
        }
    }
    var entry: usize? = none
    if executable {
        let parsed = read source_file(sources, 0).syntax
        let present(main) = declarations[0].names.get(b"main".to_vec()) else {
            let root = try root_node(parsed)
            throw CheckError(CheckPhase.Name, Span(root.span.source, 0, 0), "missing entry function 'main'")
        }
        let present(index) = declarations[0].definition_ids[*main] else {
            throw CheckError(CheckPhase.Type, node(parsed, declarations[0].function_headers[*main].declaration).span,
                "entry function cannot be generic")
        }
        let function = read declarations[0].functions[index]
        let entry_node = node(parsed, function.declaration)
        let entry_features = declaration.source_items.function_target_features(source_file(sources, 0).bytes.as_slice(), parsed, entry_node)
        for feat in entry_features.as_slice() {
            if !declaration.source_items.baseline_target_feature(feat.as_slice()) {
                var attr_count = 0u32
                let child_count = entry_node.children.end - entry_node.children.begin
                while attr_count < child_count && node(parsed, child(parsed, entry_node, attr_count)).kind.is(NodeKind.Attribute) {
                    attr_count += 1u32
                }
                throw CheckError(CheckPhase.Feature, declaration.source_items.item_keyword_span(parsed, entry_node, attr_count),
                    "hosted entry requires baseline target feature availability")
            }
        }
        if function.error.is_present() {
            throw CheckError(CheckPhase.Effects, node(parsed, function.declaration).span,
                "entry function cannot expose an unhandled typed failure")
        }
        if !function.result.is_scalar(Scalar.I32) || !function.parameters.is_empty() {
            throw CheckError(CheckPhase.Type, node(parsed, function.declaration).span, "entry function must have no parameters and return i32")
        }
        entry = present(index)
    }
    bodies.reverse()
    body_states.reverse()
    product_states.reverse()
    {
        var await_edges = Map<(usize, usize), List<(ProductId, Span)>>()
        var coro_order = List<(usize, usize)>()
        for m in 0usize..declarations.len() {
            let bmod = read bodies[bodies.len() - 1usize - m]
            let src = source_file(sources, m)
            let parsed = read src.syntax
            for fn_idx in 0usize..declarations[m].functions.len() {
                if let present(akind) = declarations[m].async_functions.get(fn_idx),
                    let AsyncKind.Poll(coro_id, _, _, _, _) = *akind,
                    fn_idx < bmod.len() {
                    let key = (coro_id.module_index, coro_id.index)
                    let base_node = bmod[fn_idx].first_node()
                    var edges = List<(ProductId, Span)>()
                    for ei in 0usize..bmod[fn_idx].expression_count() {
                        let nid = NodeId((base_node + ei) as u32)
                        if let present(f) = bmod[fn_idx].expression(nid),
                            let present(Binding.Await(_, fut_id)) = f.binding {
                            let await_n = node(parsed, nid)
                            let err_span = if await_n.kind.is(NodeKind.Await) && await_n.children.end > await_n.children.begin {
                                node(parsed, child(parsed, await_n, 0u32)).span
                            } else { await_n.span }
                            edges.push((fut_id, err_span))
                        }
                    }
                    if !edges.is_empty() {
                        coro_order.push((key.0, key.1))
                        let _ = await_edges.insert(key, take edges)
                    }
                }
            }
        }
        var visited = Set<(usize, usize)>()
        for idx in 0usize..coro_order.len() {
            let start_m = coro_order[idx].0
            let start_i = coro_order[idx].1
            if visited.contains((start_m, start_i)) { continue }
            var active = Set<(usize, usize)>()
            var stack = List<((usize, usize), usize, Span)>()
            stack.push(((start_m, start_i), 0usize, Span(0, 0, 0)))
            let _ = active.insert((start_m, start_i))
            while !stack.is_empty() {
                let top_idx = stack.len() - 1usize
                let cur_m = stack[top_idx].0.0
                let cur_i = stack[top_idx].0.1
                let next_i = stack[top_idx].1
                let has_more = if let present(list) = await_edges.get((cur_m, cur_i)) { next_i < list.len() } else { false }
                if !has_more {
                    let _ = active.remove((cur_m, cur_i))
                    let _ = visited.insert((cur_m, cur_i))
                    let _ = stack.pop()
                    continue
                }
                stack[top_idx].1 = next_i + 1usize
                let (nxt_p, edge_sp) = (*await_edges.get((cur_m, cur_i)).or_panic())[next_i]
                let nxt_m = nxt_p.module_index
                let nxt_i = nxt_p.index
                if active.contains((nxt_m, nxt_i)) {
                    let report_sp = if stack.len() > 1usize { stack[1usize].2 } else { edge_sp }
                    throw CheckError(CheckPhase.Type, report_sp, "recursive async future cycle")
                }
                if !visited.contains((nxt_m, nxt_i)) {
                    let _ = active.insert((nxt_m, nxt_i))
                    stack.push(((nxt_m, nxt_i), 0usize, edge_sp))
                }
            }
        }
    }
    link_all(sources, declarations, libraries, mut registry)
    phase_time("finish", mut clock)
    var result = List<CheckedModule>()
    for scope in take declarations {
        let locals = read counts[result.len()]
        var scope_bodies = bodies.pop().or_panic()
        let scope_states = body_states.pop().or_panic()
        if !values.is_empty() {
            for index in 0usize..scope_bodies.len() {
                scope_bodies[index].resolve_constants(values)
            }
        }
        var functions = take scope.functions
        for index in 0usize..functions.len() { functions[index].local_count = locals[index] }
        var states = product_states.pop().or_panic()
        states.reverse()
        var products = List<Product>()
        for header in take scope.products {
            let state = states.pop().or_panic()
            products.push(Product(header.declaration, take header.name, take state.fields, state.layout,
                header.c_layout, header.copyable, header.visibility.exported(), state.value_eligible, state.read_eligible,
                state.region_field, !header.parameters.is_empty(), header.destructor_function))
        }
        let arrays = if result.is_empty() {
            core.mem.replace(mut constant_arrays, List<CheckedConstantArray>())
        } else { List<CheckedConstantArray>() }
        let storage = if result.is_empty() {
            core.mem.replace(mut statics, List<(nylon_types.StaticInitializer, Span)>())
        } else { List<(nylon_types.StaticInitializer, Span)>() }
        let store = if result.is_empty() {
            core.mem.replace(mut registry.store, nylon_types.TypeStore.new())
        } else { nylon_types.TypeStore.new() }
        result.push(CheckedModule(take arrays, take storage, take scope.callables, take functions, take products, take scope.enumerations,
            take scope_bodies, take scope_states, take scope.async_functions, if result.is_empty() { entry } else { none }, take scope.erased_shapes, take store,
            Map<usize, FunctionId>(), take scope.closure_fn_envs))
    }
    if !deferred_helpers.is_empty() && !result.is_empty() {
        for (cidx, owner, dt, init_node, locals) in deferred_helpers.as_slice() {
            var facts = core.mem.replace(mut initializers[cidx], BodyFacts.empty())
            if !values.is_empty() {
                facts.resolve_constants(values)
            }
            let fn_idx = result[owner].functions.len()
            result[owner].functions.push(Function(init_node, init_node, dt, List<DataType>(), false, locals,
                InlineHint.Default, false, false, none, none, none, none, List<usize>()))
            result[owner].bodies.push(take facts)
            result[owner].body_states.push(FunctionBodyState.Checked)
            let _ = result[0usize].constant_helpers.insert(cidx, FunctionId(owner, fn_idx))
        }
    }
    let snapshot_opt: QuerySnapshot? = if record_queries {
        query_stats.instance_hits = reused_spec_keys.len()
        if can_reuse, let present(prev) = queries.snapshot.as_view() {
            for prev_key_ref in prev.functions.keys() {
                let m = prev_key_ref.0
                let fi = prev_key_ref.1
                if m < sources.len() && reusable_lib_pkgs.contains(sources[m].package_index) &&
                    !next_functions.contains_key((m + 0usize, fi + 0usize)),
                    let present(pe) = prev.functions.get((m + 0usize, fi + 0usize)) {
                    let _ = next_functions.insert((m + 0usize, fi + 0usize), clone_fn_entry(pe))
                }
            }
            var spec_carry = List<(usize, bool, usize, List<(usize, usize, usize)>)>()
            for rk in reused_spec_keys.as_slice() {
                spec_carry.push(clone_spec_key(rk))
            }
            var spec_head = 0usize
            while spec_head < spec_carry.len() {
                let sk = clone_spec_key(spec_carry[spec_head])
                spec_head += 1usize
                if next_instances.contains_key(sk) { continue }
                if let present(ie) = prev.instances.get(sk) {
                    for child_sk in ie.spec_callees.as_slice() {
                        if !next_instances.contains_key(child_sk) {
                            spec_carry.push(clone_spec_key(child_sk))
                        }
                    }
                    let _ = next_instances.insert(take sk, clone_inst_entry(ie))
                }
            }
        }
        present(QuerySnapshot(decl_fingerprint, take cur_lib_digests, take next_functions, take next_instances))
    } else { none }
    (take result, take snapshot_opt, query_stats, take reused_fns, take all_instance_keys)
}

// How an argument becomes an erased view (port of bootstrap/semantics erasure coercions): erase a
// concrete place through a method table, or walk direct-parent tables for a superinterface upcast.
// `owner`: an owner coercion `Heap<T>` to `Heap<any I>` (source and target instances), erasing the
// payload pointer through `table`; see bootstrap/semantics/unsizing.cpp ownerUnsizeCoercion.
pub type ErasedArgument { pub upcast: NodeId?; pub path: List<usize>; pub table: nylon_types.ErasedTable?; pub owner: (ProductId, ProductId)? }

// Port of the seed's opaque-result check: the hidden type a `some I` body yields must implement I.
fn check_opaque_results(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let syntax = read source_file(sources, owner).syntax
        for index in 0usize..declarations[owner].functions.len() {
            let header_index = declarations[owner].parameter_owners[index]
            if header_index >= declarations[owner].function_headers.len() { continue }
            let header = read declarations[owner].function_headers[header_index]
            let annotation = node(syntax, header.result)
            if !annotation.kind.is(NodeKind.TypeOpaque) || annotation.children.end == annotation.children.begin { continue }
            let target = if let present(scalar) = declarations[owner].functions[index].result.scalar() {
                if scalar.is(Scalar.Unit) { continue }
                interfaces.Target.Scalar(scalar)
            } else if let present((id, _)) = store.product_place(declarations[owner].functions[index].result) {
                interfaces.Target.Product(id)
            } else if let present(id) = store.product_of(declarations[owner].functions[index].result) {
                interfaces.Target.Product(id)
            } else if let present(id) = store.enumeration_of(declarations[owner].functions[index].result) {
                interfaces.Target.Enumeration(id)
            } else { continue }
            let hidden = match target {
                interfaces.Target.Scalar(scalar) => DataType.from_scalar(scalar).id(),
                interfaces.Target.Product(id) => store.product_id_type(id).or_panic(),
                interfaces.Target.Enumeration(id) => store.enumeration_id_type(id).or_panic()
            }
            let bytes = source_file(sources, owner).bytes.as_slice()
            // Every interface bound of `some A + B` must hold; marker bounds carry no witness.
            for position in annotation.children.begin..annotation.children.end {
                let bound = node(syntax, syntax.children[position as usize])
                let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if spelling == b"Copy" {
                    if !store.is_copy(hidden) {
                        throw CheckError(CheckPhase.Type, bound.span, "hidden type does not satisfy the opaque Copy bound")
                    }
                    continue
                }
                if spelling == b"Unpin" {
                    if !store.is_unpin(hidden) {
                        throw CheckError(CheckPhase.Type, bound.span, "hidden type does not satisfy the opaque Unpin bound")
                    }
                    continue
                }
                if spelling == b"Sized" || spelling == b"Transferable" || spelling == b"Shareable" { continue }
                let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
                    mounts[sources[owner].package_index], libraries, owner, bound) else { continue }
                try declarations[contract.module_index].interfaces.require_instance(contract.index, target, Map<usize, Pointee>(), bound.span)
            }
        }
    }
}
