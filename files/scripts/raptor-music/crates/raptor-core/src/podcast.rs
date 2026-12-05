//! Podcast discovery and RSS normalization.
//!
//! The iTunes Search API is public and needs no account. It returns a feed
//! URL for each show; the feed's own enclosure URLs are what the local audio
//! player streams. This module only parses and validates those public URLs,
//! so no browser or provider player is involved.

use serde_json::Value;
use std::collections::HashSet;
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PodcastShow {
    pub id: String,
    pub title: String,
    pub author: String,
    pub feed_url: String,
    pub artwork_url: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PodcastEpisode {
    pub title: String,
    pub audio_url: String,
    pub duration_secs: Option<u64>,
}

fn https_url(raw: &str) -> Option<String> {
    let url = Url::parse(raw.trim()).ok()?;
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port_or_known_default() != Some(443)
        || url.host_str().is_none()
    {
        return None;
    }
    Some(url.to_string())
}

fn text(value: Option<&Value>) -> Option<String> {
    value
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_owned)
}

/// Parse the public iTunes podcast search response. Shows without a secure
/// feed URL, or duplicate feeds, are skipped instead of being shown as
/// unplayable rows.
pub fn parse_itunes_search(payload: &Value) -> Vec<PodcastShow> {
    let Some(results) = payload.get("results").and_then(Value::as_array) else {
        return Vec::new();
    };
    let mut shows = Vec::new();
    let mut seen = HashSet::new();
    for item in results {
        let Some(feed_url) = item
            .get("feedUrl")
            .and_then(Value::as_str)
            .and_then(https_url)
        else {
            continue;
        };
        let title = text(item.get("collectionName"))
            .or_else(|| text(item.get("trackName")))
            .unwrap_or_else(|| "Podcast".to_string());
        let author = text(item.get("artistName")).unwrap_or_else(|| "Podcast".to_string());
        let artwork_url = item
            .get("artworkUrl600")
            .or_else(|| item.get("artworkUrl100"))
            .and_then(Value::as_str)
            .filter(|value| value.starts_with("https://"))
            .map(str::to_owned);
        let id = item
            .get("collectionId")
            .and_then(|value| {
                value.as_str().map(str::to_owned)
                    .or_else(|| value.as_u64().map(|number| number.to_string()))
            })
            .filter(|value| !value.trim().is_empty())
            .unwrap_or_else(|| feed_url.clone());
        if !seen.insert(feed_url.clone()) {
            continue;
        }
        shows.push(PodcastShow {
            id,
            title,
            author,
            feed_url,
            artwork_url,
        });
    }
    shows
}

fn find_ascii_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    if needle.is_empty() {
        return Some(0);
    }
    // Scanning bytes avoids allocating a lowercase copy of the whole remaining
    // feed for every item, which made a large feed quadratic.
    haystack
        .as_bytes()
        .windows(needle.len())
        .position(|window| window.eq_ignore_ascii_case(needle.as_bytes()))
}

fn find_item_open(value: &str) -> Option<usize> {
    let mut from = 0;
    while let Some(relative) = find_ascii_case_insensitive(&value[from..], "<item") {
        let index = from + relative;
        match value[index + 5..].chars().next() {
            Some('>') | Some(' ') | Some('\t') | Some('\n') | Some('\r') => return Some(index),
            _ => from = index + 5,
        }
    }
    None
}

fn attribute(tag: &str, name: &str) -> Option<String> {
    let lower = tag.to_ascii_lowercase();
    let needle = format!("{}=", name.to_ascii_lowercase());
    let mut from = 0;
    while let Some(relative) = lower[from..].find(&needle) {
        let value_start = from + relative + needle.len();
        let quote = tag[value_start..].chars().next()?;
        if quote != '"' && quote != '\'' {
            from = value_start;
            continue;
        }
        let content_start = value_start + quote.len_utf8();
        let end = tag[content_start..].find(quote)?;
        return Some(decode_entities(&tag[content_start..content_start + end]));
    }
    None
}

fn strip_markup(value: &str) -> String {
    let mut output = String::new();
    let mut in_tag = false;
    for ch in value.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => {
                in_tag = false;
                output.push(' ');
            }
            _ if !in_tag => output.push(ch),
            _ => {}
        }
    }
    collapse_whitespace(&output)
}

