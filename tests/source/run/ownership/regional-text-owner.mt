import alloc.vec.List
import core.text.Text

type Item {
    value: usize
    drop {}
}

type Parser<region r> {
    input: read Text from r
    owned: List<Item>
}

extend<region r> Parser<region r> {
    mut fn next(): usize {
        self.owned.push(Item(self.input.len()))
        self.owned[0usize].value
    }
}

fn parse<region r>(read input: Text from r): usize {
    var parser = Parser(read input, List<Item>())
    parser.next()
}

fn main(): i32 { if parse("word") == 4usize { 0 } else { 1 } }
