BUILD_DIR ?= build
MICROKIT_SDK ?= $(HOME)/.local/llm-os-microkit/microkit-sdk-2.4.0
MICROKIT_BOARD ?= x86_64_generic
MICROKIT_CONFIG ?= debug
ATOMVM_SOURCE_DIR ?= $(HOME)/src/AtomVM
PACKBEAM ?= /tmp/atomvm-unix/tools/packbeam/PackBEAM
BOARD_DIR := $(MICROKIT_SDK)/board/$(MICROKIT_BOARD)/$(MICROKIT_CONFIG)
# GCC 15 emits .base64 for the embedded AVM but the SDK's GNU as 2.42 cannot
# assemble that directive.  Clang emits ordinary .byte records and uses the
# same x86-64 ABI as the SDK.
CC := clang
# The user-local binutils build is used by PackBEAM tooling; its ld needs a
# private libbfd loader path on this host, so use the SDK-compatible system
# cross linker for the final, fully freestanding ELF.
LD := x86_64-linux-gnu-ld
MICROKIT_TOOL := $(MICROKIT_SDK)/bin/microkit
CFLAGS := -nostdlib -ffreestanding -fno-builtin -fno-stack-protector -ffunction-sections -fdata-sections -DAVM_NO_SMP -DAVM_DISABLE_TASK_DRIVER -DENABLE_ADVANCED_TRACE -g -O2 -Wall -Werror -Ifreestanding_include -I$(BUILD_DIR) -I$(BOARD_DIR)/include -I$(ATOMVM_SOURCE_DIR)/src/libAtomVM
LDFLAGS := -L$(BOARD_DIR)/lib
CORE := atom atomshashtable atom_table avmpack bif bitstring context debug defaultatoms dictionary externalterm globalcontext iff interop mailbox memory module nifs port refc_binary resources scheduler stacktrace term timer_list unicode valueshashtable
CORE_OBJS := $(addprefix $(BUILD_DIR)/,$(addsuffix .o,$(CORE)))
OBJS := $(BUILD_DIR)/pd.o $(BUILD_DIR)/atomvm_microkit_sys.o $(BUILD_DIR)/freestanding_libc.o $(BUILD_DIR)/service_avm.o $(CORE_OBJS)

all: $(BUILD_DIR)/loader.img

$(BUILD_DIR):
	mkdir -p $@

$(BUILD_DIR)/service.avm: ../gleam/src/service.gleam ../gleam/src/supervisor.erl build-service-avm.sh | $(BUILD_DIR)
	./build-service-avm.sh $(BUILD_DIR)/service.avm

$(BUILD_DIR)/service_avm.c: $(BUILD_DIR)/service.avm
	xxd -i -n service_avm $< > $@

$(BUILD_DIR)/service_avm.o: $(BUILD_DIR)/service_avm.c
	$(CC) -c $< -o $@

$(BUILD_DIR)/bifs_hash.h: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/bifs.gperf | $(BUILD_DIR)
	$(HOME)/.local/llm-os-build-tools/usr/bin/gperf -t $< > $@

$(BUILD_DIR)/nifs_hash.h: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/nifs.gperf | $(BUILD_DIR)
	$(HOME)/.local/llm-os-build-tools/usr/bin/gperf -t $< > $@

$(BUILD_DIR)/avm_version.h: | $(BUILD_DIR)
	printf '%s\n' '#define SYSTEM_NAME "Microkit"' '#define SYSTEM_VERSION "2.4.0"' '#define SYSTEM_ARCHITECTURE "x86_64"' '#define ATOMVM_VERSION "0.6.6"' > $@

$(BUILD_DIR)/%.o: %.c | $(BUILD_DIR)
	$(CC) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/%.o: $(ATOMVM_SOURCE_DIR)/src/libAtomVM/%.c $(BUILD_DIR)/bifs_hash.h $(BUILD_DIR)/nifs_hash.h $(BUILD_DIR)/avm_version.h | $(BUILD_DIR)
	$(CC) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/atomvm.elf: $(OBJS)
	$(LD) --gc-sections $(LDFLAGS) $^ -lmicrokit -L/usr/lib/x86_64-linux-gnu -lm -Tmicrokit.ld -o $@

$(BUILD_DIR)/loader.img $(BUILD_DIR)/report.txt: $(BUILD_DIR)/atomvm.elf system.xml
	$(MICROKIT_TOOL) system.xml --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(BUILD_DIR)/loader.img -r $(BUILD_DIR)/report.txt

clean:
	rm -rf $(BUILD_DIR)
