//! Small wrapper around the `yt-dlp` command-line tool.
//!
//! yt-dlp is how Raptor Music searches YouTube and resolves YouTube,
//! SoundCloud and Bandcamp pages into audio. The binary ships with the
//! Raptor OS image (see `recipes/recipe.yml`).
//!
//! Every call runs on a worker thread, never on the UI thread. Each process
//! is bounded by a timeout and by the caller's cancellation token so a stuck
//! helper cannot hang a search or keep downloading after the listener has
//! moved to another track.

use crate::cancel::{CancelToken, CANCELLED_MESSAGE};
use serde_json::Value;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

/// Formats the bundled Symphonia build can decode. Opus/WebM is left out on
/// purpose: selecting it would produce a file the native decoder cannot play.
const DECODABLE_AUDIO_FORMAT: &str =
    "bestaudio[ext=m4a]/bestaudio[ext=mp3]/bestaudio[acodec=aac]/bestaudio[acodec=mp3]/bestaudio[acodec=flac]/bestaudio[acodec=vorbis]";

/// A single video hit from a `ytsearch` query.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct YtSearchHit {
    pub id: String,
    pub title: String,
    pub uploader: String,
    pub duration_secs: Option<u64>,
}

/// The private YouTube Music session written by the desktop sign-in window.
/// Keeping the path rule here means every yt-dlp call (search, direct audio,
/// downloads) automatically uses the connected account. A missing or empty
/// file changes nothing and keeps the old signed-out behavior.
fn saved_youtube_cookie_file() -> Option<PathBuf> {
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local").join("share"))
        })?;
    let path = base.join("raptor-music").join("youtube-cookies.txt");
    let usable = path.is_file()
        && std::fs::metadata(&path)
            .map(|metadata| metadata.len() > 0)
            .unwrap_or(false);
    // An earlier sign-in could detect the generic signed-out avatar and save
    // a cookie file with no account session. Passing that file to yt-dlp makes
    // every search and download fail, so ignore it until a real auth cookie
    // exists. Signing in again overwrites the file.
    let has_auth = usable && cookie_file_has_auth(&path);
    has_auth.then_some(path)
}

/// Netscape cookie rows are tab-separated; the account cookies Google sets
/// after login are the only reliable proof that a saved session is usable.
fn cookie_file_has_auth(path: &Path) -> bool {
    let Ok(contents) = std::fs::read_to_string(path) else {
        return false;
    };
    contents.lines().any(|line| {
        if line.starts_with('#') || line.trim().is_empty() {
            return false;
        }
        let mut fields = line.split('\t');
        let _domain = fields.next();
        let _include_subdomains = fields.next();
        let _path = fields.next();
        let _secure = fields.next();
        let _expiry = fields.next();
        let Some(name) = fields.next() else {
            return false;
        };
        let Some(value) = fields.next() else {
            return false;
        };
        matches!(
            name,
            "SAPISID"
                | "__Secure-3PAPISID"
                | "__Secure-1PAPISID"
                | "APISID"
                | "SID"
                | "HSID"
                | "SSID"
        ) && !value.trim().is_empty()
    })
}

fn ytdlp_missing(error: &std::io::Error) -> String {
    if error.kind() == std::io::ErrorKind::NotFound {
        "yt-dlp is not installed. It ships with the Raptor OS image — update the image and try again. A newer binary can also be placed at ~/.local/bin/yt-dlp, /usr/local/bin/yt-dlp or /opt/yt-dlp/yt-dlp.".to_string()
    } else {
        format!("Could not run yt-dlp: {error}")
    }
}

/// The minimum yt-dlp release that handles YouTube's 2026-11-23 player change.
const MIN_YTDLP_VERSION: &str = "2026.11.23";

