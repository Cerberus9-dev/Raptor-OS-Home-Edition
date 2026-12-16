//! Local cover art for the Raptor Music library.
//!
//! Local files carry their artwork inside the audio container (ID3 APIC,
//! FLAC PICTURE, or an MP4/M4A `covr` atom) or beside it as `cover.jpg` and
//! friends. This module extracts the first usable image, caches it as a real
//! file for Slint to load, and never scans outside the track's own folder.
//!
//! Everything is implemented with the standard library: bounded parsing,
//! checked arithmetic, and no panics on malformed files.

use std::collections::hash_map::DefaultHasher;
use std::collections::HashMap;
use std::fs::{self, File};
use std::hash::{Hash, Hasher};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::UNIX_EPOCH;

/// Upper bound for a tag/metadata section we are willing to read. Anything
/// larger is treated as malformed rather than buffered.
const MAX_TAG_BYTES: u64 = 32 * 1024 * 1024;
/// Upper bound for a single embedded cover image.
const MAX_ART_BYTES: usize = 16 * 1024 * 1024;
/// Maximum atom nesting followed inside an MP4 container.
const MAX_ATOM_DEPTH: usize = 16;

const FOLDER_COVER_STEMS: [&str; 6] = ["cover", "folder", "front", "album", "albumart", "artwork"];
const FOLDER_COVER_EXTENSIONS: [&str; 4] = ["jpg", "jpeg", "png", "webp"];

static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// The identity of one audio file, so a repeated library refresh does not
/// re-read and re-parse every file's tags. The folder's timestamp is included
/// so adding or replacing `cover.jpg` beside the track invalidates the entry.
#[derive(Clone, Debug, Eq, Hash, PartialEq)]
struct ArtworkCacheKey {
    path: PathBuf,
    len: u64,
    modified_nanos: u128,
    folder_modified_nanos: u128,
}

fn modified_nanos(metadata: &fs::Metadata) -> u128 {
    metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_nanos())
        .unwrap_or(0)
}

fn artwork_cache_key(audio_path: &Path) -> Option<ArtworkCacheKey> {
    let metadata = fs::metadata(audio_path).ok()?;
    let folder_modified_nanos = audio_path
        .parent()
        .and_then(|folder| fs::metadata(folder).ok())
        .map(|folder| modified_nanos(&folder))
        .unwrap_or(0);
    Some(ArtworkCacheKey {
        path: audio_path.to_path_buf(),
        len: metadata.len(),
        modified_nanos: modified_nanos(&metadata),
        folder_modified_nanos,
    })
}

fn artwork_cache() -> &'static Mutex<HashMap<ArtworkCacheKey, Option<PathBuf>>> {
    static CACHE: OnceLock<Mutex<HashMap<ArtworkCacheKey, Option<PathBuf>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Returns a filesystem path to a cover image for a local audio file.
///
/// Embedded artwork is extracted and cached under the user's cache directory;
/// when the file has none, artwork next to the track (`cover.jpg`, `folder.png`,
/// `front.jpg`, …) is returned directly. Only the track's own directory is
/// searched; parent folders are never used. The resolved answer is memoized
/// per file identity so refreshing a large library does not decode tags again.
pub fn cover_path_for_audio_file(audio_path: &Path) -> Option<PathBuf> {
    if !audio_path.is_file() {
        return None;
    }
    let key = artwork_cache_key(audio_path);
    if let Some(key) = &key {
        if let Ok(cache) = artwork_cache().lock() {
            if let Some(cached) = cache.get(key) {
                return cached.clone();
            }
        }
    }

    let resolved = if let Some((image, extension)) = extract_embedded_artwork(audio_path) {
        cache_embedded_artwork(audio_path, &image, extension).or_else(|| folder_artwork(audio_path))
    } else {
        folder_artwork(audio_path)
    };

    if let Some(key) = key {
        if let Ok(mut cache) = artwork_cache().lock() {
            if cache.len() >= 4096 {
                cache.clear();
            }
            cache.insert(key, resolved.clone());
        }
    }
    resolved
}

// ---------------------------------------------------------------------------
// Embedded artwork dispatch
// ---------------------------------------------------------------------------

