// expect-error: type 6:5 non-exhaustive match

copy enum Choice { First; Second; Third }

fn choose(value: Choice?): i32 {
    match value {
        none => 0,
        present(Choice.First) => 1,
        present(Choice.Second) => 2
    }
}

fn main(): i32 { choose(present(Choice.Third)) }
