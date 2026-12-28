use crate::cancel::{CancelToken, CANCELLED_MESSAGE};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, SeekMode, SeekTo};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

pub struct AudioMetadata {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
}

/// Extra time decoded before a seek target. Ogg Vorbis needs a pre-roll
/// packet to rebuild its overlap state after a decoder reset; the longest
/// Vorbis block (8192 frames) is shorter than this at every normal rate.
const SEEK_PREROLL_SECS: f64 = 2.0;

pub struct AudioDecoder {
    format_reader: Box<dyn symphonia::core::formats::FormatReader>,
    decoder: Box<dyn symphonia::core::codecs::Decoder>,
    track_id: u32,
    sample_rate: u32,
    channels: usize,
    duration_secs: Option<u64>,
    /// Decoded samples that start exactly at the last seek target. They are
    /// returned by the next `next_packet_samples` call.
    buffered_samples: Option<Vec<f32>>,
    /// Encoder priming delay at the start of the container timeline (MP4
    /// edit lists). Content time zero is this far into the media.
    priming_secs: f64,
    /// Decoder frames still to drop from the front when playback starts at
    /// the beginning of the file.
    trim_front_frames: u64,
}

impl AudioDecoder {
    pub fn extract_metadata(path: &Path) -> Result<AudioMetadata, String> {
        let file = File::open(path).map_err(|e| format!("Failed to open file: {}", e))?;
        let mss = MediaSourceStream::new(Box::new(file), Default::default());
        let mut hint = Hint::new();
        if let Some(ext) = path.extension().and_then(|e| e.to_str()) {
            hint.with_extension(ext);
        }

        let probed = symphonia::default::get_probe()
            .format(
                &hint,
                mss,
                &FormatOptions { enable_gapless: true, ..Default::default() },
                &MetadataOptions::default(),
            )
            .map_err(|e| format!("Failed to probe format: {}", e))?;

        let mut format_reader = probed.format;
        let track = format_reader
            .tracks()
            .iter()
            .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
            .ok_or_else(|| "No supported audio tracks found".to_string())?;

        let duration_secs = track.codec_params.n_frames.and_then(|frames| {
            track
                .codec_params
                .sample_rate
                .map(|sr| frames / sr as u64)
                .filter(|seconds| *seconds > 0)
        });

        let mut title = path.file_stem().unwrap_or_default().to_string_lossy().to_string();
        let mut artist = "Unknown Artist".to_string();
        let mut album = None;

        if let Some(metadata) = format_reader.metadata().current() {
            for tag in metadata.tags() {
                match tag.std_key {
                    Some(symphonia::core::meta::StandardTagKey::TrackTitle) => {
                        title = tag.value.to_string();
                    }
                    Some(symphonia::core::meta::StandardTagKey::Artist) => {
                        artist = tag.value.to_string();
                    }
                    Some(symphonia::core::meta::StandardTagKey::Album) => {
                        album = Some(tag.value.to_string());
                    }
                    _ => {}
                }
            }
        }

        Ok(AudioMetadata {
            title,
            artist,
            album,
            duration_secs,
        })
    }

    pub fn new(path: &Path) -> Result<Self, String> {
        let priming_secs = mp4_priming_secs(path);
        let file = File::open(path).map_err(|e| format!("Failed to open file: {}", e))?;
        let mss = MediaSourceStream::new(Box::new(file), Default::default());
        let extension = path.extension().and_then(|e| e.to_str());
        Self::from_stream(mss, extension, priming_secs)
    }

