use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use chrono::{DateTime, Local, Utc};
use chrono_tz::Tz;
use serde_json::Value;

use crate::model::ModelUsage;
use crate::source::local::history::DayTotals;
use crate::source::local::quota::parse_iso_epoch;

#[cfg(test)]
thread_local! {
    static DIRECTORY_READS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

/// One-shot scan of every session file modified after `cutoff_epoch`,
/// bucketed per local day — the startup history backfill (lightweight
/// equivalent of StatusService.computeDailyTotals). Slow on large session
/// trees; run it off the poll thread.
pub fn full_daily_totals(
    claude_home: &Path,
    codex_home: &Path,
    cutoff_epoch: i64,
) -> (DayTotals, DayTotals) {
    full_daily_totals_in(claude_home, codex_home, cutoff_epoch, None)
}

pub fn full_daily_totals_all_in(
    claude_home: &Path,
    codex_home: &Path,
    gemini_home: &Path,
    cutoff_epoch: i64,
    timezone: Option<Tz>,
) -> (DayTotals, DayTotals, DayTotals) {
    let (claude, codex) = full_daily_totals_in(claude_home, codex_home, cutoff_epoch, timezone);
    let mut gemini = DayTotals::new();
    for (path, mtime, _) in gemini_chat_files(&gemini_home.join("tmp")) {
        if epoch(mtime) < cutoff_epoch {
            continue;
        }
        let text = fs::read_to_string(&path).unwrap_or_default();
        for (timestamp, model, tokens, _categories) in parse_gemini_file(&text) {
            *gemini
                .entry(day_key_in(timestamp, timezone))
                .or_default()
                .entry(model)
                .or_insert(0) += tokens;
        }
    }
    (claude, codex, gemini)
}

pub fn full_daily_totals_in(
    claude_home: &Path,
    codex_home: &Path,
    cutoff_epoch: i64,
    timezone: Option<Tz>,
) -> (DayTotals, DayTotals) {
    let mut messages = ClaudeMessages::new();
    for (path, mtime, _) in jsonl_files(&claude_home.join("projects")) {
        if epoch(mtime) < cutoff_epoch {
            continue;
        }
        let text = fs::read_to_string(&path).unwrap_or_default();
        parse_claude_lines(&text, &mut messages);
    }
    let claude = claude_daily_totals_in(&messages, timezone);

    let mut codex = DayTotals::new();
    for (path, mtime, _) in jsonl_files(&codex_home.join("sessions")) {
        if epoch(mtime) < cutoff_epoch {
            continue;
        }
        let text = fs::read_to_string(&path).unwrap_or_default();
        for (timestamp, model, tokens, _categories) in parse_codex_lines(&text).events {
            *codex
                .entry(day_key_in(timestamp, timezone))
                .or_default()
                .entry(model)
                .or_insert(0) += tokens;
        }
    }
    (claude, codex)
}

/// One deduplicated Claude message. Streaming updates and session resumes
/// repeat a message id across lines and files; the largest token count wins.
#[derive(Debug, Clone, PartialEq)]
pub struct ClaudeMessage {
    pub timestamp: i64,
    pub model: String,
    pub tokens: u64,
    /// Per-category breakdown keyed by input / output / cache_read / cache_write.
    /// Kept alongside the total because pricing depends on both the model and
    /// the category — a summed total cannot be converted back into a cost.
    pub categories: BTreeMap<String, u64>,
}

pub type ClaudeMessages = HashMap<String, ClaudeMessage>;

/// (epoch seconds, model, token delta, per-category deltas) for one Codex
/// token_count event. Categories are disjoint: `cached` is subtracted out of
/// `input` and `reasoning` out of `output`, so they sum back to the total.
pub type CodexEvent = (i64, String, u64, BTreeMap<String, u64>);
/// `(epoch, model, total_tokens, category_breakdown)` from one Gemini message.
pub type GeminiEvent = (i64, String, u64, BTreeMap<String, u64>);

/// A Codex event before the file's model is known: subagent files emit
/// token_count lines before declaring a model, so it stays optional until the
/// fallback at the end of the parse resolves it.
type PendingCodexEvent = (i64, Option<String>, u64, BTreeMap<String, u64>);

/// Claude usage field -> category key. The four are disjoint, so they sum to
/// the message total.
const CLAUDE_CATEGORY_FIELDS: [(&str, &str); 4] = [
    ("input_tokens", "input"),
    ("output_tokens", "output"),
    ("cache_creation_input_tokens", "cache_write"),
    ("cache_read_input_tokens", "cache_read"),
];

/// Codex reports `cached` inside `input` and `reasoning` inside `output`.
/// Subtract the overlap so the categories are disjoint and sum to the total.
fn codex_disjoint_categories(fields: &BTreeMap<String, i64>) -> BTreeMap<String, u64> {
    let get = |key: &str| fields.get(key).copied().unwrap_or(0).max(0);
    let cached = get("cached_input_tokens");
    let reasoning = get("reasoning_output_tokens");
    let input = (get("input_tokens") - cached).max(0);
    let output = (get("output_tokens") - reasoning).max(0);
    let mut categories = BTreeMap::new();
    for (key, value) in [
        ("input", input),
        ("output", output),
        ("cache_read", cached),
        ("reasoning", reasoning),
    ] {
        if value > 0 {
            categories.insert(key.to_string(), value as u64);
        }
    }
    categories
}

/// The category-relevant raw fields of one Codex token_count usage object.
fn codex_category_fields(usage: &Value) -> BTreeMap<String, i64> {
    [
        "input_tokens",
        "cached_input_tokens",
        "output_tokens",
        "reasoning_output_tokens",
    ]
    .iter()
    .map(|key| {
        (
            (*key).to_string(),
            usage.get(*key).and_then(Value::as_i64).unwrap_or(0),
        )
    })
    .collect()
}

#[derive(Debug, Default, Clone)]
pub struct CodexParsed {
    pub events: Vec<CodexEvent>,
    /// Latest `payload.rate_limits` in the file with its raw timestamp string.
    pub rate_limits: Option<(String, Value)>,
}

struct CacheEntry<T> {
    mtime: SystemTime,
    len: u64,
    value: T,
}

#[derive(Clone, Copy)]
struct FileStamp {
    mtime: SystemTime,
    len: u64,
}

const HISTORICAL_FILE_REFRESH_BATCH: usize = 64;
const FULL_INDEX_REFRESH_INTERVAL: Duration = Duration::from_secs(15);

/// In-memory directory index used by the two-second status poll. The first
/// poll discovers the tree; later polls only enumerate directories whose
/// mtime changed, stat today's files, and check a bounded batch of older files
/// for resumed sessions. A 15-second full refresh bounds discovery latency on
/// filesystems whose directory mtimes are too coarse to report every change.
struct FileIndex {
    root: PathBuf,
    directories: HashMap<PathBuf, Option<SystemTime>>,
    files: HashMap<PathBuf, FileStamp>,
    file_order: Vec<PathBuf>,
    historical_cursor: usize,
    last_full_refresh: Option<Instant>,
}

impl FileIndex {
    fn new(root: PathBuf) -> Self {
        Self {
            root,
            directories: HashMap::new(),
            files: HashMap::new(),
            file_order: Vec::new(),
            historical_cursor: 0,
            last_full_refresh: None,
        }
    }

    fn files(&mut self, start_of_day: i64) -> (Vec<(PathBuf, SystemTime, u64)>, bool) {
        let full_refresh_due = self
            .last_full_refresh
            .is_none_or(|at| at.elapsed() >= FULL_INDEX_REFRESH_INTERVAL);
        let rebuilt = self.directories.is_empty() || full_refresh_due;
        if rebuilt {
            self.rebuild();
        } else {
            self.refresh_directories();
            self.refresh_files(start_of_day);
        }
        (
            self.files
                .iter()
                .map(|(path, stamp)| (path.clone(), stamp.mtime, stamp.len))
                .collect(),
            rebuilt,
        )
    }

    fn rebuild(&mut self) {
        self.directories.clear();
        self.files.clear();
        self.file_order.clear();
        self.historical_cursor = 0;
        self.directories
            .insert(self.root.clone(), directory_mtime(&self.root));
        self.scan_directory(self.root.clone());
        self.last_full_refresh = Some(Instant::now());
    }

    fn refresh_directories(&mut self) {
        let known: Vec<(PathBuf, Option<SystemTime>)> = self
            .directories
            .iter()
            .map(|(path, mtime)| (path.clone(), *mtime))
            .collect();
        for (path, previous) in known {
            if !self.directories.contains_key(&path) {
                continue;
            }
            let current = directory_mtime(&path);
            if current == previous {
                continue;
            }
            if current.is_some() {
                self.scan_directory(path);
            } else if path == self.root {
                self.directories.clear();
                self.directories.insert(self.root.clone(), None);
                self.files.clear();
                self.file_order.clear();
                self.historical_cursor = 0;
            } else {
                self.remove_tree(&path);
            }
        }
    }

    fn scan_directory(&mut self, directory: PathBuf) {
        record_directory_read();
        let Ok(entries) = fs::read_dir(&directory) else {
            self.directories
                .insert(directory.clone(), directory_mtime(&directory));
            return;
        };
        let mut seen = HashSet::new();
        let mut descend = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with('.'))
            {
                continue;
            }
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            if file_type.is_dir() {
                seen.insert(path.clone());
                let current = entry
                    .metadata()
                    .ok()
                    .and_then(|value| value.modified().ok());
                let changed = self.directories.get(&path) != Some(&current);
                if changed {
                    self.directories.insert(path.clone(), current);
                    descend.push(path);
                }
            } else if path
                .extension()
                .is_some_and(|extension| extension == "jsonl")
            {
                let Ok(metadata) = entry.metadata() else {
                    continue;
                };
                let Ok(mtime) = metadata.modified() else {
                    continue;
                };
                seen.insert(path.clone());
                self.insert_file(path, mtime, metadata.len());
            }
        }

        let removed_directories: Vec<PathBuf> = self
            .directories
            .keys()
            .filter(|path| path.as_path() != directory && path.parent() == Some(&directory))
            .filter(|path| !seen.contains(*path))
            .cloned()
            .collect();
        for path in removed_directories {
            self.remove_tree(&path);
        }
        let before = self.files.len();
        self.files
            .retain(|path, _| path.parent() != Some(directory.as_path()) || seen.contains(path));
        if self.files.len() != before {
            self.compact_file_order();
        }
        self.directories
            .insert(directory.clone(), directory_mtime(&directory));
        for child in descend {
            self.scan_directory(child);
        }
    }

    fn insert_file(&mut self, path: PathBuf, mtime: SystemTime, len: u64) {
        if !self.files.contains_key(&path) {
            self.file_order.push(path.clone());
        }
        self.files.insert(path, FileStamp { mtime, len });
    }

    fn refresh_files(&mut self, start_of_day: i64) {
        let mut paths: Vec<PathBuf> = self
            .files
            .iter()
            .filter(|(_, stamp)| epoch(stamp.mtime) >= start_of_day)
            .map(|(path, _)| path.clone())
            .collect();
        if let Some((latest, _)) = self.files.iter().max_by_key(|(_, stamp)| stamp.mtime) {
            if !paths.contains(latest) {
                paths.push(latest.clone());
            }
        }
        for path in paths {
            self.refresh_file(&path);
        }

        let order_len = self.file_order.len();
        let mut checked = 0;
        while checked < order_len && checked < HISTORICAL_FILE_REFRESH_BATCH {
            let index = self.historical_cursor % order_len;
            self.historical_cursor = (self.historical_cursor + 1) % order_len;
            let path = self.file_order[index].clone();
            if self
                .files
                .get(&path)
                .is_some_and(|stamp| epoch(stamp.mtime) < start_of_day)
            {
                self.refresh_file(&path);
            }
            checked += 1;
        }
        if self.file_order.len() != self.files.len() {
            self.compact_file_order();
        }
    }

    fn refresh_file(&mut self, path: &Path) {
        let Ok(metadata) = fs::metadata(path) else {
            self.files.remove(path);
            return;
        };
        let Ok(mtime) = metadata.modified() else {
            return;
        };
        if let Some(stamp) = self.files.get_mut(path) {
            stamp.mtime = mtime;
            stamp.len = metadata.len();
        }
    }

    fn remove_tree(&mut self, directory: &Path) {
        self.directories
            .retain(|path, _| !path.starts_with(directory));
        self.files.retain(|path, _| !path.starts_with(directory));
        self.compact_file_order();
    }

    fn compact_file_order(&mut self) {
        self.file_order.retain(|path| self.files.contains_key(path));
        if self.file_order.is_empty() {
            self.historical_cursor = 0;
        } else {
            self.historical_cursor %= self.file_order.len();
        }
    }
}

