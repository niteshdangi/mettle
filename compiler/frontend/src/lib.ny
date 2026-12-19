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
import declaration.constants;
import declaration.declaration_signatures.{ resolve_signatures }
import interface_solving.interfaces;
import interface_solving.interface_conformance.typed_witnesses.{ materialize_regional_witness }
import generics.specialization.consuming_methods.{ specialize_consuming_method }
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
import generics.generic_bodies.body_checks.{ check_generic_body, check_generic_product_and_extension_methods }
import generics.generic_bodies.body_helpers.{ generic_type_argument, require_call_safety }
import resolution.name_lookup.{ constant_target, constructor_target, declared_module, function_target, generated_constructor, implicit_module,
    imported_module, inherent_instance_target, inherent_method_declaration, inside_module, module_path_target, module_step,
    module_target, mounted_module, parent_scope, ref_cell_new_root, static_method_path, visible_at, visible_inherent_method,
    visible_nominal };
pub import resolution.name_lookup.shadows_library;
import resolution.intrinsics.{ atomic_pointer_initializer, atomic_path, byte_pointer_intrinsic, caller_location, check_pointer_method,
    empty_cell_initializer, intrinsic_path, macro_reference_scope, operator_span, pointer_method, type_query, unshadowed_core };
import generics.obligations.{ check_generic_alias_bounds, check_generic_extension_region_constraints, dependent_enum_instance, dependent_enum_type, dependent_product_instance, dependent_product_type,
    nominal_bound, require_nominal_argument_bounds,
    resolve_generic_obligations };
import types.layout_queries.{ field_layout, object_layout };
import generics.specialization.read_calls.{ bound_instance_method, default_witness_method, enum_witness_method, scalar_witness_method, specialize_read_call }
import generics.specialization.call_arguments.{ checked_type_identity, generic_call_argument, named_type_identity, specialize_call, type_query_annotation }
import generics.specialization.interning.{ intern_specialization }
import generics.specialization.typed_calls.{ specialize_typed_call }
import generics.specialization.substitution.{ substitute }
import checking.places.{ cell_payload, cell_result_match, checked_fact, checked_place, constructor_field, consuming_operand, field_value_base,
    loan_place, optional_cell_deref, optional_cell_match, owned_product_field_place, place_is_borrowed, product_field,
    receiver_loan_initializer, require_borrow_field, require_cell_result_source,
    take_owned_place, ungroup };
import checking.arguments.{ call_argument, check_slice_range, format_argument, place_argument, raw_witness_call, readonly_array,
    record_read_wrappers };
import checking.body_checking.{ check_body, check_body_reporting, check_body_with_detail, infer_body_result, expression, finish_expression, tagged_expression };
pub import checking.body_checking.{ literal_condition, loop_label };
import declaration.declarations.{ check_foreign_symbols, collect, resolve_defaults };
import generics.materialization.type_encoding.{ append_usize_decimal, encode_hash_type }
import generics.materialization.extension_members.{ has_generic_extension_member }
import generics.materialization.closure_envs.{ materialize_binary_product, materialize_escaping_closure, materialize_ref_cell }
import generics.materialization.application_flush.{ materialize_generic_apply_product }
import generics.materialization.structural_members.{ materialize_generic_enum_member, materialize_generic_slice_member, materialize_generic_scalar_member, materialize_generic_optional_member, materialize_generic_outcome_member }
import generics.materialization.generic_members.{ materialize_generic_member }
import generics.materialization.defaults.{ materialize_tuple, materialize_tuple_expr, materialize_multi_generic, materialize_multi_generic_enum, materialize_unary_default, materialize_unary_enum_default, prematerialize_specialized_body_types }

