//! Provider-specific source resolution and buffering.
//!
//! Direct streams are preferred so playback can start after a small probe.
//! When a host rejects range streaming (or the format needs remuxing), the
//! same source can be buffered to a temporary file through yt-dlp or a plain
//! HTTPS download. Every step is cancellable and every temporary file is
//! size-capped and removed when its session ends.

use super::prefetch;
use crate::cancel::CancelToken;
use crate::engine::decoder::AudioDecoder;
use crate::providers::ytdlp;
use raptor_core::models::PlaybackSource;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tempfile::NamedTempFile;

/// Largest progressive stream the native player will open.
pub const MAX_STREAM_BYTES: u64 = 256 * 1024 * 1024;
/// Largest file a fallback download will keep.
pub const MAX_DOWNLOAD_BYTES: u64 = 512 * 1024 * 1024;

/// A source the playback engine knows how to open.
#[derive(Clone)]
pub enum ResolvedAudio {
    /// A file on the local disk. `prefetched` marks a file in the stream
    /// cache; a corrupt cache file is deleted and resolved again.
    LocalFile { path: PathBuf, prefetched: bool },
    /// A public HTTPS media URL that supports range requests.
    HttpStream {
        url: String,
        extension: &'static str,
        allowed_hosts: &'static [&'static str],
    },
    /// A completed audio download kept alive by the session.
    TempFile { file: Arc<NamedTempFile> },
}

impl ResolvedAudio {
    pub fn is_http(&self) -> bool {
        matches!(self, Self::HttpStream { .. })
    }

    pub fn is_prefetched(&self) -> bool {
        matches!(self, Self::LocalFile { prefetched: true, .. })
    }

    pub fn description(&self) -> String {
        match self {
            Self::LocalFile { path, .. } => format!("local file {}", path.display()),
            Self::HttpStream { url, .. } => format!("stream {}", redact_url(url)),
            Self::TempFile { .. } => "downloaded audio".to_string(),
        }
    }
}

fn redact_url(url: &str) -> String {
    match reqwest::Url::parse(url) {
        Ok(parsed) => {
            let host = parsed.host_str().unwrap_or("unknown host");
            format!("{}://{}{}", parsed.scheme(), host, parsed.path())
        }
        Err(_) => "invalid URL".to_string(),
    }
}

/// Why opening a resolved audio source failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpenError {
    /// The operation was cancelled; no user-visible error is needed.
    Cancelled,
    /// A direct stream could not be opened; a complete download may work.
    NeedsFallback(String),
    /// The source cannot be opened at all.
    Fatal(String),
}

/// An opened decoder positioned at the requested start time. `frames_to_skip`
/// accounts for a seek that landed on the nearest packet before the target.
pub struct OpenedDecoder {
    pub decoder: AudioDecoder,
    pub frames_to_skip: u64,
}

/// Per-user cache root shared by stream buffers and the prefetch cache.
pub(super) fn cache_root() -> PathBuf {
    std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
        .unwrap_or_else(std::env::temp_dir)
}

/// Per-user stream buffer directory. Large audio buffers stay out of
/// XDG_RUNTIME_DIR, which is commonly tmpfs, so a long track does not sit in
/// RAM on a low-memory machine.
fn stream_temp_dir() -> PathBuf {
    let stream_dir = cache_root().join("raptor-music").join("streams");
    if std::fs::create_dir_all(&stream_dir).is_ok() {
        stream_dir
    } else {
        std::env::temp_dir()
    }
}

/// Resolves a normalized playback source into something openable. Prefetched
/// downloads are used first so queue transitions start from disk.
pub fn resolve_source(source: &PlaybackSource, cancel: &CancelToken) -> Result<ResolvedAudio, String> {
    cancel.check()?;
    match source {
        PlaybackSource::LocalFile { path } => Ok(ResolvedAudio::LocalFile {
            path: path.clone(),
            prefetched: false,
        }),
        PlaybackSource::RemoteStream {
            provider_id,
            provider_track_id,
        } => {
            if let Some(path) = prefetch::cached_prefetch_path(source) {
                return Ok(ResolvedAudio::LocalFile {
                    path,
                    prefetched: true,
                });
            }
            resolve_remote(provider_id, provider_track_id, source, cancel)
        }
        PlaybackSource::Unknown { raw_type } => {
            Err(format!("Unsupported playback source: {raw_type}"))
        }
    }
}

