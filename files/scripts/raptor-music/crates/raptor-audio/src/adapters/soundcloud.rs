use reqwest::blocking::Client;
use raptor_core::models::{
    AudioSourceKind, PlaybackAccess, PlaybackTarget, PlaybackSource, ProviderTrackRecord,
    UnifiedTrack,
};
use serde_json::Value;
use std::sync::Mutex;
use std::time::Duration;

use crate::backend::{AudioSource, PlaybackError, ResolvedPlayback};

const SEARCH_ENDPOINT: &str = "https://api-v2.soundcloud.com/search/tracks";
const BROWSER_USER_AGENT: &str =
    "Mozilla/5.0 (X11; Linux x86_64; rv:128.0) Gecko/20100101 Firefox/128.0";

/// SoundCloud's own web player signs its public API calls with a client id
/// baked into its JavaScript bundle. Raptor Music reads that same public
/// id out of the bundle at runtime — no account, no developer app, no key
/// the user has to supply. If the bundle moves or the id stops working the
/// adapter falls back to the last known public web client id, and if that
/// fails too the search reports the failure instead of an empty list.
const FALLBACK_CLIENT_ID: &str = "QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr";

/// SoundCloud adapter: search through the public `api-v2` search endpoint,
/// playback through yt-dlp, which knows how to turn a SoundCloud page into
/// a direct audio URL. SoundCloud's own streams are encrypted HLS, which
/// the native player cannot play, so the adapter hands playback to yt-dlp
/// the same way the YouTube adapter does.
pub struct SoundCloudAdapter {
    client: Client,
    client_id: Mutex<Option<String>>,
}

impl SoundCloudAdapter {
    pub fn new() -> Result<Self, PlaybackError> {
        let client = crate::public_http_client_builder()
            .timeout(Duration::from_secs(15))
            .user_agent(concat!("RaptorMusic/", env!("CARGO_PKG_VERSION")))
            .build()
            .map_err(|error| PlaybackError::SourceResolution(error.to_string()))?;
        Ok(Self { client, client_id: Mutex::new(None) })
    }

    /// Pulls the public web client id out of SoundCloud's own JavaScript.
    /// The id lives in the app bundle served from `a-v2.sndcdn.com`; this
    /// reads the homepage, downloads the listed bundles, and takes the
    /// first `client_id:"..."` value it finds.
    fn scrape_client_id(client: &Client) -> Result<String, PlaybackError> {
        let homepage = client.get("https://soundcloud.com/")
            .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage failed: {error}")))?
            .error_for_status()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage returned an error: {error}")))?
            .text()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud homepage was unreadable: {error}")))?;
        let mut bundle_urls = Vec::new();
        for part in homepage.split("https://a-v2.sndcdn.com/assets/") {
            let Some(end) = part.find(".js") else { continue };
            let name = &part[..end];
            if name.chars().all(|ch| ch.is_ascii_alphanumeric() || ch == '-' || ch == '_') {
                bundle_urls.push(format!("https://a-v2.sndcdn.com/assets/{name}.js"));
            }
        }
        for url in bundle_urls {
            let Ok(body) = client.get(&url)
                .header(reqwest::header::USER_AGENT, BROWSER_USER_AGENT)
                .send()
                .and_then(|response| response.error_for_status())
                .and_then(|response| response.text()) else { continue };
            if let Some(id) = extract_client_id(&body) {
                return Ok(id);
            }
        }
        Err(PlaybackError::SourceResolution(
            "Could not find SoundCloud's public client id in its web player".into(),
        ))
    }

    fn client_id(&self) -> Result<String, PlaybackError> {
        if let Some(id) = self.client_id.lock().unwrap().clone() {
            return Ok(id);
        }
        let id = Self::scrape_client_id(&self.client)
            .unwrap_or_else(|_| FALLBACK_CLIENT_ID.to_string());
        *self.client_id.lock().unwrap() = Some(id.clone());
        Ok(id)
    }

    fn forget_client_id(&self) {
        *self.client_id.lock().unwrap() = None;
    }