internal module error_reporting;
internal module type_formatting;
internal module generic_slots;
internal module syntax_access;
internal module integers;
internal module requirements;
internal module product_queries;
internal module result_inference;
internal module query_hashing;
internal module module_checking;
internal module opaque_results;
pub import error_reporting.{ is_several_errors, several_errors }
import error_reporting.{ is_slice_pointee, move_reported, record_error, record_type_mismatch, same_error, specialization_limit_detail }
import type_formatting.{ demand_materialized, format_copy_payload, format_effect_payload, format_enum_name, format_pointee, format_product_name, format_type_identity, format_type_mismatch, format_value_type }
import generic_slots.{ generic_borrow_source, merge_generic_slots }
import syntax_access.{ child, floating_literal, name, node, primitive_scalar, root_node, scalar_spelling, scalar_type, unsupported, unsupported_reason }
import integers.{ integer, integer_magnitude, integer_type }
import requirements.{ require_type, value_field_type }
import product_queries.{ byte_input_source, has_byte_tail, owned_effect_payload, owned_product_value, ref_cell_instance, ref_cell_payload }
pub import result_inference.{ phase_time }
import result_inference.{ infer_async_results, infer_results, inferred_result_data, set_body_state }
import query_hashing.{ append_excluded_span, append_reverse_dep, append_spec_rev_dep, clone_fn_entry, clone_inst_entry, clone_spec_key, compute_decl_fingerprint, compute_library_digests, has_global_asm_items, is_const_fn_decl, qhash_bytes, qhash_u64, sift_down_spans, sort_spans_heapsort, span_less }
pub import module_checking.{ check_modules, check_modules_reporting, check_modules_with_detail, check_modules_with_queries }
import module_checking.{ check_modules_impl }
import opaque_results.{ check_opaque_results }

module declaration;

module checking;

module types;

module resolution;

module interface_solving;

pub module assembly;

pub module generics;

pub copy enum CheckPhase { CapturedFormat, Feature, Lex, Name, Type, Signature, Attribute, Macro, Constant, Parse, Limit, Unsafe, Ownership, Effects, Region, Assembly, Alignment }