fn resolve_remote(
    provider_id: &str,
    provider_track_id: &str,
    source: &PlaybackSource,
    cancel: &CancelToken,
) -> Result<ResolvedAudio, String> {
    match provider_id {
        "youtube" => resolve_youtube(provider_track_id, cancel),
        "soundcloud" => resolve_soundcloud(provider_track_id, source, cancel),
        "bandcamp" => resolve_bandcamp(provider_track_id, source, cancel),
        "audius" => resolve_audius(provider_track_id, cancel),
        "podcast" => resolve_podcast(provider_track_id, cancel),
        other => Err(format!("Unsupported online music provider: {other}")),
    }
}

fn valid_youtube_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

fn valid_audius_id(id: &str) -> bool {
    !id.is_empty()
        && id
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
}

/// Resolves a YouTube video id to its direct audio URL. The player streams
/// from that URL when it accepts ranges; the playback engine falls back to a
/// complete yt-dlp download if the URL is rejected.
fn resolve_youtube(video_id: &str, cancel: &CancelToken) -> Result<ResolvedAudio, String> {
    if !valid_youtube_id(video_id) {
        return Err("YouTube returned an invalid video ID".into());
    }
    let page_url = format!("https://www.youtube.com/watch?v={video_id}");
    let url = ytdlp::best_audio_url(&page_url, cancel)
        .map_err(|error| format!("YouTube audio is unavailable: {error}"))?;
    ytdlp::check_direct_audio_host(&url, &["googlevideo.com"])
        .map_err(|error| format!("YouTube audio is unavailable: {error}"))?;
    Ok(ResolvedAudio::HttpStream {
        url,
        extension: "m4a",
        allowed_hosts: &["googlevideo.com"],
    })
}

fn validate_soundcloud_link(permalink_url: &str) -> Result<(), String> {
    let parsed = reqwest::Url::parse(permalink_url)
        .map_err(|_| "SoundCloud track link is not a valid URL".to_string())?;
    if parsed.scheme() != "https"
        || parsed.host_str() != Some("soundcloud.com")
        || !parsed.username().is_empty()
        || parsed.password().is_some()
    {
        return Err("SoundCloud playback must start from a soundcloud.com track link".into());
    }
    Ok(())
}

fn resolve_soundcloud(
    permalink_url: &str,
    source: &PlaybackSource,
    cancel: &CancelToken,
) -> Result<ResolvedAudio, String> {
    validate_soundcloud_link(permalink_url)?;
    let url = ytdlp::best_audio_url(permalink_url, cancel)
        .map_err(|error| format!("SoundCloud audio is unavailable: {error}"))?;
    if url.to_ascii_lowercase().contains(".m3u8")
        || ytdlp::check_direct_audio_host(&url, &["sndcdn.com"]).is_err()
    {
        // SoundCloud serves most new uploads as encrypted HLS playlists. The
        // native decoder cannot read a playlist, so yt-dlp fetches and remuxes
        // the segments into a temporary audio file.
        return fallback_download(source, cancel);
    }
    let extension = extension_from_url(&url, "mp3");
    Ok(ResolvedAudio::HttpStream {
        url,
        extension,
        allowed_hosts: &["sndcdn.com"],
    })
}

fn is_bandcamp_track_url(value: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(value) else {
        return false;
    };
    let Some(host) = url.host_str().map(str::to_ascii_lowercase) else {
        return false;
    };
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && (host == "bandcamp.com" || host.ends_with(".bandcamp.com"))
        && (url.path().starts_with("/track/") || url.path().starts_with("/EmbeddedPlayer/track="))
}

