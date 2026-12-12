import alloc.hash_map.{ Map, new as map_new }
import alloc.vec.{ List, new }
import mettle_foundation.{ Phase, Span }
import super.parser.parse
import super.token.{ Kind, reference_kind }
import super.tree.{ NodeKind, Parsed, SyntaxNode }

pub type InspectionToken { pub kind: u32; pub text: List<u8>; pub span: Span }
pub type InspectionNode {
    pub kind: u32
    pub text: List<u8>
    pub loop_label: List<u8>
    pub span: Span
    pub semicolon: bool
    pub children: List<usize>
}
pub type InspectionFunction { pub name: List<u8>; pub receiver_mode: List<u8>; pub body: usize }
pub type InspectionAlias { pub name: List<u8>; pub target: List<u8> }
pub type InspectionField { pub name: List<u8>; pub annotation: List<u8> }
pub type InspectionProduct { pub name: List<u8>; pub copy_requested: bool; pub fields: List<InspectionField> }
pub type Inspection {
    pub tokens: List<InspectionToken>
    pub nodes: List<InspectionNode>
    pub functions: List<InspectionFunction>
    pub aliases: List<InspectionAlias>
    pub products: List<InspectionProduct>
}
pub copy enum InspectionError { InvalidTree, Unsupported(NodeKind, Span) }

enum ExpressionWork {
    Visit(SyntaxNode),
    ConditionClause(SyntaxNode),
    FinishAwait(SyntaxNode),
    FinishOwner(SyntaxNode),
    FinishInterpolation(SyntaxNode, usize),
    Finish(SyntaxNode, InspectionNode, usize),
    GenericSpan(SyntaxNode)
}

type DeferredMethod { node: SyntaxNode; prefix: List<u8>; default_receiver: List<u8> }

type Projector<region r> {
    bytes: read [u8] from r
    tree: read Parsed from r
    result: Inspection
    await_ids: Map<u32, u32>
    extension_count: usize
    product_methods: List<DeferredMethod>
    interface_methods: List<DeferredMethod>
    extension_methods: List<DeferredMethod>
}

