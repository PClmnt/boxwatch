use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

const MAX_AGENTS_REPORT: usize = 8;
const MAX_PROCS_REPORT: usize = 6;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GpuMetrics {
    pub pct: f64,
    pub vram_used_mb: f64,
    pub vram_total_mb: f64,
    pub temp_c: Option<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentProc {
    pub pid: i32,
    pub kind: String,
    pub name: String,
    pub cpu_pct: f64,
    pub mem_mb: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TopProc {
    pub pid: i32,
    pub name: String,
    pub cpu_pct: f64,
    pub mem_mb: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Snapshot {
    pub id: String,
    pub label: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub cpu_model: String,
    pub cpu_cores: usize,
    pub ts: i64,
    pub uptime_sec: f64,
    pub cpu_pct: f64,
    pub cpu_iowait_pct: f64,
    pub load: [f64; 3],
    pub cpu_temp_c: Option<f64>,
    pub mem_total_kb: i64,
    pub mem_used_kb: i64,
    pub mem_avail_kb: i64,
    pub mem_pct: f64,
    pub swap_total_kb: i64,
    pub swap_used_kb: i64,
    pub swap_pct: f64,
    pub disk_total_gb: f64,
    pub disk_used_gb: f64,
    pub disk_avail_gb: f64,
    pub disk_pct: f64,
    pub net_rx_kbps: f64,
    pub net_tx_kbps: f64,
    pub gpu: Option<GpuMetrics>,
    pub daemon_rss_kb: i64,
    pub agent_count: usize,
    pub agents: Vec<AgentProc>,
    pub top_procs: Vec<TopProc>,
}

pub struct HostStatic {
    pub id: String,
    pub label: String,
    pub hostname: String,
    pub os: String,
    pub arch: String,
    pub cpu_model: String,
    pub cpu_cores: usize,
    pub page_size: i64,
    pub clk_tck: f64,
    pub cpu_temp_path: Option<PathBuf>,
    pub gpu_paths: Option<GpuPaths>,
}

pub struct GpuPaths {
    pub busy: PathBuf,
    pub vram_used: PathBuf,
    pub vram_total: PathBuf,
    pub temp: Option<PathBuf>,
}

pub struct Sampler {
    prev_cpu: Option<(u64, u64, u64)>, // (total, idle_all, iowait)
    prev_net: Option<(u64, u64, Instant)>,
    prev_proc_ts: Option<Instant>,
    prev_procs: HashMap<i32, u64>,
}

impl HostStatic {
    pub fn discover(id: Option<&str>, label: Option<&str>) -> Self {
        let hostname = read_hostname();
        let id_str = id
            .filter(|s| !s.is_empty())
            .unwrap_or(&hostname)
            .to_string();
        let label_str = label
            .filter(|s| !s.is_empty())
            .unwrap_or(&id_str)
            .to_string();
        let os = detect_os_name();
        let arch = detect_arch();
        let cpu_model = detect_cpu_model();
        let cpu_cores = unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) }.max(1) as usize;
        let page_size = unsafe { libc::sysconf(libc::_SC_PAGESIZE) }.max(4096) as i64;
        let clk_tck = unsafe { libc::sysconf(libc::_SC_CLK_TCK) }.max(100) as f64;
        let cpu_temp_path = detect_cpu_temp_path();
        let gpu_paths = detect_gpu_paths();

        Self {
            id: id_str,
            label: label_str,
            hostname,
            os,
            arch,
            cpu_model,
            cpu_cores,
            page_size,
            clk_tck,
            cpu_temp_path,
            gpu_paths,
        }
    }
}

impl Sampler {
    pub fn new() -> Self {
        Self {
            prev_cpu: None,
            prev_net: None,
            prev_proc_ts: None,
            prev_procs: HashMap::with_capacity(512),
        }
    }

    pub fn collect(&mut self, hs: &HostStatic) -> Snapshot {
        let ts = now_unix_secs();
        let now_mono = Instant::now();

        let (cpu_pct, cpu_iowait_pct) = self.sample_cpu();
        let load = sample_loadavg();
        let uptime_sec = sample_uptime();
        let (mem_total_kb, mem_used_kb, mem_avail_kb, mem_pct, swap_total_kb, swap_used_kb, swap_pct) =
            sample_meminfo();
        let (disk_total_gb, disk_used_gb, disk_avail_gb, disk_pct) = sample_disk_root();
        let (net_rx_kbps, net_tx_kbps) = self.sample_net(now_mono);
        let cpu_temp_c = hs
            .cpu_temp_path
            .as_deref()
            .and_then(read_millidegrees);
        let gpu = hs.gpu_paths.as_ref().map(sample_gpu);
        let (agent_count, agents, top_procs) = self.sample_procs(hs, now_mono);
        let daemon_rss_kb = get_self_rss_kb(hs.page_size);

        Snapshot {
            id: hs.id.clone(),
            label: hs.label.clone(),
            hostname: hs.hostname.clone(),
            os: hs.os.clone(),
            arch: hs.arch.clone(),
            cpu_model: hs.cpu_model.clone(),
            cpu_cores: hs.cpu_cores,
            ts,
            uptime_sec: uptime_sec.round(),
            cpu_pct: round1(cpu_pct),
            cpu_iowait_pct: round1(cpu_iowait_pct),
            load: [round2(load[0]), round2(load[1]), round2(load[2])],
            cpu_temp_c: cpu_temp_c.map(round1),
            mem_total_kb,
            mem_used_kb,
            mem_avail_kb,
            mem_pct: round1(mem_pct),
            swap_total_kb,
            swap_used_kb,
            swap_pct: round1(swap_pct),
            disk_total_gb: round1(disk_total_gb),
            disk_used_gb: round1(disk_used_gb),
            disk_avail_gb: round1(disk_avail_gb),
            disk_pct: round1(disk_pct),
            net_rx_kbps: round1(net_rx_kbps),
            net_tx_kbps: round1(net_tx_kbps),
            gpu,
            daemon_rss_kb,
            agent_count,
            agents,
            top_procs,
        }
    }

    fn sample_cpu(&mut self) -> (f64, f64) {
        let Ok(content) = fs::read_to_string("/proc/stat") else {
            return (0.0, 0.0);
        };
        let Some(first) = content.lines().next() else {
            return (0.0, 0.0);
        };
        let nums: Vec<u64> = first
            .split_whitespace()
            .skip(1)
            .filter_map(|t| t.parse::<u64>().ok())
            .collect();
        if nums.len() < 4 {
            return (0.0, 0.0);
        }
        let idle = nums[3];
        let iowait = nums.get(4).copied().unwrap_or(0);
        let total: u64 = nums.iter().take(8).sum();
        let idle_all = idle.saturating_add(iowait);

        let result = if let Some((pt, pidle, pio)) = self.prev_cpu {
            if total > pt {
                let dt = (total - pt) as f64;
                let did = idle_all.saturating_sub(pidle) as f64;
                let dio = iowait.saturating_sub(pio) as f64;
                let cpu = (100.0 * (dt - did) / dt).clamp(0.0, 100.0);
                let io = (100.0 * dio / dt).clamp(0.0, 100.0);
                (cpu, io)
            } else {
                (0.0, 0.0)
            }
        } else {
            (0.0, 0.0)
        };
        self.prev_cpu = Some((total, idle_all, iowait));
        result
    }

    fn sample_net(&mut self, now: Instant) -> (f64, f64) {
        let Ok(content) = fs::read_to_string("/proc/net/dev") else {
            return (0.0, 0.0);
        };
        let mut rx_sum = 0u64;
        let mut tx_sum = 0u64;
        for line in content.lines().skip(2) {
            let Some((iface, rest)) = line.split_once(':') else {
                continue;
            };
            if iface.trim() == "lo" {
                continue;
            }
            let cols: Vec<u64> = rest
                .split_whitespace()
                .filter_map(|t| t.parse::<u64>().ok())
                .collect();
            if cols.len() >= 9 {
                rx_sum = rx_sum.saturating_add(cols[0]);
                tx_sum = tx_sum.saturating_add(cols[8]);
            }
        }
        let result = if let Some((prx, ptx, pts)) = self.prev_net {
            let dt = now.duration_since(pts).as_secs_f64();
            if dt > 0.05 {
                let rx = (rx_sum.saturating_sub(prx) as f64 / 1024.0) / dt;
                let tx = (tx_sum.saturating_sub(ptx) as f64 / 1024.0) / dt;
                (rx, tx)
            } else {
                (0.0, 0.0)
            }
        } else {
            (0.0, 0.0)
        };
        self.prev_net = Some((rx_sum, tx_sum, now));
        result
    }

    fn sample_procs(
        &mut self,
        hs: &HostStatic,
        now: Instant,
    ) -> (usize, Vec<AgentProc>, Vec<TopProc>) {
        let dt = self
            .prev_proc_ts
            .map(|t| now.duration_since(t).as_secs_f64())
            .unwrap_or(0.0);
        self.prev_proc_ts = Some(now);

        let self_pid = unsafe { libc::getpid() };
        let mut next_procs = HashMap::with_capacity(self.prev_procs.len().max(256));
        let mut agent_count = 0usize;
        let mut agents: Vec<AgentProc> = Vec::with_capacity(16);
        let mut top_procs: Vec<TopProc> = Vec::with_capacity(32);

        let Ok(entries) = fs::read_dir("/proc") else {
            return (0, agents, top_procs);
        };

        for entry in entries.flatten() {
            let name = entry.file_name();
            let Some(name_str) = name.to_str() else { continue };
            let Ok(pid) = name_str.parse::<i32>() else { continue };
            if pid <= 0 || pid == self_pid {
                continue;
            }

            let stat_path = format!("/proc/{pid}/stat");
            let Ok(stat) = fs::read_to_string(&stat_path) else {
                continue;
            };
            let Some(lp) = stat.find('(') else { continue };
            let Some(rp) = stat.rfind(')') else { continue };
            if rp <= lp {
                continue;
            }
            let comm = &stat[lp + 1..rp];
            let after = stat.get(rp + 2..).unwrap_or("");
            let mut fields = after.split_whitespace();
            // Field 3 is index 0 in `fields`: 14=utime (idx 11), 15=stime (idx 12), 24=rss (idx 21)
            let utime = fields.nth(11).and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
            let stime = fields.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
            let rss_pages = fields.nth(8).and_then(|v| v.parse::<i64>().ok()).unwrap_or(0);
            if rss_pages <= 0 {
                continue;
            }

            let total_ticks = utime.saturating_add(stime);
            next_procs.insert(pid, total_ticks);

            let cpu_pct = if dt > 0.05 {
                if let Some(&prev) = self.prev_procs.get(&pid) {
                    let dticks = total_ticks.saturating_sub(prev) as f64;
                    (100.0 * (dticks / hs.clk_tck) / dt).min(100.0 * hs.cpu_cores as f64)
                } else {
                    0.0
                }
            } else {
                0.0
            };
            let mem_mb = (rss_pages as f64 * hs.page_size as f64) / (1024.0 * 1024.0);

            let interesting_comm = matches!(
                comm,
                "agy" | "claude" | "codex" | "t3" | "t3code" | "opencode" | "aider" | "goose" | "hermes"
            );
            let cmdline = if mem_mb >= 4.0 || cpu_pct >= 0.5 || interesting_comm {
                read_cmdline(pid)
            } else {
                String::new()
            };

            if let Some((kind, is_primary)) = classify_agent(comm, &cmdline) {
                if is_primary {
                    agent_count += 1;
                }
                agents.push(AgentProc {
                    pid,
                    kind: kind.to_string(),
                    name: friendly_proc_name(comm, &cmdline),
                    cpu_pct: round1(cpu_pct),
                    mem_mb: mem_mb.round(),
                });
            }

            if cpu_pct >= 0.1 || mem_mb >= 32.0 {
                top_procs.push(TopProc {
                    pid,
                    name: friendly_proc_name(comm, &cmdline),
                    cpu_pct: round1(cpu_pct),
                    mem_mb: mem_mb.round(),
                });
            }
        }

        self.prev_procs = next_procs;

        agents.sort_by(|a, b| {
            let sa = a.cpu_pct * 4.0 + a.mem_mb * 0.05;
            let sb = b.cpu_pct * 4.0 + b.mem_mb * 0.05;
            sb.total_cmp(&sa).then_with(|| b.mem_mb.total_cmp(&a.mem_mb))
        });
        agents.truncate(MAX_AGENTS_REPORT);

        top_procs.sort_by(|a, b| {
            let sa = a.cpu_pct * 4.0 + a.mem_mb * 0.05;
            let sb = b.cpu_pct * 4.0 + b.mem_mb * 0.05;
            sb.total_cmp(&sa).then_with(|| b.mem_mb.total_cmp(&a.mem_mb))
        });
        top_procs.truncate(MAX_PROCS_REPORT);

        (agent_count, agents, top_procs)
    }
}

pub fn now_unix_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn get_self_rss_kb(page_size: i64) -> i64 {
    let Ok(s) = fs::read_to_string("/proc/self/statm") else {
        return 0;
    };
    let rss_pages = s
        .split_whitespace()
        .nth(1)
        .and_then(|v| v.parse::<i64>().ok())
        .unwrap_or(0);
    (rss_pages * page_size) / 1024
}

fn read_hostname() -> String {
    let mut buf = [0u8; 128];
    let rc = unsafe { libc::gethostname(buf.as_mut_ptr() as *mut libc::c_char, buf.len() - 1) };
    if rc == 0 {
        let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
        if let Ok(s) = std::str::from_utf8(&buf[..len]) {
            if !s.is_empty() {
                return s.to_string();
            }
        }
    }
    "linux".to_string()
}

fn detect_arch() -> String {
    let mut u: libc::utsname = unsafe { std::mem::zeroed() };
    if unsafe { libc::uname(&mut u) } == 0 {
        let bytes: Vec<u8> = u
            .machine
            .iter()
            .take_while(|&&c| c != 0)
            .map(|&c| c as u8)
            .collect();
        if let Ok(s) = String::from_utf8(bytes) {
            return s;
        }
    }
    std::env::consts::ARCH.to_string()
}

fn detect_os_name() -> String {
    if let Ok(content) = fs::read_to_string("/etc/os-release") {
        for line in content.lines() {
            if let Some(v) = line.strip_prefix("PRETTY_NAME=") {
                return v.trim().trim_matches('"').to_string();
            }
        }
    }
    "Linux".to_string()
}

fn detect_cpu_model() -> String {
    if let Ok(content) = fs::read_to_string("/proc/cpuinfo") {
        for line in content.lines() {
            if line.starts_with("model name") {
                if let Some((_, v)) = line.split_once(':') {
                    return v.trim().to_string();
                }
            }
        }
    }
    "Unknown CPU".to_string()
}

fn detect_cpu_temp_path() -> Option<PathBuf> {
    let entries = fs::read_dir("/sys/class/hwmon").ok()?;
    for entry in entries.flatten() {
        let dir = entry.path();
        let Ok(name) = fs::read_to_string(dir.join("name")) else {
            continue;
        };
        if matches!(
            name.trim(),
            "k10temp" | "coretemp" | "zenpower" | "cpu_thermal"
        ) {
            let t = dir.join("temp1_input");
            if t.exists() {
                return Some(t);
            }
        }
    }
    None
}

fn detect_gpu_paths() -> Option<GpuPaths> {
    let entries = fs::read_dir("/sys/class/drm").ok()?;
    let mut best: Option<(u64, PathBuf)> = None;
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(ns) = name.to_str() else { continue };
        if !ns.starts_with("card") || ns.contains('-') {
            continue;
        }
        let dev = entry.path().join("device");
        let vtot_p = dev.join("mem_info_vram_total");
        let vused_p = dev.join("mem_info_vram_used");
        let busy_p = dev.join("gpu_busy_percent");
        if let Some(vtot) = read_u64_file(&vtot_p) {
            if vtot > 0 && vused_p.exists() && busy_p.exists() {
                if best.as_ref().map(|(b, _)| vtot > *b).unwrap_or(true) {
                    best = Some((vtot, dev));
                }
            }
        }
    }
    let (_, dev) = best?;
    let mut temp = None;
    if let Ok(hws) = fs::read_dir(dev.join("hwmon")) {
        for hw in hws.flatten() {
            let tp = hw.path().join("temp1_input");
            if tp.exists() {
                temp = Some(tp);
                break;
            }
        }
    }
    Some(GpuPaths {
        busy: dev.join("gpu_busy_percent"),
        vram_used: dev.join("mem_info_vram_used"),
        vram_total: dev.join("mem_info_vram_total"),
        temp,
    })
}

