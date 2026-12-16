#include "dhry.h"
#include "port.h"

// Each process (or standalone image) owns these two zeroed records.
static Rec_Type records[2];
static unsigned allocated;
int errors;
void *bench_alloc(size_t sz) {
    if (sz != sizeof(Rec_Type) || allocated>=2) return NULL;
    return records+allocated++;
}
void bench_error(void) { ++errors; }
