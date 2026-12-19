"""Inventory literal diagnostics. The checked-in registry owns their public numbers."""
import json
import re
from pathlib import Path

from driver_diagnostics import OPERATIONS

ROOT = Path(__file__).resolve().parents[2]
REGISTRY = Path(__file__).with_name("diagnostics.tsv")
PHASES = {
    "lint": "Review the highlighted statement and the lint rule before changing the code.",
    "alignment": "Compare the alignment required by the access with the storage layout.",
    "cache": "Check the cache directory and rebuild the affected artifact.",
    "metadata": "Regenerate the package interface with the compiler used by its consumer.",
    "debug": "Check the debug information tools installed for the selected target.",
    "lex": "Check the spelling of the token, including quotes, escapes and numeric suffixes.",
    "parse": "Check the preceding token and balance the delimiters around this expression.",
    "name": "Check the spelling, import path and visibility of the declaration in this scope.",
    "type": "Compare the expression type with its annotation and the receiving parameter or result type.",
    "signature": "Compare the declaration and implementation, including parameter modes and the result type.",
    "constant": "Use a constant expression and check intermediate values against the destination type.",
    "ownership": "Check which binding owns the value and finish using outstanding views before changing it.",
    "region": "Keep the owner alive for every use of the view or return an owned value.",
    "unsafe": "Prefer a safe wrapper. Verify the operation's safety requirements before using an unsafe block.",
    "effects": "Check the enclosing function's effects and handle failures at the call site.",
    "assembly": "Check operand types, register constraints and clobbers for the selected target.",
    "attribute": "Check the attribute arguments and whether the declaration accepts this attribute.",
    "macro": "Compare the invocation with the macro pattern and inspect the expanded tokens.",
    "feature": "Check support for this construct in the selected compiler and target.",
    "manifest": "Check the indicated nylon.pkg entry against the manifest schema.",
    "package": "Check nylon.pkg, dependency paths, package names and version requirements.",
    "lock": "Compare nylon.lock with the manifest and refresh the lockfile after intentional dependency changes.",
    "io": "Check the path, file permissions and available storage.",
    "limit": "Inspect the reported resource and check for unintended recursion or expansion.",
    "internal": "Save a minimal reproducer with the compiler version and target and report the failure.",
    "backend": "Check the target and LLVM toolchain. Include the failing input when reporting a compiler defect.",
    "link": "Check the target runtime, linker and library search paths.",
    "build": "Inspect the failing build step and its output for the first reported error.",
    "option": "Check the command's help for supported options and combinations.",
    "format": "Check the source syntax and formatter options.",
    "request": "Check the request format and command arguments.",
    "resident": "Check the resident compiler session and retry with --standalone.",
    "other": "Inspect the highlighted operation and the preceding diagnostic for the cause.",
}

# Match diagnostic producers, including helpers that forward a message to a sink.
CALL = re.compile(r'\b(CheckError|DataError|error_at|error|fail|expect|require|report|reject|invalid|diagnose|problem|unsupported|issue|complain|fatal|failure|malformed|raise|conflict|violation|parseError|lexError|checkError|invalid_argument|length_error|overflow_error|domain_error|out_of_range)\s*\(')
STRING = r'"(?:[^"\\\n]|\\.)*"'
TOKEN = re.compile(STRING + r"|//[^\n]*|/\*.*?\*/|'(?:\\.|[^'\\\n])'|[(),]", re.S)
LITERAL = re.compile(STRING)
DIRECT = re.compile(r'error\[([a-z]+)\]: ([^"\\\n]*)')


def arguments(source, start):
    depth = 0
    for token in TOKEN.finditer(source, start):
        t = token[0]
        if t == '(':
            depth += 1
        elif t == ')' and depth:
            depth -= 1
        elif not depth and t in (',', ')'):
            yield source[start:token.start()].strip()
            if t == ')':
                return
            start = token.end()


