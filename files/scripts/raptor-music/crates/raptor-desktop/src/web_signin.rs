//! In-app account sign-in for Spotify and YouTube Music.
//!
//! Spotify's public web-player client does not accept a loopback redirect, so
//! the old browser/PKCE flow stopped at Spotify's error page. Instead, Raptor
//! Music signs in inside its own window: the user gets the normal provider
//! login page, and the access token the official web player requests for its
//! own session is captured from that page. No developer app, redirect URI, API
//! key, TOTP secret or system browser is involved.
//!
//! YouTube Music has no reusable public OAuth client either. Raptor Music
//! opens the real YouTube Music site in its own window, waits for the account
//! avatar to appear, and saves the provider's own session cookies to a private
//! Netscape cookie file. yt-dlp is then given that file for search and
//! playback, so the connected account (subscriptions, age-restricted items,
//! playlists) works without a Google developer project.
//!
//! Nothing here writes a token or a cookie value to a log, an error message or
//! the UI. The cookie file is created `0600` under the user's data directory.

use std::collections::HashSet;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tao::dpi::LogicalSize;
use tao::event::{Event, WindowEvent};
use tao::event_loop::{ControlFlow, EventLoopBuilder};
use tao::platform::run_return::EventLoopExtRunReturn;
use tao::window::WindowBuilder;
use wry::WebViewBuilder;

/// A sign-in attempt should never leave a hidden window running forever.
const LOGIN_TIMEOUT: Duration = Duration::from_secs(5 * 60);
/// How often the event loop checks whether the page posted a session.
const POLL_INTERVAL: Duration = Duration::from_millis(200);
/// Give the browser a moment to commit the login cookies before reading them.
const COOKIE_SETTLE_DELAY: Duration = Duration::from_millis(750);

const SPOTIFY_LOGIN_URL: &str =
    "https://accounts.spotify.com/en/login?continue=https%3A%2F%2Fopen.spotify.com%2F";
const YOUTUBE_MUSIC_URL: &str = "https://music.youtube.com/";
const SPOTIFY_ACCOUNT_URL: &str = "https://api.spotify.com/v1/me";
/// The helper prints exactly one marker line so GTK/WebKit diagnostics on
/// stdout can never be mistaken for the session payload.
const SIGNIN_RESULT_MARKER: &str = "RAPTOR_SIGNIN_RESULT=";

/// The Spotify session the listener just signed in with.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SpotifyWebSession {
    pub access_token: String,
    pub expires_at_unix: u64,
    pub display_name: Option<String>,
}

/// The YouTube Music session saved for yt-dlp.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct YouTubeMusicWebSession {
    pub cookie_file: PathBuf,
    pub account_name: Option<String>,
}

