import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import super.super.super.{ Body, CheckError, Context, ValueType }
import super.super.super.{ child, node }
import super.{ DirectCallTarget }
import super.static_methods.{ static_method_or_infer }
import target_branches.{ resolve_target_default, resolve_target_generic_field, resolve_target_projection, resolve_target_static_method }

internal module target_branches;

pub parent fn resolve_direct_target<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, 
    expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let parsed = read context.source.syntax
    if callee.kind.is(NodeKind.Projection) || callee.kind.is(NodeKind.TypeProjection) { return try resolve_target_projection(context, mut body, item, id, callee, arguments, reachable, expected_value, capturing, projecting) }
    if callee.kind.is(NodeKind.Field) && node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.GenericApply) { return try resolve_target_generic_field(context, mut body, item, id, callee, arguments, reachable, expected_value, capturing, projecting) }
    if let present(method) = try static_method_or_infer(context, mut body, callee, arguments, expected_value) { return try resolve_target_static_method(context, mut body, item, id, callee, arguments, reachable, expected_value, capturing, projecting, method) }
    return try resolve_target_default(context, mut body, item, id, callee, arguments, reachable, expected_value, capturing, projecting)
}
