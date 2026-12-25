/* labelle-web#29: a threaded emcc build using the features wasm-opt rejects
 * unless they are enabled explicitly (emcc strips the target-features
 * section): atomics/shared memory, bulk memory (memory.fill/copy) and
 * non-trapping float-to-int. CI links it with -pthread and runs the export's
 * real wasm-opt pass over the result (`zig build test-provider
 * -Dwasm-opt-fixture=... -Dwasm-opt=...`). */
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <stdatomic.h>
static atomic_int counter;
static char buf_a[4096], buf_b[4096];
static void *work(void *arg) { for (int i = 0; i < 1000; i++) atomic_fetch_add(&counter, 1); return arg; }
int main(int argc, char **argv) {
  memset(buf_a, argc, sizeof buf_a);           /* memory.fill */
  memcpy(buf_b, buf_a, sizeof buf_a);          /* memory.copy */
  volatile float f = 3.7f * argc; int n = (int)f; /* trunc_sat */
  pthread_t t[4];
  for (int i = 0; i < 4; i++) pthread_create(&t[i], 0, work, 0);
  for (int i = 0; i < 4; i++) pthread_join(t[i], 0);
  printf("counter=%d n=%d b=%d\n", atomic_load(&counter), n, buf_b[10]);
  return 0;
}
