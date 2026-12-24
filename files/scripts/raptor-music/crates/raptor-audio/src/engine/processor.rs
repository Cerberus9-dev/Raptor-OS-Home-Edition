//! Decoded-audio processing: skipping to the seek target, sample-rate
//! conversion, channel layout conversion, tone controls, and output gain.
//!
//! Everything here runs on the decoder worker thread. The finished chunks are
//! already at the output device's sample rate and channel count, so the
//! playback controller only moves bytes into the bounded output ring.

use crate::engine::channel::convert_channels;
use crate::engine::resample::LinearResampler;
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::Arc;

const MAX_TONE_DB: f32 = 12.0;

/// Gain and tone controls shared with the decoder worker through atomics.
/// Changing a control never restarts the track.
#[derive(Clone)]
pub struct AudioSettings {
    pub volume: Arc<AtomicU32>,
    pub balance: Arc<AtomicU32>,
    pub tone_bass: Arc<AtomicU32>,
    pub tone_mid: Arc<AtomicU32>,
    pub tone_treble: Arc<AtomicU32>,
}

impl Default for AudioSettings {
    fn default() -> Self {
        Self {
            volume: Arc::new(AtomicU32::new(1.0f32.to_bits())),
            balance: Arc::new(AtomicU32::new(0.0f32.to_bits())),
            tone_bass: Arc::new(AtomicU32::new(0.0f32.to_bits())),
            tone_mid: Arc::new(AtomicU32::new(0.0f32.to_bits())),
            tone_treble: Arc::new(AtomicU32::new(0.0f32.to_bits())),
        }
    }
}

impl AudioSettings {
    pub fn set_volume(&self, volume: f32) {
        if volume.is_finite() {
            self.volume
                .store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
        }
    }

    pub fn set_balance(&self, balance: f32) {
        if balance.is_finite() {
            self.balance
                .store(balance.clamp(-1.0, 1.0).to_bits(), Ordering::Relaxed);
        }
    }

    pub fn set_tone_band(&self, band: &str, gain_db: f32) {
        if !gain_db.is_finite() {
            return;
        }
        let gain_db = gain_db.clamp(-MAX_TONE_DB, MAX_TONE_DB);
        let target = match band {
            "bass" => &self.tone_bass,
            "mid" => &self.tone_mid,
            "treble" => &self.tone_treble,
            _ => return,
        };
        target.store(gain_db.to_bits(), Ordering::Relaxed);
    }

    fn volume_now(&self) -> f32 {
        f32::from_bits(self.volume.load(Ordering::Relaxed))
    }

    fn balance_now(&self) -> f32 {
        f32::from_bits(self.balance.load(Ordering::Relaxed))
    }

    fn tone_now(&self) -> [f32; 3] {
        [
            f32::from_bits(self.tone_bass.load(Ordering::Relaxed)),
            f32::from_bits(self.tone_mid.load(Ordering::Relaxed)),
            f32::from_bits(self.tone_treble.load(Ordering::Relaxed)),
        ]
    }
}

/// One RBJ biquad. Coefficients are normalised by a0 when they are set, so
/// the sample loop only needs two denominator coefficients.
#[derive(Clone, Copy, Default)]
struct Biquad {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32,
    z2: f32,
}

impl Biquad {
    fn set(&mut self, b0: f32, b1: f32, b2: f32, a0: f32, a1: f32, a2: f32) {
        if a0.abs() <= f32::EPSILON {
            *self = Self::bypass();
            return;
        }
        self.b0 = b0 / a0;
        self.b1 = b1 / a0;
        self.b2 = b2 / a0;
        self.a1 = a1 / a0;
        self.a2 = a2 / a0;
    }

    fn bypass() -> Self {
        Self {
            b0: 1.0,
            ..Self::default()
        }
    }