fn collapse_whitespace(value: &str) -> String {
    value.split_whitespace().collect::<Vec<_>>().join(" ").trim().to_string()
}

fn decode_entities(value: &str) -> String {
    let mut output = String::with_capacity(value.len());
    let mut rest = value;
    while let Some(index) = rest.find('&') {
        output.push_str(&rest[..index]);
        let after = &rest[index + 1..];
        let Some(end) = after.find(';').filter(|end| *end <= 12) else {
            output.push('&');
            rest = after;
            continue;
        };
        let entity = &after[..end];
        let decoded = match entity {
            "amp" => Some('&'),
            "lt" => Some('<'),
            "gt" => Some('>'),
            "quot" => Some('"'),
            "apos" => Some('\''),
            "nbsp" => Some(' '),
            _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
            }
            _ if entity.starts_with('#') => {
                entity[1..].parse::<u32>().ok().and_then(char::from_u32)
            }
            _ => None,
        };
        match decoded {
            Some(ch) => output.push(ch),
            None => {
                output.push('&');
                output.push_str(entity);
                output.push(';');
            }
        }
        rest = &after[end + 1..];
    }
    output.push_str(rest);
    output
}

fn clean_text(value: &str) -> String {
    let value = value.trim();
    let value = value
        .strip_prefix("<![CDATA[")
        .and_then(|inner| inner.strip_suffix("]]>"))
        .unwrap_or(value);
    decode_entities(&strip_markup(value))
}

fn tag_text(item: &str, tag: &str) -> Option<String> {
    let open = format!("<{}", tag);
    let close = format!("</{}>", tag);
    let start = find_ascii_case_insensitive(item, &open)?;
    let after_open = item[start..].find('>')? + start + 1;
    let length = find_ascii_case_insensitive(&item[after_open..], &close)?;
    let value = clean_text(&item[after_open..after_open + length]);
    (!value.is_empty()).then_some(value)
}

fn parse_duration(value: &str) -> Option<u64> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    if value.chars().all(|ch| ch.is_ascii_digit()) {
        return value.parse::<u64>().ok().filter(|seconds| *seconds > 0);
    }
    let parts = value
        .split(':')
        .map(|part| part.trim().parse::<u64>().ok())
        .collect::<Option<Vec<_>>>()?;
    let seconds = match parts.as_slice() {
        [seconds] => *seconds,
        [minutes, seconds] if *seconds < 60 => minutes.saturating_mul(60).saturating_add(*seconds),
        [hours, minutes, seconds] if *minutes < 60 && *seconds < 60 => hours
            .saturating_mul(3600)
            .saturating_add(minutes.saturating_mul(60))
            .saturating_add(*seconds),
        _ => return None,
    };
    (seconds > 0).then_some(seconds)
}

