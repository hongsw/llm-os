# Asterinas upstream contribution and validation notes

This note separates a public upstream contribution from a local validation
experiment. It records only reproducible, public-facing facts; it does not
change the Asterinas upstream project.

## Public upstream contribution: #4487

[Asterinas PR #4487: Enforce `PATH_MAX` in `make_abs_path`](https://github.com/asterinas/asterinas/pull/4487)
is a submitted upstream contribution. It enforces the pathname boundary in
`make_abs_path` and adds a `getcwd` boundary regression test. At the time this
note was written, the PR was open for review and its GitHub check-run summary
reported 59 completed, successful checks.

## Separate RISC-V FPU validation experiment

The RISC-V FPU work described here is an unsubmitted independent experiment;
it is not a change submitted by this repository to Asterinas. It is related to
[Asterinas PR #3493: Add RISC-V FPU regression test](https://github.com/asterinas/asterinas/pull/3493),
but should not be attributed to that public PR or treated as an upstream
result.

The Asterinas RISC-V guest test exercised three boundaries using D-extension
FP registers and `fcsr`:

1. A raw `ecall` syscall preserves the interrupted FP state.
2. Signal delivery starts the handler with reset FP state, and `rt_sigreturn`
   restores the interrupted state.
3. A fork-like `clone` child inherits the FP state while the parent's state is
   preserved.

All three checks passed in the Asterinas guest. The broader RISC-V regression
run still ended with four netlink assertion failures. Running the same
regression suite from an unmodified upstream baseline reproduced those same
four failures, so they are not evidence against the separate FPU experiment.

## Linux comparison scope

An isolated RISC-V Linux comparison was run through `qemu-riscv64-static`
user-mode emulation. It preserved FP state across the syscall and clone cases
and restored the interrupted state after the signal handler returned. Unlike
the Asterinas guest result, the handler did not begin with reset FP state.

This is a useful behavioral contrast, not a native RISC-V Linux-kernel
verification: qemu-user translates guest syscalls and signal delivery through
the host Linux process. A real RISC-V Linux guest/kernel FPU-context run has
not been completed, so no equivalence claim is made.

## Reproduction outline

Build and run the Asterinas guest regression suite with the project's pinned
development image:

```sh
docker run --rm --privileged --network=host -v /dev:/dev \
  -v "$PWD:/root/asterinas" -w /root/asterinas \
  asterinas/kernel-dev:0.19.0-20261012 \
  bash -lc 'make run_kernel TARGET_ARCH=riscv64 AUTO_TEST=regression'
```

Compare any FPU result with an unmodified upstream checkout as well as the
experiment checkout, and keep the Linux qemu-user result labeled as
user-mode-only evidence.
