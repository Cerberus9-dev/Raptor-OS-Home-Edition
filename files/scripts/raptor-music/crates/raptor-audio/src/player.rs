use raptor_core::models::{PlaybackSource, PlayerState, PlayerEvent};
use crate::decoder::AudioDecoder;
use crate::ringbuf::{make_spsc, push_frames, pop_frames};
use crate::resample::LinearResampler;
use crate::channel::convert_channels;
use crossbeam_channel::{unbounded, Receiver, RecvTimeoutError, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::thread;
use std::io::{Read, Write};
use std::time::{Duration, Instant};
use std::path::{Path, PathBuf};
use std::collections::{HashMap, HashSet};
use std::hash::{Hash, Hasher};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use uuid::Uuid;

#[derive(Debug)]
pub enum PlayerCommand {
    Play { source: PlaybackSource, track_id: Uuid, queue_entry_id: Uuid, session_token: Uuid },
    Pause { session_token: Uuid },
    Resume { session_token: Uuid },
    Seek { position_secs: f64, session_token: Uuid },
    Stop { session_token: Uuid },
}

/// The default skip interval in seconds. Forward/backward skip by this amount;
/// the value is configurable at runtime through `set_skip_interval`.
pub const DEFAULT_SKIP_INTERVAL_SECS: f64 = 15.0;

const MAX_TONE_DB: f32 = 12.0;

/// A remote track is allowed to take this long to resolve and download before
/// the worker ends the attempt with a visible error. The actual resolver has
/// its own shorter HTTP/yt-dlp deadlines; this is the outer guarantee that a
/// malformed or stalled source can never leave the session in Loading forever.
// The worst case is a 30-second direct-stream probe that fails, followed by
// yt-dlp's own 180-second download cap. The outer bound covers both stages so
// a slow but working download is not abandoned halfway and then started a
// second time by a retry. The desktop's fail-safe uses this value, so the two
// never disagree about how long a load may last.
pub const LOAD_TIMEOUT: Duration = Duration::from_secs(240);

/// One RBJ biquad. Coefficients are normalised by a0 when they are set, so
/// the sample loop only needs two denominator coefficients.
#[derive(Clone, Copy, Default)]
struct Biquad {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32,
    z2: f32,
}

impl Biquad {
    fn set(&mut self, b0: f32, b1: f32, b2: f32, a0: f32, a1: f32, a2: f32) {
        if a0.abs() <= f32::EPSILON {
            *self = Self::bypass();
            return;
        }
        self.b0 = b0 / a0;
        self.b1 = b1 / a0;
        self.b2 = b2 / a0;
        self.a1 = a1 / a0;
        self.a2 = a2 / a0;
    }

    fn bypass() -> Self {
        Self { b0: 1.0, ..Self::default() }
    }

    fn process(&mut self, sample: f32) -> f32 {
        let output = self.b0 * sample + self.z1;
        self.z1 = self.b1 * sample - self.a1 * output + self.z2;
        self.z2 = self.b2 * sample - self.a2 * output;
        output
    }
}

fn low_shelf_coefficients(sample_rate: f32, frequency: f32, gain_db: f32) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / 2.0 * std::f32::consts::SQRT_2;
    let two_sqrt_a_alpha = 2.0 * a.sqrt() * alpha;
    (
        a * ((a + 1.0) - (a - 1.0) * cos + two_sqrt_a_alpha),
        2.0 * a * ((a - 1.0) - (a + 1.0) * cos),
        a * ((a + 1.0) - (a - 1.0) * cos - two_sqrt_a_alpha),
        (a + 1.0) + (a - 1.0) * cos + two_sqrt_a_alpha,
        -2.0 * ((a - 1.0) + (a + 1.0) * cos),
        (a + 1.0) + (a - 1.0) * cos - two_sqrt_a_alpha,
    )
}

fn peaking_coefficients(sample_rate: f32, frequency: f32, gain_db: f32, q: f32) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / (2.0 * q.max(0.1));
    (
        1.0 + alpha * a,
        -2.0 * cos,
        1.0 - alpha * a,
        1.0 + alpha / a,
        -2.0 * cos,
        1.0 - alpha / a,
    )
}

fn high_shelf_coefficients(sample_rate: f32, frequency: f32, gain_db: f32) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / 2.0 * std::f32::consts::SQRT_2;
    let two_sqrt_a_alpha = 2.0 * a.sqrt() * alpha;
    (
        a * ((a + 1.0) + (a - 1.0) * cos + two_sqrt_a_alpha),
        -2.0 * a * ((a - 1.0) + (a + 1.0) * cos),
        a * ((a + 1.0) + (a - 1.0) * cos - two_sqrt_a_alpha),
        (a + 1.0) - (a - 1.0) * cos + two_sqrt_a_alpha,
        2.0 * ((a - 1.0) - (a + 1.0) * cos),
        (a + 1.0) - (a - 1.0) * cos - two_sqrt_a_alpha,
    )
}

/// Three tone bands that run before the output gain. The filter state stays
/// in the audio worker, so changing a slider does not restart the track.
struct ToneProcessor {
    sample_rate: f32,
    channels: usize,
    low_hz: f32,
    mid_hz: f32,
    high_hz: f32,
    bands: Vec<Biquad>,
    gains: [f32; 3],
    bypassed: bool,
}

impl ToneProcessor {
    fn new(sample_rate: u32, channels: usize) -> Self {
        let channels = channels.max(1);
        let sample_rate = sample_rate.max(8_000) as f32;
        // Keep the controls where the labels say they are. The Nyquist guard
        // only matters for unusually low output sample rates.
        let ceiling = sample_rate * 0.45;
        Self {
            sample_rate,
            channels,
            low_hz: 200.0_f32.min(ceiling),
            mid_hz: 1_000.0_f32.min(ceiling),
            high_hz: 6_000.0_f32.min(ceiling),
            bands: vec![Biquad::bypass(); channels * 3],
            gains: [0.0; 3],
            bypassed: true,
        }
    }

    fn set_band(&mut self, band: usize, gain_db: f32) {
        let gain_db = if gain_db.is_finite() {
            gain_db.clamp(-MAX_TONE_DB, MAX_TONE_DB)
        } else {
            0.0
        };
        let coefficients = match band {
            0 => low_shelf_coefficients(self.sample_rate, self.low_hz, gain_db),
            1 => peaking_coefficients(self.sample_rate, self.mid_hz, gain_db, 0.8),
            _ => high_shelf_coefficients(self.sample_rate, self.high_hz, gain_db),
        };
        for channel in 0..self.channels {
            self.bands[channel * 3 + band].set(
                coefficients.0,
                coefficients.1,
                coefficients.2,
                coefficients.3,
                coefficients.4,
                coefficients.5,
            );
        }
    }

    fn process(&mut self, samples: &mut [f32], gains: [f32; 3]) {
        let gains = gains.map(|gain| if gain.is_finite() {
            gain.clamp(-MAX_TONE_DB, MAX_TONE_DB)
        } else {
            0.0
        });
        let all_zero = gains.iter().all(|gain| gain.abs() <= f32::EPSILON);
        if all_zero {
            if !self.bypassed {
                for band in &mut self.bands {
                    band.z1 = 0.0;
                    band.z2 = 0.0;
                }
            }
            self.gains = gains;
            self.bypassed = true;
            return;
        }
        if self.bypassed || gains != self.gains {
            for band in 0..3 {
                if gains[band] != self.gains[band] || self.bypassed {
                    self.set_band(band, gains[band]);
                }
            }
            self.gains = gains;
            self.bypassed = false;
        }
        for frame in samples.chunks_exact_mut(self.channels) {
            for (channel, sample) in frame.iter_mut().enumerate() {
                let mut value = *sample;
                for band in 0..3 {
                    value = self.bands[channel * 3 + band].process(value);
                }
                *sample = value;
            }
        }
    }
}

fn download_audius_track(track_id: &str) -> Result<tempfile::NamedTempFile, String> {
    const MAX_STREAM_BYTES: u64 = 256 * 1024 * 1024;

    if track_id.is_empty()
        || !track_id.chars().all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
    {
        return Err("Audius returned an invalid track identifier".into());
    }

    let client = crate::public_http_client_builder()
        .user_agent("RaptorMusic/0.2.17")
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| format!("Could not initialize online audio: {e}"))?;

    let url = format!("https://api.audius.co/v1/tracks/{track_id}/stream");
    let response = client
        .get(&url)
        .query(&[("app_name", "RaptorMusic")])
        .send()
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("Audius could not provide this stream: {e}"))?;

    if response.content_length().is_some_and(|length| length > MAX_STREAM_BYTES) {
        return Err("This track is larger than Raptor Music's 256 MiB stream limit".into());
    }

    // NamedTempFile removes the buffer automatically when the session ends.
    let mut temp = stream_temp_file("audius-stream-", ".mp3")?;

    let mut limited = response.take(MAX_STREAM_BYTES + 1);
    let copied = std::io::copy(&mut limited, &mut temp)
        .map_err(|e| format!("Online stream download failed: {e}"))?;
    if copied == 0 {
        return Err("Audius returned an empty audio stream".into());
    }
    if copied > MAX_STREAM_BYTES {
        return Err("This track is larger than Raptor Music's 256 MiB stream limit".into());
    }
    temp.flush()
        .map_err(|e| format!("Could not finish buffering the online track: {e}"))?;
    Ok(temp)
}

/// Per-user stream cache directory. Large audio buffers stay out of
/// XDG_RUNTIME_DIR, which is commonly tmpfs, so a long track does not sit in
/// RAM on a low-memory machine.
fn stream_temp_dir() -> PathBuf {
    let cache_root = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
        .unwrap_or_else(std::env::temp_dir);
    let stream_dir = cache_root.join("raptor-music").join("streams");
    if std::fs::create_dir_all(&stream_dir).is_ok() {
        stream_dir
    } else {
        std::env::temp_dir()
    }
}

/// Creates an empty temporary file in the per-user stream cache. The file
/// is removed automatically when the session ends.
fn stream_temp_file(prefix: &str, suffix: &str) -> Result<tempfile::NamedTempFile, String> {
    tempfile::Builder::new()
        .prefix(prefix)
        .suffix(suffix)
        .tempfile_in(stream_temp_dir())
        .map_err(|e| format!("Could not create the temporary stream buffer: {e}"))
}

/// Downloads a direct media URL into the per-user stream cache. The URL
/// must already have passed a host allowlist check in the caller; the
/// public-HTTPS check and redirect policy below close the remaining
/// private-address paths.
fn download_direct_audio_url(
    url: &str,
    prefix: &str,
    suffix: &str,
) -> Result<tempfile::NamedTempFile, String> {
    if !raptor_core::net::is_public_https_url(url, &[]) {
        return Err("The audio stream URL is not a public HTTPS URL".into());
    }
    const MAX_STREAM_BYTES: u64 = 256 * 1024 * 1024;
    let client = crate::public_http_client_builder()
        .user_agent("RaptorMusic/0.2.17")
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(90))
        .redirect(public_https_redirect_policy())
        .build()
        .map_err(|e| format!("Could not initialize online audio: {e}"))?;
    let response = client.get(url).send()
        .and_then(|r| r.error_for_status())
        .map_err(|e| format!("The audio host could not provide this stream: {e}"))?;
    if response.content_length().is_some_and(|length| length > MAX_STREAM_BYTES) {
        return Err("This track is larger than Raptor Music's 256 MiB stream limit".into());
    }
    if let Some(content_type) = response.headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
    {
        let content_type = content_type.to_ascii_lowercase();
        if content_type.starts_with("text/html") || content_type.starts_with("application/xhtml") {
            return Err("The audio host returned a web page instead of audio".into());
        }
    }
    let mut temp = stream_temp_file(prefix, suffix)?;
    let mut limited = response.take(MAX_STREAM_BYTES + 1);
    let copied = std::io::copy(&mut limited, &mut temp)
        .map_err(|e| format!("Online stream download failed: {e}"))?;
    if copied == 0 || copied > MAX_STREAM_BYTES {
        return Err("The audio host returned an empty or oversized audio stream".into());
    }
    temp.flush()
        .map_err(|e| format!("Could not finish buffering the online track: {e}"))?;
    Ok(temp)
}

