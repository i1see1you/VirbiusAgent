//! MVP agent kill switch (block new tool calls for a tenant+app_id).
//!
//! Control publishes a full state hash plus a short-lived `reconciled_at`
//! heartbeat. The proxy polls both every 2s, keeps the last good snapshot on a
//! transient Redis failure, and fails closed on a cold start that never saw a
//! fresh heartbeat.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::time::Duration;

use serde::Deserialize;
use serde_json::Value;
use tracing::{info, warn};

pub const STATES_KEY: &str = "virbius:agent-kill:states";
pub const META_KEY: &str = "virbius:agent-kill:meta";
const POLL_INTERVAL: Duration = Duration::from_secs(2);
const META_MAX_AGE_SECS: i64 = 60;

#[derive(Debug, Clone, Deserialize)]
pub struct KillState {
    #[serde(default)]
    pub tenant_id: String,
    #[serde(default)]
    pub app_id: String,
    #[serde(default)]
    pub status: String,
    #[serde(default)]
    pub version: i64,
    #[serde(default)]
    pub stop_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KillDecision {
    pub blocked: bool,
    pub unavailable: bool,
    pub stop_id: Option<String>,
    pub reason: String,
}

impl KillDecision {
    pub fn allow() -> Self {
        Self {
            blocked: false,
            unavailable: false,
            stop_id: None,
            reason: String::new(),
        }
    }

    pub fn blocked(stop_id: Option<String>, reason: &str) -> Self {
        Self {
            blocked: true,
            unavailable: reason == "kill_switch_state_unavailable",
            stop_id,
            reason: reason.to_string(),
        }
    }
}

/// Shared process-local kill-switch snapshot.
pub struct KillSwitchRegistry {
    enabled: bool,
    initialised: AtomicBool,
    states: RwLock<HashMap<(String, String), KillState>>,
    last_sync: RwLock<Option<std::time::Instant>>,
    last_error: RwLock<Option<String>>,
}

impl KillSwitchRegistry {
    pub fn new(enabled: bool) -> Self {
        Self {
            enabled,
            initialised: AtomicBool::new(false),
            states: RwLock::new(HashMap::new()),
            last_sync: RwLock::new(None),
            last_error: RwLock::new(None),
        }
    }

    pub fn disabled() -> Self {
        Self::new(false)
    }

    pub fn enabled(&self) -> bool {
        self.enabled
    }

    pub fn initialised(&self) -> bool {
        self.initialised.load(Ordering::Acquire)
    }

    /// Replace the local snapshot wholesale (reader-safe).
    pub fn apply_snapshot(&self, states: Vec<KillState>) {
        let mut map = HashMap::with_capacity(states.len());
        for state in states {
            if state.tenant_id.is_empty() || state.app_id.is_empty() {
                continue;
            }
            map.insert((state.tenant_id.clone(), state.app_id.clone()), state);
        }
        if let Ok(mut guard) = self.states.write() {
            *guard = map;
        }
        self.initialised.store(true, Ordering::Release);
        if let Ok(mut sync) = self.last_sync.write() {
            *sync = Some(std::time::Instant::now());
        }
        if let Ok(mut err) = self.last_error.write() {
            *err = None;
        }
    }

    /// Decide whether a new call for the verified tenant+app must be blocked.
    pub fn check(&self, tenant_id: &str, app_id: &str) -> KillDecision {
        if !self.enabled {
            return KillDecision::allow();
        }
        if !self.initialised.load(Ordering::Acquire) {
            return KillDecision::blocked(None, "kill_switch_state_unavailable");
        }
        let guard = match self.states.read() {
            Ok(g) => g,
            Err(e) => e.into_inner(),
        };
        if let Some(state) = guard.get(&(tenant_id.to_string(), app_id.to_string())) {
            if state.status == "active" {
                return KillDecision::blocked(
                    if state.stop_id.is_empty() {
                        None
                    } else {
                        Some(state.stop_id.clone())
                    },
                    "agent_killed",
                );
            }
        }
        KillDecision::allow()
    }

    pub fn status_json(&self) -> Value {
        let active = self
            .states
            .read()
            .map(|m| m.values().filter(|s| s.status == "active").count())
            .unwrap_or(0);
        let last_sync = self
            .last_sync
            .read()
            .ok()
            .and_then(|g| *g)
            .map(|t| t.elapsed().as_secs());
        let last_error = self.last_error.read().ok().and_then(|g| g.clone());
        serde_json::json!({
            "enabled": self.enabled,
            "initialised": self.initialised.load(Ordering::Acquire),
            "active_states": active,
            "last_sync_ago_secs": last_sync,
            "last_error": last_error,
        })
    }

