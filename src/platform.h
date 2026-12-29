#ifndef ZTOP_PLATFORM_H
#define ZTOP_PLATFORM_H

#include <stdint.h>
#include <stdio.h>
#include <string.h>

// Implemented once per system in darwin.c, linux.c and windows.c. Functions return 0 when a value is unavailable.

struct ztop_temp {
    char name[64];
    double celsius;
};

struct ztop_disk {
    char name[64];
    char mount[256];
    uint64_t total, free, read, written;
    int has_io;
};

enum { BATTERY_UNKNOWN, BATTERY_CHARGING, BATTERY_DISCHARGING, BATTERY_FULL, BATTERY_IDLE };

// Unknown numbers are negative.
struct ztop_battery {
    double percent, watts, health;
    int64_t seconds;
    int state;
};

struct ztop_process {
    int pid, parent, priority, threads;
    // `start` identifies a process together with its pid. It uses the clock of ztop_clock, in microseconds.
    uint64_t start, cpu_ns, rss, virt, read, written;
    int has_io;
    char state;
    char user[64];
    char name[256];
};

int ztop_cpus(uint32_t (*ticks)[4], int max);
int ztop_load(double loads[3]);
int ztop_memory(uint64_t *used, uint64_t *total);
int ztop_swap(uint64_t *used, uint64_t *total);
int ztop_gpu(void);
int ztop_ane(double *active);
int ztop_temps(struct ztop_temp *out, int max);
int ztop_disks(struct ztop_disk *out, int max);
int ztop_disk_total(uint64_t bytes[2]);
int ztop_network(uint64_t bytes[2]);
int ztop_battery(struct ztop_battery *out);
uint64_t ztop_clock(void);
int ztop_start(int pid, uint64_t *start);

// Sensors can share a name. Keeps the hottest one.
static inline int add_temp(struct ztop_temp *out, int count, int max, const char *name, double celsius) {
    for (int i = 0; i < count; i++) {
        if (strcmp(out[i].name, name) != 0) continue;
        if (celsius > out[i].celsius) out[i].celsius = celsius;
        return count;
    }
    if (count == max) return count;
    snprintf(out[count].name, sizeof(out[count].name), "%s", name);
    out[count].celsius = celsius;
    return count + 1;
}

#endif
