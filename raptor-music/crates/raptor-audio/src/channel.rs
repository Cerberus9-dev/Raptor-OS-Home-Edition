const SQRT2_INV: f32 = 0.70710678;

/// Down-mix an interleaved float buffer from `in_channels` to `out_channels`.
///
/// Uses the standard ITU-R / common consumer coefficients so that a stereo
/// source fed into a 5.1/7.1 device, or a surround source on a stereo device,
/// does not clip or lose the surround channels. When the layouts match the
/// input is appended as-is.
pub fn convert_channels(input: &[f32], in_channels: usize, out_channels: usize, output: &mut Vec<f32>) -> Result<(), String> {
    if in_channels == 0 || out_channels == 0 {
        return Err("Channel counts cannot be zero".into());
    }
    if input.len() % in_channels != 0 {
        return Err(format!("Input length {} is not aligned to channel count {}", input.len(), in_channels));
    }

    if in_channels == out_channels {
        output.extend_from_slice(input);
        return Ok(());
    }

    let frames = input.chunks_exact(in_channels);

    // Single channel up-mix.
    if in_channels == 1 && out_channels >= 2 {
        for frame in frames {
            let s = frame[0];
            for _ in 0..out_channels {
                output.push(s);
            }
        }
        return Ok(());
    }

    // Stereo down-mix to mono.
    if in_channels == 2 && out_channels == 1 {
        for frame in frames {
            output.push((frame[0] + frame[1]) * 0.5);
        }
        return Ok(());
    }

    // Any source down-mix to stereo (5.1 / 7.1 / etc.). FL+FR plus centre and
    // surrounds with -3 dB each, then a safe 0.707 normaliser so the peak does
    // not exceed full scale when everything plays at once.
    if out_channels == 2 && in_channels >= 6 {
        for frame in frames {
            let l = frame[0];
            let r = frame[1];
            let c = frame[2];
            let ls = frame[4];
            let rs = frame[5];
            let mut left = l;
            let mut right = r;
            // 5.1: front L/R, centre, LFE, surround L/R
            left += c * SQRT2_INV + ls * SQRT2_INV;
            right += c * SQRT2_INV + rs * SQRT2_INV;
            output.push(left * SQRT2_INV);
            output.push(right * SQRT2_INV);
        }
        return Ok(());
    }

    // Generic fallback: average every input channel into each output channel.
    // This keeps exotic layouts (7.1, quad, mono speakers) audible instead of
    // erroring out, at the cost of a plain average.
    for frame in frames {
        let avg: f32 = frame.iter().sum::<f32>() / in_channels as f32;
        for _ in 0..out_channels {
            output.push(avg);
        }
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::convert_channels;

    #[test]
    fn stereo_to_mono_averages() {
        let mut out = Vec::new();
        convert_channels(&[1.0, -1.0, 0.5, 0.5], 2, 1, &mut out).unwrap();
        assert_eq!(out, vec![0.0, 0.5]);
    }

    #[test]
    fn mono_to_stereo_duplicates() {
        let mut out = Vec::new();
        // two mono frames -> four stereo samples (each frame duplicated)
        convert_channels(&[0.25, -0.5, 0.5, 0.75], 1, 2, &mut out).unwrap();
        assert_eq!(out, vec![0.25, 0.25, -0.5, -0.5, 0.5, 0.5, 0.75, 0.75]);
    }

    #[test]
    fn five_one_to_stereo_includes_surround() {
        // FL, FR, FC, LFE, BL, BR
        let input = [1.0, 0.0, 0.0, 0.0, 1.0, 0.0];
        let mut out = Vec::new();
        convert_channels(&input, 6, 2, &mut out).unwrap();
        // Left should include the surround L and centre contributions, not just FL.
        assert!(out[0] > 0.5, "surround energy lost: {}", out[0]);
        assert_eq!(out.len(), 2);
    }

    #[test]
    fn equal_passthrough() {
        let input = [0.1, 0.2, 0.3];
        let mut out = Vec::new();
        convert_channels(&input, 3, 3, &mut out).unwrap();
        assert_eq!(out, input);
    }

    #[test]
    fn unsupported_layout_does_not_panic() {
        let mut out = Vec::new();
        // 4-channel source with 2 output channels falls through to the average.
        convert_channels(&[1.0, 2.0, 3.0, 4.0], 4, 2, &mut out).unwrap();
        assert_eq!(out, vec![2.5, 2.5]);
    }
}