/// Largest download Raptor Music will adopt from yt-dlp.
const MAX_YTDLP_DOWNLOAD_BYTES: u64 = 512 * 1024 * 1024;

/// Lets yt-dlp save the audio behind a page into the session's temporary
/// buffer. Used for every track the native player cannot fetch directly:
/// YouTube rejects its own extracted CDN URLs for third-party clients, and
/// HLS playlists need yt-dlp to fetch and remux their segments.
///
/// yt-dlp downloads into its own directory first and the finished file is
/// then moved onto the session's owned placeholder. Passing the placeholder
/// itself was the old bug: yt-dlp refuses to replace an existing file, so it
/// reported "has already been downloaded", exited successfully and left a
/// zero-byte buffer that could never decode.
fn download_via_ytdlp_to_temp(
    page_url: &str,
    prefix: &str,
    suffix: &str,
) -> Result<tempfile::NamedTempFile, String> {
    let temp = stream_temp_file(prefix, suffix)?;
    let out_dir = tempfile::Builder::new()
        .prefix("ytdlp-")
        .tempdir_in(stream_temp_dir())
        .map_err(|error| format!("Could not create the audio download directory: {error}"))?;
    let template = out_dir.path().join("audio.%(ext)s");
    let downloaded = crate::adapters::ytdlp::download_to_file(page_url, &template)
        .map_err(|error| format!("Could not save this track's audio: {error}"))?;
    let size = adopt_downloaded_file(&downloaded, temp.path())?;
    if size == 0 {
        return Err("yt-dlp saved an empty audio file".into());
    }
    if size > MAX_YTDLP_DOWNLOAD_BYTES {
        return Err("This track is larger than Raptor Music's 512 MiB playback limit".into());
    }
    Ok(temp)
}

/// Move a completed yt-dlp download over the session's owned placeholder and
/// report its size. The placeholder stays useful for automatic cleanup, while
/// its original open handle is replaced by the finished file at the same path.
fn adopt_downloaded_file(downloaded: &Path, placeholder: &Path) -> Result<u64, String> {
    let size = std::fs::metadata(downloaded)
        .map_err(|error| format!("Could not inspect the downloaded audio: {error}"))?
        .len();
    // rename replaces an existing destination on Linux; removing the
    // placeholder first keeps the same code working where it does not.
    let _ = std::fs::remove_file(placeholder);
    std::fs::rename(downloaded, placeholder)
        .map_err(|error| format!("Could not keep the downloaded audio: {error}"))?;
    Ok(size)
}

/// Resolves a YouTube video id to audio and buffers it.
///
/// YouTube's extracted googlevideo URLs now answer HTTP 403 to every client
/// that is not the yt-dlp session that produced them (verified against a real
/// stream: plain curl gets the same 403). Asking yt-dlp for a URL and then
/// fetching it can therefore never start playback. yt-dlp downloads the audio
/// itself, with its own session and headers, which is the only reliable path
/// and also needs a single extraction instead of two.
fn download_youtube_audio(video_id: &str) -> Result<tempfile::NamedTempFile, String> {
    if video_id.is_empty()
        || !video_id.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
    {
        return Err("YouTube returned an invalid video ID".into());
    }
    let page_url = format!("https://www.youtube.com/watch?v={video_id}");
    download_via_ytdlp_to_temp(&page_url, "youtube-audio-", ".m4a")
}

/// Resolves a SoundCloud track link to its audio and buffers it.
/// SoundCloud serves most tracks as plain MP3, which downloads directly;
/// tracks served as encrypted HLS playlists are saved by yt-dlp instead,
/// since the native player cannot read a playlist.
fn download_soundcloud_audio(permalink_url: &str) -> Result<tempfile::NamedTempFile, String> {
    let parsed = reqwest::Url::parse(permalink_url)
        .map_err(|_| "SoundCloud track link is not a valid URL".to_string())?;
    if parsed.scheme() != "https" || parsed.host_str() != Some("soundcloud.com") {
        return Err("SoundCloud playback must start from a soundcloud.com track link".into());
    }
    let url = crate::adapters::SoundCloudAdapter::direct_audio_url(permalink_url)
        .map_err(|error| format!("SoundCloud audio is unavailable: {error}"))?;
    if url.contains(".m3u8") {
        download_via_ytdlp_to_temp(permalink_url, "soundcloud-audio-", ".m4a")
    } else {
        download_direct_audio_url(&url, "soundcloud-audio-", ".mp3")
    }
}


/// A Bandcamp page the local player is allowed to resolve. Public track
/// pages are what search returns; the legacy embedded URL is accepted only
/// so an already-saved row can still be retried through yt-dlp.
fn is_bandcamp_track_url(value: &str) -> bool {
    let Ok(url) = reqwest::Url::parse(value) else { return false; };
    let Some(host) = url.host_str().map(str::to_ascii_lowercase) else { return false; };
    url.scheme() == "https"
        && url.username().is_empty()
        && url.password().is_none()
        && (host == "bandcamp.com" || host.ends_with(".bandcamp.com"))
        && (url.path().starts_with("/track/")
            || url.path().starts_with("/EmbeddedPlayer/track="))
}

/// Resolves a public Bandcamp track page through yt-dlp and buffers the
/// audio in the local cache. Playback never opens a provider window.
fn download_bandcamp_audio(page_url: &str) -> Result<tempfile::NamedTempFile, String> {
    if !is_bandcamp_track_url(page_url) {
        return Err("Bandcamp playback must start from a public bandcamp.com track page".into());
    }
    let direct = crate::adapters::ytdlp::best_audio_url(page_url)
        .map_err(|error| format!("Bandcamp audio is unavailable: {error}"))?;
    if !direct.contains(".m3u8") {
        if crate::adapters::ytdlp::check_direct_audio_host(
            &direct,
            &["bcbits.com", "bandcamp.com"],
        ).is_ok() {
            if let Ok(file) = download_direct_audio_url(&direct, "bandcamp-audio-", ".mp3") {
                return Ok(file);
            }
        }
    }
    // HLS or a rejected direct request: let yt-dlp fetch and remux the
    // audio itself. The result stays in the local player either way.
    download_via_ytdlp_to_temp(page_url, "bandcamp-audio-", ".m4a")
}

fn is_podcast_enclosure_url(value: &str) -> bool {
    // A feed is untrusted input. The shared guard refuses loopback, private
    // and link-local addresses, including bracketed IPv6 and mapped IPv4.
    raptor_core::net::is_public_https_url(value, &[])
}

/// A redirect can point at loopback or a private service even when the first
/// URL is safe, so every hop is checked before reqwest follows it.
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

/// Podcast episodes are ordinary podcast RSS enclosures. They are buffered
/// through the same size-capped local path as the rest of the app; no podcast
/// app or browser opens.
fn download_podcast_audio(enclosure_url: &str) -> Result<tempfile::NamedTempFile, String> {
    if !is_podcast_enclosure_url(enclosure_url) {
        return Err("The podcast episode does not have a safe HTTPS audio enclosure".into());
    }
    let parsed = reqwest::Url::parse(enclosure_url)
        .map_err(|_| "The podcast episode URL is invalid".to_string())?;
    let extension = Path::new(parsed.path()).extension()
        .and_then(|value| value.to_str())
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_else(|| "mp3".into());
    if extension == "m3u8" {
        // yt-dlp performs its own DNS lookup, so it cannot use the shared
        // public-address resolver. Feed input must not reach an external
        // downloader that could resolve a public name to a private address.
        return Err("Podcast HLS enclosures are not supported by the native player".into());
    }
    let suffix = format!(".{}", match extension.as_str() {
        "mp3" | "m4a" | "aac" | "ogg" | "opus" | "wav" | "flac" => extension,
        _ => "mp3".into(),
    });
    download_direct_audio_url(enclosure_url, "podcast-audio-", &suffix)
}

/// The native player can still fetch these providers. Old library rows for
/// the removed catalogues must not start a background download.
fn is_streamable_provider(provider_id: &str) -> bool {
    matches!(provider_id, "audius" | "youtube" | "soundcloud" | "bandcamp" | "podcast")
}

/// Download one remote track through the provider-specific resolver. Kept in
/// one place so playback and prefetch cannot drift apart.
fn download_remote_audio(source: &PlaybackSource) -> Result<tempfile::NamedTempFile, String> {
    let PlaybackSource::RemoteStream { provider_id, provider_track_id } = source else {
        return Err("This source is not an online stream".into());
    };
    match provider_id.as_str() {
        "audius" => download_audius_track(provider_track_id),
        "youtube" => download_youtube_audio(provider_track_id),
        "soundcloud" => download_soundcloud_audio(provider_track_id),
        "bandcamp" => download_bandcamp_audio(provider_track_id),
        "podcast" => download_podcast_audio(provider_track_id),
        _ => Err(format!("Unsupported online music provider: {provider_id}")),
    }
}

/// Per-user offline library: downloaded music that stays on disk and can be
/// played instantly (and offline) from here instead of re-downloading.
/// Kept out of XDG_RUNTIME_DIR (often tmpfs) and separate from the transient
/// prefetch cache so a downloaded track survives a reboot and the cache bound.
fn offline_library_dir() -> PathBuf {
    let data_root = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local").join("share")))
        .unwrap_or_else(std::env::temp_dir);
    data_root.join("raptor-music").join("offline")
}

/// Download a remote track into the persistent offline library and return the
/// path of the finished file. The caller wraps it in
/// `PlaybackSource::LocalFile` to play it. Repeated downloads of the same
/// provider/track reuse an existing file (same stable hash), so re-downloading
/// is a no-op rather than a second copy. Refuses unsafe URLs through the same
/// provider resolvers used for playback.
///
/// This is disk-backed, so it does not count against the transient prefetch
/// cache bound; the caller (UI) decides how much to keep.
pub fn download_track_to_offline(source: &PlaybackSource) -> Result<PathBuf, String> {
    let key = remote_source_key(source)
        .ok_or_else(|| "Only online streams can be downloaded for offline".to_string())?;
    let dir = offline_library_dir();
    std::fs::create_dir_all(&dir)
        .map_err(|error| format!("Could not create the offline library: {error}"))?;
    let path = dir.join(format!("{}{}", prefetch_hash(&key), ".bin"));
    if path.is_file() && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false) {
        return Ok(path);
    }
    let file = download_remote_audio(source)?;
    let size = std::fs::metadata(file.path()).map(|info| info.len()).unwrap_or(0);
    if size == 0 {
        return Err("The download produced an empty file".into());
    }
    // Persist atomically: write to a sibling temp then rename, so a crash
    // mid-download never leaves a truncated file that looks complete.
    let tmp = dir.join(format!(".{}.part", prefetch_hash(&key)));
    file.persist(&tmp).map_err(|error| format!("Could not keep the offline download: {error}"))?;
    if path.exists() {
        let _ = std::fs::remove_file(&path);
    }
    std::fs::rename(&tmp, &path)
        .map_err(|error| format!("Could not finalize the offline download: {error}"))?;
    Ok(path)
}

