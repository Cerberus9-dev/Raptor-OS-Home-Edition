//! URL safety checks shared by the audio stream, podcast feed and enclosure
//! paths. A remote URL is untrusted input: it must be plain HTTPS on the
//! default port, use a public host literal, and stay inside an optional host
//! allowlist. The shared HTTP client also filters resolved addresses, so a
//! public name cannot point at a private service. Redirects are checked with
//! the same rules before they are followed.

use std::net::IpAddr;
use url::Url;

/// True when an address is a public unicast address. Loopback, private,
/// link-local, unique-local, unspecified and IPv4-mapped private addresses
/// are rejected.
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => {
            if ip.is_loopback()
                || ip.is_private()
                || ip.is_link_local()
                || ip.is_unspecified()
                || ip.is_multicast()
            {
                return false;
            }
            let octets = ip.octets();
            let cgnat = octets[0] == 100 && (64..=127).contains(&octets[1]);
            let benchmark = octets[0] == 198 && (18..=19).contains(&octets[1]);
            let ietf = octets[0] == 192 && octets[1] == 0 && octets[2] == 0;
            let documentation = (octets[0] == 192 && octets[1] == 0 && octets[2] == 2)
                || (octets[0] == 198 && octets[1] == 51 && octets[2] == 100)
                || (octets[0] == 203 && octets[1] == 0 && octets[2] == 113);
            !(cgnat || benchmark || ietf || documentation || octets[0] >= 240)
        }
        IpAddr::V6(ip) => {
            if ip.is_loopback()
                || ip.is_unspecified()
                || ip.is_unique_local()
                || ip.is_unicast_link_local()
                || ip.is_multicast()
            {
                return false;
            }
            if let Some(ip) = ip.to_ipv4_mapped() {
                return is_public_ip(IpAddr::V4(ip));
            }
            let segments = ip.segments();
            !(segments[0] == 0x2001 && segments[1] == 0x0db8)
        }
    }
}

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
        if !is_public_ip(ip) {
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
