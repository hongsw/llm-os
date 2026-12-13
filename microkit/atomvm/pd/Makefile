BUILD_DIR ?= build
# These are deliberately inputs rather than paths from the developer who
# first built the probe.  The exact AtomVM revision is checked below.
MICROKIT_SDK ?=
MICROKIT_BOARD ?= x86_64_generic
MICROKIT_CONFIG ?= debug
ATOMVM_SOURCE_DIR ?=
ATOMVM_REV := ff993a80963298b532c1e573f883951ecaac9fef
PACKBEAM ?= $(ATOMVM_SOURCE_DIR)/tools/packbeam/PackBEAM
GPERF ?= gperf
CLANG ?= clang
CROSS_LD ?= x86_64-linux-gnu-ld
BOARD_DIR := $(MICROKIT_SDK)/board/$(MICROKIT_BOARD)/$(MICROKIT_CONFIG)
# GCC 15 emits .base64 for the embedded AVM but the SDK's GNU as 2.42 cannot
# assemble that directive.  Clang emits ordinary .byte records and uses the
# same x86-64 ABI as the SDK.
# The user-local binutils build is used by PackBEAM tooling; its ld needs a
# private libbfd loader path on this host, so use the SDK-compatible system
# cross linker for the final, fully freestanding ELF.
MICROKIT_TOOL := $(MICROKIT_SDK)/bin/microkit
CFLAGS := -nostdlib -ffreestanding -fno-builtin -fno-stack-protector -ffunction-sections -fdata-sections -DAVM_NO_SMP -DAVM_DISABLE_TASK_DRIVER -DENABLE_ADVANCED_TRACE -g -O2 -Wall -Werror -MMD -MP -Ifreestanding_include -I$(BUILD_DIR) -I$(BOARD_DIR)/include -I$(ATOMVM_SOURCE_DIR)/src/libAtomVM
LDFLAGS := -L$(BOARD_DIR)/lib
CORE := atom atomshashtable atom_table avmpack bif bitstring context debug defaultatoms dictionary externalterm globalcontext iff interop mailbox memory module nifs port refc_binary resources scheduler stacktrace term timer_list unicode valueshashtable
CORE_OBJS := $(addprefix $(BUILD_DIR)/,$(addsuffix .o,$(CORE)))
OBJS := $(BUILD_DIR)/pd.o $(BUILD_DIR)/atomvm_microkit_sys.o $(BUILD_DIR)/freestanding_libc.o $(BUILD_DIR)/service_avm.o $(CORE_OBJS)
DEPS := $(OBJS:.o=.d)
GLEAM_INPUTS := ../gleam/gleam.toml $(shell find ../gleam/src -type f -name '*.*' -print)

all: $(BUILD_DIR)/loader.img

.PHONY: check-config
check-config:
	@test -n "$(MICROKIT_SDK)" || { echo "Set MICROKIT_SDK to the Microkit SDK root" >&2; exit 2; }
	@test -x "$(MICROKIT_TOOL)" || { echo "Microkit tool not found: $(MICROKIT_TOOL)" >&2; exit 2; }
	@test -d "$(BOARD_DIR)/include" && test -d "$(BOARD_DIR)/lib" || { echo "Microkit board/config not found: $(BOARD_DIR)" >&2; exit 2; }
	@test -n "$(ATOMVM_SOURCE_DIR)" && test -d "$(ATOMVM_SOURCE_DIR)/src/libAtomVM" || { echo "Set ATOMVM_SOURCE_DIR to AtomVM v0.6.6" >&2; exit 2; }
	@test "$$(git -C "$(ATOMVM_SOURCE_DIR)" rev-parse HEAD)" = "$(ATOMVM_REV)" || { echo "ATOMVM_SOURCE_DIR must be at $(ATOMVM_REV) (AtomVM v0.6.6)" >&2; exit 2; }
	@command -v "$(CLANG)" >/dev/null || { echo "Compiler not found: $(CLANG)" >&2; exit 2; }
	@command -v "$(CROSS_LD)" >/dev/null || { echo "Linker not found: $(CROSS_LD)" >&2; exit 2; }
	@command -v "$(GPERF)" >/dev/null || { echo "gperf not found: $(GPERF)" >&2; exit 2; }
	@test -x "$(PACKBEAM)" || { echo "PackBEAM not found or not executable: $(PACKBEAM)" >&2; exit 2; }

$(BUILD_DIR):
	mkdir -p $@

$(BUILD_DIR)/service.avm: $(GLEAM_INPUTS) build-service-avm.sh | $(BUILD_DIR)
	PACKBEAM="$(PACKBEAM)" ./build-service-avm.sh $@.tmp && mv $@.tmp $@

$(BUILD_DIR)/service_avm.c: $(BUILD_DIR)/service.avm
	xxd -i -n service_avm $< > $@.tmp && mv $@.tmp $@

$(BUILD_DIR)/service_avm.o: $(BUILD_DIR)/service_avm.c
	$(CLANG) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/bifs_hash.h: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/bifs.gperf | $(BUILD_DIR)
	$(GPERF) -t $< > $@.tmp && mv $@.tmp $@

$(BUILD_DIR)/nifs_hash.h: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/nifs.gperf | $(BUILD_DIR)
	$(GPERF) -t $< > $@.tmp && mv $@.tmp $@

$(BUILD_DIR)/avm_version.h: | $(BUILD_DIR)
	printf '%s\n' '#define SYSTEM_NAME "Microkit"' '#define SYSTEM_VERSION "2.4.0"' '#define SYSTEM_ARCHITECTURE "x86_64"' '#define ATOMVM_VERSION "0.6.6"' > $@

$(BUILD_DIR)/%.o: %.c | $(BUILD_DIR)
	$(CLANG) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/%.o: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/%.c $(BUILD_DIR)/bifs_hash.h $(BUILD_DIR)/nifs_hash.h $(BUILD_DIR)/avm_version.h | $(BUILD_DIR)
	$(CLANG) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/atomvm.elf: $(OBJS) | check-config
	$(CROSS_LD) --gc-sections $(LDFLAGS) $^ -lmicrokit -L/usr/lib/x86_64-linux-gnu -lm -Tmicrokit.ld -o $@

$(BUILD_DIR)/loader.img $(BUILD_DIR)/report.txt: $(BUILD_DIR)/atomvm.elf system.xml
	$(MICROKIT_TOOL) system.xml --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(BUILD_DIR)/loader.img -r $(BUILD_DIR)/report.txt

clean:
	rm -rf $(BUILD_DIR)

-include $(DEPS)
