//! Progressive HTTP audio source for the native player.
//!
//! A normal download has to finish before the decoder sees its first byte.
//! This source lets Symphonia read the same remote file as an HTTP range
//! stream, so playback can start after a small probe instead of after the
//! whole song or podcast episode. Every failure before or during streaming is
//! reported as an I/O error so the player can retry through the complete
//! download path.

use crate::cancel::{CancelToken, CANCELLED_MESSAGE};
use reqwest::blocking::{Client, Response};
use reqwest::header::{CONTENT_RANGE, CONTENT_TYPE, RANGE};
use std::io::{self, Read, Seek, SeekFrom};
use std::sync::Mutex;
use std::time::Duration;
use symphonia::core::io::MediaSource;

/// Fetch remote audio in bounded ranges instead of one response that can stay
/// open for hours. A stalled server therefore becomes a full-buffer fallback
/// within one chunk timeout, and Stop is not stuck behind a six-hour read.
const STREAM_CHUNK_BYTES: u64 = 1024 * 1024;

/// A single remote file opened as a seekable byte source.
///
/// The source issues a one-byte range probe to discover the total length and
/// content type, then requests the remaining bytes on demand. Servers that do
/// not honour ranges still work for forward playback: a normal 200 response is
/// consumed from its beginning. Seeking on such a response is disabled.
pub struct HttpMediaSource {
    client: Client,
    cancel: CancelToken,
    url: reqwest::Url,
    allowed_hosts: Vec<String>,
    max_bytes: u64,
    state: Mutex<StreamState>,
}

struct StreamState {
    position: u64,
    len: Option<u64>,
    response: Option<Response>,
    finished: bool,
}

impl HttpMediaSource {
    fn lock_state(&self) -> io::Result<std::sync::MutexGuard<'_, StreamState>> {
        self.state
            .lock()
            .map_err(|_| io::Error::other("audio stream lock poisoned"))
    }

    pub fn new(
        url: &str,
        max_bytes: u64,
        allowed_hosts: &[&str],
        cancel: CancelToken,
    ) -> Result<Self, String> {
        cancel.check()?;
        let parsed = validate_https_url(url, allowed_hosts)?;
        let client = crate::http::public_http_client_builder()
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .connect_timeout(Duration::from_secs(10))
            // Each request is at most one bounded range, so a stalled read
            // cannot hold the audio worker for the length of a podcast.
            .timeout(Duration::from_secs(30))
            .redirect(stream_redirect_policy(allowed_hosts))
            .build()
            .map_err(|error| format!("Could not initialize progressive audio: {error}"))?;

        // Ask for one byte. A 206 response tells us the exact total size; a
        // server that ignores Range answers 200 with the full Content-Length.
        cancel.check()?;
        let probe = client
            .get(parsed.clone())
            .header(RANGE, "bytes=0-0")
            .send()
            .map_err(|error| format!("The audio stream is unavailable: {error}"))?;
        let final_url = validate_https_url(probe.url().as_str(), allowed_hosts)?;
        let status = probe.status();
        if status == reqwest::StatusCode::RANGE_NOT_SATISFIABLE {
            let total = probe
                .headers()
                .get(CONTENT_RANGE)
                .and_then(|value| value.to_str().ok())
                .and_then(parse_content_range_total);
            if let Some(total) = total {
                if total == 0 {
                    return Err("The audio host returned an empty stream".into());
                }
                if total > max_bytes {
                    return Err("This audio is larger than Raptor Music's progressive playback limit".into());
                }
                return Ok(Self {
                    client,
                    cancel,
                    url: final_url,
                    allowed_hosts: allowed_hosts.iter().map(|host| host.to_string()).collect(),
                    max_bytes,
                    state: Mutex::new(StreamState {
                        position: 0,
                        len: Some(total),
                        response: None,
                        finished: false,
                    }),
                });
            }
            return Err("The audio host rejected the stream range request".into());
        }
        if !status.is_success() {
            return Err(format!("The audio host returned HTTP {status}"));
        }
        reject_html_response(&probe)?;
        let len = probe
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|value| value.to_str().ok())
            .and_then(parse_content_range_total)
            .or_else(|| {
                // Only a 200 response carries the complete resource length in
                // Content-Length. On a 206 it is the length of the one-byte
                // slice and must never be treated as the file size.
                (status == reqwest::StatusCode::OK)
                    .then(|| probe.content_length())
                    .flatten()
            })
            .ok_or_else(|| {
                "The audio host did not advertise a length; using complete buffering for safety"
                    .to_string()
            })?;
        if len == 0 {
            return Err("The audio host returned an empty stream".into());
        }
        if len > max_bytes {
            return Err("This audio is larger than Raptor Music's progressive playback limit".into());
        }

        // The probe response is deliberately dropped: for a 206 it contains
        // only one byte, and for a 200 keeping it would make the first real
        // read begin with the probe's body instead of clean decoder input.
        drop(probe);
        Ok(Self {
            client,
            cancel,
            url: final_url,
            allowed_hosts: allowed_hosts.iter().map(|host| host.to_string()).collect(),
            max_bytes,
            state: Mutex::new(StreamState {
                position: 0,
                len: Some(len),
                response: None,
                finished: false,
            }),
        })
    }
}

