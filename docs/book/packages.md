# Packages and dependencies

A module belongs to one program’s source tree. If a second program needs the same booking rule, give the rule a package of its own.

```text
workshop/
├── booking/
│   ├── nylon.pkg
│   └── src/lib.ny
└── desk/
    ├── nylon.pkg
    └── src/main.ny
```

Save the public `admit` function from [Modules](modules.md) in `booking/src/lib.ny`. The library has no `main` function. Its manifest selects the library entry.

```nylon,group=workshop,file=booking/src/lib.ny
pub fn admit(free: i32, group: i32): i32 {
    if group > 0 && group <= free { group } else { 0 }
}
```

**booking/nylon.pkg**

```nylon,group=workshop,file=booking/nylon.pkg
name: "booking"
version: "0.1.0"
kind: "library"
```

**desk/nylon.pkg**

```nylon,group=workshop,file=desk/nylon.pkg
name: "desk"
version: "0.1.0"
dependencies {
    booking: "../booking"
}
```

The dependency path starts at the directory containing the desk manifest. The two packages are siblings, so the path goes up one level before entering `booking`.

**desk/src/main.ny**

```nylon,group=workshop,file=desk/src/main.ny,input=desk
import booking

import std.io

fn main(): i32 {
    let admitted = booking.admit(4, 4)
    io.print(f"Admitted: {admitted}\n")
    0
}
```

From `workshop/`, run `nylon check desk` and then `nylon run desk`. You should see `Admitted: 4` again. The call still reads `booking.admit`. The name now comes from the dependency instead of a local `module booking` declaration.

## What belongs in the lockfile?

Edit `nylon.pkg` to change the dependency. The resolver records its selection and source checksums in `nylon.lock`. Once the lock is current, `nylon check desk --locked` checks the project without allowing a lock update.

For a longer chain, follow [app](../../tests/packages/path-dependency/app/nylon.pkg) to [mathlib](../../tests/packages/path-dependency/mathlib/nylon.pkg) and then to [units](../../tests/packages/path-dependency/units/src/lib.ny). The final library supplies 21. The middle library doubles it.

## Check the boundary between the two packages

Try changing the rule in `booking/src/lib.ny` to reject an exact fit. Run `nylon run desk` again. The displayed count should fall from four to zero even though the desk source hasn’t changed. Restore the original rule.

Now rename the private local `admitted` in the desk program and update its use in the output. Nothing in the library needs to change. The dependency points in one direction. That gives you a place to test the rule without running a terminal session, and a place to change the report without touching the rule.

---

[← Modules and visibility](modules.md) · [Contents](README.md) · [Writing tests →](tests.md)