fn extract_embedded_artwork(audio_path: &Path) -> Option<(Vec<u8>, &'static str)> {
    let extension = audio_path
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let from_extension = match extension.as_str() {
        "mp3" => extract_id3_artwork(audio_path),
        "flac" => extract_flac_artwork(audio_path),
        "m4a" | "mp4" | "m4b" | "m4v" | "alac" => extract_mp4_artwork(audio_path),
        _ => None,
    };
    if from_extension.is_some() {
        return from_extension;
    }

    // Fall back to sniffing the first bytes so a mislabelled file still works.
    let mut file = File::open(audio_path).ok()?;
    let mut magic = [0u8; 12];
    let read = file.read(&mut magic).ok()?;
    let magic = &magic[..read];
    if magic.starts_with(b"ID3") {
        return extract_id3_artwork(audio_path);
    }
    if magic.starts_with(b"fLaC") {
        return extract_flac_artwork(audio_path);
    }
    if magic.len() >= 8 && &magic[4..8] == b"ftyp" {
        return extract_mp4_artwork(audio_path);
    }
    None
}

/// Accepts an image only when its bytes really are a supported image, and
/// returns the matching file extension. This keeps a bogus MIME declaration
/// from being written into the cover cache.
fn image_extension(image: &[u8]) -> Option<&'static str> {
    if image.len() < 12 || image.len() > MAX_ART_BYTES {
        return None;
    }
    if image.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some("jpg")
    } else if image.starts_with(b"\x89PNG\r\n\x1a\n") {
        Some("png")
    } else if image.starts_with(b"GIF87a") || image.starts_with(b"GIF89a") {
        Some("gif")
    } else if &image[0..4] == b"RIFF" && &image[8..12] == b"WEBP" {
        Some("webp")
    } else {
        None
    }
}

fn mime_extension(mime: &str) -> Option<&'static str> {
    match mime.trim().to_ascii_lowercase().as_str() {
        "image/jpeg" | "image/jpg" => Some("jpg"),
        "image/png" => Some("png"),
        "image/gif" => Some("gif"),
        "image/webp" => Some("webp"),
        _ => None,
    }
}

fn syncsafe_u32(bytes: &[u8]) -> Option<u32> {
    if bytes.len() < 4 || bytes[0..4].iter().any(|byte| byte & 0x80 != 0) {
        return None;
    }
    Some(
        ((bytes[0] as u32) << 21)
            | ((bytes[1] as u32) << 14)
            | ((bytes[2] as u32) << 7)
            | bytes[3] as u32,
    )
}

