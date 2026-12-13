import alloc.hash_map.Map
import alloc.vec.List
import mettle_ir.VerifiedProgram
import mettle_frontend as frontend
import mettle_middle.{ borrow_message, check_initialization, lower }

pub import mettle_frontend.{ CheckError, CheckPhase, LibraryRoot, ModuleLink, ModuleVisibility, SourceFile, SourceModule, TestFunction, source_file, active_items, expand_modules, imported_module_candidates, module_declarations, library_references, prepare_test_functions, refresh_inline_items, shadows_library }
pub import mettle_middle.LoweringError

pub copy enum CompileError { Check(CheckError), Lower(LoweringError) }

fn lowering_error(error: LoweringError): CompileError {
    if let LoweringError.Invalid(invalid) = error, let mettle_ir.Violation.UninitializedResult = invalid.violation {
        return CompileError.Check(CheckError(CheckPhase.Type, invalid.span, "constructor field may be uninitialized"))
    }
    if let LoweringError.Borrow(span, violation) = error {
        return CompileError.Check(CheckError(CheckPhase.Ownership, span, borrow_message(violation)))
    }
    if let LoweringError.BorrowGap(span) = error {
        return CompileError.Check(CheckError(CheckPhase.Ownership, span, "borrow checker cannot translate this construct yet"))
    }
    if let LoweringError.DelayedBinding(span, repeated) = error {
        if repeated {
            return CompileError.Check(CheckError(CheckPhase.Type, span, "cannot assign immutable binding more than once"))
        }
        return CompileError.Check(CheckError(CheckPhase.Type, span, "binding may be uninitialized"))
    }
    if let LoweringError.Uninitialized(span) = error {
        CompileError.Check(CheckError(CheckPhase.Ownership, span, "binding may have been moved"))
    } else { CompileError.Lower(error) }
}

pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): Unit throws CompileError {
    var detail = alloc.string.from_text("")
    try check_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn check_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, read libraries: Map<List<u8>, usize>): Unit throws CompileError {
    var checked = match take capture frontend.check_modules_with_detail(sources, mounts, executable, mut detail, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    if let failure(error) = take capture check_initialization(sources, mut checked) { throw lowering_error(error) }
}

pub fn compile_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    var detail = alloc.string.from_text("")
    try compile_modules_with_detail(sources, mounts, executable, mut detail, libraries)
}

pub fn compile_modules_with_detail(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, mut detail: alloc.string.String, read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    var checked = match take capture frontend.check_modules_with_detail(sources, mounts, executable, mut detail, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    match take capture lower(sources, mut checked) {
        success(verified) => verified,
        failure(error) => throw lowering_error(error)
    }
}
