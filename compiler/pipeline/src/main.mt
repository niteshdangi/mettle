import alloc.hash_map.Map
import alloc.vec.List
import mettle_ir.VerifiedProgram
import mettle_frontend as frontend
import mettle_middle.{ check_initialization, lower }

pub import mettle_frontend.{ CheckError, CheckPhase, LibraryRoot, ModuleLink, ModuleVisibility, SourceFile, SourceModule, TestFunction, source_file, active_items, expand_modules, imported_module_candidates, module_declarations, library_references, prepare_test_functions, refresh_inline_items, shadows_library }
pub import mettle_middle.LoweringError

pub copy enum CompileError { Check(CheckError), Lower(LoweringError) }

fn lowering_error(error: LoweringError): CompileError {
    if let LoweringError.Invalid(invalid) = error, let mettle_ir.Violation.UninitializedResult = invalid.violation {
        return CompileError.Check(CheckError(CheckPhase.Type, invalid.span, "constructor field may be uninitialized"))
    }
    if let LoweringError.Uninitialized(span) = error {
        CompileError.Check(CheckError(CheckPhase.Ownership, span, "binding may have been moved"))
    } else { CompileError.Lower(error) }
}

pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): Unit throws CompileError {
    let checked = match take capture frontend.check_modules(sources, mounts, executable, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    if let failure(error) = take capture check_initialization(sources, checked) { throw lowering_error(error) }
}

pub fn compile_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize>): VerifiedProgram throws CompileError {
    let checked = match take capture frontend.check_modules(sources, mounts, executable, libraries) {
        success(checked) => checked,
        failure(error) => throw CompileError.Check(error)
    }
    match take capture lower(sources, checked) {
        success(verified) => verified,
        failure(error) => throw lowering_error(error)
    }
}
