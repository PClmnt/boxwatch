# BoxWatch

Ultra-lightweight fleet telemetry daemon (**pure Rust**, statically linked `musl`, ~1.6 MB total RSS / ~200 KB heap) and native **macOS SwiftUI menu bar app** for monitoring Linux workstations and low-memory VPS boxes running AI coding agents.

## Architecture

```
┌───────────────────┐     mTLS 1.3 + Cert Pinning      ┌─────────────────────────┐
│  Linux Workstation│ ──── POST /v1/ingest (2s) ─────▶ │    Central Collector    │
│  boxwatchd agent  │                                  │   boxwatchd collector   │
│  (~1.6 MB RSS)    │                                  │   (~1.6 MB total RSS)   │
└───────────────────┘                                  └────────────▲────────────┘
                                                                    │
                                                       mTLS 1.3 + Cert Pinning
                                                         GET /v1/status (3s)
                                                                    │
                                                       ┌────────────┴────────────┐
                                                       │     macOS Menu Bar      │
                                                       │  BoxWatch.app (SwiftUI) │
                                                       └─────────────────────────┘
```

### Why it's ultra-lightweight
- **`daemon/`** compiles to a single **1.5 MB static Rust (`musl`) binary** with zero runtime (no Tokio, no OpenSSL, no glibc dependency) and zero subprocess forks (`ps`, `df`, `rocm-smi` are never spawned).
- Uses a single-threaded `poll()` + `rustls` (`ring`) event loop, reading `/proc/stat`, `/proc/meminfo`, `/proc/loadavg`, `/proc/net/dev`, `/proc/[pid]/*`, `/sys/class/hwmon`, `/sys/class/drm`, and `statvfs("/")` directly.
- Fixed-capacity host store & 60-sample ring buffers — **~1.6 MB total `VmRSS` (~200 KB `RssAnon`)**, bounded by `systemd` (`MemoryHigh=8M`, `MemoryMax=16M`, `CPUQuota=10%`).
- Built-in mutual TLS 1.2/1.3 via `rustls` with exact SHA-256 certificate pinning (plus optional constant-time Bearer token auth).

## Telemetry Collected
- **CPU**: utilization %, iowait %, load averages (1m / 5m / 15m), core count, CPU temperature (when available)
- **Memory & Swap**: used / available / total GiB + % + swap utilization
- **Storage**: `/` used / free / total GiB + %
- **GPU**: utilization %, VRAM used/total, temperature (automatically discovered via `/sys/class/drm`, e.g. Omarchy discrete AMD GPU)
- **Network**: live RX / TX throughput
- **AI Agents & Top Processes**: active coding agents (`antigravity`/`agy`, `claude`, `codex`, `t3`, `opencode`, `aider`, `goose`, `mcp`) and top CPU/RAM processes
- **60-sample History**: live CPU & RAM sparklines in the macOS popover

## Quick Commands

### Build static Linux daemon (`x86_64-unknown-linux-musl`)
```bash
make
./daemon/boxwatchd oneshot --id omarchy --label "Omarchy"
```
Deploy the resulting static `daemon/boxwatchd` binary directly to any `x86_64` Linux VPS — no Rust toolchain or OpenSSL libraries required on the server.

### Install collector on a Linux VPS
```bash
./scripts/install-collector.sh <COLLECTOR_PUBLIC_IP> <CLIENT_CERT_SHA256_CSV> 9876 vps "My VPS"
```

### Install agent on another Linux box
```bash
./scripts/install-agent.sh https://<COLLECTOR_PUBLIC_IP>:9876/v1/ingest <SERVER_CERT_SHA256> workstation "Workstation"
```

### Build macOS menu bar app
```bash
./macos/scripts/build-app.sh ~/Applications/BoxWatch.app
open ~/Applications/BoxWatch.app
```

## License

MIT — see [LICENSE](LICENSE).