/// Decodes the small set of HTML entities that can appear inside an
/// attribute value. Bandcamp stores the player JSON in `data-tralbum`, with
/// quotes and ampersands escaped so the attribute stays valid HTML.
fn html_unescape_attribute(value: &str) -> String {
    value
        .replace("&quot;", "\"")
        .replace("&#34;", "\"")
        .replace("&#39;", "'")
        .replace("&#x27;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
}

/// Reads the public audio stream URL straight from a Bandcamp track page.
/// The page embeds its player data as JSON in a `data-tralbum` attribute; the
/// 128 kbps MP3 stream is enough for the native decoder. Fetching the page
/// ourselves avoids yt-dlp's browser-impersonation dependency (curl_cffi),
/// which a plain yt-dlp install does not include. Returns `None` when the
/// page cannot be read or no safe media URL is found, so the caller can fall
/// back to yt-dlp.
fn bandcamp_direct_stream_url(page_url: &str, cancel: &CancelToken) -> Option<String> {
    if cancel.is_cancelled() {
        return None;
    }
    let client = crate::http::public_http_client_builder()
        .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(25))
        // The plain RaptorMusic user agent with HTTP/1.1 gets the normal track
        // page; the browser-like HTTP/2 request is what triggers Bandcamp's
        // client challenge for a non-browser client.
        .http1_only()
        .redirect(public_https_redirect_policy())
        .build()
        .ok()?;
    let response = client
        .get(page_url)
        .send()
        .ok()?
        .error_for_status()
        .ok()?;
    let mut body = Vec::new();
    if response
        .take(4 * 1024 * 1024)
        .read_to_end(&mut body)
        .is_err()
    {
        return None;
    }
    let html = String::from_utf8_lossy(&body);
    bandcamp_stream_url_from_html(&html)
}

/// Extracts the safe 128 kbps MP3 stream URL from a Bandcamp track page.
fn bandcamp_stream_url_from_html(html: &str) -> Option<String> {
    let marker = "data-tralbum=\"";
    let start = html.find(marker)? + marker.len();
    let rest = &html[start..];
    let end = rest.find('"')?;
    let decoded = html_unescape_attribute(&rest[..end]);
    let payload: serde_json::Value = serde_json::from_str(&decoded).ok()?;
    for track in payload.get("trackinfo")?.as_array()? {
        let Some(url) = track
            .get("file")
            .and_then(|file| file.get("mp3-128"))
            .and_then(serde_json::Value::as_str)
        else {
            continue;
        };
        if ytdlp::check_direct_audio_host(url, &["bcbits.com"]).is_ok() {
            return Some(url.to_string());
        }
    }
    None
}

fn resolve_bandcamp(
    page_url: &str,
    source: &PlaybackSource,
    cancel: &CancelToken,
) -> Result<ResolvedAudio, String> {
    if !is_bandcamp_track_url(page_url) {
        return Err("Bandcamp playback must start from a public bandcamp.com track page".into());
    }
    if let Some(url) = bandcamp_direct_stream_url(page_url, cancel) {
        return Ok(ResolvedAudio::HttpStream {
            url,
            extension: "mp3",
            allowed_hosts: &["bcbits.com"],
        });
    }
    cancel.check()?;
    let url = ytdlp::best_audio_url(page_url, cancel)
        .map_err(|error| format!("Bandcamp audio is unavailable: {error}"))?;
    if url.to_ascii_lowercase().contains(".m3u8")
        || ytdlp::check_direct_audio_host(&url, &["bcbits.com", "bandcamp.com"]).is_err()
    {
        return fallback_download(source, cancel);
    }
    Ok(ResolvedAudio::HttpStream {
        url: url.clone(),
        extension: extension_from_url(&url, "mp3"),
        allowed_hosts: &["bcbits.com", "bandcamp.com"],
    })
}

fn resolve_audius(track_id: &str, cancel: &CancelToken) -> Result<ResolvedAudio, String> {
    if !valid_audius_id(track_id) {
        return Err("Audius returned an invalid track identifier".into());
    }
    cancel.check()?;
    Ok(ResolvedAudio::HttpStream {
        url: format!("https://api.audius.co/v1/tracks/{track_id}/stream?app_name=RaptorMusic"),
        extension: "mp3",
        allowed_hosts: &[],
    })
}

