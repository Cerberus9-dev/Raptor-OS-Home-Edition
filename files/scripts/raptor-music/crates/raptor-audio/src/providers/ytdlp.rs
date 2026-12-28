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
/// override first (used by tests and for power users who ship a custom
/// binary), then user-installed locations (which may carry a newer release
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

/// Parses a yt-dlp version string like "2026.12.06" into (year, month, day).
fn parse_ytdlp_version(version: &str) -> Option<(u32, u32, u32)> {
    let parts: Vec<&str> = version.split('.').collect();
    if parts.len() != 3 {
        return None;
    }
    let y = parts[0].parse().ok()?;
    let m = parts[1].parse().ok()?;
    let d = parts[2].parse().ok()?;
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
    // Fedora's yt-dlp package does not ship yt-dlp-ejs, and since the
    // 2025.11 YouTube changes a JavaScript runtime is required for full
    // format support. Node is packaged, so point yt-dlp at it and let it
    // fetch the EJS solver component when the local package lacks it.
    match run_ytdlp_once(args, timeout, cancel, true)? {
        (false, _stdout, stderr)
            if stderr.contains("unrecognized arguments")
                || stderr.contains("no such option")
                || stderr.contains("unknown option") =>
        {
            // Keep working on an older distro yt-dlp that predates these
            // flags instead of failing every search.
            run_ytdlp_once(args, timeout, cancel, false)
        }
        other => Ok(other),
    }
}

