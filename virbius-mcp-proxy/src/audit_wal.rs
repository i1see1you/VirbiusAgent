use crate::audit::AuditEvent;
use serde::{Deserialize, Serialize};
use serde_json::value::RawValue;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader};
#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader as TokioBufReader};
use tokio::sync::{Mutex, Notify};

const WAL_VERSION: u16 = 1;
const SEGMENT_PREFIX: &str = "audit-";
const SEGMENT_SUFFIX: &str = ".jsonl";
const CHECKPOINT_FILE: &str = "checkpoint";
const DEFAULT_SEGMENT_BYTES: u64 = 64 * 1024 * 1024;
pub(crate) const DEFAULT_COMMIT_INTERVAL: Duration = Duration::from_secs(5);

#[derive(Debug, Clone)]
pub struct AuditWalConfig {
    pub dir: PathBuf,
    pub max_bytes: u64,
    pub retention_secs: u64,
    segment_bytes: u64,
    commit_interval: Duration,
}

impl AuditWalConfig {
    pub fn new(dir: impl Into<PathBuf>, max_bytes: u64, retention_secs: u64) -> Self {
        Self {
            dir: dir.into(),
            max_bytes,
            retention_secs,
            segment_bytes: DEFAULT_SEGMENT_BYTES,
            commit_interval: DEFAULT_COMMIT_INTERVAL,
        }
    }
}

#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct WalRecord {
    v: u16,
    pub seq: u64,
    pub forward_kafka: bool,
    pub tenant_id: String,
    pub event: Box<RawValue>,
}

impl WalRecord {
    fn new(seq: u64, forward_kafka: bool, event: &AuditEvent) -> serde_json::Result<Self> {
        Ok(Self {
            v: WAL_VERSION,
            seq,
            forward_kafka,
            tenant_id: event.tenant_id.clone(),
            event: RawValue::from_string(serde_json::to_string(event)?)?,
        })
    }