/// Finds the best available yt-dlp binary: an explicit `RAPTOR_YTDLP`
/// override first (for power users who ship a custom binary), then
/// user-installed locations (which may carry a newer release
/// than the distro package), then PATH. Returns the path to use, falling back
/// to "yt-dlp" on PATH.
fn resolve_ytdlp_binary() -> String {
    if let Some(override_path) = std::env::var("RAPTOR_YTDLP").ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
    {
        return override_path;
    }
    let home = std::env::var("HOME").unwrap_or_default();
    let candidates = [
        format!("{home}/.local/bin/yt-dlp"),
        "/usr/local/bin/yt-dlp".to_string(),
        "/opt/yt-dlp/yt-dlp".to_string(),
    ];
    for candidate in &candidates {
        if Path::new(candidate).is_file() {
            return candidate.clone();
        }
    }
    "yt-dlp".to_string()
}

/// Parses a yt-dlp version string like "2026.12.06" or a nightly such as
/// "2026.12.06.123456" into (year, month, day). Nightly builds only add a
/// fourth component, so only the first three are compared.
fn parse_ytdlp_version(version: &str) -> Option<(u32, u32, u32)> {
    let mut parts = version.trim().trim_start_matches('v').split('.');
    let y = parts.next()?.parse().ok()?;
    let m = parts.next()?.parse().ok()?;
    let day_text = parts.next()?;
    let day_digits: String = day_text
        .chars()
        .take_while(|ch| ch.is_ascii_digit())
        .collect();
    let d = day_digits.parse().ok()?;
    Some((y, m, d))
}

/// Returns a warning message when the yt-dlp binary is older than the minimum
/// version needed for YouTube's current player.
fn ytdlp_version_warning(binary: &str) -> Option<String> {
    let output = Command::new(binary).arg("--version").output().ok()?;
    if !output.status.success() {
        return None;
    }
    let version = String::from_utf8_lossy(&output.stdout).trim().to_string();
    let (y, m, d) = parse_ytdlp_version(&version)?;
    let min: Vec<&str> = MIN_YTDLP_VERSION.split('.').collect();
    let (my, mm, md) = (
        min[0].parse().unwrap_or(0),
        min[1].parse().unwrap_or(0),
        min[2].parse().unwrap_or(0),
    );
    if (y, m, d) < (my, mm, md) {
        Some(format!(
            "yt-dlp {version} is older than {MIN_YTDLP_VERSION} and may not work with YouTube's current player. Update yt-dlp or install a newer binary at ~/.local/bin/yt-dlp."
        ))
    } else {
        None
    }
}

/// Warns once if the resolved yt-dlp binary is too old. Printed to stderr so
/// it shows in logs and the journal; does not block playback.
fn ytdlp_version_check() {
    static WARNED: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    if WARNED.set(()).is_err() {
        return;
    }
    let binary = resolve_ytdlp_binary();
    if let Some(warning) = ytdlp_version_warning(&binary) {
        eprintln!("Raptor Music: {warning}");
    }
}

/// Result of a best-effort check for the external tools YouTube/SoundCloud
/// playback depends on. This is a preflight hint, not a guarantee: a tool can
/// be present but still fail at use time (network, bot checks, format changes).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MediaDependencies {
    pub ytdlp_present: bool,
    pub ytdlp_version: Option<String>,
    pub ytdlp_sufficient: bool,
    pub node_present: bool,
    pub ffmpeg_present: bool,
    pub missing: Vec<&'static str>,
}

impl MediaDependencies {
    /// True when yt-dlp is new enough and Node + FFmpeg are available. YouTube
    /// audio resolution needs all three (yt-dlp orchestrates, Node runs its
    /// JS/EJS solver, FFmpeg remuxes HLS/Opus).
    pub fn ok(&self) -> bool {
        self.ytdlp_present && self.ytdlp_sufficient && self.node_present && self.ffmpeg_present
    }

