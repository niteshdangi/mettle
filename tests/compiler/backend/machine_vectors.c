#include <stdint.h>

typedef int32_t NylonMachineVector256 __attribute__((vector_size(32)));

NylonMachineVector256
nylon_c_machine_vector256(NylonMachineVector256 value) {
  return value + (NylonMachineVector256){1, 1, 1, 1, 1, 1, 1, 1};
}
