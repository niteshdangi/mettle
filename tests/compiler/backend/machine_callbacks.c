#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

int32_t nylon_c_machine_answer(void) { return 42; }
int32_t nylon_c_machine_binary(int32_t (*callback)(int32_t, int32_t)) {
  return callback(20, 22);
}
int32_t nylon_c_machine_stack(int32_t (*callback)(int32_t, int32_t, int32_t,
                                                   int32_t, int32_t, int32_t,
                                                   int32_t, int32_t, int32_t,
                                                   int32_t)) {
  return callback(1, 2, 3, 4, 5, 6, 7, 8, 9, 41);
}
typedef int32_t NylonMachineVector __attribute__((vector_size(16)));
typedef int64_t NylonMachineWideVector __attribute__((vector_size(16)));
struct NylonMachineVectorPair {
  NylonMachineVector first;
  NylonMachineWideVector second;
};
union NylonMachineVectorUnion {
  NylonMachineVector vector;
  double floating;
  uint64_t integer;
};
struct NylonMachineVectorPair
nylon_c_machine_vector_pair(struct NylonMachineVectorPair value) {
  value.first += (NylonMachineVector){1, 1, 1, 1};
  value.second += (NylonMachineWideVector){2, 2};
  return value;
}
union NylonMachineVectorUnion
nylon_c_machine_vector_union(union NylonMachineVectorUnion value) {
  value.vector += (NylonMachineVector){1, 1, 1, 1};
  return value;
}
#if defined(__x86_64__)
typedef int32_t NylonMachineVector256 __attribute__((vector_size(32)));
struct NylonMachineScalarFloat {
  double value;
};
__attribute__((target("avx"))) double
nylon_c_machine_vector_variadic(int count, ...) {
  va_list arguments;
  va_start(arguments, count);
  NylonMachineVector256 vector = va_arg(arguments, NylonMachineVector256);
  double result = vector[0];
  for (int i = 0; i < count; ++i)
    result += va_arg(arguments, double);
  struct NylonMachineScalarFloat last =
      va_arg(arguments, struct NylonMachineScalarFloat);
  va_end(arguments);
  return result + last.value;
}
#endif
NylonMachineVector nylon_c_machine_vector(NylonMachineVector value) {
  return value + (NylonMachineVector){1, 1, 1, 1};
}
int32_t nylon_c_machine_vector_definition(int32_t (*callback)(int32_t, ...)) {
  NylonMachineVector value = {42, 42, 42, 42};
  return callback(1, value, 2, 40.0);
}
NylonMachineVector nylon_c_machine_vector_callback(
    NylonMachineVector (*callback)(NylonMachineVector),
    NylonMachineVector value) {
  return callback(value);
}

static int32_t nylon_zst_drops;
void nylon_c_zst_reset(void) { nylon_zst_drops = 0; }
void nylon_c_zst_drop(void) { ++nylon_zst_drops; }
int32_t nylon_c_zst_count(void) { return nylon_zst_drops; }