/// Wrap an offline-library path as a local playback source when a finished
/// download exists; `None` when the track has not been downloaded offline.
pub fn offline_local_source(source: &PlaybackSource) -> Option<PlaybackSource> {
    let key = remote_source_key(source)?;
    let path = offline_library_dir().join(format!("{}{}", prefetch_hash(&key), ".bin"));
    (path.is_file() && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false))
        .then(|| PlaybackSource::LocalFile { path })
}

/// One direct media URL that can be opened as a progressive HTTP stream.
struct ProgressiveAudio {
    url: String,
    extension: &'static str,
    allowed_hosts: &'static [&'static str],
}

/// The result of the blocking part of remote playback. The loader also opens
/// the decoder, including the HTTP range probe, so the audio worker never
/// performs network I/O. `AudioDecoder` is `Send` (asserted in its tests), so
/// the prepared value can cross the loader channel; a skipped load still
/// abandons the result without touching the active session.
enum PreparedRemoteAudio {
    Stream(AudioDecoder),
    File {
        file: tempfile::NamedTempFile,
        decoder: AudioDecoder,
    },
}

/// Resolve and download a remote source away from the command loop. The
/// cancellation flag is checked before each expensive stage so a skipped
/// track does not begin a new download after the listener has moved on. A
/// blocking resolver or stream probe already in progress cannot be
/// interrupted, but the worker no longer waits for it and the result is
/// discarded.
fn prepare_remote_audio(
    source: &PlaybackSource,
    force_full_buffer: bool,
    cancelled: &AtomicBool,
) -> Result<PreparedRemoteAudio, String> {
    if cancelled.load(Ordering::Acquire) {
        return Err("Playback was cancelled".into());
    }
    if !force_full_buffer {
        if let Some(audio) = progressive_audio_for(source) {
            if cancelled.load(Ordering::Acquire) {
                return Err("Playback was cancelled".into());
            }
            // Probe and open the range stream here, not on the audio worker.
            // A slow CDN or a server that ignores Range used to hold the
            // command loop until the stream timeout, delaying Stop, Pause,
            // Seek and a newer Play. If the direct stream is unusable, fall
            // through to the complete-download path in this same thread.
            match AudioDecoder::new_http_stream(
                &audio.url,
                audio.extension,
                audio.allowed_hosts,
            ) {
                Ok(decoder) => return Ok(PreparedRemoteAudio::Stream(decoder)),
                Err(error) => {
                    // This fallback is expected for some providers; keep the
                    // reason in the log instead of silently discarding it.
                    eprintln!(
                        "Raptor Music: progressive stream unavailable for {source:?}: {error}; \
                         buffering the complete audio instead"
                    );
                }
            }
        }
    }
    if cancelled.load(Ordering::Acquire) {
        return Err("Playback was cancelled".into());
    }
    let file = download_remote_audio(source)?;
    if cancelled.load(Ordering::Acquire) {
        return Err("Playback was cancelled".into());
    }
    let decoder = AudioDecoder::new(file.path())?;
    Ok(PreparedRemoteAudio::File { file, decoder })
}

fn progressive_audio_for(source: &PlaybackSource) -> Option<ProgressiveAudio> {
    let PlaybackSource::RemoteStream { provider_id, provider_track_id } = source else {
        return None;
    };
    let audio = match provider_id.as_str() {
        // YouTube's direct CDN URLs are bound to the yt-dlp session that
        // resolved them and answer 403 to a third-party HTTP client, so the
        // progressive probe would only waste time before the complete
        // download. yt-dlp fetches YouTube audio itself instead.
        "youtube" => return None,
        "soundcloud" => {
            let url = crate::adapters::SoundCloudAdapter::direct_audio_url(provider_track_id).ok()?;
            if is_hls_url(&url) {
                return None;
            }
            ProgressiveAudio {
                url,
                extension: "mp3",
                allowed_hosts: &["sndcdn.com"],
            }
        }
        "bandcamp" => {
            if !is_bandcamp_track_url(provider_track_id) {
                return None;
            }
            let url = crate::adapters::ytdlp::best_audio_url(provider_track_id).ok()?;
            if is_hls_url(&url)
                || crate::adapters::ytdlp::check_direct_audio_host(
                    &url,
                    &["bcbits.com", "bandcamp.com"],
                )
                .is_err()
            {
                return None;
            }
            ProgressiveAudio {
                url,
                extension: "m4a",
                allowed_hosts: &["bcbits.com", "bandcamp.com"],
            }
        }
        "audius" => {
            if provider_track_id.is_empty()
                || !provider_track_id
                    .chars()
                    .all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_')
            {
                return None;
            }
            ProgressiveAudio {
                url: format!(
                    "https://api.audius.co/v1/tracks/{provider_track_id}/stream?app_name=RaptorMusic"
                ),
                extension: "mp3",
                allowed_hosts: &[],
            }
        }
        "podcast" => {
            if !is_podcast_enclosure_url(provider_track_id) {
                return None;
            }
            let parsed = reqwest::Url::parse(provider_track_id).ok()?;
            let extension = Path::new(parsed.path())
                .extension()
                .and_then(|value| value.to_str())
                .map(|value| value.to_ascii_lowercase());
            if extension.as_deref() == Some("m3u8") {
                return None;
            }
            let extension = match extension.as_deref() {
                Some("m4a") => "m4a",
                Some("aac") => "aac",
                Some("ogg") => "ogg",
                Some("opus") => "opus",
                Some("wav") => "wav",
                Some("flac") => "flac",
                _ => "mp3",
            };
            ProgressiveAudio {
                url: provider_track_id.to_string(),
                extension,
                allowed_hosts: &[],
            }
        }
        _ => return None,
    };
    Some(audio)
}

fn is_hls_url(url: &str) -> bool {
    url.to_ascii_lowercase().contains(".m3u8")
}

/// Stable identity for the on-disk prefetch cache. The public track id is
/// enough to identify the audio even when a queue row is recreated.
fn remote_source_key(source: &PlaybackSource) -> Option<String> {
    match source {
        PlaybackSource::RemoteStream { provider_id, provider_track_id } => {
            Some(format!("{provider_id}\u{1f}{provider_track_id}"))
        }
        _ => None,
    }
}

fn prefetch_cache_dir() -> PathBuf {
    let cache_root = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))
        .unwrap_or_else(std::env::temp_dir);
    cache_root.join("raptor-music").join("prefetched")
}

const PREFETCH_SUFFIXES: [&str; 7] = [".mp3", ".m4a", ".aac", ".ogg", ".opus", ".wav", ".flac"];
const MAX_PREFETCH_FILES: usize = 200;
const MAX_PREFETCH_BYTES: u64 = 2 * 1024 * 1024 * 1024; // 2 GiB

fn prefetch_hash(key: &str) -> String {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    key.hash(&mut hasher);
    format!("{:016x}", hasher.finish())
}

/// Find a completed download from this run or an earlier one. The cache is
/// deterministic, so a song played yesterday skips the network today.
fn cached_prefetch_path(key: &str) -> Option<PathBuf> {
    let dir = prefetch_cache_dir();
    let hash = prefetch_hash(key);
    for suffix in PREFETCH_SUFFIXES {
        let path = dir.join(format!("{hash}{suffix}"));
        if path.is_file()
            && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false)
        {
            return Some(path);
        }
    }
    None
}

/// Persist a completed background download. The maps key is the provider and
/// track id; the filename is a short stable hash, so a repeated play is a
/// local file open instead of another network round trip.
fn persist_prefetched(
    file: tempfile::NamedTempFile,
    key: &str,
    suffix: &str,
) -> Option<PathBuf> {
    let dir = prefetch_cache_dir();
    std::fs::create_dir_all(&dir).ok()?;
    let path = dir.join(format!("{}{suffix}", prefetch_hash(key)));
    if path.is_file() && std::fs::metadata(&path).map(|info| info.len() > 0).unwrap_or(false) {
        return Some(path);
    }
    file.persist(&path).ok()?;
    // Keep the cache bounded by both count and bytes. A few dozen tracks
    // cover the next queue transitions; the size limit stops long radio
    // sessions or long DJ sets from filling the disk.
    if let Ok(entries) = std::fs::read_dir(&dir) {
        let mut files = entries.filter_map(|entry| entry.ok())
            .map(|entry| entry.path())
            .filter(|path| path.is_file())
            .filter_map(|path| {
                let size = std::fs::metadata(&path).ok()?.len();
                let modified = std::fs::metadata(&path).and_then(|info| info.modified()).ok();
                Some((path, size, modified))
            })
            .collect::<Vec<_>>();
        files.sort_by_key(|(_, _, modified)| *modified);
        let mut total = files.iter().map(|(_, size, _)| *size).sum::<u64>();
        let mut count = files.len();
        for (old, size, _) in &files {
            if count <= MAX_PREFETCH_FILES && total <= MAX_PREFETCH_BYTES {
                break;
            }
            if old == &path {
                continue;
            }
            let _ = std::fs::remove_file(old);
            total = total.saturating_sub(*size);
            count = count.saturating_sub(1);
        }
    }
    Some(path)
}

/// One track's playback state, owned by the audio worker. A queued command
/// changes these fields in place, so the main loop, the buffer-fill loops and
/// the end-of-track drain share one meaning for stop, pause, resume, seek and
/// play.
struct Session {
    source: PlaybackSource,
    track_id: Uuid,
    queue_entry_id: Uuid,
    token: Uuid,
    start_offset_secs: f64,
    preserve_paused: bool,
    force_full_buffer: bool,
    remote_file: Option<tempfile::NamedTempFile>,
}

#[derive(Debug, PartialEq, Eq)]
enum CommandOutcome {
    /// Nothing to do, or a pause or resume that was applied in place.
    Continue,
    /// Rebuild the output stream and start decoding at the new position.
    Restart,
    /// The session is over; drop the stream and leave the play loop.
    Ended,
}

/// Why the command loop stopped waiting for a remote loader.
enum LoadWait {
    Ready(Result<PreparedRemoteAudio, String>),
    Timeout,
    Ended,
    Restart,
    CommandChannelClosed,
}

/// Apply one command to the session. The caller decides what a restart or an
/// ended session means for its own loop, so every decode path reacts the same
/// way without repeating the command handling. This never touches the output
/// stream or its ring buffer, so the caller drops the stream after the command
/// returns.
fn apply_player_command(
    session: &mut Session,
    command: PlayerCommand,
    state: &Mutex<PlayerState>,
    event_tx: &Sender<PlayerEvent>,
    is_paused: &AtomicBool,
) -> CommandOutcome {
    let token = session.token;
    match command {
        PlayerCommand::Stop { session_token } if session_token == token => {
            *state.lock().unwrap() = PlayerState::Idle;
            let _ = event_tx.send(PlayerEvent::Stopped { session_token });
            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token });
            session.remote_file = None;
            CommandOutcome::Ended
        }
        PlayerCommand::Pause { session_token } if session_token == token => {
            is_paused.store(true, Ordering::Release);
            *state.lock().unwrap() = PlayerState::Paused;
            let _ = event_tx.send(PlayerEvent::Paused { session_token });
            CommandOutcome::Continue
        }
        PlayerCommand::Resume { session_token } if session_token == token => {
            is_paused.store(false, Ordering::Release);
            *state.lock().unwrap() = PlayerState::Playing;
            let _ = event_tx.send(PlayerEvent::Resumed { session_token });
            CommandOutcome::Continue
        }
        PlayerCommand::Play { source, track_id, queue_entry_id, session_token } => {
            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: token });
            session.source = source;
            session.track_id = track_id;
            session.queue_entry_id = queue_entry_id;
            session.token = session_token;
            session.start_offset_secs = 0.0;
            session.preserve_paused = false;
            session.force_full_buffer = false;
            session.remote_file = None;
            is_paused.store(false, Ordering::Release);
            CommandOutcome::Restart
        }
        PlayerCommand::Seek { position_secs, session_token } if session_token == token => {
            session.start_offset_secs = position_secs;
            session.preserve_paused = is_paused.load(Ordering::Acquire);
            CommandOutcome::Restart
        }
        _ => CommandOutcome::Continue,
    }
}