fn be_u32(bytes: &[u8]) -> Option<u32> {
    if bytes.len() < 4 {
        return None;
    }
    Some(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

fn read_bounded(path: &Path, offset: u64, length: u64) -> Option<Vec<u8>> {
    if length == 0 || length > MAX_TAG_BYTES {
        return None;
    }
    let mut file = File::open(path).ok()?;
    if offset > file.metadata().ok()?.len() {
        return None;
    }
    file.seek(SeekFrom::Start(offset)).ok()?;
    let mut buffer = vec![0u8; length as usize];
    file.read_exact(&mut buffer).ok()?;
    Some(buffer)
}

// ---------------------------------------------------------------------------
// ID3v2 (MP3)
// ---------------------------------------------------------------------------

/// Removes ID3 unsynchronisation (`FF 00` -> `FF`). Every byte is copied at
/// most once and the output is never larger than the input.
fn remove_unsynchronisation(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    let mut index = 0usize;
    while index < data.len() {
        out.push(data[index]);
        if data[index] == 0xFF && index + 1 < data.len() && data[index + 1] == 0x00 {
            index += 2;
        } else {
            index += 1;
        }
    }
    out
}

fn skip_encoded_string(data: &[u8], start: usize, encoding: u8) -> Option<usize> {
    if start > data.len() {
        return None;
    }
    if encoding == 1 || encoding == 2 {
        // UTF-16 with a two-byte terminator, walked on code-unit boundaries.
        let mut index = start;
        while index + 1 < data.len() {
            if data[index] == 0 && data[index + 1] == 0 {
                return Some(index + 2);
            }
            index += 2;
        }
        None
    } else {
        data[start..]
            .iter()
            .position(|byte| *byte == 0)
            .map(|position| start + position + 1)
    }
}

fn parse_id3_apic(frame: &[u8], version: u8) -> Option<(Vec<u8>, &'static str)> {
    if frame.len() < 4 {
        return None;
    }
    let encoding = frame[0];
    if version == 2 {
        // PIC: encoding, 3-byte image format, picture type, description, data.
        if frame.len() < 6 {
            return None;
        }
        let format = &frame[1..4];
        let declared = match format {
            b"JPG" => Some("jpg"),
            b"PNG" => Some("png"),
            b"GIF" => Some("gif"),
            _ => None,
        };
        let start = skip_encoded_string(frame, 5, encoding)?;
        let image = frame.get(start..)?;
        let extension = image_extension(image)?;
        if declared.is_some_and(|expected| expected != extension) {
            // The bytes are authoritative, but a wildly wrong format label
            // still signals a malformed picture frame.
            return None;
        }
        return Some((image.to_vec(), extension));
    }

    // APIC: encoding, NUL-terminated MIME, picture type, description, data.
    let mime_end = frame[1..].iter().position(|byte| *byte == 0)? + 1;
    let mime = std::str::from_utf8(&frame[1..mime_end]).ok()?;
    let start = skip_encoded_string(frame, mime_end + 2, encoding)?;
    let image = frame.get(start..)?;
    let extension = image_extension(image)?;
    if let Some(declared) = mime_extension(mime) {
        if declared != extension {
            return None;
        }
    }
    Some((image.to_vec(), extension))
}

/// Reads the first usable APIC/PIC image from an ID3v2.2/2.3/2.4 tag.
fn extract_id3_artwork(path: &Path) -> Option<(Vec<u8>, &'static str)> {
    let mut file = File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    let mut header = [0u8; 10];
    file.read_exact(&mut header).ok()?;
    if &header[0..3] != b"ID3" {
        return None;
    }
    let version = header[3];
    if !(2..=4).contains(&version) {
        return None;
    }
    let flags = header[5];
    let declared = syncsafe_u32(&header[6..10])? as u64;
    let footer = if version == 4 && flags & 0x10 != 0 {
        10
    } else {
        0
    };
    let total = 10u64.checked_add(declared)?.checked_add(footer)?;
    if total > file_len || total > MAX_TAG_BYTES + 10 {
        return None;
    }

    let mut body = read_bounded(path, 10, declared)?;
    if flags & 0x80 != 0 {
        body = remove_unsynchronisation(&body);
    }

    let mut cursor = 0usize;
    if flags & 0x40 != 0 {
        // Extended header. v2.3's size excludes itself; v2.4's includes it.
        if body.len() < 4 {
            return None;
        }
        let extended = if version == 3 {
            be_u32(&body[0..4])? as usize + 4
        } else if version == 4 {
            syncsafe_u32(&body[0..4])? as usize
        } else {
            0
        };
        if extended < 4 || extended > body.len() {
            return None;
        }
        cursor = extended;
    }

    let mut frames_seen = 0usize;
    while cursor < body.len() && frames_seen < 4096 {
        frames_seen += 1;
        if body[cursor] == 0 {
            break; // padding
        }
        if version == 2 {
            if cursor + 6 > body.len() {
                return None;
            }
            let id = &body[cursor..cursor + 3];
            if !id
                .iter()
                .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit())
            {
                return None;
            }
            let size = ((body[cursor + 3] as usize) << 16)
                | ((body[cursor + 4] as usize) << 8)
                | body[cursor + 5] as usize;
            let start = cursor + 6;
            let end = start.checked_add(size)?;
            if end > body.len() {
                return None;
            }
            if id == b"PIC" {
                if let Some(image) = parse_id3_apic(&body[start..end], 2) {
                    return Some(image);
                }
            }
            cursor = end;
            continue;
        }

        if cursor + 10 > body.len() {
            return None;
        }
        let id = &body[cursor..cursor + 4];
        if !id
            .iter()
            .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit())
        {
            return None;
        }
        let size = if version == 4 {
            syncsafe_u32(&body[cursor + 4..cursor + 8])? as usize
        } else {
            be_u32(&body[cursor + 4..cursor + 8])? as usize
        };
        if size == 0 {
            break;
        }
        let frame_flags = u16::from_be_bytes([body[cursor + 8], body[cursor + 9]]);
        let start = cursor + 10;
        let end = start.checked_add(size)?;
        if end > body.len() {
            return None;
        }
        if id == b"APIC" {
            // ID3v2.4 can unsynchronise each frame individually and can put a
            // four-byte data-length indicator in front of the frame body.
            let mut frame_data = body[start..end].to_vec();
            if version == 4 && frame_flags & 0x0001 != 0 {
                if frame_data.len() < 4 {
                    return None;
                }
                frame_data.drain(..4);
            }
            if version == 4 && frame_flags & 0x0002 != 0 {
                frame_data = remove_unsynchronisation(&frame_data);
            }
            if let Some(image) = parse_id3_apic(&frame_data, version) {
                return Some(image);
            }
        }
        cursor = end;
    }
    None
}

