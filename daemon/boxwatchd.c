/*
 * boxwatchd - Ultra-lightweight system & AI-agent telemetry daemon.
 *
 * Single zero-fork C11 binary supporting two modes:
 *   1) collector: samples local Linux telemetry, accepts authenticated HTTPS
 *                 pushes from remote agents (POST /v1/ingest), and serves
 *                 aggregated status + ring-buffer history (GET /v1/status).
 *   2) agent:     samples local Linux telemetry and pushes JSON over pinned
 *                 HTTPS (TLS 1.2+/1.3) to a collector.
 *
 * Designed for minimal RAM (~2-5 MB RSS) and <0.1% CPU on low-memory VPSes.
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

#include <openssl/crypto.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/ssl.h>
#include <openssl/x509.h>

#define MAX_HOSTS           8
#define HISTORY_LEN         60
#define MAX_JSON_SNAPSHOT   16384
#define MAX_RESPONSE_BUF    (MAX_HOSTS * (MAX_JSON_SNAPSHOT + 2048) + 4096)
#define MAX_REQ_BUF         24576
#define PROC_HASH_SIZE      4096
#define MAX_AGENTS_REPORT   8
#define MAX_PROCS_REPORT    6

static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

/* ---------- Safe Bounded String Buffer ---------- */

typedef struct {
    char *data;
    size_t cap;
    size_t len;
} Buf;

static void buf_init(Buf *b, char *storage, size_t cap) {
    b->data = storage;
    b->cap = cap;
    b->len = 0;
    if (cap > 0) b->data[0] = '\0';
}

static void buf_appendf(Buf *b, const char *fmt, ...) {
    if (b->len + 1 >= b->cap) return;
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(b->data + b->len, b->cap - b->len, fmt, ap);
    va_end(ap);
    if (n > 0) {
        size_t avail = b->cap - b->len - 1;
        b->len += ((size_t)n < avail) ? (size_t)n : avail;
    }
}

static void buf_append_raw(Buf *b, const char *s, size_t n) {
    if (b->len + 1 >= b->cap) return;
    size_t avail = b->cap - b->len - 1;
    if (n > avail) n = avail;
    memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
}

static void buf_append_json_str(Buf *b, const char *s) {
    buf_append_raw(b, "\"", 1);
    if (s) {
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
            unsigned char c = *p;
            if (c == '"') {
                buf_append_raw(b, "\\\"", 2);
            } else if (c == '\\') {
                buf_append_raw(b, "\\\\", 2);
            } else if (c == '\b') {
                buf_append_raw(b, "\\b", 2);
            } else if (c == '\f') {
                buf_append_raw(b, "\\f", 2);
            } else if (c == '\n') {
                buf_append_raw(b, "\\n", 2);
            } else if (c == '\r') {
                buf_append_raw(b, "\\r", 2);
            } else if (c == '\t') {
                buf_append_raw(b, "\\t", 2);
            } else if (c < 0x20 || c >= 0x7f) {
                if (c < 0x20) {
                    buf_appendf(b, "\\u%04x", c);
                } else {
                    /* Pass valid UTF-8 bytes through */
                    char ch = (char)c;
                    buf_append_raw(b, &ch, 1);
                }
            } else {
                char ch = (char)c;
                buf_append_raw(b, &ch, 1);
            }
        }
    }
    buf_append_raw(b, "\"", 1);
}

/* ---------- Time & Small File Helpers ---------- */

static double monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static long long read_file_buf(const char *path, char *out, size_t cap) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;
    ssize_t total = 0;
    while ((size_t)total + 1 < cap) {
        ssize_t n = read(fd, out + total, cap - 1 - (size_t)total);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) break;
        total += n;
    }
    close(fd);
    out[total] = '\0';
    return (long long)total;
}

static bool read_long_file(const char *path, long long *out) {
    char tmp[64];
    if (read_file_buf(path, tmp, sizeof(tmp)) <= 0) return false;
    char *end = NULL;
    long long v = strtoll(tmp, &end, 10);
    if (end == tmp) return false;
    *out = v;
    return true;
}

static void trim_trailing(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\n' || s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t')) {
        s[--n] = '\0';
    }
}

/* ---------- Static Host Metadata & Hardware Discovery ---------- */

typedef struct {
    char id[64];
    char label[96];
    char hostname[128];
    char os_name[128];
    char arch[65];
    char cpu_model[128];
    int cpu_cores;
    long page_size;
    long clk_tck;

    char cpu_temp_path[512];
    bool gpu_present;
    char gpu_busy_path[512];
    char gpu_vram_used_path[512];
    char gpu_vram_total_path[512];
    char gpu_temp_path[512];
} HostStatic;

static void detect_os_name(char *out, size_t cap) {
    char buf[2048];
    snprintf(out, cap, "Linux");
    if (read_file_buf("/etc/os-release", buf, sizeof(buf)) <= 0) return;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        if (strncmp(line, "PRETTY_NAME=", 12) == 0) {
            char *v = line + 12;
            if (*v == '"') v++;
            size_t len = strlen(v);
            if (len > 0 && v[len - 1] == '"') v[len - 1] = '\0';
            snprintf(out, cap, "%s", v);
            return;
        }
    }
}

static void detect_cpu_model(char *out, size_t cap) {
    char buf[8192];
    snprintf(out, cap, "Unknown CPU");
    if (read_file_buf("/proc/cpuinfo", buf, sizeof(buf)) <= 0) return;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        if (strncmp(line, "model name", 10) == 0) {
            char *colon = strchr(line, ':');
            if (colon) {
                colon++;
                while (*colon == ' ' || *colon == '\t') colon++;
                trim_trailing(colon);
                snprintf(out, cap, "%s", colon);
                return;
            }
        }
    }
}

static void detect_sensors(HostStatic *hs) {
    hs->cpu_temp_path[0] = '\0';
    hs->gpu_present = false;

    /* CPU temp via /sys/class/hwmon */
    DIR *d = opendir("/sys/class/hwmon");
    if (d) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            if (strncmp(de->d_name, "hwmon", 5) != 0) continue;
            char npath[320], name[64];
            snprintf(npath, sizeof(npath), "/sys/class/hwmon/%s/name", de->d_name);
            if (read_file_buf(npath, name, sizeof(name)) <= 0) continue;
            trim_trailing(name);
            if (strcmp(name, "k10temp") == 0 || strcmp(name, "coretemp") == 0 ||
                strcmp(name, "zenpower") == 0 || strcmp(name, "cpu_thermal") == 0) {
                char tpath[320];
                snprintf(tpath, sizeof(tpath), "/sys/class/hwmon/%s/temp1_input", de->d_name);
                if (access(tpath, R_OK) == 0) {
                    snprintf(hs->cpu_temp_path, sizeof(hs->cpu_temp_path), "%s", tpath);
                    break;
                }
            }
        }
        closedir(d);
    }

    /* Discrete AMD/DRM GPU via /sys/class/drm/card* (pick card with largest VRAM) */
    DIR *drm = opendir("/sys/class/drm");
    if (drm) {
        long long best_vram = 0;
        char best_card[260] = {0};
        struct dirent *de;
        while ((de = readdir(drm)) != NULL) {
            if (strncmp(de->d_name, "card", 4) != 0) continue;
            if (strchr(de->d_name, '-') != NULL) continue; /* skip connector subdirs */
            char vtot_path[320], busy_path[320], vused_path[320];
            snprintf(vtot_path, sizeof(vtot_path), "/sys/class/drm/%s/device/mem_info_vram_total", de->d_name);
            snprintf(vused_path, sizeof(vused_path), "/sys/class/drm/%s/device/mem_info_vram_used", de->d_name);
            snprintf(busy_path, sizeof(busy_path), "/sys/class/drm/%s/device/gpu_busy_percent", de->d_name);
            long long vtot = 0;
            if (read_long_file(vtot_path, &vtot) && vtot > best_vram &&
                access(vused_path, R_OK) == 0 && access(busy_path, R_OK) == 0) {
                best_vram = vtot;
                snprintf(best_card, sizeof(best_card), "%.255s", de->d_name);
            }
        }
        closedir(drm);

        if (best_vram > 0 && best_card[0] != '\0') {
            hs->gpu_present = true;
            snprintf(hs->gpu_busy_path, sizeof(hs->gpu_busy_path),
                     "/sys/class/drm/%.200s/device/gpu_busy_percent", best_card);
            snprintf(hs->gpu_vram_used_path, sizeof(hs->gpu_vram_used_path),
                     "/sys/class/drm/%.200s/device/mem_info_vram_used", best_card);
            snprintf(hs->gpu_vram_total_path, sizeof(hs->gpu_vram_total_path),
                     "/sys/class/drm/%.200s/device/mem_info_vram_total", best_card);

            /* Find matching hwmon under card's device/hwmon */
            char hdir_path[320];
            snprintf(hdir_path, sizeof(hdir_path), "/sys/class/drm/%.200s/device/hwmon", best_card);
            DIR *hd = opendir(hdir_path);
            if (hd) {
                struct dirent *hde;
                while ((hde = readdir(hd)) != NULL) {
                    if (strncmp(hde->d_name, "hwmon", 5) != 0) continue;
                    char tp[512];
                    snprintf(tp, sizeof(tp), "%.250s/%.100s/temp1_input", hdir_path, hde->d_name);
                    if (access(tp, R_OK) == 0) {
                        snprintf(hs->gpu_temp_path, sizeof(hs->gpu_temp_path), "%s", tp);
                        break;
                    }
                }
                closedir(hd);
            }
        }
    }
}