    fn process(&mut self, sample: f32) -> f32 {
        let output = self.b0 * sample + self.z1;
        self.z1 = self.b1 * sample - self.a1 * output + self.z2;
        self.z2 = self.b2 * sample - self.a2 * output;
        output
    }
}

fn low_shelf_coefficients(
    sample_rate: f32,
    frequency: f32,
    gain_db: f32,
) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / 2.0 * std::f32::consts::SQRT_2;
    let two_sqrt_a_alpha = 2.0 * a.sqrt() * alpha;
    (
        a * ((a + 1.0) - (a - 1.0) * cos + two_sqrt_a_alpha),
        2.0 * a * ((a - 1.0) - (a + 1.0) * cos),
        a * ((a + 1.0) - (a - 1.0) * cos - two_sqrt_a_alpha),
        (a + 1.0) + (a - 1.0) * cos + two_sqrt_a_alpha,
        -2.0 * ((a - 1.0) + (a + 1.0) * cos),
        (a + 1.0) + (a - 1.0) * cos - two_sqrt_a_alpha,
    )
}

fn peaking_coefficients(
    sample_rate: f32,
    frequency: f32,
    gain_db: f32,
    q: f32,
) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / (2.0 * q.max(0.1));
    (
        1.0 + alpha * a,
        -2.0 * cos,
        1.0 - alpha * a,
        1.0 + alpha / a,
        -2.0 * cos,
        1.0 - alpha / a,
    )
}

fn high_shelf_coefficients(
    sample_rate: f32,
    frequency: f32,
    gain_db: f32,
) -> (f32, f32, f32, f32, f32, f32) {
    let a = 10.0_f32.powf(gain_db / 40.0);
    let w0 = std::f32::consts::TAU * frequency / sample_rate;
    let cos = w0.cos();
    let sin = w0.sin();
    let alpha = sin / 2.0 * std::f32::consts::SQRT_2;
    let two_sqrt_a_alpha = 2.0 * a.sqrt() * alpha;
    (
        a * ((a + 1.0) + (a - 1.0) * cos + two_sqrt_a_alpha),
        -2.0 * a * ((a - 1.0) + (a + 1.0) * cos),
        a * ((a + 1.0) + (a - 1.0) * cos - two_sqrt_a_alpha),
        (a + 1.0) - (a - 1.0) * cos + two_sqrt_a_alpha,
        2.0 * ((a - 1.0) - (a + 1.0) * cos),
        (a + 1.0) - (a - 1.0) * cos - two_sqrt_a_alpha,
    )
}

/// Three tone bands that run before the output gain. The filter state stays
/// in the audio worker, so changing a slider does not restart the track.
struct ToneProcessor {
    sample_rate: f32,
    channels: usize,
    low_hz: f32,
    mid_hz: f32,
    high_hz: f32,
    bands: Vec<Biquad>,
    gains: [f32; 3],
    bypassed: bool,
}

impl ToneProcessor {
    fn new(sample_rate: u32, channels: usize) -> Self {
        let channels = channels.max(1);
        let sample_rate = sample_rate.max(8_000) as f32;
        // Keep the controls where the labels say they are. The Nyquist guard
        // only matters for unusually low output sample rates.
        let ceiling = sample_rate * 0.45;
        Self {
            sample_rate,
            channels,
            low_hz: 200.0_f32.min(ceiling),
            mid_hz: 1_000.0_f32.min(ceiling),
            high_hz: 6_000.0_f32.min(ceiling),
            bands: vec![Biquad::bypass(); channels * 3],
            gains: [0.0; 3],
            bypassed: true,
        }
    }