def literal(expr):
    expr = re.sub(r'^(?:from_text|format|std::string(?:_view)?)\(\s*', '', expr)
    formatted = expr.startswith('f"')
    if formatted:
        expr = expr[1:]
    parts = []
    while (m := LITERAL.match(expr)):
        try:
            parts.append(json.loads(m[0]))
        except ValueError:
            return ''
        expr = expr[m.end():].lstrip()
    value = ''.join(parts)
    if formatted:
        value = re.sub(r'\{[^{}]*\}', '*', value)
    if expr.startswith('+'):
        value += '*'
    if value.endswith(' '):
        value += '*'
    return value


def messages(path):
    source = path.read_text()
    default = {'syntax': 'parse', 'packages': 'package', 'consteval': 'constant',
               'expansion': 'macro', 'resolution': 'name', 'analysis': 'ownership',
               'driver': 'build'}.get(path.relative_to(ROOT).parts[1], 'type')
    for call in CALL.finditer(source):
        args = list(arguments(source, call.end()))
        if not args:
            continue
        phase = default
        for arg in args:
            key = arg.split('.')[-1].strip('"').lower()
            if key in PHASES:
                phase = key
                break
        if call[1] in ('CheckError', 'report') and len(args) >= 3:
            args = args[2:3]
        elif call[1] == 'expect' and len(args) == 1:
            token = literal(args[0])
            if token:
                yield "expected '" + token + "'", 'parse'
            continue
        # Related notes and help supplied after the main message have no error ID.
        if call[1] == 'error' and path.suffix in ('.cpp', '.h') and len(args) > 3:
            args = args[:3]
        for arg in args:
            value = literal(arg)
            if len(value.strip(" *'")) >= 4 and value not in PHASES and ' ' in value and '\n' not in value:
                yield value, phase
    # Assembly validation returns a message to the caller. Other validators
    # choose between literal messages before forwarding them to Diagnostics.
    if path.suffix == '.cpp':
        for m in re.finditer(r'(?:\breturn|[?:])\s*((?:' + STRING + r'\s*)+)(\+?)', source):
            if m[0].startswith('return') and path.name != 'assembly.cpp':
                continue
            if not m[0].startswith('return') and path.name not in ('calls.cpp', 'regions.cpp', 'resolve.cpp', 'assembly.cpp'):
                continue
            value = literal(m[1] + m[2])
            if value.count(' ') >= 2 and not any(c in value for c in '\n\t{}') and not value.startswith((' ', ')', ',', ';', "' ", 'fn ')):
                yield value, {'assembly.cpp': 'assembly', 'regions.cpp': 'region'}.get(path.name, default)
    if path.suffix == '.ny':
        # Match arms often return the diagnostic to another module, where
        # the call itself contains only a reason.message() expression.
        phases = {"UnsupportedReason": "feature", "BorrowGapKind": "feature",
                  "LoanViolation": "ownership", "EmitError": "backend",
                  "FormatError": "format"}
        for m in re.finditer(r'\b(\w+)\.\w+[^\n]*?=>\s*b?(' + STRING + ')', source):
            if m[1] in phases:
                yield literal(m[2]), phases[m[1]]
        for m in re.finditer(r'LintKind\.\w+ => \((' + STRING + '), (' + STRING + r')\)', source):
            start, end = map(json.loads, m.groups())
            yield start + ('*' if end else '') + end, 'lint'
    for m in DIRECT.finditer(source):
        value = re.sub(r'\{[^{}]*\}', '*', m[2])
        value = re.sub(r' \[N\d+\]$', '', value)
        if value == 'cannot * ':
            yield 'cannot complete a filesystem operation', m[1]
        elif len(value.strip(' *')) >= 4:
            yield value.rstrip() + ("*" if value.endswith(" ") else ""), m[1]
    for m in re.finditer(r'(?:=>|return)\s*(' + STRING + ')', source):
        if path.name in ('macros.ny', 'borrow_check.ny', 'lib.ny', 'borrow_loans.ny') or 'packages' in path.parts:
            value = literal(m[1])
            if value.count(' ') >= 2 and '\n' not in value:
                yield value, default


