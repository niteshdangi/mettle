type Storage {
    bytes: [u8; 4]
    used: usize
}

extend Storage {
    init(value: u8) {
        self.bytes = [value; 4]
        self.used = 3usize
    }
}

type Envelope { storage: Storage }

extend Envelope {
    init(value: u8) {
        let storage = Storage(value)
        self.storage = take storage
    }
}

fn unwrap(take envelope: Envelope): Storage { take envelope.storage }

fn main(): i32 {
    let storage = unwrap(Envelope(42u8))
    if storage.bytes[storage.used] == 42u8 { 0 } else { 1 }
}
