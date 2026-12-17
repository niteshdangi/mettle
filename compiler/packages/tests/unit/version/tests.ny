import alloc.string.{ String, from_text }
import core.iter.Iterator
import core.text.Text
import super.super.data.alpha
import super.{ matches, numeric, parse, partial }

@test
fn requirement_boundaries(): Unit {
    let release = parse("0.1.4+metadata").or_panic()
    let next = parse("0.2.0").or_panic()
    let prerelease = parse("0.2.0-rc.10").or_panic()
    assert(matches("^0.1, >=0.1.4", release) == present(true), "compatible release was rejected")
    assert(matches("^0.1", next) == present(false), "incompatible minor release was accepted")
    assert(matches(">=0.1", prerelease) == present(false), "unrequested prerelease was accepted")
    assert(matches(">=0.2.0-rc.2, <0.2.0", prerelease) == present(true), "numeric prerelease order is incorrect")
    let wildcard_candidate = parse("0.2.0-rc.1").or_panic()
    assert(matches("=0.2.*-rc.1", wildcard_candidate) == present(false), "a partial equality qualified a prerelease")
    assert(matches("*,", release).is_none(), "empty comparator was accepted")
}

@test
fn requirement_build_metadata_validation(): Unit {
    let release = parse("1.2.3").or_panic()
    assert(matches("=1.2.3+build.01", release) == present(true), "valid build metadata in requirement was rejected")
    assert(matches(">=1.2.3+exp.sha-5114f85", release) == present(true), "valid hyphenated build metadata was rejected")
    assert(matches("=1.2.3+", release).is_none(), "empty build metadata after + was accepted")
    assert(matches("=1.2.3+.meta", release).is_none(), "leading empty build metadata identifier was accepted")
    assert(matches("=1.2.3+meta.", release).is_none(), "trailing empty build metadata identifier was accepted")
    assert(matches("=1.2.3+a..b", release).is_none(), "empty dot-separated build metadata identifier was accepted")
    assert(matches("=1.2.3+a_b", release).is_none(), "underscore in build metadata was accepted")
    assert(matches("=1.2.3+a+b", release).is_none(), "second + in build metadata was accepted")
}