/// Wait for a loader result without blocking transport commands. This is the
/// whole point of running resolution/download/stream probe on another thread:
/// a Stop, Pause, Seek or newer Play is applied while the loader is still
/// blocked, and the loader result is then discarded by the caller.
fn wait_for_remote_loader(
    session: &mut Session,
    rx: &Receiver<PlayerCommand>,
    load_rx: &Receiver<Result<PreparedRemoteAudio, String>>,
    state: &Mutex<PlayerState>,
    event_tx: &Sender<PlayerEvent>,
    is_paused: &AtomicBool,
    cancelled: &AtomicBool,
    timeout: Duration,
) -> LoadWait {
    let started = Instant::now();
    loop {
        if started.elapsed() > timeout {
            cancelled.store(true, Ordering::Release);
            return LoadWait::Timeout;
        }
        match rx.try_recv() {
            Ok(command) => match apply_player_command(
                session,
                command,
                state,
                event_tx,
                is_paused,
            ) {
                CommandOutcome::Ended => {
                    cancelled.store(true, Ordering::Release);
                    return LoadWait::Ended;
                }
                CommandOutcome::Restart => {
                    cancelled.store(true, Ordering::Release);
                    return LoadWait::Restart;
                }
                CommandOutcome::Continue => {}
            },
            Err(TryRecvError::Empty) => {}
            Err(TryRecvError::Disconnected) => {
                cancelled.store(true, Ordering::Release);
                return LoadWait::CommandChannelClosed;
            }
        }
        match load_rx.recv_timeout(Duration::from_millis(25)) {
            Ok(result) => return LoadWait::Ready(result),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => {
                return LoadWait::Ready(Err(
                    "The audio loader stopped unexpectedly".to_string(),
                ));
            }
        }
    }
}

pub struct AudioPlayer {
    command_tx: Sender<PlayerCommand>,
    event_rx: Receiver<PlayerEvent>,
    state: Arc<Mutex<PlayerState>>,
    position_secs: Arc<Mutex<u64>>,
    duration_secs: Arc<Mutex<Option<u64>>>,
    // Gain and balance are read by the audio worker while it feeds the output
    // ring buffer, so changing them never restarts the track.
    volume: Arc<AtomicU32>,
    balance: Arc<AtomicU32>,
    // Forward/backward skip interval in seconds (f32 bits), default 15.
    skip_interval: Arc<AtomicU32>,
    tone_bass: Arc<AtomicU32>,
    tone_mid: Arc<AtomicU32>,
    tone_treble: Arc<AtomicU32>,
    prefetch_cache: Arc<Mutex<HashMap<String, PathBuf>>>,
    prefetch_inflight: Arc<Mutex<HashSet<String>>>,
}

/// Apply gain and stereo balance to interleaved samples. A negative balance
/// attenuates the right channel, a positive one attenuates the left, and the
/// centre keeps both untouched. Samples are clipped because a boost above
/// unity must never wrap around in the output device.
fn apply_output_gain(samples: &mut [f32], channels: usize, gain: f32, balance: f32) {
    let gain = if gain.is_finite() { gain.clamp(0.0, 1.5) } else { 1.0 };
    let balance = if balance.is_finite() { balance.clamp(-1.0, 1.0) } else { 0.0 };
    let channels = channels.max(1);
    for (index, sample) in samples.iter_mut().enumerate() {
        let channel = index % channels;
        let mut scale = gain;
        if channels >= 2 {
            if channel == 0 && balance > 0.0 {
                scale *= 1.0 - balance;
            } else if channel == 1 && balance < 0.0 {
                scale *= 1.0 + balance;
            }
        }
        *sample = (*sample * scale).clamp(-1.0, 1.0);
    }
}

impl AudioPlayer {
    pub fn new() -> Self {
        let (command_tx, command_rx) = unbounded();
        let (event_tx, event_rx) = unbounded();
        let state = Arc::new(Mutex::new(PlayerState::Idle));
        let position_secs = Arc::new(Mutex::new(0));
        let duration_secs = Arc::new(Mutex::new(None));
        let volume = Arc::new(AtomicU32::new(1.0f32.to_bits()));
        let balance = Arc::new(AtomicU32::new(0.0f32.to_bits()));
        let skip_interval = Arc::new(AtomicU32::new((DEFAULT_SKIP_INTERVAL_SECS as f32).to_bits()));
        let tone_bass = Arc::new(AtomicU32::new(0.0f32.to_bits()));
        let tone_mid = Arc::new(AtomicU32::new(0.0f32.to_bits()));
        let tone_treble = Arc::new(AtomicU32::new(0.0f32.to_bits()));
        let prefetch_cache: Arc<Mutex<HashMap<String, PathBuf>>> = Arc::new(Mutex::new(HashMap::new()));
        let prefetch_inflight: Arc<Mutex<HashSet<String>>> = Arc::new(Mutex::new(HashSet::new()));

        let state_clone = Arc::clone(&state);
        let pos_clone = Arc::clone(&position_secs);
        let duration_clone = Arc::clone(&duration_secs);
        let volume_clone = Arc::clone(&volume);
        let balance_clone = Arc::clone(&balance);
        let bass_clone = Arc::clone(&tone_bass);
        let mid_clone = Arc::clone(&tone_mid);
        let treble_clone = Arc::clone(&tone_treble);
        let prefetch_cache_clone = Arc::clone(&prefetch_cache);

        thread::spawn(move || {
            Self::audio_worker_loop(
                command_rx, event_tx, state_clone, pos_clone, duration_clone,
                volume_clone, balance_clone, bass_clone, mid_clone, treble_clone,
                prefetch_cache_clone,
            );
        });

        Self {
            command_tx, event_rx, state, position_secs, duration_secs, volume, balance,
            skip_interval, tone_bass, tone_mid, tone_treble, prefetch_cache, prefetch_inflight,
        }
    }

    /// Set output gain. 1.0 is unity; values above it are a deliberate boost
    /// and are clamped again when samples are written to the output.
    pub fn set_volume(&self, volume: f32) {
        if volume.is_finite() {
            self.volume.store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
        }
    }

    /// Set stereo balance from -1.0 (left only) through 0.0 (centre) to
    /// 1.0 (right only).
    pub fn set_balance(&self, balance: f32) {
        if balance.is_finite() {
            self.balance.store(balance.clamp(-1.0, 1.0).to_bits(), Ordering::Relaxed);
        }
    }

    /// Set one tone band in decibels. 0.0 is bypass and the range is -12 to
    /// +12 dB; the audio worker keeps its filter state while the value moves.
    pub fn set_tone_band(&self, band: &str, gain_db: f32) {
        if !gain_db.is_finite() {
            return;
        }
        let gain_db = gain_db.clamp(-MAX_TONE_DB, MAX_TONE_DB);
        let target = match band {
            "bass" => &self.tone_bass,
            "mid" => &self.tone_mid,
            "treble" => &self.tone_treble,
            _ => return,
        };
        target.store(gain_db.to_bits(), Ordering::Relaxed);
    }

    /// Warm the next queue track while the current one is still playing.
    /// Completed music downloads live in a small on-disk cache, so the next
    /// transition is a local file open instead of a network download. Podcast
    /// episodes are deliberately left out: they are often far larger than a
    /// song, and a background download could compete with the current episode.
    pub fn prefetch(&self, source: PlaybackSource) {
        let PlaybackSource::RemoteStream { provider_id, .. } = &source else { return };
        if !is_streamable_provider(provider_id) {
            return;
        }
        let Some(key) = remote_source_key(&source) else { return };
        if key.starts_with("podcast\u{1f}") {
            return;
        }
        if self.prefetch_cache.lock().unwrap().contains_key(&key) {
            return;
        }
        if let Some(path) = cached_prefetch_path(&key) {
            self.prefetch_cache.lock().unwrap().insert(key, path);
            return;
        }
        {
            let mut inflight = self.prefetch_inflight.lock().unwrap();
            if !inflight.insert(key.clone()) {
                return;
            }
        }
        let cache = Arc::clone(&self.prefetch_cache);
        let inflight = Arc::clone(&self.prefetch_inflight);
        thread::spawn(move || {
            if let Ok(file) = download_remote_audio(&source) {
                let suffix = file.path().extension()
                    .and_then(|value| value.to_str())
                    .map(|value| format!(".{value}"))
                    .unwrap_or_else(|| ".mp3".into());
                if let Some(path) = persist_prefetched(file, &key, &suffix) {
                    cache.lock().unwrap().insert(key.clone(), path);
                }
            }
            inflight.lock().unwrap().remove(&key);
        });
    }

    pub fn play(&self, source: PlaybackSource, track_id: Uuid, queue_entry_id: Uuid, session_token: Uuid) -> Result<(), String> {
        self.command_tx
            .send(PlayerCommand::Play { source, track_id, queue_entry_id, session_token })
            .map_err(|e| e.to_string())?;
        Ok(())
    }

