use crate::metrics::{get_self_rss_kb, now_unix_secs, Snapshot};
use serde::Serialize;
use std::collections::VecDeque;

const MAX_HOSTS: usize = 64;
const HISTORY_LEN: usize = 60;

#[derive(Debug, Clone)]
struct HostSlot {
    id: String,
    received_at: i64,
    metrics: Snapshot,
    history: VecDeque<(i64, f64, f64)>,
}

pub struct HostStore {
    hosts: Vec<HostSlot>,
}

#[derive(Serialize)]
struct HostEnvelope<'a> {
    received_at: i64,
    metrics: &'a Snapshot,
    history: Vec<[f64; 3]>,
}

#[derive(Serialize)]
struct StatusResponse<'a> {
    server_ts: i64,
    collector_rss_kb: i64,
    hosts: Vec<HostEnvelope<'a>>,
}

impl HostStore {
    pub fn new() -> Self {
        Self {
            hosts: Vec::with_capacity(MAX_HOSTS),
        }
    }

    pub fn update(&mut self, snapshot: Snapshot) {
        let now = now_unix_secs();
        let point = (now, snapshot.cpu_pct, snapshot.mem_pct);

        if let Some(slot) = self.hosts.iter_mut().find(|h| h.id == snapshot.id) {
            slot.received_at = now;
            slot.metrics = snapshot;
            if slot.history.len() >= HISTORY_LEN {
                slot.history.pop_front();
            }
            slot.history.push_back(point);
            return;
        }

        if self.hosts.len() >= MAX_HOSTS {
            return;
        }
        let mut history = VecDeque::with_capacity(HISTORY_LEN);
        history.push_back(point);
        self.hosts.push(HostSlot {
            id: snapshot.id.clone(),
            received_at: now,
            metrics: snapshot,
            history,
        });
    }

    pub fn status_json(&self, page_size: i64) -> String {
        let resp = StatusResponse {
            server_ts: now_unix_secs(),
            collector_rss_kb: get_self_rss_kb(page_size),
            hosts: self
                .hosts
                .iter()
                .map(|h| HostEnvelope {
                    received_at: h.received_at,
                    metrics: &h.metrics,
                    history: h
                        .history
                        .iter()
                        .map(|&(ts, cpu, mem)| [ts as f64, cpu, mem])
                        .collect(),
                })
                .collect(),
        };
        serde_json::to_string(&resp).unwrap_or_else(|_| "{\"hosts\":[]}".to_string())
    }
}