fn sample_gpu(paths: &GpuPaths) -> GpuMetrics {
    let pct = read_u64_file(&paths.busy).unwrap_or(0) as f64;
    let vram_used_mb = (read_u64_file(&paths.vram_used).unwrap_or(0) as f64 / (1024.0 * 1024.0)).round();
    let vram_total_mb = (read_u64_file(&paths.vram_total).unwrap_or(0) as f64 / (1024.0 * 1024.0)).round();
    let temp_c = paths.temp.as_deref().and_then(read_millidegrees).map(round1);
    GpuMetrics {
        pct,
        vram_used_mb,
        vram_total_mb,
        temp_c,
    }
}

fn sample_loadavg() -> [f64; 3] {
    let Ok(s) = fs::read_to_string("/proc/loadavg") else {
        return [0.0; 3];
    };
    let mut it = s.split_whitespace().filter_map(|t| t.parse::<f64>().ok());
    [
        it.next().unwrap_or(0.0),
        it.next().unwrap_or(0.0),
        it.next().unwrap_or(0.0),
    ]
}

fn sample_uptime() -> f64 {
    fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|s| s.split_whitespace().next()?.parse::<f64>().ok())
        .unwrap_or(0.0)
}

fn sample_meminfo() -> (i64, i64, i64, f64, i64, i64, f64) {
    let Ok(s) = fs::read_to_string("/proc/meminfo") else {
        return (0, 0, 0, 0.0, 0, 0, 0.0);
    };
    let mut mem_total = 0i64;
    let mut mem_avail = 0i64;
    let mut swap_total = 0i64;
    let mut swap_free = 0i64;
    for line in s.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            mem_total = first_i64(rest);
        } else if let Some(rest) = line.strip_prefix("MemAvailable:") {
            mem_avail = first_i64(rest);
        } else if let Some(rest) = line.strip_prefix("SwapTotal:") {
            swap_total = first_i64(rest);
        } else if let Some(rest) = line.strip_prefix("SwapFree:") {
            swap_free = first_i64(rest);
        }
    }
    let mem_used = (mem_total - mem_avail).max(0);
    let mem_pct = if mem_total > 0 {
        100.0 * mem_used as f64 / mem_total as f64
    } else {
        0.0
    };
    let swap_used = (swap_total - swap_free).max(0);
    let swap_pct = if swap_total > 0 {
        100.0 * swap_used as f64 / swap_total as f64
    } else {
        0.0
    };
    (mem_total, mem_used, mem_avail, mem_pct, swap_total, swap_used, swap_pct)
}

