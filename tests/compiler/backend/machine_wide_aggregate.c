#include <stdarg.h>
#include <stdint.h>

typedef int32_t NylonMachineVector256 __attribute__((vector_size(32)));
struct NylonMachineWideAggregate {
  NylonMachineVector256 value;
};

struct NylonMachineWideAggregate
nylon_c_machine_wide_aggregate(struct NylonMachineWideAggregate value) {
  value.value += (NylonMachineVector256){1, 1, 1, 1, 1, 1, 1, 1};
  return value;
}

extern struct NylonMachineWideAggregate
    nylon_wide_aggregate_identity(struct NylonMachineWideAggregate);

struct NylonMachineWideAggregate
nylon_c_machine_wide_callback(struct NylonMachineWideAggregate value) {
  return nylon_wide_aggregate_identity(value);
}

double nylon_c_machine_wide_variadic(int count, ...) {
  va_list arguments;
  va_start(arguments, count);
  struct NylonMachineWideAggregate value =
      va_arg(arguments, struct NylonMachineWideAggregate);
  double result = value.value[0];
  for (int i = 0; i < count; ++i)
    result += va_arg(arguments, double);
  struct ScalarFloat {
    double value;
  };
  result += va_arg(arguments, struct ScalarFloat).value;
  va_end(arguments);
  return result;
}
