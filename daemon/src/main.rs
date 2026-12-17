mod metrics;
mod store;
mod tls;

use metrics::{HostStatic, Sampler, Snapshot};
use rustls_pki_types::ServerName;
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::os::fd::AsRawFd;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};
use store::HostStore;
use tls::{
    build_client_config, build_server_config, cert_sha256, constant_time_eq, parse_hex32,
};

const MAX_REQ_BYTES: usize = 32 * 1024;
const MAX_BODY_BYTES: usize = 24 * 1024;

static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn on_signal(_sig: libc::c_int) {
    STOP.store(true, Ordering::Relaxed);
}

fn install_signals() {
    unsafe {
        libc::signal(libc::SIGINT, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGTERM, on_signal as *const () as libc::sighandler_t);
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }
}

fn usage() {
    eprintln!(
        "Usage:\n  \
         boxwatchd collector --listen 0.0.0.0:9876 --cert PEM --key PEM [--allow-client-sha256 HEX[,HEX...]] [--token-file PATH] [--id ID] [--label LABEL] [--interval 2]\n  \
         boxwatchd agent     --target https://HOST:9876/v1/ingest --cert-sha256 HEX [--client-cert PEM --client-key PEM] [--token-file PATH] [--id ID] [--label LABEL] [--interval 2]\n  \
         boxwatchd oneshot   [--id ID] [--label LABEL]"
    );
}

fn load_token(token_file: Option<&str>) -> Option<String> {
    if let Some(p) = token_file {
        let t = fs::read_to_string(p).ok()?.trim().to_string();
        return (t.len() >= 16).then_some(t);
    }
    env::var("BOXWATCH_TOKEN")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| s.len() >= 16)
}

fn send_http(stream: &mut impl Write, code: u16, status: &str, body: &str) {
    let hdr = format!(
        "HTTP/1.1 {code} {status}\r\n\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         Connection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.write_all(hdr.as_bytes());
    let _ = stream.write_all(body.as_bytes());
    let _ = stream.flush();
}

fn read_http_request(stream: &mut impl Read) -> Result<(String, String, Option<String>, Vec<u8>), &'static str> {
    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 2048];
    let mut hdr_end: Option<usize> = None;
    let mut content_len: usize = 0;

    loop {
        let n = stream.read(&mut chunk).map_err(|_| "read error")?;
        if n == 0 {
            break;
        }
        if buf.len() + n > MAX_REQ_BYTES {
            return Err("payload too large");
        }
        buf.extend_from_slice(&chunk[..n]);

        if hdr_end.is_none() {
            if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                hdr_end = Some(pos);
                let hdr_str = std::str::from_utf8(&buf[..pos]).map_err(|_| "invalid utf8")?;
                for line in hdr_str.lines().skip(1) {
                    if let Some((k, v)) = line.split_once(':') {
                        if k.trim().eq_ignore_ascii_case("content-length") {
                            content_len = v.trim().parse::<usize>().map_err(|_| "bad content-length")?;
                            if content_len > MAX_BODY_BYTES {
                                return Err("payload too large");
                            }
                        }
                    }
                }
            }
        }

        if let Some(pos) = hdr_end {
            if buf.len() >= pos + 4 + content_len {
                break;
            }
        }
    }

    let pos = hdr_end.ok_or("incomplete headers")?;
    let hdr_str = std::str::from_utf8(&buf[..pos]).map_err(|_| "invalid utf8")?;
    let first = hdr_str.lines().next().ok_or("empty request")?;
    let mut parts = first.split_whitespace();
    let method = parts.next().ok_or("no method")?.to_string();
    let raw_path = parts.next().ok_or("no path")?;
    let path = raw_path.split('?').next().unwrap_or(raw_path).to_string();

    let mut bearer: Option<String> = None;
    for line in hdr_str.lines().skip(1) {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("authorization") {
                let val = v.trim();
                if val.len() > 7 && val[..7].eq_ignore_ascii_case("bearer ") {
                    bearer = Some(val[7..].trim().to_string());
                }
            }
        }
    }

    let body_start = pos + 4;
    let body_end = (body_start + content_len).min(buf.len());
    let body = buf[body_start..body_end].to_vec();
    Ok((method, path, bearer, body))
}

