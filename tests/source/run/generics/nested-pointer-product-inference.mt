type Node<K, V> { key: K; value: V }

fn value<K, V>(pointer: ptr<mut ptr<mut Node<K, V>>>): i32 {
    7
}

fn main(): i32 {
    var node = Node(7, 8)
    var pointer = core.ptr.from_mut(mut node)
    let outer = core.ptr.from_mut(mut pointer)
    if value(outer) != 7 { return 1 }
    0
}