    fn set_band(&mut self, band: usize, gain_db: f32) {
        let gain_db = if gain_db.is_finite() {
            gain_db.clamp(-MAX_TONE_DB, MAX_TONE_DB)
        } else {
            0.0
        };
        let coefficients = match band {
            0 => low_shelf_coefficients(self.sample_rate, self.low_hz, gain_db),
            1 => peaking_coefficients(self.sample_rate, self.mid_hz, gain_db, 0.8),
            _ => high_shelf_coefficients(self.sample_rate, self.high_hz, gain_db),
        };
        for channel in 0..self.channels {
            self.bands[channel * 3 + band].set(
                coefficients.0,
                coefficients.1,
                coefficients.2,
                coefficients.3,
                coefficients.4,
                coefficients.5,
            );
        }
    }

    fn process(&mut self, samples: &mut [f32], gains: [f32; 3]) {
        let gains = gains.map(|gain| {
            if gain.is_finite() {
                gain.clamp(-MAX_TONE_DB, MAX_TONE_DB)
            } else {
                0.0
            }
        });
        let all_zero = gains.iter().all(|gain| gain.abs() <= f32::EPSILON);
        if all_zero {
            if !self.bypassed {
                for band in &mut self.bands {
                    band.z1 = 0.0;
                    band.z2 = 0.0;
                }
            }
            self.gains = gains;
            self.bypassed = true;
            return;
        }
        if self.bypassed || gains != self.gains {
            for band in 0..3 {
                if gains[band] != self.gains[band] || self.bypassed {
                    self.set_band(band, gains[band]);
                }
            }
            self.gains = gains;
            self.bypassed = false;
        }
        for frame in samples.chunks_exact_mut(self.channels) {
            for (channel, sample) in frame.iter_mut().enumerate() {
                let mut value = *sample;
                for band in 0..3 {
                    value = self.bands[channel * 3 + band].process(value);
                }
                *sample = value;
            }
        }
    }
}

/// Apply gain and stereo balance to interleaved samples. A negative balance
/// attenuates the right channel, a positive one attenuates the left, and the
/// centre keeps both untouched. Samples are clipped because a boost above
/// unity must never wrap around in the output device.
fn apply_output_gain(samples: &mut [f32], channels: usize, gain: f32, balance: f32) {
    let gain = if gain.is_finite() {
        gain.clamp(0.0, 1.5)
    } else {
        1.0
    };
    let balance = if balance.is_finite() {
        balance.clamp(-1.0, 1.0)
    } else {
        0.0
    };
    let channels = channels.max(1);
    for (index, sample) in samples.iter_mut().enumerate() {
        let channel = index % channels;
        let mut scale = gain;
        if channels >= 2 {
            if channel == 0 && balance > 0.0 {
                scale *= 1.0 - balance;
            } else if channel == 1 && balance < 0.0 {
                scale *= 1.0 + balance;
            }
        }
        *sample = (*sample * scale).clamp(-1.0, 1.0);
    }
}

/// Converts one decoder's packets into ready-to-play output chunks.
pub struct OutputProcessor {
    resampler: LinearResampler,
    tone: ToneProcessor,
    decoder_channels: usize,
    output_channels: usize,
    frames_to_skip: u64,
    settings: AudioSettings,
}

impl OutputProcessor {
    pub fn new(
        decoder_rate: u32,
        decoder_channels: usize,
        output_rate: u32,
        output_channels: usize,
        frames_to_skip: u64,
        settings: AudioSettings,
    ) -> Result<Self, String> {
        if decoder_channels == 0 || output_channels == 0 {
            return Err("The audio has an invalid channel layout".into());
        }
        let resampler = LinearResampler::new(decoder_channels, decoder_rate, output_rate)?;
        Ok(Self {
            resampler,
            tone: ToneProcessor::new(output_rate, output_channels),
            decoder_channels,
            output_channels,
            frames_to_skip,
            settings,
        })
    }