/// Validates a podcast enclosure URL and returns it with the decoder
/// extension hint. A feed is untrusted input: the shared guard refuses
/// loopback, private and link-local addresses. HLS playlists are refused too,
/// because yt-dlp does its own DNS lookup and cannot use the shared
/// public-address resolver.
fn podcast_enclosure(url: &str) -> Result<(&str, &'static str), String> {
    if !raptor_core::net::is_public_https_url(url, &[]) {
        return Err("The podcast episode does not have a safe HTTPS audio enclosure".into());
    }
    let parsed = reqwest::Url::parse(url)
        .map_err(|_| "The podcast episode URL is invalid".to_string())?;
    let extension = Path::new(parsed.path())
        .extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_else(|| "mp3".into());
    if extension == "m3u8" {
        return Err("Podcast HLS enclosures are not supported by the native player".into());
    }
    let extension = match extension.as_str() {
        "mp3" => "mp3",
        "m4a" => "m4a",
        "aac" => "aac",
        "ogg" => "ogg",
        "opus" => "opus",
        "wav" => "wav",
        "flac" => "flac",
        _ => "mp3",
    };
    Ok((url, extension))
}

fn resolve_podcast(enclosure_url: &str, cancel: &CancelToken) -> Result<ResolvedAudio, String> {
    let (url, extension) = podcast_enclosure(enclosure_url)?;
    cancel.check()?;
    Ok(ResolvedAudio::HttpStream {
        url: url.to_string(),
        extension,
        allowed_hosts: &[],
    })
}