def inventory():
    found = {'@' + phase: phase for phase in PHASES}
    for pattern in ('compiler/*/src/**/*.ny', 'bootstrap/**/*.cpp', 'bootstrap/**/*.h'):
        for path in sorted(ROOT.glob(pattern)):
            if path.name in ('diagnostic_codes.ny', 'catalog.cpp', 'codes.h'):
                continue
            for key, phase in messages(path):
                found.setdefault(key, phase)
    return found


# The first fourteen public numbers already have typed producers in both compilers.
ORIGINAL = [
    "cannot assign immutable binding more than once", "binding may be uninitialized",
    "binding may have been moved", "access or storage conflicts with a live read loan",
    "access or storage conflicts with a live exclusive loan", "missing entry function 'main'",
    "entry function must have no parameters and return i32 or Unit",
    "entry function cannot expose an unhandled typed failure", "unresolved function",
    "unresolved value", "unknown field", "unknown loop label",
    "cannot write to immutable static storage", "cannot borrow immutable static storage as mutable",
]

REPAIRS = [
    (r'non-exhaustive|not exhaustive', "Add an arm for each missing variant, or a final wildcard if every remaining case has the same behavior."),
    (r'unreachable .*arm|unreachable .*pattern', "Move specific patterns before the wildcard or remove cases covered by earlier arms."),
    (r'pattern|match arm', "Match the scrutinee's variant and bind its payload with the declared field types and access modes."),
    (r'duplicate|more than once|already defined', "Find the earlier declaration or argument in this scope and remove the duplicate or give it a distinct name."),
    (r'private|inaccessible', "Use an exported item or adjust visibility at the declaration if the item belongs in the public API."),
    (r'ambiguous', "Qualify the reference with its defining module or type to select a single candidate."),
    (r'generic|infer|type argument', "Supply the missing type arguments or annotate the result so each generic parameter has one consistent type."),
    (r'interface|associated type|witness', "Check the implementation for this receiver and its type arguments, including inherited bounds and associated types."),
    (r'await|async|future|suspend', "Check the async context and the lifetime of every value retained across suspension."),
    (r'overflow|out of range|exceeds .*bits', "Check the range of intermediate values. Choose a wider representation or validate the operands before conversion."),
    (r'division by zero|divide by zero|remainder by zero', "Handle the zero divisor separately before evaluating this operation."),
    (r'non-const|constant expression', "Move runtime work out of the initializer or call a const function with constant inputs."),
    (r'mutable|borrow|loan|view|moved', PHASES['ownership']),
    (r'unsafe|raw pointer', PHASES['unsafe']),
    (r'arguments?|parameter', "Compare the call with the declaration, including argument count, labels, types and access modes."),
    (r'expected .+, found|mismatch', "Check the expected type at the receiving expression. Correct the input or use an explicit conversion when appropriate."),
    (r'unterminated|unclosed', "Close the opening delimiter before the next statement. Check for an accidental escape at the end of the literal."),
    (r'^expected ', PHASES['parse']),
    (r'unknown|unresolved|not declared', PHASES['name']),
    (r'registry|dependency|manifest|nylon.pkg', PHASES['package']),
]