static void host_static_init(HostStatic *hs, const char *id, const char *label) {
    memset(hs, 0, sizeof(*hs));
    if (gethostname(hs->hostname, sizeof(hs->hostname) - 1) != 0) {
        snprintf(hs->hostname, sizeof(hs->hostname), "linux");
    }
    snprintf(hs->id, sizeof(hs->id), "%.63s", (id && id[0]) ? id : hs->hostname);
    snprintf(hs->label, sizeof(hs->label), "%.95s", (label && label[0]) ? label : hs->id);
    detect_os_name(hs->os_name, sizeof(hs->os_name));
    struct utsname u;
    if (uname(&u) == 0) {
        snprintf(hs->arch, sizeof(hs->arch), "%s", u.machine);
    } else {
        snprintf(hs->arch, sizeof(hs->arch), "unknown");
    }
    detect_cpu_model(hs->cpu_model, sizeof(hs->cpu_model));
    hs->cpu_cores = (int)sysconf(_SC_NPROCESSORS_ONLN);
    if (hs->cpu_cores < 1) hs->cpu_cores = 1;
    hs->page_size = sysconf(_SC_PAGESIZE);
    if (hs->page_size <= 0) hs->page_size = 4096;
    hs->clk_tck = sysconf(_SC_CLK_TCK);
    if (hs->clk_tck <= 0) hs->clk_tck = 100;
    detect_sensors(hs);
}

/* ---------- Process Delta Tracker (Fixed Open-Addressing Table) ---------- */

typedef struct {
    int pid;
    unsigned long long ticks;
    unsigned int gen;
} ProcPrevEntry;

typedef struct {
    int pid;
    char kind[24];
    char name[64];
    double cpu_pct;
    double mem_mb;
} ProcInfo;

typedef struct {
    bool has_prev_cpu;
    unsigned long long prev_total;
    unsigned long long prev_idle;
    unsigned long long prev_iowait;

    bool has_prev_net;
    unsigned long long prev_rx;
    unsigned long long prev_tx;
    double prev_net_ts;

    double prev_proc_ts;
    unsigned int proc_gen;
    ProcPrevEntry proc_table[PROC_HASH_SIZE];
} SamplerState;

static unsigned int pid_hash(int pid) {
    unsigned int x = (unsigned int)pid;
    x = ((x >> 16) ^ x) * 0x45d9f3bu;
    return x & (PROC_HASH_SIZE - 1);
}

static bool proc_prev_lookup_and_update(SamplerState *st, int pid, unsigned long long ticks,
                                        unsigned long long *old_ticks) {
    unsigned int idx = pid_hash(pid);
    int free_slot = -1;
    for (int probe = 0; probe < 32; probe++) {
        unsigned int i = (idx + (unsigned int)probe) & (PROC_HASH_SIZE - 1);
        ProcPrevEntry *e = &st->proc_table[i];
        if (e->pid == pid && e->gen == st->proc_gen - 1) {
            *old_ticks = e->ticks;
            e->ticks = ticks;
            e->gen = st->proc_gen;
            return true;
        }
        if (free_slot < 0 && (e->pid == 0 || e->gen < st->proc_gen - 1)) {
            free_slot = (int)i;
        }
    }
    if (free_slot >= 0) {
        st->proc_table[free_slot].pid = pid;
        st->proc_table[free_slot].ticks = ticks;
        st->proc_table[free_slot].gen = st->proc_gen;
    }
    return false;
}

static bool str_contains_ci(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return false;
    size_t nlen = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nlen && p[i] && tolower((unsigned char)p[i]) == tolower((unsigned char)needle[i])) {
            i++;
        }
        if (i == nlen) return true;
    }
    return false;
}

/* Classify coding/AI agent processes; returns true if it's an agent/orchestrator process.
 * Sets *is_primary_agent = true for actual LLM coding agents (counted in agent_count). */
static bool classify_agent(const char *comm, const char *cmdline, char *kind_out, size_t kcap,
                           bool *is_primary_agent) {
    *is_primary_agent = false;

    /* Ignore shells (whose PATH/args may mention agent dirs) and Electron/Chromium helpers */
    if (strcmp(comm, "bash") == 0 || strcmp(comm, "sh") == 0 ||
        strcmp(comm, "zsh") == 0 || strcmp(comm, "fish") == 0 ||
        strcmp(comm, "tmux: server") == 0 || strcmp(comm, "tmux: client") == 0 ||
        strstr(cmdline, "--type=renderer") || strstr(cmdline, "--type=gpu-process") ||
        strstr(cmdline, "--type=utility") || strstr(cmdline, "--type=zygote") ||
        strstr(cmdline, "--type=crashpad") || strstr(cmdline, "__peer-name-lookup") ||
        strstr(cmdline, "NodeChildProcessProxy")) {
        return false;
    }

    if (strcmp(comm, "agy") == 0 || strstr(cmdline, "/agy ") || strstr(cmdline, "antigravity-acp")) {
        snprintf(kind_out, kcap, "antigravity");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "claude") == 0 || strstr(cmdline, "/claude ") ||
        strstr(cmdline, "@anthropic-ai/claude-code") || strstr(cmdline, "/.claude/")) {
        snprintf(kind_out, kcap, "claude");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "codex") == 0 || strstr(cmdline, "/codex ") ||
        strstr(cmdline, "@openai/codex")) {
        snprintf(kind_out, kcap, "codex");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "opencode") == 0 || strstr(cmdline, "/opencode")) {
        snprintf(kind_out, kcap, "opencode");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "aider") == 0 || strstr(cmdline, "/aider ")) {
        snprintf(kind_out, kcap, "aider");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "goose") == 0 || strstr(cmdline, "/goose ")) {
        snprintf(kind_out, kcap, "goose");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "hermes") == 0 || strstr(cmdline, "/hermes ")) {
        snprintf(kind_out, kcap, "hermes");
        *is_primary_agent = true;
        return true;
    }
    if (strcmp(comm, "gemini") == 0 || strstr(cmdline, "@google/gemini-cli")) {
        snprintf(kind_out, kcap, "gemini");
        *is_primary_agent = true;
        return true;
    }
    if (strstr(cmdline, "mcp-remote") || strstr(cmdline, "mcp-server")) {
        snprintf(kind_out, kcap, "mcp");
        *is_primary_agent = false;
        return true;
    }
    if (strcmp(comm, "t3") == 0 || strcmp(comm, "t3code") == 0 ||
        strstr(cmdline, "T3-Code") || strstr(cmdline, "/t3code")) {
        /* Keep main T3 server / app process only */
        if (strstr(cmdline, "apps/server") || strstr(cmdline, "apps/desktop") ||
            strstr(cmdline, "T3-Code.AppImage")) {
            snprintf(kind_out, kcap, "t3");
            *is_primary_agent = false;
            return true;
        }
    }
    (void)str_contains_ci;
    return false;
}

static void insert_top_proc(ProcInfo *arr, int *count, int max_n, const ProcInfo *item, bool sort_by_score) {
    double score_item = sort_by_score ? (item->cpu_pct * 4.0 + item->mem_mb * 0.05) : item->cpu_pct;
    int pos = *count;
    for (int i = 0; i < *count; i++) {
        double score_i = sort_by_score ? (arr[i].cpu_pct * 4.0 + arr[i].mem_mb * 0.05) : arr[i].cpu_pct;
        if (score_item > score_i || (score_item == score_i && item->mem_mb > arr[i].mem_mb)) {
            pos = i;
            break;
        }
    }
    if (pos >= max_n) return;
    int limit = (*count < max_n) ? *count : (max_n - 1);
    for (int i = limit; i > pos; i--) {
        arr[i] = arr[i - 1];
    }
    arr[pos] = *item;
    if (*count < max_n) (*count)++;
}