    pub(crate) fn kafka_payload(&self) -> &str {
        self.event.get()
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct Checkpoint {
    v: u16,
    processed_seq: u64,
}

#[derive(Debug, Clone)]
struct Segment {
    first_seq: u64,
    path: PathBuf,
}

#[derive(Debug)]
struct SegmentScan {
    bytes: u64,
    first_seq: Option<u64>,
    last_seq: Option<u64>,
}

struct WriterState {
    active: tokio::fs::File,
    active_first_seq: u64,
    active_bytes: u64,
    total_bytes: u64,
    last_seq: u64,
    poisoned: bool,
}

pub struct AuditWal {
    config: AuditWalConfig,
    state: Mutex<WriterState>,
    synced_seq: AtomicU64,
    processed_seq: AtomicU64,
    checkpointed_seq: AtomicU64,
    sync_notify: Notify,
    space_notify: Notify,
    started: AtomicBool,
}

impl AuditWal {
    pub fn open(config: AuditWalConfig) -> io::Result<Arc<Self>> {
        if config.max_bytes == 0 || config.segment_bytes == 0 {
            return Err(invalid_data("audit WAL sizes must be positive"));
        }
        ensure_wal_dir(&config.dir)?;
        let processed_seq = read_checkpoint(&config.dir)?;
        let mut segments = list_segments(&config.dir)?;
        if segments.is_empty() {
            let first_seq = processed_seq + 1;
            let path = segment_path(&config.dir, first_seq);
            open_append_file(&path, true)?;
            segments.push(Segment { first_seq, path });
        }

        let mut total_bytes = 0_u64;
        let mut expected_seq = None;
        let mut first_record_seq = None;
        let mut last_record_seq = None;
        let mut active_bytes = 0;
        let segment_count = segments.len();
        for (index, segment) in segments.iter().enumerate() {
            let scan = scan_segment(segment, index + 1 == segment_count)?;
            if scan.first_seq.is_none() && index + 1 != segment_count {
                return Err(invalid_data(format!(
                    "empty closed audit WAL segment: {}",
                    segment.path.display()
                )));
            }
            if let Some(first) = scan.first_seq {
                if first_record_seq.is_none() {
                    first_record_seq = Some(first);
                }
                if let Some(expected) = expected_seq {
                    if first != expected {
                        return Err(invalid_data(format!(
                            "audit WAL sequence gap: expected {expected}, found {first}"
                        )));
                    }
                }
                expected_seq = scan.last_seq.map(|seq| seq + 1);
                last_record_seq = scan.last_seq;
            }
            total_bytes += scan.bytes;
            active_bytes = scan.bytes;
        }

        let active = segments.last().expect("at least one segment");
        if first_record_seq.is_none() && active.first_seq != processed_seq + 1 {
            return Err(invalid_data(
                "audit WAL checkpoint does not match empty segments",
            ));
        }
        if let Some(first) = first_record_seq {
            if first > processed_seq + 1 {
                return Err(invalid_data("audit WAL is missing unprocessed records"));
            }
        }
        let last_seq = last_record_seq.unwrap_or_else(|| active.first_seq.saturating_sub(1));
        if processed_seq > last_seq {
            return Err(invalid_data(
                "audit WAL checkpoint is beyond the last record",
            ));
        }

        let active_file = open_append_file(&active.path, true)?;
        active_file.sync_data()?;
        let synced_seq = last_seq;
        let state = WriterState {
            active: tokio::fs::File::from_std(active_file),
            active_first_seq: active.first_seq,
            active_bytes,
            total_bytes,
            last_seq,
            poisoned: false,
        };
        Ok(Arc::new(Self {
            config,
            state: Mutex::new(state),
            synced_seq: AtomicU64::new(synced_seq),
            processed_seq: AtomicU64::new(processed_seq),
            checkpointed_seq: AtomicU64::new(processed_seq),
            sync_notify: Notify::new(),
            space_notify: Notify::new(),
            started: AtomicBool::new(false),
        }))
    }

    pub(crate) fn start(self: &Arc<Self>) {
        if self.started.swap(true, Ordering::AcqRel) {
            return;
        }
        let wal = self.clone();
        tokio::spawn(async move {
            let start = tokio::time::Instant::now() + wal.config.commit_interval;
            let mut interval = tokio::time::interval_at(start, wal.config.commit_interval);
            loop {
                interval.tick().await;
                if let Err(error) = wal.maintenance_once().await {
                    tracing::error!(%error, "audit WAL maintenance failed");
                }
            }
        });
    }

    pub(crate) async fn append(&self, event: &AuditEvent, forward_kafka: bool) -> io::Result<u64> {
        loop {
            let mut state = self.state.lock().await;
            if state.poisoned {
                return Err(invalid_data(
                    "audit WAL writer is poisoned by an earlier IO error",
                ));
            }
            let seq = state.last_seq + 1;
            let record = WalRecord::new(seq, forward_kafka, event).map_err(serde_invalid)?;
            let mut line = serde_json::to_vec(&record).map_err(serde_invalid)?;
            line.push(b'\n');
            let line_bytes = line.len() as u64;
            if line_bytes > self.config.max_bytes {
                return Err(invalid_data("audit WAL record exceeds max_bytes"));
            }
            if state.active_bytes > 0
                && (state.active_bytes + line_bytes > self.config.segment_bytes
                    || state.total_bytes + line_bytes > self.config.max_bytes)
            {
                state.active.flush().await?;
                state.active.sync_data().await?;
                self.synced_seq.store(state.last_seq, Ordering::Release);
                self.sync_notify.notify_waiters();
                let path = segment_path(&self.config.dir, seq);
                let file = open_append_file(&path, true)?;
                state.active = tokio::fs::File::from_std(file);
                state.active_first_seq = seq;
                state.active_bytes = 0;
            }
            if state.total_bytes + line_bytes > self.config.max_bytes {
                let notified = self.space_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();
                drop(state);
                notified.await;
                continue;
            }
            if let Err(error) = state.active.write_all(&line).await {
                state.poisoned = true;
                return Err(error);
            }
            state.active_bytes += line_bytes;
            state.total_bytes += line_bytes;
            state.last_seq = seq;
            return Ok(seq);
        }
    }

    pub(crate) fn processed_seq(&self) -> u64 {
        self.processed_seq.load(Ordering::Acquire)
    }

    pub(crate) fn synced_seq(&self) -> u64 {
        self.synced_seq.load(Ordering::Acquire)
    }

    pub(crate) fn mark_processed(&self, seq: u64) {
        self.processed_seq.fetch_max(seq, Ordering::AcqRel);
    }

    pub(crate) async fn wait_until_synced(&self, seq: u64) {
        loop {
            let notified = self.sync_notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            if self.synced_seq() >= seq {
                return;
            }
            notified.await;
        }
    }

    pub(crate) fn reader(self: &Arc<Self>) -> WalReader {
        WalReader {
            wal: self.clone(),
            next_seq: self.processed_seq() + 1,
            current: None,
            current_first_seq: 0,
        }
    }

    async fn maintenance_once(&self) -> io::Result<()> {
        let synced = {
            let mut state = self.state.lock().await;
            state.active.flush().await?;
            state.active.sync_data().await?;
            state.last_seq
        };
        self.synced_seq.store(synced, Ordering::Release);
        self.sync_notify.notify_waiters();

        let processed = self.processed_seq();
        if self.checkpointed_seq.load(Ordering::Acquire) != processed
            || !self.config.dir.join(CHECKPOINT_FILE).exists()
        {
            write_checkpoint(&self.config.dir, processed).await?;
            self.checkpointed_seq.store(processed, Ordering::Release);
        }
        self.reclaim(processed).await
    }

    async fn reclaim(&self, processed: u64) -> io::Result<()> {
        let segments = list_segments(&self.config.dir)?;
        if segments.len() < 2 {
            return Ok(());
        }
        let retention = Duration::from_secs(self.config.retention_secs);
        let mut freed = 0_u64;
        for pair in segments.windows(2) {
            let segment = &pair[0];
            let last_seq = pair[1].first_seq.saturating_sub(1);
            if last_seq > processed {
                continue;
            }
            let metadata = fs::metadata(&segment.path)?;
            if retention > Duration::ZERO {
                let elapsed = metadata.modified()?.elapsed().unwrap_or(Duration::ZERO);
                if elapsed < retention {
                    continue;
                }
            }
            fs::remove_file(&segment.path)?;
            freed += metadata.len();
        }
        if freed > 0 {
            let mut state = self.state.lock().await;
            state.total_bytes = state.total_bytes.saturating_sub(freed);
            drop(state);
            self.space_notify.notify_waiters();
        }
        Ok(())
    }
}

pub(crate) struct WalReader {
    wal: Arc<AuditWal>,
    next_seq: u64,
    current: Option<TokioBufReader<tokio::fs::File>>,
    current_first_seq: u64,
}

impl WalReader {
    pub(crate) fn next_seq(&self) -> u64 {
        self.next_seq
    }

    pub(crate) async fn next_record(&mut self) -> io::Result<Option<WalRecord>> {
        if self.next_seq > self.wal.synced_seq() {
            return Ok(None);
        }
        if self.current.is_none() {
            self.open_segment(None).await?;
        }
        loop {
            let mut line = Vec::new();
            let read = self
                .current
                .as_mut()
                .expect("reader opened")
                .read_until(b'\n', &mut line)
                .await?;
            if read == 0 {
                let previous = self.current_first_seq;
                self.current = None;
                if self.next_seq > self.wal.synced_seq() {
                    return Ok(None);
                }
                self.open_segment(Some(previous)).await?;
                continue;
            }
            let record: WalRecord = serde_json::from_slice(&line).map_err(serde_invalid)?;
            if record.v != WAL_VERSION {
                return Err(invalid_data("unsupported audit WAL record version"));
            }
            if record.seq < self.next_seq {
                continue;
            }
            if record.seq != self.next_seq {
                return Err(invalid_data(format!(
                    "audit WAL sequence gap: expected {}, found {}",
                    self.next_seq, record.seq
                )));
            }
            self.next_seq += 1;
            return Ok(Some(record));
        }
    }

    async fn open_segment(&mut self, after: Option<u64>) -> io::Result<()> {
        let segments = list_segments(&self.wal.config.dir)?;
        let segment = match after {
            Some(previous) => segments
                .into_iter()
                .find(|segment| segment.first_seq > previous),
            None => segments
                .into_iter()
                .rev()
                .find(|segment| segment.first_seq <= self.next_seq),
        }
        .ok_or_else(|| invalid_data("audit WAL segment for next record is missing"))?;
        let file = tokio::fs::File::open(&segment.path).await?;
        self.current_first_seq = segment.first_seq;
        self.current = Some(TokioBufReader::new(file));
        Ok(())
    }
}

fn scan_segment(segment: &Segment, repair_tail: bool) -> io::Result<SegmentScan> {
    let file = File::open(&segment.path)?;
    let mut reader = BufReader::new(file);
    let mut bytes = 0_u64;
    let mut first_seq = None;
    let mut last_seq = None;
    loop {
        let mut line = Vec::new();
        let read = reader.read_until(b'\n', &mut line)?;
        if read == 0 {
            break;
        }
        let complete = line.ends_with(b"\n");
        let parsed = if complete {
            serde_json::from_slice::<WalRecord>(&line).ok()
        } else {
            None
        };
        let Some(record) = parsed else {
            if repair_tail && !complete {
                let file = fs::OpenOptions::new().write(true).open(&segment.path)?;
                file.set_len(bytes)?;
                break;
            }
            return Err(invalid_data(format!(
                "invalid audit WAL record in {}",
                segment.path.display()
            )));
        };
        if record.v != WAL_VERSION {
            return Err(invalid_data("unsupported audit WAL record version"));
        }
        if let Some(last) = last_seq {
            if record.seq != last + 1 {
                return Err(invalid_data("audit WAL sequence gap within a segment"));
            }
        }
        if first_seq.is_none() {
            first_seq = Some(record.seq);
        }
        last_seq = Some(record.seq);
        bytes += read as u64;
    }
    Ok(SegmentScan {
        bytes,
        first_seq,
        last_seq,
    })
}

fn read_checkpoint(dir: &Path) -> io::Result<u64> {
    let path = dir.join(CHECKPOINT_FILE);
    if !path.exists() {
        return Ok(0);
    }
    let checkpoint: Checkpoint = serde_json::from_slice(&fs::read(path)?).map_err(serde_invalid)?;
    if checkpoint.v != WAL_VERSION {
        return Err(invalid_data("unsupported audit WAL checkpoint version"));
    }
    Ok(checkpoint.processed_seq)
}

async fn write_checkpoint(dir: &Path, processed_seq: u64) -> io::Result<()> {
    let checkpoint = Checkpoint {
        v: WAL_VERSION,
        processed_seq,
    };
    let bytes = serde_json::to_vec(&checkpoint).map_err(serde_invalid)?;
    let temporary = dir.join("checkpoint.tmp");
    let mut file = tokio::fs::File::from_std(create_private_file(&temporary)?);
    file.write_all(&bytes).await?;
    file.sync_all().await?;
    drop(file);
    tokio::fs::rename(temporary, dir.join(CHECKPOINT_FILE)).await?;
    Ok(())
}

fn list_segments(dir: &Path) -> io::Result<Vec<Segment>> {
    let mut segments = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        let Some(seq) = name
            .strip_prefix(SEGMENT_PREFIX)
            .and_then(|name| name.strip_suffix(SEGMENT_SUFFIX))
            .and_then(|seq| seq.parse::<u64>().ok())
        else {
            continue;
        };
        segments.push(Segment {
            first_seq: seq,
            path,
        });
    }
    segments.sort_by_key(|segment| segment.first_seq);
    Ok(segments)
}

fn segment_path(dir: &Path, first_seq: u64) -> PathBuf {
    dir.join(format!("{SEGMENT_PREFIX}{first_seq:020}{SEGMENT_SUFFIX}"))
}

fn ensure_wal_dir(dir: &Path) -> io::Result<()> {
    if dir.exists() {
        return Ok(());
    }
    let mut builder = fs::DirBuilder::new();
    builder.recursive(true);
    #[cfg(unix)]
    builder.mode(0o700);
    builder.create(dir)
}

fn open_append_file(path: &Path, create: bool) -> io::Result<File> {
    let mut options = fs::OpenOptions::new();
    options.create(create).append(true);
    #[cfg(unix)]
    options.mode(0o600);
    options.open(path)
}

fn create_private_file(path: &Path) -> io::Result<File> {
    let mut options = fs::OpenOptions::new();
    options.create(true).truncate(true).write(true);
    #[cfg(unix)]
    options.mode(0o600);
    options.open(path)
}

fn invalid_data(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message.into())
}