fn extension_from_url(url: &str, default: &'static str) -> &'static str {
    let Ok(parsed) = reqwest::Url::parse(url) else {
        return default;
    };
    let lower = parsed.path().to_ascii_lowercase();
    for (suffix, extension) in [
        (".m4a", "m4a"),
        (".mp3", "mp3"),
        (".aac", "aac"),
        (".ogg", "ogg"),
        (".opus", "opus"),
        (".wav", "wav"),
        (".flac", "flac"),
    ] {
        if lower.ends_with(suffix) {
            return extension;
        }
    }
    default
}

/// Completes a full download and returns the owned temporary file.
pub(crate) fn download_to_temp(
    source: &PlaybackSource,
    cancel: &CancelToken,
) -> Result<NamedTempFile, String> {
    cancel.check()?;
    let PlaybackSource::RemoteStream {
        provider_id,
        provider_track_id,
    } = source
    else {
        return Err("This source is not an online stream".into());
    };
    match provider_id.as_str() {
        "youtube" => {
            if !valid_youtube_id(provider_track_id) {
                return Err("YouTube returned an invalid video ID".into());
            }
            let page_url = format!("https://www.youtube.com/watch?v={provider_track_id}");
            download_via_ytdlp_to_temp(&page_url, "youtube-audio-", cancel)
        }
        "soundcloud" => {
            validate_soundcloud_link(provider_track_id)?;
            download_via_ytdlp_to_temp(provider_track_id, "soundcloud-audio-", cancel)
        }
        "bandcamp" => {
            if !is_bandcamp_track_url(provider_track_id) {
                return Err("Bandcamp playback must start from a public bandcamp.com track page".into());
            }
            // Prefer the public media URL from the track page, like direct
            // playback does. This also makes Bandcamp prefetch work without
            // yt-dlp's optional browser-impersonation dependency.
            if let Some(url) = bandcamp_direct_stream_url(provider_track_id, cancel) {
                match download_direct_to_temp(&url, "bandcamp-audio-", ".mp3", &["bcbits.com"], cancel) {
                    Ok(file) => return Ok(file),
                    Err(error) if cancel.is_cancelled() => return Err(error),
                    Err(_) => {}
                }
            }
            download_via_ytdlp_to_temp(provider_track_id, "bandcamp-audio-", cancel)
        }
        "audius" => {
            if !valid_audius_id(provider_track_id) {
                return Err("Audius returned an invalid track identifier".into());
            }
            let url = format!(
                "https://api.audius.co/v1/tracks/{provider_track_id}/stream?app_name=RaptorMusic"
            );
            download_direct_to_temp(&url, "audius-stream-", ".mp3", &[], cancel)
        }
        "podcast" => {
            let (url, extension) = podcast_enclosure(provider_track_id)?;
            let suffix = format!(".{extension}");
            download_direct_to_temp(url, "podcast-audio-", &suffix, &[], cancel)
        }
        other => Err(format!("Unsupported online music provider: {other}")),
    }
}

/// Downloads a remote source in full into a temporary file. This is the
/// fallback when a direct stream fails and the prefetch path for a completed
/// download. yt-dlp providers let yt-dlp fetch the audio with its own
/// session; plain media URLs use a size-capped HTTPS download.
pub fn fallback_download(
    source: &PlaybackSource,
    cancel: &CancelToken,
) -> Result<ResolvedAudio, String> {
    let file = download_to_temp(source, cancel)?;
    Ok(ResolvedAudio::TempFile {
        file: Arc::new(file),
    })
}

/// Lets yt-dlp save the audio behind a page into the session's temporary
/// buffer. yt-dlp downloads into its own directory first and the finished
/// file is then moved onto a placeholder owned by the returned temp file.
fn download_via_ytdlp_to_temp(
    page_url: &str,
    prefix: &str,
    cancel: &CancelToken,
) -> Result<NamedTempFile, String> {
    cancel.check()?;
    let out_dir = tempfile::Builder::new()
        .prefix("ytdlp-")
        .tempdir_in(stream_temp_dir())
        .map_err(|error| format!("Could not create the audio download directory: {error}"))?;
    let template = out_dir.path().join("audio.%(ext)s");
    let downloaded = ytdlp::download_to_file(page_url, &template, cancel)
        .map_err(|error| format!("Could not save this track's audio: {error}"))?;
    let size = std::fs::metadata(&downloaded)
        .map_err(|error| format!("Could not inspect the downloaded audio: {error}"))?
        .len();
    if size == 0 {
        return Err("yt-dlp saved an empty audio file".into());
    }
    if size > MAX_DOWNLOAD_BYTES {
        return Err("This track is larger than Raptor Music's 512 MiB playback limit".into());
    }
    let extension = downloaded
        .extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .filter(|value| {
            matches!(
                value.as_str(),
                "mp3" | "m4a" | "aac" | "ogg" | "opus" | "wav" | "flac"
            )
        })
        .unwrap_or_else(|| "m4a".into());
    let placeholder = tempfile::Builder::new()
        .prefix(prefix)
        .suffix(&format!(".{extension}"))
        .tempfile_in(stream_temp_dir())
        .map_err(|error| format!("Could not create the temporary stream buffer: {error}"))?;
    let placeholder_path = placeholder.path().to_path_buf();
    let _ = std::fs::remove_file(&placeholder_path);
    std::fs::rename(&downloaded, &placeholder_path)
        .map_err(|error| format!("Could not keep the downloaded audio: {error}"))?;
    Ok(placeholder)
}

fn public_https_redirect_policy() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many audio redirects");
        }
        if raptor_core::net::is_public_https_url(attempt.url().as_str(), &[]) {
            attempt.follow()
        } else {
            attempt.error("the audio host redirected to an unsafe address")
        }
    })
}