// The Spotify web player obtains its own bearer token from Spotify's token
// endpoint. Rather than reproducing Spotify's rotating TOTP secret, capture
// that response inside the signed-in page and forward only the non-anonymous
// token to Rust. The wrapper leaves every response untouched and only reads
// JSON bodies, so media and images still stream normally.
const SPOTIFY_INITIALIZATION_SCRIPT: &str = r#"
(function () {
  if (window.__raptorSpotifySignIn) return;
  window.__raptorSpotifySignIn = true;
  var sent = false;

  function inspect(text) {
    if (sent || !text || text.length > 200000 || text.indexOf('accessToken') === -1) return;
    try {
      var data = JSON.parse(text);
      if (!data || data.isAnonymous === true) return;
      if (typeof data.accessToken !== 'string' || data.accessToken.length < 20) return;
      sent = true;
      window.ipc.postMessage(JSON.stringify({
        provider: 'spotify',
        accessToken: data.accessToken,
        expiresAt: data.accessTokenExpirationTimestampMs || data.expiresAt || 0
      }));
    } catch (_) {}
  }

  function inspectMaybeJson(text, contentType) {
    if (!contentType || contentType.indexOf('json') === -1) return;
    inspect(text);
  }

  var originalFetch = window.fetch;
  if (originalFetch) {
    window.fetch = function () {
      var args = arguments;
      return originalFetch.apply(window, args).then(function (response) {
        try {
          var contentType = response.headers.get('content-type') || '';
          if (contentType.indexOf('json') !== -1) {
            response.clone().text().then(function (text) {
              inspectMaybeJson(text, contentType);
            }).catch(function () {});
          }
        } catch (_) {}
        return response;
      });
    };
  }

  var OriginalXhr = window.XMLHttpRequest;
  if (OriginalXhr) {
    var originalOpen = OriginalXhr.prototype.open;
    OriginalXhr.prototype.open = function () {
      var xhr = this;
      xhr.addEventListener('load', function () {
        try {
          if (xhr.responseText && xhr.responseText.length <= 200000) {
            inspectMaybeJson(xhr.responseText, xhr.getResponseHeader('content-type') || '');
          }
        } catch (_) {}
      });
      return originalOpen.apply(xhr, arguments);
    };
  }

  // Ask the signed-in page for the same token its own web player uses. The
  // endpoint answers isAnonymous=true until login completes, so retry on a
  // timer instead of depending on a specific account-widget selector.
  var attempts = 0;
  var timer = setInterval(function () {
    if (sent) {
      clearInterval(timer);
      return;
    }
    attempts += 1;
    if (attempts > 90) {
      clearInterval(timer);
      return;
    }
    if (location.hostname !== 'open.spotify.com' || location.protocol !== 'https:') return;
    fetch('/get_access_token?reason=transport&productType=web_player', {
      credentials: 'include',
      headers: { 'Accept': 'application/json' }
    }).then(function (response) {
      return response.text();
    }).then(function (text) {
      inspectMaybeJson(text, 'application/json');
    }).catch(function () {});
  }, 2500);
})();
"#;

const YOUTUBE_MUSIC_INITIALIZATION_SCRIPT: &str = r#"
(function () {
  if (window.__raptorYoutubeMusicSignIn) return;
  window.__raptorYoutubeMusicSignIn = true;
  var stopped = false;
  var timer = setInterval(function () {
    if (stopped) return;
    if (location.hostname !== 'music.youtube.com') return;
    if (location.protocol !== 'https:') return;
    var bar = document.querySelector('ytmusic-nav-bar');
    if (!bar) return;
    // Signed-out YouTube Music shows a "Sign in" action and no account
    // button. A generic image or logo is not accepted as an account avatar.
    var avatar = bar.querySelector('#avatar-btn') ||
      bar.querySelector('button[aria-label*="Account"]');
    if (!avatar) return;
    var barText = (bar.innerText || '').toLowerCase();
    if (barText.indexOf('sign in') !== -1) return;
    // An account avatar is enough to hand the session over. Google gives
    // many accounts a generated letter avatar that is not hosted on ggpht
    // or googleusercontent, so requiring a photo URL would leave those users
    // stuck on the sign-in window forever. Rust still validates the saved
    // cookies (SAPISID/SID/...) before accepting this session, so a
    // signed-out page cannot produce a usable login just by having an avatar.
    var image = avatar.tagName === 'IMG' ? avatar : (avatar.querySelector ? avatar.querySelector('img') : null);
    var generic = /^(account|account menu|sign in|avatar image|profile|google account)$/i;
    // A generic aria-label can sit beside a perfectly good account name in the
    // image alt (and vice versa), so examine every label the avatar exposes
    // instead of trusting the first one.
    var labels = [
      avatar.getAttribute ? (avatar.getAttribute('aria-label') || '') : '',
      avatar.getAttribute ? (avatar.getAttribute('title') || '') : '',
      image ? (image.alt || '') : ''
    ].map(function (value) { return String(value || '').trim(); })
     .filter(function (value) { return value.length > 0 && !generic.test(value); });
    // No named label is not proof of an account; posting would close the
    // window before the user can finish signing in.
    if (labels.length === 0) return;
    var name = labels[0];
    stopped = true;
    clearInterval(timer);
    window.ipc.postMessage(JSON.stringify({
      provider: 'ytmusic',
      accountName: String(name).slice(0, 160)
    }));
  }, 2000);
  setTimeout(function () {
    stopped = true;
    clearInterval(timer);
  }, 295000);
})();
"#;

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// Builds the login window's event loop. On Linux the loop is allowed on the
/// worker thread that opens the window, matching the embedded player.
fn build_event_loop() -> tao::event_loop::EventLoop<()> {
    let mut builder = EventLoopBuilder::new();
    #[cfg(target_os = "linux")]
    {
        use tao::platform::unix::EventLoopBuilderExtUnix;
        builder.with_any_thread(true);
    }
    builder.build()
}

