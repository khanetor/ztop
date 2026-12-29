#include <winsock2.h>
#include <ws2ipdef.h>
#include <windows.h>
#include <iphlpapi.h>
#include <netioapi.h>
#include <powrprof.h>
#include <psapi.h>
#include <tlhelp32.h>
#include <winioctl.h>
#include <winternl.h>

#include "platform.h"

static uint64_t ticks_of(FILETIME time) {
    return (uint64_t)time.dwHighDateTime << 32 | time.dwLowDateTime;
}

static void to_utf8(char *out, int size, const WCHAR *text) {
    if (!WideCharToMultiByte(CP_UTF8, 0, text, -1, out, size, NULL, NULL)) out[0] = 0;
}

int ztop_cpus(uint32_t (*ticks)[4], int max) {
    // shortcut: covers one processor group of 64 threads, use NtQuerySystemInformationEx for bigger machines.
    SYSTEM_PROCESSOR_PERFORMANCE_INFORMATION cores[64];
    ULONG size = 0;
    if (NtQuerySystemInformation(SystemProcessorPerformanceInformation, cores, sizeof(cores), &size) != 0) return 0;
    int count = size / sizeof(cores[0]);
    if (count > max) count = max;
    for (int i = 0; i < count; i++) {
        // Kernel time includes idle time. The unit is 100 ns, reduced to 1 ms.
        ticks[i][0] = cores[i].UserTime.QuadPart / 10000;
        ticks[i][1] = (cores[i].KernelTime.QuadPart - cores[i].IdleTime.QuadPart) / 10000;
        ticks[i][2] = 0;
        ticks[i][3] = cores[i].IdleTime.QuadPart / 10000;
    }
    return count;
}

int ztop_load(double loads[3]) {
    (void)loads;
    return 0;
}

int ztop_memory(uint64_t *used, uint64_t *total) {
    MEMORYSTATUSEX memory = { .dwLength = sizeof(memory) };
    if (!GlobalMemoryStatusEx(&memory)) return 0;
    *total = memory.ullTotalPhys;
    *used = memory.ullTotalPhys - memory.ullAvailPhys;
    return 1;
}

int ztop_swap(uint64_t *used, uint64_t *total) {
    PERFORMANCE_INFORMATION info = { .cb = sizeof(info) };
    if (!K32GetPerformanceInfo(&info, sizeof(info)) || info.CommitLimit <= info.PhysicalTotal) return 0;
    // Windows reports committed memory. What doesn't fit in RAM is the best estimate of the page file's use.
    *total = (uint64_t)(info.CommitLimit - info.PhysicalTotal) * info.PageSize;
    *used = info.CommitTotal > info.PhysicalTotal ? (uint64_t)(info.CommitTotal - info.PhysicalTotal) * info.PageSize : 0;
    return 1;
}

int ztop_gpu(void) {
    return -1;
}

int ztop_ane(double *active) {
    (void)active;
    return 0;
}

int ztop_temps(struct ztop_temp *out, int max) {
    (void)out;
    (void)max;
    return 0;
}

