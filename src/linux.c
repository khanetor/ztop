#define _GNU_SOURCE
#include "platform.h"

#include <ctype.h>
#include <dirent.h>
#include <fcntl.h>
#include <mntent.h>
#include <pwd.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/sysmacros.h>
#include <time.h>
#include <unistd.h>

static int read_file(char *buffer, size_t size, const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    size_t length = 0;
    ssize_t n;
    while (length < size - 1 && (n = read(fd, buffer + length, size - 1 - length)) > 0) length += n;
    close(fd);
    buffer[length] = 0;
    return length;
}

static int read_line(char *buffer, size_t size, const char *directory, const char *name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", directory, name);
    if (read_file(buffer, size, path) <= 0) return 0;
    buffer[strcspn(buffer, "\n")] = 0;
    return 1;
}

static int read_number(double *out, const char *directory, const char *name) {
    char text[64], *end;
    if (!read_line(text, sizeof(text), directory, name)) return 0;
    *out = strtod(text, &end);
    return end != text;
}

int ztop_cpus(uint32_t (*ticks)[4], int max) {
    FILE *file = fopen("/proc/stat", "re");
    if (!file) return 0;
    char line[512];
    int count = 0;
    while (count < max && fgets(line, sizeof(line), file) && strncmp(line, "cpu", 3) == 0) {
        unsigned long long user, nice, system, idle, wait = 0, irq = 0, softirq = 0, steal = 0;
        if (!isdigit((unsigned char)line[3])) continue;
        if (sscanf(line, "cpu%*d %llu %llu %llu %llu %llu %llu %llu %llu", &user, &nice, &system, &idle, &wait, &irq, &softirq, &steal) < 4) continue;
        ticks[count][0] = user;
        ticks[count][1] = system + irq + softirq + steal;
        ticks[count][2] = nice;
        ticks[count++][3] = idle + wait;
    }
    fclose(file);
    return count;
}

int ztop_load(double loads[3]) {
    return getloadavg(loads, 3) == 3;
}

static int meminfo(const char *total_key, const char *free_key, uint64_t *used, uint64_t *total) {
    FILE *file = fopen("/proc/meminfo", "re");
    if (!file) return 0;
    char line[256], key[64];
    unsigned long long value, all = 0, available = 0;
    int found = 0;
    while (fgets(line, sizeof(line), file)) {
        if (sscanf(line, "%63[^:]: %llu", key, &value) != 2) continue;
        if (strcmp(key, total_key) == 0) all = value, found++;
        if (strcmp(key, free_key) == 0) available = value, found++;
    }
    fclose(file);
    if (found != 2) return 0;
    *total = all * 1024;
    *used = all > available ? (all - available) * 1024 : 0;
    return 1;
}

int ztop_memory(uint64_t *used, uint64_t *total) {
    return meminfo("MemTotal", "MemAvailable", used, total);
}

int ztop_swap(uint64_t *used, uint64_t *total) {
    return meminfo("SwapTotal", "SwapFree", used, total);
}

// shortcut: only AMD drivers publish this file, use NVML when adding NVIDIA.
int ztop_gpu(void) {
    double busiest = -1, value;
    for (int card = 0; card < 16; card++) {
        char directory[64];
        snprintf(directory, sizeof(directory), "/sys/class/drm/card%d/device", card);
        if (read_number(&value, directory, "gpu_busy_percent") && value <= 100 && value > busiest) busiest = value;
    }
    return (int)busiest;
}

int ztop_ane(double *active) {
    (void)active;
    return 0;
}

