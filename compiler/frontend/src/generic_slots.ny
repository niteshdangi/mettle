import alloc.vec.{ List }
import super.{ GenericType }

internal fn generic_borrow_source(value: GenericType): usize? {
    match value {
        GenericType.BorrowedProduct(_, origin) | GenericType.BorrowedMutProduct(_, origin) => present(origin),
        GenericType.BorrowedText(origin) => present(origin),
        GenericType.BorrowedBytes(origin) => present(origin),
        _ => none
    }
}

internal fn merge_generic_slots(mut destination: List<bool>, read source: List<bool>): bool {
    var changed = false
    for index in 0usize..destination.len() {
        if source[index] && !destination[index] {
            destination[index] = true
            changed = true
        }
    }
    changed
}