static void friendly_proc_name(const char *comm, const char *cmdline, char *out, size_t cap) {
    if (cmdline && cmdline[0]) {
        /* If comm is generic like MainThread, node, python, python3, extract script/binary hint */
        if (strcmp(comm, "MainThread") == 0 || strcmp(comm, "node") == 0 ||
            strncmp(comm, "python", 6) == 0 || strcmp(comm, "t3") == 0) {
            /* Find second token if available (e.g. "python manage.py" or "node vite") */
            const char *sp = strchr(cmdline, ' ');
            if (sp) {
                while (*sp == ' ') sp++;
                /* Skip flags like -u, -m */
                while (*sp == '-') {
                    const char *next = strchr(sp, ' ');
                    if (!next) break;
                    sp = next;
                    while (*sp == ' ') sp++;
                }
                if (*sp && *sp != '-') {
                    char tok[96];
                    size_t i = 0;
                    while (sp[i] && sp[i] != ' ' && i + 1 < sizeof(tok)) {
                        tok[i] = sp[i];
                        i++;
                    }
                    tok[i] = '\0';
                    const char *base = strrchr(tok, '/');
                    base = base ? base + 1 : tok;
                    if (base[0]) {
                        const char *prefix = (strcmp(comm, "MainThread") == 0) ? "node" : comm;
                        if (strcmp(comm, "t3") == 0) {
                            snprintf(out, cap, "t3-server");
                        } else {
                            snprintf(out, cap, "%.16s:%.44s", prefix, base);
                        }
                        return;
                    }
                }
            }
        }
    }
    snprintf(out, cap, "%s", comm);
}

/* ---------- Snapshot Collection ---------- */

typedef struct {
    long long ts;
    double cpu_pct;
    double cpu_iowait_pct;
    double load_1, load_5, load_15;
    double cpu_temp_c;
    double uptime_sec;

    long long mem_total_kb;
    long long mem_avail_kb;
    long long mem_used_kb;
    double mem_pct;

    long long swap_total_kb;
    long long swap_used_kb;
    double swap_pct;

    double disk_total_gb;
    double disk_used_gb;
    double disk_avail_gb;
    double disk_pct;

    double net_rx_kbps;
    double net_tx_kbps;

    bool gpu_present;
    double gpu_pct;
    double gpu_vram_used_mb;
    double gpu_vram_total_mb;
    double gpu_temp_c;

    long long daemon_rss_kb;

    int agent_count;
    int agents_n;
    ProcInfo agents[MAX_AGENTS_REPORT];
    int top_procs_n;
    ProcInfo top_procs[MAX_PROCS_REPORT];
} Snapshot;

static long long get_self_rss_kb(long page_size) {
    char buf[128];
    if (read_file_buf("/proc/self/statm", buf, sizeof(buf)) <= 0) return 0;
    long long size_p = 0, rss_p = 0;
    if (sscanf(buf, "%lld %lld", &size_p, &rss_p) == 2) {
        return (rss_p * page_size) / 1024;
    }
    return 0;
}

static void collect_snapshot(const HostStatic *hs, SamplerState *st, Snapshot *sn) {
    memset(sn, 0, sizeof(*sn));
    sn->ts = (long long)time(NULL);
    sn->cpu_temp_c = -1.0;
    sn->gpu_temp_c = -1.0;

    char buf[8192];

    /* 1. CPU from /proc/stat */
    if (read_file_buf("/proc/stat", buf, sizeof(buf)) > 0) {
        unsigned long long u = 0, n = 0, s = 0, id = 0, io = 0, irq = 0, sirq = 0, stl = 0;
        if (sscanf(buf, "cpu %llu %llu %llu %llu %llu %llu %llu %llu",
                   &u, &n, &s, &id, &io, &irq, &sirq, &stl) >= 4) {
            unsigned long long total = u + n + s + id + io + irq + sirq + stl;
            unsigned long long idle_all = id + io;
            if (st->has_prev_cpu && total > st->prev_total) {
                unsigned long long dt = total - st->prev_total;
                unsigned long long did = (idle_all >= st->prev_idle) ? (idle_all - st->prev_idle) : 0;
                unsigned long long dio = (io >= st->prev_iowait) ? (io - st->prev_iowait) : 0;
                sn->cpu_pct = 100.0 * (double)(dt - did) / (double)dt;
                sn->cpu_iowait_pct = 100.0 * (double)dio / (double)dt;
                if (sn->cpu_pct < 0.0) sn->cpu_pct = 0.0;
                if (sn->cpu_pct > 100.0) sn->cpu_pct = 100.0;
            }
            st->prev_total = total;
            st->prev_idle = idle_all;
            st->prev_iowait = io;
            st->has_prev_cpu = true;
        }
    }

    /* 2. Load average */
    if (read_file_buf("/proc/loadavg", buf, sizeof(buf)) > 0) {
        sscanf(buf, "%lf %lf %lf", &sn->load_1, &sn->load_5, &sn->load_15);
    }

    /* 3. Uptime */
    if (read_file_buf("/proc/uptime", buf, sizeof(buf)) > 0) {
        sscanf(buf, "%lf", &sn->uptime_sec);
    }

    /* 4. Memory & Swap from /proc/meminfo */
    if (read_file_buf("/proc/meminfo", buf, sizeof(buf)) > 0) {
        long long swap_free = 0;
        char *save = NULL;
        for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
            if (strncmp(line, "MemTotal:", 9) == 0) sscanf(line + 9, "%lld", &sn->mem_total_kb);
            else if (strncmp(line, "MemAvailable:", 13) == 0) sscanf(line + 13, "%lld", &sn->mem_avail_kb);
            else if (strncmp(line, "SwapTotal:", 10) == 0) sscanf(line + 10, "%lld", &sn->swap_total_kb);
            else if (strncmp(line, "SwapFree:", 9) == 0) sscanf(line + 9, "%lld", &swap_free);
        }
        if (sn->mem_total_kb > 0) {
            sn->mem_used_kb = sn->mem_total_kb - sn->mem_avail_kb;
            if (sn->mem_used_kb < 0) sn->mem_used_kb = 0;
            sn->mem_pct = 100.0 * (double)sn->mem_used_kb / (double)sn->mem_total_kb;
        }
        if (sn->swap_total_kb > 0) {
            sn->swap_used_kb = sn->swap_total_kb - swap_free;
            if (sn->swap_used_kb < 0) sn->swap_used_kb = 0;
            sn->swap_pct = 100.0 * (double)sn->swap_used_kb / (double)sn->swap_total_kb;
        }
    }

    /* 5. Disk / via statvfs */
    struct statvfs vfs;
    if (statvfs("/", &vfs) == 0 && vfs.f_blocks > 0) {
        double fr = (double)vfs.f_frsize;
        double total = (double)vfs.f_blocks * fr;
        double avail = (double)vfs.f_bavail * fr;
        double used = (double)(vfs.f_blocks - vfs.f_bfree) * fr;
        double gb = 1024.0 * 1024.0 * 1024.0;
        sn->disk_total_gb = total / gb;
        sn->disk_avail_gb = avail / gb;
        sn->disk_used_gb = used / gb;
        if (used + avail > 0.0) {
            sn->disk_pct = 100.0 * used / (used + avail);
        }
    }

    /* 6. Network throughput from /proc/net/dev */
    double now_mono = monotonic_sec();
    if (read_file_buf("/proc/net/dev", buf, sizeof(buf)) > 0) {
        unsigned long long rx_sum = 0, tx_sum = 0;
        char *save = NULL;
        int lineno = 0;
        for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save), lineno++) {
            if (lineno < 2) continue;
            char *colon = strchr(line, ':');
            if (!colon) continue;
            *colon = '\0';
            char *iface = line;
            while (*iface == ' ' || *iface == '\t') iface++;
            if (strcmp(iface, "lo") == 0) continue;
            unsigned long long rx = 0, tx = 0, d1, d2, d3, d4, d5, d6, d7;
            if (sscanf(colon + 1, "%llu %llu %llu %llu %llu %llu %llu %llu %llu",
                       &rx, &d1, &d2, &d3, &d4, &d5, &d6, &d7, &tx) == 9) {
                rx_sum += rx;
                tx_sum += tx;
            }
        }
        if (st->has_prev_net && now_mono > st->prev_net_ts) {
            double dt = now_mono - st->prev_net_ts;
            if (rx_sum >= st->prev_rx) sn->net_rx_kbps = ((double)(rx_sum - st->prev_rx) / 1024.0) / dt;
            if (tx_sum >= st->prev_tx) sn->net_tx_kbps = ((double)(tx_sum - st->prev_tx) / 1024.0) / dt;
        }
        st->prev_rx = rx_sum;
        st->prev_tx = tx_sum;
        st->prev_net_ts = now_mono;
        st->has_prev_net = true;
    }

    /* 7. CPU temp */
    if (hs->cpu_temp_path[0]) {
        long long mc = 0;
        if (read_long_file(hs->cpu_temp_path, &mc) && mc > 0 && mc < 150000) {
            sn->cpu_temp_c = (double)mc / 1000.0;
        }
    }

    /* 8. GPU */
    if (hs->gpu_present) {
        long long busy = 0, vused = 0, vtot = 0, gtemp = 0;
        sn->gpu_present = true;
        if (read_long_file(hs->gpu_busy_path, &busy)) sn->gpu_pct = (double)busy;
        if (read_long_file(hs->gpu_vram_used_path, &vused)) sn->gpu_vram_used_mb = (double)vused / (1024.0 * 1024.0);
        if (read_long_file(hs->gpu_vram_total_path, &vtot)) sn->gpu_vram_total_mb = (double)vtot / (1024.0 * 1024.0);
        if (hs->gpu_temp_path[0] && read_long_file(hs->gpu_temp_path, &gtemp) && gtemp > 0) {
            sn->gpu_temp_c = (double)gtemp / 1000.0;
        }
    }

    /* 9. Processes & AI Agents via /proc scan (zero forks!) */
    st->proc_gen++;
    double proc_dt = (st->prev_proc_ts > 0.0 && now_mono > st->prev_proc_ts) ? (now_mono - st->prev_proc_ts) : 0.0;
    st->prev_proc_ts = now_mono;
    pid_t self_pid = getpid();

    DIR *proc = opendir("/proc");
    if (proc) {
        struct dirent *de;
        char path[64];
        char stat_buf[512];
        char cmd_buf[512];

        while ((de = readdir(proc)) != NULL) {
            if (!isdigit((unsigned char)de->d_name[0])) continue;
            int pid = atoi(de->d_name);
            if (pid <= 0 || pid == (int)self_pid) continue;

            snprintf(path, sizeof(path), "/proc/%d/stat", pid);
            if (read_file_buf(path, stat_buf, sizeof(stat_buf)) <= 0) continue;

            char *lp = strchr(stat_buf, '(');
            char *rp = strrchr(stat_buf, ')');
            if (!lp || !rp || rp <= lp) continue;

            char comm[64];
            size_t clen = (size_t)(rp - lp - 1);
            if (clen >= sizeof(comm)) clen = sizeof(comm) - 1;
            memcpy(comm, lp + 1, clen);
            comm[clen] = '\0';

            /* Parse fields after ') ': field 3=state ... 14=utime, 15=stime ... 24=rss */
            char *p = rp + 2;
            char state = *p;
            (void)state;
            unsigned long long utime = 0, stime = 0;
            long long rss_pages = 0;
            /* Walk whitespace-separated tokens starting at field 3 */
            int field = 3;
            while (*p && field <= 24) {
                while (*p == ' ') p++;
                if (!*p) break;
                if (field == 14) utime = strtoull(p, NULL, 10);
                else if (field == 15) stime = strtoull(p, NULL, 10);
                else if (field == 24) {
                    rss_pages = strtoll(p, NULL, 10);
                    break;
                }
                while (*p && *p != ' ') p++;
                field++;
            }

            if (rss_pages <= 0) continue; /* skip kernel threads */

            unsigned long long total_ticks = utime + stime;
            unsigned long long prev_ticks = 0;
            double pcpu = 0.0;
            if (proc_prev_lookup_and_update(st, pid, total_ticks, &prev_ticks) && proc_dt > 0.05) {
                if (total_ticks >= prev_ticks) {
                    double dticks = (double)(total_ticks - prev_ticks);
                    pcpu = 100.0 * (dticks / (double)hs->clk_tck) / proc_dt;
                    if (pcpu > 100.0 * hs->cpu_cores) pcpu = 100.0 * hs->cpu_cores;
                }
            }
            double mem_mb = ((double)rss_pages * (double)hs->page_size) / (1024.0 * 1024.0);

            /* Only read cmdline for processes with meaningful footprint or interesting comm */
            cmd_buf[0] = '\0';
            if (mem_mb >= 4.0 || pcpu >= 0.5 ||
                strcmp(comm, "agy") == 0 || strcmp(comm, "claude") == 0 ||
                strcmp(comm, "codex") == 0 || strcmp(comm, "t3") == 0 ||
                strcmp(comm, "t3code") == 0 || strcmp(comm, "opencode") == 0 ||
                strcmp(comm, "aider") == 0 || strcmp(comm, "goose") == 0) {
                snprintf(path, sizeof(path), "/proc/%d/cmdline", pid);
                long long cl = read_file_buf(path, cmd_buf, sizeof(cmd_buf));
                if (cl > 0) {
                    for (long long i = 0; i < cl - 1; i++) {
                        if (cmd_buf[i] == '\0') cmd_buf[i] = ' ';
                    }
                    cmd_buf[cl] = '\0';
                }
            }

            char kind[24] = {0};
            bool is_primary = false;
            if (classify_agent(comm, cmd_buf, kind, sizeof(kind), &is_primary)) {
                if (is_primary) sn->agent_count++;
                ProcInfo pi;
                memset(&pi, 0, sizeof(pi));
                pi.pid = pid;
                snprintf(pi.kind, sizeof(pi.kind), "%s", kind);
                friendly_proc_name(comm, cmd_buf, pi.name, sizeof(pi.name));
                pi.cpu_pct = pcpu;
                pi.mem_mb = mem_mb;
                insert_top_proc(sn->agents, &sn->agents_n, MAX_AGENTS_REPORT, &pi, true);
            }

            /* Top processes overall */
            if (pcpu >= 0.1 || mem_mb >= 32.0) {
                ProcInfo pi;
                memset(&pi, 0, sizeof(pi));
                pi.pid = pid;
                pi.kind[0] = '\0';
                friendly_proc_name(comm, cmd_buf, pi.name, sizeof(pi.name));
                pi.cpu_pct = pcpu;
                pi.mem_mb = mem_mb;
                insert_top_proc(sn->top_procs, &sn->top_procs_n, MAX_PROCS_REPORT, &pi, true);
            }
        }
        closedir(proc);
    }

    sn->daemon_rss_kb = get_self_rss_kb(hs->page_size);
}

