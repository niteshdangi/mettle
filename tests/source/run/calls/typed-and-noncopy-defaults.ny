enum Error { Missing }

type Value { number: i32 }

fn get(value: i32): i32 throws Error {
    if value == 0 { throw Error.Missing }
    value
}

fn get_product(value: i32): Value throws Error {
    if value == 0 { throw Error.Missing }
    Value(value)
}

fn typed(value: i32 = try get(42)): i32 throws Error { value }

fn generic_typed<T>(value: i32 = try get(42)): i32 throws Error { value }

fn thrown(value: i32 = throw Error.Missing): i32 throws Error { value }

fn product(value: Value = Value(42)): i32 { value.number }

fn typed_product(value: Value = try get_product(42)): i32 throws Error { value.number }

fn failed_product(value: Value = try get_product(0)): i32 throws Error { value.number }

fn earlier(value: Value, other: Value = value): i32 { other.number }

fn generic_earlier<T>(value: i32, other: i32 = value): i32 { other }

fn generic_earlier_product<T>(value: Value, other: Value = value): i32 { other.number }

fn named(first: i32 = try get(7), second: i32 = 42): i32 throws Error { first + second }

fn main(): i32 {
    let result = capture typed()
    let generic = capture generic_typed<i32>()
    let failed = capture thrown()
    let owned = capture typed_product()
    let failed_owned = capture failed_product()
    let named_result = capture named(second: 42)
    match take result {
        success(value) => if value == 42 && product() == 42 && earlier(Value(42)) == 42 &&
            generic_earlier<i32>(42) == 42 && generic_earlier_product<i32>(Value(42)) == 42 &&
            match take generic { success(number) => number == 42, failure(_) => false } &&
            match take failed { success(_) => false, failure(Error.Missing) => true } &&
            match take owned { success(number) => number == 42, failure(_) => false } &&
            match take failed_owned { success(_) => false, failure(Error.Missing) => true } &&
            match take named_result { success(number) => number == 49, failure(_) => false } { 0 } else { 1 },
        failure(_) => 1
    }
}
