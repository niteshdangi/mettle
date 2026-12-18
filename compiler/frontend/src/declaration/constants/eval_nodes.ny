import alloc.hash_map.Set
import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics }
import nylon_syntax.{ Kind, NodeId, NodeKind, SyntaxNode, byte_string, character_value }
import nylon_types.{ Scalar, TypeIdentity }
import super.super.super.{ source_file, Binding, BodyFacts, CheckError, CheckPhase, Constant, ConstantType, SourceModule, ValueType, child, floating_literal, integer, name, node, unsupported }
import super.{ EvalState, EvalValue, Value }
import super.arithmetic.{ overflow }
import super.eval_calls.{ eval_call, eval_enum_variant_fact }
import super.eval_expressions.{ eval_assign, eval_binary, eval_block, eval_cast, eval_constant, eval_field, eval_for, eval_if, eval_index, eval_loop, eval_match, eval_unary, eval_while }
import super.eval_patterns.{ bind_eval_pattern, match_eval_pattern }
import super.eval_places.{ product_field }
import super.eval_values.{ clone_eval, eval_bits }
import super.lookup.{ find_const_in_scope, resolve_env }
import super.super.super.error_reporting.{ same_error, unsupported_constant_expression }

fn eval_literal_node(read sources: List<SourceModule>, module_index: usize, item: SyntaxNode,
    has_fact: bool): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    match item.kind {
        NodeKind.Integer => {
            let (suffix, mag) = try integer(read bytes[item.span.begin as usize..item.span.end as usize], item.span)
            if let present(sc) = suffix { EvalValue.Bits(sc, mag) }
            else if !has_fact { EvalValue.OpenInt(mag) }
            else { EvalValue.Bits(Scalar.I32, mag) }
        },
        NodeKind.Floating => {
            let (sc, bits) = try floating_literal(read bytes[item.span.begin as usize..item.span.end as usize], none, item.span)
            EvalValue.Bits(sc, bits as u128)
        },
        NodeKind.Character | NodeKind.Byte => {
            let is_byte = item.kind.is(NodeKind.Byte)
            var diagnostics = Diagnostics()
            let present(code) = character_value(read bytes[item.span.begin as usize..item.span.end as usize],
                is_byte, item.span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            EvalValue.Bits(if is_byte { Scalar.U8 } else { Scalar.Char }, code as u128)
        },
        _ => {
            if parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) {
                var diagnostics = Diagnostics()
                let present(decoded) = take byte_string(read bytes[item.span.begin as usize..item.span.end as usize],
                    item.span, mut diagnostics) else {
                    throw CheckError(CheckPhase.Lex, item.span, "invalid constant byte literal")
                }
                EvalValue.Bytes(take decoded)
            } else {
                EvalValue.Text(module_index, item.span)
            }
        }
    }
}

fn eval_control_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    match item.kind {
        NodeKind.Capture => {
            let v = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            if returning.len() == 2usize {
                let err = returning.pop().or_panic()
                returning.clear()
                EvalValue.Outcome(false, alloc.vec.from_array([take err]))
            } else {
                EvalValue.Outcome(true, alloc.vec.from_array([take v]))
            }
        },
        NodeKind.Success => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Outcome(true, alloc.vec.from_array([take inner]))
        },
        NodeKind.Failure => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Outcome(false, alloc.vec.from_array([take inner]))
        },
        NodeKind.Throw => {
            let err = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            returning.clear()
            returning.push(EvalValue.Unit)
            returning.push(take err)
            EvalValue.Unit
        },
        NodeKind.Try => {
            let v = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            if returning.len() == 2usize { return EvalValue.Unit }
            match read v {
                EvalValue.Outcome(true, payload) => {
                    if payload.is_empty() { EvalValue.Unit } else { clone_eval(read payload[0usize]) }
                },
                EvalValue.Outcome(false, payload) => {
                    let err = if payload.is_empty() { EvalValue.Unit } else { clone_eval(read payload[0usize]) }
                    returning.clear()
                    returning.push(EvalValue.Unit)
                    returning.push(take err)
                    EvalValue.Unit
                },
                _ => clone_eval(read v)
            }
        },
        NodeKind.Present => {
            let inner = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            EvalValue.Optional(true, alloc.vec.from_array([take inner]))
        },
        NodeKind.Return => {
            let val = if item.children.begin == item.children.end { EvalValue.Unit }
                else {
                    try eval_node(sources, declarations, bodies, mut state,
                        const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
                }
            returning.clear()
            returning.push(clone_eval(read val))
            val
        },
        NodeKind.Continue => {
            if returning.is_empty() {
                returning.push(EvalValue.Unit)
                returning.push(EvalValue.Unit)
                returning.push(EvalValue.Unit)
                returning.push(EvalValue.Unit)
            }
            EvalValue.Unit
        },
        _ => {
            let val = if item.children.end > item.children.begin {
                try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            } else { EvalValue.Unit }
            if returning.is_empty() {
                returning.push(val)
                returning.push(EvalValue.Unit)
                returning.push(EvalValue.Unit)
            }
            EvalValue.Unit
        }
    }
}