static void format_snapshot_json(const HostStatic *hs, const Snapshot *sn, char *out, size_t cap) {
    Buf b;
    buf_init(&b, out, cap);
    buf_appendf(&b, "{\"id\":");
    buf_append_json_str(&b, hs->id);
    buf_appendf(&b, ",\"label\":");
    buf_append_json_str(&b, hs->label);
    buf_appendf(&b, ",\"hostname\":");
    buf_append_json_str(&b, hs->hostname);
    buf_appendf(&b, ",\"os\":");
    buf_append_json_str(&b, hs->os_name);
    buf_appendf(&b, ",\"arch\":");
    buf_append_json_str(&b, hs->arch);
    buf_appendf(&b, ",\"cpu_model\":");
    buf_append_json_str(&b, hs->cpu_model);
    buf_appendf(&b, ",\"cpu_cores\":%d", hs->cpu_cores);
    buf_appendf(&b, ",\"ts\":%lld", sn->ts);
    buf_appendf(&b, ",\"uptime_sec\":%.0f", sn->uptime_sec);
    buf_appendf(&b, ",\"cpu_pct\":%.1f", sn->cpu_pct);
    buf_appendf(&b, ",\"cpu_iowait_pct\":%.1f", sn->cpu_iowait_pct);
    buf_appendf(&b, ",\"load\":[%.2f,%.2f,%.2f]", sn->load_1, sn->load_5, sn->load_15);
    if (sn->cpu_temp_c >= 0.0) {
        buf_appendf(&b, ",\"cpu_temp_c\":%.1f", sn->cpu_temp_c);
    } else {
        buf_appendf(&b, ",\"cpu_temp_c\":null");
    }
    buf_appendf(&b, ",\"mem_total_kb\":%lld,\"mem_used_kb\":%lld,\"mem_avail_kb\":%lld,\"mem_pct\":%.1f",
                sn->mem_total_kb, sn->mem_used_kb, sn->mem_avail_kb, sn->mem_pct);
    buf_appendf(&b, ",\"swap_total_kb\":%lld,\"swap_used_kb\":%lld,\"swap_pct\":%.1f",
                sn->swap_total_kb, sn->swap_used_kb, sn->swap_pct);
    buf_appendf(&b, ",\"disk_total_gb\":%.1f,\"disk_used_gb\":%.1f,\"disk_avail_gb\":%.1f,\"disk_pct\":%.1f",
                sn->disk_total_gb, sn->disk_used_gb, sn->disk_avail_gb, sn->disk_pct);
    buf_appendf(&b, ",\"net_rx_kbps\":%.1f,\"net_tx_kbps\":%.1f", sn->net_rx_kbps, sn->net_tx_kbps);
    if (sn->gpu_present) {
        buf_appendf(&b, ",\"gpu\":{\"pct\":%.0f,\"vram_used_mb\":%.0f,\"vram_total_mb\":%.0f",
                    sn->gpu_pct, sn->gpu_vram_used_mb, sn->gpu_vram_total_mb);
        if (sn->gpu_temp_c >= 0.0) {
            buf_appendf(&b, ",\"temp_c\":%.1f}", sn->gpu_temp_c);
        } else {
            buf_appendf(&b, ",\"temp_c\":null}");
        }
    } else {
        buf_appendf(&b, ",\"gpu\":null");
    }
    buf_appendf(&b, ",\"daemon_rss_kb\":%lld", sn->daemon_rss_kb);
    buf_appendf(&b, ",\"agent_count\":%d,\"agents\":[", sn->agent_count);
    for (int i = 0; i < sn->agents_n; i++) {
        if (i > 0) buf_append_raw(&b, ",", 1);
        buf_appendf(&b, "{\"pid\":%d,\"kind\":", sn->agents[i].pid);
        buf_append_json_str(&b, sn->agents[i].kind);
        buf_appendf(&b, ",\"name\":");
        buf_append_json_str(&b, sn->agents[i].name);
        buf_appendf(&b, ",\"cpu_pct\":%.1f,\"mem_mb\":%.0f}", sn->agents[i].cpu_pct, sn->agents[i].mem_mb);
    }
    buf_appendf(&b, "],\"top_procs\":[");
    for (int i = 0; i < sn->top_procs_n; i++) {
        if (i > 0) buf_append_raw(&b, ",", 1);
        buf_appendf(&b, "{\"pid\":%d,\"name\":", sn->top_procs[i].pid);
        buf_append_json_str(&b, sn->top_procs[i].name);
        buf_appendf(&b, ",\"cpu_pct\":%.1f,\"mem_mb\":%.0f}", sn->top_procs[i].cpu_pct, sn->top_procs[i].mem_mb);
    }
    buf_appendf(&b, "]}");
}