fn sample_disk_root() -> (f64, f64, f64, f64) {
    let path = CString::new("/").unwrap();
    let mut vfs: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(path.as_ptr(), &mut vfs) } != 0 || vfs.f_blocks == 0 {
        return (0.0, 0.0, 0.0, 0.0);
    }
    let fr = vfs.f_frsize as f64;
    let gb = 1024.0 * 1024.0 * 1024.0;
    let total = (vfs.f_blocks as f64 * fr) / gb;
    let avail = (vfs.f_bavail as f64 * fr) / gb;
    let used = (vfs.f_blocks.saturating_sub(vfs.f_bfree) as f64 * fr) / gb;
    let pct = if used + avail > 0.0 {
        100.0 * used / (used + avail)
    } else {
        0.0
    };
    (total, used, avail, pct)
}

fn read_cmdline(pid: i32) -> String {
    let Ok(bytes) = fs::read(format!("/proc/{pid}/cmdline")) else {
        return String::new();
    };
    let take = bytes.len().min(512);
    let mut out = String::with_capacity(take);
    for &b in &bytes[..take] {
        if b == 0 {
            out.push(' ');
        } else if b.is_ascii() {
            out.push(b as char);
        }
    }
    out.trim().to_string()
}

fn classify_agent(comm: &str, cmdline: &str) -> Option<(&'static str, bool)> {
    if matches!(
        comm,
        "bash" | "sh" | "zsh" | "fish" | "tmux: server" | "tmux: client"
    ) || cmdline.contains("--type=renderer")
        || cmdline.contains("--type=gpu-process")
        || cmdline.contains("--type=utility")
        || cmdline.contains("--type=zygote")
        || cmdline.contains("--type=crashpad")
        || cmdline.contains("__peer-name-lookup")
        || cmdline.contains("NodeChildProcessProxy")
    {
        return None;
    }

    if comm == "agy" || cmdline.contains("/agy ") || cmdline.contains("antigravity-acp") {
        return Some(("antigravity", true));
    }
    if comm == "claude"
        || cmdline.contains("/claude ")
        || cmdline.contains("@anthropic-ai/claude-code")
        || cmdline.contains("/.claude/")
    {
        return Some(("claude", true));
    }
    if comm == "codex" || cmdline.contains("/codex ") || cmdline.contains("@openai/codex") {
        return Some(("codex", true));
    }
    if comm == "opencode" || cmdline.contains("/opencode") {
        return Some(("opencode", true));
    }
    if comm == "aider" || cmdline.contains("/aider ") {
        return Some(("aider", true));
    }
    if comm == "goose" || cmdline.contains("/goose ") {
        return Some(("goose", true));
    }
    if comm == "hermes" || cmdline.contains("/hermes ") {
        return Some(("hermes", true));
    }
    if comm == "gemini" || cmdline.contains("@google/gemini-cli") {
        return Some(("gemini", true));
    }
    if cmdline.contains("mcp-remote") || cmdline.contains("mcp-server") {
        return Some(("mcp", false));
    }
    if (comm == "t3" || comm == "t3code" || cmdline.contains("T3-Code") || cmdline.contains("/t3code"))
        && (cmdline.contains("apps/server")
            || cmdline.contains("apps/desktop")
            || cmdline.contains("T3-Code.AppImage"))
    {
        return Some(("t3", false));
    }
    None
}