fn eval_collection_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    match item.kind {
        NodeKind.Tuple => {
            if item.children.begin == item.children.end { return EvalValue.Unit }
            var elems = with_capacity<EvalValue>((item.children.end - item.children.begin) as usize)
            for pos in item.children.begin..item.children.end {
                elems.push(try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, parsed.children[pos as usize], mut env, mut returning, depth))
            }
            EvalValue.Tuple(take elems)
        },
        NodeKind.Array => {
            var elems = with_capacity<EvalValue>((item.children.end - item.children.begin) as usize)
            for pos in item.children.begin..item.children.end {
                elems.push(try eval_node(sources, declarations, bodies, mut state,
                    const_index, module_index, parsed.children[pos as usize], mut env, mut returning, depth))
            }
            EvalValue.Array(take elems)
        },
        _ => {
            let elem = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 0u32), mut env, mut returning, depth)
            let cnt_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, 1u32), mut env, mut returning, depth)
            let (_, count) = try eval_bits(read cnt_val, item.span)
            var elems = with_capacity<EvalValue>(count as usize)
            for _ in 0usize..(count as usize) {
                if state.steps == 0usize { throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget") }
                state.steps -= 1usize
                elems.push(clone_eval(read elem))
            }
            EvalValue.Array(take elems)
        }
    }
}

fn eval_name_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, fact_binding: Binding?, module_index: usize, item: SyntaxNode,
    read env: List<(List<u8>, EvalValue)>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let spelling = try name(bytes, parsed, item)
    if let present(slot) = resolve_env(env, spelling.as_slice()) {
        return clone_eval(read env[slot].1)
    }
    if let present(Binding.Constant(target)) = fact_binding {
        return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
    }
    if let present(target) = try find_const_in_scope(sources, declarations, module_index, spelling.as_slice()) {
        return try eval_constant(sources, declarations, bodies, mut state, target, item.span, depth)
    }
    throw CheckError(CheckPhase.Name, item.span, "unresolved constant value")
}

fn eval_binding_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let count = item.children.end - item.children.begin
    if count >= 2u32 {
        let last_id = child(parsed, item, count - 1u32)
        let last = node(parsed, last_id)
        if last.kind.is(NodeKind.LetElse) {
            if count < 3u32 { throw CheckError(CheckPhase.Constant, item.span, "let-else block did not diverge") }
            let init_val = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, item, count - 2u32), mut env, mut returning, depth)
            if !returning.is_empty() { return EvalValue.Unit }
            if try match_eval_pattern(sources, source, module_index, child(parsed, item, 0u32), read init_val, mut env) {
                return EvalValue.Unit
            }
            let _ = try eval_node(sources, declarations, bodies, mut state,
                const_index, module_index, child(parsed, last, 0u32), mut env, mut returning, depth)
            if returning.is_empty() { throw CheckError(CheckPhase.Constant, item.span, "let-else block did not diverge") }
            return EvalValue.Unit
        }
        let init_val = try eval_node(sources, declarations, bodies, mut state,
            const_index, module_index, last_id, mut env, mut returning, depth)
        if returning.is_empty() {
            try bind_eval_pattern(sources, source, module_index, child(parsed, item, 0u32), read init_val, mut env)
        }
    }
    EvalValue.Unit
}