pub struct ProviderScan {
    pub state: &'static str,
    pub models: Vec<ModelUsage>,
    pub tokens_today: u64,
    /// model -> category -> tokens for today. Carried alongside `models`
    /// because a cost needs both dimensions and the summed total cannot be
    /// split back apart.
    pub model_categories: HashMap<String, HashMap<String, u64>>,
}

pub struct ScanOutcome {
    pub claude: ProviderScan,
    pub codex: ProviderScan,
    pub gemini: ProviderScan,
    /// Log-derived Codex quota fallback: (epoch of observation, rate_limits).
    pub codex_rate_limits: Option<(i64, Value)>,
}

pub struct SessionScanner {
    claude_files: FileIndex,
    codex_files: FileIndex,
    /// `None` when no Gemini home is configured: an empty path would make the
    /// scan look in `tmp` and `antigravity-cli/brain` under the working directory.
    gemini_root: Option<PathBuf>,
    claude_cache: HashMap<PathBuf, CacheEntry<ClaudeMessages>>,
    codex_cache: HashMap<PathBuf, CacheEntry<CodexParsed>>,
    gemini_cache: HashMap<PathBuf, CacheEntry<Vec<GeminiEvent>>>,
    timezone: Option<Tz>,
}

impl SessionScanner {
    pub fn new(claude_home: &Path, codex_home: &Path) -> Self {
        Self::new_in(claude_home, codex_home, None)
    }

    pub fn new_in(claude_home: &Path, codex_home: &Path, timezone: Option<Tz>) -> Self {
        Self::build(claude_home, codex_home, None, timezone)
    }