    /// A single human-readable summary suitable for logs or a UI message.
    pub fn summary(&self) -> String {
        if self.ok() {
            return "Media dependencies OK (yt-dlp, Node.js, ffmpeg).".to_string();
        }
        let mut parts = Vec::new();
        if !self.ytdlp_present {
            parts.push("yt-dlp not found");
        } else if !self.ytdlp_sufficient {
            parts.push("yt-dlp is too old");
        }
        if !self.node_present {
            parts.push("Node.js not found (yt-dlp needs it for YouTube)");
        }
        if !self.ffmpeg_present {
            parts.push("ffmpeg not found (yt-dlp needs it to remux audio)");
        }
        format!("Media dependencies incomplete: {}.", parts.join("; "))
    }
}

/// Runs a tool and returns its stdout on success, or None if it is missing,
/// fails, or exceeds `timeout`. The child is killed on timeout so a hung probe
/// cannot block the caller.
fn probe_command(binary: &str, args: &[&str], timeout: Duration) -> Option<String> {
    let mut child = Command::new(binary).args(args).stdin(Stdio::null())
        .stdout(Stdio::piped()).stderr(Stdio::null()).spawn().ok()?;
    let start = Instant::now();
    let status = loop {
        match child.try_wait().ok()? {
            Some(status) => break status,
            None => {
                if start.elapsed() >= timeout {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    };
    if !status.success() {
        return None;
    }
    let output = child.wait_with_output().ok()?;
    Some(String::from_utf8_lossy(&output.stdout).trim().to_string())
}

/// Best-effort detection of the external tools YouTube/SoundCloud playback
/// needs. Never fails hard: it reports what is missing so callers can show a
/// precise error instead of a generic playback failure.
pub fn check_media_dependencies() -> MediaDependencies {
    let ytdlp = resolve_ytdlp_binary();
    let ytdlp_version = probe_command(&ytdlp, &["--version"], Duration::from_secs(10));
    let ytdlp_present = ytdlp_version.is_some();
    let ytdlp_sufficient = ytdlp_version
        .as_deref()
        .and_then(parse_ytdlp_version)
        .map(|(y, m, d)| {
            let (min_y, min_m, min_d) = parse_ytdlp_version(MIN_YTDLP_VERSION).unwrap_or((2026, 11, 23));
            (y, m, d) >= (min_y, min_m, min_d)
        })
        .unwrap_or(false);
    let node_present = probe_command("node", &["--version"], Duration::from_secs(10)).is_some();
    let ffmpeg_present = probe_command("ffmpeg", &["-version"], Duration::from_secs(10)).is_some();

    let mut missing = Vec::new();
    if !ytdlp_present {
        missing.push("yt-dlp");
    } else if !ytdlp_sufficient {
        missing.push("yt-dlp (too old)");
    }
    if !node_present {
        missing.push("node");
    }
    if !ffmpeg_present {
        missing.push("ffmpeg");
    }

    MediaDependencies { ytdlp_present, ytdlp_version, ytdlp_sufficient, node_present, ffmpeg_present, missing }
}

/// True when `binary` is found on PATH. Used to choose JavaScript runtimes
/// that yt-dlp can actually start instead of assuming one specific binary.
fn executable_on_path(binary: &str) -> bool {
    let Some(path) = std::env::var_os("PATH") else {
        return false;
    };
    std::env::split_paths(&path).any(|directory| directory.join(binary).is_file())
}

/// Arguments that enable every JavaScript runtime installed on this system.
/// yt-dlp enables only Deno by default; Raptor OS ships Node.js, so it has to
/// be named explicitly or YouTube's player challenge cannot be solved. The
/// list is cached once because PATH does not change while the app runs.
fn js_runtime_args() -> Vec<&'static str> {
    static RUNTIMES: std::sync::OnceLock<Vec<&'static str>> = std::sync::OnceLock::new();
    RUNTIMES
        .get_or_init(|| {
            let mut args = Vec::new();
            for (runtime, binary) in [
                ("node", "node"),
                ("deno", "deno"),
                ("bun", "bun"),
                ("quickjs", "qjs"),
            ] {
                if executable_on_path(binary) {
                    args.push("--js-runtimes");
                    args.push(runtime);
                }
            }
            args
        })
        .clone()
}

/// Runs yt-dlp with the given arguments and returns success, standard output
/// and error output. The process is killed if it runs longer than the timeout
/// or the cancellation token is triggered.
fn run_ytdlp_raw(
    args: &[&str],
    timeout: Duration,
    cancel: &CancelToken,
) -> Result<(bool, String, String), String> {
    ytdlp_version_check();
    cancel.check()?;
    let had_cookies = saved_youtube_cookie_file().is_some();
    // Fedora's distro yt-dlp package does not always ship the EJS solver,
    // and since the 2025.11 YouTube changes a JavaScript runtime is required
    // for full format support. Raptor OS installs yt-dlp-ejs locally and
    // packages Node.js; enable every runtime that is actually present.
    let mut result = run_ytdlp_once(args, timeout, cancel, true, had_cookies)?;
    if !result.0
        && (result.2.contains("unrecognized arguments")
            || result.2.contains("no such option")
            || result.2.contains("unknown option"))
    {
        // Keep working on an older distro yt-dlp that predates these flags
        // instead of failing every search.
        result = run_ytdlp_once(args, timeout, cancel, false, had_cookies)?;
    }
    // A saved YouTube session with expired or revoked cookies can make every
    // search and download fail with a sign-in or bot check. Retry once as a
    // signed-out listener so playback never depends on a stale sign-in.
    if !result.0 && had_cookies && !cancel.is_cancelled() {
        let retry = run_ytdlp_once(args, timeout, cancel, true, false)?;
        if retry.0 {
            return Ok(retry);
        }
    }
    Ok(result)
}

fn run_ytdlp_once(
    args: &[&str],
    timeout: Duration,
    cancel: &CancelToken,
    modern_flags: bool,
    use_cookies: bool,
) -> Result<(bool, String, String), String> {
    let binary = resolve_ytdlp_binary();
    let mut command = Command::new(binary);
    if modern_flags {
        // yt-dlp-ejs is installed locally as a Python package by the Raptor
        // Music installer. Asking yt-dlp to download the EJS component from
        // GitHub on every search is slow and fails offline, so only select
        // locally installed runtimes here.
        command.args(js_runtime_args());
    }
    if use_cookies {
        if let Some(cookie_file) = saved_youtube_cookie_file() {
            command.arg("--cookies").arg(cookie_file);
        }
    }
    let child = command
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| ytdlp_missing(&error))?;
    collect_process_output(child, timeout, cancel)
}

/// Waits for a child process while draining both output pipes on worker
/// threads. Reading only after the child exits deadlocks as soon as yt-dlp
/// writes more than one pipe buffer (search JSON, download progress).
/// Cancellation and the timeout both kill the child immediately.
fn collect_process_output(
    mut child: Child,
    timeout: Duration,
    cancel: &CancelToken,
) -> Result<(bool, String, String), String> {
    let stdout_reader = child.stdout.take().map(|mut pipe| {
        std::thread::spawn(move || {
            let mut buffer = String::new();
            let _ = pipe.read_to_string(&mut buffer);
            buffer
        })
    });
    let stderr_reader = child.stderr.take().map(|mut pipe| {
        std::thread::spawn(move || {
            let mut buffer = String::new();
            let _ = pipe.read_to_string(&mut buffer);
            buffer
        })
    });

    let started = Instant::now();
    let status = loop {
        match child
            .try_wait()
            .map_err(|error| format!("Could not watch yt-dlp: {error}"))?
        {
            Some(status) => break status,
            None => {
                let stopped_reason = if cancel.is_cancelled() {
                    Some(CANCELLED_MESSAGE)
                } else if started.elapsed() > timeout {
                    Some("yt-dlp took too long and was stopped")
                } else {
                    None
                };
                if let Some(reason) = stopped_reason {
                    let _ = child.kill();
                    let _ = child.wait();
                    // Do not wait for the pipe readers here. A shell or helper
                    // process started by yt-dlp can inherit the pipes and keep
                    // them open after the direct child is killed; waiting on
                    // the readers would delay cancellation until that process
                    // exits. Dropping the handles detaches the readers, which
                    // end on their own when the pipes close.
                    drop(stdout_reader);
                    drop(stderr_reader);
                    return Err(reason.to_string());
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        }
    };

    let stdout = stdout_reader
        .and_then(|reader| reader.join().ok())
        .unwrap_or_default();
    let stderr = stderr_reader
        .and_then(|reader| reader.join().ok())
        .unwrap_or_default();
    Ok((status.success(), stdout, stderr))
}

fn short_ytdlp_error(stderr: &str) -> String {
    let detail = stderr
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .take(5)
        .collect::<Vec<_>>()
        .join(" | ")
        .chars()
        .take(500)
        .collect::<String>();
    if detail.is_empty() {
        "yt-dlp failed without an error message".into()
    } else {
        detail
    }
}

/// Runs yt-dlp with the given arguments and returns its standard output.
fn run_ytdlp(args: &[&str], timeout: Duration, cancel: &CancelToken) -> Result<String, String> {
    let (success, stdout, stderr) = run_ytdlp_raw(args, timeout, cancel)?;
    if !success {
        return Err(format!("yt-dlp failed: {}", short_ytdlp_error(&stderr)));
    }
    Ok(stdout)
}

/// Runs one complete download attempt with the shared base flags and returns
/// yt-dlp's exit status, stdout and stderr. Timeout errors become a clear
/// message instead of a raw process error.
fn run_download_once(
    base_args: &[&str],
    format_args: &[&str],
    template: &str,
    page_url: &str,
    timeout: Duration,
    cancel: &CancelToken,
) -> Result<(bool, String, String), String> {
    let mut args: Vec<&str> = Vec::with_capacity(base_args.len() + format_args.len() + 5);
    args.extend_from_slice(base_args);
    args.extend_from_slice(format_args);
    args.extend_from_slice(&["-o", template, "--", page_url]);
    run_ytdlp_raw(&args, timeout, cancel).map_err(|error| {
        if error.contains("took too long") {
            "This track's download stalled and was stopped. Check your connection and try again.".to_string()
        } else {
            error
        }
    })
}

fn format_unavailable(stderr: &str) -> bool {
    let lower = stderr.to_ascii_lowercase();
    lower.contains("requested format is not available")
        || lower.contains("no video formats found")
        || lower.contains("no such format")
}

/// Turns yt-dlp's technical stderr into a short, actionable playback error.
fn download_error_message(stderr: &str) -> String {
    let detail = short_ytdlp_error(stderr);
    let lower = detail.to_ascii_lowercase();
    if lower.contains("ffmpeg") {
        return "yt-dlp needs ffmpeg to save this track. It ships with the Raptor OS image — update the image and try again.".into();
    }
    if lower.contains("requested format is not available") || lower.contains("no video formats found") {
        return "This track has no audio format that Raptor Music can play. Try another version of the track.".into();
    }
    if lower.contains("sign in to confirm") || lower.contains("not a bot") {
        return "YouTube asked for sign-in verification for this track. Connect YouTube in Raptor Music or try another source.".into();
    }
    if lower.contains("video unavailable")
        || lower.contains("private video")
        || lower.contains("members-only")
        || lower.contains("age-restricted")
    {
        return "This track is not available on YouTube (it may be private, removed or restricted). Try another source.".into();
    }
    if lower.contains("javascript runtime")
        || lower.contains("js runtime")
        || lower.contains("ejs")
        || lower.contains("nsig")
        || lower.contains("n challenge")
    {
        return "yt-dlp could not solve YouTube's player challenge. Make sure Node.js is installed (it ships with Raptor OS) and the image is up to date.".into();
    }
    format!("yt-dlp failed: {detail}")
}

/// Lets yt-dlp itself save the audio behind a page to `output_template`.
/// Used when a track cannot be played through a direct stream: YouTube
/// sometimes rejects its own extracted CDN URLs for third-party clients, and
/// HLS playlists need yt-dlp to fetch and remux their segments.
///
/// The caller passes a template such as `.../audio.%(ext)s` and gets back the
/// file yt-dlp actually wrote. `--force-overwrites` is required: without it
/// yt-dlp treats an existing destination as "already downloaded", exits
/// successfully and writes nothing. The destination is always a fresh
/// temporary directory.
///
/// Playable M4A or MP3 audio is preferred. When an upload only offers a
/// codec the native decoder cannot read (for example Opus in WebM), a second
/// attempt lets yt-dlp pick any audio and convert it to AAC in M4A with
/// ffmpeg, so playback never ends on a format-selection error.
pub fn download_to_file(
    page_url: &str,
    output_template: &Path,
    cancel: &CancelToken,
) -> Result<PathBuf, String> {
    let template = output_template.to_string_lossy().into_owned();
    // A music track should finish in seconds or a minute or two. Cap the
    // download so a stalled stream fails with a clear error instead of
    // leaving the interface on Loading for minutes. Never let a multi-hour
    // stream fill the cache directory.
    let base_args = [
        "--force-overwrites",
        "--print",
        "after_move:filepath",
        "--max-filesize",
        "512M",
        "--no-playlist",
        "--no-warnings",
        "--no-progress",
        "--socket-timeout",
        "15",
    ];
    let direct_format = ["-f", DECODABLE_AUDIO_FORMAT];
    let (mut success, mut stdout, mut stderr) = run_download_once(
        &base_args,
        &direct_format,
        &template,
        page_url,
        Duration::from_secs(90),
        cancel,
    )?;
    if !success && format_unavailable(&stderr) {
        let convert_format = [
            "-f",
            "bestaudio/best",
            "--extract-audio",
            "--audio-format",
            "m4a",
            "--audio-quality",
            "0",
        ];
        let retry = run_download_once(
            &base_args,
            &convert_format,
            &template,
            page_url,
            Duration::from_secs(180),
            cancel,
        )?;
        success = retry.0;
        stdout = retry.1;
        stderr = retry.2;
    }
    if !success {
        return Err(download_error_message(&stderr));
    }
    let directory = output_template.parent().unwrap_or_else(|| Path::new("."));
    locate_downloaded_file(&stdout, directory)
        .ok_or_else(|| "yt-dlp finished without saving an audio file".to_string())
}

/// Find the file yt-dlp wrote. `--print after_move:filepath` gives the exact
/// path after any remux; if an older yt-dlp stays quiet, the playable file
/// left in the directory is used instead. Temporary yt-dlp files (`.part`,
/// `.ytdl`, `.temp`) are never treated as audio.
fn locate_downloaded_file(stdout: &str, directory: &Path) -> Option<PathBuf> {
    let printed = stdout
        .lines()
        .rev()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(PathBuf::from)
        .find(|path| path.is_file());
    if printed.is_some() {
        return printed;
    }
    let mut candidates = std::fs::read_dir(directory)
        .ok()?
        .filter_map(|entry| entry.ok())
        .map(|entry| entry.path())
        .filter(|path| path.is_file())
        .filter(|path| {
            path.extension()
                .and_then(|value| value.to_str())
                .map(|value| value != "part" && value != "ytdl" && value != "temp")
                .unwrap_or(false)
        })
        .collect::<Vec<_>>();
    candidates.sort();
    candidates.pop()
}

fn valid_video_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

/// Searches YouTube for videos matching `query` and returns up to `limit`
/// hits in the order YouTube ranked them.
pub fn search_video_ids(query: &str, limit: usize) -> Result<Vec<YtSearchHit>, String> {
    search_video_ids_page(query, 0, limit.clamp(1, 50) as u32, None)
}

/// Returns one page of YouTube search hits. yt-dlp's search prefix always
/// starts at rank 1, so a later page asks for `offset + limit` entries and
/// skips the rows already returned. The desktop bounds the number of pages
/// it requests so this skip cost stays small. The optional cancellation
/// token stops yt-dlp when the user has already typed a newer query.
pub fn search_video_ids_page(
    query: &str,
    offset: u32,
    limit: u32,
    cancel: Option<&CancelToken>,
) -> Result<Vec<YtSearchHit>, String> {
    let query = query.trim();
    if query.is_empty() {
        return Ok(Vec::new());
    }
    if cancel.is_some_and(CancelToken::is_cancelled) {
        return Err(CANCELLED_MESSAGE.to_string());
    }
    let offset = offset as usize;
    let limit = (limit as usize).clamp(1, 20);
    let requested = offset.saturating_add(limit).clamp(1, 60);
    let target = format!("ytsearch{requested}:{query}");
    let owned_cancel;
    let cancel = match cancel {
        Some(cancel) => cancel,
        None => {
            owned_cancel = CancelToken::new();
            &owned_cancel
        }
    };
    let stdout = run_ytdlp(
        &[
            "--dump-json",
            "--no-playlist",
            "--flat-playlist",
            "--no-warnings",
            "--socket-timeout",
            "10",
            &target,
        ],
        // Search is interactive: 20 seconds is already a long time to wait.
        Duration::from_secs(20),
        cancel,
    )?;
    let mut hits = Vec::new();
    for line in stdout.lines() {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let value: Value = match serde_json::from_str(line) {
            Ok(value) => value,
            Err(_) => continue,
        };
        let Some(id) = value
            .get("id")
            .and_then(Value::as_str)
            .filter(|id| valid_video_id(id))
        else {
            continue;
        };
        let Some(title) = value
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|title| !title.is_empty())
        else {
            continue;
        };
        let uploader = value
            .get("uploader")
            .or_else(|| value.get("channel"))
            .and_then(Value::as_str)
            .unwrap_or("Unknown channel")
            .to_owned();
        let duration_secs = value
            .get("duration")
            .and_then(Value::as_f64)
            .filter(|seconds| *seconds >= 0.0)
            .map(|seconds| seconds as u64);
        hits.push(YtSearchHit {
            id: id.to_owned(),
            title: title.to_owned(),
            uploader,
            duration_secs,
        });
    }
    Ok(hits.into_iter().skip(offset).take(limit).collect())
}

/// Asks yt-dlp for the direct audio URL behind a public video or track page.
/// The returned URL is only a media address; callers must check its host
/// before fetching anything from it.
pub fn best_audio_url(page_url: &str, cancel: &CancelToken) -> Result<String, String> {
    let stdout = run_ytdlp(
        &[
            "--get-url",
            "-f",
            DECODABLE_AUDIO_FORMAT,
            "--no-playlist",
            "--no-warnings",
            "--socket-timeout",
            "15",
            "--",
            page_url,
        ],
        Duration::from_secs(60),
        cancel,
    )?;
    stdout
        .lines()
        .map(str::trim)
        .find(|line| line.starts_with("https://"))
        .map(str::to_owned)
        .ok_or_else(|| "yt-dlp did not return an audio URL for this track".to_string())
}

/// Makes sure a direct media URL points at one of the expected media hosts.
/// A download helper must never follow a URL yt-dlp handed back to an
/// unexpected host.
pub fn check_direct_audio_host(url: &str, allowed_host_suffixes: &[&str]) -> Result<(), String> {
    let parsed = reqwest::Url::parse(url)
        .map_err(|_| "The audio URL yt-dlp returned is not a valid URL".to_string())?;
    if parsed.scheme() != "https"
        || !parsed.username().is_empty()
        || parsed.password().is_some()
        || parsed.port_or_known_default() != Some(443)
    {
        return Err("The audio URL yt-dlp returned is not a plain HTTPS media URL".into());
    }
    let host = parsed.host_str().unwrap_or_default().to_ascii_lowercase();
    if allowed_host_suffixes
        .iter()
        .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
    {
        Ok(())
    } else {
        Err(format!(
            "The audio URL points at an unexpected host: {host}"
        ))
    }
}