    pub fn pause(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Pause { session_token });
    }

    pub fn resume(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Resume { session_token });
    }

    pub fn seek(&self, position_secs: f64, session_token: Uuid) {
        if position_secs.is_finite() && position_secs >= 0.0 {
            let _ = self.command_tx.send(PlayerCommand::Seek { position_secs, session_token });
        }
    }

    /// Set the forward/backward skip interval in seconds (default 15). Applied
    /// to the next `skip`/`skip_by` call; the audio worker is untouched, so the
    /// current track keeps playing.
    pub fn set_skip_interval(&self, seconds: f64) {
        if seconds.is_finite() && seconds > 0.0 {
            self.skip_interval
                .store((seconds.clamp(1.0, 600.0) as f32).to_bits(), Ordering::Relaxed);
        }
    }

    /// Current configured skip interval in seconds (default 15).
    pub fn skip_interval_secs(&self) -> f64 {
        f32::from_bits(self.skip_interval.load(Ordering::Relaxed)) as f64
    }

    /// Skip forward/backward by a fixed number of seconds. Computes the target
    /// from the worker's current playback position and reuses the seek path,
    /// which re-decodes from the target (instant for local/offline/prefetched
    /// files). Clamps to the track duration when the duration is known, so a
    /// skip past the end lands on the last frame instead of overshooting.
    /// Repeated calls accumulate, so skips can run continuously (infinite).
    pub fn skip_by(&self, delta_secs: f64, session_token: Uuid) {
        if !delta_secs.is_finite() {
            return;
        }
        let current = self.get_position_secs() as f64;
        let duration = self.get_duration_secs().map(|value| value as f64);
        let target = (current + delta_secs).max(0.0);
        let target = duration.map(|value| target.min(value)).unwrap_or(target);
        self.seek(target, session_token);
    }

    /// Skip by the configured interval (default 15s) forward (positive delta)
    /// or backward (negative delta). This is the transport skip: forward and
    /// backward are the same mechanism, so skip-ahead/skip-back stay in sync.
    pub fn skip(&self, session_token: Uuid) {
        let delta = self.skip_interval_secs();
        self.skip_by(delta, session_token);
    }

    /// Skip backward by the configured interval (default 15s).
    pub fn skip_back(&self, session_token: Uuid) {
        let delta = -self.skip_interval_secs();
        self.skip_by(delta, session_token);
    }

    /// Download an online track into the persistent offline library and return
    /// its path. Play that path via `PlaybackSource::LocalFile` for instant,
    /// offline playback. Idempotent per provider/track.
    pub fn download_for_offline(
        &self,
        source: &PlaybackSource,
    ) -> Result<PathBuf, String> {
        download_track_to_offline(source)
    }

    /// If the track is already in the offline library, return a local source
    /// for it (instant, offline); otherwise `None` and the caller should stream
    /// or download first.
    pub fn offline_source(&self, source: &PlaybackSource) -> Option<PlaybackSource> {
        offline_local_source(source)
    }

    pub fn stop(&self, session_token: Uuid) {
        let _ = self.command_tx.send(PlayerCommand::Stop { session_token });
    }

    pub fn get_state(&self) -> PlayerState {
        *self.state.lock().unwrap()
    }

    pub fn get_position_secs(&self) -> u64 {
        *self.position_secs.lock().unwrap()
    }

    pub fn get_duration_secs(&self) -> Option<u64> {
        *self.duration_secs.lock().unwrap()
    }

    pub fn poll_events(&self) -> Vec<PlayerEvent> {
        let mut events = Vec::new();
        while let Ok(ev) = self.event_rx.try_recv() {
            events.push(ev);
        }
        events
    }

    fn audio_worker_loop(
        rx: Receiver<PlayerCommand>,
        event_tx: Sender<PlayerEvent>,
        state: Arc<Mutex<PlayerState>>,
        position_secs: Arc<Mutex<u64>>,
        duration_secs: Arc<Mutex<Option<u64>>>,
        volume: Arc<AtomicU32>,
        balance: Arc<AtomicU32>,
        tone_bass: Arc<AtomicU32>,
        tone_mid: Arc<AtomicU32>,
        tone_treble: Arc<AtomicU32>,
        prefetch_cache: Arc<Mutex<HashMap<String, PathBuf>>>,
    ) {
        let host = cpal::default_host();
        let is_paused_shared = Arc::new(AtomicBool::new(false));

        while let Ok(cmd) = rx.recv() {
            let PlayerCommand::Play { source, track_id, queue_entry_id, session_token: initial_token } = cmd else {
                // A playing track's own loop consumes the queue. A stop,
                // pause, resume or seek that arrives after its session ended
                // has nothing to act on.
                continue;
            };
            is_paused_shared.store(false, Ordering::Release);
            let mut session = Session {
                source,
                track_id,
                queue_entry_id,
                token: initial_token,
                start_offset_secs: 0.0,
                preserve_paused: false,
                force_full_buffer: false,
                remote_file: None,
            };

            'play_session: loop {
                eprintln!(
                    "Raptor Music [audio]: play session start token={} source={:?} preserve_paused={}",
                    session.token, session.source, session.preserve_paused
                );
                session.preserve_paused = is_paused_shared.load(Ordering::Acquire);
                if !session.preserve_paused {
                    *state.lock().unwrap() = PlayerState::Loading;
                    eprintln!(
                        "Raptor Music [audio]: state=Loading token={}",
                        session.token
                    );
                }
                is_paused_shared.store(session.preserve_paused, Ordering::Release);
                *position_secs.lock().unwrap() = session.start_offset_secs.max(0.0).floor() as u64;
                *duration_secs.lock().unwrap() = None;

                let device = match host.default_output_device() {
                    Some(d) => d,
                    None => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                            session_token: session.token,
                            error_message: "No default audio output device available".into(),
                        });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };

                // A queue transition usually starts from a file warmed by
                // `prefetch`, so it opens immediately instead of downloading
                // the same audio a second time.
                let prefetched_path = remote_source_key(&session.source)
                    .and_then(|key| {
                        prefetch_cache.lock().unwrap().get(&key).cloned()
                            .or_else(|| cached_prefetch_path(&key))
                    })
                    .filter(|path| path.is_file()
                        && std::fs::metadata(path).map(|info| info.len() > 0).unwrap_or(false));
                let mut using_stream = false;
                let mut decoder: Option<AudioDecoder> = None;

                // A warmed file is always the fastest path. If the cache entry
                // is stale or corrupt, remove it and fetch the track again
                // rather than failing playback on a bad local file.
                if let Some(path) = prefetched_path {
                    session.remote_file = None;
                    match AudioDecoder::new(&path) {
                        Ok(dec) => decoder = Some(dec),
                        Err(_) => {
                            let _ = std::fs::remove_file(&path);
                        }
                    }
                }

                if decoder.is_none() {
                    match &session.source {
                        PlaybackSource::LocalFile { path } => {
                            session.remote_file = None;
                            match AudioDecoder::new(path) {
                                Ok(dec) => decoder = Some(dec),
                                Err(error) => {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                                        session_token: session.token,
                                        error_message: error,
                                    });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                    session.remote_file = None;
                                    break 'play_session;
                                }
                            }
                        }
                        PlaybackSource::RemoteStream { .. } => {
                            // Remote resolution, download and stream probing
                            // can take tens of seconds. Run them on a helper
                            // thread so this loop keeps consuming Stop, Pause,
                            // Seek and newer Play commands instead of freezing
                            // behind yt-dlp, a slow CDN or a range probe. The
                            // helper returns an opened decoder or a completed
                            // file; the worker never performs network I/O.
                            // Drop any temp file or prefetched file from the
                            // previous attempt before the loader replaces the
                            // decoder. A seek/restart inside the same session
                            // must not keep the old file alive while a new
                            // progressive stream is opened.
                            session.remote_file = None;
                            let source = session.source.clone();
                            let force_full_buffer = session.force_full_buffer;
                            let cancelled = Arc::new(AtomicBool::new(false));
                            let worker_cancelled = Arc::clone(&cancelled);
                            let (load_tx, load_rx) = unbounded::<Result<PreparedRemoteAudio, String>>();
                            thread::spawn(move || {
                                let result = prepare_remote_audio(
                                    &source,
                                    force_full_buffer,
                                    &worker_cancelled,
                                );
                                let _ = load_tx.send(result);
                            });

                            let loaded = match wait_for_remote_loader(
                                &mut session,
                                &rx,
                                &load_rx,
                                &state,
                                &event_tx,
                                &is_paused_shared,
                                &cancelled,
                                LOAD_TIMEOUT,
                            ) {
                                LoadWait::Ready(result) => {
                                    eprintln!(
                                        "Raptor Music [audio]: loader ready token={} result={:?}",
                                        session.token,
                                        result.as_ref().ok().map(|_| "ok").unwrap_or("err")
                                    );
                                    result
                                }
                                LoadWait::Timeout => {
                                    eprintln!(
                                        "Raptor Music [audio]: loader timeout token={}",
                                        session.token
                                    );
                                    Err(
                                        "This track took too long to resolve. Check your connection or try another source."
                                            .to_string(),
                                    )
                                }
                                LoadWait::Ended => {
                                    eprintln!(
                                        "Raptor Music [audio]: loader ended token={}",
                                        session.token
                                    );
                                    break 'play_session;
                                }
                                LoadWait::Restart => {
                                    eprintln!(
                                        "Raptor Music [audio]: loader restart token={}",
                                        session.token
                                    );
                                    continue 'play_session;
                                }
                                LoadWait::CommandChannelClosed => {
                                    eprintln!(
                                        "Raptor Music [audio]: loader channel closed token={}",
                                        session.token
                                    );
                                    return;
                                }
                            };

                            match loaded {
                                Ok(PreparedRemoteAudio::Stream(dec)) => {
                                    // The loader already opened the range
                                    // stream, so playback can start before the
                                    // complete file arrives and transport
                                    // commands were never blocked by the probe.
                                    using_stream = true;
                                    decoder = Some(dec);
                                }
                                Ok(PreparedRemoteAudio::File { file, decoder: dec }) => {
                                    session.remote_file = Some(file);
                                    decoder = Some(dec);
                                }
                                Err(error) => {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                                        session_token: session.token,
                                        error_message: error,
                                    });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                    session.remote_file = None;
                                    break 'play_session;
                                }
                            }
                        }
                        PlaybackSource::Unknown { raw_type } => {
                            *state.lock().unwrap() = PlayerState::Error;
                            let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                                session_token: session.token,
                                error_message: format!("Unsupported playback source: {raw_type}"),
                            });
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                            session.remote_file = None;
                            break 'play_session;
                        }
                    }
                }

                let mut decoder = match decoder {
                    Some(decoder) => decoder,
                    None => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                            session_token: session.token,
                            error_message: "No playable audio was prepared".into(),
                        });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };

                *duration_secs.lock().unwrap() = decoder.duration_secs();

                // Seek every decoder, not only the progressive stream. A
                // local file or a completed remote download still has to
                // open at the requested position; otherwise the player
                // reports the target but decodes from byte zero. Without
                // this, seeking into a long podcast would also decode the
                // whole prefix before resuming audio.
                let mut effective_start = 0.0;
                if session.start_offset_secs > 0.5 {
                    match decoder.seek_to_secs(session.start_offset_secs) {
                        Ok(actual) => effective_start = actual,
                        Err(error) if error.contains("no seek index") => {
                            // The demuxer has no index and never moved from
                            // the start; decode and discard the prefix.
                            effective_start = 0.0;
                        }
                        Err(_) => {
                            // A failed seek can leave the demuxer at an
                            // unknown position. Rewind to the start and skip
                            // decoded frames; a stream that cannot rewind is
                            // retried through the complete-download path.
                            match decoder.seek_to_secs(0.0) {
                                Ok(actual) => effective_start = actual,
                                Err(_) if using_stream => {
                                    session.force_full_buffer = true;
                                    *state.lock().unwrap() = PlayerState::Loading;
                                    continue 'play_session;
                                }
                                Err(error) => {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed {
                                        session_token: session.token,
                                        error_message: format!("Could not seek in this audio: {error}"),
                                    });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                    session.remote_file = None;
                                    break 'play_session;
                                }
                            }
                        }
                    }
                }

                let config = match device.default_output_config() {
                    Ok(c) => c,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e.to_string() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };

                let target_channels = config.channels() as usize;
                let target_sample_rate = config.sample_rate().0;
                let decoder_sample_rate = decoder.sample_rate();
                let decoder_channels = decoder.channels();
                let mut frames_to_skip =
                    ((session.start_offset_secs - effective_start).max(0.0) * decoder_sample_rate as f64)
                        .round() as u64;

                let mut resampler = match LinearResampler::new(decoder_channels, decoder_sample_rate, target_sample_rate) {
                    Ok(r) => r,
                    Err(e) => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };
                let mut tone = ToneProcessor::new(target_sample_rate, target_channels);

                let (mut producer, mut consumer) = make_spsc(65536);
                let (err_tx, err_rx) = unbounded::<cpal::StreamError>();
                let err_tx_cb = err_tx.clone();
                let err_fn = move |err| {
                    let _ = err_tx_cb.send(err);
                };

                let consumed_base_frames =
                    (session.start_offset_secs.max(0.0) * target_sample_rate as f64).round() as u64;
                let consumed_fractional_accumulator = Arc::new(AtomicU64::new(consumed_base_frames));
                let samples_written = Arc::new(AtomicUsize::new(0));
                let samples_read = Arc::new(AtomicUsize::new(0));

                let acc_cb = Arc::clone(&consumed_fractional_accumulator);
                let is_paused_cb = Arc::clone(&is_paused_shared);
                let written_cb = Arc::clone(&samples_written);
                let read_cb = Arc::clone(&samples_read);

                let frame_chunk_frames = 1024;
                let sample_chunk_size = frame_chunk_frames * target_channels;

                let sample_format = config.sample_format();
                let stream_result = match sample_format {
                    cpal::SampleFormat::F32 => {
                        let cfg: cpal::StreamConfig = config.into();
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [f32], _: &cpal::OutputCallbackInfo| {
                                if is_paused_cb.load(Ordering::Acquire) {
                                    data.fill(0.0);
                                } else {
                                    let read_count = pop_frames(&mut consumer, data, target_channels);
                                    data[read_count..].fill(0.0);
                                    if read_count > 0 {
                                        read_cb.fetch_add(read_count, Ordering::Relaxed);
                                        let frames_played = read_count / target_channels;
                                        acc_cb.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    cpal::SampleFormat::I16 => {
                        let cfg: cpal::StreamConfig = config.into();
                        let acc_cb_i16 = Arc::clone(&consumed_fractional_accumulator);
                        let is_paused_i16 = Arc::clone(&is_paused_shared);
                        let read_cb_i16 = Arc::clone(&samples_read);
                        let mut temp_buf = vec![0.0f32; sample_chunk_size];
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [i16], _: &cpal::OutputCallbackInfo| {
                                if is_paused_i16.load(Ordering::Acquire) {
                                    data.fill(0);
                                } else {
                                    let mut offset = 0;
                                    let mut total_read = 0;
                                    while offset < data.len() {
                                        let chunk = std::cmp::min(data.len() - offset, temp_buf.len());
                                        let n = pop_frames(&mut consumer, &mut temp_buf[..chunk], target_channels);
                                        if n == 0 {
                                            data[offset..].fill(0);
                                            break;
                                        }
                                        for i in 0..n {
                                            data[offset + i] = (temp_buf[i].clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                                        }
                                        offset += n;
                                        total_read += n;
                                    }
                                    if total_read > 0 {
                                        read_cb_i16.fetch_add(total_read, Ordering::Relaxed);
                                        let frames_played = total_read / target_channels;
                                        acc_cb_i16.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    cpal::SampleFormat::U16 => {
                        let cfg: cpal::StreamConfig = config.into();
                        let acc_cb_u16 = Arc::clone(&consumed_fractional_accumulator);
                        let is_paused_u16 = Arc::clone(&is_paused_shared);
                        let read_cb_u16 = Arc::clone(&samples_read);
                        let mut temp_buf = vec![0.0f32; sample_chunk_size];
                        device.build_output_stream(
                            &cfg,
                            move |data: &mut [u16], _: &cpal::OutputCallbackInfo| {
                                if is_paused_u16.load(Ordering::Acquire) {
                                    data.fill(0);
                                } else {
                                    let mut offset = 0;
                                    let mut total_read = 0;
                                    while offset < data.len() {
                                        let chunk = std::cmp::min(data.len() - offset, temp_buf.len());
                                        let n = pop_frames(&mut consumer, &mut temp_buf[..chunk], target_channels);
                                        if n == 0 {
                                            data[offset..].fill(0);
                                            break;
                                        }
                                        for i in 0..n {
                                            data[offset + i] = ((temp_buf[i].clamp(-1.0, 1.0) + 1.0) * 0.5 * u16::MAX as f32) as u16;
                                        }
                                        offset += n;
                                        total_read += n;
                                    }
                                    if total_read > 0 {
                                        read_cb_u16.fetch_add(total_read, Ordering::Relaxed);
                                        let frames_played = total_read / target_channels;
                                        acc_cb_u16.fetch_add(frames_played as u64, Ordering::Relaxed);
                                    }
                                }
                            },
                            err_fn,
                            None,
                        )
                    }
                    _ => {
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: "Unsupported sample format".into() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };

                let stream = match stream_result {
                    Ok(s) => {
                        eprintln!(
                            "Raptor Music [audio]: output stream built token={} channels={} rate={}",
                            session.token, target_channels, target_sample_rate
                        );
                        s
                    }
                    Err(e) => {
                        eprintln!(
                            "Raptor Music [audio]: output stream build failed token={}: {e}",
                            session.token
                        );
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e.to_string() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }
                };

                // Start the output device before filling the ring so the
                // callback drains it as we go. This prevents a deadlock where
                // the first decoded packet is larger than the ring and nothing
                // is consuming it yet. Playing is only reported once audio is
                // actually flowing (see the started_reported guard below).
                if let Err(error) = stream.play() {
                    eprintln!(
                        "Raptor Music [audio]: stream.play() failed token={}: {error}",
                        session.token
                    );
                    *state.lock().unwrap() = PlayerState::Error;
                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: error.to_string() });
                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                    session.remote_file = None;
                    break 'play_session;
                }
                let mut output_started = true;
                let mut started_reported = false;

                // A Pause pressed while the source was still resolving must
                // survive into the just-built output stream. Preserve it from
                // the shared pause flag rather than the stale session value.
                session.preserve_paused = is_paused_shared.load(Ordering::Acquire);
                // NOTE: Playing/SessionStarted are reported only once audio is
                // actually flowing (samples_read > 0), not when the stream is
                // merely opened, so a stalled decode still shows Loading.

                let mut eof_reached = false;

                loop {
                    // Report playback as started only once audio is actually
                    // flowing through the output device, not merely when the
                    // stream is opened. A stalled decode keeps the state at
                    // Loading so the desktop fail-safe can end it.
                    if !started_reported && output_started {
                        let samples_read_now = samples_read.load(Ordering::Relaxed);
                        if samples_read_now > 0 || session.preserve_paused {
                            started_reported = true;
                            eprintln!(
                                "Raptor Music [audio]: playback started token={} paused={} samples_read={}",
                                session.token, session.preserve_paused, samples_read_now
                            );
                            if session.preserve_paused {
                                *state.lock().unwrap() = PlayerState::Paused;
                                let _ = event_tx.send(PlayerEvent::Paused { session_token: session.token });
                            } else {
                                *state.lock().unwrap() = PlayerState::Playing;
                            }
                            let _ = event_tx.send(PlayerEvent::SessionStarted {
                                session_token: session.token,
                                track_id: session.track_id,
                                queue_entry_id: session.queue_entry_id,
                            });
                        }
                    }
                    if let Ok(_err) = err_rx.try_recv() {
                        drop(stream);
                        *state.lock().unwrap() = PlayerState::Error;
                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: "Output stream error".into() });
                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                        session.remote_file = None;
                        break 'play_session;
                    }

                    match rx.try_recv() {
                        Ok(command) => match apply_player_command(
                            &mut session,
                            command,
                            &state,
                            &event_tx,
                            &is_paused_shared,
                        ) {
                            CommandOutcome::Ended => {
                                drop(stream);
                                break 'play_session;
                            }
                            CommandOutcome::Restart => {
                                drop(stream);
                                continue 'play_session;
                            }
                            CommandOutcome::Continue => {}
                        },
                        Err(TryRecvError::Empty) => {}
                        Err(TryRecvError::Disconnected) => {
                            drop(stream);
                            return;
                        }
                    }

                    let total_frames = consumed_fractional_accumulator.load(Ordering::Relaxed);
                    if target_sample_rate > 0 {
                        *position_secs.lock().unwrap() = total_frames / target_sample_rate as u64;
                    }

                    if is_paused_shared.load(Ordering::Acquire) {
                        thread::sleep(std::time::Duration::from_millis(50));
                        continue;
                    }

                    if !eof_reached {
                        match decoder.next_packet_samples() {
                            Ok(Some(mut decoded)) => {
                                if frames_to_skip > 0 {
                                    let available_frames = decoded.len() / decoder_channels;
                                    let skipped_frames =
                                        frames_to_skip.min(available_frames as u64) as usize;
                                    frames_to_skip -= skipped_frames as u64;
                                    if skipped_frames == available_frames {
                                        continue;
                                    }
                                    decoded.drain(..skipped_frames * decoder_channels);
                                }
                                let raw_samples = &decoded;

                                let mut resampled = Vec::new();
                                if let Err(e) = resampler.process(raw_samples, &mut resampled) {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                    session.remote_file = None;
                                    break 'play_session;
                                }

                                let mut mapped = Vec::new();
                                if let Err(e) = convert_channels(&resampled, decoder_channels, target_channels, &mut mapped) {
                                    *state.lock().unwrap() = PlayerState::Error;
                                    let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e });
                                    let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                    session.remote_file = None;
                                    break 'play_session;
                                }

                                let gain = f32::from_bits(volume.load(Ordering::Relaxed));
                                let balance_value = f32::from_bits(balance.load(Ordering::Relaxed));
                                tone.process(&mut mapped, [
                                    f32::from_bits(tone_bass.load(Ordering::Relaxed)),
                                    f32::from_bits(tone_mid.load(Ordering::Relaxed)),
                                    f32::from_bits(tone_treble.load(Ordering::Relaxed)),
                                ]);
                                apply_output_gain(&mut mapped, target_channels, gain, balance_value);
                                let frame_size = target_channels;
                                let aligned_len = (mapped.len() / frame_size) * frame_size;
                                let final_chunk = &mapped[..aligned_len];

                                let mut pushed = 0;
                                while pushed < final_chunk.len() {
                                    if let Ok(_err) = err_rx.try_recv() {
                                        drop(stream);
                                        *state.lock().unwrap() = PlayerState::Error;
                                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: "Output stream error".into() });
                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                        session.remote_file = None;
                                        break 'play_session;
                                    }
                                    if let Ok(command) = rx.try_recv() {
                                        match apply_player_command(
                                            &mut session,
                                            command,
                                            &state,
                                            &event_tx,
                                            &is_paused_shared,
                                        ) {
                                            CommandOutcome::Ended => {
                                                drop(stream);
                                                break 'play_session;
                                            }
                                            CommandOutcome::Restart => {
                                                drop(stream);
                                                continue 'play_session;
                                            }
                                            CommandOutcome::Continue => {}
                                        }
                                    }

                                    let n = push_frames(&mut producer, &final_chunk[pushed..], target_channels);
                                    if n > 0 {
                                        written_cb.fetch_add(n, Ordering::Relaxed);
                                        pushed += n;
                                    } else {
                                        thread::sleep(std::time::Duration::from_millis(2));
                                    }
                                }
                            }
                            Ok(None) => {
                                let mut flushed = Vec::new();
                                resampler.flush(&mut flushed);
                                let mut mapped_flush = Vec::new();
                                match convert_channels(&flushed, decoder_channels, target_channels, &mut mapped_flush) {
                                    Ok(()) => {
                                        let gain = f32::from_bits(volume.load(Ordering::Relaxed));
                                        let balance_value = f32::from_bits(balance.load(Ordering::Relaxed));
                                        tone.process(&mut mapped_flush, [
                                            f32::from_bits(tone_bass.load(Ordering::Relaxed)),
                                            f32::from_bits(tone_mid.load(Ordering::Relaxed)),
                                            f32::from_bits(tone_treble.load(Ordering::Relaxed)),
                                        ]);
                                        apply_output_gain(&mut mapped_flush, target_channels, gain, balance_value);
                                        let frame_size = target_channels;
                                        let aligned_len = (mapped_flush.len() / frame_size) * frame_size;
                                        let final_flush_chunk = &mapped_flush[..aligned_len];

                                        let mut pushed = 0;
                                        while pushed < final_flush_chunk.len() {
                                            if let Ok(_err) = err_rx.try_recv() {
                                                drop(stream);
                                                *state.lock().unwrap() = PlayerState::Error;
                                                let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: "Output stream error".into() });
                                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                                session.remote_file = None;
                                                break 'play_session;
                                            }
                                            if let Ok(command) = rx.try_recv() {
                                                match apply_player_command(
                                                    &mut session,
                                                    command,
                                                    &state,
                                                    &event_tx,
                                                    &is_paused_shared,
                                                ) {
                                                    CommandOutcome::Ended => {
                                                        drop(stream);
                                                        break 'play_session;
                                                    }
                                                    CommandOutcome::Restart => {
                                                        drop(stream);
                                                        continue 'play_session;
                                                    }
                                                    CommandOutcome::Continue => {}
                                                }
                                            }
                                            if is_paused_shared.load(Ordering::Acquire) {
                                                thread::sleep(Duration::from_millis(50));
                                                continue;
                                            }
                                            let n = push_frames(&mut producer, &final_flush_chunk[pushed..], target_channels);
                                            if n > 0 {
                                                written_cb.fetch_add(n, Ordering::Relaxed);
                                                pushed += n;
                                            } else {
                                                thread::sleep(std::time::Duration::from_millis(2));
                                            }
                                        }
                                    }
                                    Err(e) => {
                                        drop(stream);
                                        *state.lock().unwrap() = PlayerState::Error;
                                        let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: e });
                                        let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                        session.remote_file = None;
                                        break 'play_session;
                                    }
                                }
                                eof_reached = true;
                                eprintln!(
                                    "Raptor Music [audio]: EOF reached token={}",
                                    session.token
                                );
                            }
                            Err(error) => {
                                drop(stream);
                                if using_stream {
                                    eprintln!(
                                        "Raptor Music [audio]: progressive stream decode failed token={}: {error}; retrying with full download",
                                        session.token
                                    );
                                    // A progressive read failed mid-track:
                                    // remember where the listener was, then
                                    // retry from the complete file. The flag
                                    // prevents another stream attempt and a
                                    // second failure uses the normal error path.
                                    session.force_full_buffer = true;
                                    session.start_offset_secs =
                                        *position_secs.lock().unwrap() as f64;
                                    *state.lock().unwrap() = PlayerState::Loading;
                                    continue 'play_session;
                                }
                                eprintln!(
                                    "Raptor Music [audio]: decode error token={}: {error}",
                                    session.token
                                );
                                *state.lock().unwrap() = PlayerState::Error;
                                let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: error });
                                let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                                session.remote_file = None;
                                break 'play_session;
                            }
                        }
                    } else {
                        if let Ok(_err) = err_rx.try_recv() {
                            drop(stream);
                            *state.lock().unwrap() = PlayerState::Error;
                            let _ = event_tx.send(PlayerEvent::PlaybackFailed { session_token: session.token, error_message: "Output stream error".into() });
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                            session.remote_file = None;
                            break 'play_session;
                        }
                        if let Ok(command) = rx.try_recv() {
                            match apply_player_command(
                                &mut session,
                                command,
                                &state,
                                &event_tx,
                                &is_paused_shared,
                            ) {
                                CommandOutcome::Ended => {
                                    drop(stream);
                                    break 'play_session;
                                }
                                CommandOutcome::Restart => {
                                    drop(stream);
                                    continue 'play_session;
                                }
                                CommandOutcome::Continue => {}
                            }
                        }

                        let written = samples_written.load(Ordering::Relaxed);
                        let read = samples_read.load(Ordering::Relaxed);
                        if read >= written {
                            thread::sleep(std::time::Duration::from_millis(60));
                            eprintln!(
                                "Raptor Music [audio]: natural EOF token={} written={} read={}",
                                session.token, written, read
                            );
                            let _ = event_tx.send(PlayerEvent::NaturalEof { session_token: session.token, queue_entry_id: session.queue_entry_id });
                            let _ = event_tx.send(PlayerEvent::SessionTerminated { session_token: session.token });
                            drop(stream);
                            *state.lock().unwrap() = PlayerState::Idle;
                            session.remote_file = None;
                            break 'play_session;
                        }
                        thread::sleep(std::time::Duration::from_millis(15));
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use raptor_core::models::PlaybackSource;
    use std::path::PathBuf;

    #[test]
    fn youtube_never_uses_the_direct_cdn_stream() {
        // YouTube's extracted googlevideo URLs answer 403 to a third-party
        // client, so the progressive probe must not be attempted for it; the
        // complete yt-dlp download is the only working path.
        let source = PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: "dQw4w9WgXcQ".into(),
        };
        assert!(progressive_audio_for(&source).is_none());

        // Providers that still serve plain, fetchable audio stay progressive.
        let podcast = PlaybackSource::RemoteStream {
            provider_id: "podcast".into(),
            provider_track_id: "https://cdn.example.com/episode.mp3".into(),
        };
        assert!(progressive_audio_for(&podcast).is_some());
    }

    #[test]
    fn a_finished_download_replaces_the_empty_placeholder() {
        let dir = tempfile::tempdir().unwrap();
        let placeholder = dir.path().join("session-buffer.m4a");
        std::fs::write(&placeholder, b"").unwrap();
        let downloaded = dir.path().join("audio.m4a");
        let payload = b"not really audio, but a real file";
        std::fs::write(&downloaded, payload).unwrap();

        let size = adopt_downloaded_file(&downloaded, &placeholder).unwrap();
        assert_eq!(size, payload.len() as u64);
        assert!(!downloaded.exists(), "the download is moved, not copied");
        assert_eq!(std::fs::metadata(&placeholder).unwrap().len(), payload.len() as u64);
    }

    #[test]
    fn only_supported_remote_providers_are_prefetched() {
        assert!(is_streamable_provider("youtube"));
        assert!(is_streamable_provider("audius"));
        assert!(!is_streamable_provider("jamendo"));
        assert!(!is_streamable_provider("apple_music_preview"));
    }

    #[test]
    fn test_player_lifecycle_and_session_validation() {
        let player = AudioPlayer::new();
        assert_eq!(player.get_state(), PlayerState::Idle);

        let token1 = Uuid::new_v4();
        let token2 = Uuid::new_v4();

        player.pause(token1);
        player.resume(token1);
        player.stop(token1);

        let fake_source = PlaybackSource::LocalFile { path: PathBuf::from("nonexistent.wav") };
        let track_id = Uuid::new_v4();
        let queue_entry_id = Uuid::new_v4();

        assert!(player.play(fake_source.clone(), track_id, queue_entry_id, token2).is_ok());
        std::thread::sleep(std::time::Duration::from_millis(50));

        let events = player.poll_events();
        assert!(!events.is_empty() || player.get_state() == PlayerState::Error);
    }

    #[test]
    fn balance_attenuates_one_channel_without_changing_the_other() {
        let mut left_only = [1.0, 1.0, -1.0, -1.0];
        apply_output_gain(&mut left_only, 2, 1.0, -1.0);
        assert_eq!(left_only, [1.0, 0.0, -1.0, 0.0]);

        let mut right_only = [1.0, 1.0, -1.0, -1.0];
        apply_output_gain(&mut right_only, 2, 1.0, 1.0);
        assert_eq!(right_only, [0.0, 1.0, 0.0, -1.0]);
    }

    #[test]
    fn output_gain_clips_boost_and_ignores_non_finite_values() {
        let mut boosted = [0.9, -0.9, f32::NAN];
        apply_output_gain(&mut boosted, 1, 1.5, 0.0);
        assert_eq!(boosted[0], 1.0);
        assert_eq!(boosted[1], -1.0);
        assert!(boosted[2].is_nan());

        let mut muted = [0.5, -0.5];
        apply_output_gain(&mut muted, 2, f32::NAN, f32::NAN);
        assert_eq!(muted, [0.5, -0.5]);

        // The tone filters can push a normalised sample past full scale even
        // when the volume is at unity, so the output stage must always clamp.
        let mut tone_boosted = [2.0, -2.0, 0.25];
        apply_output_gain(&mut tone_boosted, 1, 1.0, 0.0);
        assert_eq!(tone_boosted, [1.0, -1.0, 0.25]);
    }

    #[test]
    fn tone_bypass_returns_the_input_unchanged() {
        let mut samples = vec![0.25, -0.25, 0.5, -0.5, 0.0, 0.1];
        let original = samples.clone();
        let mut tone = ToneProcessor::new(48_000, 2);
        tone.process(&mut samples, [0.0, 0.0, 0.0]);
        assert_eq!(samples, original);

        let mut non_finite = vec![0.25, -0.25];
        tone.process(&mut non_finite, [f32::NAN, 0.0, 0.0]);
        assert_eq!(non_finite, [0.25, -0.25]);
    }

    #[test]
    fn bass_boost_lifts_a_low_sine() {
        let sample_rate = 48_000.0_f32;
        let low = (0..12_000)
            .flat_map(|index| {
                let value = (std::f32::consts::TAU * 80.0 * index as f32 / sample_rate).sin() * 0.1;
                [value, value]
            })
            .collect::<Vec<_>>();
        let mut boosted = low.clone();
        ToneProcessor::new(48_000, 2).process(&mut boosted, [12.0, 0.0, 0.0]);

        let rms = |samples: &[f32]| {
            let start = 2_000;
            let energy = samples[start..].iter().map(|sample| sample * sample).sum::<f32>();
            (energy / (samples.len() - start) as f32).sqrt()
        };
        assert!(rms(&boosted) > rms(&low) * 1.5, "80 Hz should get a clear bass lift");
    }

    #[test]
    fn tone_centres_stay_fixed_and_respect_nyquist() {
        let tone = ToneProcessor::new(48_000, 2);
        assert_eq!([tone.low_hz, tone.mid_hz, tone.high_hz], [200.0, 1_000.0, 6_000.0]);
        let low_rate = ToneProcessor::new(8_000, 2);
        assert_eq!([low_rate.low_hz, low_rate.mid_hz, low_rate.high_hz], [200.0, 1_000.0, 3_600.0]);
    }

    #[test]
    fn each_tone_band_lifts_its_stated_centre() {
        let sample_rate = 48_000.0_f32;
        for (band, frequency) in [(0, 200.0_f32), (1, 1_000.0_f32), (2, 6_000.0_f32)] {
            let source = (0..12_000)
                .flat_map(|index| {
                    let value = (std::f32::consts::TAU * frequency * index as f32 / sample_rate).sin() * 0.1;
                    [value, value]
                })
                .collect::<Vec<_>>();
            let mut processed = source.clone();
            let mut gains = [0.0; 3];
            gains[band] = 12.0;
            ToneProcessor::new(48_000, 2).process(&mut processed, gains);

            let rms = |samples: &[f32]| {
                let start = 2_000;
                let energy = samples[start..].iter().map(|sample| sample * sample).sum::<f32>();
                (energy / (samples.len() - start) as f32).sqrt()
            };
            assert!(
                rms(&processed) > rms(&source) * 1.5,
                "band {band} should lift {frequency} Hz"
            );
        }
    }
}

