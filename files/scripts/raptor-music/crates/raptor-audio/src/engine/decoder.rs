use crate::cancel::{CancelToken, CANCELLED_MESSAGE};
use std::fs::File;
use std::path::Path;
use symphonia::core::codecs::{DecoderOptions, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, SeekMode, SeekTo};
use symphonia::core::io::MediaSourceStream;
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

pub struct AudioMetadata {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub duration_secs: Option<u64>,
}

pub struct AudioDecoder {
    format_reader: Box<dyn symphonia::core::formats::FormatReader>,
    decoder: Box<dyn symphonia::core::codecs::Decoder>,
    track_id: u32,
    sample_rate: u32,
    channels: usize,
    duration_secs: Option<u64>,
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
            .format(&hint, mss, &FormatOptions::default(), &MetadataOptions::default())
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
        let file = File::open(path).map_err(|e| format!("Failed to open file: {}", e))?;
        let mss = MediaSourceStream::new(Box::new(file), Default::default());
        let extension = path.extension().and_then(|e| e.to_str());
        Self::from_stream(mss, extension)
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
        let source = crate::source::http_stream::HttpMediaSource::new(
            url,
            MAX_PROGRESSIVE_BYTES,
            allowed_hosts,
            cancel.clone(),
        )?;
        let mss = MediaSourceStream::new(Box::new(source), Default::default());
        let extension = extension
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric())
            .then_some(extension);
        Self::from_stream(mss, extension)
    }

    fn from_stream(mss: MediaSourceStream, extension: Option<&str>) -> Result<Self, String> {
        let mut hint = Hint::new();
        if let Some(ext) = extension {
            hint.with_extension(ext);
        }

        let probed = symphonia::default::get_probe()
            .format(&hint, mss, &FormatOptions::default(), &MetadataOptions::default())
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

        Ok(Self {
            format_reader,
            decoder,
            track_id,
            sample_rate,
            channels,
            duration_secs,
        })
    }

    /// Seek the demuxer to the nearest packet before `seconds`. Used for a
    /// progressive stream, where decoding the beginning of a stream through a deep podcast
    /// offset would otherwise re-download most of the episode. Returns the
    /// actual position so the caller can skip the small residual accurately.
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
        let whole = seconds.floor() as u64;
        let seeked = self
            .format_reader
            .seek(
                SeekMode::Accurate,
                SeekTo::Time {
                    time: Time::new(whole, seconds - whole as f64),
                    track_id: Some(self.track_id),
                },
            )
            .map_err(|error| format!("Could not seek this audio stream: {error}"))?;
        self.decoder.reset();
        let actual = time_base.calc_time(seeked.actual_ts);
        Ok(actual.seconds as f64 + actual.frac)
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
        loop {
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
                Ok(decoded) => {
                    // Copy the decoded frame into an owned interleaved buffer so
                    // the borrow of `self.decoder` ends here. Returning
                    // `AudioBufferRef<'_>` directly makes the borrow escape the
                    // loop, which the borrow checker rejects.
                    let spec = *decoded.spec();
                    let capacity = decoded.capacity() as u64;
                    let mut sample_buf =
                        symphonia::core::audio::SampleBuffer::<f32>::new(capacity, spec);
                    sample_buf.copy_interleaved_ref(decoded);
                    return Ok(Some(sample_buf.samples().to_vec()));
                }
                Err(SymphoniaError::DecodeError(_)) => continue,
                Err(SymphoniaError::IoError(err)) => {
                    if err.kind() == std::io::ErrorKind::UnexpectedEof {
                        return Ok(None);
                    }
                    return Err(format!("I/O Error during packet decode: {}", err));
                }
                Err(e) => return Err(format!("Audio decode error: {}", e)),
            }
        }
    }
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