/// Downloads a direct media URL into the per-user stream cache with size and
/// cancellation checks. The URL is checked as a public HTTPS address and
/// every redirect hop is checked too.
fn download_direct_to_temp(
    url: &str,
    prefix: &str,
    suffix: &str,
    allowed_hosts: &[&str],
    cancel: &CancelToken,
) -> Result<NamedTempFile, String> {
    cancel.check()?;
    if !raptor_core::net::is_public_https_url(url, allowed_hosts) {
        return Err("The audio stream URL is not a public HTTPS URL".into());
    }
    let client = crate::http::public_http_client_builder()
        .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(90))
        .redirect(public_https_redirect_policy())
        .build()
        .map_err(|error| format!("Could not initialize online audio: {error}"))?;
    let response = client
        .get(url)
        .send()
        .and_then(|response| response.error_for_status())
        .map_err(|error| format!("The audio host could not provide this stream: {error}"))?;
    if response
        .content_length()
        .is_some_and(|length| length > MAX_STREAM_BYTES)
    {
        return Err("This track is larger than Raptor Music's 256 MiB stream limit".into());
    }
    if let Some(content_type) = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
    {
        let content_type = content_type.to_ascii_lowercase();
        if content_type.starts_with("text/html")
            || content_type.starts_with("application/xhtml")
            || content_type.starts_with("application/json")
        {
            return Err("The audio host returned a web page instead of audio".into());
        }
    }
    let mut temp = tempfile::Builder::new()
        .prefix(prefix)
        .suffix(suffix)
        .tempfile_in(stream_temp_dir())
        .map_err(|error| format!("Could not create the temporary stream buffer: {error}"))?;
    let mut response = response.take(MAX_STREAM_BYTES + 1);
    let mut chunk = [0u8; 64 * 1024];
    let mut copied = 0u64;
    loop {
        cancel.check()?;
        let count = response
            .read(&mut chunk)
            .map_err(|error| format!("Online stream download failed: {error}"))?;
        if count == 0 {
            break;
        }
        copied = copied.saturating_add(count as u64);
        if copied > MAX_STREAM_BYTES {
            return Err("This track is larger than Raptor Music's 256 MiB stream limit".into());
        }
        temp.write_all(&chunk[..count])
            .map_err(|error| format!("Could not buffer the online track: {error}"))?;
    }
    if copied == 0 {
        return Err("The audio host returned an empty audio stream".into());
    }
    temp.flush()
        .map_err(|error| format!("Could not finish buffering the online track: {error}"))?;
    Ok(temp)
}