    pub fn new_with_gemini_in(
        claude_home: &Path,
        codex_home: &Path,
        gemini_home: &Path,
        timezone: Option<Tz>,
    ) -> Self {
        Self::build(
            claude_home,
            codex_home,
            Some(gemini_home.join("tmp")),
            timezone,
        )
    }

    fn build(
        claude_home: &Path,
        codex_home: &Path,
        gemini_root: Option<PathBuf>,
        timezone: Option<Tz>,
    ) -> Self {
        Self {
            claude_files: FileIndex::new(claude_home.join("projects")),
            codex_files: FileIndex::new(codex_home.join("sessions")),
            gemini_root,
            claude_cache: HashMap::new(),
            codex_cache: HashMap::new(),
            gemini_cache: HashMap::new(),
            timezone,
        }
    }

    pub fn scan(&mut self) -> ScanOutcome {
        let (today, start_of_day) = current_day(self.timezone);

        let (claude_files, claude_rebuilt) = self.claude_files.files(start_of_day);
        if claude_rebuilt {
            self.claude_cache.clear();
        }
        let claude_state = activity_state(latest_mtime(&claude_files));
        let today_files: Vec<&(PathBuf, SystemTime, u64)> = claude_files
            .iter()
            .filter(|(_, mtime, _)| epoch(*mtime) >= start_of_day)
            .collect();
        let mut messages = ClaudeMessages::new();
        for (path, mtime, len) in &today_files {
            let parsed = cached_parse(&mut self.claude_cache, path, *mtime, *len, |text| {
                let mut value = ClaudeMessages::new();
                parse_claude_lines(text, &mut value);
                value
            });
            for (id, message) in parsed {
                let existing = messages.get(&id).map(|value| value.tokens);
                if existing.is_none_or(|tokens| message.tokens > tokens) {
                    messages.insert(id, message);
                }
            }
        }
        prune(&mut self.claude_cache, &today_files);
        let claude_totals = claude_daily_totals_in(&messages, self.timezone)
            .remove(&today)
            .unwrap_or_default();
        let claude_categories = claude_model_category_totals(&messages, self.timezone)
            .remove(&today)
            .unwrap_or_default();

        let (codex_files, codex_rebuilt) = self.codex_files.files(start_of_day);
        if codex_rebuilt {
            self.codex_cache.clear();
        }
        let codex_state = activity_state(latest_mtime(&codex_files));
        let today_files: Vec<&(PathBuf, SystemTime, u64)> = codex_files
            .iter()
            .filter(|(_, mtime, _)| epoch(*mtime) >= start_of_day)
            .collect();
        let mut codex_totals: HashMap<String, u64> = HashMap::new();
        let mut codex_categories: HashMap<String, HashMap<String, u64>> = HashMap::new();
        let mut latest_limits: Option<(String, Value)> = None;
        for (path, mtime, len) in &today_files {
            let parsed = cached_parse(&mut self.codex_cache, path, *mtime, *len, parse_codex_lines);
            for (timestamp, model, tokens, categories) in &parsed.events {
                if day_key_in(*timestamp, self.timezone) == today {
                    *codex_totals.entry(model.clone()).or_insert(0) += tokens;
                    let bucket = codex_categories.entry(model.clone()).or_default();
                    for (category, value) in categories {
                        *bucket.entry(category.clone()).or_insert(0) += value;
                    }
                }
            }
            if let Some((timestamp, limits)) = parsed.rate_limits {
                let newer = latest_limits
                    .as_ref()
                    .is_none_or(|(latest, _)| timestamp.as_str() >= latest.as_str());
                if newer {
                    latest_limits = Some((timestamp, limits));
                }
            }
        }
        prune(&mut self.codex_cache, &today_files);
        let codex_rate_limits = latest_limits
            .and_then(|(timestamp, limits)| Some((parse_iso_epoch(&timestamp)?, limits)));

        let gemini_files = self
            .gemini_root
            .as_deref()
            .map(gemini_chat_files)
            .unwrap_or_default();
        let gemini_state = activity_state(latest_mtime(&gemini_files));
        let gemini_today_files: Vec<&(PathBuf, SystemTime, u64)> = gemini_files
            .iter()
            .filter(|(_, mtime, _)| epoch(*mtime) >= start_of_day)
            .collect();
        let mut gemini_totals: HashMap<String, u64> = HashMap::new();
        let mut gemini_categories: HashMap<String, HashMap<String, u64>> = HashMap::new();
        for (path, mtime, len) in &gemini_today_files {
            let events = cached_parse(
                &mut self.gemini_cache,
                path,
                *mtime,
                *len,
                parse_gemini_file,
            );
            for (timestamp, model, tokens, categories) in &events {
                if day_key_in(*timestamp, self.timezone) == today {
                    *gemini_totals.entry(model.clone()).or_insert(0) += tokens;
                    let bucket = gemini_categories.entry(model.clone()).or_default();
                    for (category, value) in categories {
                        *bucket.entry(category.clone()).or_insert(0) += value;
                    }
                }
            }
        }
        prune(&mut self.gemini_cache, &gemini_today_files);

        ScanOutcome {
            claude: provider_scan(claude_state, claude_totals, claude_categories),
            codex: provider_scan(codex_state, codex_totals, codex_categories),
            gemini: provider_scan(gemini_state, gemini_totals, gemini_categories),
            codex_rate_limits,
        }
    }
}

/// Finds `<gemini_home>/tmp/<project>/chats/session-*.json(l)` as well as
/// Antigravity `<gemini_home>/antigravity{,-cli}/brain/<id>/.system_generated/logs/transcript.jsonl`.
pub fn gemini_chat_files(root: &Path) -> Vec<(PathBuf, SystemTime, u64)> {
    let mut out = Vec::new();
    if let Ok(projects) = fs::read_dir(root) {
        for project in projects.flatten() {
            let chats_dir = project.path().join("chats");
            let Ok(entries) = fs::read_dir(&chats_dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|v| v.to_str()) else {
                    continue;
                };
                if !name.starts_with("session-")
                    || !(name.ends_with(".json") || name.ends_with(".jsonl"))
                {
                    continue;
                }
                if let Ok(meta) = entry.metadata() {
                    if meta.is_file() {
                        if let Ok(mtime) = meta.modified() {
                            out.push((path, mtime, meta.len()));
                        }
                    }
                }
            }
        }
    }
    if let Some(gemini_home) = root.parent() {
        for sub in ["antigravity-cli/brain", "antigravity/brain"] {
            let brain_dir = gemini_home.join(sub);
            let Ok(convs) = fs::read_dir(&brain_dir) else {
                continue;
            };
            for conv in convs.flatten() {
                let transcript = conv
                    .path()
                    .join(".system_generated")
                    .join("logs")
                    .join("transcript.jsonl");
                if let Ok(meta) = fs::metadata(&transcript) {
                    if meta.is_file() {
                        if let Ok(mtime) = meta.modified() {
                            out.push((transcript, mtime, meta.len()));
                        }
                    }
                }
            }
        }
    }
    out
}

fn normalize_gemini_model(raw: &str) -> String {
    let mut name = raw.trim();
    if name.is_empty() {
        return "unknown".to_string();
    }
    const SUFFIXES: [&str; 6] = ["-xhigh", "-medium", "-high", "-low", "-max", "-tiered"];
    while let Some(stripped) = SUFFIXES
        .iter()
        .find_map(|suffix| name.strip_suffix(suffix).filter(|base| !base.is_empty()))
    {
        name = stripped;
    }
    name.to_string()
}

