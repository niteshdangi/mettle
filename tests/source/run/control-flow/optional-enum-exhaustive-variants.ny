copy enum Choice { First; Second; Third }
copy enum Payload { Flag(bool); Other }

fn choose(value: Choice?): i32 {
    match value {
        none => 0,
        present(Choice.First) => 1,
        present(Choice.Second) | present(Choice.Third) => 2
    }
}

fn payload(value: Payload?): i32 {
    match value {
        none => 0,
        present(Payload.Flag(true)) => 1,
        present(Payload.Flag(false)) => 2,
        present(Payload.Other) => 3
    }
}

fn main(): i32 {
    if choose(none) == 0 && choose(present(Choice.First)) == 1 &&
        choose(present(Choice.Third)) == 2 && payload(present(Payload.Flag(true))) == 1 &&
        payload(present(Payload.Flag(false))) == 2 && payload(present(Payload.Other)) == 3 { 0 } else { 1 }
}