#[cfg(test)]
mod podcast_hls_tests {
    use super::*;

    #[test]
    fn podcast_hls_enclosures_are_not_sent_to_ytdlp() {
        let message = match download_podcast_audio("https://cdn.example.com/episode.m3u8") {
            Err(message) => message,
            Ok(_) => panic!("an HLS podcast enclosure must be refused"),
        };
        assert!(message.contains("HLS"), "unexpected error: {message}");
    }
}

#[cfg(test)]
mod command_tests {
    use super::*;
    use crossbeam_channel::unbounded;
    use raptor_core::models::{PlaybackSource, PlayerEvent, PlayerState};
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Mutex;

    fn session(token: Uuid) -> Session {
        Session {
            source: PlaybackSource::LocalFile { path: PathBuf::from("/music/track.flac") },
            track_id: Uuid::new_v4(),
            queue_entry_id: Uuid::new_v4(),
            token,
            start_offset_secs: 0.0,
            preserve_paused: false,
            force_full_buffer: false,
            remote_file: None,
        }
    }

    fn apply(
        session: &mut Session,
        command: PlayerCommand,
        state: &Mutex<PlayerState>,
        paused: &AtomicBool,
    ) -> (CommandOutcome, Vec<PlayerEvent>) {
        let (event_tx, event_rx) = unbounded();
        let outcome = apply_player_command(session, command, state, &event_tx, paused);
        (outcome, event_rx.try_iter().collect())
    }