static int volume_io(const WCHAR *path, uint64_t *read, uint64_t *written) {
    HANDLE device = CreateFileW(path, 0, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (device == INVALID_HANDLE_VALUE) return 0;
    DISK_PERFORMANCE performance;
    DWORD size;
    BOOL ok = DeviceIoControl(device, IOCTL_DISK_PERFORMANCE, NULL, 0, &performance, sizeof(performance), &size, NULL);
    CloseHandle(device);
    if (!ok) return 0;
    *read = performance.BytesRead.QuadPart;
    *written = performance.BytesWritten.QuadPart;
    return 1;
}

int ztop_disks(struct ztop_disk *out, int max) {
    // Without this, an empty card reader opens a dialog.
    SetErrorMode(SEM_FAILCRITICALERRORS);
    DWORD drives = GetLogicalDrives();
    int count = 0;
    for (int i = 0; i < 26 && count < max; i++) {
        if (!(drives & (1u << i))) continue;
        WCHAR root[] = { L'A' + i, L':', L'\\', 0 };
        WCHAR device[] = { L'\\', L'\\', L'.', L'\\', L'A' + i, L':', 0 };
        UINT type = GetDriveTypeW(root);
        ULARGE_INTEGER available, total;
        if ((type != DRIVE_FIXED && type != DRIVE_REMOVABLE) || !GetDiskFreeSpaceExW(root, &available, &total, NULL)) continue;
        struct ztop_disk *disk = &out[count++];
        snprintf(disk->name, sizeof(disk->name), "%c:", 'A' + i);
        snprintf(disk->mount, sizeof(disk->mount), "%c:\\", 'A' + i);
        disk->total = total.QuadPart;
        disk->free = available.QuadPart;
        disk->has_io = volume_io(device, &disk->read, &disk->written);
    }
    return count;
}

int ztop_disk_total(uint64_t bytes[2]) {
    int found = 0;
    bytes[0] = bytes[1] = 0;
    for (int i = 0; i < 32; i++) {
        WCHAR path[32];
        uint64_t read, written;
        wsprintfW(path, L"\\\\.\\PhysicalDrive%d", i);
        if (!volume_io(path, &read, &written)) continue;
        found = 1;
        bytes[0] += read;
        bytes[1] += written;
    }
    return found;
}

int ztop_network(uint64_t bytes[2]) {
    MIB_IF_TABLE2 *table;
    if (GetIfTable2(&table) != NO_ERROR) return 0;
    bytes[0] = bytes[1] = 0;
    for (ULONG i = 0; i < table->NumEntries; i++) {
        const MIB_IF_ROW2 *row = &table->Table[i];
        // Filter drivers repeat the traffic of the adapter below them.
        if (row->Type == IF_TYPE_SOFTWARE_LOOPBACK || row->InterfaceAndOperStatusFlags.FilterInterface) continue;
        bytes[0] += row->InOctets;
        bytes[1] += row->OutOctets;
    }
    FreeMibTable(table);
    return 1;
}

int ztop_battery(struct ztop_battery *out) {
    SYSTEM_BATTERY_STATE state;
    if (CallNtPowerInformation(SystemBatteryState, NULL, 0, &state, sizeof(state)) != 0) return 0;
    if (!state.BatteryPresent || !state.MaxCapacity) return 0;
    *out = (struct ztop_battery){ .percent = 100.0 * state.RemainingCapacity / state.MaxCapacity, .watts = -1, .health = -1, .seconds = -1 };
    if (out->percent > 100) out->percent = 100;
    out->state = state.Charging ? BATTERY_CHARGING
        : state.Discharging ? BATTERY_DISCHARGING
        : state.RemainingCapacity >= state.MaxCapacity ? BATTERY_FULL
        : BATTERY_IDLE;
    LONG milliwatts = (LONG)state.Rate;
    if (state.Rate != 0x80000000) out->watts = (milliwatts < 0 ? -(double)milliwatts : milliwatts) / 1000;
    if (state.Discharging && state.EstimatedTime != 0xffffffff) out->seconds = state.EstimatedTime;
    if (state.Charging && out->watts > 0)
        out->seconds = (int64_t)((state.MaxCapacity - state.RemainingCapacity) / (out->watts * 1000) * 3600);
    return 1;
}

uint64_t ztop_clock(void) {
    FILETIME now;
    GetSystemTimeAsFileTime(&now);
    return ticks_of(now) / 10;
}

static int start_of(HANDLE process, uint64_t *start) {
    FILETIME created, exited, kernel, user;
    if (!GetProcessTimes(process, &created, &exited, &kernel, &user)) return 0;
    *start = ticks_of(created) / 10;
    return 1;
}

int ztop_start(int pid, uint64_t *start) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return 0;
    int ok = start_of(process, start);
    CloseHandle(process);
    return ok;
}