struct NylonPair {
  int32_t first;
  int32_t second;
};
struct NylonFloats {
  float first;
  float second;
};
struct NylonMixed {
  double first;
  int32_t second;
};
struct NylonLarge {
  int64_t first;
  int64_t second;
  int64_t third;
};
struct NylonDarwinHfa3 {
  double first;
  double second;
  double third;
};
struct NylonDarwinHfa1 {
  double first;
};
struct NylonDarwinHfa2 {
  double first;
  double second;
};
struct NylonDarwinHfa4 {
  double first;
  double second;
  double third;
  double fourth;
};
struct NylonDarwinHva2 {
  NylonMachineVector first;
  NylonMachineVector second;
};
struct NylonDarwinHva1 {
  NylonMachineVector first;
};
struct NylonDarwinHva3 {
  NylonMachineVector first;
  NylonMachineVector second;
  NylonMachineVector third;
};
struct NylonDarwinHva4 {
  NylonMachineVector first;
  NylonMachineVector second;
  NylonMachineVector third;
  NylonMachineVector fourth;
};
struct NylonDarwinLayoutLeaf {
  uint8_t tag;
  uint64_t value;
};
struct __attribute__((aligned(32))) NylonDarwinLayout {
  uint8_t prefix;
  struct NylonDarwinLayoutLeaf leaf;
  uint32_t tail;
};
struct __attribute__((packed)) NylonDarwinPacked {
  uint8_t tag;
  uint32_t payload;
};
union NylonDarwinLayoutUnion {
  int64_t integer;
  double real;
};
struct NylonDarwinLayoutTagged {
  int32_t tag;
  union {
    int64_t integer;
    double real;
  } payload;
};
struct NylonDarwinHfa3 nylon_c_darwin_hfa(struct NylonDarwinHfa3 value) {
  value.first += 1.0;
  value.second += 1.0;
  value.third += 1.0;
  return value;
}
struct NylonDarwinHfa1 nylon_c_darwin_hfa1(struct NylonDarwinHfa1 value) {
  value.first += 1.0;
  return value;
}
struct NylonDarwinHfa2 nylon_c_darwin_hfa2(struct NylonDarwinHfa2 value) {
  value.first += 1.0;
  value.second += 1.0;
  return value;
}
struct NylonDarwinHfa4 nylon_c_darwin_hfa4(struct NylonDarwinHfa4 value) {
  value.first += 1.0;
  value.second += 1.0;
  value.third += 1.0;
  value.fourth += 1.0;
  return value;
}
struct NylonDarwinHfa1 nylon_c_darwin_hfa1_callback(
    struct NylonDarwinHfa1 (*callback)(struct NylonDarwinHfa1),
    struct NylonDarwinHfa1 value) {
  return callback(value);
}
struct NylonDarwinHva4 nylon_c_darwin_hva4_callback(
    struct NylonDarwinHva4 (*callback)(struct NylonDarwinHva4),
    struct NylonDarwinHva4 value) {
  return callback(value);
}
struct NylonDarwinHfa3 nylon_c_darwin_hfa_callback(
    struct NylonDarwinHfa3 (*callback)(struct NylonDarwinHfa3),
    struct NylonDarwinHfa3 value) {
  return callback(value);
}
struct NylonDarwinHva2 nylon_c_darwin_hva(struct NylonDarwinHva2 value) {
  value.first += (NylonMachineVector){1, 1, 1, 1};
  value.second += (NylonMachineVector){2, 2, 2, 2};
  return value;
}
struct NylonDarwinHva1 nylon_c_darwin_hva1(struct NylonDarwinHva1 value) {
  value.first += (NylonMachineVector){1, 1, 1, 1};
  return value;
}
struct NylonDarwinHva3 nylon_c_darwin_hva3(struct NylonDarwinHva3 value) {
  value.first += (NylonMachineVector){1, 1, 1, 1};
  value.second += (NylonMachineVector){2, 2, 2, 2};
  value.third += (NylonMachineVector){3, 3, 3, 3};
  return value;
}
struct NylonDarwinHva4 nylon_c_darwin_hva4(struct NylonDarwinHva4 value) {
  value.first += (NylonMachineVector){1, 1, 1, 1};
  value.second += (NylonMachineVector){2, 2, 2, 2};
  value.third += (NylonMachineVector){3, 3, 3, 3};
  value.fourth += (NylonMachineVector){4, 4, 4, 4};
  return value;
}
struct NylonDarwinHva2 nylon_c_darwin_hva_callback(
    struct NylonDarwinHva2 (*callback)(struct NylonDarwinHva2),
    struct NylonDarwinHva2 value) {
  return callback(value);
}
int32_t nylon_c_darwin_large_callback(
    struct NylonLarge (*callback)(struct NylonLarge)) {
  struct NylonLarge value = {10, 12, 20};
  struct NylonLarge result = callback(value);
  return result.first == 11 && result.second == 13 && result.third == 21;
}
int32_t nylon_c_darwin_variadic(int32_t count, ...) {
  va_list arguments;
  va_start(arguments, count);
  // HVA precedes HFA: Apple clang's caller and va_arg disagree on HVA
  // alignment directly after a 24-byte HFA, so C itself cannot round-trip it.
  struct NylonDarwinHva2 hva = va_arg(arguments, struct NylonDarwinHva2);
  struct NylonDarwinHfa3 hfa = va_arg(arguments, struct NylonDarwinHfa3);
  struct NylonLarge large = va_arg(arguments, struct NylonLarge);
  va_end(arguments);
  return count == 3 && hfa.first == 1.0 && hfa.second == 2.0 &&
         hfa.third == 3.0 && hva.first[0] == 4 && hva.second[3] == 5 &&
         large.first == 10 && large.second == 12 && large.third == 20;
}
int32_t nylon_c_darwin_variadic_definition(int32_t (*callback)(int32_t, ...)) {
  struct NylonDarwinHfa3 hfa = {1.0, 2.0, 3.0};
  struct NylonDarwinHva2 hva = {(NylonMachineVector){4, 4, 4, 4},
                                 (NylonMachineVector){5, 5, 5, 5}};
  struct NylonLarge large = {10, 12, 20};
  return callback(3, hva, hfa, large);
}
int32_t nylon_c_darwin_layout_metrics(size_t size, size_t alignment,
                                       size_t leaf_offset, size_t value_offset,
                                       size_t tail_offset) {
  return size == sizeof(struct NylonDarwinLayout) &&
         alignment == _Alignof(struct NylonDarwinLayout) &&
         leaf_offset == offsetof(struct NylonDarwinLayout, leaf) &&
         value_offset == offsetof(struct NylonDarwinLayout, leaf) +
                             offsetof(struct NylonDarwinLayoutLeaf, value) &&
         tail_offset == offsetof(struct NylonDarwinLayout, tail);
}
struct NylonDarwinPacked
nylon_c_darwin_packed_echo(struct NylonDarwinPacked value) {
  value.payload += 1;
  return value;
}
int32_t nylon_c_darwin_layout_extra_metrics(
    size_t union_size, size_t union_alignment, size_t tagged_size,
    size_t tagged_alignment, size_t transparent_size,
    size_t transparent_alignment) {
  return union_size == sizeof(union NylonDarwinLayoutUnion) &&
         union_alignment == _Alignof(union NylonDarwinLayoutUnion) &&
         tagged_size == sizeof(struct NylonDarwinLayoutTagged) &&
         tagged_alignment == _Alignof(struct NylonDarwinLayoutTagged) &&
         offsetof(struct NylonDarwinLayoutTagged, tag) == 0 &&
         offsetof(struct NylonDarwinLayoutTagged, payload) ==
             _Alignof(union NylonDarwinLayoutUnion) &&
         transparent_size == sizeof(uint64_t) &&
         transparent_alignment == _Alignof(uint64_t);
}
union NylonDarwinLayoutUnion
nylon_c_darwin_layout_union(union NylonDarwinLayoutUnion value) {
  value.integer += 1;
  return value;
}
struct NylonDarwinLayoutTagged
nylon_c_darwin_layout_tagged(struct NylonDarwinLayoutTagged value) {
  if (value.tag == 7)
    value.payload.integer += 1;
  return value;
}
uint64_t nylon_c_darwin_layout_transparent(uint64_t value) {
  return value + 1;
}
_Bool nylon_c_darwin_bool_roundtrip(_Bool value) { return value; }
_Bool nylon_c_darwin_bool_callback(_Bool (*callback)(_Bool), _Bool value) {
  return callback(value);
}
// nylon `char` is a Unicode scalar passed as uint32_t (char32_t).
uint32_t nylon_c_darwin_char_next(uint32_t value) { return value + 1; }
uint32_t nylon_c_darwin_char_callback(uint32_t (*callback)(uint32_t),
                                       uint32_t value) {
  return callback(value) == 0x1F601u ? 0x10FFFFu : 0;
}
int32_t nylon_c_darwin_variadic_float_definition(
    int32_t (*callback)(int32_t, ...)) {
  return callback(1, (float)42.0f);
}
#if defined(NYLON_DARWIN_PROBE)
extern int32_t nylon_darwin_exported_increment(int32_t);
int32_t nylon_c_darwin_exported_call(int32_t value) {
  return nylon_darwin_exported_increment(value);
}
#endif
int32_t nylon_c_darwin_asm_call(int32_t (*callback)(int32_t, int32_t),
                                 int32_t left, int32_t right) {
  return callback(left, right);
}
int32_t
nylon_c_darwin_volatile_observe(int32_t (*callback)(volatile int32_t *)) {
  volatile int32_t value = 40;
  int32_t before = callback(&value);
  return before == 41 && value == 42 ? 42 : -1;
}
#if defined(__aarch64__)
void nylon_c_darwin_neon_transform(const int32_t *left, const int32_t *right,
                                    int32_t *output) {
  int32x4_t first = vld1q_s32(left);
  int32x4_t second = vld1q_s32(right);
  vst1q_s32(output, vaddq_s32(first, second));
}
#endif
struct NylonAlignedWide {
  __int128 value;
};
int32_t nylon_c_aligned_wide_stack(int64_t a, int64_t b, int64_t c, int64_t d,
                                    int64_t e, int64_t f, int64_t g, int64_t h,
                                    int32_t marker,
                                    struct NylonAlignedWide q) {
  return a + b + c + d + e + f + g + h == 36 && marker == 9 && q.value == 77;
}
int32_t nylon_c_aligned_wide_callback(
    int32_t (*callback)(int64_t, int64_t, int64_t, int64_t, int64_t, int64_t,
                        int64_t, int64_t, int32_t, struct NylonAlignedWide)) {
  return callback(1, 2, 3, 4, 5, 6, 7, 8, 9, (struct NylonAlignedWide){77});
}
int32_t nylon_c_aligned_wide_varargs(int32_t first, ...) {
  va_list arguments;
  va_start(arguments, first);
  int32_t marker = va_arg(arguments, int);
  struct NylonAlignedWide q = va_arg(arguments, struct NylonAlignedWide);
  int32_t tail = va_arg(arguments, int);
  va_end(arguments);
  return first == 1 && marker == 5 && q.value == 77 && tail == 6;
}
struct __attribute__((packed)) NylonPacked {
  uint8_t first;
  int32_t second;
};
int32_t nylon_c_static_storage(const int32_t *value, int32_t *count) {
  *count += *value - 1;
  return *value;
}
int32_t nylon_c_variadic_definition_scalars(int32_t (*callback)(int32_t,
                                                                 ...)) {
  return callback(2, 20, 22);
}
int32_t nylon_c_variadic_definition_aggregates(int32_t (*callback)(int32_t,
                                                                    ...)) {
  struct NylonMixed mixed = {20.0, 22};
  struct NylonPair pair = {20, 22};
  struct NylonFloats floats = {20.0f, 22.0f};
  struct NylonLarge large = {10, 12, 20};
  struct NylonPacked packed = {20, 22};
  return callback(1, mixed, INT64_C(1), INT64_C(2), INT64_C(3), INT64_C(4),
                  INT64_C(5), INT64_C(6), INT64_C(7), INT64_C(8), INT64_C(9),
                  INT64_C(10), pair, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0,
                  9.0, 10.0, floats, large, packed);
}
int32_t nylon_c_variadic_definition_wide(int32_t (*callback)(int32_t, ...)) {
  struct Triple {
    double first, second, third;
  } triple = {10.0, 12.0, 20.0};
  __int128 wide = ((__int128)1 << 100) + 42;
  return callback(1, triple, wide, 42);
}
struct NylonTagged {
  int32_t tag;
  union {
    int64_t integer;
    double real;
  } payload;
};
struct NylonTinyTagged {
  uint8_t tag;
  union {
    uint8_t byte;
    uint64_t wide;
  } payload;
};
struct NylonTinyTagged nylon_c_tiny_tagged(struct NylonTinyTagged value) {
  if (value.tag == 9)
    value.payload.byte += 1;
  return value;
}
int8_t nylon_c_transparent_callback(int8_t (*callback)(int8_t), int8_t value) {
  return callback(value);
}
double nylon_c_transparent_double(double value) { return value + 1.0; }
union NylonUnion {
  int64_t integer;
  double real;
};
union NylonDoubleUnion {
  double first;
  double second;
};
union NylonUnion nylon_c_union(union NylonUnion value) {
  value.integer += 1;
  return value;
}
union NylonDoubleUnion nylon_c_double_union(union NylonDoubleUnion value,
                                              double increment) {
  value.first += increment;
  return value;
}
struct NylonTagged nylon_c_tagged(struct NylonTagged value) {
  if (value.tag == 7)
    value.payload.integer += 1;
  if (value.tag == 11)
    value.payload.real += 1.0;
  return value;
}
size_t nylon_c_tagged_size(void) { return sizeof(struct NylonTagged); }
uint8_t nylon_c_byte_enum(uint8_t value) { return value + 1; }
int32_t nylon_c_enum_variadic(int count, ...) {
  va_list arguments;
  va_start(arguments, count);
  int32_t result = 0;
  for (int i = 0; i < count; ++i)
    result += va_arg(arguments, int);
  va_end(arguments);
  return result;
}