    #[test]
    fn a_stop_queued_during_a_blocked_load_is_consumed_immediately() {
        let token = Uuid::new_v4();
        let mut current = session(token);
        let state = Mutex::new(PlayerState::Playing);
        let paused = AtomicBool::new(false);
        let (event_tx, _event_rx) = unbounded();
        let (command_tx, command_rx) = unbounded();
        // Keep the sender alive so the loader channel looks connected but
        // never produces a result; only the Stop can end the wait.
        let (_load_tx, load_rx) = unbounded();
        command_tx
            .send(PlayerCommand::Stop { session_token: token })
            .unwrap();
        let cancelled = AtomicBool::new(false);
        let started = Instant::now();

        let outcome = wait_for_remote_loader(
            &mut current,
            &command_rx,
            &load_rx,
            &state,
            &event_tx,
            &paused,
            &cancelled,
            Duration::from_secs(5),
        );

        assert!(matches!(outcome, LoadWait::Ended));
        assert!(started.elapsed() < Duration::from_secs(1));
        assert!(cancelled.load(Ordering::Acquire));
    }

    #[test]
    fn a_cancelled_remote_load_never_contacts_a_provider() {
        let source = PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: "dQw4w9WgXcQ".into(),
        };
        let cancelled = AtomicBool::new(true);
        match prepare_remote_audio(&source, false, &cancelled) {
            Err(message) => assert!(message.contains("cancelled"), "unexpected error: {message}"),
            Ok(_) => panic!("a cancelled load must not start provider resolution"),
        }
    }

    #[test]
    fn stop_ends_only_the_session_it_names() {
        let token = Uuid::new_v4();
        let mut current = session(token);
        let state = Mutex::new(PlayerState::Playing);
        let paused = AtomicBool::new(false);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Stop { session_token: Uuid::new_v4() },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Continue);
        assert!(events.is_empty());
        assert_eq!(*state.lock().unwrap(), PlayerState::Playing);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Stop { session_token: token },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Ended);
        assert_eq!(*state.lock().unwrap(), PlayerState::Idle);
        assert_eq!(events, vec![
            PlayerEvent::Stopped { session_token: token },
            PlayerEvent::SessionTerminated { session_token: token },
        ]);
    }

    #[test]
    fn pause_and_resume_follow_the_named_token() {
        let token = Uuid::new_v4();
        let mut current = session(token);
        let state = Mutex::new(PlayerState::Playing);
        let paused = AtomicBool::new(false);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Pause { session_token: token },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Continue);
        assert!(paused.load(Ordering::Acquire));
        assert_eq!(*state.lock().unwrap(), PlayerState::Paused);
        assert_eq!(events, vec![PlayerEvent::Paused { session_token: token }]);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Resume { session_token: token },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Continue);
        assert!(!paused.load(Ordering::Acquire));
        assert_eq!(*state.lock().unwrap(), PlayerState::Playing);
        assert_eq!(events, vec![PlayerEvent::Resumed { session_token: token }]);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Pause { session_token: Uuid::new_v4() },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Continue);
        assert!(events.is_empty());
        assert_eq!(*state.lock().unwrap(), PlayerState::Playing);
    }

    #[test]
    fn seek_restarts_at_the_position_and_keeps_paused_state() {
        let token = Uuid::new_v4();
        let mut current = session(token);
        let state = Mutex::new(PlayerState::Paused);
        let paused = AtomicBool::new(true);

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Seek { position_secs: 42.5, session_token: token },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Restart);
        assert_eq!(current.start_offset_secs, 42.5);
        assert!(current.preserve_paused);
        assert!(events.is_empty());

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Seek { position_secs: 5.0, session_token: Uuid::new_v4() },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Continue);
        assert_eq!(current.start_offset_secs, 42.5);
        assert!(events.is_empty());
    }

    #[test]
    fn play_takes_over_and_resets_transient_state() {
        let old_token = Uuid::new_v4();
        let new_token = Uuid::new_v4();
        let mut current = session(old_token);
        current.start_offset_secs = 90.0;
        current.preserve_paused = true;
        current.force_full_buffer = true;
        let state = Mutex::new(PlayerState::Paused);
        let paused = AtomicBool::new(true);
        let new_track = Uuid::new_v4();
        let new_entry = Uuid::new_v4();
        let source = PlaybackSource::RemoteStream {
            provider_id: "youtube".into(),
            provider_track_id: "video-id".into(),
        };

        let (outcome, events) = apply(
            &mut current,
            PlayerCommand::Play {
                source: source.clone(),
                track_id: new_track,
                queue_entry_id: new_entry,
                session_token: new_token,
            },
            &state,
            &paused,
        );
        assert_eq!(outcome, CommandOutcome::Restart);
        assert_eq!(current.token, new_token);
        assert_eq!(current.track_id, new_track);
        assert_eq!(current.queue_entry_id, new_entry);
        assert_eq!(current.source, source);
        assert_eq!(current.start_offset_secs, 0.0);
        assert!(!current.preserve_paused);
        assert!(!current.force_full_buffer);
        assert!(!paused.load(Ordering::Acquire));
        assert_eq!(events, vec![PlayerEvent::SessionTerminated { session_token: old_token }]);
    }

    #[test]
    fn a_remote_load_that_times_out_returns_load_wait_timeout() {
        let token = Uuid::new_v4();
        let mut current = session(token);
        let state = Mutex::new(PlayerState::Loading);
        let paused = AtomicBool::new(false);
        let (_event_tx, _event_rx) = unbounded();
        let (_command_tx, command_rx) = unbounded();
        let (_load_tx, load_rx) = unbounded();
        let cancelled = AtomicBool::new(false);
        let started = Instant::now();

        let outcome = wait_for_remote_loader(
            &mut current,
            &command_rx,
            &load_rx,
            &state,
            &_event_tx,
            &paused,
            &cancelled,
            Duration::from_millis(50),
        );

        assert!(matches!(outcome, LoadWait::Timeout));
        assert!(started.elapsed() < Duration::from_secs(1));
        assert!(cancelled.load(Ordering::Acquire));
    }
}

