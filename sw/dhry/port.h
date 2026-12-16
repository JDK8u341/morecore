#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define ENOMEM 12
#define kzalloc(sz,flags) bench_alloc(sz)
#define kfree(p) ((void)(p))
#define pr_debug(...) ((void)0)
#define pr_err(...) bench_error()
void *bench_alloc(size_t);
void bench_error(void);
uint64_t bench_begin(void);
uint64_t bench_end(void);
int bench_result(uint64_t,uint64_t);
char *strcpy(char *,const char *);
int strcmp(const char *,const char *);
