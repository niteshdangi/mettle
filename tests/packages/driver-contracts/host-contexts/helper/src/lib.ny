@cfg(all(feature = "host", feature = "helper_ready"))
pub fn host_value(): i32 { 99 }
@cfg(not(all(feature = "host", feature = "helper_ready")))
pub fn host_value(): i32 { 0 }

@cfg(all(feature = "target", feature = "helper_ready"))
pub fn target_value(): i32 { 1 }
@cfg(not(all(feature = "target", feature = "helper_ready")))
pub fn target_value(): i32 { 0 }
