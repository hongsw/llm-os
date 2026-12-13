/* Deliberately small libc for the exercised AtomVM path.  The PD owns one
 * bounded arena; AtomVM frees short-lived Contexts, but the arena is reset on
 * PD restart, so free can be a no-op without leaking across a guest lifetime. */
#include <stddef.h>
#include <stdarg.h>
#include <stdint.h>
#include <time.h>
#include <microkit.h>

static unsigned char arena[16 * 1024 * 1024];
static size_t arena_used;
void *malloc(size_t n);

void *memcpy(void *d, const void *s, size_t n) { unsigned char *a=d; const unsigned char *b=s; while(n--) *a++=*b++; return d; }
void *memmove(void *d, const void *s, size_t n) { unsigned char *a=d; const unsigned char *b=s; if(a<b) while(n--)*a++=*b++; else { a+=n; b+=n; while(n--)*--a=*--b; } return d; }
void *memset(void *d, int c, size_t n) { unsigned char *a=d; while(n--)*a++=(unsigned char)c; return d; }
int memcmp(const void *a, const void *b, size_t n) { const unsigned char *x=a,*y=b; while(n--) if(*x++!=*y++) return x[-1]<y[-1]?-1:1; return 0; }
size_t strlen(const char *s) { const char *p=s; while(*p) p++; return (size_t)(p-s); }
int strcmp(const char *a,const char*b) { while(*a&&*a==*b){a++;b++;} return (unsigned char)*a-(unsigned char)*b; }
int strncmp(const char *a,const char*b,size_t n) { while(n--&&*a&&*a==*b){a++;b++;} return n==(size_t)-1?0:(unsigned char)*a-(unsigned char)*b; }
char *strcpy(char *d,const char*s) { char *r=d; do { *d++=*s++; } while (d[-1]); return r; }
char *strncpy(char *d,const char*s,size_t n) { char *r=d; while(n&&*s){*d++=*s++;n--;} while(n--)*d++=0; return r; }
char *strcat(char*d,const char*s) { return strcpy(d+strlen(d),s); }
char *strdup(const char*s) { size_t n=strlen(s)+1; char*d=malloc(n); if(d) memcpy(d,s,n); return d; }
void *malloc(size_t n) { size_t total=(n+sizeof(size_t)+15)&~(size_t)15; if(total>sizeof(arena)-arena_used) return 0; size_t *p=(size_t *)(arena+arena_used); *p=n; arena_used+=total; return p+1; }
void *calloc(size_t n,size_t z) { if(z && n > (size_t)-1/z) return 0; void*p=malloc(n*z); if(p) memset(p,0,n*z); return p; }
void free(void *p) { (void)p; }
void *realloc(void *p,size_t n) { if(!p)return malloc(n); void*q=malloc(n); if(q){size_t old=((size_t *)p)[-1]; memcpy(q,p,old<n?old:n);} return q; }
void abort(void) { microkit_dbg_puts("AVM|FATAL libc abort\n"); for(;;) __asm__ volatile("hlt"); }
void __assert_fail(const char *a,const char*b,int c,const char*d) { (void)a;(void)b;(void)c;(void)d; abort(); }
void *stderr;
void *stdout;
int fprintf(void *f,const char *s,...) { (void)f;(void)s; return 0; }
int printf(const char *s,...) { (void)s; return 0; }
int snprintf(char *d,size_t n,const char*s,...) { (void)s; if(n)d[0]=0; return 0; }
int vfprintf(void *f,const char*s,va_list a) { (void)f;(void)s;(void)a; return 0; }
int vsnprintf(char*d,size_t n,const char*s,va_list a) { (void)s;(void)a;if(n)d[0]=0;return 0; }
int fflush(void *f) { (void) f; return 0; }
size_t strnlen(const char *s, size_t n) { size_t i=0; while(i<n && s[i]) i++; return i; }
void *memmem(const void *h, size_t hn, const void *n, size_t nn) { const unsigned char *a=h; if(!nn)return (void *)h; while(hn>=nn){if(!memcmp(a,n,nn))return (void*)a;a++;hn--;}return 0; }
int __isoc23_sscanf(const char *s, const char *f, ...) { (void)s;(void)f; return 0; }
long long __isoc23_strtoll(const char *s, char **e, int b) { (void)s;(void)e;(void)b; return 0; }
struct tm *gmtime_r(const time_t *t, struct tm *out) { (void)t; memset(out,0,sizeof(*out)); return out; }
struct tm *localtime_r(const time_t *t, struct tm *out) { return gmtime_r(t,out); }
char *getenv(const char *s) { (void)s; return 0; }
int setenv(const char *a,const char*b,int c) { (void)a;(void)b;(void)c;return 0; }
int unsetenv(const char *a) { (void)a;return 0; }
void tzset(void) {}
const unsigned short int **__ctype_b_loc(void) { static const unsigned short int *p; return &p; }