int ztop_temps(struct ztop_temp *out, int max) {
    int count = 0;
    double value;
    for (int chip = 0; chip < 64; chip++) {
        char directory[64], chip_name[24], label[36], file[32], name[64];
        snprintf(directory, sizeof(directory), "/sys/class/hwmon/hwmon%d", chip);
        if (!read_line(chip_name, sizeof(chip_name), directory, "name")) continue;
        for (int sensor = 1; sensor <= 32; sensor++) {
            snprintf(file, sizeof(file), "temp%d_input", sensor);
            if (!read_number(&value, directory, file) || value <= 0 || value >= 150000) continue;
            snprintf(file, sizeof(file), "temp%d_label", sensor);
            if (!read_line(label, sizeof(label), directory, file)) snprintf(label, sizeof(label), "temp%d", sensor);
            snprintf(name, sizeof(name), "%s %s", chip_name, label);
            count = add_temp(out, count, max, name, value / 1000);
        }
    }
    for (int zone = 0; count == 0 && zone < 64; zone++) {
        char directory[64], name[64];
        snprintf(directory, sizeof(directory), "/sys/class/thermal/thermal_zone%d", zone);
        if (!read_number(&value, directory, "temp") || value <= 0 || value >= 150000) continue;
        if (read_line(name, sizeof(name), directory, "type")) count = add_temp(out, count, max, name, value / 1000);
    }
    return count;
}

static int block_io(const char *directory, uint64_t *read, uint64_t *written) {
    char text[256];
    unsigned long long sectors_read, sectors_written;
    if (!read_line(text, sizeof(text), directory, "stat")) return 0;
    if (sscanf(text, "%*u %*u %llu %*u %*u %*u %llu", &sectors_read, &sectors_written) != 2) return 0;
    *read = sectors_read * 512;
    *written = sectors_written * 512;
    return 1;
}

// shortcut: lists filesystems on a /dev device, add the others when someone needs ZFS.
int ztop_disks(struct ztop_disk *out, int max) {
    FILE *mounts = setmntent("/proc/self/mounts", "re");
    if (!mounts) return 0;
    int count = 0;
    struct mntent entry;
    char buffer[4096];
    while (count < max && getmntent_r(mounts, &entry, buffer, sizeof(buffer))) {
        if (strncmp(entry.mnt_fsname, "/dev/", 5) != 0 || strncmp(entry.mnt_fsname, "/dev/loop", 9) == 0) continue;
        // Bind mounts and subvolumes repeat a device.
        int repeated = 0;
        for (int i = 0; i < count; i++) repeated |= strcmp(out[i].name, entry.mnt_fsname) == 0;
        struct statvfs fs;
        if (repeated || statvfs(entry.mnt_dir, &fs) != 0 || !fs.f_blocks) continue;
        struct ztop_disk *disk = &out[count++];
        snprintf(disk->name, sizeof(disk->name), "%s", entry.mnt_fsname);
        snprintf(disk->mount, sizeof(disk->mount), "%s", entry.mnt_dir);
        disk->total = (uint64_t)fs.f_blocks * fs.f_frsize;
        disk->free = (uint64_t)fs.f_bavail * fs.f_frsize;
        disk->has_io = 0;
        struct stat device;
        if (stat(entry.mnt_fsname, &device) == 0 && S_ISBLK(device.st_mode)) {
            char directory[64];
            snprintf(directory, sizeof(directory), "/sys/dev/block/%u:%u", major(device.st_rdev), minor(device.st_rdev));
            disk->has_io = block_io(directory, &disk->read, &disk->written);
        }
    }
    endmntent(mounts);
    return count;
}

int ztop_disk_total(uint64_t bytes[2]) {
    // These sit on top of other disks, so counting them would count the same bytes twice.
    static const char *const virtual_disks[] = { "loop", "ram", "zram", "dm-", "md", "nbd", "sr" };
    DIR *blocks = opendir("/sys/block");
    if (!blocks) return 0;
    int found = 0;
    bytes[0] = bytes[1] = 0;
    struct dirent *entry;
    while ((entry = readdir(blocks))) {
        int skip = entry->d_name[0] == '.';
        for (size_t i = 0; i < sizeof(virtual_disks) / sizeof(*virtual_disks); i++)
            skip |= strncmp(entry->d_name, virtual_disks[i], strlen(virtual_disks[i])) == 0;
        char directory[300];
        uint64_t read, written;
        snprintf(directory, sizeof(directory), "/sys/block/%s", entry->d_name);
        if (skip || !block_io(directory, &read, &written)) continue;
        found = 1;
        bytes[0] += read;
        bytes[1] += written;
    }
    closedir(blocks);
    return found;
}