    /// Process one decoded packet. Returns an empty chunk while skipping the
    /// prefix before a seek target.
    pub fn process(&mut self, samples: &[f32]) -> Result<Vec<f32>, String> {
        if self.decoder_channels == 0 || samples.len() % self.decoder_channels != 0 {
            return Err("The decoder returned malformed audio samples".into());
        }
        let mut input = samples;
        if self.frames_to_skip > 0 {
            let available_frames = (samples.len() / self.decoder_channels) as u64;
            let skip = self.frames_to_skip.min(available_frames) as usize;
            self.frames_to_skip -= skip as u64;
            if skip == available_frames as usize {
                return Ok(Vec::new());
            }
            input = &samples[skip * self.decoder_channels..];
        }
        self.finish(input)
    }

    /// Flush the resampler's last frame at end of stream.
    pub fn flush(&mut self) -> Result<Vec<f32>, String> {
        let mut resampled = Vec::new();
        self.resampler.flush(&mut resampled);
        if resampled.is_empty() {
            return Ok(Vec::new());
        }
        self.finish_resampled(&resampled)
    }

    fn finish(&mut self, input: &[f32]) -> Result<Vec<f32>, String> {
        let mut resampled = Vec::new();
        self.resampler.process(input, &mut resampled)?;
        self.finish_resampled(&resampled)
    }