/// The messages one Gemini session record carries. Gemini CLI `.jsonl` is an
/// append-only operation log: message lines carry an `id`, `$set.messages`
/// replaces the whole list, and metadata lines and `.json` files may embed
/// `messages`. Usage is de-duplicated by message id, so flattening every source
/// is enough; tokens of messages later dropped by `$rewindTo` were still spent
/// and stay counted. `$patch` records carry no tokens and are skipped later.
fn gemini_record_messages(mut obj: Value) -> Vec<Value> {
    if let Some(set) = obj.get_mut("$set") {
        // `get_mut`, not indexing: `IndexMut` panics on a non-object `$set`.
        return match set.get_mut("messages").map(Value::take) {
            Some(Value::Array(messages)) => messages,
            _ => Vec::new(),
        };
    }
    match obj.get_mut("messages").map(Value::take) {
        Some(Value::Array(messages)) => messages,
        _ => vec![obj],
    }
}

/// Parses a Gemini CLI session transcript (`.json`/`.jsonl`) or Antigravity
/// `transcript.jsonl` into `(epoch, model, total_tokens, category_breakdown)`.
pub fn parse_gemini_file(text: &str) -> Vec<(i64, String, u64, BTreeMap<String, u64>)> {
    let mut objects: Vec<Value> = Vec::new();
    if let Ok(root) = serde_json::from_str::<Value>(text) {
        objects.extend(gemini_record_messages(root));
    } else {
        for line in text.lines() {
            if let Ok(obj) = serde_json::from_str::<Value>(line) {
                objects.extend(gemini_record_messages(obj));
            }
        }
    }
    let mut by_id: HashMap<String, (i64, String, u64, BTreeMap<String, u64>)> = HashMap::new();
    let mut id_order: Vec<String> = Vec::new();
    let mut anonymous = Vec::new();
    for obj in objects {
        if let Some(tokens) = obj["tokens"].as_object() {
            let Some(timestamp) = obj["timestamp"].as_str().and_then(parse_iso_epoch) else {
                continue;
            };
            let get_u64 = |key: &str| tokens.get(key).and_then(Value::as_u64).unwrap_or(0);
            let raw_input = get_u64("input");
            let cached = get_u64("cached");
            let output = get_u64("output");
            let thoughts = get_u64("thoughts");
            let tool = get_u64("tool");
            let raw_total = get_u64("total");
            let non_cached_input = raw_input.saturating_sub(cached).saturating_add(tool);
            let mut categories = BTreeMap::new();
            if non_cached_input > 0 {
                categories.insert("input".to_string(), non_cached_input);
            }
            if output > 0 {
                categories.insert("output".to_string(), output);
            }
            if cached > 0 {
                categories.insert("cache_read".to_string(), cached);
            }
            if thoughts > 0 {
                categories.insert("reasoning".to_string(), thoughts);
            }
            let sum = non_cached_input + output + cached + thoughts;
            let total = if raw_total > 0 { raw_total } else { sum };
            if total == 0 {
                continue;
            }
            let model = normalize_gemini_model(obj["model"].as_str().unwrap_or(""));
            let event = (timestamp, model, total, categories);
            if let Some(id) = obj["id"].as_str().filter(|v| !v.is_empty()) {
                if !by_id.contains_key(id) {
                    id_order.push(id.to_string());
                }
                by_id.insert(id.to_string(), event);
            } else {
                anonymous.push(event);
            }
            continue;
        }

        // Antigravity transcript.jsonl:
        // { step_index, created_at, model, input_tokens, cache_read_tokens, output_tokens }
        if let Some(raw_model) = obj["model"].as_str() {
            if !raw_model.to_lowercase().contains("gemini") {
                continue;
            }
            let Some(timestamp) = obj["created_at"].as_str().and_then(parse_iso_epoch) else {
                continue;
            };
            let input = obj["input_tokens"].as_u64().unwrap_or(0);
            let cache_read = obj["cache_read_tokens"].as_u64().unwrap_or(0);
            let output = obj["output_tokens"].as_u64().unwrap_or(0);
            let total = input + cache_read + output;
            if total == 0 {
                continue;
            }
            let mut categories = BTreeMap::new();
            if input > 0 {
                categories.insert("input".to_string(), input);
            }
            if cache_read > 0 {
                categories.insert("cache_read".to_string(), cache_read);
            }
            if output > 0 {
                categories.insert("output".to_string(), output);
            }
            let model = normalize_gemini_model(raw_model);
            let event = (timestamp, model, total, categories);
            if let Some(step) = obj["step_index"].as_i64() {
                let key = format!("step:{step}");
                if !by_id.contains_key(&key) {
                    id_order.push(key.clone());
                }
                by_id.insert(key, event);
            } else {
                anonymous.push(event);
            }
        }
    }
    let mut events: Vec<_> = id_order
        .into_iter()
        .filter_map(|id| by_id.remove(&id))
        .collect();
    events.extend(anonymous);
    events
}

fn provider_scan(
    state: &'static str,
    totals: HashMap<String, u64>,
    model_categories: HashMap<String, HashMap<String, u64>>,
) -> ProviderScan {
    let models = sorted_models(totals);
    let tokens_today = models.iter().map(|value| value.tokens).sum();
    ProviderScan {
        model_categories,
        state,
        models,
        tokens_today,
    }
}

fn cached_parse<T: Clone>(
    cache: &mut HashMap<PathBuf, CacheEntry<T>>,
    path: &Path,
    mtime: SystemTime,
    len: u64,
    parse: impl Fn(&str) -> T,
) -> T {
    if let Some(entry) = cache.get(path) {
        if entry.mtime == mtime && entry.len == len {
            return entry.value.clone();
        }
    }
    let text = fs::read_to_string(path).unwrap_or_default();
    let value = parse(&text);
    cache.insert(
        path.to_path_buf(),
        CacheEntry {
            mtime,
            len,
            value: value.clone(),
        },
    );
    value
}

fn prune<T>(cache: &mut HashMap<PathBuf, CacheEntry<T>>, keep: &[&(PathBuf, SystemTime, u64)]) {
    let keep: std::collections::HashSet<&PathBuf> = keep.iter().map(|(path, _, _)| path).collect();
    cache.retain(|path, _| keep.contains(path));
}

/// Sums the four usage token fields per line, dedupes by `message.id` (falling
/// back to `uuid`, then the raw line) keeping the max, and records the raw
/// timestamp for later day bucketing.
pub fn parse_claude_lines(text: &str, messages: &mut ClaudeMessages) {
    for line in text.lines() {
        if !line.contains("\"usage\"") {
            continue;
        }
        let Ok(object) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(timestamp) = object
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(parse_iso_epoch)
        else {
            continue;
        };
        let Some(message) = object.get("message").filter(|value| value.is_object()) else {
            continue;
        };
        let Some(usage) = message.get("usage").filter(|value| value.is_object()) else {
            continue;
        };
        // The four fields are disjoint, so they double as the category split.
        let mut categories = BTreeMap::new();
        let mut tokens = 0u64;
        for (field, category) in CLAUDE_CATEGORY_FIELDS {
            let value = token_count(usage.get(field));
            tokens += value;
            if value > 0 {
                categories.insert(category.to_string(), value);
            }
        }
        if tokens == 0 {
            continue;
        }
        let id = message
            .get("id")
            .and_then(Value::as_str)
            .or_else(|| object.get("uuid").and_then(Value::as_str))
            .unwrap_or(line)
            .to_string();
        let existing = messages.get(&id).map(|value| value.tokens);
        if existing.is_none_or(|value| tokens > value) {
            messages.insert(
                id,
                ClaudeMessage {
                    timestamp,
                    model: normalized_model(message.get("model")),
                    tokens,
                    categories,
                },
            );
        }
    }
}