extend<region r> Projector<region r> {
    fn child(node: SyntaxNode, index: usize): SyntaxNode {
        self.tree.nodes[self.tree.children[node.children.begin as usize + index].index as usize]
    }
    fn spelling(span: Span): List<u8> { self.bytes[span.begin as usize..span.end as usize].to_vec() }
    fn name(node: SyntaxNode): List<u8> {
        let token = self.tree.tokens[node.tokens.begin as usize]
        let trim = if token.kind.is(Kind.QuotedWord) { 1usize } else { 0usize }
        self.bytes[node.span.begin as usize + trim..node.span.end as usize - trim].to_vec()
    }
    fn operation(node: SyntaxNode): Span {
        let index = match node.operation { present(index) => index, none => node.tokens.begin }
        self.tree.tokens[index as usize].span
    }
    fn throws_body(node: SyntaxNode): bool {
        for index in 0usize..count(node) - 1usize {
            if self.child(node, index).kind.is(NodeKind.TypeEffect) { return true }
        }
        false
    }
    fn function_keyword(name: SyntaxNode): Span {
        var index = name.tokens.begin as usize
        loop {
            index -= 1usize
            let token = self.tree.tokens[index]
            if token.kind.is(Kind.Word) { return token.span }
        }
    }
    fn type_name(node: SyntaxNode): List<u8> throws InspectionError {
        match node.kind {
            NodeKind.TypeName => {
                var name = new<u8>()
                for index in 0usize..count(node) {
                    if index != 0usize { name.extend_from_slice("::".as_bytes()) }
                    let segment = self.name(self.child(node, index))
                    name.extend_from_slice(segment.as_slice())
                }
                name
            },
            NodeKind.TypeGroup | NodeKind.TypeApply | NodeKind.TypeSources | NodeKind.TypeFor => try self.type_name(self.child(node, if node.kind.is(NodeKind.TypeFor) { 1usize } else { 0usize })),
            NodeKind.TypePointer => self.spelling(self.operation(node)),
            NodeKind.TypeProjection => {
                var index = count(node) - 1usize
                if self.child(node, index).kind.is(NodeKind.TypeArguments) { index -= 1 }
                self.name(self.child(node, index))
            },
            NodeKind.TypeTuple | NodeKind.TypeSlice | NodeKind.TypeArray | NodeKind.TypeOwner | NodeKind.TypePinned | NodeKind.TypeBorrow | NodeKind.TypeOptional | NodeKind.TypeOutcome | NodeKind.TypeErased | NodeKind.TypeOpaque | NodeKind.TypeCallable => new<u8>(),
            NodeKind.Error => new<u8>(),
            _ => throw InspectionError.Unsupported(node.kind, node.span)
        }
    }
    mut fn expression(node: SyntaxNode): usize throws InspectionError {
        var work = new<ExpressionWork>()
        var completed = new<usize>()
        work.push(ExpressionWork.Visit(node))
        loop {
            let popped = work.pop()
            let present(step) = take popped else { break }
            match take step {
                ExpressionWork.Visit(next) => { try self.schedule_expression(next, completed.len(), mut work) },
                ExpressionWork.ConditionClause(clause) => {
                    let span = self.tree.tokens[clause.tokens.begin as usize].span
                    let view = InspectionNode(39u32, new<u8>(), new<u8>(), span, false, new<usize>())
                    work.push(ExpressionWork.Finish(clause, take view, completed.len()))
                    let value = if clause.kind.is(NodeKind.Condition) { self.child(clause, 1usize) } else { clause }
                    work.push(ExpressionWork.Visit(value))
                },
                ExpressionWork.FinishAwait(awaited) => {
                    let operand = completed.pop().or_panic()
                    let id = self.await_view(awaited, operand)
                    completed.push(take id)
                },
                ExpressionWork.FinishOwner(owner) => {
                    let operand = completed.pop().or_panic()
                    let id = self.finish_owner(owner, operand)
                    completed.push(take id)
                },
                ExpressionWork.FinishInterpolation(interpolation, mark) => {
                    let id = self.finish_interpolation(interpolation, read completed.as_slice()[mark..completed.len()])
                    completed.truncate(mark)
                    completed.push(take id)
                },
                ExpressionWork.Finish(native, view, mark) => {
                    var finished = take view
                    finished.children.extend_from_slice(read completed.as_slice()[mark..completed.len()])
                    completed.truncate(mark)
                    let id = self.finish_expression(native, take finished)
                    completed.push(take id)
                },
                ExpressionWork.GenericSpan(generic) => {
                    let id = completed[completed.len() - 1usize]
                    self.result.nodes[id].span.end = generic.span.end
                    self.result.nodes[id].semicolon = generic.semicolon
                }
            }
        }
        completed[0usize]
    }
    fn schedule_expression(node: SyntaxNode, mark: usize, mut work: List<ExpressionWork>): Unit throws InspectionError {
        let kind = match node.kind {
            NodeKind.Integer => 0u32, NodeKind.Boolean => 1u32, NodeKind.Unit => 2u32,
            NodeKind.Name | NodeKind.Projection | NodeKind.TypeProjection => 3u32,
            NodeKind.Group => 4u32, NodeKind.Unary => 5u32, NodeKind.Binary => 6u32,
            NodeKind.Call => 7u32, NodeKind.Block => 8u32, NodeKind.If => 9u32,
            NodeKind.Binding => 10u32, NodeKind.Assign => 11u32, NodeKind.Return => 12u32,
            NodeKind.While => 13u32, NodeKind.Loop => 14u32, NodeKind.Break => 15u32,
            NodeKind.Continue => 16u32, NodeKind.Field | NodeKind.OptionalField => 17u32,
            NodeKind.None => 18u32, NodeKind.Present | NodeKind.Success | NodeKind.Failure => 19u32,
            NodeKind.Match => 20u32, NodeKind.Arm => 21u32,
            NodeKind.Throw => 22u32, NodeKind.Try => 23u32, NodeKind.Capture => 24u32,
            NodeKind.Tuple => 25u32, NodeKind.Array | NodeKind.Repeat => 26u32,
            NodeKind.Index => 27u32, NodeKind.Range => 28u32, NodeKind.For => 29u32,
            NodeKind.Coalesce => 30u32, NodeKind.Character | NodeKind.Byte => 31u32,
            NodeKind.Text => 32u32, NodeKind.Closure => 33u32, NodeKind.Floating => 34u32, NodeKind.Cast => 35u32,
            NodeKind.Unsafe => 36u32, NodeKind.Assembly => 37u32, NodeKind.Conditions => 40u32,
            NodeKind.Await => {
                work.push(ExpressionWork.FinishAwait(node))
                work.push(ExpressionWork.Visit(self.child(node, 0usize)))
                return
            },
            NodeKind.Owner => {
                work.push(ExpressionWork.FinishOwner(node))
                // Owner construction is shaped like a call: [owner keywords, Arguments(operand)].
                work.push(ExpressionWork.Visit(self.child(self.child(node, 1usize), 0usize)))
                return
            },
            NodeKind.Interpolation => {
                work.push(ExpressionWork.FinishInterpolation(node, mark))
                var index = count(node)
                while index > 0usize {
                    index -= 1usize
                    let part = self.child(node, index)
                    if part.kind.is(NodeKind.FormatHole) && count(part) != 0usize {
                        work.push(ExpressionWork.Visit(self.child(part, 0usize)))
                    }
                }
                return
            },
            NodeKind.GenericApply => {
                work.push(ExpressionWork.GenericSpan(node))
                work.push(ExpressionWork.Visit(self.child(node, 0usize)))
                return
            },
            _ => throw InspectionError.Unsupported(node.kind, node.span)
        }
        var view = InspectionNode(kind, new<u8>(), new<u8>(), node.span, node.semicolon, new<usize>())
        var first = 0usize
        var last = count(node)
        match node.kind {
            NodeKind.Name => { view.text = self.name(node) },
            NodeKind.Integer | NodeKind.Floating | NodeKind.Boolean | NodeKind.Character | NodeKind.Byte | NodeKind.Text => { view.text = self.spelling(node.span) },
            NodeKind.Unary | NodeKind.Binary | NodeKind.Coalesce | NodeKind.Assign | NodeKind.Present | NodeKind.Success | NodeKind.Failure => { view.text = self.spelling(self.operation(node)) },
            NodeKind.Match => {
                view.text = if node.operation.is_present() { self.spelling(self.operation(node)) } else { "read".as_bytes().to_vec() }
            },
            NodeKind.Arm | NodeKind.Conditions => {
                view.span = self.tree.tokens[node.tokens.begin as usize].span
                if node.kind.is(NodeKind.Arm) { first = 1usize }
            },
            NodeKind.Closure => {
                view.span = self.tree.tokens[node.tokens.begin as usize].span
                first = last - 1usize
            },
            NodeKind.Range => {
                let operation = self.operation(node)
                view.text = self.spelling(operation)
            },
            NodeKind.Cast => { last = 1usize },
            NodeKind.Field | NodeKind.OptionalField => {
                view.text = self.name(self.child(node, 1usize))
                last = 1usize
                let base = self.child(node, 0usize)
                if node.kind.is(NodeKind.Field) && base.kind.is(NodeKind.GenericApply) {
                    let owner = self.child(base, 0usize)
                    if owner.kind.is(NodeKind.Name) {
                        var qualified = self.name(owner)
                        qualified.extend_from_slice("::".as_bytes())
                        qualified.extend_from_slice(view.text.as_slice())
                        view.kind = 3u32
                        view.text = take qualified
                        last = 0usize
                    }
                }
            },
            NodeKind.Projection | NodeKind.TypeProjection => {
                if self.child(node, last - 1usize).kind.is(NodeKind.TypeArguments) { last -= 1 }
                view.text = self.name(self.child(node, last - 1usize))
                last = 0usize
            },
            NodeKind.Binding => {
                let pattern = self.child(node, 0usize)
                view.text = if pattern.kind.is(NodeKind.Name) || pattern.kind.is(NodeKind.PatternWildcard) {
                    self.name(pattern)
                } else { "<pattern>".as_bytes().to_vec() }
                first = 1usize
                if first < last {
                    let next = self.child(node, first)
                    if is_type(next.kind) { first += 1 }
                }
                if first == last { view.span.end = self.operation(node).end }
            },
            NodeKind.While | NodeKind.Loop | NodeKind.For | NodeKind.Break | NodeKind.Continue => {
                if first < last {
                    let loop_label = self.child(node, first)
                    if loop_label.kind.is(NodeKind.Label) { view.loop_label = self.name(self.child(loop_label, 0usize)); first += 1 }
                }
                if node.kind.is(NodeKind.For) { first += 1 }
            },
            _ => {}
        }
        work.push(ExpressionWork.Finish(node, take view, mark))
        var index = last
        while index > first {
            index -= 1
            let child = self.child(node, index)
            if node.kind.is(NodeKind.Block) && child.kind.is(NodeKind.Error) {
                continue
            } else if node.kind.is(NodeKind.Assembly) {
                if child.kind.is(NodeKind.AssemblyOperand) {
                    var part_index = count(child)
                    while part_index != 0usize {
                        part_index -= 1
                        let part = self.child(child, part_index)
                        if !part.kind.is(NodeKind.Name) && !part.kind.is(NodeKind.AssemblyRegister) && !part.kind.is(NodeKind.AssemblyDiscard) {
                            work.push(ExpressionWork.Visit(part))
                        }
                    }
                }
            } else if node.kind.is(NodeKind.Conditions) {
                work.push(ExpressionWork.ConditionClause(child))
            } else if child.kind.is(NodeKind.Arguments) {
                var argument_index = count(child)
                while argument_index != 0usize {
                    argument_index -= 1
                    let argument = self.child(child, argument_index)
                    let value = if argument.kind.is(NodeKind.NamedArgument) { self.child(argument, 1usize) } else { argument }
                    work.push(ExpressionWork.Visit(value))
                }
            } else if child.kind.is(NodeKind.LetElse) || child.kind.is(NodeKind.Guard) {
                work.push(ExpressionWork.Visit(self.child(child, 0usize)))
            } else {
                let value = if child.kind.is(NodeKind.Conditions) && count(child) == 1usize {
                    let condition = self.child(child, 0usize)
                    self.child(condition, count(condition) - 1usize)
                } else { child }
                work.push(ExpressionWork.Visit(value))
            }
        }
    }
    mut fn finish_expression(node: SyntaxNode, take view: InspectionNode): usize {
        var view = take view
        if view.kind == 21u32 || view.kind == 39u32 || view.kind == 40u32 || node.kind.is(NodeKind.Closure) {
            for child in view.children.as_slice() {
                let end = self.result.nodes[child].span.end
                if view.span.end < end { view.span.end = end }
            }
        } else if node.kind.is(NodeKind.Cast) || (node.kind.is(NodeKind.Block) && node.operation.is_present()) {
            let child = view.children[0usize]
            view.span = self.result.nodes[child].span
        } else if !view.children.is_empty() && (node.kind.is(NodeKind.Unary) || node.kind.is(NodeKind.Binary) ||
            node.kind.is(NodeKind.Coalesce) || node.kind.is(NodeKind.Range) || node.kind.is(NodeKind.Assign) ||
            node.kind.is(NodeKind.Binding) || node.kind.is(NodeKind.Return) || node.kind.is(NodeKind.Break) ||
            node.kind.is(NodeKind.Throw) || node.kind.is(NodeKind.Try) || node.kind.is(NodeKind.Capture)) {
            let last_child = view.children[view.children.len() - 1usize]
            view.span.end = self.result.nodes[last_child].span.end
        }
        if node.kind.is(NodeKind.Closure) && self.child(node, 0usize).kind.is(NodeKind.Modifier) {
            let prefix = self.child(node, 0usize)
            if self.spelling(self.operation(prefix)) == "async".as_bytes() {
                let body = view.children[0usize]
                if node.operation.is_none() {
                    let call = self.coroutine(self.operation(prefix), body, false)
                    self.result.nodes[call].semicolon = view.semicolon
                    return call
                }
                let wrapped = self.coroutine_block(self.operation(prefix), body, self.throws_body(node))
                view.children[0usize] = wrapped
            }
        }
        let id = self.result.nodes.len()
        self.result.nodes.push(take view)
        id
    }
    mut fn synthetic(kind: u32, span: Span, read text: [u8], read children: [usize]): usize {
        let id = self.result.nodes.len()
        self.result.nodes.push(InspectionNode(kind, text.to_vec(), new<u8>(), span, false, children.to_vec()))
        id
    }
    mut fn finish_owner(node: SyntaxNode, operand: usize): usize {
        // child 0 is one Modifier node over the owner keywords (`pinned`? then `heap`, `shared`, `weak`, or `local shared`).
        let keywords = self.child(node, 0usize)
        let first_mod = self.spelling(self.operation(keywords))
        let is_pinned = first_mod == "pinned".as_bytes()
        let op_span = self.tree.tokens[(keywords.tokens.end - 1u32) as usize].span
        var local_owner = false
        for index in keywords.tokens.begin..keywords.tokens.end {
            if self.spelling(self.tree.tokens[index as usize].span) == "local".as_bytes() { local_owner = true }
        }
        let kind_bytes = if local_owner { "local".as_bytes().to_vec() } else { self.spelling(op_span) }
        let operand_end = self.result.nodes[operand].span.end
        let call_span = Span(op_span.source, op_span.begin, if op_span.end > operand_end { op_span.end } else { operand_end })
        let empty = "".as_bytes()
        let no_children = [0usize; 0]
        let call = if kind_bytes == "weak".as_bytes() {
            let member = self.synthetic(17u32, call_span, "downgrade".as_bytes(), [operand])
            self.synthetic(7u32, call_span, empty, [member])
        } else {
            var ctor = new<u8>()
            if kind_bytes == "heap".as_bytes() { ctor.extend_from_slice("alloc::boxed::".as_bytes()) }
            else if kind_bytes == "shared".as_bytes() { ctor.extend_from_slice("alloc::arc::".as_bytes()) }
            else { ctor.extend_from_slice("alloc::rc::".as_bytes()) }
            if is_pinned { ctor.extend_from_slice("pin".as_bytes()) } else { ctor.extend_from_slice("new".as_bytes()) }
            let callee = self.synthetic(3u32, op_span, ctor.as_slice(), no_children)
            self.synthetic(7u32, call_span, empty, [callee, operand])
        }
        self.result.nodes[call].semicolon = node.semicolon
        call
    }
    mut fn make_format_text(read raw: [u8], span: Span): usize {
        var quoted = new<u8>()
        quoted.push(b'"')
        quoted.extend_from_slice(raw)
        quoted.push(b'"')
        let no_children = [0usize; 0]
        self.synthetic(32u32, span, quoted.as_slice(), no_children)
    }
    mut fn finish_interpolation(node: SyntaxNode, read holes: [usize]): usize {
        let open_span = self.tree.tokens[node.tokens.begin as usize].span
        var piece_texts = new<List<u8>>()
        var piece_spans = new<Span>()
        var cur_text = new<u8>()
        var cur_span = Span(open_span.source, open_span.end, open_span.end)
        for index in 0usize..count(node) {
            let part = self.child(node, index)
            if part.kind.is(NodeKind.FormatPiece) {
                cur_text = format_piece_text(read self.bytes[part.span.begin as usize..part.span.end as usize])
                cur_span = part.span
            } else if part.kind.is(NodeKind.FormatHole) && count(part) != 0usize {
                piece_texts.push(take cur_text)
                piece_spans.push(cur_span)
                cur_text = new<u8>()
                cur_span = Span(part.span.source, part.span.end, part.span.end)
            }
        }
        piece_texts.push(take cur_text)
        piece_spans.push(cur_span)
        let full_span = node.span
        let empty = "".as_bytes()
        let no_children = [0usize; 0]
        let result = if holes.is_empty() {
            let tail = self.make_format_text(piece_texts[0usize].as_slice(), piece_spans[0usize])
            let callee = self.synthetic(3u32, full_span, "core::fmt::literal".as_bytes(), no_children)
            self.synthetic(7u32, full_span, empty, [callee, tail])
        } else {
            var fields = new<usize>()
            for i in 0usize..holes.len() {
                let hole_id = holes[i]
                let hole_span = self.result.nodes[hole_id].span
                let piece_span = piece_spans[i]
                let piece_id = self.make_format_text(piece_texts[i].as_slice(), piece_span)
                let field_callee = self.synthetic(3u32, hole_span, "core::fmt::field".as_bytes(), no_children)
                let field_end = if hole_span.end > piece_span.end { hole_span.end } else { piece_span.end }
                let field_span = Span(hole_span.source, hole_span.begin, field_end)
                let field_call = self.synthetic(7u32, field_span, empty, [field_callee, hole_id, piece_id])
                self.result.nodes[field_call].loop_label = "f-string-internal".as_bytes().to_vec()
                fields.push(field_call)
            }
            let last_index = piece_texts.len() - 1usize
            let tail = self.make_format_text(piece_texts[last_index].as_slice(), piece_spans[last_index])
            let array = self.synthetic(26u32, full_span, empty, fields.as_slice())
            let view = self.synthetic(5u32, full_span, "read".as_bytes(), [array])
            let callee = self.synthetic(3u32, full_span, "core::fmt::message".as_bytes(), no_children)
            self.synthetic(7u32, full_span, empty, [callee, view, tail])
        }
        self.result.nodes[result].loop_label = "f-string".as_bytes().to_vec()
        self.result.nodes[result].semicolon = node.semicolon
        result
    }
    mut fn coroutine(span: Span, body: usize, throwing: bool): usize {
        let full_span = Span(span.source, span.begin, self.result.nodes[body].span.end)
        let callee = if throwing { "core::future::throwing_coroutine" } else { "core::future::coroutine" }
        let name = self.synthetic(3u32, span, callee.as_bytes(), [0usize; 0])
        let closure = self.synthetic(33u32, full_span, "coroutine".as_bytes(), [body])
        self.synthetic(7u32, full_span, "".as_bytes(), [name, closure])
    }
    mut fn coroutine_block(span: Span, body: usize, throwing: bool): usize {
        let body_span = self.result.nodes[body].span
        let call = self.coroutine(span, body, throwing)
        self.synthetic(8u32, body_span, "".as_bytes(), [call])
    }
    mut fn await_view(node: SyntaxNode, operand: usize): usize {
        let span = self.operation(node)
        let empty = "".as_bytes()
        let no_children = [0usize; 0]
        let id = self.await_ids[span.begin]
        let pending = await_name("<await-".as_bytes(), id)
        let ready = await_name("<ready-".as_bytes(), id)
        var full_span = span
        let operand_end = self.result.nodes[operand].span.end
        if full_span.end < operand_end { full_span.end = operand_end }
        let binding = self.synthetic(10u32, full_span, pending.as_slice(), [operand])
        let poll_name = self.synthetic(3u32, span, "core::future::poll_await".as_bytes(), no_children)
        let place_name = self.synthetic(3u32, span, pending.as_slice(), no_children)
        let place = self.synthetic(5u32, span, "mut".as_bytes(), [place_name])
        let context_name = self.synthetic(3u32, span, "core::intrinsics::coroutine_context".as_bytes(), no_children)
        let context = self.synthetic(7u32, span, empty, [context_name])
        let call = self.synthetic(7u32, span, empty, [poll_name, place, context])
        let guarded = self.synthetic(36u32, span, empty, [call])
        let ready_name = self.synthetic(3u32, span, ready.as_slice(), no_children)
        let leave = self.synthetic(15u32, span, empty, [ready_name])
        let ready_body = self.synthetic(8u32, span, empty, [leave])
        let present_arm = self.synthetic(21u32, span, empty, [ready_body])
        let suspend_name = self.synthetic(3u32, span, "core::intrinsics::coroutine_suspend".as_bytes(), no_children)
        let suspend = self.synthetic(7u32, span, empty, [suspend_name])
        let absent_arm = self.synthetic(21u32, span, empty, [suspend])
        let poll = self.synthetic(20u32, span, "take".as_bytes(), [guarded, present_arm, absent_arm])
        let iteration = self.synthetic(8u32, span, empty, [poll])
        let repeat = self.synthetic(14u32, span, empty, [iteration])
        let result = self.synthetic(8u32, full_span, empty, [binding, repeat])
        self.result.nodes[result].semicolon = node.semicolon
        result
    }
    mut fn add_function(item: SyntaxNode, read prefix_name: [u8], read default_receiver: [u8]): Unit throws InspectionError {
        let last = self.child(item, count(item) - 1usize)
        if !last.kind.is(NodeKind.Block) { return }
        if item.kind.is(NodeKind.Destructor) {
            var full_name = new<u8>()
            if !prefix_name.is_empty() {
                full_name.extend_from_slice(prefix_name)
                full_name.push(b'.')
            }
            full_name.extend_from_slice("drop".as_bytes())
            let body = try self.expression(last)
            self.result.functions.push(InspectionFunction(take full_name, "mut".as_bytes().to_vec(), body))
            return
        }
        var index = 0usize
        var asynchronous = false
        var recv_mode = new<u8>()
        while !self.child(item, index).kind.is(NodeKind.Name) {
            let prefix = self.child(item, index)
            if prefix.kind.is(NodeKind.Modifier) {
                let mode = self.spelling(self.operation(prefix))
                if mode == "async".as_bytes() { asynchronous = true }
                else if mode == "mut".as_bytes() || mode == "take".as_bytes() || mode == "static".as_bytes() { recv_mode = take mode }
                else if mode != "unsafe".as_bytes() && mode != "const".as_bytes() { throw InspectionError.Unsupported(item.kind, item.span) }
            }
            index += 1
        }
        let name_node = self.child(item, index)
        var full_name = new<u8>()
        if !prefix_name.is_empty() {
            full_name.extend_from_slice(prefix_name)
            full_name.push(b'.')
        }
        let short_name = self.name(name_node)
        full_name.extend_from_slice(short_name.as_slice())
        if recv_mode.is_empty() && !default_receiver.is_empty() {
            if item.kind.is(NodeKind.Constructor) {
                recv_mode = "static".as_bytes().to_vec()
            } else {
                var param_index = index + 1usize
                while param_index < count(item) - 1usize && !self.child(item, param_index).kind.is(NodeKind.Parameters) {
                    param_index += 1usize
                }
                if param_index < count(item) - 1usize {
                    let params = self.child(item, param_index)
                    if count(params) > 0usize {
                        let first_param = self.child(params, 0usize)
                        if count(first_param) > 0usize && self.child(first_param, 0usize).kind.is(NodeKind.Modifier) {
                            let mod_text = self.spelling(self.operation(self.child(first_param, 0usize)))
                            if mod_text == "receiver".as_bytes() {
                                recv_mode = if first_param.operation.is_present() {
                                    self.spelling(self.operation(first_param))
                                } else { "read".as_bytes().to_vec() }
                            }
                        }
                    }
                }
                if recv_mode.is_empty() { recv_mode = default_receiver.to_vec() }
            }
        }
        var body = try self.expression(last)
        if asynchronous {
            var span = self.function_keyword(name_node)
            span.end = self.result.nodes[body].span.end
            body = self.coroutine_block(span, body, self.throws_body(item))
        }
        self.result.functions.push(InspectionFunction(take full_name, take recv_mode, body))
    }
    mut fn flush_deferred_methods(): Unit throws InspectionError {
        var products = new<DeferredMethod>()
        products.append(mut self.product_methods)
        for method in take products {
            try self.add_function(method.node, method.prefix.as_slice(), method.default_receiver.as_slice())
        }
        var interfaces = new<DeferredMethod>()
        interfaces.append(mut self.interface_methods)
        for method in take interfaces {
            try self.add_function(method.node, method.prefix.as_slice(), method.default_receiver.as_slice())
        }
        var extensions = new<DeferredMethod>()
        extensions.append(mut self.extension_methods)
        for method in take extensions {
            try self.add_function(method.node, method.prefix.as_slice(), method.default_receiver.as_slice())
        }
    }
    mut fn items(node: SyntaxNode): Unit throws InspectionError {
        for index in 0usize..count(node) {
            let item = self.child(node, index)
            match item.kind {
                NodeKind.ModuleDeclaration => {
                    let last = self.child(item, count(item) - 1usize)
                    if last.kind.is(NodeKind.ModuleBody) { try self.items(last) }
                },
                NodeKind.Error | NodeKind.Import | NodeKind.Constant | NodeKind.Static | NodeKind.NegativeExtension | NodeKind.MacroDefinition => {},
                NodeKind.Function => {
                    try self.add_function(item, "".as_bytes(), "".as_bytes())
                },
                NodeKind.Alias => {
                    let name = self.item_name(item)
                    let target = try self.type_name(self.child(item, count(item) - 1usize))
                    self.result.aliases.push(InspectionAlias(take name, take target))
                },
                NodeKind.Enumeration => {
                    let name = self.item_name(item)
                    var copy_requested = false
                    for child in 0usize..count(item) {
                        let prefix = self.child(item, child)
                        if prefix.kind.is(NodeKind.Modifier) && self.spelling(self.operation(prefix)) == "copy".as_bytes() { copy_requested = true }
                    }
                    self.result.products.push(InspectionProduct(take name, copy_requested, new<InspectionField>()))
                },
                NodeKind.Product | NodeKind.Union => {
                    let members = self.child(item, count(item) - 1usize)
                    var malformed = false
                    for child in 0usize..count(members) {
                        if self.child(members, child).kind.is(NodeKind.Error) { malformed = true; break }
                    }
                    if malformed { continue }
                    let name = self.item_name(item)
                    var copy_requested = false
                    for child in 0usize..count(item) - 1usize {
                        let prefix = self.child(item, child)
                        if prefix.kind.is(NodeKind.Modifier) && self.spelling(self.operation(prefix)) == "copy".as_bytes() { copy_requested = true }
                    }
                    var fields = new<InspectionField>()
                    for child in 0usize..count(members) {
                        let member = self.child(members, child)
                        if member.kind.is(NodeKind.FieldDeclaration) {
                            let field_name = self.item_name(member)
                            let annotation = try self.type_name(self.child(member, count(member) - 1usize))
                            fields.push(InspectionField(take field_name, take annotation))
                        } else if member.kind.is(NodeKind.Function) || member.kind.is(NodeKind.Constructor) || member.kind.is(NodeKind.Destructor) {
                            self.product_methods.push(DeferredMethod(member, name.as_slice().to_vec(), "read".as_bytes().to_vec()))
                        } else if !member.kind.is(NodeKind.Constant) && !member.kind.is(NodeKind.AssociatedType) {
                            throw InspectionError.Unsupported(member.kind, member.span)
                        }
                    }
                    self.result.products.push(InspectionProduct(take name, copy_requested, take fields))
                },
                NodeKind.Interface => {
                    let name = self.item_name(item)
                    let members = self.child(item, count(item) - 1usize)
                    if members.kind.is(NodeKind.Members) {
                        for child in 0usize..count(members) {
                            let member = self.child(members, child)
                            if member.kind.is(NodeKind.Function) {
                                self.interface_methods.push(DeferredMethod(member, name.as_slice().to_vec(), "read".as_bytes().to_vec()))
                            } else if !member.kind.is(NodeKind.Constant) && !member.kind.is(NodeKind.AssociatedType) && !member.kind.is(NodeKind.Error) {
                                throw InspectionError.Unsupported(member.kind, member.span)
                            }
                        }
                    }
                },
                NodeKind.Extension => {
                    let prefix = impl_prefix(self.extension_count)
                    self.extension_count += 1usize
                    let members = self.child(item, count(item) - 1usize)
                    if members.kind.is(NodeKind.Members) {
                        for child in 0usize..count(members) {
                            let member = self.child(members, child)
                            if member.kind.is(NodeKind.Function) || member.kind.is(NodeKind.Constructor) || member.kind.is(NodeKind.Destructor) {
                                self.extension_methods.push(DeferredMethod(member, prefix.as_slice().to_vec(), "read".as_bytes().to_vec()))
                            } else if !member.kind.is(NodeKind.Constant) && !member.kind.is(NodeKind.AssociatedType) && !member.kind.is(NodeKind.Error) {
                                throw InspectionError.Unsupported(member.kind, member.span)
                            }
                        }
                    }
                },
                NodeKind.Foreign => {
                    let last = self.child(item, count(item) - 1usize)
                    if last.kind.is(NodeKind.Members) {
                        for child in 0usize..count(last) {
                            let member = self.child(last, child)
                            if member.kind.is(NodeKind.Function) {
                                try self.add_function(member, "".as_bytes(), "".as_bytes())
                            } else if !member.kind.is(NodeKind.Static) && !member.kind.is(NodeKind.Error) {
                                throw InspectionError.Unsupported(member.kind, member.span)
                            }
                        }
                    } else if last.kind.is(NodeKind.Function) {
                        try self.add_function(last, "".as_bytes(), "".as_bytes())
                    }
                },
                _ => { throw InspectionError.Unsupported(item.kind, item.span) }
            }
        }
    }
    fn item_name(node: SyntaxNode): List<u8> {
        var index = 0usize
        while !self.child(node, index).kind.is(NodeKind.Name) { index += 1 }
        self.name(self.child(node, index))
    }
}