impl Read for HttpMediaSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        let mut state = self.lock_state()?;
        let mut reopen_attempts = 0u8;

        loop {
            if self.cancel.is_cancelled() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, CANCELLED_MESSAGE));
            }
            if state.finished {
                return Ok(0);
            }
            if state.len.is_some_and(|len| state.position >= len) {
                state.finished = true;
                return Ok(0);
            }
            if state.response.is_none() {
                let position = state.position;
                let allowed_hosts = self.allowed_hosts.iter().map(String::as_str).collect::<Vec<_>>();
                match open_at(
                    &self.client,
                    &self.url,
                    position,
                    state.len,
                    &allowed_hosts,
                    &self.cancel,
                ) {
                    Ok(response) => {
                        if state.len.is_none() {
                            state.len = response
                                .headers()
                                .get(CONTENT_RANGE)
                                .and_then(|value| value.to_str().ok())
                                .and_then(parse_content_range_total)
                                .or_else(|| {
                                    (response.status() == reqwest::StatusCode::OK)
                                        .then(|| response.content_length())
                                        .flatten()
                                })
                                .map(|len| len.saturating_add(position));
                            if state.len.is_some_and(|len| len > self.max_bytes) {
                                return Err(io::Error::other(
                                    "This audio is larger than Raptor Music's progressive playback limit",
                                ));
                            }
                        }
                        state.response = Some(response);
                    }
                    Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => {
                        if state.len.is_some_and(|len| state.position < len) {
                            return Err(io::Error::new(
                                io::ErrorKind::ConnectionAborted,
                                "progressive audio ended before its advertised length",
                            ));
                        }
                        state.finished = true;
                        return Ok(0);
                    }
                    Err(error) => return Err(error),
                }
            }

            let Some(response) = state.response.as_mut() else {
                continue;
            };
            match response.read(buf) {
                Ok(0) => {
                    state.response = None;
                    let more_expected = state.len.is_some_and(|len| state.position < len);
                    if more_expected && reopen_attempts == 0 {
                        reopen_attempts += 1;
                        continue;
                    }
                    if more_expected {
                        // A complete-file retry is safer than telling the
                        // player that a truncated song/episode simply ended.
                        return Err(io::Error::new(
                            io::ErrorKind::ConnectionAborted,
                            "progressive audio ended before its advertised length",
                        ));
                    }
                    state.finished = true;
                    return Ok(0);
                }
                Ok(read) => {
                    let next = state.position.saturating_add(read as u64);
                    if next > self.max_bytes {
                        return Err(io::Error::other(
                            "This audio is larger than Raptor Music's progressive playback limit",
                        ));
                    }
                    state.position = next;
                    return Ok(read);
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) if reopen_attempts == 0 => {
                    // One reconnect at the current byte offset covers a
                    // dropped keep-alive connection without hiding a genuinely
                    // broken stream. A second failure goes back to the player,
                    // which retries with a complete download.
                    state.response = None;
                    reopen_attempts += 1;
                }
                Err(error) => return Err(error),
            }
        }
    }
}

impl Seek for HttpMediaSource {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let mut state = self.lock_state()?;
        let target = match from {
            SeekFrom::Start(position) => position as i128,
            SeekFrom::Current(delta) => state.position as i128 + delta as i128,
            SeekFrom::End(delta) => {
                let Some(len) = state.len else {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "audio stream length is unknown",
                    ));
                };
                len as i128 + delta as i128
            }
        };
        if target < 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "cannot seek before the start of the audio stream",
            ));
        }
        let target = target as u64;
        let target = state.len.map(|len| target.min(len)).unwrap_or(target);
        state.position = target;
        state.response = None;
        state.finished = false;
        Ok(target)
    }
}

impl MediaSource for HttpMediaSource {
    fn is_seekable(&self) -> bool {
        self.state.lock().map(|state| state.len.is_some()).unwrap_or(false)
    }

    fn byte_len(&self) -> Option<u64> {
        self.state.lock().ok().and_then(|state| state.len)
    }
}