    fn finish_resampled(&mut self, resampled: &[f32]) -> Result<Vec<f32>, String> {
        let mut mapped = Vec::new();
        convert_channels(
            resampled,
            self.decoder_channels,
            self.output_channels,
            &mut mapped,
        )?;
        self.tone.process(&mut mapped, self.settings.tone_now());
        apply_output_gain(
            &mut mapped,
            self.output_channels,
            self.settings.volume_now(),
            self.settings.balance_now(),
        );
        let frame_size = self.output_channels;
        let aligned_len = (mapped.len() / frame_size) * frame_size;
        mapped.truncate(aligned_len);
        Ok(mapped)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn balance_attenuates_one_channel_without_changing_the_other() {
        let mut left_only = [1.0, 1.0, -1.0, -1.0];
        apply_output_gain(&mut left_only, 2, 1.0, -1.0);
        assert_eq!(left_only, [1.0, 0.0, -1.0, 0.0]);

        let mut right_only = [1.0, 1.0, -1.0, -1.0];
        apply_output_gain(&mut right_only, 2, 1.0, 1.0);
        assert_eq!(right_only, [0.0, 1.0, 0.0, -1.0]);
    }

    #[test]
    fn output_gain_clips_boost_and_ignores_non_finite_values() {
        let mut boosted = [0.9, -0.9, f32::NAN];
        apply_output_gain(&mut boosted, 1, 1.5, 0.0);
        assert_eq!(boosted[0], 1.0);
        assert_eq!(boosted[1], -1.0);
        assert!(boosted[2].is_nan());

        let mut muted = [0.5, -0.5];
        apply_output_gain(&mut muted, 2, f32::NAN, f32::NAN);
        assert_eq!(muted, [0.5, -0.5]);

        // The tone filters can push a normalised sample past full scale even
        // when the volume is at unity, so the output stage must always clamp.
        let mut tone_boosted = [2.0, -2.0, 0.25];
        apply_output_gain(&mut tone_boosted, 1, 1.0, 0.0);
        assert_eq!(tone_boosted, [1.0, -1.0, 0.25]);
    }

    #[test]
    fn tone_bypass_returns_the_input_unchanged() {
        let mut samples = vec![0.25, -0.25, 0.5, -0.5, 0.0, 0.1];
        let original = samples.clone();
        let mut tone = ToneProcessor::new(48_000, 2);
        tone.process(&mut samples, [0.0, 0.0, 0.0]);
        assert_eq!(samples, original);

        let mut non_finite = vec![0.25, -0.25];
        tone.process(&mut non_finite, [f32::NAN, 0.0, 0.0]);
        assert_eq!(non_finite, [0.25, -0.25]);
    }

    #[test]
    fn bass_boost_lifts_a_low_sine() {
        let sample_rate = 48_000.0_f32;
        let low = (0..12_000)
            .flat_map(|index| {
                let value =
                    (std::f32::consts::TAU * 80.0 * index as f32 / sample_rate).sin() * 0.1;
                [value, value]
            })
            .collect::<Vec<_>>();
        let mut boosted = low.clone();
        ToneProcessor::new(48_000, 2).process(&mut boosted, [12.0, 0.0, 0.0]);

        let rms = |samples: &[f32]| {
            let start = 2_000;
            let energy = samples[start..]
                .iter()
                .map(|sample| sample * sample)
                .sum::<f32>();
            (energy / (samples.len() - start) as f32).sqrt()
        };
        assert!(
            rms(&boosted) > rms(&low) * 1.5,
            "80 Hz should get a clear bass lift"
        );
    }

    #[test]
    fn tone_centres_stay_fixed_and_respect_nyquist() {
        let tone = ToneProcessor::new(48_000, 2);
        assert_eq!(
            [tone.low_hz, tone.mid_hz, tone.high_hz],
            [200.0, 1_000.0, 6_000.0]
        );
        let low_rate = ToneProcessor::new(8_000, 2);
        assert_eq!(
            [low_rate.low_hz, low_rate.mid_hz, low_rate.high_hz],
            [200.0, 1_000.0, 3_600.0]
        );
    }

    #[test]
    fn each_tone_band_lifts_its_stated_centre() {
        let sample_rate = 48_000.0_f32;
        for (band, frequency) in [(0, 200.0_f32), (1, 1_000.0_f32), (2, 6_000.0_f32)] {
            let source = (0..12_000)
                .flat_map(|index| {
                    let value =
                        (std::f32::consts::TAU * frequency * index as f32 / sample_rate).sin()
                            * 0.1;
                    [value, value]
                })
                .collect::<Vec<_>>();
            let mut processed = source.clone();
            let mut gains = [0.0; 3];
            gains[band] = 12.0;
            ToneProcessor::new(48_000, 2).process(&mut processed, gains);

            let rms = |samples: &[f32]| {
                let start = 2_000;
                let energy = samples[start..]
                    .iter()
                    .map(|sample| sample * sample)
                    .sum::<f32>();
                (energy / (samples.len() - start) as f32).sqrt()
            };
            assert!(
                rms(&processed) > rms(&source) * 1.5,
                "band {band} should lift {frequency} Hz"
            );
        }
    }

    #[test]
    fn volume_is_applied_to_processed_samples() {
        let settings = AudioSettings::default();
        settings.set_volume(0.5);
        let mut processor =
            OutputProcessor::new(8_000, 1, 8_000, 1, 0, settings.clone()).unwrap();
        let output = processor.process(&[0.8, -0.8, 0.4, -0.4]).unwrap();
        let expected = [0.4f32, -0.4, 0.2, -0.2];
        assert_eq!(output.len(), expected.len());
        for (actual, expected) in output.iter().zip(expected) {
            assert!((actual - expected).abs() < 1e-6, "{actual} != {expected}");
        }
        settings.set_volume(1.0);
        let output = processor.process(&[0.8, -0.8]).unwrap();
        let full_volume = [0.8f32, -0.8];
        assert_eq!(output.len(), full_volume.len());
        for (actual, expected) in output.iter().zip(full_volume) {
            assert!((actual - expected).abs() < 1e-6, "{actual} != {expected}");
        }
    }

    #[test]
    fn a_seek_target_skips_complete_frames_before_processing() {
        let settings = AudioSettings::default();
        let mut processor = OutputProcessor::new(8_000, 1, 8_000, 1, 2, settings).unwrap();
        assert_eq!(processor.process(&[0.9, 0.8]).unwrap(), Vec::<f32>::new());
        let output = processor.process(&[0.7, 0.6, 0.5]).unwrap();
        // The two skipped frames never reach the resampler; the remaining
        // frames come out in order (values stay inside the output range).
        assert_eq!(output, vec![0.7, 0.6, 0.5]);
    }
}