fn handle_tls_client(
    stream: TcpStream,
    tls_cfg: &Arc<rustls::ServerConfig>,
    token: Option<&str>,
    client_pins: &[[u8; 32]],
    store: &mut HostStore,
    page_size: i64,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

    let Ok(conn) = rustls::ServerConnection::new(tls_cfg.clone()) else {
        return;
    };
    let mut tls = rustls::StreamOwned::new(conn, stream);

    let (method, path, bearer, body) = match read_http_request(&mut tls) {
        Ok(r) => r,
        Err("payload too large") => {
            send_http(&mut tls, 413, "Payload Too Large", "{\"error\":\"payload too large\"}");
            return;
        }
        Err(_) => return,
    };

    if method == "GET" && path == "/health" {
        send_http(&mut tls, 200, "OK", "{\"ok\":true}");
        return;
    }

    // Authorize via mTLS client certificate SHA-256 pin OR constant-time Bearer token
    let mut authed = false;
    if !client_pins.is_empty() {
        if let Some(certs) = tls.conn.peer_certificates() {
            if let Some(leaf) = certs.first() {
                let digest = cert_sha256(leaf);
                if client_pins.iter().any(|p| constant_time_eq(&digest, p)) {
                    authed = true;
                }
            }
        }
    }
    if !authed {
        if let (Some(expected), Some(provided)) = (token, bearer.as_deref()) {
            authed = constant_time_eq(provided.as_bytes(), expected.as_bytes());
        }
    }

    if !authed {
        send_http(&mut tls, 401, "Unauthorized", "{\"error\":\"unauthorized\"}");
        return;
    }

    match (method.as_str(), path.as_str()) {
        ("GET", "/v1/status") => {
            let json = store.status_json(page_size);
            send_http(&mut tls, 200, "OK", &json);
        }
        ("POST", "/v1/ingest") => match serde_json::from_slice::<Snapshot>(&body) {
            Ok(sn) if !sn.id.is_empty() && sn.id.len() <= 64 => {
                store.update(sn);
                send_http(&mut tls, 200, "OK", "{\"ok\":true}");
            }
            _ => {
                send_http(&mut tls, 400, "Bad Request", "{\"error\":\"invalid snapshot\"}");
            }
        },
        _ => {
            send_http(&mut tls, 404, "Not Found", "{\"error\":\"not found\"}");
        }
    }
}

fn run_collector(
    hs: &HostStatic,
    listen: &str,
    cert: &PathBuf,
    key: &PathBuf,
    token: Option<String>,
    client_pins: Vec<[u8; 32]>,
    interval_sec: u64,
) -> i32 {
    let tls_cfg = match build_server_config(cert, key, !client_pins.is_empty()) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("boxwatchd: {e}");
            return 1;
        }
    };

    let listener = match TcpListener::bind(listen) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("boxwatchd: failed to bind {listen}: {e}");
            return 1;
        }
    };
    let _ = listener.set_nonblocking(true);

    let mut sampler = Sampler::new();
    let mut store = HostStore::new();
    let first = sampler.collect(hs);
    let rss = first.daemon_rss_kb;
    store.update(first);

    eprintln!(
        "boxwatchd: rust collector listening on {listen} (TLS/rustls), local_id={}, interval={}s, pins={}, rss={} KB",
        hs.id,
        interval_sec,
        client_pins.len(),
        rss
    );

    let interval = Duration::from_secs(interval_sec);
    let mut next_sample = Instant::now() + interval;

    while !STOP.load(Ordering::Relaxed) {
        let now = Instant::now();
        let timeout_ms = next_sample
            .saturating_duration_since(now)
            .as_millis()
            .min(interval_sec as u128 * 1000) as libc::c_int;

        let mut pfd = libc::pollfd {
            fd: listener.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        let pr = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        if pr > 0 && (pfd.revents & libc::POLLIN) != 0 {
            if let Ok((stream, _addr)) = listener.accept() {
                let _ = stream.set_nonblocking(false);
                handle_tls_client(
                    stream,
                    &tls_cfg,
                    token.as_deref(),
                    &client_pins,
                    &mut store,
                    hs.page_size,
                );
            }
        }

        if Instant::now() >= next_sample {
            let sn = sampler.collect(hs);
            store.update(sn);
            next_sample = Instant::now() + interval;
        }
    }
    0
}

struct ParsedUrl {
    host: String,
    port: u16,
    path: String,
}

