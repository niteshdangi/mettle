#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>

struct NylonSnapshotBytes {
  uint8_t data[1025];
};
struct NylonSnapshotWords {
  uint64_t data[129];
};

struct NylonSnapshotBytes
nylon_c_snapshot_bytes(struct NylonSnapshotBytes value) {
  for (size_t i = 0; i < 1025; ++i)
    value.data[i] = (uint8_t)(value.data[i] + i % 5 + 1);
  return value;
}

struct NylonSnapshotWords
nylon_c_snapshot_words(struct NylonSnapshotWords value) {
  for (size_t i = 0; i < 129; ++i)
    value.data[i] += i % 7 + 1;
  return value;
}

struct NylonSnapshotBytes
nylon_c_snapshot_wrapped(struct NylonSnapshotBytes value) {
  return nylon_c_snapshot_bytes(value);
}

struct NylonSnapshotBytes nylon_c_snapshot_variadic_bytes(int32_t count,
                                                            ...) {
  va_list arguments;
  va_start(arguments, count);
  struct NylonSnapshotBytes value =
      va_arg(arguments, struct NylonSnapshotBytes);
  va_end(arguments);
  if (count != 1)
    value.data[1024] = 255;
  return nylon_c_snapshot_bytes(value);
}

int32_t nylon_c_snapshot_bytes_callback(
    struct NylonSnapshotBytes (*callback)(struct NylonSnapshotBytes),
    struct NylonSnapshotBytes value) {
  struct NylonSnapshotBytes expected = nylon_c_snapshot_bytes(value);
  struct NylonSnapshotBytes observed = callback(value);
  for (size_t i = 0; i < 1025; ++i)
    if (observed.data[i] != expected.data[i])
      return 0;
  return 1;
}

int32_t nylon_c_snapshot_words_callback(
    struct NylonSnapshotWords (*callback)(struct NylonSnapshotWords),
    struct NylonSnapshotWords value) {
  struct NylonSnapshotWords expected = nylon_c_snapshot_words(value);
  struct NylonSnapshotWords observed = callback(value);
  for (size_t i = 0; i < 129; ++i)
    if (observed.data[i] != expected.data[i])
      return 0;
  return 1;
}

extern struct NylonSnapshotBytes
nylon_snapshot_export_bytes(struct NylonSnapshotBytes value);
extern struct NylonSnapshotWords
nylon_snapshot_export_words(struct NylonSnapshotWords value);
extern struct NylonSnapshotBytes nylon_snapshot_export_variadic(int32_t count,
                                                                  ...);

int32_t nylon_c_snapshot_exports(void) {
  struct NylonSnapshotBytes bytes;
  struct NylonSnapshotWords words;
  for (size_t i = 0; i < 1025; ++i)
    bytes.data[i] = (uint8_t)(i % 31);
  for (size_t i = 0; i < 129; ++i)
    words.data[i] = (uint64_t)i * 17 + 2;
  struct NylonSnapshotBytes direct = nylon_snapshot_export_bytes(bytes);
  struct NylonSnapshotWords aligned = nylon_snapshot_export_words(words);
  struct NylonSnapshotBytes variadic =
      nylon_snapshot_export_variadic(1, bytes);
  for (size_t i = 0; i < 1025; ++i) {
    uint8_t original = (uint8_t)(i % 31);
    uint8_t expected = (uint8_t)(original + i % 5 + 1);
    if (bytes.data[i] != original || direct.data[i] != expected ||
        variadic.data[i] != expected)
      return 0;
  }
  for (size_t i = 0; i < 129; ++i) {
    uint64_t original = (uint64_t)i * 17 + 2;
    if (words.data[i] != original || aligned.data[i] != original + i % 7 + 1)
      return 0;
  }
  return 1;
}
