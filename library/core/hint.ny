// Compiler hints.

// Selects like `if`, hinting that the condition is hard to predict.
pub fn select_unpredictable<T>(condition: bool, take a: T, take b: T): T {
    if condition { a } else { b }
}
