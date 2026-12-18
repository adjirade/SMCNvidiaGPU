// syscore.h — C interface of the Rust system-reading library (see src/lib.rs).
#ifndef SYSCORE_H
#define SYSCORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t plugin_loaded;
    int32_t telemetry;
    int32_t writable;
    int32_t temp;          // -9999 when unknown
    int32_t p_mhz;         // -1 when unknown
    int32_t e_mhz;         // -1 when unknown
    int32_t profile;       // -1 when unknown
    int32_t ac;            // 1 mains, 0 battery, -1 unknown
    int32_t thermal;
    int32_t mode;          // -1 when unknown
    int32_t strict;
    int32_t smt;
    char brand[128];
    char pl_text[32];
    char p_mask[32];
    char e_mask[32];
    char prof_rep[256];
    char hwp_rep[256];
} ScCpuStatus;

typedef struct {
    double cpu_load;
    int32_t cpu_temp;      // -1 when unknown
    uint64_t mem_used;
    uint64_t mem_total;
    int64_t disk_free;
    int64_t disk_total;
    double net_down;
    double net_up;
    int32_t battery;       // -1 when there is no battery
    int32_t charging;
    double uptime;
} ScSystem;

typedef struct {
    int32_t index;
    char name[64];
    int32_t rpm;
} ScFan;

typedef struct {
    int32_t pid;
    int32_t raw;
} ScProc;

typedef struct {
    int32_t loaded;
    int32_t temp;
    int32_t vram_temp;
    int32_t power_mw;
    int32_t inst_mw;
    int32_t tgp_mw;
    int32_t limit_mw;
    int32_t limit_req_mw;
    int32_t fan_rpm;
    int32_t fan_count;
    int32_t fan_max;
    int32_t fans[8];
    int32_t fan_len;
    ScFan system_fans[8];
    int32_t system_fan_len;
    int32_t fan_boost;
    int32_t gpc_mhz;
    int32_t dram_mhz;
    int32_t nvd_mhz;
    int32_t util;
    int32_t fb;
    int32_t enc;
    int32_t dec;
    int32_t jpg;
    int32_t ofa;
    int32_t proc_util;
    int32_t proc_pid;
    ScProc procs[5];
    int32_t proc_len;
    int32_t vram_used_mb;
    int32_t vram_total_mb;
    int32_t pstate;
    int32_t tgp_present;
    int32_t tgp_state;
    int32_t tgp_enable;
    int32_t tgp_ac;
    int32_t pcie_gen;
    int32_t pcie_width;
    int32_t throttle;
    int32_t ecc_corr;
    int32_t ecc_uncorr;
    int32_t bar1_total;
    int32_t bar1_free;
    char vbios[64];
    int32_t has_vbios;
    char state[128];
    int32_t live;
    int32_t poll;
    int32_t layout;
    int32_t fan_slots_seen;
    int32_t remembered_slots;
} ScGpu;

typedef struct {
    int32_t has;
    int32_t is_thunderbolt;
    int32_t vram_mb;
    char name[128];
    char slot[32];
    char address[32];
} ScGpuIdentity;

int32_t sc_cpu_read(ScCpuStatus *out);
void sc_cpu_parse(const char *line, ScCpuStatus *out);
int32_t sc_cpu_set_profile(int32_t value);

void sc_system_read(ScSystem *out);
int32_t sc_smc_celsius(const char *key, double *out);
int32_t sc_smc_fans(ScFan *out, int32_t max);

void sc_gpu_snapshot(ScGpu *out);
void sc_gpu_identity(ScGpuIdentity *out);
int32_t sc_bar1_mb(void);
int32_t sc_has_battery(void);

// Suggested match threshold from enrolled embeddings (count * 512 floats).
float sc_suggest_threshold(const float *vectors, int32_t count);

// Liveness: reset per scan, feed landmarks (10 floats) per frame, returns 1 after enough head movement.
void sc_liveness_reset(void);
int32_t sc_liveness_update(const float *landmarks, int32_t count);

// Text report (CPU, system, GPU, log tail). Returns needed size including terminator.
int32_t sc_diagnostics(char *buf, int32_t len);

// PAM approval socket (Unix socket): callback runs on a server thread, returns 1 for OK.
typedef int32_t (*ScPamCallback)(int32_t uid, void *ctx);
int32_t sc_pam_server_start(const char *path, ScPamCallback cb, void *ctx);
void sc_pam_server_stop(void);
int32_t sc_pam_server_listening(void);

// Single-instance flock. Returns 1 when claimed.
int32_t sc_instance_lock_claim(void);

// Login item (LaunchAgent). Returns 1 when enabled.
int32_t sc_login_enabled(const char *exe);
int32_t sc_login_enable(const char *exe);
void sc_login_disable(void);
int32_t sc_login_repair(const char *exe);

// Enrollment pose from the five landmarks (10 floats).
int32_t sc_head_pose(const float *landmarks, int32_t count, float *out_yaw, float *out_pitch);
int32_t sc_pose_matches(float yaw, float pitch, int32_t target_yaw, int32_t target_pitch);

// Smooth scrolling (Mos-style): config, target delta, and a frame-by-frame smoother.
typedef struct {
    int32_t enabled;
    int32_t reverse_vertical;
    int32_t reverse_horizontal;
    double min_step;
    double gain;
    double duration_ms;
    double speed;
    double smoothness;
} ScScrollConfig;

void sc_scroll_default(ScScrollConfig *out);
double sc_scroll_target(const ScScrollConfig *cfg, double raw, int32_t horizontal);
void sc_scroll_reset(void);
double sc_scroll_step(const ScScrollConfig *cfg, double raw, int32_t horizontal, double dt_ms);

// Input source rules (lines: bundle|domain|source) and shortcut maps (keycode|flags|bundle|domain|action).
int32_t sc_input_rule_match(const char *rules, const char *bundle, const char *domain, char *out, int32_t len);
int32_t sc_shortcut_match(const char *maps, int32_t keycode, uint64_t flags, const char *bundle, const char *domain, char *out, int32_t len);

#ifdef __cplusplus
}
#endif

#endif