SPECIFIC = {
    "generic specialization nesting limit exceeded": "Successive calls instantiate more generic functions than the compiler can nest. Inspect the named function for recursion that changes a type argument on each call. Reuse a single concrete argument or move the recursion to a non-generic helper.",
    "generic specialization type grows beyond the compiler size limit": "A generated type keeps growing during specialization. Check whether a recursive call wraps its type argument in another tuple or container each time. Pass a value of a fixed type across the recursive step.",
    "invalid ordering for atomic store": "A store cannot acquire another thread's writes. Use Release to publish earlier writes, Relaxed when only atomicity is required, or SeqCst for sequential consistency.",
    "union field must have a sized type": "A union needs the storage size of each field at compile time. Store a fixed-size array or a sized handle to the data instead of an unsized slice.",
    "expected ')'": "An opening parenthesis has no matching closing token here. Check the end of the argument or parameter list and close it before the next declaration.",
    "expected *, found *": "The receiving expression requires a different type. Check the result of the last expression in each branch, especially a block that returns Unit. Convert the value explicitly if needed.",
    "unsatisfied interface obligation: type does not implement this interface": "The selected type lacks an applicable implementation. Check the receiver and type arguments against the interface bounds. Add an implementation or pass a type that already satisfies them.",
    "expected an identifier": "A name is required here. Supply a valid identifier after the declaration keyword or member access, and check for a missing name before the next delimiter.",
    "invalid text escape": "The backslash starts an unknown escape sequence. Escape a literal backslash with a second backslash or use a supported escape such as backslash followed by n.",
    "integer overflow in constant expression": "An intermediate result is outside its integer type. Widen the operands before arithmetic or choose a value representable by the declared type.",
    "array index is out of bounds": "Array indexing starts at zero. Check that the index is smaller than the array length before indexing.",
    "operation requires an unsafe block or unsafe function": "The operation has safety requirements the compiler cannot verify. Prefer a safe API. Otherwise verify the preconditions and document why they hold at the unsafe block.",
    "non-exhaustive match": "At least one possible input has no matching arm. Cover the remaining variants explicitly or add a final wildcard if they share a result.",
    "nomem and readonly cannot be combined": "Use nomem if the assembly makes no memory access. Use readonly if it reads memory without writing it.",
    "noreturn assembly cannot have outputs": "Outputs require a continuation that can use them. Remove the outputs or remove noreturn if the assembly can fall through.",
}


def lowering_help(key):
    for pattern, repair in [
        ('coroutine|await|async', 'Check the types carried across await. Move work that needs temporary views into a scope that ends before suspension.'),
        ('layout|payload|field|product', 'Check the declared field types and representation. Isolate the operation on the smallest concrete type that reproduces it.'),
        ('hash', 'Check the hash implementation and the writer type. Isolate the first field that fails to hash.'),
        ('pattern|match', 'Split the nested pattern into separate matches so each payload has an explicit binding.'),
        ('closure|capture|callable', 'Give the callable an explicit signature and isolate the captured values in named bindings.'),
        ('operator|comparison|compar', 'Check operand types and the required interface implementation before applying this operator.'),
        ('array|slice|iterator', 'Check the element type and ownership mode. Reduce the iteration to one explicit element access to isolate the unsupported operation.'),
        ('borrow|view|owner', 'Keep the owner alive and pass a view with the access mode required by the receiving parameter.'),
    ]:
        if re.search(pattern, key):
            return repair
    return 'Isolate the indicated operation in a small function. Include the operation and its input types when reporting this native compiler limitation.'


def explanation(key, phase):
    if key in OPERATIONS.get(phase, {}):
        return key.replace('*', '…') + '. ' + OPERATIONS[phase][key]
    if key in SPECIFIC:
        return SPECIFIC[key]
    if key.startswith('@'):
        return phase.capitalize() + ' diagnostic. ' + PHASES[phase]
    if key.startswith('#'):
        name = re.sub(r'(?<!^)([A-Z])', r' \1', key[1:]).lower()
        return "The native compiler cannot check this construct (" + name + "). " + PHASES['feature']
    title = key.replace('*', '…').rstrip().rstrip('.')
    if phase in ('assembly', 'region', 'io', 'link', 'macro', 'internal', 'build', 'request'):
        return title + '. ' + PHASES[phase]
    if phase == 'lint':
        return title + '. ' + PHASES[phase]
    if key.startswith('native lowering '):
        return title + '. ' + lowering_help(key)
    for pattern, help_text in REPAIRS:
        if re.search(pattern, key, re.I):
            return title + '. ' + help_text
    return title + '. ' + PHASES[phase]