fn count(node: SyntaxNode): usize { (node.children.end - node.children.begin) as usize }

fn format_piece_text(read raw: [u8]): List<u8> {
    var out = new<u8>()
    var index = 0usize
    var escaped = false
    while index < raw.len() {
        let byte = raw[index]
        if !escaped && (byte == b'{' || byte == b'}') {
            let paired = index + 1usize < raw.len() && raw[index + 1usize] == byte
            if paired {
                out.push(byte)
                index += 2usize
                continue
            } else if byte == b'}' {
                index += 1usize
                continue
            }
        }
        escaped = byte == b'\\' && !escaped
        out.push(byte)
        index += 1usize
    }
    out
}

fn impl_prefix(id: usize): List<u8> {
    var digits = [0u8; 20]
    var index = digits.len()
    var remaining = id
    loop {
        index -= 1usize
        digits[index] = b'0' + (remaining % 10usize) as u8
        remaining /= 10usize
        if remaining == 0usize { break }
    }
    var prefix = "<impl.".as_bytes().to_vec()
    prefix.extend_from_slice(digits[index..digits.len()])
    prefix.push(b'>')
    prefix
}

fn await_name(read prefix: [u8], id: u32): List<u8> {
    var digits = [0u8; 10]
    var index = digits.len()
    var remaining = id
    loop {
        index -= 1usize
        digits[index] = b'0' + (remaining % 10u32) as u8
        remaining /= 10u32
        if remaining == 0u32 { break }
    }
    var name = prefix.to_vec()
    name.extend_from_slice(digits[index..digits.len()])
    name.push(b'>')
    name
}