fn friendly_proc_name(comm: &str, cmdline: &str) -> String {
    if comm == "t3" {
        return "t3-server".to_string();
    }
    if matches!(comm, "MainThread" | "node") || comm.starts_with("python") {
        let mut parts = cmdline.split_whitespace();
        let _exe = parts.next();
        for tok in parts {
            if tok.starts_with('-') {
                continue;
            }
            let base = tok.rsplit('/').next().unwrap_or(tok);
            if !base.is_empty() {
                let prefix = if comm == "MainThread" { "node" } else { comm };
                let s = format!("{prefix}:{base}");
                return s.chars().take(60).collect();
            }
        }
    }
    comm.chars().take(60).collect()
}

fn read_u64_file(path: &Path) -> Option<u64> {
    fs::read_to_string(path).ok()?.trim().parse::<u64>().ok()
}

fn read_millidegrees(path: &Path) -> Option<f64> {
    let mc = fs::read_to_string(path).ok()?.trim().parse::<i64>().ok()?;
    if mc > 0 && mc < 150_000 {
        Some(mc as f64 / 1000.0)
    } else {
        None
    }
}

fn first_i64(s: &str) -> i64 {
    s.split_whitespace()
        .next()
        .and_then(|t| t.parse::<i64>().ok())
        .unwrap_or(0)
}

fn round1(v: f64) -> f64 {
    (v * 10.0).round() / 10.0
}

fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}
