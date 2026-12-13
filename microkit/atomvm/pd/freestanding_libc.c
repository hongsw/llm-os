/* Deliberately small libc for the exercised AtomVM path.  The PD owns one
 * bounded arena; AtomVM frees short-lived Contexts, but the arena is reset on
 * PD restart, so free can be a no-op without leaking across a guest lifetime. */
#include <stddef.h>
#include <stdarg.h>
#include <stdint.h>
#include <time.h>
#include <microkit.h>

/* The AVM image, two contexts, their mailbox fragments and the copied DOWN
 * tuple coexist briefly.  Keep that bounded but leave headroom for it. */
union arena_storage {
    max_align_t alignment;
    unsigned char bytes[64 * 1024 * 1024];
};
struct allocation_header {
    size_t size;
    max_align_t alignment;
};
static union arena_storage arena;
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
void *malloc(size_t n) { size_t align = _Alignof(max_align_t); if(n > (size_t)-1 - sizeof(struct allocation_header) - (align - 1)) return 0; size_t total = (n + sizeof(struct allocation_header) + align - 1) & ~(align - 1); if(total > sizeof(arena.bytes) - arena_used) return 0; struct allocation_header *p = (struct allocation_header *)(arena.bytes + arena_used); p->size = n; arena_used += total; return p + 1; }
void *calloc(size_t n,size_t z) { if(z && n > (size_t)-1/z) return 0; void*p=malloc(n*z); if(p) memset(p,0,n*z); return p; }
void free(void *p) { (void)p; }
void *realloc(void *p,size_t n) { if(!p)return malloc(n); void*q=malloc(n); if(q){size_t old=((struct allocation_header *)p)[-1].size; memcpy(q,p,old<n?old:n);} return q; }
void abort(void) { microkit_dbg_puts("AVM|FATAL libc abort\n"); for(;;) __asm__ volatile("hlt"); }
void __assert_fail(const char *a,const char*b,int c,const char*d) { (void)a;(void)b;(void)c;(void)d; abort(); }
void *stderr;
void *stdout;
/* AtomVM's exception and term printers use printf even in the freestanding
 * build.  Formatting has to work: a stub hid the actual child exit reason. */
static void putc_b(char **d, size_t *left, int c, int *count) { if (*left > 1) { **d = (char)c; (*d)++; (*left)--; } (*count)++; }
static void puts_b(char **d, size_t *left, const char *s, size_t lim, int *count) { while (*s && lim--) putc_b(d, left, *s++, count); }
static void uint_b(char **d, size_t *left, unsigned long long v, unsigned base, int upper, int *count) { char b[32]; const char *digits = upper ? "0123456789ABCDEF" : "0123456789abcdef"; int i = 0; do { b[i++] = digits[v % base]; v /= base; } while (v); while (i) putc_b(d, left, b[--i], count); }
int vsnprintf(char *d, size_t n, const char *s, va_list a) { char *p = d; size_t left = n; int count = 0; if (!n) { p = (char *)""; left = 0; } while (*s) { if (*s != '%') { putc_b(&p,&left,*s++,&count); continue; } s++; if (*s == '%') { putc_b(&p,&left,*s++,&count); continue; } if (!*s) { putc_b(&p,&left,'%',&count); break; } int prec = -1, lng = 0; if (*s == '.') { s++; if (*s == '*') { prec = va_arg(a,int); s++; } else { prec = 0; while (*s >= '0' && *s <= '9') prec = prec * 10 + (*s++ - '0'); } } if (*s == 'l') { lng = 1; s++; if (*s == 'l') { lng = 2; s++; } } else if (*s == 'z') { lng = 1; s++; } char c = *s++; switch (c) { case 's': { const char *v = va_arg(a,const char *); puts_b(&p,&left,v ? v : "(null)",prec < 0 ? (size_t)-1 : (size_t)prec,&count); break; } case 'c': putc_b(&p,&left,va_arg(a,int),&count); break; case 'd': case 'i': { long long v = lng == 2 ? va_arg(a,long long) : lng ? va_arg(a,long) : va_arg(a,int); unsigned long long magnitude = (unsigned long long)v; if (v < 0) { putc_b(&p,&left,'-',&count); magnitude = 0 - magnitude; } uint_b(&p,&left,magnitude,10,0,&count); break; } case 'u': uint_b(&p,&left,lng == 2 ? va_arg(a,unsigned long long) : lng ? va_arg(a,unsigned long) : va_arg(a,unsigned int),10,0,&count); break; case 'x': case 'X': uint_b(&p,&left,lng == 2 ? va_arg(a,unsigned long long) : lng ? va_arg(a,unsigned long) : va_arg(a,unsigned int),16,c == 'X',&count); break; case 'p': puts_b(&p,&left,"0x",2,&count); uint_b(&p,&left,(uintptr_t)va_arg(a,void *),16,0,&count); break; default: putc_b(&p,&left,'%',&count); putc_b(&p,&left,c,&count); break; } } if (n) *p = 0; return count; }
int snprintf(char *d,size_t n,const char*s,...) { va_list a; va_start(a,s); int r=vsnprintf(d,n,s,a); va_end(a); return r; }
int vfprintf(void *f,const char*s,va_list a) { char b[768]; (void)f; int r=vsnprintf(b,sizeof(b),s,a); microkit_dbg_puts(b); return r; }
int fprintf(void *f,const char *s,...) { va_list a; va_start(a,s); int r=vfprintf(f,s,a); va_end(a); return r; }
int printf(const char *s,...) { va_list a; va_start(a,s); int r=vfprintf(stdout,s,a); va_end(a); return r; }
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
const unsigned short int **__ctype_b_loc(void) { static const unsigned short int table[384]; static const unsigned short int *p = table + 128; return &p; }