/// Only ordinary HTTPS pages and the empty initial page may be loaded in a
/// provider login window. A page cannot navigate the window to a local file,
/// a custom scheme or a plaintext origin.
fn allowed_navigation(url: &str) -> bool {
    url.starts_with("https://") || url == "about:blank"
}

/// Runs one provider window until the injected script posts a message, the
/// listener closes it, or the five-minute timeout expires.
fn run_login_window(
    title: &str,
    width: f64,
    height: f64,
    url: &str,
    script: &str,
    allowed_ipc_hosts: &'static [&'static str],
) -> Result<(String, Option<tao::window::Window>, wry::WebView), String> {
    let message: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let message_for_ipc = Arc::clone(&message);
    let message_for_loop = Arc::clone(&message);
    let mut event_loop = build_event_loop();
    let window = WindowBuilder::new()
        .with_title(title)
        .with_inner_size(LogicalSize::new(width, height))
        .build(&event_loop)
        .map_err(|error| format!("Could not open the sign-in window: {error}"))?;
    let webview = WebViewBuilder::new()
        .with_url(url)
        .with_initialization_script(script)
        .with_navigation_handler(|url: String| allowed_navigation(&url))
        .with_new_window_req_handler(|_| false)
        .with_ipc_handler(move |request| {
            // On Linux the request URL is the main-frame URL. When it is
            // available, only the provider's own page may hand us a session.
            if let Some(host) = request.uri().host() {
                let host = host.to_ascii_lowercase();
                if !allowed_ipc_hosts.iter().any(|allowed| host == *allowed) {
                    return;
                }
            }
            let body = request.body().clone();
            if body.len() > 16 * 1024 {
                return;
            }
            let mut slot = match message_for_ipc.lock() {
                Ok(slot) => slot,
                Err(poisoned) => poisoned.into_inner(),
            };
            if slot.is_none() {
                *slot = Some(body);
            }
        })
        .build(&window)
        .map_err(|error| format!("Could not open the provider sign-in page: {error}"))?;

    let deadline = Instant::now() + LOGIN_TIMEOUT;
    let mut seen_at: Option<Instant> = None;
    // `run()` never returns, but the cookie store and the session payload are
    // read after the window closes, so leave control flow to the caller.
    let _exit_code = event_loop.run_return(move |event, _, control_flow| {
        let now = Instant::now();
        if now >= deadline {
            *control_flow = ControlFlow::Exit;
            return;
        }
        if let Event::WindowEvent {
            event: WindowEvent::CloseRequested,
            ..
        } = event
        {
            *control_flow = ControlFlow::Exit;
            return;
        }
        let has_message = match message_for_loop.lock() {
            Ok(slot) => slot.is_some(),
            Err(poisoned) => poisoned.into_inner().is_some(),
        };
        if has_message {
            // Let the provider finish writing its session cookies before the
            // window closes; the YouTube path reads them immediately after.
            match seen_at {
                Some(first_seen) if now.duration_since(first_seen) >= COOKIE_SETTLE_DELAY => {
                    *control_flow = ControlFlow::Exit;
                    return;
                }
                Some(_) => {}
                None => seen_at = Some(now),
            }
        }
        *control_flow = ControlFlow::WaitUntil(now + POLL_INTERVAL);
    });

    let body = match message.lock() {
        Ok(mut slot) => slot.take(),
        Err(poisoned) => poisoned.into_inner().take(),
    };
    let Some(body) = body else {
        // WebKitGTK can deadlock when a WebView is destroyed before it has
        // finished loading (fixed in newer wry releases). A closed/timed-out
        // login is rare; leaking that one view is safer than freezing the app.
        std::mem::forget(webview);
        std::mem::forget(window);
        return Err("The provider sign-in window closed before a session was received".to_string());
    };
    Ok((body, Some(window), webview))
}

