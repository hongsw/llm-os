// Host test of thread_placement.h. With L = a llama.cpp checkout built in $L/build:
//   c++ -std=c++17 -I$L/ggml/include native/llama_shim/thread_placement_test.cpp \
//     -L$L/build/bin -lggml -lggml-cpu -lggml-base -Wl,-rpath,$L/build/bin -o /tmp/thread_placement_test
//   /tmp/thread_placement_test
#include "thread_placement.h"

#include <cstdio>
#include <sched.h>

static int failed = 0;
static void check(const char *name, bool ok) {
    std::printf("%s %s\n", ok ? "PASS" : "FAIL", name);
    failed += !ok;
}

int main() {
    using namespace llmos;
    check("different CPUs are apart", all_apart({0, 1, 3}));
    check("a shared CPU is not", !all_apart({1, 0, 1}));

    placed_pool p = new_pool_apart(2);
    check("two threads end up apart", p.pool && p.cpus.size() == 2 && all_apart(p.cpus));
    check("every thread reports a CPU", pool_cpus(p.pool, 2).size() == 2);
    ggml_threadpool_free(p.pool);

    // All of the process on one CPU: what a bad placement on Asterinas looks like.
    cpu_set_t one, all;
    sched_getaffinity(0, sizeof all, &all);
    CPU_ZERO(&one);
    CPU_SET(current_cpu(), &one);
    sched_setaffinity(0, sizeof one, &one);
    p = new_pool_apart(2, 3);
    check("a shared CPU is seen and tried again, but not for ever", p.pool && p.tries == 3 && !all_apart(p.cpus));
    ggml_threadpool_free(p.pool);
    sched_setaffinity(0, sizeof all, &all);

    p = new_pool_apart((int)sysconf(_SC_NPROCESSORS_ONLN) + 1);
    check("more threads than CPUs: one try", p.pool && p.tries == 1);
    ggml_threadpool_free(p.pool);
    return failed != 0;
}