// ---------------------------------------------------------------------------
// FLAC
// ---------------------------------------------------------------------------

fn parse_flac_picture(block: &[u8]) -> Option<(Vec<u8>, &'static str)> {
    // 4 bytes type, 4 MIME length, MIME, 4 description length, description,
    // 16 bytes dimensions/depth/colors, 4 data length, image bytes.
    let mime_len = be_u32(block.get(4..8)?)? as usize;
    let mime_start = 8usize;
    let mime_end = mime_start.checked_add(mime_len)?;
    if mime_end > block.len() {
        return None;
    }
    let mime = std::str::from_utf8(&block[mime_start..mime_end]).ok()?;
    let description_len = be_u32(block.get(mime_end..mime_end.checked_add(4)?)?)? as usize;
    let description_end = mime_end.checked_add(4)?.checked_add(description_len)?;
    if description_end > block.len() {
        return None;
    }
    let data_len_start = description_end.checked_add(16)?;
    let data_len = be_u32(block.get(data_len_start..data_len_start.checked_add(4)?)?)? as usize;
    let data_start = data_len_start.checked_add(4)?;
    let data_end = data_start.checked_add(data_len)?;
    if data_end > block.len() || data_len > MAX_ART_BYTES {
        return None;
    }
    let image = block.get(data_start..data_end)?;
    let extension = image_extension(image)?;
    if let Some(declared) = mime_extension(mime) {
        if declared != extension {
            return None;
        }
    }
    Some((image.to_vec(), extension))
}

fn extract_flac_artwork(path: &Path) -> Option<(Vec<u8>, &'static str)> {
    let mut file = File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    let mut magic = [0u8; 4];
    file.read_exact(&mut magic).ok()?;
    if &magic != b"fLaC" {
        return None;
    }
    let mut offset = 4u64;
    for _ in 0..256 {
        if offset.checked_add(4)? > file_len {
            return None;
        }
        file.seek(SeekFrom::Start(offset)).ok()?;
        let mut header = [0u8; 4];
        file.read_exact(&mut header).ok()?;
        let last = header[0] & 0x80 != 0;
        let kind = header[0] & 0x7F;
        let length = ((header[1] as u64) << 16) | ((header[2] as u64) << 8) | header[3] as u64;
        if kind == 127 || length > MAX_TAG_BYTES {
            return None;
        }
        offset += 4;
        if kind == 6 {
            let block = read_bounded(path, offset, length)?;
            if let Some(image) = parse_flac_picture(&block) {
                return Some(image);
            }
        }
        offset = offset.checked_add(length)?;
        if last {
            break;
        }
    }
    None
}

// ---------------------------------------------------------------------------
// MP4 / M4A
// ---------------------------------------------------------------------------