/// Parses the token payload the Spotify web player keeps for the signed-in
/// listener. Kept pure so it can be tested without a display or a network.
fn parse_spotify_token_payload(payload: &str, now: u64) -> Result<(String, u64), String> {
    let value: serde_json::Value = serde_json::from_str(payload)
        .map_err(|_| "Spotify returned an unreadable sign-in session".to_string())?;
    if value
        .get("isAnonymous")
        .and_then(serde_json::Value::as_bool)
        == Some(true)
    {
        return Err("Spotify is still signed out; finish signing in and try again".into());
    }
    let token = value
        .get("accessToken")
        .and_then(serde_json::Value::as_str)
        .map(str::trim)
        .filter(|token| {
            (20..=4096).contains(&token.len())
                && token
                    .chars()
                    .all(|ch| !ch.is_control() && !ch.is_whitespace())
        })
        .ok_or_else(|| "Spotify did not return an account session".to_string())?;

    let expires_at_raw = value
        .get("expiresAt")
        .or_else(|| value.get("accessTokenExpirationTimestampMs"))
        .and_then(|raw| {
            raw.as_u64()
                .or_else(|| raw.as_str().and_then(|text| text.parse::<u64>().ok()))
        })
        .unwrap_or(0);
    // Spotify has returned both seconds and milliseconds from this endpoint
    // over the years. Anything below 10^11 is a Unix timestamp in seconds.
    let expires_at_unix = if expires_at_raw > 10_000_000_000 {
        expires_at_raw / 1_000
    } else if expires_at_raw > 0 {
        expires_at_raw
    } else {
        value.get("expiresIn")
            .and_then(|raw| raw.as_u64()
                .or_else(|| raw.as_str().and_then(|text| text.parse::<u64>().ok())))
            .map(|seconds| now.saturating_add(seconds))
            .unwrap_or_else(|| now.saturating_add(3_600))
    };
    if expires_at_unix <= now.saturating_add(5) {
        return Err("Spotify returned an expired sign-in session".into());
    }
    if expires_at_unix > now.saturating_add(24 * 60 * 60) {
        return Err("Spotify returned an invalid sign-in lifetime".into());
    }
    Ok((token.to_string(), expires_at_unix))
}

fn safe_display_name(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .chars()
        .filter(|ch| !ch.is_control())
        .take(120)
        .collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned.to_string())
    }
}

/// Reads the signed-in account name from the provider's documented account
/// endpoint. A failure here does not fail the connection: the session is the
/// important part, and the UI can show "Spotify account" until the next import.
fn fetch_spotify_display_name(access_token: &str) -> Option<String> {
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(12))
        .user_agent("RaptorMusic/0.2.17")
        .build()
        .ok()?;
    let response = client
        .get(SPOTIFY_ACCOUNT_URL)
        .bearer_auth(access_token)
        .header(reqwest::header::ACCEPT, "application/json")
        .send()
        .ok()?;
    if !response.status().is_success() {
        return None;
    }
    let value: serde_json::Value = response.json().ok()?;
    value
        .get("display_name")
        .and_then(serde_json::Value::as_str)
        .and_then(safe_display_name)
}

/// Signs in to Spotify inside a Raptor Music window and returns the listener's
/// web-player session. The token is never opened in the system browser and is
/// never included in an error string.
fn spotify_web_login_in_process() -> Result<SpotifyWebSession, String> {
    let (body, window, webview) = run_login_window(
        "Raptor Music · Spotify sign-in",
        520.0,
        760.0,
        SPOTIFY_LOGIN_URL,
        SPOTIFY_INITIALIZATION_SCRIPT,
        &["open.spotify.com"],
    )?;
    let parsed = parse_spotify_token_payload(&body, now_unix());
    // WebKitGTK can deadlock while a WebView is being destroyed. This helper
    // process exits immediately after writing its result, so leaving the view
    // alive is both safe and intentional.
    std::mem::forget(window);
    std::mem::forget(webview);
    let (access_token, expires_at_unix) = parsed?;
    let display_name = fetch_spotify_display_name(&access_token);
    Ok(SpotifyWebSession {
        access_token,
        expires_at_unix,
        display_name,
    })
}