pub fn claude_daily_totals(messages: &ClaudeMessages) -> HashMap<String, HashMap<String, u64>> {
    claude_daily_totals_in(messages, None)
}

pub fn claude_daily_totals_in(
    messages: &ClaudeMessages,
    timezone: Option<Tz>,
) -> HashMap<String, HashMap<String, u64>> {
    let mut totals: HashMap<String, HashMap<String, u64>> = HashMap::new();
    for message in messages.values() {
        *totals
            .entry(day_key_in(message.timestamp, timezone))
            .or_default()
            .entry(message.model.clone())
            .or_insert(0) += message.tokens;
    }
    totals
}

/// Day -> model -> category -> tokens. Cost conversion needs both dimensions at
/// once: the rate depends on the model *and* the category, so neither
/// `claude_daily_totals` (model only) nor a category-only total can produce it.
pub type ModelCategoryTotals = HashMap<String, HashMap<String, HashMap<String, u64>>>;

pub fn claude_model_category_totals(
    messages: &ClaudeMessages,
    timezone: Option<Tz>,
) -> ModelCategoryTotals {
    let mut totals: ModelCategoryTotals = HashMap::new();
    for message in messages.values() {
        let day = totals
            .entry(day_key_in(message.timestamp, timezone))
            .or_default()
            .entry(message.model.clone())
            .or_default();
        for (category, tokens) in &message.categories {
            *day.entry(category.clone()).or_insert(0) += tokens;
        }
    }
    totals
}

/// Codex counterpart, taking the already-parsed event deltas.
pub fn codex_model_category_totals(
    events: &[CodexEvent],
    timezone: Option<Tz>,
) -> ModelCategoryTotals {
    let mut totals: ModelCategoryTotals = HashMap::new();
    for (timestamp, model, _, categories) in events {
        let day = totals
            .entry(day_key_in(*timestamp, timezone))
            .or_default()
            .entry(model.clone())
            .or_default();
        for (category, tokens) in categories {
            *day.entry(category.clone()).or_insert(0) += tokens;
        }
    }
    totals
}

/// Port of StatusService.codexUsageEvents (usageParserVersion 2): token deltas
/// prefer `last_token_usage.total_tokens`, an unchanged cumulative total means
/// 0, otherwise the cumulative diff (or the cumulative itself on the first
/// event). Subagent files declare the model after early token_count lines, so
/// events before any declaration attach to the file's first declared model and
/// only a fully model-less file falls back to "unknown". Also captures the
/// latest `payload.rate_limits` for the log-derived quota fallback.
pub fn parse_codex_lines(text: &str) -> CodexParsed {
    let mut events: Vec<PendingCodexEvent> = Vec::new();
    let mut model: Option<String> = None;
    let mut first_model: Option<String> = None;
    let mut previous_total: Option<i64> = None;
    let mut previous_fields: BTreeMap<String, i64> = BTreeMap::new();
    let mut rate_limits: Option<(String, Value)> = None;
    for line in text.lines() {
        let Ok(object) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(payload) = object.get("payload").filter(|value| value.is_object()) else {
            continue;
        };
        if let Some(value) = payload.get("model").and_then(Value::as_str) {
            if !value.is_empty() {
                model = Some(value.to_string());
                if first_model.is_none() {
                    first_model = Some(value.to_string());
                }
            }
        }
        if payload.get("type").and_then(Value::as_str) != Some("token_count") {
            continue;
        }
        let Some(info) = payload.get("info").filter(|value| value.is_object()) else {
            record_rate_limits(&object, payload, &mut rate_limits);
            continue;
        };
        record_rate_limits(&object, payload, &mut rate_limits);
        let Some(cumulative) = info
            .get("total_token_usage")
            .and_then(|value| value.get("total_tokens"))
            .and_then(Value::as_i64)
        else {
            continue;
        };
        let last_usage = info.get("last_token_usage");
        let last = last_usage
            .and_then(|value| value.get("total_tokens"))
            .and_then(Value::as_i64);
        let cumulative_fields = info
            .get("total_token_usage")
            .map(codex_category_fields)
            .unwrap_or_default();
        // Category deltas follow the same three-way rule as the total: an
        // unchanged cumulative means no work, an explicit last_token_usage is
        // authoritative, otherwise fall back to differencing the cumulative.
        let (delta, delta_fields) = match (previous_total, last) {
            (Some(previous), _) if cumulative == previous => (0, BTreeMap::new()),
            (_, Some(last)) => (
                last,
                last_usage.map(codex_category_fields).unwrap_or_default(),
            ),
            (Some(previous), None) => (
                (cumulative - previous).max(0),
                cumulative_fields
                    .iter()
                    .map(|(key, value)| {
                        (
                            key.clone(),
                            (value - previous_fields.get(key).copied().unwrap_or(0)).max(0),
                        )
                    })
                    .collect(),
            ),
            (None, None) => (cumulative, cumulative_fields.clone()),
        };
        previous_total = Some(cumulative);
        previous_fields = cumulative_fields;
        if delta <= 0 {
            continue;
        }
        let Some(timestamp) = object
            .get("timestamp")
            .and_then(Value::as_str)
            .and_then(parse_iso_epoch)
        else {
            continue;
        };
        events.push((
            timestamp,
            model.clone(),
            delta as u64,
            codex_disjoint_categories(&delta_fields),
        ));
    }
    CodexParsed {
        events: events
            .into_iter()
            .map(|(timestamp, model, tokens, categories)| {
                let model = model.or_else(|| first_model.clone());
                (
                    timestamp,
                    normalized_model_string(model),
                    tokens,
                    categories,
                )
            })
            .collect(),
        rate_limits,
    }
}

fn record_rate_limits(object: &Value, payload: &Value, latest: &mut Option<(String, Value)>) {
    let Some(limits) = payload.get("rate_limits").filter(|value| value.is_object()) else {
        return;
    };
    let timestamp = object
        .get("timestamp")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let newer = latest
        .as_ref()
        .is_none_or(|(previous, _)| timestamp.as_str() >= previous.as_str());
    if newer {
        *latest = Some((timestamp, limits.clone()));
    }
}

fn token_count(value: Option<&Value>) -> u64 {
    value
        .and_then(|value| {
            value
                .as_i64()
                .or_else(|| value.as_f64().map(|value| value as i64))
        })
        .map(|value| value.max(0) as u64)
        .unwrap_or(0)
}

fn normalized_model(value: Option<&Value>) -> String {
    normalized_model_string(value.and_then(Value::as_str).map(str::to_string))
}

