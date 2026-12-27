// what the heat log measures (KaraokeHeat.swift). iOS gives apps no temperature, and no energy for the Neural Engine.
#import <notify.h>
#import <sys/resource.h>
#import <time.h>
#import <unistd.h>
#import "EeveeKaraoke.h"

// in every iPhone's libSystem; only the header is missing from its SDK.
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer) __attribute__((weak_import));

EeveeKaraokeHeatFacts EeveeKaraokeReadHeat(void) {
    EeveeKaraokeHeatFacts facts = {clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) / 1e9, -1, -1};
    struct rusage_info_v6 usage = {0};
    if (proc_pid_rusage && proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&usage) == 0 && usage.ri_energy_nj) {
        facts.processorJoules = usage.ri_energy_nj / 1e9;
    }
    static int token;
    static uint32_t registered;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ registered = notify_register_check("com.apple.system.thermalpressurelevel", &token); });
    uint64_t pressure;
    if (registered == NOTIFY_STATUS_OK && notify_get_state(token, &pressure) == NOTIFY_STATUS_OK) facts.pressure = (int)pressure;
    return facts;
}