fn run_ytdlp_once(
    args: &[&str],
    timeout: Duration,
    cancel: &CancelToken,
    modern_flags: bool,
) -> Result<(bool, String, String), String> {
    let binary = resolve_ytdlp_binary();
    let mut command = Command::new(binary);
    if modern_flags {
        // yt-dlp-ejs is installed locally as a Python package by the Raptor
        // Music installer. Asking yt-dlp to download the EJS component from
        // GitHub on every search is slow and fails offline, so only select
        // the local Node runtime here.
        command.args(["--js-runtimes", "node"]);
    }
    if let Some(cookie_file) = saved_youtube_cookie_file() {
        command.arg("--cookies").arg(cookie_file);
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
pub fn download_to_file(
    page_url: &str,
    output_template: &Path,
    cancel: &CancelToken,
) -> Result<PathBuf, String> {
    let template = output_template.to_string_lossy().into_owned();
    // A music track should finish in seconds or a minute or two. Cap the
    // download so a stalled stream fails with a clear error instead of
    // leaving the interface on Loading for minutes.
    let (success, stdout, stderr) = run_ytdlp_raw(
        &[
            "--force-overwrites",
            "--print",
            "after_move:filepath",
            "-f",
            DECODABLE_AUDIO_FORMAT,
            // Never let a multi-hour stream fill the cache directory.
            "--max-filesize",
            "512M",
            "--no-playlist",
            "--no-warnings",
            "--no-progress",
            "--socket-timeout",
            "15",
            "-o",
            &template,
            "--",
            page_url,
        ],
        Duration::from_secs(90),
        cancel,
    ).map_err(|error| {
        if error.contains("took too long") {
            "This track's download stalled and was stopped. Check your connection and try again.".to_string()
        } else {
            error
        }
    })?;
    if !success {
        let detail = short_ytdlp_error(&stderr);
        if detail.contains("ffmpeg") {
            return Err("yt-dlp needs ffmpeg to save this track. It ships with the Raptor OS image — update the image and try again.".into());
        }
        if detail.contains("Requested format is not available") {
            return Err("This track's audio is in a format Raptor Music cannot play (Opus/WebM). Try another version of the track.".into());
        }
        return Err(format!("yt-dlp failed: {detail}"));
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_cookie_file_requires_a_real_google_auth_cookie() {
        let path = std::env::temp_dir().join(format!(
            "raptor-ytdlp-cookies-{}.txt",
            std::process::id()
        ));
        std::fs::write(
            &path,
            "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tPREF\tnot-an-account\n",
        )
        .unwrap();
        assert!(!cookie_file_has_auth(&path));

        std::fs::write(
            &path,
            ".youtube.com\tTRUE\t/\tTRUE\t0\tSAPISID\taccount-value\n",
        )
        .unwrap();
        assert!(cookie_file_has_auth(&path));

        std::fs::write(&path, "# only a header\n").unwrap();
        assert!(!cookie_file_has_auth(&path));
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn parses_ytsearch_json_lines_and_skips_bad_rows() {
        let stdout = r#"{"id":"dQw4w9WgXcQ","title":"Never Gonna Give You Up","uploader":"Rick Astley","duration":213}
{"id":"bad id with spaces","title":"Nope"}
{"title":"Missing id"}
{"id":"x9K4v1x2y3z","title":"  ","uploader":"Nobody"}
{"id":"aB3dEfGhIjK","title":"Short Song","channel":"Indie Channel","duration":95.5}
"#;
        let mut hits = Vec::new();
        for line in stdout.lines() {
            let value: Value = serde_json::from_str(line).unwrap();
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
                .filter(|t| !t.is_empty())
            else {
                continue;
            };
            hits.push((id.to_owned(), title.to_owned()));
        }
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].0, "dQw4w9WgXcQ");
        assert_eq!(hits[1].0, "aB3dEfGhIjK");
    }

    #[test]
    fn rejects_video_ids_with_unexpected_characters() {
        assert!(valid_video_id("dQw4w9WgXcQ"));
        assert!(valid_video_id("aB-3_dEfGhIj"));
        assert!(!valid_video_id("bad id"));
        assert!(!valid_video_id("bad/id"));
        assert!(!valid_video_id(""));
        assert!(!valid_video_id("https://www.youtube.com/watch?v=dQw4w9WgXcQ"));
    }

    #[test]
    fn finds_a_finished_download_and_ignores_temporary_files() {
        let dir = std::env::temp_dir().join(format!(
            "raptor-ytdlp-output-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let audio = dir.join("audio.m4a");
        std::fs::write(&audio, b"audio").unwrap();
        std::fs::write(dir.join("audio.m4a.part"), b"partial").unwrap();
        std::fs::write(dir.join("audio.m4a.ytdl"), b"metadata").unwrap();

        assert_eq!(
            locate_downloaded_file(&format!("{}\n", audio.display()), &dir),
            Some(audio.clone())
        );
        let fallback = locate_downloaded_file("", &dir).unwrap();
        assert_eq!(fallback.file_name().unwrap(), "audio.m4a");

        let empty = dir.join("empty");
        std::fs::create_dir_all(&empty).unwrap();
        assert_eq!(locate_downloaded_file("", &empty), None);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn drains_child_output_larger_than_one_pipe_buffer() {
        let child = Command::new("sh")
            .arg("-c")
            .arg("i=0; while [ $i -lt 4000 ]; do echo '0123456789012345678901234567890123456789'; i=$((i+1)); done")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("test shell starts");
        let (success, stdout, _) =
            collect_process_output(child, Duration::from_secs(10), &CancelToken::new())
                .expect("large output is collected");
        assert!(success);
        assert!(stdout.len() > 100_000, "collected {} bytes", stdout.len());
    }

    #[test]
    fn a_cancelled_process_is_killed_immediately() {
        let child = Command::new("sh")
            .arg("-c")
            .arg("sleep 30")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .expect("test shell starts");
        let cancel = CancelToken::new();
        let canceller = cancel.clone();
        let started = Instant::now();
        let handle = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(80));
            canceller.cancel();
        });
        let result = collect_process_output(child, Duration::from_secs(20), &cancel);
        let _ = handle.join();
        assert_eq!(result.unwrap_err(), CANCELLED_MESSAGE);
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "cancellation waited {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn dependency_report_is_self_consistent() {
        let deps = check_media_dependencies();
        assert_eq!(deps.ok(), deps.missing.is_empty());
        if deps.ok() {
            assert!(deps.summary().contains("OK"));
        } else {
            assert!(deps.summary().contains("incomplete"));
            for item in &deps.missing {
                let base = item.split(' ').next().unwrap_or(item);
                assert!(deps.summary().to_lowercase().contains(&base.to_lowercase()),
                    "summary should mention {base}: {}", deps.summary());
            }
        }
    }

    #[test]
    fn direct_audio_host_allowlist_rejects_other_hosts() {
        assert!(check_direct_audio_host(
            "https://rr1---sn-abc123.googlevideo.com/videoplayback?expire=1",
            &["googlevideo.com"]
        )
        .is_ok());
        assert!(check_direct_audio_host(
            "https://cf-media.sndcdn.com/media/123.mp3",
            &["sndcdn.com"]
        )
        .is_ok());
        assert!(
            check_direct_audio_host("https://example.com/track.mp3", &["googlevideo.com"]).is_err()
        );
        assert!(check_direct_audio_host(
            "http://rr1.googlevideo.com/videoplayback",
            &["googlevideo.com"]
        )
        .is_err());
        assert!(check_direct_audio_host(
            "https://googlevideo.com.evil.example/track",
            &["googlevideo.com"]
        )
        .is_err());
    }
}