pub copy enum CheckReason {
    Legacy, Unsupported, UnsupportedFeature, SeveralErrors, UnsupportedConstantExpression, NonConstCall,
    AmbiguousImport, UnsatisfiedInterface, ArraySize, UnsizedValue, ScalarMismatch,
    ConstantOverflow, RequiredConstantOverflow, GenericPrecheck, InvalidConstantInitializer,
    CapturedFormat, Lexical, NameResolution, TypeChecking, Signature, Attribute, Macro, ConstantEvaluation,
    Parse, LimitExceeded, UnsafeOperation, Ownership, Effects, Region, Assembly, Alignment,
    UnsupportedRequiredConstant, UnsupportedPointerCast, UnsupportedForeignCall, UnsupportedCallableValue,
    SyntaxIdentifier, SyntaxRoot, SyntaxErrors, ScalarAnnotation, ScalarSpelling, NominalPointee,
    GenericArrayDemand, GenericOutcomeDemand, GenericProductDemand, GenericEnumerationDemand,
    GenericMethodDemand, UnsupportedGenericArgument, UnsupportedGenericSliceArgument,
    UnsupportedGenericResult, UnsupportedGenericFailure, UnsupportedGenericCapture,
    MissingOwnerLibrary, MissingOwnerModule, MissingOwnerMethod, MissingOwnerSignature,
    AtomicTypeArgument, GenericApplicationDemand,
    InvalidCallableAnnotation, InvalidErasedInterface, InvalidGenericAliasApplication, InvalidGenericAliasParameters,
    InvalidLayoutRepresentation, InvalidNominalDeclaration, InvalidNominalParameters, InvalidOptionalPattern,
    InvalidOutcomeArguments, InvalidOutcomePattern, InvalidPatternLiteral, InvalidPatternRange, InvalidPatternShape,
    InvalidProductField, MissingGenericDefaultArgument, MissingGenericNominalArguments, MissingNominalTypeIdentity,
    NonCopyGenericField, OptionalCellTypeArgument, TupleDemand,
    UnsupportedAbstractDefaultMatch, UnsupportedAbstractDefaultResult, UnsupportedAbstractDefaultUnary,
    UnsupportedAbstractEnumDefault, UnsupportedAbstractEnumMethod, UnsupportedAbstractOptionalPattern,
    UnsupportedArrayArgument, UnsupportedArrayBranchResult, UnsupportedArrayElement, UnsupportedArrayExtent,
    UnsupportedArrayField, UnsupportedArrayLayout, UnsupportedArrayLengthExpression, UnsupportedArrayValue,
    UnsupportedAssociatedBound, UnsupportedAssociatedBoundTarget, UnsupportedAssociatedFamilyEnumeration,
    UnsupportedAssociatedFamilyProduct, UnsupportedAssociatedRequirementTarget, UnsupportedAsyncOutcome,
    UnsupportedBareInterfaceFunction, UnsupportedBareInterfaceParameter, UnsupportedBinaryDefaultExpression,
    UnsupportedBinaryDefaultField, UnsupportedBinaryDefaultLiteral, UnsupportedBinaryDefaultProduct,
    UnsupportedBinaryDefaultResult, UnsupportedBinaryOperation, UnsupportedBindingValue, UnsupportedBoolBitwise,
    UnsupportedBorrowPointee, UnsupportedBorrowedAlias, UnsupportedByteDescriptor, UnsupportedCLayoutOptionalPayload,
    UnsupportedCallBacking, UnsupportedCallCapture, UnsupportedCallConstructorType, UnsupportedCallInterfaceTarget,
    UnsupportedCallLayout, UnsupportedCallMaterialization, UnsupportedCallOperand, UnsupportedCallPointerType,
    UnsupportedCallShape, UnsupportedCallTarget, UnsupportedCallTypeName, UnsupportedCallableType,
    UnsupportedClosure, UnsupportedClosureParameter, UnsupportedClosureShape, UnsupportedConditionPattern,
    UnsupportedConstantType, UnsupportedConstructor, UnsupportedConstructorSignature, UnsupportedConstructorTarget,
    UnsupportedConsumingArgument, UnsupportedConsumingBound, UnsupportedConsumingClosure,
    UnsupportedConsumingDefaultArgument, UnsupportedConsumingDefaultBody, UnsupportedConsumingDefaultCall,
    UnsupportedConsumingDefaultConstructor, UnsupportedConsumingDefaultWrapper, UnsupportedConsumingFunctionReference,
    UnsupportedConsumingGenericBinder, UnsupportedConsumingGenericBody, UnsupportedConsumingGenericBound,
    UnsupportedConsumingGenericParameter, UnsupportedConsumingGenericResult, UnsupportedConsumingMethodShape,
    UnsupportedConsumingProductDemand, UnsupportedConsumingReceiver, UnsupportedConsumingResult,
    UnsupportedConsumingResultProduct, UnsupportedControlExpression, UnsupportedCopyPayload,
    UnsupportedDefaultScalarLiteral, UnsupportedDefaultSelfArgument, UnsupportedDependentProductAccess,
    UnsupportedEffectPayload, UnsupportedEnumCast, UnsupportedEnumDeclaration, UnsupportedEnumDiscriminantExpression,
    UnsupportedEnumGenericParameters, UnsupportedEnumPayload, UnsupportedEnumPayloadDiscriminant,
    UnsupportedEnumRepresentation, UnsupportedEnumValue, UnsupportedEnumVariant, UnsupportedEnumerationLayout,
    UnsupportedEnumerationSignature, UnsupportedErasedLayout, UnsupportedExplicitReceiverAccess,
    UnsupportedExtensionConstructor, UnsupportedExtensionOwner, UnsupportedExtensionPackage, UnsupportedFailureType,
    UnsupportedFamilyDefaultBody, UnsupportedFieldLayout, UnsupportedFieldType, UnsupportedFieldValue,
    UnsupportedForPattern, UnsupportedForRange, UnsupportedForeignAbi, UnsupportedForeignAttribute,
    UnsupportedForeignDeclaration, UnsupportedForeignFunctionSignature, UnsupportedForeignMember,
    UnsupportedForeignParameter, UnsupportedForeignRegionParameter, UnsupportedForeignStatic, UnsupportedForeignSymbol,
    UnsupportedFormatChoice, UnsupportedFormatMessage, UnsupportedFormatParameter, UnsupportedFormatProtocol,
    UnsupportedFormatValue, UnsupportedForwardDefaultArgument, UnsupportedForwardDefaultBody,
    UnsupportedForwardDefaultCall, UnsupportedForwardDefaultDiscard, UnsupportedForwardDefaultEnumConstructor,
    UnsupportedForwardDefaultEnumPayload, UnsupportedForwardDefaultEnumTarget, UnsupportedForwardDefaultReceiver,
    UnsupportedForwardDefaultResult, UnsupportedForwardDefaultTarget, UnsupportedFunctionParameter,
    UnsupportedFunctionRegionParameter, UnsupportedFunctionSignature, UnsupportedFunctionValue,
    UnsupportedGenericAnnotation, UnsupportedGenericApplication, UnsupportedGenericApplicationTarget,
    UnsupportedGenericAssignment, UnsupportedGenericBinary, UnsupportedGenericBinding, UnsupportedGenericBody,
    UnsupportedGenericBounds, UnsupportedGenericCall, UnsupportedGenericCallTarget, UnsupportedGenericCallbackTarget,
    UnsupportedGenericClosureCapture, UnsupportedGenericClosureDemand, UnsupportedGenericClosureEnvironment,
    UnsupportedGenericClosureMode, UnsupportedGenericClosureShape, UnsupportedGenericConstructor,
    UnsupportedGenericDefault, UnsupportedGenericEnumVariant, UnsupportedGenericEnumeration,
    UnsupportedGenericEnumerationDemand, UnsupportedGenericField, UnsupportedGenericFieldType, UnsupportedGenericFor,
    UnsupportedGenericIdentity, UnsupportedGenericImplicitReadCall, UnsupportedGenericIndex,
    UnsupportedGenericInterfaceArgument, UnsupportedGenericLayout, UnsupportedGenericLetElse, UnsupportedGenericLoop,
    UnsupportedGenericOptionalField, UnsupportedGenericOptionalPayload, UnsupportedGenericOutcome,
    UnsupportedGenericPattern, UnsupportedGenericPointer, UnsupportedGenericPointerArgument,
    UnsupportedGenericPointerLayout, UnsupportedGenericProduct, UnsupportedGenericProductDemand,
    UnsupportedGenericProjection, UnsupportedGenericReceiver, UnsupportedGenericRegionResult,
    UnsupportedGenericScalarMember, UnsupportedGenericSliceElement, UnsupportedGenericSpecializationParameter,
    UnsupportedGenericSpecializationSignature, UnsupportedGenericSpecializationSubstitution, UnsupportedGenericTuple,
    UnsupportedGenericTupleComponent, UnsupportedGenericTypeArgument, UnsupportedGenericTypeIdentity,
    UnsupportedGenericVariantType, UnsupportedIndex, UnsupportedInlineModule, UnsupportedInterfaceApplicationHead,
    UnsupportedInterfaceAssociatedType, UnsupportedInterfaceBound, UnsupportedInterfaceImplementation,
    UnsupportedInterfaceMethodAttribute, UnsupportedInterfaceMethodBody, UnsupportedInterfaceMethodConstraint,
    UnsupportedInterfaceMethodModifier, UnsupportedInterfaceMethodParameter, UnsupportedInterfaceMethodReceiver,
    UnsupportedInterfaceMethodResult, UnsupportedInterfaceMethodShape, UnsupportedInterfaceParameter,
    UnsupportedInterfaceReceiver, UnsupportedInterfaceType, UnsupportedInterfaceWitness, UnsupportedItemAttribute,
    UnsupportedIterable, UnsupportedIteratorShape, UnsupportedLayoutArgument, UnsupportedLoopControl,
    UnsupportedMacroOrigin, UnsupportedMacroTarget, UnsupportedMethodReceiver, UnsupportedModuleDeclaration,
    UnsupportedModuleTarget, UnsupportedMutableResult, UnsupportedNakedAssembly, UnsupportedNegativeExtensionMarker,
    UnsupportedNegativeExtensionShape, UnsupportedNestedOutcome, UnsupportedNestedScalarArray,
    UnsupportedNeverPayload, UnsupportedNominalApplication, UnsupportedNominalArray, UnsupportedNominalExtensionShape,
    UnsupportedNominalExtensionTarget, UnsupportedNominalLayout, UnsupportedOperator, UnsupportedOptionalArgument,
    UnsupportedOptionalCell, UnsupportedOptionalField, UnsupportedOptionalOperation, UnsupportedOptionalPattern,
    UnsupportedOptionalPayload, UnsupportedOptionalResult, UnsupportedOptionalType, UnsupportedOutcomePayload,
    UnsupportedOutcomeType, UnsupportedOwnedProduct, UnsupportedParameterAccess, UnsupportedParameterBinding,
    UnsupportedParameterDefault, UnsupportedPartitionPredicate, UnsupportedPattern, UnsupportedPatternBinding,
    UnsupportedPatternType, UnsupportedPlaceArgument, UnsupportedPointerField, UnsupportedPointerPointee,
    UnsupportedProductLayout, UnsupportedProductSignature, UnsupportedProductValue, UnsupportedRange,
    UnsupportedReadProduct, UnsupportedReceiverAccess, UnsupportedReceiverEnumeration, UnsupportedReceiverMethod,
    UnsupportedReceiverModifier, UnsupportedReceiverMove, UnsupportedReceiverProduct, UnsupportedReceiverShape,
    UnsupportedRegionBacking, UnsupportedRegionField, UnsupportedRegionLayout, UnsupportedRegionParameter,
    UnsupportedRegionSliceElement, UnsupportedRegionSource, UnsupportedRegionalIterator,
    UnsupportedRegionalWitnessMethods, UnsupportedScopedByteArgument, UnsupportedSliceBacking,
    UnsupportedSliceElement, UnsupportedSortKey, UnsupportedSourcedDefaultBody, UnsupportedTaggedExpression,
    UnsupportedTextBacking, UnsupportedTupleComponent, UnsupportedTupleMaterialization, UnsupportedTypeAnnotation,
    UnsupportedTypeApplication, UnsupportedTypeBinding, UnsupportedTypeComponent, UnsupportedTypeNode,
    UnsupportedTypePointer, UnsupportedUnwindEqualities, UnsupportedUnwindField, UnsupportedUnwindImplementation,
    UnsupportedUnwindProduct, UnsupportedUnwindTarget, UnsupportedValueExpression,
    UnsupportedWitnessAssociatedReceiver, UnsupportedWitnessAssociatedResult, UnsupportedWitnessCall,
    UnsupportedWitnessMethodBody, UnsupportedWitnessProductStorage, UnsupportedWitnessReceiverStorage,
    UnsupportedWitnessScalarStorage, GenericWitnessDemand, UnsupportedAssignmentOperator,
    UnsupportedAssignmentTarget, UnsupportedAwaitTarget, UnsupportedBindingShape, UnsupportedCallMethod,
    UnsupportedCaptureCall, UnsupportedCellPayload, UnsupportedCompoundAssignment, UnsupportedConstantValue,
    UnsupportedDeclarationShape, UnsupportedDeclarationVisibility, UnsupportedDefaultValue,
    UnsupportedFieldProjection, UnsupportedGenericArray, UnsupportedGenericArrayDemand, UnsupportedGenericCallable,
    UnsupportedGenericCallbackResult, UnsupportedGenericCast, UnsupportedGenericConstArray, UnsupportedGenericConstant,
    UnsupportedGenericConstructorField, UnsupportedGenericControlFlow, UnsupportedGenericEffect,
    UnsupportedGenericEffectPayload, UnsupportedGenericError, UnsupportedGenericFormat, UnsupportedGenericMethod,
    UnsupportedGenericMutableArgument, UnsupportedGenericOptional, UnsupportedGenericParameter,
    UnsupportedGenericPatternPayload, UnsupportedGenericReadonlyArgument, UnsupportedGenericRefCell,
    UnsupportedGenericRemap, UnsupportedGenericSlice, UnsupportedGenericUnary, UnsupportedGenericValue,
    UnsupportedGenericView, UnsupportedIndexedAssignment, UnsupportedIntegerLiteral, UnsupportedIntrinsic,
    UnsupportedIntrinsicOperand, UnsupportedIntrinsicTarget, UnsupportedLoanBinding, UnsupportedMatchAccess,
    UnsupportedModuleInput, UnsupportedPatternPayload, UnsupportedPatternScope, UnsupportedPatternShape,
    UnsupportedPlaceBinding, UnsupportedPointerCastTarget, UnsupportedPointerCreation, UnsupportedPointerMethod,
    UnsupportedRegionOrigin, UnsupportedStatement, UnsupportedStatementOwner, UnsupportedStaticStorage,
    UnsupportedTransmuteLayout, UnsupportedTransmuteOperand, UnsupportedTransmuteTarget,
    UnsupportedGenericObligation, UnsupportedGenericSignature,
    ImmutableReassignment, UninitializedBinding, MovedBinding, ReadConflict,
    ExclusiveConflict, MissingEntry, InvalidEntry, UnhandledEntryFailure,
    UnresolvedFunction, UnresolvedValue, UnknownField, UnknownLoopLabel,
    ImmutableStaticWrite, MutableStaticBorrow
}

