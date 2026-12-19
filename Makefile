# llm-os: build and boot with `make`. Everything compiles in Docker; the host
# needs Docker with buildx (x86-64 Linux) and, for KVM, a writable /dev/kvm.
# qemu-system-x86_64 is optional: scripts/qemu.sh falls back to a container.
BUILD ?= build

.DEFAULT_GOAL := help
.PHONY: help all release initramfs kernel-linux-min kernel-asterinas kernel-linux model model-volume model-7b model-volume-7b run run-7b run-asterinas run-linux iex clean

## help:              list targets
help:
	@grep -E '^## [a-z0-9-]+:' $(MAKEFILE_LIST) | sed -E 's/^## /  /'

## all:               image (NIF + beam.smp + release + initramfs) and the default kernel (linux-min)
all:
	scripts/build.sh all

## release:           Rust NIF, relinked beam.smp, mix release     -> build/rootfs
release:
	scripts/build.sh release

## initramfs:         release + initramfs                          -> build/initramfs.cpio.gz
initramfs:
	scripts/build.sh initramfs

## kernel-linux-min:  default kernel, minimal Linux LTS             -> build/vmlinuz-min
kernel-linux-min:
	scripts/build.sh kernel-linux-min

## kernel-asterinas:  optional Asterinas kernel with upstream's + our patches -> build/asterinas/
kernel-asterinas:
	scripts/build.sh kernel-asterinas

## kernel-linux:      stock Linux reference kernel (comparison)    -> build/vmlinux-m0
kernel-linux:
	scripts/build.sh kernel-linux

## model:             download Qwen2.5-0.5B-Instruct Q4_K_M + tokenizer, verify checksums -> build/models
model:
	scripts/fetch-model.sh

## model-volume:      pack build/models into an ext2 volume        -> build/model.raw
model-volume:
	scripts/mkmodel-volume.sh

## model-7b:          download Qwen2.5-7B-Instruct Q4_K_M (4.7 GB), verify checksum -> build/models-7b
model-7b:
	scripts/fetch-model.sh 7b

## model-volume-7b:   pack build/models-7b into an ext2 volume     -> build/model-7b.raw
model-volume-7b:
	LABEL=llmos-models-7b scripts/mkmodel-volume.sh $(BUILD)/models-7b $(BUILD)/model-7b.raw

## run:               boot on linux-min; API and chat page on http://127.0.0.1:18080
run:
	scripts/run.sh

## run-7b:            the same with the 7B model: 10 GB guest, 6 vCPUs
run-7b:
	MODEL_IMG=$(BUILD)/model-7b.raw MEM=10G SMP=6 scripts/run.sh

## run-asterinas:     the same on Asterinas (make kernel-asterinas first)
run-asterinas:
	KERNEL=asterinas scripts/run.sh

## run-linux:         the same on the stock Linux reference kernel
run-linux:
	KERNEL=linux scripts/run.sh

## iex:               boot on linux-min into IEx
iex:
	MODE=iex scripts/run.sh

## clean:             remove build/
clean:
	rm -rf $(BUILD)