fn open_at(
    client: &Client,
    url: &reqwest::Url,
    position: u64,
    len: Option<u64>,
    allowed_hosts: &[&str],
    cancel: &CancelToken,
) -> io::Result<Response> {
    if cancel.is_cancelled() {
        return Err(io::Error::new(io::ErrorKind::Interrupted, CANCELLED_MESSAGE));
    }
    let mut request = client.get(url.clone());
    if let Some(len) = len {
        let end = position
            .saturating_add(STREAM_CHUNK_BYTES - 1)
            .min(len.saturating_sub(1));
        if position <= end {
            request = request.header(RANGE, format!("bytes={position}-{end}"));
        }
    } else if position > 0 {
        request = request.header(RANGE, format!("bytes={position}-"));
    }
    let mut response = request.send().map_err(io::Error::other)?;
    validate_https_url(response.url().as_str(), allowed_hosts).map_err(io::Error::other)?;
    let status = response.status();
    if status == reqwest::StatusCode::RANGE_NOT_SATISFIABLE {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "audio host has no bytes at the requested position",
        ));
    }
    if !status.is_success() {
        return Err(io::Error::other(format!("The audio host returned HTTP {status}")));
    }
    reject_html_response(&response).map_err(io::Error::other)?;

    if position > 0 && status == reqwest::StatusCode::OK {
        // The host ignored Range. Discard the bytes before the requested
        // position instead of playing the file from the beginning.
        let skipped = io::copy(&mut response.by_ref().take(position), &mut io::sink())?;
        if skipped != position {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "audio stream ended before the requested position",
            ));
        }
    } else if position > 0 {
        if let Some(start) = response
            .headers()
            .get(CONTENT_RANGE)
            .and_then(|value| value.to_str().ok())
            .and_then(parse_content_range_start)
        {
            if start > position {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "audio host returned a range after the requested position",
                ));
            }
            if start < position {
                let skipped = io::copy(&mut response.by_ref().take(position - start), &mut io::sink())?;
                if skipped != position - start {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "audio stream ended inside the skipped range",
                    ));
                }
            }
        }
    }
    Ok(response)
}

fn reject_html_response(response: &Response) -> Result<(), String> {
    if let Some(content_type) = response
        .headers()
        .get(CONTENT_TYPE)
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
    Ok(())
}

fn validate_https_url(value: &str, allowed_hosts: &[&str]) -> Result<reqwest::Url, String> {
    raptor_core::net::validate_public_https_url(value, allowed_hosts)
}

/// A redirect can point at loopback or a private service even when the first
/// URL is safe. Check every hop with the same rules before reqwest follows it,
/// so an untrusted media URL cannot make the app probe the local network.
fn stream_redirect_policy(allowed_hosts: &[&str]) -> reqwest::redirect::Policy {
    let allowed_hosts = allowed_hosts.iter().map(|host| host.to_string()).collect::<Vec<_>>();
    reqwest::redirect::Policy::custom(move |attempt| {
        if attempt.previous().len() >= 5 {
            return attempt.error("too many audio stream redirects");
        }
        let hosts = allowed_hosts.iter().map(String::as_str).collect::<Vec<_>>();
        if raptor_core::net::is_public_https_url(attempt.url().as_str(), &hosts) {
            attempt.follow()
        } else {
            attempt.error("the audio stream redirected to an unsafe address")
        }
    })
}

fn parse_content_range_total(value: &str) -> Option<u64> {
    value.rsplit_once('/')?.1.trim().parse().ok()
}

fn parse_content_range_start(value: &str) -> Option<u64> {
    let range = value.strip_prefix("bytes ")?;
    let start = range.split_once('-')?.0.trim();
    start.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_content_range_totals() {
        assert_eq!(parse_content_range_total("bytes 0-0/12345"), Some(12345));
        assert_eq!(parse_content_range_total("bytes 10-20/*"), None);
        assert_eq!(parse_content_range_total("not a range"), None);
    }

    #[test]
    fn parses_content_range_starts() {
        assert_eq!(parse_content_range_start("bytes 420-999/1000"), Some(420));
        assert_eq!(parse_content_range_start("bytes */1000"), None);
    }

    #[test]
    fn rejects_local_and_private_audio_hosts() {
        for url in [
            "https://127.0.0.1/song.mp3",
            "https://10.1.2.3/song.mp3",
            "https://169.254.1.1/song.mp3",
            "https://[::1]/song.mp3",
            "https://[fd00::1]/song.mp3",
            "https://[::ffff:127.0.0.1]/song.mp3",
        ] {
            assert!(
                validate_https_url(url, &[]).is_err(),
                "{url} should not be accepted as an audio stream"
            );
        }
    }

    #[test]
    fn accepts_only_plain_https_urls_on_allowed_hosts() {
        assert!(validate_https_url("https://cdn.example.com/song.mp3", &[]).is_ok());
        assert!(validate_https_url("https://cdn.example.com/song.mp3", &["example.com"]).is_ok());
        assert!(validate_https_url("https://example.com/song.mp3", &["example.com"]).is_ok());
        for url in [
            "http://cdn.example.com/song.mp3",
            "https://user:pass@cdn.example.com/song.mp3",
            "https://cdn.example.com:8443/song.mp3",
        ] {
            assert!(
                validate_https_url(url, &[]).is_err(),
                "{url} should be rejected"
            );
        }
        for url in [
            "https://cdn.example.com.evil.test/song.mp3",
            "https://evil-example.com/song.mp3",
        ] {
            assert!(
                validate_https_url(url, &["example.com"]).is_err(),
                "{url} should not match the allowlist"
            );
        }
    }
}