int64_t nylon_c_integer(int8_t first, uint8_t second, int64_t third) {
  return first + second + third;
}
struct NylonPair nylon_c_pair(struct NylonPair value) {
  if (value.first != 19 || value.second != 22)
    return (struct NylonPair){0, 0};
  value.first += 1;
  value.second += 1;
  return value;
}
extern struct NylonPair nylon_export_pair(struct NylonPair value);
struct NylonPair nylon_c_call_export(struct NylonPair value) {
  if (value.first != 19 || value.second != 22)
    return (struct NylonPair){0, 0};
  return nylon_export_pair(value);
}
struct NylonFloats nylon_c_floats(struct NylonFloats value) {
  if (value.first != 19.0f || value.second != 22.0f)
    return (struct NylonFloats){0.0f, 0.0f};
  value.first += 1.0f;
  value.second += 1.0f;
  return value;
}
struct NylonMixed nylon_c_mixed(struct NylonMixed value) {
  if (value.first != 19.0 || value.second != 22)
    return (struct NylonMixed){0.0, 0};
  value.first += 1.0;
  value.second += 1;
  return value;
}
struct NylonLarge nylon_c_large(struct NylonLarge value) {
  if (value.first != 10 || value.second != 11 || value.third != 18)
    return (struct NylonLarge){0, 0, 0};
  value.first += 1;
  value.second += 1;
  value.third += 1;
  return value;
}
struct NylonPacked nylon_c_packed(struct NylonPacked value) {
  if (value.first != 19 || value.second != 22)
    return (struct NylonPacked){0, 0};
  value.first += 1;
  value.second += 1;
  return value;
}
double nylon_c_variadic(int count, ...) {
  va_list arguments;
  va_start(arguments, count);
  double result = 0.0;
  for (int i = 0; i < count; ++i)
    result += va_arg(arguments, double);
  va_end(arguments);
  return result;
}
int32_t nylon_c_callback(int32_t (*callback)(void *, int32_t), void *context,
                          int32_t value) {
  return callback(context, value);
}
size_t nylon_c_pair_size(void) { return sizeof(struct NylonPair); }
size_t nylon_c_packed_offset(void) {
  return offsetof(struct NylonPacked, second);
}

struct __attribute__((packed)) NylonPackedInner {
  uint64_t value;
};
struct NylonPackedOuter {
  uint8_t prefix;
  struct NylonPackedInner payload;
};
struct NylonPackedOuter nylon_c_nested_packed(struct NylonPackedOuter value) {
  value.payload.value += 1;
  return value;
}
struct NylonPackedOuter nylon_c_nested_packed_callback(
    struct NylonPackedOuter (*callback)(struct NylonPackedOuter),
    struct NylonPackedOuter value) {
  return callback(value);
}
struct NylonPackedInner nylon_c_packed_inner(struct NylonPackedInner value) {
  value.value += 1;
  return value;
}
struct __attribute__((packed)) NylonOffsetInner {
  uint8_t pad;
  uint64_t value;
};
struct NylonRepairedOuter {
  uint8_t prefix[7];
  struct NylonOffsetInner payload;
};
struct NylonRepairedOuter nylon_c_repaired_packed(
    struct NylonRepairedOuter value) {
  value.payload.value += 1;
  return value;
}