fn normalized_model_string(value: Option<String>) -> String {
    match value {
        Some(model) => {
            let trimmed = model.trim();
            if trimmed.is_empty() {
                "unknown".to_string()
            } else {
                trimmed.to_string()
            }
        }
        None => "unknown".to_string(),
    }
}

pub fn day_key(timestamp: i64) -> String {
    day_key_in(timestamp, None)
}

pub fn day_key_in(timestamp: i64, timezone: Option<Tz>) -> String {
    DateTime::from_timestamp(timestamp, 0)
        .map(|value: DateTime<Utc>| match timezone {
            Some(timezone) => value
                .with_timezone(&timezone)
                .format("%Y-%m-%d")
                .to_string(),
            None => value.with_timezone(&Local).format("%Y-%m-%d").to_string(),
        })
        .unwrap_or_default()
}

fn current_day(timezone: Option<Tz>) -> (String, i64) {
    match timezone {
        Some(timezone) => {
            let now = Utc::now().with_timezone(&timezone);
            let today = now.format("%Y-%m-%d").to_string();
            let start = now
                .date_naive()
                .and_hms_opt(0, 0, 0)
                .and_then(|midnight| midnight.and_local_timezone(timezone).earliest())
                .map(|midnight| midnight.timestamp())
                .unwrap_or(0);
            (today, start)
        }
        None => {
            let now = Local::now();
            let today = now.format("%Y-%m-%d").to_string();
            let start = now
                .date_naive()
                .and_hms_opt(0, 0, 0)
                .and_then(|midnight| midnight.and_local_timezone(Local).earliest())
                .map(|midnight| midnight.timestamp())
                .unwrap_or(0);
            (today, start)
        }
    }
}

pub fn sorted_models(totals: HashMap<String, u64>) -> Vec<ModelUsage> {
    let mut models: Vec<ModelUsage> = totals
        .into_iter()
        .map(|(model, tokens)| ModelUsage { model, tokens })
        .collect();
    models.sort_by(|left, right| {
        right
            .tokens
            .cmp(&left.tokens)
            .then_with(|| left.model.cmp(&right.model))
    });
    models
}

/// Newest session file mtime: < 20 s means working, < 30 min idle, else offline.
fn activity_state(latest: Option<SystemTime>) -> &'static str {
    let Some(age) = latest.and_then(|value| value.elapsed().ok()) else {
        return "offline";
    };
    if age.as_secs() < 20 {
        "working"
    } else if age.as_secs() < 1800 {
        "idle"
    } else {
        "offline"
    }
}

fn epoch(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH)
        .map(|value| value.as_secs() as i64)
        .unwrap_or(0)
}

fn latest_mtime(files: &[(PathBuf, SystemTime, u64)]) -> Option<SystemTime> {
    files.iter().map(|(_, mtime, _)| *mtime).max()
}

fn directory_mtime(path: &Path) -> Option<SystemTime> {
    fs::metadata(path)
        .ok()
        .filter(|metadata| metadata.is_dir())
        .and_then(|metadata| metadata.modified().ok())
}

#[cfg(test)]
fn record_directory_read() {
    DIRECTORY_READS.with(|reads| reads.set(reads.get() + 1));
}

#[cfg(not(test))]
fn record_directory_read() {}

/// Recursively lists *.jsonl files with (mtime, len); a missing root is empty.
fn jsonl_files(root: &Path) -> Vec<(PathBuf, SystemTime, u64)> {
    let mut files = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(directory) = stack.pop() {
        record_directory_read();
        let Ok(entries) = fs::read_dir(&directory) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| name.starts_with('.'))
            {
                continue;
            }
            let Ok(file_type) = entry.file_type() else {
                continue;
            };
            if file_type.is_dir() {
                stack.push(path);
            } else if path
                .extension()
                .is_some_and(|extension| extension == "jsonl")
            {
                if let Ok(metadata) = entry.metadata() {
                    if let Ok(mtime) = metadata.modified() {
                        files.push((path, mtime, metadata.len()));
                    }
                }
            }
        }
    }
    files
}

#[cfg(test)]
mod category_tests {
    use super::*;
    use crate::pricing;

    /// The four Claude usage fields are disjoint, so they double as the split.
    #[test]
    fn claude_lines_keep_their_category_split() {
        let mut messages = ClaudeMessages::new();
        parse_claude_lines(
            &serde_json::json!({
                "timestamp": "1970-01-01T00:20:00.000Z",
                "uuid": "u1",
                "message": {"id": "m1", "model": "claude-opus-5", "usage": {
                    "input_tokens": 10, "output_tokens": 2,
                    "cache_creation_input_tokens": 3, "cache_read_input_tokens": 5}}
            })
            .to_string(),
            &mut messages,
        );
        let message = messages.values().next().unwrap();
        assert_eq!(message.tokens, 20);
        assert_eq!(message.categories["input"], 10);
        assert_eq!(message.categories["output"], 2);
        assert_eq!(message.categories["cache_write"], 3);
        assert_eq!(message.categories["cache_read"], 5);
    }

    /// Categories must sum back to the total, or the two numbers on screen
    /// disagree with each other.
    #[test]
    fn claude_categories_sum_to_the_total() {
        let mut messages = ClaudeMessages::new();
        parse_claude_lines(
            &serde_json::json!({
                "timestamp": "1970-01-01T00:20:00.000Z",
                "uuid": "u1",
                "message": {"id": "m1", "model": "claude-opus-5", "usage": {
                    "input_tokens": 11, "output_tokens": 7,
                    "cache_creation_input_tokens": 3, "cache_read_input_tokens": 5}}
            })
            .to_string(),
            &mut messages,
        );
        let message = messages.values().next().unwrap();
        assert_eq!(message.categories.values().sum::<u64>(), message.tokens);
    }

    /// Codex nests cached inside input and reasoning inside output; the parser
    /// has to subtract the overlap so the categories stay disjoint.
    #[test]
    fn codex_categories_are_disjoint() {
        let parsed = parse_codex_lines(
            &serde_json::json!({
                "timestamp": "1970-01-01T00:20:00.000Z",
                "type": "event_msg",
                "payload": {"model": "gpt-5.6-sol", "type": "token_count", "info": {
                    "total_token_usage": {"input_tokens": 100, "cached_input_tokens": 60,
                        "output_tokens": 40, "reasoning_output_tokens": 10,
                        "total_tokens": 140}}}
            })
            .to_string(),
        );
        let (_, _, tokens, categories) = &parsed.events[0];
        assert_eq!(categories["input"], 40);
        assert_eq!(categories["cache_read"], 60);
        assert_eq!(categories["output"], 30);
        assert_eq!(categories["reasoning"], 10);
        assert_eq!(categories.values().sum::<u64>(), *tokens);
    }