int ztop_network(uint64_t bytes[2]) {
    FILE *file = fopen("/proc/net/dev", "re");
    if (!file) return 0;
    char line[512], name[64];
    unsigned long long received, sent;
    bytes[0] = bytes[1] = 0;
    while (fgets(line, sizeof(line), file)) {
        if (sscanf(line, " %63[^:|]: %llu %*u %*u %*u %*u %*u %*u %*u %llu", name, &received, &sent) != 3) continue;
        if (strcmp(name, "lo") == 0) continue;
        // shortcut: bridged and VPN traffic can count twice, split the totals by interface when adding a network view.
        bytes[0] += received;
        bytes[1] += sent;
    }
    fclose(file);
    return 1;
}

// shortcut: reads the first battery, add a list for laptops with two.
int ztop_battery(struct ztop_battery *out) {
    DIR *supplies = opendir("/sys/class/power_supply");
    if (!supplies) return 0;
    int found = 0;
    struct dirent *entry;
    while (!found && (entry = readdir(supplies))) {
        char directory[300], text[64];
        snprintf(directory, sizeof(directory), "/sys/class/power_supply/%s", entry->d_name);
        if (entry->d_name[0] == '.' || !read_line(text, sizeof(text), directory, "type") || strcmp(text, "Battery") != 0) continue;
        // Mice and keyboards report their own batteries.
        if (read_line(text, sizeof(text), directory, "scope") && strcmp(text, "Device") == 0) continue;
        *out = (struct ztop_battery){ .percent = -1, .watts = -1, .health = -1, .seconds = -1, .state = BATTERY_UNKNOWN };
        if (!read_number(&out->percent, directory, "capacity")) continue;
        found = 1;
        if (read_line(text, sizeof(text), directory, "status")) {
            if (strcmp(text, "Charging") == 0) out->state = BATTERY_CHARGING;
            if (strcmp(text, "Discharging") == 0) out->state = BATTERY_DISCHARGING;
            if (strcmp(text, "Full") == 0) out->state = BATTERY_FULL;
            if (strcmp(text, "Not charging") == 0) out->state = BATTERY_IDLE;
        }
        double now, full, design, flow, volts;
        int energy = read_number(&now, directory, "energy_now");
        const char *full_file = energy ? "energy_full" : "charge_full";
        const char *design_file = energy ? "energy_full_design" : "charge_full_design";
        int known = (energy || read_number(&now, directory, "charge_now")) && read_number(&full, directory, full_file);
        if (known && read_number(&design, directory, design_file) && design > 0) out->health = full > design ? 100 : 100 * full / design;
        int flowing = read_number(&flow, directory, energy ? "power_now" : "current_now");
        if (flow < 0) flow = -flow;
        if (flowing && energy) out->watts = flow / 1e6;
        if (flowing && !energy && read_number(&volts, directory, "voltage_now")) out->watts = flow * volts / 1e12;
        if (known && flowing && flow > 0) {
            if (out->state == BATTERY_DISCHARGING) out->seconds = now / flow * 3600;
            if (out->state == BATTERY_CHARGING && full > now) out->seconds = (full - now) / flow * 3600;
        }
    }
    closedir(supplies);
    return found;
}

