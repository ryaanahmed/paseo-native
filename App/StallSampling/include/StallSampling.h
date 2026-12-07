#ifndef STALL_SAMPLING_H
#define STALL_SAMPLING_H

#include <mach/mach.h>
#include <stdbool.h>
#include <stdint.h>
#include <sys/syslimits.h>
#include <uuid/uuid.h>

enum { stall_max_frames = 64 };

typedef struct {
    thread_t thread;
    uintptr_t bottom;
    uintptr_t top;
} stall_thread_t;

typedef struct {
    uintptr_t base;
    char name[NAME_MAX + 1];
    uuid_string_t uuid;
} stall_image_t;

stall_thread_t stall_main_thread(void);
bool stall_thread_cpu_microseconds(stall_thread_t target, uint64_t *microseconds);
unsigned stall_sample_thread(stall_thread_t target, uintptr_t addresses[stall_max_frames]);
unsigned stall_walk_frames(uintptr_t bottom, uintptr_t top, uintptr_t fp,
                           uintptr_t addresses[stall_max_frames], unsigned count);

// An executable address with no known image has base zero. A false result discards the sample.
bool stall_image_at(uintptr_t address, stall_image_t *image);

#endif