fn eval_optional_field(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let base = try eval_node(sources, declarations, bodies, mut state, const_index, module_index,
        child(parsed, item, 0u32), mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    let member = node(parsed, child(parsed, item, 1u32))
    let spelling = try name(source.bytes.as_slice(), parsed, member)
    var value = take base
    loop {
        match take value {
            EvalValue.Optional(present_flag, payload) => {
                if !present_flag || payload.is_empty() { return EvalValue.Optional(false, List<EvalValue>()) }
                value = clone_eval(read payload[0usize])
            },
            other => {
                let field = try product_field(read other, spelling.as_slice(), member.span)
                return EvalValue.Optional(true, alloc.vec.from_array([take field]))
            }
        }
    }
}

fn eval_coalesce(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let parsed = read source_file(sources, module_index).syntax
    let left = try eval_node(sources, declarations, bodies, mut state, const_index, module_index,
        child(parsed, item, 0u32), mut env, mut returning, depth)
    if !returning.is_empty() { return EvalValue.Unit }
    match take left {
        EvalValue.Optional(present_flag, payload) => {
            if present_flag {
                if payload.is_empty() { return EvalValue.Unit }
                return clone_eval(read payload[0usize])
            }
            try eval_node(sources, declarations, bodies, mut state, const_index, module_index,
                child(parsed, item, 1u32), mut env, mut returning, depth)
        },
        _ => throw CheckError(CheckPhase.Type, item.span, "optional fallback requires an optional value")
    }
}

fn eval_other_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId, item: SyntaxNode,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    match item.kind {
        NodeKind.Capture | NodeKind.Success | NodeKind.Failure | NodeKind.Throw | NodeKind.Try | NodeKind.Present | NodeKind.Return | NodeKind.Break | NodeKind.Continue =>
            try eval_control_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Tuple | NodeKind.Array | NodeKind.Repeat =>
            try eval_collection_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Binding =>
            try eval_binding_node(sources, declarations, bodies, mut state,
                const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Field => try eval_field(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Index => try eval_index(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Coalesce => try eval_coalesce(sources, declarations, bodies, mut state, const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.OptionalField => try eval_optional_field(sources, declarations, bodies, mut state, const_index, module_index, item, mut env, mut returning, depth),
        NodeKind.Unary => try eval_unary(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Cast => try eval_cast(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Assign => try eval_assign(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.While => try eval_while(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Loop => try eval_loop(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.For => try eval_for(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        NodeKind.Match => try eval_match(sources, declarations, bodies, mut state, const_index, module_index, id, mut env, mut returning, depth),
        _ => throw unsupported_constant_expression(item.span)
    }
}

pub parent fn eval_node(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): EvalValue throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    var cur_id = id
    var item = node(parsed, cur_id)
    while item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.DefaultValue) || item.kind.is(NodeKind.Unsafe) {
        if state.steps == 0usize {
            throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget")
        }
        state.steps -= 1usize
        cur_id = child(parsed, item, 0u32)
        item = node(parsed, cur_id)
    }
    if state.steps == 0usize {
        throw CheckError(CheckPhase.Limit, item.span, "constant evaluation exceeded the step budget")
    }
    state.steps -= 1usize
    let fact_opt = if let present(ci) = const_index, ci < bodies.len() {
        bodies[ci].expression(cur_id)
    } else { none }
    if let present(fact) = fact_opt {
        if let present(bits) = fact.integer {
            return EvalValue.Bits(fact.scalar.or(Scalar.I32), bits)
        }
        if let present(Binding.TypeIdentity(identity)) = fact.binding {
            return EvalValue.Identity(identity)
        }
        if let present(Binding.EnumVariant(bits)) = fact.binding {
            return try eval_enum_variant_fact(sources, module_index, item, fact.enumeration, bits)
        }
    }
    match item.kind {
        NodeKind.Unit => EvalValue.Unit,
        NodeKind.Boolean => EvalValue.Bits(Scalar.Bool, (source.bytes.as_slice()[item.span.begin as usize] == b't') as u128),
        NodeKind.None => EvalValue.Optional(false, List<EvalValue>()),
        NodeKind.Integer | NodeKind.Floating | NodeKind.Character | NodeKind.Byte | NodeKind.Text =>
            try eval_literal_node(sources, module_index, item, fact_opt.is_present()),
        NodeKind.Name => {
            let binding = if let present(fact) = fact_opt { fact.binding } else { none }
            try eval_name_node(sources, declarations, bodies, mut state, binding, module_index, item, env, depth)
        },
        NodeKind.Binary => try eval_binary(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.Block => try eval_block(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.If => try eval_if(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        NodeKind.Call => try eval_call(sources, declarations, bodies, mut state, const_index, module_index, cur_id, mut env, mut returning, depth),
        _ => try eval_other_node(sources, declarations, bodies, mut state, const_index, module_index, cur_id, item, mut env, mut returning, depth)
    }
}

// Evaluates every constant. Without `recover` the first failure is thrown. With `recover` a constant
// whose evaluation fails leaves its error in `errors` and no value; the others are still evaluated,
// so each independent failure is reported.
pub fn evaluate(read sources: List<SourceModule>, read declarations: List<Constant>,
    read bodies: List<BodyFacts>, recover: bool, mut errors: List<CheckError>): List<Value?> throws CheckError {
    var values = with_capacity<Value?>(declarations.len())
    var eval_cache = with_capacity<EvalValue?>(declarations.len())
    var visiting = List<bool>()
    visiting.resize(declarations.len(), false)
    for _ in 0usize..declarations.len() {
        values.push(none)
        eval_cache.push(none)
    }
    var state = EvalState(take values, take eval_cache, take visiting, 2000000usize, false, List<(List<u8>, List<u8>)>())
    for index in 0usize..declarations.len() {
        state.steps = 2000000usize
        if state.eval_cache[index].as_view().is_present() { continue }
        let declaration = declarations[index]
        if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = declaration.ty { continue }
        let span = node(source_file(sources, declaration.module_index).syntax, declaration.initializer).span
        if !recover {
            if let ConstantType.StaticProduct(_, _, _) = declaration.ty {
                if let failure(err) = capture eval_constant(sources, declarations, bodies, mut state, index, span, 0usize) {
                    for vi in 0usize..state.visiting.len() { state.visiting[vi] = false }
                    if let CheckPhase.Constant | CheckPhase.Limit = err.phase { throw err }
                }
                continue
            }
            let _ = try eval_constant(sources, declarations, bodies, mut state, index, span, 0usize)
            continue
        }
        let static_product = if let ConstantType.StaticProduct(_, _, _) = declaration.ty { true } else { false }
        if let failure(err) = capture eval_constant(sources, declarations, bodies, mut state, index, span, 0usize) {
            // Leave no state of the failed evaluation behind for the next constant.
            for vi in 0usize..state.visiting.len() { state.visiting[vi] = false }
            state.panic_direct = false
            state.type_env.clear()
            let shown = !static_product || (if let CheckPhase.Constant | CheckPhase.Limit = err.phase { true } else { false })
            // A constant that reaches an earlier failed one fails with that same error.
            var repeated = false
            for ei in 0usize..errors.len() {
                let earlier = errors[ei]
                if same_error(earlier, err) { repeated = true }
            }
            if shown && !repeated { errors.push(err) }
        }
    }
    take state.values
}

internal fn scalar_expression<region r>(read context: super.super.super.Context<region r>, root: NodeId,
    scalar: Scalar): u128 throws CheckError {
    let checked_res = capture super.super.super.checking.body_checking.check_body(context, root, ValueType.Concrete(scalar), true, false)
    let facts = match take checked_res {
        success(checked) => {
            let super.super.super.CheckedDefinition.Body(f, _, _) = take checked else {
                throw CheckError(CheckPhase.Feature, node(context.source.syntax, root).span,
                    "required constant expression did not produce a checked value")
            }
            take f
        },
        failure(err) => {
            if err.reason.is(super.super.super.CheckReason.UnsupportedConstantExpression) {
                BodyFacts(List<super.super.super.ClosureCapture>(), 0usize, List<super.super.super.Expression?>(),
                    alloc.hash_map.Map<u32, super.super.super.MutArgument>(), alloc.hash_map.Map<u32, super.super.super.ErasedArgument>(),
                    Set<usize>(), Set<usize>(), Set<(bool, usize)>(), List<(usize, nylon_types.ScalarArray)>(), List<(usize, ValueType)>(), none)
            } else { throw err }
        }
    }
    var bodies = with_capacity<BodyFacts>(context.constants.len() + 1usize)
    var values = with_capacity<Value?>(context.constants.len())
    var cache = with_capacity<EvalValue?>(context.constants.len())
    var visiting = List<bool>()
    visiting.resize(context.constants.len(), false)
    for _ in 0usize..context.constants.len() {
        bodies.push(BodyFacts(List<super.super.super.ClosureCapture>(), 0usize, List<super.super.super.Expression?>(), alloc.hash_map.Map<u32, super.super.super.MutArgument>(), alloc.hash_map.Map<u32, super.super.super.ErasedArgument>(),
            Set<usize>(), Set<usize>(), Set<(bool, usize)>(), List<(usize, nylon_types.ScalarArray)>(), List<(usize, ValueType)>(), none))
        values.push(none)
        cache.push(none)
    }
    bodies.push(take facts)
    var pending = List<usize>()
    pending.push(context.constants.len())
    var checked_constants = Set<usize>()
    while let present(current) = pending.pop() {
        var dependencies = List<usize>()
        for expression in bodies[current].expressions.as_slice() {
            if let present(fact) = expression, let present(Binding.Constant(target)) = fact.binding {
                let key = target
                if checked_constants.insert(key) { dependencies.push(target) }
            }
        }
        for target in dependencies.as_slice() {
            let declaration = context.constants[target]
            let empty = List<super.super.super.GenericArgument>()
            let owner = declaration.module_index
            let definition = super.super.super.Context(source_file(context.sources, owner), context.sources,
                super.super.super.FunctionId(owner, 0usize), context.declarations, context.layouts, context.constants,
                read context.package_mounts[context.sources[owner].package_index], context.package_mounts,
                context.libraries, empty.as_slice(), context.tuples, context.types)
            let expected = match declaration.ty {
                ConstantType.Scalar(value) | ConstantType.StaticScalar(value, _) => ValueType.Concrete(value),
                ConstantType.StaticText(_) => ValueType.Text(nylon_types.SliceBacking.Static),
                ConstantType.Deferred(annotation) | ConstantType.StaticProduct(annotation, _, _) => {
                    let ann = node(definition.source.syntax, annotation)
                    let dt = try super.super.super.types.nominal_types.signature_type(context.types.store, context.sources,
                        context.declarations, context.layouts, read context.package_mounts[context.sources[owner].package_index],
                        context.libraries, owner, ann, true, true, false, true)
                    ValueType.from_data(context.types.store, dt)
                },
                _ => { throw CheckError(CheckPhase.Feature, node(context.source.syntax, root).span,
                    "required constant expression cannot use this static storage") }
            }
            let dependency = take try super.super.super.checking.body_checking.check_body(definition, declaration.initializer,
                expected, true, false)
            let super.super.super.CheckedDefinition.Body(checked_facts, _, _) = take dependency else {
                throw CheckError(CheckPhase.Feature, node(definition.source.syntax, declaration.initializer).span,
                    "required constant initializer did not produce a checked value")
            }
            bodies[target] = take checked_facts
            pending.push(target)
        }
    }
    var env = List<(List<u8>, EvalValue)>()
    var returning = List<EvalValue>()
    var state = EvalState(take values, take cache, take visiting, 2000000usize, false, List<(List<u8>, List<u8>)>())
    let value = match take capture eval_node(context.sources, context.constants, bodies, mut state,
        present(context.constants.len()), context.owner.module_index, root, mut env, mut returning, 0usize) {
        success(value) => take value,
        failure(error) => {
            if let CheckPhase.Constant = error.phase {
                if error.reason.is(super.super.super.CheckReason.RequiredConstantOverflow) {
                    throw CheckError(CheckPhase.Type, error.span, "required integer constant overflows", error.reason)
                }
                throw CheckError(CheckPhase.Type, error.span, error.message(), error.reason)
            }
            throw error
        }
    }
    let (actual, bits) = try eval_bits(read value, node(context.source.syntax, root).span)
    if !actual.is(scalar) {
        throw CheckError(CheckPhase.Type, node(context.source.syntax, root).span, "const argument does not match its declared type")
    }
    bits
}