fn serde_invalid(error: serde_json::Error) -> io::Error {
    invalid_data(error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::session::Session;
    use std::io::Write as _;

    struct TestDir(PathBuf);

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn config() -> (TestDir, AuditWalConfig) {
        let dir = std::env::temp_dir().join(format!("virbius-audit-wal-{}", uuid::Uuid::new_v4()));
        let mut config = AuditWalConfig::new(&dir, 16 * 1024, 0);
        config.segment_bytes = 700;
        config.commit_interval = Duration::from_secs(60);
        (TestDir(dir), config)
    }

    fn event(tool: &str) -> AuditEvent {
        let session = Session::from_meta(&serde_json::json!({
            "session_id": "sid",
            "app_id": "app",
            "tenant_id": "tenant"
        }));
        AuditEvent::tool_call(&session, tool, "allow", None, Some("ok"))
    }

    #[tokio::test]
    async fn append_sync_and_read_preserves_kafka_payload() {
        let (_dir, config) = config();
        let wal = AuditWal::open(config).unwrap();
        let event = event("write_file");
        let expected = serde_json::to_string(&event).unwrap();
        wal.append(&event, true).await.unwrap();
        let mut reader = wal.reader();
        assert!(reader.next_record().await.unwrap().is_none());
        wal.maintenance_once().await.unwrap();
        let record = reader.next_record().await.unwrap().unwrap();
        assert_eq!(record.seq, 1);
        assert!(record.forward_kafka);
        assert_eq!(record.tenant_id, "tenant");
        assert_eq!(record.kafka_payload(), expected);
        assert!(reader.next_record().await.unwrap().is_none());
    }

    #[tokio::test]
    async fn checkpoint_replays_only_unprocessed_records() {
        let (_dir, config) = config();
        let wal = AuditWal::open(config.clone()).unwrap();
        wal.append(&event("one"), true).await.unwrap();
        wal.append(&event("two"), false).await.unwrap();
        wal.maintenance_once().await.unwrap();
        let mut reader = wal.reader();
        let first = reader.next_record().await.unwrap().unwrap();
        wal.mark_processed(first.seq);
        wal.maintenance_once().await.unwrap();
        drop(reader);
        drop(wal);

        let reopened = AuditWal::open(config).unwrap();
        assert_eq!(reopened.processed_seq(), 1);
        let mut reader = reopened.reader();
        let second = reader.next_record().await.unwrap().unwrap();
        assert_eq!(second.seq, 2);
        assert!(!second.forward_kafka);
        assert!(reader.next_record().await.unwrap().is_none());
    }

    #[tokio::test]
    async fn reopen_truncates_an_incomplete_tail() {
        let (_dir, config) = config();
        let wal = AuditWal::open(config.clone()).unwrap();
        wal.append(&event("one"), true).await.unwrap();
        wal.append(&event("two"), true).await.unwrap();
        wal.maintenance_once().await.unwrap();
        let active = list_segments(&config.dir).unwrap().pop().unwrap().path;
        drop(wal);
        fs::OpenOptions::new()
            .append(true)
            .open(&active)
            .unwrap()
            .write_all(b"{\"v\":1,\"seq\":3")
            .unwrap();

        let reopened = AuditWal::open(config).unwrap();
        let mut reader = reopened.reader();
        assert_eq!(reader.next_record().await.unwrap().unwrap().seq, 1);
        assert_eq!(reader.next_record().await.unwrap().unwrap().seq, 2);
        assert!(reader.next_record().await.unwrap().is_none());
        reopened.append(&event("three"), true).await.unwrap();
        let mut reader = reopened.reader();
        assert_eq!(reader.next_record().await.unwrap().unwrap().seq, 1);
        assert_eq!(reader.next_record().await.unwrap().unwrap().seq, 2);
        reopened.maintenance_once().await.unwrap();
        assert_eq!(reader.next_record().await.unwrap().unwrap().seq, 3);
    }

    #[tokio::test]
    async fn rotation_reclaims_only_processed_closed_segments() {
        let (_dir, config) = config();
        let wal = AuditWal::open(config.clone()).unwrap();
        for index in 0..8 {
            wal.append(&event(&format!("tool-{index}")), true)
                .await
                .unwrap();
            wal.maintenance_once().await.unwrap();
        }
        assert!(list_segments(&config.dir).unwrap().len() > 1);
        wal.mark_processed(8);
        wal.maintenance_once().await.unwrap();
        let segments = list_segments(&config.dir).unwrap();
        assert_eq!(segments.len(), 1);
        assert_eq!(segments[0].first_seq, 8);
    }

    #[tokio::test]
    async fn capacity_backpressure_resumes_after_reclaim() {
        let (_dir, mut config) = config();
        config.max_bytes = 16 * 1024;
        let wal = AuditWal::open(config.clone()).unwrap();
        wal.append(&event("seed"), true).await.unwrap();
        wal.maintenance_once().await.unwrap();
        let record_bytes = fs::metadata(&list_segments(&config.dir).unwrap()[0].path)
            .unwrap()
            .len();
        drop(wal);

        config.max_bytes = record_bytes * 2 + 1;
        config.segment_bytes = record_bytes + 1;
        let wal = AuditWal::open(config.clone()).unwrap();
        wal.append(&event("two"), true).await.unwrap();
        wal.maintenance_once().await.unwrap();
        wal.mark_processed(2);
        wal.maintenance_once().await.unwrap();

        let waiting = {
            let wal = wal.clone();
            tokio::spawn(async move { wal.append(&event("three"), true).await })
        };
        for _ in 0..100 {
            if list_segments(&config.dir).unwrap().len() >= 3 {
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        wal.maintenance_once().await.unwrap();
        let seq = tokio::time::timeout(Duration::from_secs(1), waiting)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(seq, 3);
    }
}