extend CheckReason {
    pub fn is(other: CheckReason): bool { (self as u32) == (other as u32) }
}

pub copy type CheckError {
    pub phase: CheckPhase
    pub span: Span
    pub text: read Text from static
    pub reason: CheckReason
    pub related_span: Span?
}

extend CheckError {
    // The default keeps three-argument sites working; their phase supplies a typed fallback.
    // Known message-based decisions are centralized until their producers are converted.
    pub init(phase: CheckPhase, span: Span, read text: Text from static, reason: CheckReason = CheckReason.Legacy, related_span: Span? = none) {
        self.related_span = related_span
        self.phase = phase
        self.span = span
        self.reason = if reason.is(CheckReason.Legacy) { error_reporting.legacy_reason(phase, text) } else { reason }
        self.text = unsafe { read *core.ptr.from_ref(text) }
    }

    pub fn message(): read Text from static {
        unsafe { read *core.ptr.from_ref(self.text) }
    }

    pub fn with_related(path: Span?): CheckError {
        CheckError(self.phase, self.span, self.message(), self.reason, path)
    }

    pub fn at(span: Span): CheckError {
        CheckError(self.phase, span, self.message(), self.reason, self.related_span)
    }
}

// An error reported beside others: checking goes on past an error in one independent item
// (a function body, a constant), so each keeps the detail its own check left.
pub type ReportedError {
    pub error: CheckError
    pub detail: String
}