    fn set_error(&self, message: String) {
        let changed = self
            .last_error
            .write()
            .map(|mut g| {
                if g.as_deref() == Some(message.as_str()) {
                    false
                } else {
                    *g = Some(message.clone());
                    true
                }
            })
            .unwrap_or(false);
        if changed {
            if self.initialised.load(Ordering::Acquire) {
                warn!("agent kill switch refresh failed (keeping last snapshot): {message}");
            } else {
                warn!("agent kill switch not initialised (fail-closed): {message}");
            }
        }
    }
}

impl Default for KillSwitchRegistry {
    fn default() -> Self {
        Self::disabled()
    }
}

/// Spawn the background snapshot poller. Empty Redis URL disables the switch.
pub fn spawn_poller(redis_url: String, registry: Arc<KillSwitchRegistry>) {
    if !registry.enabled() || redis_url.trim().is_empty() {
        info!("agent kill switch poller disabled");
        return;
    }
    let url = if redis_url.starts_with("redis://") || redis_url.starts_with("rediss://") {
        redis_url
    } else {
        format!("redis://{redis_url}")
    };
    tokio::spawn(async move {
        let client = match redis::Client::open(url.as_str()) {
            Ok(c) => c,
            Err(e) => {
                registry.set_error(format!("redis client open failed: {e}"));
                return;
            }
        };
        let mut conn: Option<redis::aio::MultiplexedConnection> = None;
        loop {
            if conn.is_none() {
                match client.get_multiplexed_async_connection().await {
                    Ok(c) => conn = Some(c),
                    Err(e) => {
                        registry.set_error(format!("redis connect failed: {e}"));
                        tokio::time::sleep(POLL_INTERVAL).await;
                        continue;
                    }
                }
            }
            let result = refresh_once(conn.as_mut().expect("connection"), &registry).await;
            if let Err(e) = result {
                registry.set_error(e);
                conn = None;
            }
            tokio::time::sleep(POLL_INTERVAL).await;
        }
    });
}

async fn refresh_once(
    conn: &mut redis::aio::MultiplexedConnection,
    registry: &KillSwitchRegistry,
) -> Result<(), String> {
    use redis::AsyncCommands;

    let meta: Option<String> = conn
        .get(META_KEY)
        .await
        .map_err(|e| format!("redis get meta failed: {e}"))?;
    let Some(meta) = meta else {
        return Err("kill-switch meta missing".to_string());
    };
    if !fresh_meta(&meta) {
        return Err("kill-switch meta stale or malformed".to_string());
    }
    let raw: HashMap<String, String> = conn
        .hgetall(STATES_KEY)
        .await
        .map_err(|e| format!("redis hgetall states failed: {e}"))?;
    let mut states = Vec::with_capacity(raw.len());
    for value in raw.values() {
        match serde_json::from_str::<KillState>(value) {
            Ok(state) => states.push(state),
            Err(e) => warn!("ignoring malformed kill state: {e}"),
        }
    }
    registry.apply_snapshot(states);
    Ok(())
}

fn fresh_meta(raw: &str) -> bool {
    let Ok(value) = serde_json::from_str::<Value>(raw) else {
        return false;
    };
    let Some(ts) = value.get("reconciled_at").and_then(|v| v.as_str()) else {
        return false;
    };
    let Ok(at) = chrono::DateTime::parse_from_rfc3339(ts) else {
        return false;
    };
    let age = (chrono::Utc::now() - at.with_timezone(&chrono::Utc))
        .num_seconds()
        .abs();
    age <= META_MAX_AGE_SECS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disabled_registry_allows_everything() {
        let reg = KillSwitchRegistry::disabled();
        let d = reg.check("t", "a");
        assert!(!d.blocked);
    }

    #[test]
    fn enabled_registry_fails_closed_before_first_snapshot() {
        let reg = KillSwitchRegistry::new(true);
        let d = reg.check("t", "a");
        assert!(d.blocked);
        assert!(d.unavailable);
        assert_eq!(d.reason, "kill_switch_state_unavailable");
    }

    #[test]
    fn active_state_blocks_only_matching_tenant_and_app() {
        let reg = KillSwitchRegistry::new(true);
        reg.apply_snapshot(vec![KillState {
            tenant_id: "t1".into(),
            app_id: "a1".into(),
            status: "active".into(),
            version: 2,
            stop_id: "stop_1".into(),
        }]);
        let hit = reg.check("t1", "a1");
        assert!(hit.blocked);
        assert_eq!(hit.stop_id.as_deref(), Some("stop_1"));
        assert_eq!(hit.reason, "agent_killed");
        assert!(!reg.check("t1", "a2").blocked);
        assert!(!reg.check("t2", "a1").blocked);
    }

    #[test]
    fn released_tombstone_allows_again() {
        let reg = KillSwitchRegistry::new(true);
        reg.apply_snapshot(vec![
            KillState {
                tenant_id: "t1".into(),
                app_id: "a1".into(),
                status: "active".into(),
                version: 1,
                stop_id: "stop_1".into(),
            },
            KillState {
                tenant_id: "t1".into(),
                app_id: "a1".into(),
                status: "released".into(),
                version: 2,
                stop_id: "stop_1".into(),
            },
        ]);
        // The later entry in the Vec wins (same key) — in production Control
        // writes one state per key, so this only proves released is not blocked.
        assert!(!reg.check("t1", "a1").blocked);
    }

    #[test]
    fn fresh_meta_rejects_stale_and_malformed() {
        assert!(fresh_meta(
            &serde_json::json!({
                "reconciled_at": chrono::Utc::now().to_rfc3339()
            })
            .to_string()
        ));
        assert!(!fresh_meta(
            &serde_json::json!({
                "reconciled_at": (chrono::Utc::now() - chrono::Duration::seconds(120)).to_rfc3339()
            })
            .to_string()
        ));
        assert!(!fresh_meta("{}"));
        assert!(!fresh_meta("not json"));
    }
}
