type Leaf { value: i32 }
type Holder { leaf: Leaf; drop {} }

fn main(): i32 {
    let holder = Holder(Leaf(40))
    if holder.leaf.value != 40 { return 1 }
    if Holder(Leaf(41)).leaf.value != 41 { return 2 }
    0
}