    fn search_with_client_id(&self, query: &str, client_id: &str) -> Result<reqwest::blocking::Response, PlaybackError> {
        self.client.get(SEARCH_ENDPOINT)
            .query(&[("q", query.trim()), ("limit", "20"), ("client_id", client_id)])
            .send()
            .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud search failed: {error}")))
    }

    fn parse_track(item: &Value) -> Option<UnifiedTrack> {
        let id = item.get("id")?.as_u64()?;
        let title = item.get("title").and_then(Value::as_str)?.trim();
        if title.is_empty() {
            return None;
        }
        let artist = item.pointer("/user/username").and_then(Value::as_str)
            .filter(|name| !name.trim().is_empty())
            .unwrap_or("Unknown artist")
            .to_owned();
        let artwork_url = item.get("artwork_url").and_then(Value::as_str)
            .map(|url| url.replace("-large.", "-t500x500."))
            .filter(|url| url.starts_with("https://"));
        let permalink = item.get("permalink_url").and_then(Value::as_str)
            .filter(|url| url.starts_with("https://soundcloud.com/"))?;
        let duration_secs = item.get("duration").and_then(Value::as_u64).map(|ms| ms / 1_000);

        let record = ProviderTrackRecord {
            source: AudioSourceKind::SoundCloud,
            source_track_id: id.to_string(),
            title: title.to_owned(),
            artists: vec![artist],
            album: None,
            artwork_url,
            duration_secs,
            isrc: None,
        };
        Some(UnifiedTrack::from_provider(
            record,
            PlaybackAccess::DirectStream,
            PlaybackTarget::Native(PlaybackSource::RemoteStream {
                provider_id: "soundcloud".into(),
                provider_track_id: permalink.to_owned(),
            }),
        ))
    }

    fn parse_search_payload(payload: &Value) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let items = payload.get("collection").and_then(Value::as_array)
            .ok_or_else(|| PlaybackError::SourceResolution(
                "SoundCloud search response did not contain a track list".into()
            ))?;
        Ok(items.iter().filter_map(Self::parse_track).collect())
    }

    /// Resolves a SoundCloud permalink to its direct audio URL. The player
    /// downloads from that URL; it must be a SoundCloud media host.
    pub fn direct_audio_url(permalink_url: &str) -> Result<String, PlaybackError> {
        let parsed = reqwest::Url::parse(permalink_url)
            .map_err(|_| PlaybackError::SourceResolution("SoundCloud track link is not a valid URL".into()))?;
        if parsed.scheme() != "https" || parsed.host_str() != Some("soundcloud.com") {
            return Err(PlaybackError::SourceResolution(
                "SoundCloud playback must start from a soundcloud.com track link".into(),
            ));
        }
        let url = crate::adapters::ytdlp::best_audio_url(permalink_url)
            .map_err(PlaybackError::SourceResolution)?;
        crate::adapters::ytdlp::check_direct_audio_host(&url, &["sndcdn.com"])
            .map_err(PlaybackError::SourceResolution)?;
        Ok(url)
    }
}

/// Finds the first `client_id:"<32 alphanumerics>"` in a JavaScript bundle.
fn extract_client_id(bundle: &str) -> Option<String> {
    for part in bundle.split("client_id:\"").skip(1) {
        let candidate = &part[..part.find('"').unwrap_or(0)];
        if candidate.len() == 32
            && candidate.bytes().all(|byte| byte.is_ascii_alphanumeric())
        {
            return Some(candidate.to_owned());
        }
    }
    None
}

impl AudioSource for SoundCloudAdapter {
    fn source_kind(&self) -> AudioSourceKind { AudioSourceKind::SoundCloud }