// Returns 0 when it stopped the process, 1 when the process is gone and 2 when Windows refused.
int ztop_terminate(int pid, uint64_t start) {
    HANDLE process = OpenProcess(PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return GetLastError() == ERROR_INVALID_PARAMETER ? 1 : 2;
    uint64_t now;
    int result = !start_of(process, &now) || now != start ? 1 : TerminateProcess(process, 1) ? 0 : 2;
    CloseHandle(process);
    return result;
}

int ztop_command(int pid, char *buffer, int size) {
    enum { process_command_line = 60 };
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return 0;
    static union { UNICODE_STRING text; char bytes[sizeof(UNICODE_STRING) + 65536]; } command;
    ULONG used;
    NTSTATUS status = NtQueryInformationProcess(process, (PROCESSINFOCLASS)process_command_line, &command, sizeof(command), &used);
    CloseHandle(process);
    if (status != 0 || !command.text.Buffer || !command.text.Length) return 0;
    return WideCharToMultiByte(CP_UTF8, 0, command.text.Buffer, command.text.Length / sizeof(WCHAR), buffer, size, NULL, NULL);
}

static void user_name(HANDLE process, char *out, int size) {
    static struct { BYTE sid[SECURITY_MAX_SID_SIZE]; char name[64]; } cache[64];
    static int cached;
    HANDLE token;
    if (!OpenProcessToken(process, TOKEN_QUERY, &token)) return;
    union { TOKEN_USER user; BYTE bytes[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE]; } info;
    DWORD length;
    BOOL ok = GetTokenInformation(token, TokenUser, &info, sizeof(info), &length);
    CloseHandle(token);
    if (!ok) return;
    PSID sid = info.user.User.Sid;
    for (int i = 0; i < cached; i++) {
        if (!EqualSid(sid, cache[i].sid)) continue;
        snprintf(out, size, "%s", cache[i].name);
        return;
    }
    // Looking up a name can ask a domain server, so each one is looked up once.
    WCHAR name[256], domain[256];
    DWORD name_length = 256, domain_length = 256;
    SID_NAME_USE use;
    if (LookupAccountSidW(NULL, sid, name, &name_length, domain, &domain_length, &use)) to_utf8(out, size, name);
    if (cached == 64) cached = 0;
    CopySid(SECURITY_MAX_SID_SIZE, cache[cached].sid, sid);
    snprintf(cache[cached++].name, sizeof(cache[0].name), "%s", out);
}

int ztop_processes(struct ztop_process *out, int max) {
    HANDLE list = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (list == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W entry = { .dwSize = sizeof(entry) };
    int count = 0;
    for (BOOL more = Process32FirstW(list, &entry); more && count < max; more = Process32NextW(list, &entry)) {
        // Process 0 stands for idle time.
        if (entry.th32ProcessID == 0) continue;
        struct ztop_process *process = &out[count++];
        memset(process, 0, sizeof(*process));
        process->pid = entry.th32ProcessID;
        process->parent = entry.th32ParentProcessID;
        process->priority = entry.pcPriClassBase;
        process->threads = entry.cntThreads;
        to_utf8(process->name, sizeof(process->name), entry.szExeFile);

        HANDLE handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process->pid);
        if (!handle) continue;
        FILETIME created, exited, kernel, user;
        if (GetProcessTimes(handle, &created, &exited, &kernel, &user)) {
            process->start = ticks_of(created) / 10;
            process->cpu_ns = (ticks_of(kernel) + ticks_of(user)) * 100;
        }
        PROCESS_MEMORY_COUNTERS memory;
        if (K32GetProcessMemoryInfo(handle, &memory, sizeof(memory))) {
            process->rss = memory.WorkingSetSize;
            process->virt = memory.PagefileUsage;
        }
        IO_COUNTERS io;
        if (GetProcessIoCounters(handle, &io)) {
            process->has_io = 1;
            process->read = io.ReadTransferCount;
            process->written = io.WriteTransferCount;
        }
        user_name(handle, process->user, sizeof(process->user));
        CloseHandle(handle);
    }
    CloseHandle(list);
    return count;
}