/* ---------- Collector Store (Fixed Static Ring Buffers) ---------- */

typedef struct {
    long long ts;
    float cpu_pct;
    float mem_pct;
} HistoryPoint;

typedef struct {
    bool used;
    char id[64];
    long long received_at;
    char snapshot_json[MAX_JSON_SNAPSHOT];
    size_t snapshot_len;

    HistoryPoint hist[HISTORY_LEN];
    int hist_head;
    int hist_count;
} HostSlot;

static HostSlot g_hosts[MAX_HOSTS];
static char g_status_buf[MAX_RESPONSE_BUF];

static HostSlot *find_or_alloc_host(const char *id) {
    for (int i = 0; i < MAX_HOSTS; i++) {
        if (g_hosts[i].used && strcmp(g_hosts[i].id, id) == 0) {
            return &g_hosts[i];
        }
    }
    for (int i = 0; i < MAX_HOSTS; i++) {
        if (!g_hosts[i].used) {
            memset(&g_hosts[i], 0, sizeof(g_hosts[i]));
            g_hosts[i].used = true;
            snprintf(g_hosts[i].id, sizeof(g_hosts[i].id), "%s", id);
            return &g_hosts[i];
        }
    }
    return NULL;
}

static void host_slot_update(const char *id, const char *json, size_t json_len,
                             long long now_ts, double cpu_pct, double mem_pct) {
    if (!id || !id[0] || json_len == 0 || json_len >= MAX_JSON_SNAPSHOT) return;
    HostSlot *slot = find_or_alloc_host(id);
    if (!slot) return;

    memcpy(slot->snapshot_json, json, json_len);
    slot->snapshot_json[json_len] = '\0';
    slot->snapshot_len = json_len;
    slot->received_at = now_ts;

    slot->hist[slot->hist_head].ts = now_ts;
    slot->hist[slot->hist_head].cpu_pct = (float)cpu_pct;
    slot->hist[slot->hist_head].mem_pct = (float)mem_pct;
    slot->hist_head = (slot->hist_head + 1) % HISTORY_LEN;
    if (slot->hist_count < HISTORY_LEN) slot->hist_count++;
}