copy type TypeMismatch { span: Span; expected: ValueType; actual: ValueType }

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
    ConstantText(usize, Span), StaticScalar(usize), StaticAtomic(usize), StaticAggregate(usize), AtomicOrder(nylon_types.AtomicOrdering),
    AtomicLoad(NodeId), AtomicCompareExchange(NodeId), AtomicPointerOp(u8, NodeId),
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
    ConstructVariant(usize), PayloadPattern(usize, u32), PatternField(usize), ReadMatchPlace(NodeId), ArrayArgument(NodeId), ScopedArray(NodeId),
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
    pub field_names: List<List<u8>>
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
    pub static_values: List<List<(Scalar, u128)>>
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
    pub target: u8
}

extend SourceModule {
    pub fn target_facts(): nylon_types.target.Target { nylon_types.target.target_from_key(self.target) }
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
            NominalType.Interface(_) | NominalType.Alias(_) | NominalType.Text => throw unsupported_reason(span, CheckReason.NominalPointee)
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

copy enum ConstantType { Scalar(Scalar), StaticText(NodeId), StaticScalar(Scalar, usize), StaticAtomic(Scalar, usize), StaticOptionalCell(NodeId, usize), StaticProduct(NodeId, Span, usize?), Deferred(NodeId) }

copy type Constant { module_index: usize; initializer: NodeId; ty: ConstantType; visibility: ModuleVisibility; elements: ConstantArrayElements?; is_static: bool; mutable: bool }

extend ConstantType {
    fn value_type(): ValueType {
        match self {
            ConstantType.Scalar(scalar) | ConstantType.StaticScalar(scalar, _) => ValueType.Concrete(scalar),
            ConstantType.StaticText(_) => ValueType.Text(SliceBacking.Static),
            ConstantType.StaticAtomic(scalar, _) => ValueType.AtomicPlace(scalar),
            ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _, _) | ConstantType.Deferred(_) =>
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

type ProductApplications {
    indices: Map<(usize, usize, List<(usize, usize, usize)>), ProductId>
    pending: List<List<ProductHeader>>
    tuples: Map<List<u32>, ProductId>
    fields: List<(ProductId, usize)>
    enum_indices: Map<(usize, usize, List<(usize, usize, usize)>), EnumId>
    enum_pending: List<List<Enumeration>>
    enum_variants: List<(EnumId, usize)>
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

copy enum ArrayOperand { None, Index, ReadArgument }

type ProductState {
    fields: List<ProductField>
    layout: ObjectLayout?
    entered: bool
    value_eligible: bool
    read_eligible: bool
    region_field: usize?
}

pub copy type QueryStats {
    pub library_import_hits: usize
    pub library_function_hits: usize
    pub function_hits: usize
    pub instance_hits: usize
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

// How an argument becomes an erased view (port of bootstrap/semantics erasure coercions): erase a
// concrete place through a method table, or walk direct-parent tables for a superinterface upcast.
// `owner`: an owner coercion `Heap<T>` to `Heap<any I>` (source and target instances), erasing the
// payload pointer through `table`; see bootstrap/semantics/unsizing.cpp ownerUnsizeCoercion.
pub type ErasedArgument { pub upcast: NodeId?; pub path: List<usize>; pub table: nylon_types.ErasedTable?; pub owner: (ProductId, ProductId)? }
