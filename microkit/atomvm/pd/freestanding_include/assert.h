#ifndef MICROKIT_ATOMVM_ASSERT_H
#define MICROKIT_ATOMVM_ASSERT_H

/* seL4 declares __assert_fail with int line numbers.  Glibc's assert.h uses
 * unsigned int instead, so it cannot coexist in one freestanding PD. */
void __assert_fail(const char *str, const char *file, int line, const char *function);
#ifdef NDEBUG
#define assert(expr) ((void) 0)
#else
#define assert(expr) ((expr) ? (void) 0 : __assert_fail(#expr, __FILE__, __LINE__, __func__))
#endif
#endif
