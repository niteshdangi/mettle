type Item { value: i32 }

type Adjustment<region r> {
    item: mut Item from r
    delta: i32
    drop { self.item.value += self.delta }
}

type Holder<region r, T> { item: mut T from r }

fn adjust(mut item: Item): Unit {
    {
        let _ = Adjustment(mut item, 7)
    }
    var holder: Holder<Item> = Holder(mut item)
    holder.item.value += 2
}

pub fn main(): i32 {
    var item = Item(3)
    adjust(mut item)
    if item.value == 12 { 0 } else { 1 }
}
