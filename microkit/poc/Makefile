BUILD_DIR ?= build
NO_DEVICE_BUILD_DIR ?= build-no-device
MICROKIT_SDK ?=
MICROKIT_BOARD ?= x86_64_generic
MICROKIT_CONFIG ?= debug
CLANG ?= clang
RUSTC ?= rustc
CROSS_LD ?= x86_64-linux-gnu-ld

BOARD_DIR := $(MICROKIT_SDK)/board/$(MICROKIT_BOARD)/$(MICROKIT_CONFIG)
MICROKIT_TOOL := $(MICROKIT_SDK)/bin/microkit
CFLAGS := -nostdlib -ffreestanding -fno-builtin -fno-stack-protector -ffunction-sections -fdata-sections -g -O2 -Wall -Werror -I$(BOARD_DIR)/include
LDFLAGS := --gc-sections -L$(BOARD_DIR)/lib -Tmicrokit.ld

.PHONY: all normal no-device check-config clean

all: normal no-device
normal: $(BUILD_DIR)/loader.img
no-device: $(NO_DEVICE_BUILD_DIR)/loader.img

check-config:
	@test -n "$(MICROKIT_SDK)" || { echo "Set MICROKIT_SDK to the Microkit SDK root" >&2; exit 2; }
	@test -x "$(MICROKIT_TOOL)" || { echo "Microkit tool not found: $(MICROKIT_TOOL)" >&2; exit 2; }
	@test -d "$(BOARD_DIR)/include" && test -d "$(BOARD_DIR)/lib" || { echo "Microkit board/config not found: $(BOARD_DIR)" >&2; exit 2; }
	@command -v "$(CLANG)" >/dev/null || { echo "Compiler not found: $(CLANG)" >&2; exit 2; }
	@command -v "$(RUSTC)" >/dev/null || { echo "Rust compiler not found: $(RUSTC)" >&2; exit 2; }
	@command -v "$(CROSS_LD)" >/dev/null || { echo "Linker not found: $(CROSS_LD)" >&2; exit 2; }

$(BUILD_DIR):
	mkdir -p $@

$(BUILD_DIR)/bridge.o: bridge.c | $(BUILD_DIR)
	$(CLANG) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/collector.o: collector.c | $(BUILD_DIR)
	$(CLANG) -c $(CFLAGS) $< -o $@

$(BUILD_DIR)/driver.o: driver.rs | $(BUILD_DIR)
	$(RUSTC) --target x86_64-unknown-none --crate-type lib --emit obj -C panic=abort -O $< -o $@

$(BUILD_DIR)/driver.elf: check-config $(BUILD_DIR)/driver.o $(BUILD_DIR)/bridge.o
	$(CROSS_LD) $(LDFLAGS) $(BUILD_DIR)/driver.o $(BUILD_DIR)/bridge.o -lmicrokit -o $@

$(BUILD_DIR)/collector.elf: check-config $(BUILD_DIR)/collector.o
	$(CROSS_LD) $(LDFLAGS) $(BUILD_DIR)/collector.o -lmicrokit -o $@

$(BUILD_DIR)/loader.img $(BUILD_DIR)/report.txt: check-config $(BUILD_DIR)/driver.elf $(BUILD_DIR)/collector.elf system.xml
	$(MICROKIT_TOOL) system.xml --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(BUILD_DIR)/loader.img -r $(BUILD_DIR)/report.txt

$(NO_DEVICE_BUILD_DIR)/loader.img $(NO_DEVICE_BUILD_DIR)/report.txt: check-config $(BUILD_DIR)/driver.elf $(BUILD_DIR)/collector.elf system-no-device.xml
	mkdir -p $(NO_DEVICE_BUILD_DIR)
	$(MICROKIT_TOOL) system-no-device.xml --search-path $(BUILD_DIR) --board $(MICROKIT_BOARD) --config $(MICROKIT_CONFIG) -o $(NO_DEVICE_BUILD_DIR)/loader.img -r $(NO_DEVICE_BUILD_DIR)/report.txt

clean:
	rm -rf $(BUILD_DIR) $(NO_DEVICE_BUILD_DIR)
