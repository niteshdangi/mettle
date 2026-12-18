copy type Source<region r> { value: read i32 from r }
enum Carrier<T> { Empty, Value(T) }
enum RegionalCarrier<region r, T> { Empty, Value(Source<region r>, T) }

fn wrap<T>(take value: T): Outcome<T, i32> { success(value) }
fn wrap_enum<T>(take value: T): Carrier<T> { Carrier.Value(value) }
fn wrap_regional<region r, T>(read origin: i32 from r, take value: T): RegionalCarrier<region r, T> {
    RegionalCarrier.Value(Source(read origin), value)
}

fn use_carriers<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let result = wrap(source)
    let enum_result = wrap_enum(Source(read value))
    let left = match result {
        success(stored) => *stored.value,
        failure(_) => 0
    }
    let right = match enum_result {
        Carrier.Value(stored) => *stored.value,
        Carrier.Empty => 0
    }
    let regional = match wrap_regional(read value, 1) {
        RegionalCarrier.Value(stored, number) => *stored.value + number,
        RegionalCarrier.Empty => 0
    }
    left + right + regional
}

fn main(): i32 {
    let value = 21
    if use_carriers(value) == 64 { 0 } else { 1 }
}
