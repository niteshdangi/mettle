import alloc.vec.List
import core.text.Text
import super.lint.{ LintLevel, LintOverride, LintRule, lint_rule }

pub parent copy type Limit {
    pub rule: LintRule
    pub warn: usize
    pub deny: usize?
}

copy type Setting {
    rule: LintRule
    level: LintLevel
    threshold: usize?
    deny: usize?
}

pub type LintPolicy { settings: List<Setting> }

/// Uses warning severity for all rules without automatic escalation.
pub fn default_lint_policy(): LintPolicy { LintPolicy(List<Setting>()) }

fn threshold(read word: Text): usize? {
    for byte in word.as_bytes() {
        if byte < b'0' || byte > b'9' { return none }
    }
    let success(value) = capture core.num.parse<usize>(word) else { return none }
    present(value)
}

fn parse_setting(read line: Text): Setting? {
    var words = line.split_ascii_whitespace()
    let present(name) = words.next() else { return none }
    let present(rule) = lint_rule(name.as_bytes()) else { return none }
    let present(mode) = words.next() else { return none }
    let level = if mode == "allow" { LintLevel.Allow }
        else if mode == "warn" { LintLevel.Warn }
        else if mode == "deny" { LintLevel.Deny }
        else { return none }
    let present(first) = words.next() else { return present(Setting(rule, level, none, none)) }
    if !rule.structural() || mode == "allow" { return none }
    let present(low) = threshold(first) else { return none }
    let present(second) = words.next() else { return present(Setting(rule, level, present(low), none)) }
    if mode != "warn" || second != "deny" { return none }
    let present(last) = words.next() else { return none }
    let present(high) = threshold(last) else { return none }
    if high <= low || words.next().is_present() { return none }
    present(Setting(rule, level, present(low), present(high)))
}

extend LintPolicy {
    fn setting(rule: LintRule): Setting? {
        for item in self.settings.as_slice() {
            if item.rule as u32 == rule as u32 { return present(item) }
        }
        none
    }

    pub parent fn limit(rule: LintRule, fallback: usize): Limit {
        let present(item) = self.setting(rule) else { return Limit(rule, fallback, none) }
        Limit(rule, item.threshold.or(fallback), item.deny)
    }

    // Command-line rule selectors override the group, which overrides the project.
    pub fn apply(mut levels: List<LintOverride>): Unit {
        for option in levels.as_slice() {
            if option.rule.is_none() { return }
        }
        for item in self.settings.as_slice() {
            // Two thresholds choose severity from the measurement itself.
            if item.deny.is_present() { continue }
            var explicit = false
            for option in levels.as_slice() {
                if let present(rule) = option.rule {
                    if rule as u32 == item.rule as u32 { explicit = true; break }
                }
            }
            if !explicit { levels.push(LintOverride(present(item.rule), item.level)) }
        }
    }
}

/// Returns the one-based line number of the first invalid or duplicate setting on failure.
pub fn parse_lint_policy(read text: Text): LintPolicy throws usize {
    var policy = default_lint_policy()
    var number = 0usize
    for raw in text.lines() {
        number += 1
        let line = raw.trim_ascii()
        if line.is_empty() || line.as_bytes()[0usize] == b'#' { continue }
        let present(item) = parse_setting(line) else { throw number }
        if policy.setting(item.rule).is_present() { throw number }
        policy.settings.push(item)
    }
    policy
}