/// Parse the RSS items of a podcast feed into playable episodes. Only secure
/// enclosure URLs are returned; malformed items are skipped.
pub fn parse_feed(xml: &str) -> Vec<PodcastEpisode> {
    const MAX_EPISODES: usize = 500;
    let mut episodes = Vec::new();
    let mut seen = HashSet::new();
    let mut rest = xml;
    while let Some(open) = find_item_open(rest) {
        if episodes.len() >= MAX_EPISODES {
            break;
        }
        let after = &rest[open..];
        let Some(open_end) = after.find('>') else { break };
        let body = &after[open_end + 1..];
        let Some(close) = find_ascii_case_insensitive(body, "</item>") else { break };
        let item = &body[..close];
        rest = &body[close + 7..];

        let Some(title) = tag_text(item, "title") else { continue };
        let Some(enclosure_start) = find_ascii_case_insensitive(item, "<enclosure") else {
            continue;
        };
        let enclosure = &item[enclosure_start..];
        let Some(enclosure_end) = enclosure.find('>') else { continue };
        let tag = &enclosure[..enclosure_end];
        let Some(audio_url) = attribute(tag, "url").and_then(|url| https_url(&url)) else {
            continue;
        };
        let content_type = attribute(tag, "type").unwrap_or_default().to_ascii_lowercase();
        if !content_type.is_empty() && !content_type.starts_with("audio/") {
            continue;
        }
        if !seen.insert(audio_url.clone()) {
            continue;
        }
        let duration_secs = tag_text(item, "itunes:duration")
            .and_then(|value| parse_duration(&value));
        episodes.push(PodcastEpisode {
            title,
            audio_url,
            duration_secs,
        });
    }
    episodes.truncate(MAX_EPISODES);
    episodes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_itunes_shows_and_rejects_insecure_feeds() {
        let shows = parse_itunes_search(&serde_json::json!({
            "results": [
                {
                    "collectionId": 123,
                    "collectionName": "The Long Walk",
                    "artistName": "Raptor Audio",
                    "feedUrl": "https://feeds.example.com/long-walk.xml",
                    "artworkUrl600": "https://cdn.example.com/art.jpg"
                },
                {
                    "collectionId": 456,
                    "collectionName": "Insecure",
                    "artistName": "Someone",
                    "feedUrl": "http://feeds.example.com/insecure.xml"
                }
            ]
        }));
        assert_eq!(shows.len(), 1);
        assert_eq!(shows[0].title, "The Long Walk");
        assert_eq!(shows[0].feed_url, "https://feeds.example.com/long-walk.xml");
    }

    #[test]
    fn parses_rss_episodes_with_cdata_entities_and_durations() {
        let feed = r#"<?xml version="1.0"?>
<rss><channel><title>Show</title>
<item>
  <title><![CDATA[Night &amp; Day]]></title>
  <itunes:duration>1:02:03</itunes:duration>
  <enclosure url="https://cdn.example.com/episode-1.mp3" type="audio/mpeg" length="1"/>
</item>
<item>
  <title>Second &lt;Live&gt;</title>
  <itunes:duration>245</itunes:duration>
  <enclosure type="audio/mpeg" url='https://cdn.example.com/episode-2.m4a'/>
</item>
<item>
  <title>No audio</title>
</item>
<item>
  <title>Insecure</title>
  <enclosure url="http://cdn.example.com/episode-3.mp3" type="audio/mpeg"/>
</item>
</channel></rss>"#;
        let episodes = parse_feed(feed);
        assert_eq!(episodes.len(), 2);
        assert_eq!(episodes[0].title, "Night & Day");
        assert_eq!(episodes[0].duration_secs, Some(3723));
        assert_eq!(episodes[1].title, "Second <Live>");
        assert_eq!(episodes[1].duration_secs, Some(245));
        assert_eq!(episodes[1].audio_url, "https://cdn.example.com/episode-2.m4a");
    }

    #[test]
    fn decodes_entity_encoded_enclosure_urls() {
        let feed = r#"<rss><channel><item>
            <title>Signed</title>
            <enclosure url="https://cdn.example.com/episode.mp3?token=a&amp;expires=99" type="audio/mpeg"/>
        </item><item>
            <title>Extensionless</title>
            <enclosure url="https://cdn.example.com/listen/12345" type="audio/mpeg"/>
        </item></channel></rss>"#;
        let episodes = parse_feed(feed);
        assert_eq!(episodes.len(), 2);
        assert_eq!(
            episodes[0].audio_url,
            "https://cdn.example.com/episode.mp3?token=a&expires=99"
        );
        assert_eq!(episodes[1].audio_url, "https://cdn.example.com/listen/12345");
    }

    #[test]
    fn rejects_invalid_audio_urls_and_durations() {
        let feed = r#"<rss><channel><item>
            <title>Bad URL</title>
            <enclosure url="https://user:pass@cdn.example.com/a.mp3" type="audio/mpeg"/>
        </item><item>
            <title>Bad duration</title>
            <itunes:duration>not-a-duration</itunes:duration>
            <enclosure url="https://cdn.example.com/b.mp3" type="audio/mpeg"/>
        </item></channel></rss>"#;
        let episodes = parse_feed(feed);
        assert_eq!(episodes.len(), 1);
        assert_eq!(episodes[0].title, "Bad duration");
        assert!(episodes[0].duration_secs.is_none());
    }
}
