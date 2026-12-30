/// Library target for virbius-mcp-proxy, enabling integration tests.
///
/// All modules are re-exported as `pub` so that `tests/integration_test.rs`
/// can construct proxy components (SessionManager, UpstreamManager, etc.)
/// and call `router::route_request` directly.
pub mod audit;
pub mod audit_wal;
pub mod auth;
pub mod cli;
pub mod config;
pub mod delegated;
pub mod egress;
pub mod error;
pub mod kill_switch;
pub mod net_guard;
pub mod pipeline;
pub mod policy;
pub mod router;
pub mod session;
pub mod sink_common;
pub mod sse_util;
pub mod trace_collector;
pub mod transport;
pub mod upstream;
pub mod upstream_stdio;
pub mod upstream_streamable;
