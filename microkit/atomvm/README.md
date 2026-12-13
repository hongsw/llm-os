# AtomVM Microkit port probe

This target pins AtomVM `v0.6.6` commit `ff993a80963298b532c1e573f883951ecaac9fef`. It compiles a first freestanding VM-core object, not a runnable VM: the next port stage must add Microkit implementations for the scheduler, allocation, time, console, module image, and required platform hooks before linking.

```sh
cmake -S microkit/atomvm -B build/atomvm-probe -DATOMVM_SOURCE_DIR=$HOME/src/AtomVM
cmake --build build/atomvm-probe --verbose
```
