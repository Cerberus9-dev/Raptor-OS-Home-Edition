//! HTTP client construction for every remote media path. The URL checks in
//! `raptor_core::net` inspect the literal host; this resolver also filters
//! the addresses a public hostname actually resolves to, so a name pointing
//! at loopback or a private service cannot be reached.

use reqwest::dns::{Addrs, Name, Resolve, Resolving};
use std::net::ToSocketAddrs;
use std::sync::Arc;

struct PublicResolver;

impl Resolve for PublicResolver {
    fn resolve(&self, name: Name) -> Resolving {
        Box::pin(async move {
            let host = name.as_str().to_string();
            let addrs = (host.as_str(), 0)
                .to_socket_addrs()
                .map_err(|error| Box::new(error) as Box<dyn std::error::Error + Send + Sync>)?;
            let public = addrs
                .filter(|addr| raptor_core::net::is_public_ip(addr.ip()))
                .collect::<Vec<_>>();
            if public.is_empty() {
                return Err(Box::new(std::io::Error::new(
                    std::io::ErrorKind::PermissionDenied,
                    "The host resolves only to private or loopback addresses",
                )) as Box<dyn std::error::Error + Send + Sync>);
            }
            Ok(Box::new(public.into_iter()) as Addrs)
        })
    }
}

/// Build a blocking client with the public-address resolver. Callers add
/// their own user agent, timeout and redirect policy.
pub fn public_http_client_builder() -> reqwest::blocking::ClientBuilder {
    reqwest::blocking::Client::builder().dns_resolver(Arc::new(PublicResolver))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::error::Error;
    use std::time::Duration;

    fn error_chain(error: &dyn Error) -> String {
        let mut message = error.to_string();
        let mut source = error.source();
        while let Some(error) = source {
            message.push_str(": ");
            message.push_str(&error.to_string());
            source = error.source();
        }
        message
    }

    #[test]
    fn client_rejects_a_hostname_that_resolves_to_loopback() {
        let client = public_http_client_builder()
            .no_proxy()
            .timeout(Duration::from_secs(2))
            .build()
            .unwrap();
        let error = client
            .get("https://localhost/")
            .send()
            .expect_err("localhost must not be reachable");
        assert!(
            error_chain(&error).contains("private or loopback"),
            "unexpected error: {error:?}"
        );
    }
}
