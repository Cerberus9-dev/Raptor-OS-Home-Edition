//! URL safety checks shared by the audio stream, podcast feed and enclosure
//! paths. A remote URL is untrusted input: it must be plain HTTPS on the
//! default port, resolve to a public host, and stay inside an optional host
//! allowlist. Redirects are checked with the same rules before they are
//! followed.

use std::net::IpAddr;
use url::Url;

/// True when `value` is a public HTTPS URL that may be fetched.
pub fn is_public_https_url(value: &str, allowed_hosts: &[&str]) -> bool {
    validate_public_https_url(value, allowed_hosts).is_ok()
}

/// Parse and validate a public HTTPS URL. `allowed_hosts` is a list of
/// suffixes; an entry matches the host itself or any subdomain of it. An
/// empty list allows any public host.
pub fn validate_public_https_url(value: &str, allowed_hosts: &[&str]) -> Result<Url, String> {
    let url = Url::parse(value).map_err(|_| "The URL is invalid".to_string())?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port_or_known_default() != Some(443)
    {
        return Err("The URL is not a plain HTTPS URL".into());
    }
    let host = url
        .host_str()
        .ok_or_else(|| "The URL has no host".to_string())?
        .to_ascii_lowercase();
    // A trailing dot is the same DNS name to a resolver but would otherwise
    // slip past the local-host and allowlist checks.
    let host = host.trim_end_matches('.');
    if host == "localhost" || host.ends_with(".localhost") || host.ends_with(".local") {
        return Err("The URL points at a local host".into());
    }
    // `host_str` keeps the brackets around an IPv6 literal; strip them before
    // parsing so a private or loopback address cannot bypass this check.
    let ip_host = host
        .strip_prefix('[')
        .and_then(|value| value.strip_suffix(']'))
        .unwrap_or(host);
    if let Ok(ip) = ip_host.parse::<IpAddr>() {
        let private = match ip {
            IpAddr::V4(ip) => {
                ip.is_loopback() || ip.is_private() || ip.is_link_local() || ip.is_unspecified()
            }
            IpAddr::V6(ip) => {
                ip.is_loopback()
                    || ip.is_unspecified()
                    || ip.is_unique_local()
                    || ip.is_unicast_link_local()
                    || ip.to_ipv4_mapped().is_some_and(|ip| {
                        ip.is_loopback()
                            || ip.is_private()
                            || ip.is_link_local()
                            || ip.is_unspecified()
                    })
            }
        };
        if private {
            return Err("The URL points at a private address".into());
        }
    }
    if !allowed_hosts.is_empty()
        && !allowed_hosts.iter().any(|suffix| {
            let suffix = suffix.trim_end_matches('.').to_ascii_lowercase();
            !suffix.is_empty() && (host == suffix || host.ends_with(&format!(".{suffix}")))
        })
    {
        return Err(format!("The URL points at an unexpected host: {host}"));
    }
    Ok(url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_local_and_private_audio_hosts() {
        for url in [
            "https://127.0.0.1/song.mp3",
            "https://10.1.2.3/song.mp3",
            "https://169.254.1.1/song.mp3",
            "https://0.0.0.0/song.mp3",
            "https://[::1]/song.mp3",
            "https://[fd00::1]/song.mp3",
            "https://[fe80::1]/song.mp3",
            "https://[::ffff:127.0.0.1]/song.mp3",
            "https://[::ffff:10.1.2.3]/song.mp3",
            "https://localhost/song.mp3",
            "https://localhost./song.mp3",
            "https://studio.localhost/song.mp3",
            "https://speaker.local/song.mp3",
        ] {
            assert!(
                validate_public_https_url(url, &[]).is_err(),
                "{url} should not be accepted"
            );
        }
    }

    #[test]
    fn accepts_only_plain_https_urls_on_allowed_hosts() {
        assert!(validate_public_https_url("https://cdn.example.com/song.mp3", &[]).is_ok());
        assert!(
            validate_public_https_url("https://cdn.example.com/song.mp3", &["example.com"])
                .is_ok()
        );
        assert!(
            validate_public_https_url("https://example.com./song.mp3", &["example.com"]).is_ok()
        );
        for url in [
            "http://cdn.example.com/song.mp3",
            "https://user:pass@cdn.example.com/song.mp3",
            "https://cdn.example.com:8443/song.mp3",
            "not a URL",
        ] {
            assert!(
                validate_public_https_url(url, &[]).is_err(),
                "{url} should be rejected"
            );
        }
        for url in [
            "https://cdn.example.com.evil.test/song.mp3",
            "https://evil-example.com/song.mp3",
            "https://example.com@evil.test/song.mp3",
        ] {
            assert!(
                validate_public_https_url(url, &["example.com"]).is_err(),
                "{url} should not match the allowlist"
            );
        }
    }
}