    fn search(&self, query: &str) -> Result<Vec<UnifiedTrack>, PlaybackError> {
        let query = query.trim();
        if query.is_empty() {
            return Ok(Vec::new());
        }
        let mut client_id = self.client_id()?;
        for attempt in 0..2 {
            let response = self.search_with_client_id(query, &client_id)?;
            if response.status() == reqwest::StatusCode::UNAUTHORIZED && attempt == 0 {
                // The cached id expired. Scrape a fresh one and try once more.
                self.forget_client_id();
                client_id = Self::scrape_client_id(&self.client)
                    .map_err(|_| PlaybackError::SourceResolution(
                        "SoundCloud rejected its client id and a fresh one could not be found".into()
                    ))?;
                *self.client_id.lock().unwrap() = Some(client_id.clone());
                continue;
            }
            let response = response.error_for_status()
                .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud search returned an error: {error}")))?;
            let payload: Value = response.json()
                .map_err(|error| PlaybackError::SourceResolution(format!("SoundCloud returned unreadable search data: {error}")))?;
            return Self::parse_search_payload(&payload);
        }
        Err(PlaybackError::SourceResolution("SoundCloud search failed".into()))
    }

    fn resolve(&self, track: &UnifiedTrack) -> Result<ResolvedPlayback, PlaybackError> {
        if track.source != AudioSourceKind::SoundCloud {
            return Err(PlaybackError::SourceResolution("SoundCloud adapter received a non-SoundCloud track".into()));
        }
        let permalink = match &track.target {
            PlaybackTarget::Native(PlaybackSource::RemoteStream { provider_track_id, .. }) => provider_track_id.clone(),
            _ => return Err(PlaybackError::SourceResolution(
                "SoundCloud track has no track link to play from".into()
            )),
        };
        let url = Self::direct_audio_url(&permalink)?;
        Ok(ResolvedPlayback {
            uri: url,
            access: PlaybackAccess::DirectStream,
            engine_source: PlaybackSource::RemoteStream {
                provider_id: "soundcloud".into(),
                provider_track_id: permalink,
            },
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_soundcloud_search_results_into_native_direct_streams() {
        let tracks = SoundCloudAdapter::parse_search_payload(&serde_json::json!({
            "collection": [{
                "id": 1645520397,
                "title": "GIRL HELL 1999",
                "duration": 145417,
                "permalink_url": "https://soundcloud.com/femtanyl/girl-hell-1999",
                "artwork_url": "https://i1.sndcdn.com/artworks-JohaMYrLCLmX-0-large.jpg",
                "user": {"username": "Femtanyl"}
            }, {
                "id": 12,
                "title": "No link here",
                "user": {"username": "Someone"}
            }]
        })).expect("valid public search response");

        assert_eq!(tracks.len(), 1);
        assert_eq!(tracks[0].source, AudioSourceKind::SoundCloud);
        assert_eq!(tracks[0].source_track_id, "1645520397");
        assert_eq!(tracks[0].title, "GIRL HELL 1999");
        assert_eq!(tracks[0].artists, vec!["Femtanyl"]);
        assert_eq!(tracks[0].duration_secs, Some(145));
        assert_eq!(tracks[0].artwork_url.as_deref(),
            Some("https://i1.sndcdn.com/artworks-JohaMYrLCLmX-0-t500x500.jpg"));
        assert_eq!(tracks[0].access, PlaybackAccess::DirectStream);
        assert!(matches!(&tracks[0].target, PlaybackTarget::Native(
            PlaybackSource::RemoteStream { provider_id, provider_track_id }
        ) if provider_id == "soundcloud"
            && provider_track_id == "https://soundcloud.com/femtanyl/girl-hell-1999"));
    }

    #[test]
    fn extracts_the_public_client_id_from_a_script_bundle() {
        let bundle = r#"var config={other:"x",client_application_id:46941,client_id:"QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr",client_is_expiring:!1};"#;
        assert_eq!(
            extract_client_id(bundle).as_deref(),
            Some("QW0qbMDXBJPGUt2wdyYHyfRpJ2iBU0zr")
        );
        assert!(extract_client_id("no client id here").is_none());
        assert!(extract_client_id(r#"client_id:"too-short""#).is_none());
    }

    #[test]
    fn direct_audio_url_rejects_links_off_soundcloud() {
        assert!(SoundCloudAdapter::direct_audio_url("https://example.com/track").is_err());
        assert!(SoundCloudAdapter::direct_audio_url("http://soundcloud.com/artist/track").is_err());
        assert!(SoundCloudAdapter::direct_audio_url("not a url").is_err());
    }
}
