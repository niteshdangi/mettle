#pragma once

#include <cstdint>

extern "C" {
using NylonAction = void (*)(void *);
using NylonCleanup = void (*)(void *, std::int32_t);
using NylonPanicWrite = void (*)(void *, const std::uint8_t *, std::uint64_t);
using NylonPanicRender = void (*)(void *, NylonPanicWrite, void *);
struct NylonPanicHookInfo {
  const std::uint8_t *payload;
  std::uint64_t payloadLength;
  const std::uint8_t *file;
  std::uint64_t fileLength;
  std::uint64_t line;
  std::uint64_t column;
};
void nylon_rt_run(void *context, NylonAction body, NylonCleanup cleanup);
void nylon_rt_run_c(void *context, NylonAction body,
                     NylonCleanup cleanup) noexcept;
// Bracket the cleanup that generated code runs from a landing pad while a
// panic is in flight; `failed` ends the process when that cleanup panics.
void nylon_rt_unwind_begin(void) noexcept;
void nylon_rt_unwind_end(void) noexcept;
[[noreturn]] void nylon_rt_unwind_failed(void) noexcept;
void nylon_rt_cleanup(void *context, NylonCleanup cleanup,
                       std::int32_t unwinding);
void nylon_rt_replace(void *context, NylonCleanup destroyOld,
                       NylonAction install);
std::int32_t nylon_rt_catch(void *context, NylonAction body);
// Returns zero on normal return, or the panic code and an owned opaque payload.
std::int32_t nylon_rt_catch_payload(void *context, NylonAction body,
                                     void **payload);
std::int32_t nylon_rt_panic_payload_code(void *payload);
// The message view stays valid until the opaque payload is freed.
const std::uint8_t *nylon_rt_panic_payload_message(void *payload,
                                                    std::uint64_t *length);
void nylon_rt_panic_payload_free(void *payload);
[[noreturn]] void nylon_rt_panic(std::int32_t code);
// Source-level panic hook: reports `message` on stderr, then unwinds with the
// message panic code that `nylon_rt_main` maps to status 101 if uncaught.
[[noreturn]] void
nylon_rt_panic_message(const std::uint8_t *message, std::uint64_t length,
                        const std::uint8_t *file, std::uint64_t fileLength,
                        std::uint64_t line, std::uint64_t column);
[[noreturn]] void nylon_rt_panic_fmt(void *context, NylonPanicRender render,
                                      const std::uint8_t *file,
                                      std::uint64_t fileLength,
                                      std::uint64_t line, std::uint64_t column);
// Replaces the default stderr report of `nylon_rt_panic_message` (clearing
// restores it). The hook runs before unwinding starts, must not panic, and
// does not change the exit status.
using NylonPanicHook = void (*)(const NylonPanicHookInfo *);
void nylon_rt_set_panic_hook(NylonPanicHook hook);
// Atomically takes the custom hook and restores the default reporter.
NylonPanicHook nylon_rt_take_panic_hook();
void nylon_rt_clear_panic_hook();
std::int32_t nylon_rt_panicking();
std::int32_t nylon_rt_main(void *context, NylonAction body);
}
