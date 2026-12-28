//! Secure persistence for provider credentials.
//!
//! Credentials are stored as one opaque JSON value in the platform credential
//! manager (Secret Service on Linux, Windows Credential Manager, or Apple
//! Keychain). They are never written to the Raptor Music SQLite database.

use crate::provider_auth::OAuthTokenResponse;
use keyring::Entry;
use std::time::{SystemTime, UNIX_EPOCH};

const SERVICE_NAME: &str = "com.cerberus9.raptor-music";

fn provider_entry(provider: &str) -> Result<Entry, String> {
    let normalized = provider.trim().to_ascii_lowercase();
    if normalized.is_empty()
        || !normalized.bytes().all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-' || byte == b'_')
    {
        return Err("Invalid provider identifier for secure credential storage".into());
    }
    Entry::new(SERVICE_NAME, &normalized)
        .map_err(|_| "The operating-system credential store is unavailable".to_string())
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct StoredTokenBundle {
    pub saved_at_unix: u64,
    pub tokens: OAuthTokenResponse,
}

/// Saves an OAuth token response and its receipt time in the OS credential
/// manager. Provider access and refresh tokens never enter the SQLite DB.
pub fn save_tokens(provider: &str, tokens: &OAuthTokenResponse) -> Result<(), String> {
    if tokens.access_token.trim().is_empty() {
        return Err("Refusing to store an empty provider access token".into());
    }
    let bundle = StoredTokenBundle {
        saved_at_unix: SystemTime::now().duration_since(UNIX_EPOCH)
            .unwrap_or_default().as_secs(),
        tokens: tokens.clone(),
    };
    let serialized = serde_json::to_string(&bundle)
        .map_err(|_| "Could not serialize provider credentials".to_string())?;
    provider_entry(provider)?
        .set_password(&serialized)
        .map_err(|_| "Could not save credentials to the operating-system secure store".to_string())
}

/// Loads provider credentials and their saved time from the OS credential
/// manager. Older token-only entries remain readable and are treated as stale.
pub fn load_token_bundle(provider: &str) -> Result<StoredTokenBundle, String> {
    let serialized = provider_entry(provider)?
        .get_password()
        .map_err(|_| "No saved credentials are available for this provider, or the secure store is locked".to_string())?;
    if let Ok(bundle) = serde_json::from_str::<StoredTokenBundle>(&serialized) {
        return Ok(bundle);
    }
    let tokens = serde_json::from_str::<OAuthTokenResponse>(&serialized)
        .map_err(|_| "Saved provider credentials could not be decoded; reconnect this account".to_string())?;
    Ok(StoredTokenBundle { saved_at_unix: 0, tokens })
}

/// Removes the provider's saved credentials (disconnect operation).
pub fn remove_tokens(provider: &str) -> Result<(), String> {
    provider_entry(provider)?
        .delete_credential()
        .map_err(|_| "Could not remove credentials from the operating-system secure store".to_string())
}