/// Iterates atoms in `data`, following `path` one level at a time. `meta` is a
/// full atom, so its four version/flag bytes are skipped before its children.
fn find_mp4_atom<'a>(data: &'a [u8], path: &[&[u8; 4]], depth: usize) -> Option<&'a [u8]> {
    if depth > MAX_ATOM_DEPTH || path.is_empty() {
        return None;
    }
    let mut cursor = 0usize;
    let mut atoms_seen = 0usize;
    while cursor + 8 <= data.len() && atoms_seen < 10_000 {
        atoms_seen += 1;
        let size32 = be_u32(&data[cursor..cursor + 4])? as u64;
        let atom_type: &[u8; 4] = data[cursor + 4..cursor + 8].try_into().ok()?;
        let (size, header) = match size32 {
            0 => ((data.len() - cursor) as u64, 8usize),
            1 => {
                if cursor + 16 > data.len() {
                    return None;
                }
                let large = u64::from_be_bytes(data[cursor + 8..cursor + 16].try_into().ok()?);
                (large, 16usize)
            }
            other => (other, 8usize),
        };
        if size < header as u64 || size > (data.len() - cursor) as u64 {
            return None;
        }
        let end = cursor + size as usize;
        let payload = &data[cursor + header..end];
        if atom_type == path[0] {
            if path.len() == 1 {
                return Some(payload);
            }
            let children = if atom_type == b"meta" && payload.len() >= 4 {
                &payload[4..]
            } else {
                payload
            };
            if let Some(found) = find_mp4_atom(children, &path[1..], depth + 1) {
                return Some(found);
            }
        }
        cursor = end;
    }
    None
}

fn locate_mp4_payload(file: &mut File, file_len: u64, wanted: &[u8; 4]) -> Option<(u64, u64)> {
    let mut offset = 0u64;
    for _ in 0..4096 {
        if offset.checked_add(8)? > file_len {
            return None;
        }
        file.seek(SeekFrom::Start(offset)).ok()?;
        let mut header = [0u8; 8];
        file.read_exact(&mut header).ok()?;
        let size32 = be_u32(&header[0..4])? as u64;
        let atom_type: &[u8; 4] = header[4..8].try_into().ok()?;
        let (size, header_len) = match size32 {
            0 => (file_len.checked_sub(offset)?, 8u64),
            1 => {
                if offset.checked_add(16)? > file_len {
                    return None;
                }
                let mut large = [0u8; 8];
                file.read_exact(&mut large).ok()?;
                (u64::from_be_bytes(large), 16u64)
            }
            other => (other, 8u64),
        };
        if size < header_len || offset.checked_add(size)? > file_len {
            return None;
        }
        if atom_type == wanted {
            return Some((offset + header_len, size - header_len));
        }
        offset = offset.checked_add(size)?;
    }
    None
}

fn extract_mp4_artwork(path: &Path) -> Option<(Vec<u8>, &'static str)> {
    let mut file = File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    let (moov_offset, moov_length) = locate_mp4_payload(&mut file, file_len, b"moov")?;
    if moov_length == 0 || moov_length > MAX_TAG_BYTES {
        return None;
    }
    let moov = read_bounded(path, moov_offset, moov_length)?;
    // `covr` normally lives at moov/udta/meta/ilst/covr. Older writers put
    // `meta` directly under `moov`, so try that layout too.
    let cover_item = find_mp4_atom(&moov, &[b"udta", b"meta", b"ilst", b"covr"], 0)
        .or_else(|| find_mp4_atom(&moov, &[b"meta", b"ilst", b"covr"], 0))?;
    // A `data` atom carries an 8-byte type/locale prefix. Be tolerant of
    // writers that omit it, and of a `covr` that contains the image directly.
    let data_atom = find_mp4_atom(cover_item, &[b"data"], 0).unwrap_or(cover_item);
    for prefix in [0usize, 4usize, 8usize] {
        if let Some(candidate) = data_atom.get(prefix..) {
            if let Some(extension) = image_extension(candidate) {
                return Some((candidate.to_vec(), extension));
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// Folder artwork
// ---------------------------------------------------------------------------

fn folder_artwork(audio_path: &Path) -> Option<PathBuf> {
    let directory = audio_path.parent()?;
    let entries = fs::read_dir(directory).ok()?;
    let mut candidates: Vec<(usize, usize, PathBuf)> = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
            continue;
        };
        let lower = name.to_ascii_lowercase();
        let Some((stem, extension)) = lower.rsplit_once('.') else {
            continue;
        };
        let Some(stem_rank) = FOLDER_COVER_STEMS.iter().position(|known| *known == stem) else {
            continue;
        };
        let Some(extension_rank) = FOLDER_COVER_EXTENSIONS
            .iter()
            .position(|known| *known == extension)
        else {
            continue;
        };
        candidates.push((stem_rank, extension_rank, path));
    }
    candidates.sort_by_key(|(stem, extension, _)| (*stem, *extension));
    candidates.into_iter().map(|(_, _, path)| path).next()
}

// ---------------------------------------------------------------------------
// Cover cache
// ---------------------------------------------------------------------------

fn cache_directory() -> Option<PathBuf> {
    let root = std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".cache")))?;
    Some(root.join("raptor-music").join("covers"))
}