    /// Open a remote file through an HTTP range stream. The decoder probes
    /// only the beginning of the media, so playback can start while the rest
    /// of the song or podcast episode is still arriving. The caller owns the
    /// fallback policy if this or a later read fails.
    pub fn new_http_stream(
        url: &str,
        extension: &str,
        allowed_hosts: &[&str],
        cancel: &CancelToken,
    ) -> Result<Self, String> {
        const MAX_PROGRESSIVE_BYTES: u64 = 256 * 1024 * 1024;
        let mut source = crate::source::http_stream::HttpMediaSource::new(
            url,
            MAX_PROGRESSIVE_BYTES,
            allowed_hosts,
            cancel.clone(),
        )?;
        let extension = extension
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric())
            .then_some(extension);
        // Remote MP4/M4A streams use the same edit-list priming trim as local
        // files. Servers without range support are left to the plain probe.
        let priming_secs = if mp4_extension(extension) && source.is_seekable() {
            match source.byte_len() {
                Some(len) => {
                    let seconds = mp4_priming_secs_reader(&mut source, len);
                    let _ = source.seek(SeekFrom::Start(0));
                    seconds
                }
                None => 0.0,
            }
        } else {
            0.0
        };
        let mss = MediaSourceStream::new(Box::new(source), Default::default());
        Self::from_stream(mss, extension, priming_secs)
    }

    fn from_stream(
        mss: MediaSourceStream,
        extension: Option<&str>,
        priming_secs: f64,
    ) -> Result<Self, String> {
        let mut hint = Hint::new();
        if let Some(ext) = extension {
            hint.with_extension(ext);
        }

        let probed = symphonia::default::get_probe()
            .format(
                &hint,
                mss,
                &FormatOptions { enable_gapless: true, ..Default::default() },
                &MetadataOptions::default(),
            )
            .map_err(|e| format!("Unsupported format or decode error: {}", e))?;

        let format_reader = probed.format;
        let track = format_reader
            .tracks()
            .iter()
            .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
            .ok_or_else(|| "No supported audio tracks found".to_string())?;

        let track_id = track.id;
        let sample_rate = track.codec_params.sample_rate.unwrap_or(44100);
        let channels = track.codec_params.channels.map(|c| c.count()).unwrap_or(2);
        let duration_secs = track.codec_params.n_frames.and_then(|frames| {
            track
                .codec_params
                .sample_rate
                .map(|sr| frames / sr as u64)
                // Some streams report a frame count of zero or an unknown
                // length. A zero-second duration would make the UI show 0:00
                // and make seek clamp every target to the start.
                .filter(|seconds| *seconds > 0)
        });

        let decoder = symphonia::default::get_codecs()
            .make(&track.codec_params, &DecoderOptions::default())
            .map_err(|e| format!("Failed to create decoder: {}", e))?;

        let priming_secs = if priming_secs.is_finite() && priming_secs > 0.0 {
            priming_secs
        } else {
            0.0
        };
        let mut stream = Self {
            format_reader,
            decoder,
            track_id,
            sample_rate,
            channels,
            duration_secs,
            buffered_samples: None,
            priming_secs,
            trim_front_frames: 0,
        };
        stream.prime_first_packet();
        stream.trim_front_frames =
            (priming_secs * stream.sample_rate as f64).round() as u64;
        Ok(stream)
    }

    /// Decode the first packet so the channel count and sample rate come from
    /// the decoder, not only the container. Some MP4 AAC files declare two
    /// channels in `stsd` even when the AAC stream is mono; trusting that
    /// field would treat mono frames as stereo and play the song at double
    /// speed. The decoded packet is kept for `next_packet_samples`.
    fn prime_first_packet(&mut self) {
        for _ in 0..8 {
            let Ok(packet) = self.format_reader.next_packet() else {
                break;
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            match self.decoder.decode(&packet) {
                Ok(decoded) => {
                    let spec = *decoded.spec();
                    if spec.channels.count() > 0 {
                        self.channels = spec.channels.count();
                    }
                    if spec.rate > 0 {
                        self.sample_rate = spec.rate;
                    }
                    let samples = copy_decoded_samples(decoded);
                    if !samples.is_empty() {
                        self.buffered_samples = Some(samples);
                        break;
                    }
                }
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(_) => break,
            }
        }
    }

    /// Position playback at `seconds` of content. The demuxer is seeked a
    /// little before the target and the decoder discards everything before
    /// it, using decoded packet timestamps. This keeps the landing point
    /// sample-accurate even when a decoder needs pre-roll packets (Ogg
    /// Vorbis loses its first packet after a reset), when the container adds
    /// encoder priming (MP4 edit lists), and when packet boundaries do not
    /// line up with the requested time. The first decoded packet at the
    /// target is buffered for the next `next_packet_samples` call. Returns
    /// the actual first-sample position so the caller can skip any residual.
    pub fn seek_to_secs(&mut self, seconds: f64) -> Result<f64, String> {
        if !seconds.is_finite() || seconds < 0.0 {
            return Err("The seek position is invalid".into());
        }
        let time_base = self
            .format_reader
            .tracks()
            .iter()
            .find(|track| track.id == self.track_id)
            .and_then(|track| track.codec_params.time_base)
            .ok_or_else(|| "This audio has no seek index".to_string())?;
        let target_media = seconds + self.priming_secs;
        let seek_from = (target_media - SEEK_PREROLL_SECS).max(0.0);
        let whole = seek_from.floor() as u64;
        self.format_reader
            .seek(
                SeekMode::Accurate,
                SeekTo::Time {
                    time: Time::new(whole, seek_from - whole as f64),
                    track_id: Some(self.track_id),
                },
            )
            .map_err(|error| format!("Could not seek this audio stream: {error}"))?;
        self.decoder.reset();
        self.buffered_samples = None;
        // The seek loop discards the encoder priming along with the prefix.
        self.trim_front_frames = 0;
        let channels = self.channels.max(1);
        let rate = self.sample_rate.max(1) as f64;
        loop {
            let packet = match self.format_reader.next_packet() {
                Ok(packet) => packet,
                Err(SymphoniaError::IoError(err)) => {
                    if err.kind() == std::io::ErrorKind::UnexpectedEof {
                        return Err("The seek position is past the end of this audio".into());
                    }
                    if err.kind() == std::io::ErrorKind::Interrupted {
                        return Err(CANCELLED_MESSAGE.to_string());
                    }
                    return Err(format!("I/O Error during seek: {}", err));
                }
                Err(SymphoniaError::ResetRequired) => {
                    return Err("Reset required during decoding".into());
                }
                Err(e) => return Err(format!("Decoding packet error: {}", e)),
            };
            if packet.track_id() != self.track_id {
                continue;
            }
            let start = time_base.calc_time(packet.ts());
            let packet_start = start.seconds as f64 + start.frac;
            let samples = match self.decoder.decode(&packet) {
                Ok(decoded) => copy_decoded_samples(decoded),
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(SymphoniaError::IoError(err)) => {
                    if err.kind() == std::io::ErrorKind::UnexpectedEof {
                        return Err("The seek position is past the end of this audio".into());
                    }
                    return Err(format!("I/O Error during packet decode: {}", err));
                }
                Err(e) => return Err(format!("Audio decode error: {}", e)),
            };
            let frames = samples.len() / channels;
            if frames == 0 {
                // Ogg Vorbis drops the first packet's output after a reset.
                continue;
            }
            let packet_end = packet_start + frames as f64 / rate;
            if packet_end <= target_media {
                continue;
            }
            let skip = if target_media > packet_start {
                (((target_media - packet_start) * rate).round() as usize).min(frames - 1)
            } else {
                0
            };
            let actual_media = packet_start + skip as f64 / rate;
            self.buffered_samples = Some(samples[skip * channels..].to_vec());
            return Ok((actual_media - self.priming_secs).max(0.0));
        }
    }

    pub fn sample_rate(&self) -> u32 {
        self.sample_rate
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    pub fn duration_secs(&self) -> Option<u64> {
        self.duration_secs
    }

    pub fn next_packet_samples(&mut self) -> Result<Option<Vec<f32>>, String> {
        let channels = self.channels.max(1);
        loop {
            let samples = if let Some(buffered) = self.buffered_samples.take() {
                buffered
            } else {
                let packet = match self.format_reader.next_packet() {
                    Ok(packet) => packet,
                    Err(SymphoniaError::IoError(err)) => {
                        if err.kind() == std::io::ErrorKind::UnexpectedEof {
                            return Ok(None);
                        }
                        if err.kind() == std::io::ErrorKind::Interrupted {
                            return Err(CANCELLED_MESSAGE.to_string());
                        }
                        return Err(format!("I/O Error during decode: {}", err));
                    }
                    Err(SymphoniaError::ResetRequired) => {
                        return Err("Reset required during decoding".into());
                    }
                    Err(e) => return Err(format!("Decoding packet error: {}", e)),
                };

                if packet.track_id() != self.track_id {
                    continue;
                }

                match self.decoder.decode(&packet) {
                    Ok(decoded) => copy_decoded_samples(decoded),
                    Err(SymphoniaError::DecodeError(_)) => continue,
                    Err(SymphoniaError::IoError(err)) => {
                        if err.kind() == std::io::ErrorKind::UnexpectedEof {
                            return Ok(None);
                        }
                        return Err(format!("I/O Error during packet decode: {}", err));
                    }
                    Err(e) => return Err(format!("Audio decode error: {}", e)),
                }
            };
            if self.trim_front_frames > 0 {
                let frames = samples.len() / channels;
                let drop = self.trim_front_frames.min(frames as u64) as usize;
                self.trim_front_frames -= drop as u64;
                if drop >= frames {
                    continue;
                }
                return Ok(Some(samples[drop * channels..].to_vec()));
            }
            return Ok(Some(samples));
        }
    }
}

/// Copy a decoded frame into an owned interleaved buffer so the decoder
/// borrow ends at the helper boundary.
fn copy_decoded_samples(decoded: symphonia::core::audio::AudioBufferRef<'_>) -> Vec<f32> {
    let spec = *decoded.spec();
    let capacity = decoded.capacity() as u64;
    let mut sample_buf = symphonia::core::audio::SampleBuffer::<f32>::new(capacity, spec);
    sample_buf.copy_interleaved_ref(decoded);
    sample_buf.samples().to_vec()
}

/// Read one ISO BMFF box header at `pos`. Returns `(type, payload_start,
/// box_end)`. Boxes larger than the parent end or truncated are rejected.
fn mp4_box_at<R: Read + Seek>(file: &mut R, pos: u64, end: u64) -> Option<([u8; 4], u64, u64)> {
    if pos.checked_add(8)? > end {
        return None;
    }
    file.seek(SeekFrom::Start(pos)).ok()?;
    let mut header = [0u8; 8];
    file.read_exact(&mut header).ok()?;
    let short_size = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as u64;
    let mut kind = [0u8; 4];
    kind.copy_from_slice(&header[4..8]);
    let (header_len, size) = if short_size == 1 {
        let mut large = [0u8; 8];
        file.read_exact(&mut large).ok()?;
        (16u64, u64::from_be_bytes(large))
    } else if short_size == 0 {
        (8u64, end.checked_sub(pos)?)
    } else {
        (8u64, short_size)
    };
    if size < header_len || pos.checked_add(size)? > end {
        return None;
    }
    Some((kind, pos + header_len, pos + size))
}

fn mp4_payload<R: Read + Seek>(file: &mut R, start: u64, end: u64, max_len: u64) -> Option<Vec<u8>> {
    let len = end.checked_sub(start)?;
    if len == 0 || len > max_len {
        return None;
    }
    file.seek(SeekFrom::Start(start)).ok()?;
    let mut data = vec![0u8; len as usize];
    file.read_exact(&mut data).ok()?;
    Some(data)
}

/// Return the encoder priming delay of an audio `trak` box from its edit
/// list (`edts/elst`), in seconds.
fn mp4_audio_trak_priming<R: Read + Seek>(file: &mut R, start: u64, end: u64) -> Option<f64> {
    let mut pos = start;
    let mut handler: Option<[u8; 4]> = None;
    let mut timescale: u32 = 0;
    let mut media_time: i64 = 0;
    while pos < end {
        let Some((kind, payload, box_end)) = mp4_box_at(file, pos, end) else {
            break;
        };
        if &kind == b"mdia" {
            let mut inner = payload;
            while inner < box_end {
                let Some((child_kind, child_payload, child_end)) =
                    mp4_box_at(file, inner, box_end)
                else {
                    break;
                };
                if &child_kind == b"hdlr" {
                    if let Some(data) = mp4_payload(file, child_payload, child_end, 256) {
                        if data.len() >= 12 {
                            let mut value = [0u8; 4];
                            value.copy_from_slice(&data[8..12]);
                            handler = Some(value);
                        }
                    }
                } else if &child_kind == b"mdhd" {
                    if let Some(data) = mp4_payload(file, child_payload, child_end, 64) {
                        if data.len() >= 20 {
                            let offset = if data[0] == 1 { 20usize } else { 12usize };
                            if data.len() >= offset + 4 {
                                timescale = u32::from_be_bytes([
                                    data[offset],
                                    data[offset + 1],
                                    data[offset + 2],
                                    data[offset + 3],
                                ]);
                            }
                        }
                    }
                }
                inner = child_end;
            }
        } else if &kind == b"edts" {
            let mut inner = payload;
            while inner < box_end {
                let Some((child_kind, child_payload, child_end)) =
                    mp4_box_at(file, inner, box_end)
                else {
                    break;
                };
                if &child_kind == b"elst" {
                    if let Some(data) = mp4_payload(file, child_payload, child_end, 4096) {
                        if data.len() >= 8 {
                            let version = data[0];
                            let count = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
                            let entry_size = if version == 1 { 20usize } else { 12usize };
                            let entries = (count as usize).min((data.len() - 8) / entry_size);
                            for index in 0..entries {
                                let base = 8 + index * entry_size;
                                let value = if version == 1 {
                                    i64::from_be_bytes([
                                        data[base + 8],
                                        data[base + 9],
                                        data[base + 10],
                                        data[base + 11],
                                        data[base + 12],
                                        data[base + 13],
                                        data[base + 14],
                                        data[base + 15],
                                    ])
                                } else {
                                    i32::from_be_bytes([
                                        data[base + 4],
                                        data[base + 5],
                                        data[base + 6],
                                        data[base + 7],
                                    ]) as i64
                                };
                                if value > 0 {
                                    media_time = value;
                                    break;
                                }
                            }
                        }
                    }
                }
                inner = child_end;
            }
        }
        pos = box_end;
    }
    if handler == Some(*b"soun") && timescale > 0 && media_time > 0 {
        let seconds = media_time as f64 / timescale as f64;
        if seconds.is_finite() && seconds > 0.0 && seconds <= 1.0 {
            return Some(seconds);
        }
    }
    None
}

/// Parse the ISO BMFF edit list for the audio track. AAC encoders prepend
/// priming samples (usually 1024 frames) and signal them with `edts/elst`.
/// Symphonia 0.5's MP4 demuxer ignores that edit list, so without this trim
/// the song starts about 21-23 ms late and every seek lands the same amount
/// off. Returns the priming delay in seconds, or 0 when there is none.
fn mp4_extension(extension: Option<&str>) -> bool {
    let lower = extension.map(|ext| ext.to_ascii_lowercase());
    matches!(
        lower.as_deref(),
        Some("m4a" | "mp4" | "m4b" | "mov" | "3gp")
    )
}

fn mp4_priming_secs_reader<R: Read + Seek>(file: &mut R, len: u64) -> f64 {
    let mut pos = 0u64;
    while pos < len {
        let Some((kind, payload, box_end)) = mp4_box_at(file, pos, len) else {
            break;
        };
        if &kind == b"moov" {
            let mut inner = payload;
            while inner < box_end {
                let Some((child_kind, child_payload, child_end)) =
                    mp4_box_at(file, inner, box_end)
                else {
                    break;
                };
                if &child_kind == b"trak" {
                    if let Some(seconds) = mp4_audio_trak_priming(file, child_payload, child_end) {
                        return seconds;
                    }
                }
                inner = child_end;
            }
        }
        pos = box_end;
    }
    0.0
}

fn mp4_priming_secs(path: &Path) -> f64 {
    let lower = path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(|ext| ext.to_ascii_lowercase());
    if !mp4_extension(lower.as_deref()) {
        return 0.0;
    }
    let Ok(mut file) = File::open(path) else {
        return 0.0;
    };
    let Ok(len) = file.metadata().map(|meta| meta.len()) else {
        return 0.0;
    };
    mp4_priming_secs_reader(&mut file, len)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn write_test_wav(path: &Path, seconds: u32) -> std::io::Result<()> {
        let sample_rate = 8_000u32;
        let frames = sample_rate * seconds;
        let channels = 2u16;
        let bytes_per_sample = 2u16;
        let data_len = frames * channels as u32 * bytes_per_sample as u32;
        let mut file = File::create(path)?;
        file.write_all(b"RIFF")?;
        file.write_all(&(36 + data_len).to_le_bytes())?;
        file.write_all(b"WAVEfmt ")?;
        file.write_all(&16u32.to_le_bytes())?;
        file.write_all(&1u16.to_le_bytes())?; // PCM
        file.write_all(&channels.to_le_bytes())?;
        file.write_all(&sample_rate.to_le_bytes())?;
        file.write_all(&(sample_rate * channels as u32 * bytes_per_sample as u32).to_le_bytes())?;
        file.write_all(&(channels * bytes_per_sample).to_le_bytes())?;
        file.write_all(&16u16.to_le_bytes())?; // bits per sample
        file.write_all(b"data")?;
        file.write_all(&data_len.to_le_bytes())?;
        for index in 0..frames {
            let sample = ((index % 100) as i16 - 50) * 200;
            file.write_all(&sample.to_le_bytes())?; // left
            file.write_all(&sample.to_le_bytes())?; // right
        }
        Ok(())
    }

    #[test]
    fn mp4_priming_parser_reads_edit_list_from_any_seekable_reader() {
        let bytes = include_bytes!("../../tests/fixtures/click-tone.m4a");
        let mut reader = std::io::Cursor::new(bytes);
        let seconds = mp4_priming_secs_reader(&mut reader, bytes.len() as u64);
        assert!((seconds - 1024.0 / 44100.0).abs() < 1e-6, "priming {seconds}");
    }

    #[test]
    fn audio_decoder_can_be_prepared_on_the_loader_thread() {
        fn assert_send<T: Send>() {}
        assert_send::<AudioDecoder>();
    }

    #[test]
    fn local_file_seek_moves_to_the_requested_position() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("seek-test.wav");
        write_test_wav(&path, 2).unwrap();
        let mut decoder = AudioDecoder::new(&path).unwrap();
        let actual = decoder.seek_to_secs(1.25).unwrap();
        assert!((actual - 1.25).abs() < 0.1, "seek landed at {actual}");
        let packet = decoder.next_packet_samples().unwrap();
        assert!(packet.is_some(), "decoder produced no samples after seeking");
    }

    #[test]
    fn local_wav_decodes_to_non_silent_samples_with_correct_duration() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("music.wav");
        write_test_wav(&path, 2).unwrap();

        let metadata = AudioDecoder::extract_metadata(&path).unwrap();
        assert_eq!(metadata.duration_secs, Some(2));
        assert_eq!(metadata.title, "music");

        let mut decoder = AudioDecoder::new(&path).unwrap();
        assert_eq!(decoder.sample_rate(), 8_000);
        assert_eq!(decoder.channels(), 2);
        assert_eq!(decoder.duration_secs(), Some(2));

        // Read a batch of samples and confirm they are non-silent (the test WAV
        // alternates between positive and negative values).
        let mut total = 0usize;
        let mut loud = 0usize;
        while let Some(samples) = decoder.next_packet_samples().unwrap() {
            total += samples.len();
            if samples.iter().any(|s| s.abs() > 0.1) {
                loud += 1;
            }
            if total > 8_000 * 4 {
                break;
            }
        }
        assert!(total > 0, "expected decoded samples");
        assert!(loud > 0, "expected non-silent audio, got all-silent samples");
    }

    #[test]
    fn missing_local_file_is_a_clear_error_not_a_hang() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("does-not-exist.wav");
        assert!(AudioDecoder::new(&path).is_err());
        assert!(AudioDecoder::extract_metadata(&path).is_err());
    }

    #[test]
    fn unsupported_or_non_audio_file_is_a_clear_error() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("not-audio.txt");
        std::fs::write(&path, b"this is not audio").unwrap();
        assert!(AudioDecoder::new(&path).is_err());
    }
}