/// Runs the provider window in a separate process. Creating a tao/wry window
/// from the Slint application's worker thread fails with “the window handle
/// kind is not supported”, and WebKitGTK is not safe to drive from that
/// thread. A small child process owns its own main thread and exits as soon
/// as it has the session, which also keeps a provider page crash from taking
/// Raptor Music down with it.
fn run_signin_helper(provider: &str) -> Result<serde_json::Value, String> {
    let executable = std::env::current_exe()
        .map_err(|error| format!("Could not locate the Raptor Music executable: {error}"))?;
    let output = Command::new(executable)
        .arg("--provider-signin")
        .arg(provider)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .map_err(|error| format!("Could not start the provider sign-in window: {error}"))?;
    if !output.status.success() {
        let detail = String::from_utf8_lossy(&output.stderr)
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty())
            .last()
            .unwrap_or("the sign-in window closed without a result")
            .chars()
            .take(240)
            .collect::<String>();
        return Err(format!("Provider sign-in failed: {detail}"));
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    let payload = stdout
        .lines()
        .filter_map(|line| line.strip_prefix(SIGNIN_RESULT_MARKER))
        .last()
        .ok_or_else(|| "The provider sign-in window did not return a session".to_string())?;
    serde_json::from_str(payload)
        .map_err(|_| "The provider sign-in window returned an unreadable session".to_string())
}

pub fn spotify_web_login() -> Result<SpotifyWebSession, String> {
    let value = run_signin_helper("spotify")?;
    if value.get("provider").and_then(serde_json::Value::as_str) != Some("spotify") {
        return Err("The provider sign-in window returned an unexpected provider".into());
    }
    let access_token = value
        .get("access_token")
        .and_then(serde_json::Value::as_str)
        .map(str::to_owned)
        .ok_or_else(|| "Spotify did not return an account session".to_string())?;
    let expires_at_unix = value
        .get("expires_at_unix")
        .and_then(serde_json::Value::as_u64)
        .ok_or_else(|| "Spotify did not return a valid session lifetime".to_string())?;
    let display_name = value
        .get("display_name")
        .and_then(serde_json::Value::as_str)
        .and_then(safe_display_name);
    Ok(SpotifyWebSession {
        access_token,
        expires_at_unix,
        display_name,
    })
}

/// Validates a cookie domain before it can be written to disk. Only Google and
/// YouTube domains are accepted, and `evil-youtube.com` never matches because a
/// subdomain check requires the dot separator.
fn is_allowed_cookie_domain(domain: &str) -> bool {
    if domain.is_empty()
        || domain.len() > 255
        || domain
            .chars()
            .any(|ch| ch.is_control() || ch.is_whitespace() || ch == '\t')
    {
        return false;
    }
    let base = domain.trim_start_matches('.').to_ascii_lowercase();
    base == "youtube.com"
        || base.ends_with(".youtube.com")
        || base == "google.com"
        || base.ends_with(".google.com")
}

fn valid_cookie_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 256
        && name
            .chars()
            .all(|ch| ch.is_ascii_graphic() && !matches!(ch, ';' | ',' | '=' | '\t' | '\r' | '\n'))
}

fn valid_cookie_value(value: &str) -> bool {
    value.len() <= 8 * 1024
        && value
            .chars()
            .all(|ch| ch != '\t' && ch != '\r' && ch != '\n' && !ch.is_control())
}

/// Formats one Netscape cookie-file row. This is deliberately conservative:
/// a malformed row is rejected instead of being written and confusing yt-dlp.
fn netscape_cookie_line(
    domain: &str,
    path: &str,
    secure: bool,
    name: &str,
    value: &str,
) -> Result<String, String> {
    if !is_allowed_cookie_domain(domain) {
        return Err("Refused a cookie from an unrelated domain".into());
    }
    if !valid_cookie_name(name) {
        return Err("Refused a cookie with an invalid name".into());
    }
    if !valid_cookie_value(value) {
        return Err("Refused a cookie with an invalid value".into());
    }
    let base_domain = domain.trim_start_matches('.').to_ascii_lowercase();
    // Provider account cookies are shared across their subdomains, which is
    // how the YouTube Music web app and yt-dlp both see the same session.
    let domain_field = format!(".{base_domain}");
    let path = if path.is_empty() { "/" } else { path };
    if !path.starts_with('/')
        || path
            .chars()
            .any(|ch| ch.is_control() || ch == '\t' || ch == '\r' || ch == '\n')
    {
        return Err("Refused a cookie with an invalid path".into());
    }
    Ok(format!(
        "{domain_field}\tTRUE\t{path}\t{}\t0\t{name}\t{value}",
        if secure { "TRUE" } else { "FALSE" }
    ))
}