/* Minimal safe JSON field extractors for ingest validation */
static bool extract_json_string(const char *json, const char *key, char *out, size_t cap) {
    char pat[80];
    snprintf(pat, sizeof(pat), "\"%s\":\"", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    size_t i = 0;
    while (*p && *p != '"' && i + 1 < cap) {
        if (*p == '\\' && p[1]) p++;
        out[i++] = *p++;
    }
    out[i] = '\0';
    return (*p == '"' && i > 0);
}

static bool extract_json_double(const char *json, const char *key, double *out) {
    char pat[80];
    snprintf(pat, sizeof(pat), "\"%s\":", key);
    const char *p = strstr(json, pat);
    if (!p) return false;
    p += strlen(pat);
    char *end = NULL;
    double v = strtod(p, &end);
    if (end == p) return false;
    *out = v;
    return true;
}

static size_t build_status_json(long page_size) {
    Buf b;
    buf_init(&b, g_status_buf, sizeof(g_status_buf));
    long long now_ts = (long long)time(NULL);
    long long rss_kb = get_self_rss_kb(page_size);
    buf_appendf(&b, "{\"server_ts\":%lld,\"collector_rss_kb\":%lld,\"hosts\":[", now_ts, rss_kb);

    bool first = true;
    for (int i = 0; i < MAX_HOSTS; i++) {
        HostSlot *s = &g_hosts[i];
        if (!s->used || s->snapshot_len == 0) continue;
        if (!first) buf_append_raw(&b, ",", 1);
        first = false;

        buf_appendf(&b, "{\"received_at\":%lld,\"metrics\":", s->received_at);
        buf_append_raw(&b, s->snapshot_json, s->snapshot_len);
        buf_appendf(&b, ",\"history\":[");

        int start = (s->hist_head - s->hist_count + HISTORY_LEN) % HISTORY_LEN;
        for (int j = 0; j < s->hist_count; j++) {
            int idx = (start + j) % HISTORY_LEN;
            if (j > 0) buf_append_raw(&b, ",", 1);
            buf_appendf(&b, "[%lld,%.1f,%.1f]",
                        s->hist[idx].ts,
                        (double)s->hist[idx].cpu_pct,
                        (double)s->hist[idx].mem_pct);
        }
        buf_appendf(&b, "]}");
    }
    buf_appendf(&b, "]}");
    return b.len;
}

/* ---------- Auth & Hex Helpers ---------- */

static bool load_token(const char *token_file, char *out, size_t cap) {
    if (token_file && token_file[0]) {
        if (read_file_buf(token_file, out, cap) <= 0) {
            fprintf(stderr, "boxwatchd: failed to read token file %s\n", token_file);
            return false;
        }
        trim_trailing(out);
        return strlen(out) >= 16;
    }
    const char *env = getenv("BOXWATCH_TOKEN");
    if (env && strlen(env) >= 16) {
        snprintf(out, cap, "%s", env);
        return true;
    }
    return false;
}

static bool token_matches(const char *provided, const char *expected) {
    size_t lp = strlen(provided);
    size_t le = strlen(expected);
    if (lp != le || le == 0) return false;
    return CRYPTO_memcmp(provided, expected, le) == 0;
}

static bool parse_hex32(const char *hex, unsigned char out[32]) {
    size_t n = 0;
    unsigned char hi = 0;
    bool have_hi = false;
    for (const char *p = hex; *p; p++) {
        if (*p == ':' || *p == ' ' || *p == '\n' || *p == '\r') continue;
        unsigned char v;
        if (*p >= '0' && *p <= '9') v = (unsigned char)(*p - '0');
        else if (*p >= 'a' && *p <= 'f') v = (unsigned char)(10 + *p - 'a');
        else if (*p >= 'A' && *p <= 'F') v = (unsigned char)(10 + *p - 'A');
        else return false;

        if (!have_hi) {
            hi = v;
            have_hi = true;
        } else {
            if (n >= 32) return false;
            out[n++] = (unsigned char)((hi << 4) | v);
            have_hi = false;
        }
    }
    return (n == 32 && !have_hi);
}

/* ---------- TLS HTTP Server (Collector Mode) ---------- */

#define MAX_CLIENT_PINS 16

typedef struct {
    unsigned char pins[MAX_CLIENT_PINS][32];
    int count;
} ClientPinList;

static int verify_cb_accept_all(int preverify_ok, X509_STORE_CTX *ctx) {
    (void)preverify_ok;
    (void)ctx;
    /* Exact SHA-256 fingerprint pinning is enforced after handshake. */
    return 1;
}

static bool client_cert_allowed(SSL *ssl, const ClientPinList *allow) {
    if (!ssl || !allow || allow->count == 0) return false;
    X509 *cert = SSL_get_peer_certificate(ssl);
    if (!cert) return false;
    unsigned char digest[32];
    unsigned int dlen = 0;
    bool ok = false;
    if (X509_digest(cert, EVP_sha256(), digest, &dlen) == 1 && dlen == 32) {
        for (int i = 0; i < allow->count; i++) {
            if (CRYPTO_memcmp(digest, allow->pins[i], 32) == 0) {
                ok = true;
                break;
            }
        }
    }
    X509_free(cert);
    return ok;
}

static bool add_client_pins(ClientPinList *list, const char *spec) {
    char copy[2048];
    snprintf(copy, sizeof(copy), "%s", spec);
    char *save = NULL;
    for (char *tok = strtok_r(copy, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
        if (list->count >= MAX_CLIENT_PINS) return false;
        if (!parse_hex32(tok, list->pins[list->count])) return false;
        list->count++;
    }
    return list->count > 0;
}

static void set_sock_timeouts(int fd, int sec) {
    struct timeval tv;
    tv.tv_sec = sec;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
}

static void send_http_resp(SSL *ssl, int fd, int code, const char *status, const char *body, size_t body_len) {
    char hdr[512];
    int hlen = snprintf(hdr, sizeof(hdr),
                        "HTTP/1.1 %d %s\r\n"
                        "Content-Type: application/json\r\n"
                        "Content-Length: %zu\r\n"
                        "Cache-Control: no-store\r\n"
                        "Connection: close\r\n"
                        "\r\n",
                        code, status, body_len);
    if (ssl) {
        SSL_write(ssl, hdr, hlen);
        if (body_len > 0) SSL_write(ssl, body, (int)body_len);
    } else {
        (void)write(fd, hdr, (size_t)hlen);
        if (body_len > 0) (void)write(fd, body, body_len);
    }
}

static ssize_t conn_read(SSL *ssl, int fd, char *buf, size_t len) {
    if (ssl) return SSL_read(ssl, buf, (int)len);
    return read(fd, buf, len);
}

static void handle_client(int cfd, SSL_CTX *ctx, const char *auth_token,
                          const ClientPinList *client_pins, long page_size) {
    static char req[MAX_REQ_BUF];
    set_sock_timeouts(cfd, 3);

    SSL *ssl = NULL;
    if (ctx) {
        ssl = SSL_new(ctx);
        if (!ssl) { close(cfd); return; }
        SSL_set_fd(ssl, cfd);
        if (SSL_accept(ssl) <= 0) {
            SSL_free(ssl);
            close(cfd);
            return;
        }
    }

    size_t total = 0;
    char *hdr_end = NULL;
    size_t content_length = 0;
    bool parsed_hdr = false;

    while (total + 1 < sizeof(req)) {
        ssize_t n = conn_read(ssl, cfd, req + total, sizeof(req) - 1 - total);
        if (n <= 0) break;
        total += (size_t)n;
        req[total] = '\0';

        if (!parsed_hdr) {
            hdr_end = strstr(req, "\r\n\r\n");
            if (hdr_end) {
                parsed_hdr = true;
                /* Extract Content-Length (case-insensitive) */
                char *p = req;
                while (p < hdr_end) {
                    if (strncasecmp(p, "Content-Length:", 15) == 0) {
                        content_length = strtoul(p + 15, NULL, 10);
                        break;
                    }
                    char *nl = strstr(p, "\r\n");
                    if (!nl || nl >= hdr_end) break;
                    p = nl + 2;
                }
                if (content_length > MAX_JSON_SNAPSHOT) {
                    const char *err = "{\"error\":\"payload too large\"}";
                    send_http_resp(ssl, cfd, 413, "Payload Too Large", err, strlen(err));
                    goto cleanup;
                }
            }
        }
        if (parsed_hdr) {
            size_t hdr_len = (size_t)(hdr_end - req) + 4;
            if (total >= hdr_len + content_length) break;
        }
    }

    if (!parsed_hdr) goto cleanup;

    /* Parse request line */
    char method[16] = {0}, path[128] = {0};
    if (sscanf(req, "%15s %127s", method, path) != 2) {
        const char *err = "{\"error\":\"bad request\"}";
        send_http_resp(ssl, cfd, 400, "Bad Request", err, strlen(err));
        goto cleanup;
    }

    /* Strip query string if present */
    char *q = strchr(path, '?');
    if (q) *q = '\0';

    if (strcmp(method, "GET") == 0 && strcmp(path, "/health") == 0) {
        const char *ok = "{\"ok\":true}";
        send_http_resp(ssl, cfd, 200, "OK", ok, strlen(ok));
        goto cleanup;
    }

    /* Verify either mTLS client certificate pin OR Authorization: Bearer <token> */
    bool authed = client_cert_allowed(ssl, client_pins);
    if (!authed && auth_token && auth_token[0]) {
        char provided[256] = {0};
        char *p = req;
        while (p < hdr_end) {
            if (strncasecmp(p, "Authorization:", 14) == 0) {
                char *v = p + 14;
                while (*v == ' ' || *v == '\t') v++;
                if (strncasecmp(v, "Bearer ", 7) == 0) {
                    v += 7;
                    while (*v == ' ') v++;
                    size_t i = 0;
                    while (v[i] && v[i] != '\r' && v[i] != '\n' && i + 1 < sizeof(provided)) {
                        provided[i] = v[i];
                        i++;
                    }
                    provided[i] = '\0';
                }
                break;
            }
            char *nl = strstr(p, "\r\n");
            if (!nl || nl >= hdr_end) break;
            p = nl + 2;
        }
        authed = token_matches(provided, auth_token);
    }

    if (!authed) {
        const char *err = "{\"error\":\"unauthorized\"}";
        send_http_resp(ssl, cfd, 401, "Unauthorized", err, strlen(err));
        goto cleanup;
    }

    if (strcmp(method, "GET") == 0 && strcmp(path, "/v1/status") == 0) {
        size_t len = build_status_json(page_size);
        send_http_resp(ssl, cfd, 200, "OK", g_status_buf, len);
    } else if (strcmp(method, "POST") == 0 && strcmp(path, "/v1/ingest") == 0) {
        char *body = hdr_end + 4;
        size_t body_avail = total - (size_t)(body - req);
        if (content_length == 0 || body_avail < content_length || body[0] != '{' || body[content_length - 1] != '}') {
            const char *err = "{\"error\":\"invalid body\"}";
            send_http_resp(ssl, cfd, 400, "Bad Request", err, strlen(err));
            goto cleanup;
        }
        body[content_length] = '\0';

        char host_id[64] = {0};
        double cpu_pct = 0.0, mem_pct = 0.0;
        if (!extract_json_string(body, "id", host_id, sizeof(host_id))) {
            const char *err = "{\"error\":\"missing id\"}";
            send_http_resp(ssl, cfd, 400, "Bad Request", err, strlen(err));
            goto cleanup;
        }
        (void)extract_json_double(body, "cpu_pct", &cpu_pct);
        (void)extract_json_double(body, "mem_pct", &mem_pct);

        host_slot_update(host_id, body, content_length, (long long)time(NULL), cpu_pct, mem_pct);
        const char *ok = "{\"ok\":true}";
        send_http_resp(ssl, cfd, 200, "OK", ok, strlen(ok));
    } else {
        const char *err = "{\"error\":\"not found\"}";
        send_http_resp(ssl, cfd, 404, "Not Found", err, strlen(err));
    }

cleanup:
    if (ssl) {
        SSL_shutdown(ssl);
        SSL_free(ssl);
    }
    close(cfd);
}

static int bind_listen(const char *bind_str) {
    char host[128] = "0.0.0.0";
    char port[16] = "9876";

    const char *colon = strrchr(bind_str, ':');
    if (colon) {
        size_t hlen = (size_t)(colon - bind_str);
        if (hlen > 0 && hlen < sizeof(host)) {
            memcpy(host, bind_str, hlen);
            host[hlen] = '\0';
        }
        snprintf(port, sizeof(port), "%s", colon + 1);
    } else {
        snprintf(port, sizeof(port), "%s", bind_str);
    }

    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_flags = AI_PASSIVE;

    if (getaddrinfo(host, port, &hints, &res) != 0 || !res) {
        fprintf(stderr, "boxwatchd: getaddrinfo(%s:%s) failed\n", host, port);
        return -1;
    }

    int fd = -1;
    for (struct addrinfo *r = res; r; r = r->ai_next) {
        fd = socket(r->ai_family, r->ai_socktype | SOCK_CLOEXEC, r->ai_protocol);
        if (fd < 0) continue;
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        if (bind(fd, r->ai_addr, r->ai_addrlen) == 0 && listen(fd, 16) == 0) {
            break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);
    return fd;
}

static int run_collector(const HostStatic *hs, const char *listen_addr, const char *cert_path,
                         const char *key_path, bool no_tls, const char *token,
                         const ClientPinList *client_pins, int interval_sec) {
    SSL_CTX *ctx = NULL;
    if (!no_tls) {
        if (!cert_path || !key_path) {
            fprintf(stderr, "boxwatchd: collector requires --cert and --key (or --no-tls)\n");
            return 1;
        }
        ctx = SSL_CTX_new(TLS_server_method());
        if (!ctx) {
            fprintf(stderr, "boxwatchd: SSL_CTX_new failed\n");
            return 1;
        }
        SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
        if (SSL_CTX_use_certificate_chain_file(ctx, cert_path) <= 0 ||
            SSL_CTX_use_PrivateKey_file(ctx, key_path, SSL_FILETYPE_PEM) <= 0 ||
            !SSL_CTX_check_private_key(ctx)) {
            fprintf(stderr, "boxwatchd: failed to load TLS cert/key (%s, %s)\n", cert_path, key_path);
            ERR_print_errors_fp(stderr);
            SSL_CTX_free(ctx);
            return 1;
        }
        if (client_pins && client_pins->count > 0) {
            SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, verify_cb_accept_all);
            SSL_CTX_set_verify_depth(ctx, 2);
        }
    }

    int lfd = bind_listen(listen_addr);
    if (lfd < 0) {
        fprintf(stderr, "boxwatchd: failed to bind %s: %s\n", listen_addr, strerror(errno));
        if (ctx) SSL_CTX_free(ctx);
        return 1;
    }

    SamplerState sampler;
    memset(&sampler, 0, sizeof(sampler));
    Snapshot sn;
    static char local_json[MAX_JSON_SNAPSHOT];

    /* Warm up CPU/net deltas immediately, then sample on schedule */
    collect_snapshot(hs, &sampler, &sn);
    format_snapshot_json(hs, &sn, local_json, sizeof(local_json));
    host_slot_update(hs->id, local_json, strlen(local_json), sn.ts, sn.cpu_pct, sn.mem_pct);

    double next_sample = monotonic_sec() + (double)interval_sec;
    fprintf(stderr, "boxwatchd: collector listening on %s (%s), local_id=%s, interval=%ds, rss=%lld KB\n",
            listen_addr, no_tls ? "HTTP" : "HTTPS", hs->id, interval_sec, sn.daemon_rss_kb);

    while (!g_stop) {
        double now = monotonic_sec();
        int timeout_ms = (int)((next_sample - now) * 1000.0);
        if (timeout_ms < 0) timeout_ms = 0;
        if (timeout_ms > interval_sec * 1000) timeout_ms = interval_sec * 1000;

        struct pollfd pfd;
        pfd.fd = lfd;
        pfd.events = POLLIN;
        pfd.revents = 0;

        int pr = poll(&pfd, 1, timeout_ms);
        if (pr > 0 && (pfd.revents & POLLIN)) {
            int cfd = accept4(lfd, NULL, NULL, SOCK_CLOEXEC);
            if (cfd >= 0) {
                handle_client(cfd, ctx, token, client_pins, hs->page_size);
            }
        }

        now = monotonic_sec();
        if (now >= next_sample) {
            collect_snapshot(hs, &sampler, &sn);
            format_snapshot_json(hs, &sn, local_json, sizeof(local_json));
            host_slot_update(hs->id, local_json, strlen(local_json), sn.ts, sn.cpu_pct, sn.mem_pct);
            next_sample = now + (double)interval_sec;
        }
    }

    close(lfd);
    if (ctx) SSL_CTX_free(ctx);
    return 0;
}

/* ---------- TLS HTTP Client (Agent Mode) ---------- */

typedef struct {
    bool use_tls;
    char host[128];
    char port[16];
    char path[128];
} ParsedUrl;

static bool parse_url(const char *url, ParsedUrl *out) {
    memset(out, 0, sizeof(*out));
    const char *p = url;
    if (strncmp(p, "https://", 8) == 0) {
        out->use_tls = true;
        p += 8;
        snprintf(out->port, sizeof(out->port), "443");
    } else if (strncmp(p, "http://", 7) == 0) {
        out->use_tls = false;
        p += 7;
        snprintf(out->port, sizeof(out->port), "80");
    } else {
        return false;
    }

    const char *slash = strchr(p, '/');
    const char *host_end = slash ? slash : p + strlen(p);
    snprintf(out->path, sizeof(out->path), "%s", slash ? slash : "/v1/ingest");

    const char *colon = NULL;
    for (const char *c = p; c < host_end; c++) {
        if (*c == ':') colon = c;
    }
    if (colon) {
        size_t hlen = (size_t)(colon - p);
        if (hlen == 0 || hlen >= sizeof(out->host)) return false;
        memcpy(out->host, p, hlen);
        out->host[hlen] = '\0';
        size_t plen = (size_t)(host_end - colon - 1);
        if (plen == 0 || plen >= sizeof(out->port)) return false;
        memcpy(out->port, colon + 1, plen);
        out->port[plen] = '\0';
    } else {
        size_t hlen = (size_t)(host_end - p);
        if (hlen == 0 || hlen >= sizeof(out->host)) return false;
        memcpy(out->host, p, hlen);
        out->host[hlen] = '\0';
    }
    return true;
}

static int connect_with_timeout(const char *host, const char *port, int timeout_ms) {
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    if (getaddrinfo(host, port, &hints, &res) != 0 || !res) return -1;

    int fd = -1;
    for (struct addrinfo *r = res; r; r = r->ai_next) {
        fd = socket(r->ai_family, r->ai_socktype | SOCK_NONBLOCK | SOCK_CLOEXEC, r->ai_protocol);
        if (fd < 0) continue;
        int rc = connect(fd, r->ai_addr, r->ai_addrlen);
        if (rc < 0 && errno != EINPROGRESS) {
            close(fd);
            fd = -1;
            continue;
        }
        if (rc != 0) {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            if (poll(&pfd, 1, timeout_ms) <= 0) {
                close(fd);
                fd = -1;
                continue;
            }
            int so_err = 0;
            socklen_t slen = sizeof(so_err);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) < 0 || so_err != 0) {
                close(fd);
                fd = -1;
                continue;
            }
        }
        /* Restore blocking mode + timeouts for TLS/HTTP I/O */
        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0) fcntl(fd, F_SETFL, flags & ~O_NONBLOCK);
        set_sock_timeouts(fd, 3);
        break;
    }
    freeaddrinfo(res);
    return fd;
}

