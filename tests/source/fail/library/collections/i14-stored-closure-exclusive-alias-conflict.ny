// expect-error: ownership 10:5 live exclusive loan

type Holder<F: mut fn(): Unit> { f: F }

fn main(): i32 {
    var counter = 0
    let alias = mut counter
    var holder = Holder(fn(): Unit { *alias += 1 })
    holder.f()
    counter = 9
    holder.f()
    0
}