def validate_driver_codes(rows):
    # Some driver errors are emitted directly without a diagnostic object.
    # Include adjacent C++ string literals when checking the displayed text.
    entries = {key: code for code, _, key in rows}
    registered = set(entries.values())
    categories = {code for code, _, key in rows if key.startswith('@')}
    for pattern in ('bootstrap/driver/*.cpp', 'compiler/driver/src/*.ny'):
        for path in ROOT.glob(pattern):
            if path.name == 'diagnostic_codes.ny':
                continue
            text = path.read_text()
            for code in re.findall(r'\[(N[0-9]+)\]', text):
                if code in categories:
                    raise ValueError(f'{path}: driver uses category-only code {code}')
                if code not in registered:
                    raise ValueError(f'{path}: unregistered driver code {code}')
            if path.suffix == '.cpp':
                text = re.sub(r'"\s*"', '', text)
            for complete in re.finditer(r'error\[[a-z-]+\]: ([^"\\\n]*)\\n', text):
                if not re.search(r'\[(?:N\d+|\{code\})\]$', complete[1]):
                    raise ValueError(f'{path}: driver error has no code: {complete[1]}')
            for match in DIRECT.finditer(text):
                message = re.sub(r'\{[^{}]*\}', '*', match[2])
                parts = re.fullmatch(r'(.+) \[(N[0-9]+)\]', message)
                if parts and parts[1] in entries and entries[parts[1]] != parts[2]:
                    raise ValueError(f'{path}: {parts[1]!r} should use {entries[parts[1]]}')


def registry(check):
    found = inventory()
    for phase, operations in OPERATIONS.items():
        found.update(dict.fromkeys(operations, phase))
    for key in ORIGINAL:
        found.setdefault(key, 'type')
    found.update({
        'expected *, found *': 'type',
        'derive(*) is not implemented for types with an init constructor': 'feature',
        'derive(*) is not implemented for enums*': 'feature',
        'explicit compile-time failure': 'macro',
        'duplicate function or value binding *': 'name',
    })
    found['cannot *: *'] = 'io'
    found['native * failed: *'] = 'link'
    found['* is not a nylon store in the native cache format; refusing to delete'] = 'io'
    found["a closure cannot capture a 'format' parameter"] = 'type'
    frontend = ROOT / 'compiler/frontend/src'
    for path in frontend.rglob('*.ny'):
        for name in re.findall(r'unsupported_reason\([^;{}]*?CheckReason\.(\w+)\)', path.read_text()):
            found['#' + name] = 'feature'
    rows = []
    if REGISTRY.exists():
        for line in REGISTRY.read_text().splitlines():
            code, phase, key = line.split('\t')
            if code != f'N{len(rows)+1:04}' or phase not in PHASES:
                raise ValueError('invalid diagnostic registry row: ' + line)
            rows.append((code, phase, key))
    keys = {key for _, _, key in rows}
    if len(keys) != len(rows):
        raise ValueError('duplicate diagnostic key')
    missing = sorted(found.keys() - keys)
    if missing and check:
        raise ValueError(f'{len(missing)} unregistered diagnostics, starting with {missing[0]!r}')
    if not rows:
        missing = ORIGINAL + sorted(set(missing) - set(ORIGINAL))
    for key in missing:
        rows.append((f'N{len(rows)+1:04}', found[key], key))
    if [r[2] for r in rows[:len(ORIGINAL)]] != ORIGINAL:
        raise ValueError('changed legacy codes')
    validate_driver_codes(rows)
    if missing:
        REGISTRY.write_text(''.join('\t'.join(row) + '\n' for row in rows))
    return rows