static bool push_snapshot(SSL_CTX *ctx, const ParsedUrl *u, const char *token,
                          bool has_pin, const unsigned char pin[32],
                          const char *json, size_t json_len, char *err_out, size_t err_cap) {
    int fd = connect_with_timeout(u->host, u->port, 3000);
    if (fd < 0) {
        snprintf(err_out, err_cap, "connect %.80s:%.12s failed", u->host, u->port);
        return false;
    }

    SSL *ssl = NULL;
    if (u->use_tls) {
        ssl = SSL_new(ctx);
        if (!ssl) {
            close(fd);
            snprintf(err_out, err_cap, "SSL_new failed");
            return false;
        }
        SSL_set_fd(ssl, fd);
        SSL_set_tlsext_host_name(ssl, u->host);
        if (SSL_connect(ssl) <= 0) {
            snprintf(err_out, err_cap, "TLS handshake failed");
            SSL_free(ssl);
            close(fd);
            return false;
        }

        if (has_pin) {
            X509 *cert = SSL_get_peer_certificate(ssl);
            if (!cert) {
                snprintf(err_out, err_cap, "no peer certificate");
                SSL_shutdown(ssl);
                SSL_free(ssl);
                close(fd);
                return false;
            }
            unsigned char digest[32];
            unsigned int dlen = 0;
            bool ok = (X509_digest(cert, EVP_sha256(), digest, &dlen) == 1 &&
                       dlen == 32 && CRYPTO_memcmp(digest, pin, 32) == 0);
            X509_free(cert);
            if (!ok) {
                snprintf(err_out, err_cap, "certificate SHA-256 pin mismatch");
                SSL_shutdown(ssl);
                SSL_free(ssl);
                close(fd);
                return false;
            }
        }
    }

    char hdr[1024];
    int hlen;
    if (token && token[0]) {
        hlen = snprintf(hdr, sizeof(hdr),
                        "POST %s HTTP/1.1\r\n"
                        "Host: %s:%s\r\n"
                        "Authorization: Bearer %s\r\n"
                        "Content-Type: application/json\r\n"
                        "Content-Length: %zu\r\n"
                        "Connection: close\r\n"
                        "\r\n",
                        u->path, u->host, u->port, token, json_len);
    } else {
        hlen = snprintf(hdr, sizeof(hdr),
                        "POST %s HTTP/1.1\r\n"
                        "Host: %s:%s\r\n"
                        "Content-Type: application/json\r\n"
                        "Content-Length: %zu\r\n"
                        "Connection: close\r\n"
                        "\r\n",
                        u->path, u->host, u->port, json_len);
    }

    bool sent_ok = false;
    if (ssl) {
        sent_ok = (SSL_write(ssl, hdr, hlen) == hlen && SSL_write(ssl, json, (int)json_len) == (int)json_len);
    } else {
        sent_ok = (write(fd, hdr, (size_t)hlen) == (ssize_t)hlen &&
                   write(fd, json, json_len) == (ssize_t)json_len);
    }

    bool ok = false;
    if (sent_ok) {
        char resp[512];
        ssize_t n = conn_read(ssl, fd, resp, sizeof(resp) - 1);
        if (n > 0) {
            resp[n] = '\0';
            int status_code = 0;
            if (sscanf(resp, "HTTP/%*s %d", &status_code) == 1 && status_code >= 200 && status_code < 300) {
                ok = true;
            } else {
                snprintf(err_out, err_cap, "HTTP %d", status_code);
            }
        } else {
            snprintf(err_out, err_cap, "empty response");
        }
    } else {
        snprintf(err_out, err_cap, "write failed");
    }

    if (ssl) {
        SSL_shutdown(ssl);
        SSL_free(ssl);
    }
    close(fd);
    return ok;
}