fn is_type(kind: NodeKind): bool {
    let ordinal = kind as u32
    kind.is(NodeKind.TypeName) || (ordinal >= (NodeKind.TypeGroup as u32) && ordinal <= (NodeKind.TypeEffect as u32))
}

pub fn project(read tree: Parsed, read bytes: [u8]): Inspection throws InspectionError {
    if tree.diagnostics.error_count != 0usize { throw InspectionError.InvalidTree }
    try project_recovered(tree, bytes)
}

pub fn project_recovered(read tree: Parsed, read bytes: [u8]): Inspection throws InspectionError {
    let root = match tree.root {
        present(id) => {
            let syntax_root = tree.nodes[id.index as usize]
            if !syntax_root.kind.is(NodeKind.Module) || syntax_root.span.end as usize != bytes.len() { throw InspectionError.InvalidTree }
            present(syntax_root)
        },
        none => {
            if !tree.nodes.is_empty() { throw InspectionError.InvalidTree }
            var lexical_failure = false
            for issue in tree.diagnostics.issues.as_slice() {
                if (issue.phase as u32) == (Phase.Lex as u32) { lexical_failure = true; break }
            }
            if !lexical_failure { throw InspectionError.InvalidTree }
            none
        }
    }
    var await_ids = map_new<u32, u32>()
    for node in tree.nodes.as_slice() {
        if node.kind.is(NodeKind.Await) {
            let id = await_ids.len() as u32
            let _ = await_ids.insert(node.span.begin, id)
        }
    }
    var projector = Projector(read bytes, read tree, Inspection(new<InspectionToken>(), new<InspectionNode>(), new<InspectionFunction>(), new<InspectionAlias>(), new<InspectionProduct>()), take await_ids, 0usize, new<DeferredMethod>(), new<DeferredMethod>(), new<DeferredMethod>())
    for token in tree.tokens.as_slice() {
        if token.span.begin > token.span.end || token.span.end as usize > bytes.len() { throw InspectionError.InvalidTree }
        let text = if token.kind.is(Kind.FormatPiece) {
            format_piece_text(read bytes[token.span.begin as usize..token.span.end as usize])
        } else {
            projector.spelling(token.span)
        }
        projector.result.tokens.push(InspectionToken(reference_kind(token.kind), take text, token.span))
    }
    if let present(syntax_root) = root {
        try projector.items(syntax_root)
        try projector.flush_deferred_methods()
    }
    projector.result
}
