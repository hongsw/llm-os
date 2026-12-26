/* Keeps ggml's pool threads on different CPUs.
 *
 * ggml's threads spin at every graph node until all of them have arrived. Two
 * of them on one CPU cost a scheduler time slice per node: 0.4 tok/s instead
 * of 50. Linux moves such threads apart. Asterinas gives a thread its CPU when
 * it is spawned and never moves it; sched_setaffinity only stores the mask,
 * and a new thread does not inherit it, so pinning does nothing there. What a
 * program can do is look where the threads landed (that is final) and create
 * the pool again until they are apart. The kernel goes round robin over the
 * CPUs, so the next try starts from another one.
 *
 * A header of its own so that thread_placement_test.cpp can run it on a host.
 */
#pragma once
#include "ggml.h"
#include "ggml-cpu.h"

#include <set>
#include <sys/syscall.h>
#include <unistd.h>
#include <vector>

namespace llmos {

// Not sched_getcpu(): musl asks the vDSO first, and on Asterinas that answers
// 123 on every CPU. The system call is right.
inline int current_cpu() {
    unsigned cpu = 0;
    return syscall(SYS_getcpu, &cpu, nullptr, nullptr) == 0 ? (int)cpu : -1;
}

inline void record_cpu(ggml_tensor *, const ggml_tensor *, int ith, int, void *cpus) {
    static_cast<int *>(cpus)[ith] = current_cpu();
}

// The CPU each pool thread runs on right now; [0] is the calling thread.
// Empty when it cannot be told.
inline std::vector<int> pool_cpus(ggml_threadpool *pool, int n_threads) {
    std::vector<int> cpus((size_t)n_threads, -1);
    ggml_context *ctx = ggml_init({ggml_tensor_overhead() * 4 + ggml_graph_overhead() + 1024, nullptr, false});
    if (!ctx) return {};
    ggml_tensor *t = ggml_map_custom1(ctx, ggml_new_tensor_1d(ctx, GGML_TYPE_F32, 1), record_cpu, GGML_N_TASKS_MAX, cpus.data());
    ggml_cgraph *graph = ggml_new_graph(ctx);
    ggml_build_forward_expand(graph, t);
    ggml_cplan plan = ggml_graph_plan(graph, n_threads, pool);
    std::vector<uint8_t> work(plan.work_size + 1);
    plan.work_data = work.data();
    const bool ok = ggml_graph_compute(graph, &plan) == GGML_STATUS_SUCCESS;
    ggml_free(ctx);
    for (int c : cpus) if (!ok || c < 0) return {};
    return cpus;
}

inline bool all_apart(const std::vector<int> &cpus) {
    return std::set<int>(cpus.begin(), cpus.end()).size() == cpus.size();
}

struct placed_pool {
    ggml_threadpool *pool = nullptr;
    std::vector<int> cpus; // where its threads were last seen
    int tries = 0;         // pools created
};

// A pool whose threads (the caller included) are on different CPUs, or the
// last one tried. With more threads than CPUs there is nothing to look for.
inline placed_pool new_pool_apart(int n_threads, int max_tries = 64) {
    placed_pool r;
    const bool possible = n_threads <= (int)sysconf(_SC_NPROCESSORS_ONLN);
    for (;;) {
        ggml_threadpool_params tp = ggml_threadpool_params_default(n_threads);
        r.pool = ggml_threadpool_new(&tp);
        r.tries++;
        if (!r.pool) return r;
        r.cpus = pool_cpus(r.pool, n_threads);
        if (!possible || r.cpus.empty() || all_apart(r.cpus) || r.tries >= max_tries) return r;
        ggml_threadpool_free(r.pool);
        // Another CPU's queue may be the longer one for a moment (a busy
        // screen); let that pass.
        usleep(1000);
    }
}

} // namespace llmos