static int run_agent(const HostStatic *hs, const char *target_url, const char *token,
                     const char *cert_sha256, const char *client_cert, const char *client_key,
                     int interval_sec) {
    ParsedUrl u;
    if (!parse_url(target_url, &u)) {
        fprintf(stderr, "boxwatchd: invalid --target URL: %s\n", target_url);
        return 1;
    }

    unsigned char pin[32];
    bool has_pin = false;
    if (cert_sha256 && cert_sha256[0]) {
        if (!parse_hex32(cert_sha256, pin)) {
            fprintf(stderr, "boxwatchd: invalid --cert-sha256 (expected 64 hex chars)\n");
            return 1;
        }
        has_pin = true;
    }

    SSL_CTX *ctx = NULL;
    if (u.use_tls) {
        ctx = SSL_CTX_new(TLS_client_method());
        if (!ctx) {
            fprintf(stderr, "boxwatchd: SSL_CTX_new failed\n");
            return 1;
        }
        SSL_CTX_set_min_proto_version(ctx, TLS1_2_VERSION);
        if (!has_pin) {
            SSL_CTX_set_default_verify_paths(ctx);
            SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER, NULL);
        } else {
            /* Cert is explicitly pinned by SHA-256 digest after handshake */
            SSL_CTX_set_verify(ctx, SSL_VERIFY_NONE, NULL);
        }
        if (client_cert && client_key) {
            if (SSL_CTX_use_certificate_chain_file(ctx, client_cert) <= 0 ||
                SSL_CTX_use_PrivateKey_file(ctx, client_key, SSL_FILETYPE_PEM) <= 0 ||
                !SSL_CTX_check_private_key(ctx)) {
                fprintf(stderr, "boxwatchd: failed to load client cert/key (%s, %s)\n", client_cert, client_key);
                ERR_print_errors_fp(stderr);
                SSL_CTX_free(ctx);
                return 1;
            }
        }
    }

    SamplerState sampler;
    memset(&sampler, 0, sizeof(sampler));
    Snapshot sn;
    static char json[MAX_JSON_SNAPSHOT];

    /* Initial baseline sample */
    collect_snapshot(hs, &sampler, &sn);
    fprintf(stderr, "boxwatchd: agent started id=%s target=%s interval=%ds pinned=%s rss=%lld KB\n",
            hs->id, target_url, interval_sec, has_pin ? "yes" : "ca", sn.daemon_rss_kb);

    int consecutive_errs = 0;
    while (!g_stop) {
        /* Sleep interval_sec in 200ms steps so SIGTERM exits promptly */
        for (int i = 0; i < interval_sec * 5 && !g_stop; i++) {
            struct timespec ts = { .tv_sec = 0, .tv_nsec = 200000000L };
            nanosleep(&ts, NULL);
        }
        if (g_stop) break;

        collect_snapshot(hs, &sampler, &sn);
        format_snapshot_json(hs, &sn, json, sizeof(json));

        char err[128] = {0};
        if (push_snapshot(ctx, &u, token, has_pin, pin, json, strlen(json), err, sizeof(err))) {
            if (consecutive_errs > 0) {
                fprintf(stderr, "boxwatchd: push recovered after %d errors\n", consecutive_errs);
                consecutive_errs = 0;
            }
        } else {
            consecutive_errs++;
            if (consecutive_errs <= 3 || consecutive_errs % 30 == 0) {
                fprintf(stderr, "boxwatchd: push error (%d): %s\n", consecutive_errs, err);
            }
        }
    }

    if (ctx) SSL_CTX_free(ctx);
    return 0;
}

/* ---------- Main & Argument Parsing ---------- */

static void usage(void) {
    fprintf(stderr,
            "Usage:\n"
            "  boxwatchd collector --listen 0.0.0.0:9876 --cert PEM --key PEM [--allow-client-sha256 HEX[,HEX...]] [--token-file PATH] [--id ID] [--label LABEL] [--interval 2]\n"
            "  boxwatchd agent     --target https://HOST:9876/v1/ingest [--client-cert PEM --client-key PEM] [--token-file PATH] [--cert-sha256 HEX] [--id ID] [--label LABEL] [--interval 2]\n"
            "  boxwatchd oneshot   [--id ID] [--label LABEL]\n");
}

int main(int argc, char **argv) {
    if (argc < 2) {
        usage();
        return 1;
    }

    const char *mode = argv[1];
    const char *id = NULL;
    const char *label = NULL;
    const char *listen_addr = "0.0.0.0:9876";
    const char *cert_path = NULL;
    const char *key_path = NULL;
    const char *client_cert = NULL;
    const char *client_key = NULL;
    const char *target_url = NULL;
    const char *token_file = NULL;
    const char *cert_sha256 = NULL;
    ClientPinList client_pins;
    memset(&client_pins, 0, sizeof(client_pins));
    bool no_tls = false;
    int interval_sec = 2;

    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--id") == 0 && i + 1 < argc) id = argv[++i];
        else if (strcmp(argv[i], "--label") == 0 && i + 1 < argc) label = argv[++i];
        else if (strcmp(argv[i], "--listen") == 0 && i + 1 < argc) listen_addr = argv[++i];
        else if (strcmp(argv[i], "--cert") == 0 && i + 1 < argc) cert_path = argv[++i];
        else if (strcmp(argv[i], "--key") == 0 && i + 1 < argc) key_path = argv[++i];
        else if (strcmp(argv[i], "--client-cert") == 0 && i + 1 < argc) client_cert = argv[++i];
        else if (strcmp(argv[i], "--client-key") == 0 && i + 1 < argc) client_key = argv[++i];
        else if (strcmp(argv[i], "--allow-client-sha256") == 0 && i + 1 < argc) {
            if (!add_client_pins(&client_pins, argv[++i])) {
                fprintf(stderr, "boxwatchd: invalid --allow-client-sha256\n");
                return 1;
            }
        }
        else if (strcmp(argv[i], "--target") == 0 && i + 1 < argc) target_url = argv[++i];
        else if (strcmp(argv[i], "--token-file") == 0 && i + 1 < argc) token_file = argv[++i];
        else if (strcmp(argv[i], "--cert-sha256") == 0 && i + 1 < argc) cert_sha256 = argv[++i];
        else if (strcmp(argv[i], "--interval") == 0 && i + 1 < argc) interval_sec = atoi(argv[++i]);
        else if (strcmp(argv[i], "--no-tls") == 0) no_tls = true;
        else {
            fprintf(stderr, "Unknown option: %s\n", argv[i]);
            usage();
            return 1;
        }
    }

    if (interval_sec < 1) interval_sec = 1;
    if (interval_sec > 60) interval_sec = 60;

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);

    HostStatic hs;
    host_static_init(&hs, id, label);

    if (strcmp(mode, "oneshot") == 0) {
        SamplerState st;
        memset(&st, 0, sizeof(st));
        Snapshot sn;
        collect_snapshot(&hs, &st, &sn);
        struct timespec ts = { .tv_sec = 0, .tv_nsec = 500000000L };
        nanosleep(&ts, NULL);
        collect_snapshot(&hs, &st, &sn);
        static char json[MAX_JSON_SNAPSHOT];
        format_snapshot_json(&hs, &sn, json, sizeof(json));
        puts(json);
        return 0;
    }

    char token[256] = {0};
    bool has_token = load_token(token_file, token, sizeof(token));

    if (strcmp(mode, "collector") == 0) {
        if (!has_token && client_pins.count == 0) {
            fprintf(stderr, "boxwatchd: collector requires --allow-client-sha256 or --token-file\n");
            return 1;
        }
        return run_collector(&hs, listen_addr, cert_path, key_path, no_tls,
                             has_token ? token : "", &client_pins, interval_sec);
    } else if (strcmp(mode, "agent") == 0) {
        if (!target_url) {
            fprintf(stderr, "boxwatchd: agent requires --target\n");
            return 1;
        }
        if (!has_token && (!client_cert || !client_key)) {
            fprintf(stderr, "boxwatchd: agent requires --client-cert/--client-key or --token-file\n");
            return 1;
        }
        return run_agent(&hs, target_url, has_token ? token : "",
                         cert_sha256, client_cert, client_key, interval_sec);
    } else {
        usage();
        return 1;
    }
}