/// Opens a resolved source and positions the decoder at `start_secs`.
/// `NeedsFallback` means the direct stream could not be opened or seeked, so
/// the caller should download the complete audio instead.
pub fn open_decoder(
    resolved: &ResolvedAudio,
    start_secs: f64,
    cancel: &CancelToken,
) -> Result<OpenedDecoder, OpenError> {
    if cancel.is_cancelled() {
        return Err(OpenError::Cancelled);
    }
    let start_secs = if start_secs.is_finite() && start_secs > 0.0 {
        start_secs
    } else {
        0.0
    };
    let http = resolved.is_http();
    let mut decoder = match resolved {
        ResolvedAudio::LocalFile { path, .. } => AudioDecoder::new(path),
        ResolvedAudio::TempFile { file } => AudioDecoder::new(file.path()),
        ResolvedAudio::HttpStream {
            url,
            extension,
            allowed_hosts,
        } => AudioDecoder::new_http_stream(url, extension, allowed_hosts, cancel),
    }
    .map_err(|error| {
        if http {
            OpenError::NeedsFallback(error)
        } else {
            OpenError::Fatal(error)
        }
    })?;
    if cancel.is_cancelled() {
        return Err(OpenError::Cancelled);
    }

    let mut skip_secs = start_secs;
    if start_secs > 0.25 {
        match decoder.seek_to_secs(start_secs) {
            Ok(actual) => {
                skip_secs = (start_secs - actual).max(0.0);
            }
            Err(error) if error.contains("no seek index") => {
                // The demuxer has no index and never moved from the start;
                // decode and discard the prefix.
                skip_secs = start_secs;
            }
            Err(first_error) => {
                // A failed seek can leave the demuxer at an unknown position.
                // Rewind and skip decoded frames; a stream that cannot rewind
                // is retried through the complete-download path.
                match decoder.seek_to_secs(0.0) {
                    Ok(actual) => skip_secs = (start_secs - actual).max(0.0),
                    Err(_) => {
                        return Err(if http {
                            OpenError::NeedsFallback(first_error)
                        } else {
                            OpenError::Fatal(format!("Could not seek in this audio: {first_error}"))
                        });
                    }
                }
            }
        }
    }
    let frames_to_skip = (skip_secs * decoder.sample_rate() as f64).round() as u64;
    Ok(OpenedDecoder {
        decoder,
        frames_to_skip,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cancel::CANCELLED_MESSAGE;

    #[test]
    fn youtube_ids_are_strictly_validated() {
        assert!(valid_youtube_id("dQw4w9WgXcQ"));
        assert!(!valid_youtube_id("https://www.youtube.com/watch?v=dQw4w9WgXcQ"));
        assert!(!valid_youtube_id("bad id"));
        assert!(!valid_youtube_id(""));
    }

    #[test]
    fn remote_resolution_stops_before_any_network_when_cancelled() {
        let source = PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: "dQw4w9WgXcQ".into(),
        };
        let cancel = CancelToken::new();
        cancel.cancel();
        match resolve_source(&source, &cancel) {
            Err(message) => assert_eq!(message, CANCELLED_MESSAGE),
            Ok(_) => panic!("a cancelled load must not resolve a source"),
        }
    }

    #[test]
    fn podcast_hls_enclosures_are_refused() {
        let cancel = CancelToken::new();
        let message = match resolve_source(
            &PlaybackSource::RemoteStream {
                provider_id: "podcast".into(),
                provider_track_id: "https://cdn.example.com/episode.m3u8".into(),
            },
            &cancel,
        ) {
            Err(message) => message,
            Ok(_) => panic!("an HLS podcast enclosure must be refused"),
        };
        assert!(message.contains("HLS"), "unexpected error: {message}");
    }

    #[test]
    fn unknown_providers_and_sources_report_clear_errors() {
        let cancel = CancelToken::new();
        let error = resolve_source(
            &PlaybackSource::RemoteStream {
                provider_id: "jamendo".into(),
                provider_track_id: "1".into(),
            },
            &cancel,
        )
        .err()
        .unwrap();
        assert!(error.contains("Unsupported online music provider"));
        let error = resolve_source(
            &PlaybackSource::Unknown {
                raw_type: "unavailable".into(),
            },
            &cancel,
        )
        .err()
        .unwrap();
        assert!(error.contains("Unsupported playback source"));
    }

    #[test]
    fn bandcamp_and_soundcloud_links_are_validated() {
        assert!(is_bandcamp_track_url("https://artist.bandcamp.com/track/song"));
        assert!(!is_bandcamp_track_url("https://example.com/track/song"));
        assert!(!is_bandcamp_track_url("http://artist.bandcamp.com/track/song"));
        assert!(validate_soundcloud_link("https://soundcloud.com/artist/song").is_ok());
        assert!(validate_soundcloud_link("https://example.com/artist/song").is_err());
        assert!(validate_soundcloud_link("not a url").is_err());
    }

    #[test]
    fn bandcamp_pages_yield_only_safe_bcbits_media_urls() {
        let tralbum = serde_json::json!({
            "trackinfo": [{
                "file": {
                    "mp3-128": "https://t4.bcbits.com/stream/abc/mp3-128/123?p=0&token=xyz"
                }
            }]
        })
        .to_string()
        .replace('&', "&amp;")
        .replace('"', "&quot;");
        let html = format!(
            "<html><body><div data-tralbum=\"{tralbum}\"></div></body></html>"
        );
        assert_eq!(
            bandcamp_stream_url_from_html(&html).as_deref(),
            Some("https://t4.bcbits.com/stream/abc/mp3-128/123?p=0&token=xyz")
        );

        let unsafe_tralbum = serde_json::json!({
            "trackinfo": [{"file": {"mp3-128": "https://example.com/evil.mp3"}}]
        })
        .to_string()
        .replace('"', "&quot;");
        let html = format!("<div data-tralbum=\"{unsafe_tralbum}\"></div>");
        assert_eq!(bandcamp_stream_url_from_html(&html), None);
        assert_eq!(bandcamp_stream_url_from_html("<html>client challenge</html>"), None);
    }

    #[test]
    fn extension_hints_follow_the_url() {
        assert_eq!(extension_from_url("https://cdn.example.com/a.m4a?x=1", "mp3"), "m4a");
        assert_eq!(extension_from_url("https://cdn.example.com/a.mp3", "m4a"), "mp3");
        assert_eq!(extension_from_url("https://cdn.example.com/stream", "mp3"), "mp3");
    }

    #[test]
    fn direct_downloads_refuse_private_hosts() {
        let cancel = CancelToken::new();
        let error = download_direct_to_temp("https://127.0.0.1/song.mp3", "x-", ".mp3", &[], &cancel)
            .err()
            .unwrap();
        assert!(error.contains("public HTTPS"));
    }
}