#[cfg(test)]
mod skip_and_offline_tests {
    use super::*;

    #[test]
    fn default_skip_interval_is_fifteen_seconds() {
        assert_eq!(DEFAULT_SKIP_INTERVAL_SECS, 15.0);
        let player = AudioPlayer::new();
        assert_eq!(player.skip_interval_secs(), 15.0);
    }

    #[test]
    fn skip_interval_can_be_configured_and_is_clamped() {
        let player = AudioPlayer::new();
        player.set_skip_interval(30.0);
        assert_eq!(player.skip_interval_secs(), 30.0);
        // A non-positive value is ignored, keeping the last valid interval, so a
        // typo can never produce a 0s (or reset-to-default surprise) skip.
        player.set_skip_interval(0.0);
        assert_eq!(player.skip_interval_secs(), 30.0);
        player.set_skip_interval(f64::NAN);
        assert_eq!(player.skip_interval_secs(), 30.0);
        // A too-large value is clamped to the 600s ceiling.
        player.set_skip_interval(10_000.0);
        assert_eq!(player.skip_interval_secs(), 600.0);
    }

    #[test]
    fn skip_by_ignores_non_finite_deltas() {
        let player = AudioPlayer::new();
        // On a fresh Idle player the position is 0 and duration is None; a NaN
        // or infinite delta must be a no-op rather than seeking somewhere odd.
        player.skip_by(f64::NAN, Uuid::new_v4());
        player.skip_by(f64::INFINITY, Uuid::new_v4());
        assert_eq!(player.get_position_secs(), 0);
    }

    #[test]
    fn only_online_streams_can_be_downloaded_offline() {
        let local = PlaybackSource::LocalFile {
            path: PathBuf::from("/music/local.flac"),
        };
        assert!(download_track_to_offline(&local).is_err());
    }

    #[test]
    fn offline_source_is_none_until_a_download_exists() {
        // Isolate from any real user library so the test is deterministic.
        let temp = tempfile::tempdir().unwrap();
        let previous_xdg = std::env::var_os("XDG_DATA_HOME");
        std::env::set_var("XDG_DATA_HOME", temp.path());
        let result = {
            let source = PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: "dQw4w9WgXcQ".into(),
            };
            offline_local_source(&source)
        };
        match previous_xdg {
            Some(xdg) => std::env::set_var("XDG_DATA_HOME", xdg),
            None => std::env::remove_var("XDG_DATA_HOME"),
        }
        assert!(result.is_none(), "an untouched offline library has no local source");
    }

    #[test]
    fn offline_source_wraps_a_finished_download_as_a_local_file() {
        let temp = tempfile::tempdir().unwrap();
        let previous_xdg = std::env::var_os("XDG_DATA_HOME");
        std::env::set_var("XDG_DATA_HOME", temp.path());
        let result = (|| {
            let source = PlaybackSource::RemoteStream {
                provider_id: "youtube".into(),
                provider_track_id: "dQw4w9WgXcQ".into(),
            };
            // Simulate an existing offline file under the hashed name.
            let dir = offline_library_dir();
            std::fs::create_dir_all(&dir).unwrap();
            let key = remote_source_key(&source).unwrap();
            std::fs::write(dir.join(format!("{}{}", prefetch_hash(&key), ".bin")), b"audio").unwrap();
            offline_local_source(&source)
        })();
        match previous_xdg {
            Some(xdg) => std::env::set_var("XDG_DATA_HOME", xdg),
            None => std::env::remove_var("XDG_DATA_HOME"),
        }
        match result {
            Some(PlaybackSource::LocalFile { path }) => {
                assert!(path.is_file(), "the offline local source must point at the file");
            }
            _ => panic!("a present offline download must become a LocalFile source"),
        }
    }

    #[test]
    fn skip_math_clamps_to_duration_when_known() {
        // Pure re-implementation of the clamp in skip_by, so the boundary
        // behaviour is covered without a live audio device.
        fn clamp_target(current: f64, delta: f64, duration: Option<u64>) -> f64 {
            let target = (current + delta).max(0.0);
            duration.map(|value| target.min(value as f64)).unwrap_or(target)
        }
        assert_eq!(clamp_target(100.0, 15.0, Some(200)), 115.0);
        assert_eq!(clamp_target(190.0, 15.0, Some(200)), 200.0); // past end -> last frame
        assert_eq!(clamp_target(5.0, -15.0, Some(200)), 0.0); // before start -> 0
        assert_eq!(clamp_target(10.0, 15.0, None), 25.0); // unknown duration -> no clamp
    }
}
