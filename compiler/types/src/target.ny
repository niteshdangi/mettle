import super.store.records.VaListAbi

pub copy type Target {
    pub triple: read Text from static
    pub host_os: read Text from static
    pub host_arch: read Text from static
    pub pointer_bits: u32
    pub pointer_alignment: u64
    pub variadic_abi: VaListAbi
    pub personality: read Text from static
}

extend Target {
    pub fn pointer_size(): u64 { self.pointer_bits as u64 / 8u64 }
    pub fn pointer_layout(): (u64, u64) { (self.pointer_size(), self.pointer_alignment) }
    pub fn fat_pointer_layout(): (u64, u64) { (self.pointer_size() * 2u64, self.pointer_alignment) }
    pub fn witness_layout(): (u64, u64) { (self.pointer_size() * 3u64, self.pointer_alignment) }
    pub fn is_hosted(): bool { self.triple.as_bytes() == hosted_target().triple.as_bytes() }
    pub fn is_aarch64(): bool { self.host_arch.as_bytes() == "aarch64".as_bytes() }
    pub fn native(): bool { self.host_os.as_bytes() == "linux".as_bytes() }
    pub fn ordinal(): u8 {
        if !self.native() { 2u8 } else if self.is_aarch64() { 1u8 } else { 0u8 }
    }
    pub fn supports_feature(read name: [u8]): bool {
        let name = read name[..]
        if self.is_aarch64() { name == b"neon" } else { name == b"sse" || name == b"sse2" }
    }
}

pub fn hosted_target(): Target {
    Target("x86_64-unknown-linux-gnu", "linux", "x86_64", 64u32, 8u64, VaListAbi.SysV64, "__gxx_personality_v0")
}

pub fn aarch64_linux_target(): Target {
    Target("aarch64-unknown-linux-gnu", "linux", "aarch64", 64u32, 8u64, VaListAbi.Aapcs64, "__gxx_personality_v0")
}

pub fn apple_arm64_target(): Target {
    Target("arm64-apple-macosx15.0", "macos", "aarch64", 64u32, 8u64, VaListAbi.Pointer, "___gxx_personality_v0")
}

pub fn target_from_key(key: u8): Target {
    if key == 2u8 { apple_arm64_target() } else if key == 1u8 { aarch64_linux_target() } else { hosted_target() }
}

pub fn target_triple(): read Text from static { hosted_target().triple }

pub fn target_named(read triple: Text): Target? {
    let hosted = hosted_target()
    if triple.as_bytes() == hosted.triple.as_bytes() { return present(hosted) }
    let aarch64 = aarch64_linux_target()
    if triple.as_bytes() == aarch64.triple.as_bytes() { return present(aarch64) }
    let apple = apple_arm64_target()
    if triple.as_bytes() == apple.triple.as_bytes() { present(apple) } else { none }
}
