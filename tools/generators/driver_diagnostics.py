"""Diagnostic keys for operations whose detail comes from the OS or toolchain.

The underlying system message can vary by machine, locale and input. Choose
the code at the operation and keep that message intact when reporting it.
"""

OPERATIONS = {
    "resident": {
        "resident compiler startup failed": "Check the socket directory and permissions. Use --standalone to compile without starting the service.",
        "resident compiler request failed": "Check that client and server use the same compiler version. Retry the request with --standalone.",
        "resident compiler shutdown failed": "Check that the process still owns the socket and that the service can answer requests.",
        "cannot launch requested compiler command": "Check the compiler executable path and execute permissions in the service environment.",
    },
    "io": {
        "cannot clear compiler cache": "Check cache ownership and active build leases before retrying the clean command.",
        "cannot lock package work directory": "Check write access to the package build directory and whether a concurrent process holds the lock.",
        "cannot remove generated output": "Close processes using the output and check delete permission on its parent directory.",
        "cannot create build output directory": "Check each parent directory for missing permissions or a file occupying the destination path.",
        "cannot open *": "Check that the output path is writable and that its parent directory exists.",
        "cannot write *": "Check available storage and permissions on the output file and its parent directory.",
        "cannot create link directory beside *": "Choose an output whose parent permits temporary directories for linking.",
        "cannot stage reusable object": "Check that the cached object is readable and the staging directory is writable.",
        "cannot stage object output": "Check that the temporary object exists and the destination can receive it.",
        "cannot read runtime archive": "Check that NYLON_RUNTIME refers to a readable archive built for the selected target.",
        "cannot move linked output": "Check permissions on both the temporary executable and the output directory.",
        "cannot stage requested outputs": "Check write access to the destination and available space for the requested artifacts.",
        "cannot prepare output staging": "Check the parent directory of the chosen output and retry with a writable path.",
        "cannot inspect output": "Check permissions on the existing output and every directory leading to it.",
        "cannot preserve existing output": "Ensure the existing artifact can be renamed before the compiler replaces it.",
        "cannot inspect debug bundle": "Check the existing debug bundle path and directory permissions.",
        "cannot inspect staged debug bundle": "Check that the debug tool wrote a readable bundle in the staging directory.",
        "cannot restore *": "Keep the staging directory intact and recover the previous artifact before retrying.",
        "cannot publish *": "Check the destination path and permissions, then retry publishing the staged artifact.",
        "cannot load archive input object": "Check the object file produced by code generation before creating the static library.",
    },
    "link": {
        "runtime is built for *; use --emit object and link with a target runtime": "Select a runtime built for the target triple or link the object with a matching target toolchain.",
        "runtime library * is missing": "Set NYLON_RUNTIME to the installed runtime archive or install the runtime for this target.",
        "cannot find selected C++ linker": "Set --cc to the executable path of the C++ compiler driver used for linking.",
        "cannot parse runtime archive": "Check that the runtime is a valid static archive, then rebuild it for the selected target.",
        "cannot read runtime archive member": "Inspect the named member and rebuild the runtime if the object is missing or corrupt.",
        "cannot enumerate runtime archive": "Verify that the archive index and member headers are intact.",
        "cannot write static library": "Check available storage and write access to the requested archive path.",
        "cannot retain input archive": "Check the input archive and ensure all referenced objects are available during linking.",
    },
    "backend": {
        "target layout disagrees with LLVM": "Check the target triple, pointer width and LLVM data layout against the selected runtime.",
        "LLVM sanitizer instrumentation failed": "Check the sanitizer flags and LLVM support for the selected architecture.",
        "root module code generation failed": "Inspect the backend message for the failing function, then reproduce with the same target and profile.",
        "cannot resolve caller location in the original source": "Check the source mapping for the call and any intervening macro expansion.",
        "checked arithmetic overflow in verified IR": "Check the operands and result width at the indicated arithmetic operation.",
        "unsupported arithmetic in verified IR": "Check the operand types and whether the selected backend supports this operation.",
        "cannot emit invalid verified IR as hosted LLVM IR": "Preserve the failing input and target and report the inconsistent IR to the compiler maintainers.",
    },
    "format": {
        "formatting would change the token stream": "Inspect token boundaries around adjacent operators and literals. The formatter declined to change the file.",
        "formatting would change the syntax tree": "Inspect grouping and delimiters. Report a reproducer if the same input parses successfully.",
        "formatting would not be idempotent": "Keep the original file and report the smallest example whose layout changes on a second pass.",
        "invalid source": "Fix the reported syntax errors before running the formatter again.",
    },
    "build": {
        "module '*' collides with another root module": "Rename the generated module or remove the conflicting root declaration.",
    },
    "cache": {
        "cannot load cached object": "Verify that the object cache is readable and regenerate the affected object if it is corrupt.",
    },
    "metadata": {
        "cannot decode compiled package metadata": "Rebuild the package interface with the same compiler version and target as its consumer.",
    },
}
