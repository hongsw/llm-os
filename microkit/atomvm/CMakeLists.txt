cmake_minimum_required(VERSION 3.13)
project(atomvm_microkit C)

# Minimal entry point for the AtomVM v0.6.6 Microkit port.  It intentionally
# builds the core as freestanding objects before a platform shim is linked.
set(ATOMVM_SOURCE_DIR "" CACHE PATH "Path to AtomVM v0.6.6 checkout")
if(NOT ATOMVM_SOURCE_DIR)
  message(FATAL_ERROR "Set ATOMVM_SOURCE_DIR to AtomVM v0.6.6")
endif()
add_library(atomvm_core_probe OBJECT ${ATOMVM_SOURCE_DIR}/src/libAtomVM/atom.c)
target_include_directories(atomvm_core_probe PRIVATE ${ATOMVM_SOURCE_DIR}/src/libAtomVM)
target_compile_options(atomvm_core_probe PRIVATE -ffreestanding -fno-builtin)