    /// Deltas between events must be per-category, not just the total.
    #[test]
    fn codex_category_deltas_follow_the_cumulative() {
        let first = serde_json::json!({
            "timestamp": "1970-01-01T00:20:00.000Z", "type": "event_msg",
            "payload": {"model": "gpt-5.6-sol", "type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 100, "cached_input_tokens": 0,
                    "output_tokens": 0, "reasoning_output_tokens": 0, "total_tokens": 100}}}
        });
        let second = serde_json::json!({
            "timestamp": "1970-01-01T00:21:00.000Z", "type": "event_msg",
            "payload": {"model": "gpt-5.6-sol", "type": "token_count", "info": {
                "total_token_usage": {"input_tokens": 150, "cached_input_tokens": 0,
                    "output_tokens": 20, "reasoning_output_tokens": 0, "total_tokens": 170}}}
        });
        let parsed = parse_codex_lines(&format!("{first}\n{second}"));
        assert_eq!(parsed.events.len(), 2);
        let (_, _, tokens, categories) = &parsed.events[1];
        assert_eq!(*tokens, 70);
        assert_eq!(categories["input"], 50);
        assert_eq!(categories["output"], 20);
    }

    /// End to end: parsed usage converts to a cost at published rates.
    #[test]
    fn parsed_usage_converts_to_a_cost() {
        let mut messages = ClaudeMessages::new();
        parse_claude_lines(
            &serde_json::json!({
                "timestamp": "1970-01-01T00:20:00.000Z",
                "uuid": "u1",
                "message": {"id": "m1", "model": "claude-opus-5", "usage": {
                    "input_tokens": 1_000_000, "output_tokens": 1_000_000,
                    "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}}
            })
            .to_string(),
            &mut messages,
        );
        let totals = claude_model_category_totals(&messages, None);
        let day = totals.values().next().unwrap();
        // 1M input ($5) + 1M output ($25)
        let result = pricing::total(day, &pricing::built_in());
        assert!((result.cost - 30.0).abs() < 1e-9);
        assert!(result.unpriced.is_empty());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU32, Ordering};

    fn temp_homes() -> (PathBuf, PathBuf) {
        static COUNTER: AtomicU32 = AtomicU32::new(0);
        let unique = format!(
            "elink-tui-sessions-{}-{}",
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::Relaxed)
        );
        let root = std::env::temp_dir().join(unique);
        let claude = root.join("claude");
        let codex = root.join("codex");
        fs::create_dir_all(claude.join("projects/project")).unwrap();
        fs::create_dir_all(codex.join("sessions")).unwrap();
        (claude, codex)
    }

    fn claude_line(id: &str, timestamp: &str, model: &str, tokens: [i64; 4]) -> String {
        serde_json::json!({
            "timestamp": timestamp,
            "uuid": format!("uuid-{id}"),
            "message": {
                "id": id,
                "model": model,
                "usage": {
                    "input_tokens": tokens[0],
                    "output_tokens": tokens[1],
                    "cache_creation_input_tokens": tokens[2],
                    "cache_read_input_tokens": tokens[3],
                }
            }
        })
        .to_string()
    }

    #[test]
    fn claude_parse_sums_dedupes_and_buckets() {
        let text = [
            claude_line(
                "msg-1",
                "2026-07-18T01:00:00Z",
                "claude-sonnet-5",
                [10, 5, 3, 2],
            ),
            // Streaming update of the same message with a larger total wins.
            claude_line(
                "msg-1",
                "2026-07-18T01:00:05Z",
                "claude-sonnet-5",
                [10, 25, 3, 2],
            ),
            // A smaller duplicate must not replace the larger total.
            claude_line(
                "msg-1",
                "2026-07-18T01:00:06Z",
                "claude-sonnet-5",
                [1, 1, 0, 0],
            ),
            claude_line(
                "msg-2",
                "2026-07-18T02:00:00.123Z",
                "claude-fable-5",
                [100, 0, 0, 0],
            ),
            // Zero-token lines are skipped entirely.
            claude_line(
                "msg-3",
                "2026-07-18T03:00:00Z",
                "claude-fable-5",
                [0, 0, 0, 0],
            ),
            "not json".to_string(),
        ]
        .join("\n");
        let mut messages = ClaudeMessages::new();
        parse_claude_lines(&text, &mut messages);
        assert_eq!(messages.len(), 2);
        assert_eq!(messages["msg-1"].tokens, 40);
        assert_eq!(messages["msg-2"].tokens, 100);

        let totals = claude_daily_totals(&messages);
        let day = day_key(messages["msg-1"].timestamp);
        assert_eq!(totals[&day]["claude-sonnet-5"], 40);
        assert_eq!(totals[&day]["claude-fable-5"], 100);
    }

    #[test]
    fn claude_parse_falls_back_to_uuid() {
        let line = serde_json::json!({
            "timestamp": "2026-07-18T01:00:00Z",
            "uuid": "uuid-only",
            "message": {"usage": {"input_tokens": 7}}
        })
        .to_string();
        let mut messages = ClaudeMessages::new();
        parse_claude_lines(&line, &mut messages);
        assert_eq!(messages["uuid-only"].tokens, 7);
        assert_eq!(messages["uuid-only"].model, "unknown");
    }

    fn codex_token_count(timestamp: &str, cumulative: i64, last: Option<i64>) -> String {
        let mut info = serde_json::json!({
            "total_token_usage": {"total_tokens": cumulative}
        });
        if let Some(last) = last {
            info["last_token_usage"] = serde_json::json!({"total_tokens": last});
        }
        serde_json::json!({
            "timestamp": timestamp,
            "payload": {"type": "token_count", "info": info}
        })
        .to_string()
    }

    #[test]
    fn codex_delta_rules() {
        let model_line = serde_json::json!({
            "timestamp": "2026-07-18T01:00:00Z",
            "payload": {"type": "turn_context", "model": "gpt-5.6-terra"}
        })
        .to_string();
        let text = [
            model_line,
            // First event without last_token_usage: cumulative itself.
            codex_token_count("2026-07-18T01:00:01Z", 100, None),
            // last_token_usage preferred over the diff.
            codex_token_count("2026-07-18T01:00:02Z", 180, Some(50)),
            // Unchanged cumulative means 0 even when last is present.
            codex_token_count("2026-07-18T01:00:03Z", 180, Some(999)),
            // No last_token_usage: cumulative diff fallback.
            codex_token_count("2026-07-18T01:00:04Z", 200, None),
        ]
        .join("\n");
        let parsed = parse_codex_lines(&text);
        let tokens: Vec<u64> = parsed.events.iter().map(|event| event.2).collect();
        assert_eq!(tokens, vec![100, 50, 20]);
        assert!(parsed.events.iter().all(|event| event.1 == "gpt-5.6-terra"));
    }

    #[test]
    fn codex_pre_declaration_events_use_first_declared_model() {
        let text = [
            // token_count before any model declaration (subagent pattern).
            codex_token_count("2026-07-18T01:00:00Z", 40, None),
            serde_json::json!({
                "timestamp": "2026-07-18T01:00:01Z",
                "payload": {"type": "turn_context", "model": "gpt-5.6-luna"}
            })
            .to_string(),
            codex_token_count("2026-07-18T01:00:02Z", 60, Some(20)),
        ]
        .join("\n");
        let parsed = parse_codex_lines(&text);
        assert_eq!(parsed.events[0].1, "gpt-5.6-luna");
        assert_eq!(parsed.events[1].1, "gpt-5.6-luna");
    }

    #[test]
    fn codex_model_less_file_is_unknown() {
        let parsed = parse_codex_lines(&codex_token_count("2026-07-18T01:00:00Z", 40, None));
        assert_eq!(parsed.events[0].1, "unknown");
    }

    #[test]
    fn codex_keeps_latest_rate_limits() {
        let with_limits = |timestamp: &str, percent: f64| {
            serde_json::json!({
                "timestamp": timestamp,
                "payload": {
                    "type": "token_count",
                    "info": {"total_token_usage": {"total_tokens": 1}},
                    "rate_limits": {"primary": {"used_percent": percent}}
                }
            })
            .to_string()
        };
        let text = [
            with_limits("2026-07-18T01:00:00Z", 10.0),
            with_limits("2026-07-18T02:00:00Z", 20.0),
        ]
        .join("\n");
        let parsed = parse_codex_lines(&text);
        let (timestamp, limits) = parsed.rate_limits.unwrap();
        assert_eq!(timestamp, "2026-07-18T02:00:00Z");
        assert_eq!(limits["primary"]["used_percent"].as_f64(), Some(20.0));
    }

    #[test]
    fn sorts_models_by_tokens_then_name() {
        let totals = HashMap::from([
            ("b-model".to_string(), 10u64),
            ("a-model".to_string(), 10u64),
            ("c-model".to_string(), 99u64),
        ]);
        let sorted = sorted_models(totals);
        let names: Vec<&str> = sorted.iter().map(|value| value.model.as_str()).collect();
        assert_eq!(names, vec!["c-model", "a-model", "b-model"]);
    }

    #[test]
    fn repeated_scan_reuses_directory_index_and_refreshes_known_files() {
        let (claude, codex) = temp_homes();
        let session = claude.join("projects/project/session.jsonl");
        let timestamp = chrono::Utc::now().to_rfc3339();
        fs::write(
            &session,
            claude_line("msg", &timestamp, "claude-test", [10, 0, 0, 0]),
        )
        .unwrap();
        let mut scanner = SessionScanner::new(&claude, &codex);

        DIRECTORY_READS.with(|reads| reads.set(0));
        let first = scanner.scan();
        let reads_after_first = DIRECTORY_READS.with(|reads| reads.get());
        assert_eq!(first.claude.tokens_today, 10);

        fs::write(
            &session,
            claude_line("msg", &timestamp, "claude-test", [25, 0, 0, 0]),
        )
        .unwrap();
        let second = scanner.scan();

        assert_eq!(second.claude.tokens_today, 25);
        assert_eq!(DIRECTORY_READS.with(|reads| reads.get()), reads_after_first);

        scanner.claude_files.last_full_refresh = Some(Instant::now() - FULL_INDEX_REFRESH_INTERVAL);
        scanner.codex_files.last_full_refresh = Some(Instant::now() - FULL_INDEX_REFRESH_INTERVAL);
        scanner.scan();
        assert!(DIRECTORY_READS.with(|reads| reads.get()) > reads_after_first);
    }

    #[test]
    fn directory_change_discovers_new_session_file() {
        let (claude, codex) = temp_homes();
        let project = claude.join("projects/project");
        let timestamp = chrono::Utc::now().to_rfc3339();
        fs::write(
            project.join("first.jsonl"),
            claude_line("first", &timestamp, "claude-test", [10, 0, 0, 0]),
        )
        .unwrap();
        let mut scanner = SessionScanner::new(&claude, &codex);

        DIRECTORY_READS.with(|reads| reads.set(0));
        assert_eq!(scanner.scan().claude.tokens_today, 10);
        let reads_after_first = DIRECTORY_READS.with(|reads| reads.get());
        fs::write(
            project.join("second.jsonl"),
            claude_line("second", &timestamp, "claude-test", [20, 0, 0, 0]),
        )
        .unwrap();
        if scanner.claude_files.directories[&project] == directory_mtime(&project) {
            // Keep the test deterministic on filesystems with coarse mtimes.
            scanner
                .claude_files
                .directories
                .insert(project.clone(), Some(UNIX_EPOCH));
        }

        let outcome = scanner.scan();

        assert_eq!(outcome.claude.tokens_today, 30);
        assert!(DIRECTORY_READS.with(|reads| reads.get()) > reads_after_first);
    }

    #[test]
    fn full_rebuild_reparses_file_when_len_and_mtime_match_cached_entry() {
        let (claude, codex) = temp_homes();
        let session = claude.join("projects/project/session.jsonl");
        let timestamp = chrono::Utc::now().to_rfc3339();
        let original = claude_line("msg", &timestamp, "claude-test", [10, 0, 0, 0]);
        let replacement = claude_line("msg", &timestamp, "claude-test", [25, 0, 0, 0]);
        assert_eq!(original.len(), replacement.len());
        fs::write(&session, original).unwrap();
        let mut scanner = SessionScanner::new(&claude, &codex);
        assert_eq!(scanner.scan().claude.tokens_today, 10);

        fs::write(&session, replacement).unwrap();
        let metadata = fs::metadata(&session).unwrap();
        let cached = scanner.claude_cache.get_mut(&session).unwrap();
        cached.mtime = metadata.modified().unwrap();
        cached.len = metadata.len();
        scanner.claude_files.last_full_refresh = Some(Instant::now() - FULL_INDEX_REFRESH_INTERVAL);

        assert_eq!(scanner.scan().claude.tokens_today, 25);
    }

    #[test]
    fn scanner_without_gemini_home_skips_the_gemini_scan() {
        let (claude, codex) = temp_homes();
        assert!(SessionScanner::new(&claude, &codex).gemini_root.is_none());
        let gemini = claude.parent().unwrap().join("gemini");
        let scanner = SessionScanner::new_with_gemini_in(&claude, &codex, &gemini, None);
        assert_eq!(scanner.gemini_root, Some(gemini.join("tmp")));
    }

    #[test]
    fn gemini_jsonl_operation_log_counts_every_message_once() {
        let msg = |id: &str, output: u64| {
            format!(
                r#"{{"id":"{id}","timestamp":"2026-11-25T02:00:00Z","type":"gemini","model":"gemini-3.5-pro","content":"x","tokens":{{"input":10,"output":{output},"total":{}}}}}"#,
                10 + output
            )
        };
        let text = [
            r#"{"sessionId":"s","projectHash":"h","startTime":"2026-11-25T01:59:00Z","kind":"main"}"#.to_string(),
            // `$set.messages` replaces the list; m1 appears again below.
            format!(r#"{{"$set":{{"messages":[{}],"lastUpdated":"2026-11-25T02:00:00Z"}}}}"#, msg("m1", 5)),
            msg("m1", 5),
            msg("m2", 7),
            r#"{"$patch":{"id":"m2","content":"y"}}"#.to_string(),
            // m2 was rewound away, but its tokens were already spent.
            r#"{"$rewindTo":"m2"}"#.to_string(),
            r#"{"$set":5}"#.to_string(),
        ]
        .join("\n");
        let events = parse_gemini_file(&text);
        let totals: Vec<u64> = events.iter().map(|event| event.2).collect();
        assert_eq!(totals, vec![15, 17]);
        assert!(events.iter().all(|event| event.1 == "gemini-3.5-pro"));
    }

    #[test]
    fn normalize_gemini_model_strips_stacked_suffixes() {
        assert_eq!(
            normalize_gemini_model("gemini-4-hydrogen-tiered-high"),
            "gemini-4-hydrogen"
        );
        assert_eq!(
            normalize_gemini_model("gemini-helium-tiered-medium"),
            "gemini-helium"
        );
        assert_eq!(
            normalize_gemini_model("gemini-4-carbon-xhigh"),
            "gemini-4-carbon"
        );
    }
}
