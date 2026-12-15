/// Simple second-order peaking EQ (RBJ cookbook) applied per sample.
pub struct PeakingEq {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    x1: f32,
    x2: f32,
    y1: f32,
    y2: f32,
}

impl PeakingEq {
    pub fn new(sample_rate: u32, frequency: f32, gain_db: f32, q: f32) -> Self {
        // RBJ Audio EQ Cookbook -- peaking EQ. A = 10^(gain/40); the numerator
        // uses A while the denominator uses 1/A, which is what gives the
        // +/- gain instead of a unity response.
        let a = 10f32.powf(gain_db / 40.0);
        let w0 = 2.0 * std::f32::consts::PI * frequency / sample_rate as f32;
        let cos_w = w0.cos();
        let sin_w = w0.sin();
        let alpha = sin_w / (2.0 * q);
        let a_alpha = a * alpha;

        let b0 = 1.0 + a_alpha;
        let b1 = -2.0 * cos_w;
        let b2 = 1.0 - a_alpha;
        let a0 = 1.0 + alpha / a;
        let a1 = -2.0 * cos_w;
        let a2 = 1.0 - alpha / a;

        Self {
            b0: b0 / a0,
            b1: b1 / a0,
            b2: b2 / a0,
            a1: a1 / a0,
            a2: a2 / a0,
            x1: 0.0,
            x2: 0.0,
            y1: 0.0,
            y2: 0.0,
        }
    }

    pub fn process(&mut self, sample: f32) -> f32 {
        let y = self.b0 * sample + self.b1 * self.x1 + self.b2 * self.x2
            - self.a1 * self.y1
            - self.a2 * self.y2;
        self.x2 = self.x1;
        self.x1 = sample;
        self.y2 = self.y1;
        self.y1 = y;
        y
    }
}

/// A multi-band parametric EQ (low shelf, 3 peaking bands, high shelf).
pub struct Equalizer {
    bands: Vec<PeakingEq>,
}

impl Equalizer {
    /// Bands at 100 Hz, 400 Hz, 2 kHz, 8 kHz, 12 kHz with the given gains in dB.
    pub fn new(sample_rate: u32, gains_db: [f32; 5]) -> Self {
        let bands = vec![
            PeakingEq::new(sample_rate, 100.0, gains_db[0], 0.7),
            PeakingEq::new(sample_rate, 400.0, gains_db[1], 1.0),
            PeakingEq::new(sample_rate, 2000.0, gains_db[2], 1.0),
            PeakingEq::new(sample_rate, 8000.0, gains_db[3], 0.7),
            PeakingEq::new(sample_rate, 12000.0, gains_db[4], 0.7),
        ];
        Self { bands }
    }

    pub fn process(&mut self, sample: f32) -> f32 {
        let mut out = sample;
        for band in &mut self.bands {
            out = band.process(out);
        }
        out
    }
}

/// Loudness normalisation: measures RMS over a buffered chunk and scales so
/// that the peak stays below a ceiling while loudness matches a target.
pub struct Normalizer {
    target_rms: f32,
    ceiling: f32,
    current_gain: f32,
}

impl Normalizer {
    pub fn new(target_rms_db: f32, ceiling_db: f32) -> Self {
        Self {
            target_rms: 10f32.powf(target_rms_db / 20.0),
            ceiling: 10f32.powf(ceiling_db / 20.0),
            current_gain: 1.0,
        }
    }

    /// Compute a gain for a chunk of samples (one channel) and update state.
    pub fn measure(&mut self, samples: &[f32]) -> f32 {
        if samples.is_empty() {
            return self.current_gain;
        }
        let mean_square = samples.iter().map(|s| s * s).sum::<f32>() / samples.len() as f32;
        let rms = mean_square.sqrt();
        let peak = samples.iter().map(|s| s.abs()).fold(0f32, f32::max);
        let target_gain = if rms > 1e-6 {
            (self.target_rms / rms).ln()
        } else {
            0.0
        };
        // Clamp so we never push peaks past the ceiling.
        let peak_gain = if peak > 1e-6 {
            (self.ceiling / peak).ln()
        } else {
            0.0
        };
        let gain = target_gain.min(peak_gain);
        self.current_gain = gain.exp();
        self.current_gain
    }

    pub fn apply(&self, samples: &mut [f32]) {
        if self.current_gain == 1.0 {
            return;
        }
        for s in samples.iter_mut() {
            *s *= self.current_gain;
        }
    }
}
#[cfg(test)]
mod tests {
    use super::{Equalizer, Normalizer};

    #[test]
    fn normalizer_clamps_to_ceiling() {
        let mut norm = Normalizer::new(-18.0, -1.0);
        let mut samples = vec![0.9f32; 512];
        let gain = norm.measure(&samples);
        samples.iter_mut().for_each(|s| *s *= gain);
        let peak = samples.iter().map(|s| s.abs()).fold(0f32, f32::max);
        assert!(peak <= 10f32.powf(-1.0 / 20.0) + 0.01, "peak {} exceeded ceiling", peak);
    }

    #[test]
    fn normalizer_raises_quiet_audio() {
        let mut norm = Normalizer::new(-18.0, -1.0);
        let samples = vec![0.01f32; 1024];
        let gain = norm.measure(&samples);
        assert!(gain > 1.5, "quiet audio should be boosted, gain {}", gain);
    }
}


#[cfg(test)]
mod freq_tests {
    use super::Equalizer;

    fn gain_db(gains: [f32; 5], freq: f32) -> f32 {
        let sr = 48000f32;
        let mut eq = Equalizer::new(48000, gains);
        let n = (sr as usize / 20) * 4;
        let mut sum = 0f32;
        let mut c = 0usize;
        for i in 0..n {
            let s = (2.0 * std::f32::consts::PI * freq * i as f32 / sr).sin() * 0.1;
            if i >= n / 2 {
                let y = eq.process(s);
                sum += y * y;
                c += 1;
            }
        }
        let rms_in = 0.1_f32 / 2.0_f32.sqrt();
        let rms_out = (sum / (c as f32)).sqrt();
        20.0 * (rms_out / rms_in).log10()
    }

    #[test]
    fn flat_eq_is_silent() {
        for f in [60.0, 100.0, 400.0, 1000.0, 4000.0, 10000.0] {
            let g = gain_db([0.0; 5], f);
            assert!(g.abs() < 0.5, "flat EQ should be 0dB at {}Hz, got {:.2}", f, g);
        }
    }

    #[test]
    fn boost_bands_hit_their_center() {
        let mut g = [0.0; 5];
        g[2] = 12.0;
        let measured = gain_db(g, 2000.0);
        assert!((measured - 12.0).abs() < 1.5, "2kHz band +12dB measured {:.2}", measured);
    }

    #[test]
    fn cut_bands_reduce_level() {
        let mut g = [0.0; 5];
        g[4] = -12.0;
        let measured = gain_db(g, 12000.0);
        assert!((measured + 12.0).abs() < 1.5, "12kHz band -12dB measured {:.2}", measured);
    }
}