fn sanitize_account_name(raw: &str) -> Option<String> {
    let cleaned: String = raw
        .chars()
        .filter(|ch| !ch.is_control())
        .take(120)
        .collect();
    let cleaned = cleaned.trim();
    if cleaned.is_empty() {
        return None;
    }
    let lower = cleaned.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "account menu" | "account" | "avatar image" | "profile"
    ) {
        None
    } else {
        Some(cleaned.to_string())
    }
}

struct CookieRow {
    domain: String,
    path: String,
    secure: bool,
    name: String,
    value: String,
}

/// `$XDG_DATA_HOME/raptor-music/youtube-cookies.txt`, or the standard
/// `~/.local/share` location when XDG_DATA_HOME is unset.
pub fn youtube_cookie_file_path() -> Result<PathBuf, String> {
    let base = std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .or_else(|| {
            std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local").join("share"))
        })
        .ok_or_else(|| {
            "Could not find a user data directory for the YouTube Music session".to_string()
        })?;
    Ok(base.join("raptor-music").join("youtube-cookies.txt"))
}

fn write_youtube_cookie_file(rows: &[CookieRow]) -> Result<PathBuf, String> {
    let mut seen = HashSet::new();
    let mut content = String::from(
        "# Netscape HTTP Cookie File\n\
         # Generated by Raptor Music from the signed-in YouTube Music session.\n\
         # This file is private to your account; do not share it.\n",
    );
    let mut written = 0usize;
    for row in rows {
        if !seen.insert((
            row.domain.trim_start_matches('.').to_ascii_lowercase(),
            row.name.clone(),
            row.path.clone(),
        )) {
            continue;
        }
        // Invalid rows are skipped rather than aborting a sign-in that already
        // succeeded; the provider occasionally emits cookies yt-dlp cannot use.
        let Ok(line) =
            netscape_cookie_line(&row.domain, &row.path, row.secure, &row.name, &row.value)
        else {
            continue;
        };
        content.push_str(&line);
        content.push('\n');
        written += 1;
        if written >= 4_000 {
            break;
        }
    }
    if written == 0 {
        return Err("YouTube Music did not return any usable account cookies".into());
    }
    let has_auth_cookie = rows.iter().any(|row| {
        matches!(
            row.name.as_str(),
            "SAPISID"
                | "__Secure-3PAPISID"
                | "__Secure-1PAPISID"
                | "APISID"
                | "SID"
                | "HSID"
                | "SSID"
        ) && !row.value.trim().is_empty()
    });
    if !has_auth_cookie {
        return Err(
            "YouTube Music is still signed out. Sign in until your account avatar appears, then try again."
                .into(),
        );
    }
    let path = youtube_cookie_file_path()?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|error| format!("Could not create the Raptor Music data folder: {error}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(&path)
        .map_err(|error| format!("Could not save the YouTube Music session: {error}"))?;
    file.write_all(content.as_bytes())
        .map_err(|error| format!("Could not save the YouTube Music session: {error}"))?;
    file.flush()
        .map_err(|error| format!("Could not save the YouTube Music session: {error}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).map_err(
            |error| format!("Could not protect the YouTube Music session file: {error}"),
        )?;
    }
    Ok(path)
}

/// Signs in to YouTube Music in a Raptor Music window and saves its account
/// cookies for yt-dlp. No Google developer project or OAuth client is needed.
fn youtube_music_web_login_in_process() -> Result<YouTubeMusicWebSession, String> {
    let (body, window, webview) = run_login_window(
        "Raptor Music · YouTube Music sign-in",
        1100.0,
        760.0,
        YOUTUBE_MUSIC_URL,
        YOUTUBE_MUSIC_INITIALIZATION_SCRIPT,
        &["music.youtube.com", "www.youtube.com"],
    )?;
    let parsed = (|| -> Result<YouTubeMusicWebSession, String> {
        let message: serde_json::Value = serde_json::from_str(&body)
            .map_err(|_| "YouTube Music returned an unreadable sign-in response".to_string())?;
        if message.get("provider").and_then(serde_json::Value::as_str) != Some("ytmusic") {
            return Err("YouTube Music returned an unexpected sign-in response".into());
        }
        let account_name = message
            .get("accountName")
            .and_then(serde_json::Value::as_str)
            .and_then(sanitize_account_name);

        let cookies = webview
            .cookies()
            .map_err(|error| format!("Could not read the YouTube Music session cookies: {error}"))?;
        let rows: Vec<CookieRow> = cookies
            .iter()
            .filter_map(|cookie| {
                let domain = cookie.domain()?.to_string();
                if !is_allowed_cookie_domain(&domain) {
                    return None;
                }
                let name = cookie.name().to_string();
                let value = cookie.value().to_string();
                if !valid_cookie_name(&name) || !valid_cookie_value(&value) {
                    return None;
                }
                Some(CookieRow {
                    domain,
                    path: cookie.path().unwrap_or("/").to_string(),
                    secure: cookie.secure().unwrap_or(true),
                    name,
                    value,
                })
            })
            .collect();
        let cookie_file = write_youtube_cookie_file(&rows)?;
        Ok(YouTubeMusicWebSession {
            cookie_file,
            account_name,
        })
    })();
    std::mem::forget(window);
    std::mem::forget(webview);
    parsed
}

pub fn youtube_music_web_login() -> Result<YouTubeMusicWebSession, String> {
    let value = run_signin_helper("ytmusic")?;
    if value.get("provider").and_then(serde_json::Value::as_str) != Some("ytmusic") {
        return Err("The provider sign-in window returned an unexpected provider".into());
    }
    let expected = youtube_cookie_file_path()?;
    let cookie_file = value
        .get("cookie_file")
        .and_then(serde_json::Value::as_str)
        .map(PathBuf::from)
        .ok_or_else(|| "YouTube Music did not return a saved session".to_string())?;
    if cookie_file != expected || !has_youtube_cookie_file(&expected) {
        return Err("YouTube Music did not save a usable session".into());
    }
    let account_name = value
        .get("account_name")
        .and_then(serde_json::Value::as_str)
        .and_then(sanitize_account_name);
    Ok(YouTubeMusicWebSession {
        cookie_file,
        account_name,
    })
}

/// Child-process entry point used by the desktop app. It prints one marker
/// line with the session and then exits, leaving GTK/WebKit teardown to the
/// process exit. Secrets only travel over the child's stdout pipe.
pub fn run_signin_cli(provider: &str) -> Result<(), String> {
    let payload = match provider {
        "spotify" => {
            let session = spotify_web_login_in_process()?;
            serde_json::json!({
                "provider": "spotify",
                "access_token": session.access_token,
                "expires_at_unix": session.expires_at_unix,
                "display_name": session.display_name,
            })
        }
        "ytmusic" => {
            let session = youtube_music_web_login_in_process()?;
            serde_json::json!({
                "provider": "ytmusic",
                "cookie_file": session.cookie_file.to_string_lossy(),
                "account_name": session.account_name,
            })
        }
        _ => return Err("Unknown provider sign-in target".to_string()),
    };
    println!(
        "{SIGNIN_RESULT_MARKER}{}",
        serde_json::to_string(&payload)
            .map_err(|_| "Could not encode the provider session".to_string())?
    );
    Ok(())
}

/// Removes the saved YouTube Music session. Kept here so the desktop layer has
/// one owner for the file path and its permissions.
pub fn remove_youtube_cookie_file() -> Result<(), String> {
    let path = youtube_cookie_file_path()?;
    match std::fs::remove_file(&path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(format!(
            "Could not remove the YouTube Music session: {error}"
        )),
    }
}

/// Whether a usable YouTube Music session is already saved.
pub fn has_youtube_cookie_file(path: &Path) -> bool {
    path.is_file()
        && std::fs::metadata(path)
            .map(|metadata| metadata.len() > 0)
            .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn spotify_token_payload_is_parsed_and_expiry_is_bounded() {
        let payload = r#"{
            "accessToken": "BQThisIsALongEnoughAccessTokenValue1234567890",
            "isAnonymous": false,
            "accessTokenExpirationTimestampMs": 1766000000000
        }"#;
        let (token, expires) = parse_spotify_token_payload(payload, 1_765_999_000).unwrap();
        assert_eq!(token, "BQThisIsALongEnoughAccessTokenValue1234567890");
        assert_eq!(expires, 1_766_000_000);
    }

    #[test]
    fn spotify_anonymous_or_expired_sessions_are_rejected() {
        let anonymous = r#"{
            "accessToken": "BQThisIsALongEnoughAccessTokenValue1234567890",
            "isAnonymous": true
        }"#;
        assert!(parse_spotify_token_payload(anonymous, 1_765_999_000).is_err());

        let expired = r#"{
            "accessToken": "BQThisIsALongEnoughAccessTokenValue1234567890",
            "isAnonymous": false,
            "accessTokenExpirationTimestampMs": 1765000000000
        }"#;
        assert!(parse_spotify_token_payload(expired, 1_765_999_000).is_err());

        let missing = r#"{"isAnonymous": false}"#;
        assert!(parse_spotify_token_payload(missing, 1_765_999_000).is_err());
    }

    #[test]
    fn netscape_cookie_rows_use_shared_domain_and_tab_separators() {
        let line = netscape_cookie_line(".youtube.com", "/", true, "SID", "abc123").unwrap();
        assert_eq!(line, ".youtube.com\tTRUE\t/\tTRUE\t0\tSID\tabc123");
        let line = netscape_cookie_line("google.com", "/", true, "SAPISID", "value").unwrap();
        assert_eq!(line, ".google.com\tTRUE\t/\tTRUE\t0\tSAPISID\tvalue");
    }

    #[test]
    fn cookie_rows_reject_injection_and_unrelated_domains() {
        assert!(netscape_cookie_line(".youtube.com", "/", true, "SID\tX", "v").is_err());
        assert!(netscape_cookie_line(".youtube.com", "/", true, "SID", "v\nX").is_err());
        assert!(netscape_cookie_line(".youtube.com", "/", true, "S;ID", "v").is_err());
        assert!(netscape_cookie_line(".youtube.com", "no-slash", true, "SID", "v").is_err());
        assert!(netscape_cookie_line("evil.youtube.com.example", "/", true, "SID", "v").is_err());
        assert!(netscape_cookie_line("notyoutube.com", "/", true, "SID", "v").is_err());
        assert!(netscape_cookie_line("google.com.evil.example", "/", true, "SID", "v").is_err());
    }

    #[test]
    fn cookie_domain_filter_accepts_only_google_and_youtube_hosts() {
        for domain in [
            "youtube.com",
            ".youtube.com",
            "music.youtube.com",
            "google.com",
            "accounts.google.com",
        ] {
            assert!(
                is_allowed_cookie_domain(domain),
                "{domain} should be allowed"
            );
        }
        for domain in [
            "notyoutube.com",
            "youtube.com.evil.example",
            "evilgoogle.com",
            "example.com",
            "",
        ] {
            assert!(
                !is_allowed_cookie_domain(domain),
                "{domain} should be rejected"
            );
        }
    }

    #[test]
    fn account_names_are_cleaned_and_generic_labels_are_ignored() {
        assert_eq!(sanitize_account_name("  Alex  "), Some("Alex".into()));
        assert_eq!(sanitize_account_name("Account menu"), None);
        assert_eq!(sanitize_account_name("Avatar image"), None);
        assert_eq!(
            sanitize_account_name("Alex\nMusic"),
            Some("AlexMusic".into())
        );
        assert_eq!(sanitize_account_name("   "), None);
    }

    #[test]
    fn navigation_is_limited_to_https_and_blank_pages() {
        assert!(allowed_navigation("https://open.spotify.com/"));
        assert!(allowed_navigation("https://accounts.spotify.com/en/login"));
        assert!(allowed_navigation("https://music.youtube.com/"));
        assert!(allowed_navigation("about:blank"));
        assert!(!allowed_navigation("http://music.youtube.com/"));
        assert!(!allowed_navigation("file:///etc/passwd"));
        assert!(!allowed_navigation("intent://example"));
    }
}