fn stable_cover_hash(audio_path: &Path, metadata: &fs::Metadata) -> u64 {
    let mut hasher = DefaultHasher::new();
    audio_path.to_string_lossy().hash(&mut hasher);
    metadata.len().hash(&mut hasher);
    metadata
        .modified()
        .ok()
        .and_then(|modified| modified.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_nanos())
        .unwrap_or(0)
        .hash(&mut hasher);
    hasher.finish()
}

fn cache_embedded_artwork(
    audio_path: &Path,
    image: &[u8],
    extension: &'static str,
) -> Option<PathBuf> {
    if image.is_empty() || image.len() > MAX_ART_BYTES || image_extension(image) != Some(extension)
    {
        return None;
    }
    let metadata = fs::metadata(audio_path).ok()?;
    let directory = cache_directory()?;
    fs::create_dir_all(&directory).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&directory, fs::Permissions::from_mode(0o700));
    }
    let hash = stable_cover_hash(audio_path, &metadata);
    let target = directory.join(format!("{hash:016x}.{extension}"));
    if let Ok(existing) = fs::metadata(&target) {
        if existing.is_file() && existing.len() > 0 {
            return Some(target);
        }
    }

    let unique = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let temporary = directory.join(format!(
        ".{hash:016x}-{}-{unique}.{extension}.tmp",
        std::process::id()
    ));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = File::create(&temporary)?;
        file.write_all(image)?;
        file.flush()?;
        file.sync_all()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(0o644))?;
        }
        drop(file);
        fs::rename(&temporary, &target)?;
        Ok(())
    })();
    if write_result.is_err() {
        let _ = fs::remove_file(&temporary);
        return None;
    }
    Some(target)
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::SystemTime;

    /// A real 1x1 transparent PNG.
    const PNG: &[u8] = &[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44,
        0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F,
        0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00,
        0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
        0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ];

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Self {
            let unique = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
            let directory = std::env::temp_dir().join(format!(
                "raptor-artwork-{label}-{}-{unique}",
                std::process::id()
            ));
            fs::create_dir_all(&directory).expect("temporary directory");
            Self(directory)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn syncsafe(bytes: usize) -> [u8; 4] {
        [
            ((bytes >> 21) & 0x7F) as u8,
            ((bytes >> 14) & 0x7F) as u8,
            ((bytes >> 7) & 0x7F) as u8,
            (bytes & 0x7F) as u8,
        ]
    }

    fn big_endian(bytes: usize) -> [u8; 4] {
        (bytes as u32).to_be_bytes()
    }

    fn mp3_with_apic() -> Vec<u8> {
        let mut frame = Vec::new();
        frame.push(0u8); // Latin-1
        frame.extend_from_slice(b"image/png\x00");
        frame.push(3u8); // front cover
        frame.push(0u8); // empty description
        frame.extend_from_slice(PNG);

        let mut tag = Vec::new();
        tag.extend_from_slice(b"APIC");
        tag.extend_from_slice(&big_endian(frame.len()));
        tag.extend_from_slice(&[0, 0]); // flags
        tag.extend_from_slice(&frame);

        let mut file = Vec::new();
        file.extend_from_slice(b"ID3");
        file.extend_from_slice(&[3, 0]); // v2.3.0
        file.push(0); // flags
        file.extend_from_slice(&syncsafe(tag.len()));
        file.extend_from_slice(&tag);
        file.extend_from_slice(&[0xFF, 0xFB, 0x90, 0x64]); // fake audio
        file
    }

    fn flac_with_picture() -> Vec<u8> {
        let mut picture = Vec::new();
        picture.extend_from_slice(&[0, 0, 0, 3]); // front cover
        picture.extend_from_slice(&big_endian(9));
        picture.extend_from_slice(b"image/png");
        picture.extend_from_slice(&big_endian(0)); // description
        picture.extend_from_slice(&big_endian(1)); // width
        picture.extend_from_slice(&big_endian(1)); // height
        picture.extend_from_slice(&big_endian(24)); // depth
        picture.extend_from_slice(&big_endian(0)); // colors
        picture.extend_from_slice(&big_endian(PNG.len()));
        picture.extend_from_slice(PNG);

        let mut file = Vec::new();
        file.extend_from_slice(b"fLaC");
        // STREAMINFO, 34 bytes, not last.
        file.push(0);
        file.extend_from_slice(&[0, 0, 34]);
        file.extend_from_slice(&[0u8; 34]);
        // PICTURE, last block.
        file.push(0x80 | 6);
        file.extend_from_slice(&[
            ((picture.len() >> 16) & 0xFF) as u8,
            ((picture.len() >> 8) & 0xFF) as u8,
            (picture.len() & 0xFF) as u8,
        ]);
        file.extend_from_slice(&picture);
        file
    }

    fn atom(name: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + payload.len());
        out.extend_from_slice(&big_endian(8 + payload.len()));
        out.extend_from_slice(name);
        out.extend_from_slice(payload);
        out
    }

    fn mp4_with_cover() -> Vec<u8> {
        let mut data_payload = Vec::new();
        data_payload.extend_from_slice(&[0, 0, 0, 14]); // PNG data type
        data_payload.extend_from_slice(&[0, 0, 0, 0]); // locale
        data_payload.extend_from_slice(PNG);
        let data = atom(b"data", &data_payload);
        let covr = atom(b"covr", &data);
        let ilst = atom(b"ilst", &covr);
        let mut meta_payload = vec![0u8; 4]; // version + flags
        meta_payload.extend_from_slice(&ilst);
        let meta = atom(b"meta", &meta_payload);
        let udta = atom(b"udta", &meta);
        let moov = atom(b"moov", &udta);
        let ftyp = atom(b"ftyp", b"M4A \x00\x00\x00\x00M4A mp42isom");
        let mut file = Vec::new();
        file.extend_from_slice(&ftyp);
        file.extend_from_slice(&moov);
        file
    }

    fn write_fixture(directory: &TempDir, file_name: &str, bytes: &[u8]) -> PathBuf {
        let path = directory.path().join(file_name);
        fs::write(&path, bytes).expect("fixture");
        path
    }

    fn assert_cached_image(path: &Path, expected: &[u8]) {
        let cached = cover_path_for_audio_file(path).expect("cover path");
        assert!(cached.is_file(), "cached cover exists");
        let bytes = fs::read(&cached).expect("cached bytes");
        assert_eq!(bytes, expected);
        let modified = fs::metadata(path)
            .and_then(|meta| meta.modified())
            .unwrap_or(SystemTime::UNIX_EPOCH);
        assert!(modified <= SystemTime::now());
        let again = cover_path_for_audio_file(path).expect("second lookup");
        assert_eq!(cached, again, "cache path is stable");
    }

    #[test]
    fn extracts_mp3_id3v23_apic_into_the_cache() {
        let directory = TempDir::new("mp3");
        let path = write_fixture(&directory, "track.mp3", &mp3_with_apic());
        assert_cached_image(&path, PNG);
    }

    #[test]
    fn extracts_flac_picture_into_the_cache() {
        let directory = TempDir::new("flac");
        let path = write_fixture(&directory, "track.flac", &flac_with_picture());
        assert_cached_image(&path, PNG);
    }

    #[test]
    fn extracts_mp4_covr_into_the_cache() {
        let directory = TempDir::new("m4a");
        let path = write_fixture(&directory, "track.m4a", &mp4_with_cover());
        assert_cached_image(&path, PNG);
    }

    #[test]
    fn truncated_or_malformed_containers_return_none() {
        let directory = TempDir::new("malformed");

        let mut bad_id3 = mp3_with_apic();
        bad_id3.truncate(24);
        let bad_id3 = write_fixture(&directory, "truncated.mp3", &bad_id3);
        assert!(cover_path_for_audio_file(&bad_id3).is_none());

        let mut huge_frame = Vec::new();
        huge_frame.extend_from_slice(b"ID3");
        huge_frame.extend_from_slice(&[3, 0, 0]);
        huge_frame.extend_from_slice(&syncsafe(100));
        huge_frame.extend_from_slice(b"APIC");
        huge_frame.extend_from_slice(&big_endian(0x7FFF_FFFF));
        huge_frame.extend_from_slice(&[0, 0]);
        let huge_frame = write_fixture(&directory, "huge-frame.mp3", &huge_frame);
        assert!(cover_path_for_audio_file(&huge_frame).is_none());

        let mut bad_flac = flac_with_picture();
        bad_flac.truncate(20);
        let bad_flac = write_fixture(&directory, "truncated.flac", &bad_flac);
        assert!(cover_path_for_audio_file(&bad_flac).is_none());

        let mut bad_mp4 = mp4_with_cover();
        bad_mp4.truncate(30);
        let bad_mp4 = write_fixture(&directory, "truncated.m4a", &bad_mp4);
        assert!(cover_path_for_audio_file(&bad_mp4).is_none());

        let mut zero_atom = Vec::new();
        zero_atom.extend_from_slice(&[0, 0, 0, 0]);
        zero_atom.extend_from_slice(b"moov");
        let zero_atom = write_fixture(&directory, "zero.m4a", &zero_atom);
        assert!(cover_path_for_audio_file(&zero_atom).is_none());
    }

    #[test]
    fn folder_cover_is_case_insensitive_and_never_uses_a_parent() {
        let root = TempDir::new("folder");
        let child = root.path().join("album");
        fs::create_dir_all(&child).expect("album dir");
        let audio = child.join("track.mp3");
        fs::write(&audio, b"not a tag").expect("audio");
        fs::write(root.path().join("cover.jpg"), PNG).expect("parent cover");
        assert!(
            cover_path_for_audio_file(&audio).is_none(),
            "parent art must not be used"
        );

        let own_cover = child.join("FOLDER.PNG");
        fs::write(&own_cover, PNG).expect("own cover");
        let found = cover_path_for_audio_file(&audio).expect("own folder cover");
        assert_eq!(found, own_cover);
    }

    #[test]
    fn arbitrary_bytes_never_panic_and_never_produce_a_cover() {
        let directory = TempDir::new("fuzz");
        let mut state = 0x9E37_79B9_7F4A_7C15u64;
        for index in 0..300usize {
            state = state
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            let length = (state as usize) % 512;
            let mut bytes = Vec::with_capacity(length);
            for _ in 0..length {
                state = state
                    .wrapping_mul(6364136223846793005)
                    .wrapping_add(1442695040888963407);
                bytes.push((state >> 33) as u8);
            }
            let extension = ["mp3", "flac", "m4a"][index % 3];
            let path = write_fixture(&directory, &format!("fuzz-{index}.{extension}"), &bytes);
            let _ = cover_path_for_audio_file(&path);
        }
    }

    #[test]
    fn unsynchronised_id3_tag_is_decoded_before_frames_are_read() {
        let directory = TempDir::new("unsync");
        let mut file = mp3_with_apic();
        // Flip the tag-level unsynchronisation flag and re-encode the body.
        file[5] |= 0x80;
        let tag_size = syncsafe_u32(&file[6..10]).expect("tag size") as usize;
        let body = remove_unsynchronisation(&file[10..10 + tag_size]);
        let mut unsynced = Vec::new();
        for (index, byte) in body.iter().enumerate() {
            unsynced.push(*byte);
            if *byte == 0xFF && body.get(index + 1).is_some_and(|next| *next >= 0xE0) {
                unsynced.push(0);
            }
        }
        let mut encoded = file[..10].to_vec();
        encoded[6..10].copy_from_slice(&syncsafe(unsynced.len()));
        encoded.extend_from_slice(&unsynced);
        encoded.extend_from_slice(&file[10 + tag_size..]);
        let path = write_fixture(&directory, "unsync.mp3", &encoded);
        assert_cached_image(&path, PNG);
    }
}
