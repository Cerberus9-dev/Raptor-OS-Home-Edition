/// Convert interleaved audio frames between common speaker layouts.
///
/// Channel order follows the conventional Symphonia/CPAL layouts:
/// mono; stereo; 3.0 (L, R, C); quad (L, R, BL, BR);
/// 5.1 (L, R, C, LFE, BL, BR); and 7.1
/// (L, R, C, LFE, BL, BR, SL, SR).
pub fn convert_channels(
    input: &[f32],
    in_channels: usize,
    out_channels: usize,
    output: &mut Vec<f32>,
) -> Result<(), String> {
    if in_channels == 0 || out_channels == 0 {
        return Err("Channel counts cannot be zero".into());
    }
    if input.len() % in_channels != 0 {
        return Err(format!(
            "Input length {} does not match the channel count {}",
            input.len(), in_channels
        ));
    }
    if in_channels == out_channels {
        output.extend_from_slice(input);
        return Ok(());
    }

    match (in_channels, out_channels) {
        (1, 2) => {
            for frame in input.chunks_exact(1) {
                output.extend_from_slice(&[frame[0], frame[0]]);
            }
        }
        (2, 1) => {
            for frame in input.chunks_exact(2) {
                output.push((frame[0] + frame[1]) * 0.5);
            }
        }
        (1, 4) => {
            for frame in input.chunks_exact(1) {
                output.extend_from_slice(&[frame[0], frame[0], frame[0], frame[0]]);
            }
        }
        (1, 6) => {
            for frame in input.chunks_exact(1) {
                let sample = frame[0];
                output.extend_from_slice(&[sample, sample, sample, 0.0, 0.0, 0.0]);
            }
        }
        (2, 4) => {
            for frame in input.chunks_exact(2) {
                output.extend_from_slice(&[frame[0], frame[1], frame[0], frame[1]]);
            }
        }
        (2, 6) => {
            for frame in input.chunks_exact(2) {
                let center = (frame[0] + frame[1]) * 0.5;
                output.extend_from_slice(&[frame[0], frame[1], center, 0.0, frame[0], frame[1]]);
            }
        }
        (1, 8) => {
            for frame in input.chunks_exact(1) {
                let sample = frame[0];
                output.extend_from_slice(&[sample, sample, sample, 0.0, sample, sample, sample, sample]);
            }
        }
        // 7.1 devices (HDMI receivers, some USB audio interfaces) expose eight
        // channels as the default output. Stereo music must still play there
        // instead of failing with an unsupported-layout error.
        (2, 8) => {
            for frame in input.chunks_exact(2) {
                let center = (frame[0] + frame[1]) * 0.5;
                output.extend_from_slice(&[
                    frame[0], frame[1], center, 0.0, frame[0], frame[1], frame[0], frame[1],
                ]);
            }
        }
        (3, 2) => {
            const NORM: f32 = 1.70710678;
            for frame in input.chunks_exact(3) {
                output.push((frame[0] + frame[2] * 0.70710678) / NORM);
                output.push((frame[1] + frame[2] * 0.70710678) / NORM);
            }
        }
        (4, 2) => {
            const NORM: f32 = 1.70710678;
            for frame in input.chunks_exact(4) {
                output.push((frame[0] + frame[2] * 0.70710678) / NORM);
                output.push((frame[1] + frame[3] * 0.70710678) / NORM);
            }
        }
        (6, 2) => {
            const NORM: f32 = 2.41421356;
            for frame in input.chunks_exact(6) {
                let left = frame[0] + frame[2] * 0.70710678 + frame[4] * 0.70710678;
                let right = frame[1] + frame[2] * 0.70710678 + frame[5] * 0.70710678;
                output.push(left / NORM);
                output.push(right / NORM);
            }
        }
        (8, 2) => {
            const NORM: f32 = 3.12132034;
            for frame in input.chunks_exact(8) {
                let left = frame[0]
                    + frame[2] * 0.70710678
                    + frame[4] * 0.70710678
                    + frame[6] * 0.70710678;
                let right = frame[1]
                    + frame[2] * 0.70710678
                    + frame[5] * 0.70710678
                    + frame[7] * 0.70710678;
                output.push(left / NORM);
                output.push(right / NORM);
            }
        }
        _ => {
            // Any remaining layout (for example stereo to 3, 5 or 7 channels,
            // or a surround file on a stereo device) is mapped generically so
            // an unusual output device never stops playback. Extra device
            // channels stay silent.
            for frame in input.chunks_exact(in_channels) {
                if out_channels == 1 {
                    let sum: f32 = frame.iter().copied().sum();
                    output.push(sum / in_channels as f32);
                    continue;
                }
                let left = frame[0];
                let right = if in_channels >= 2 { frame[1] } else { frame[0] };
                for channel in 0..out_channels {
                    let sample = match channel {
                        0 => left,
                        1 => right,
                        _ => 0.0,
                    };
                    output.push(sample);
                }
            }
        }
    }

    Ok(())
}