fn parse_https_url(url: &str) -> Result<ParsedUrl, String> {
    let rest = url
        .strip_prefix("https://")
        .ok_or_else(|| "target URL must start with https://".to_string())?;
    let (hostport, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/v1/ingest"),
    };
    let (host, port) = match hostport.rsplit_once(':') {
        Some((h, p)) => (
            h.to_string(),
            p.parse::<u16>().map_err(|_| "invalid port".to_string())?,
        ),
        None => (hostport.to_string(), 443),
    };
    if host.is_empty() {
        return Err("empty host".to_string());
    }
    Ok(ParsedUrl {
        host,
        port,
        path: path.to_string(),
    })
}

fn push_snapshot(
    tls_cfg: &Arc<rustls::ClientConfig>,
    target: &ParsedUrl,
    token: Option<&str>,
    json: &str,
) -> Result<(), String> {
    let addr: SocketAddr = (target.host.as_str(), target.port)
        .to_socket_addrs()
        .map_err(|e| format!("resolve {}:{}: {e}", target.host, target.port))?
        .next()
        .ok_or_else(|| "no address resolved".to_string())?;

    let stream = TcpStream::connect_timeout(&addr, Duration::from_secs(3))
        .map_err(|e| format!("connect {addr}: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(3)));

    let server_name = ServerName::try_from(target.host.clone())
        .map_err(|_| format!("invalid server name {}", target.host))?;
    let conn = rustls::ClientConnection::new(tls_cfg.clone(), server_name)
        .map_err(|e| format!("TLS init: {e}"))?;
    let mut tls = rustls::StreamOwned::new(conn, stream);

    let auth_hdr = match token {
        Some(t) if !t.is_empty() => format!("Authorization: Bearer {t}\r\n"),
        _ => String::new(),
    };
    let req = format!(
        "POST {} HTTP/1.1\r\n\
         Host: {}:{}\r\n\
         {}\
         Content-Type: application/json\r\n\
         Content-Length: {}\r\n\
         Connection: close\r\n\r\n",
        target.path,
        target.host,
        target.port,
        auth_hdr,
        json.len()
    );
    tls.write_all(req.as_bytes())
        .and_then(|_| tls.write_all(json.as_bytes()))
        .and_then(|_| tls.flush())
        .map_err(|e| format!("write: {e}"))?;

    let mut resp = [0u8; 512];
    let n = tls.read(&mut resp).map_err(|e| format!("read: {e}"))?;
    let first_line = std::str::from_utf8(&resp[..n])
        .unwrap_or("")
        .lines()
        .next()
        .unwrap_or("");
    let code = first_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    if (200..300).contains(&code) {
        Ok(())
    } else {
        Err(format!("HTTP {code}"))
    }
}

fn run_agent(
    hs: &HostStatic,
    target_url: &str,
    server_pin_hex: &str,
    client_cert: Option<PathBuf>,
    client_key: Option<PathBuf>,
    token: Option<String>,
    interval_sec: u64,
) -> i32 {
    let target = match parse_https_url(target_url) {
        Ok(u) => u,
        Err(e) => {
            eprintln!("boxwatchd: {e}");
            return 1;
        }
    };
    let server_pin = match parse_hex32(server_pin_hex) {
        Ok(p) => p,
        Err(e) => {
            eprintln!("boxwatchd: invalid --cert-sha256: {e}");
            return 1;
        }
    };
    let tls_cfg = match build_client_config(server_pin, client_cert.as_deref(), client_key.as_deref()) {
        Ok(c) => c,
        Err(e) => {
            eprintln!("boxwatchd: {e}");
            return 1;
        }
    };

    let mut sampler = Sampler::new();
    let baseline = sampler.collect(hs);
    eprintln!(
        "boxwatchd: rust agent started id={} target={} interval={}s rss={} KB",
        hs.id, target_url, interval_sec, baseline.daemon_rss_kb
    );

    let mut errs = 0u32;
    while !STOP.load(Ordering::Relaxed) {
        for _ in 0..(interval_sec * 5) {
            if STOP.load(Ordering::Relaxed) {
                return 0;
            }
            thread::sleep(Duration::from_millis(200));
        }

        let sn = sampler.collect(hs);
        let Ok(json) = serde_json::to_string(&sn) else {
            continue;
        };
        match push_snapshot(&tls_cfg, &target, token.as_deref(), &json) {
            Ok(()) => {
                if errs > 0 {
                    eprintln!("boxwatchd: push recovered after {errs} errors");
                    errs = 0;
                }
            }
            Err(e) => {
                errs = errs.saturating_add(1);
                if errs <= 3 || errs % 30 == 0 {
                    eprintln!("boxwatchd: push error ({errs}): {e}");
                }
            }
        }
    }
    0
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.len() < 2 {
        usage();
        std::process::exit(1);
    }

    let mode = args[1].as_str();
    let mut id: Option<String> = None;
    let mut label: Option<String> = None;
    let mut listen = "0.0.0.0:9876".to_string();
    let mut cert: Option<PathBuf> = None;
    let mut key: Option<PathBuf> = None;
    let mut client_cert: Option<PathBuf> = None;
    let mut client_key: Option<PathBuf> = None;
    let mut target: Option<String> = None;
    let mut token_file: Option<String> = None;
    let mut cert_sha256: Option<String> = None;
    let mut client_pins: Vec<[u8; 32]> = Vec::new();
    let mut interval_sec: u64 = 2;

    let mut i = 2;
    while i < args.len() {
        let next = |idx: &mut usize| -> String {
            *idx += 1;
            args.get(*idx).cloned().unwrap_or_default()
        };
        match args[i].as_str() {
            "--id" => id = Some(next(&mut i)),
            "--label" => label = Some(next(&mut i)),
            "--listen" => listen = next(&mut i),
            "--cert" => cert = Some(PathBuf::from(next(&mut i))),
            "--key" => key = Some(PathBuf::from(next(&mut i))),
            "--client-cert" => client_cert = Some(PathBuf::from(next(&mut i))),
            "--client-key" => client_key = Some(PathBuf::from(next(&mut i))),
            "--target" => target = Some(next(&mut i)),
            "--token-file" => token_file = Some(next(&mut i)),
            "--cert-sha256" => cert_sha256 = Some(next(&mut i)),
            "--interval" => interval_sec = next(&mut i).parse().unwrap_or(2).clamp(1, 60),
            "--allow-client-sha256" => {
                let spec = next(&mut i);
                for part in spec.split(',') {
                    let part = part.trim();
                    if part.is_empty() {
                        continue;
                    }
                    match parse_hex32(part) {
                        Ok(pin) => client_pins.push(pin),
                        Err(e) => {
                            eprintln!("boxwatchd: invalid --allow-client-sha256: {e}");
                            std::process::exit(1);
                        }
                    }
                }
            }
            other => {
                eprintln!("Unknown option: {other}");
                usage();
                std::process::exit(1);
            }
        }
        i += 1;
    }

    install_signals();
    let hs = HostStatic::discover(id.as_deref(), label.as_deref());

    let code = match mode {
        "oneshot" => {
            let mut sampler = Sampler::new();
            let _ = sampler.collect(&hs);
            thread::sleep(Duration::from_millis(500));
            let sn = sampler.collect(&hs);
            println!("{}", serde_json::to_string(&sn).unwrap());
            0
        }
        "collector" => {
            let token = load_token(token_file.as_deref());
            let (Some(c), Some(k)) = (cert, key) else {
                eprintln!("boxwatchd: collector requires --cert and --key");
                std::process::exit(1);
            };
            if token.is_none() && client_pins.is_empty() {
                eprintln!("boxwatchd: collector requires --allow-client-sha256 or --token-file");
                std::process::exit(1);
            }
            run_collector(&hs, &listen, &c, &k, token, client_pins, interval_sec)
        }
        "agent" => {
            let token = load_token(token_file.as_deref());
            let Some(turl) = target else {
                eprintln!("boxwatchd: agent requires --target");
                std::process::exit(1);
            };
            let Some(pin) = cert_sha256 else {
                eprintln!("boxwatchd: agent requires --cert-sha256");
                std::process::exit(1);
            };
            if token.is_none() && (client_cert.is_none() || client_key.is_none()) {
                eprintln!("boxwatchd: agent requires --client-cert/--client-key or --token-file");
                std::process::exit(1);
            }
            run_agent(&hs, &turl, &pin, client_cert, client_key, token, interval_sec)
        }
        _ => {
            usage();
            1
        }
    };
    std::process::exit(code);
}