uint64_t ztop_clock(void) {
    struct timespec now;
    clock_gettime(CLOCK_BOOTTIME, &now);
    return (uint64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

static int read_stat(int pid, struct ztop_process *out) {
    char path[64], text[1024];
    snprintf(path, sizeof(path), "/proc/%d/stat", pid);
    if (read_file(text, sizeof(text), path) <= 0) return 0;
    // The name is in parentheses and can contain some itself.
    char *open_paren = strchr(text, '('), *close_paren = strrchr(text, ')');
    if (!open_paren || !close_paren || close_paren < open_paren) return 0;
    unsigned long long user, system, start, virt;
    long rss;
    memset(out, 0, sizeof(*out));
    if (sscanf(close_paren + 1, " %c %d %*d %*d %*d %*d %*u %*u %*u %*u %*u %llu %llu %*d %*d %d %*d %d %*d %llu %llu %ld",
               &out->state, &out->parent, &user, &system, &out->priority, &out->threads, &start, &virt, &rss) != 9) return 0;
    *close_paren = 0;
    snprintf(out->name, sizeof(out->name), "%s", open_paren + 1);
    long hertz = sysconf(_SC_CLK_TCK);
    out->pid = pid;
    out->cpu_ns = (user + system) * (1000000000ull / hertz);
    out->start = start * (1000000ull / hertz);
    out->virt = virt;
    out->rss = (uint64_t)(rss > 0 ? rss : 0) * sysconf(_SC_PAGESIZE);
    return 1;
}

int ztop_start(int pid, uint64_t *start) {
    struct ztop_process process;
    if (!read_stat(pid, &process)) return 0;
    *start = process.start;
    return 1;
}

int ztop_command(int pid, char *buffer, int size) {
    char path[64];
    snprintf(path, sizeof(path), "/proc/%d/cmdline", pid);
    int length = read_file(buffer, size, path);
    while (length > 0 && buffer[length - 1] == 0) length--;
    for (int i = 0; i < length; i++) if (!buffer[i]) buffer[i] = ' ';
    return length > 0 ? length : 0;
}

static void user_name(uid_t uid, char *out, size_t size) {
    static struct { uid_t uid; char name[64]; } cache[64];
    static int cached;
    for (int i = 0; i < cached; i++) {
        if (cache[i].uid != uid) continue;
        snprintf(out, size, "%s", cache[i].name);
        return;
    }
    struct passwd *user = getpwuid(uid);
    if (user) snprintf(out, size, "%s", user->pw_name);
    else snprintf(out, size, "%u", uid);
    if (cached == 64) cached = 0;
    cache[cached].uid = uid;
    snprintf(cache[cached++].name, sizeof(cache[0].name), "%s", out);
}

int ztop_processes(struct ztop_process *out, int max) {
    DIR *directory = opendir("/proc");
    if (!directory) return 0;
    int count = 0;
    struct dirent *entry;
    while (count < max && (entry = readdir(directory))) {
        int pid = atoi(entry->d_name);
        struct ztop_process *process = &out[count];
        if (pid <= 0 || !read_stat(pid, process)) continue;
        count++;
        char path[64], text[4096];
        struct stat owner;
        snprintf(path, sizeof(path), "/proc/%d", pid);
        if (stat(path, &owner) == 0) user_name(owner.st_uid, process->user, sizeof(process->user));
        snprintf(path, sizeof(path), "/proc/%d/io", pid);
        if (read_file(text, sizeof(text), path) > 0) {
            unsigned long long read, written;
            char *line = strstr(text, "\nread_bytes:");
            if (line && sscanf(line, "\nread_bytes: %llu\nwrite_bytes: %llu", &read, &written) == 2) {
                process->has_io = 1;
                process->read = read;
                process->written = written;
            }
        }
        // The kernel cuts names to 15 bytes. The first argument usually has all of it.
        if (strlen(process->name) == 15) {
            snprintf(path, sizeof(path), "/proc/%d/cmdline", pid);
            if (read_file(text, sizeof(text), path) > 0) {
                const char *slash = strrchr(text, '/'), *base = slash ? slash + 1 : text;
                if (strncmp(base, process->name, 15) == 0) snprintf(process->name, sizeof(process->name), "%s", base);
            }
        }
    }
    closedir(directory);
    return count;
}
