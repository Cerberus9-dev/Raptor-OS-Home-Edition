//! Audio output boundary.
//!
//! The playback engine talks to an [`OutputFactory`] and an [`AudioOutput`].
//! The production factory opens the default CPAL output device and owns the
//! real-time callback; tests and the verification probe can supply their own
//! paced factory that consumes from the same bounded ring buffer.

use crate::engine::ringbuf::{make_spsc, pop_frames, HeapProducer};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SizedSample};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// The sample rate and channel count of the output device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OutputFormat {
    pub sample_rate: u32,
    pub channels: usize,
}

/// An opened output stream consuming from the engine's ring buffer.
pub trait AudioOutput {
    /// Returns the first error reported by the output callback, if any.
    fn error(&self) -> Option<String>;
}

/// Everything the engine needs after opening the output device.
pub struct OpenedOutput {
    pub output: Box<dyn AudioOutput>,
    pub format: OutputFormat,
    /// The producer side of the bounded output ring.
    pub producer: HeapProducer<f32>,
}

// SAFETY: an `OpenedOutput` is returned by `OutputFactory::open` directly on
// the engine thread, and it is only ever read or dropped on that same engine
// thread. CPAL streams are not `Send` because the platform handle must stay
// on the thread that created it; the engine obeys that rule. This impl lets
// the engine own the stream in its thread-local session without exposing the
// stream to any other thread (the public `OutputFactory`/`AudioOutput` traits
// stay unchanged).
unsafe impl Send for OpenedOutput {}

/// Opens the default output device. Implementations are called on the engine
/// thread; a failure is reported to the listener as a playback error and
/// leaves the engine ready to retry on the next play.
pub trait OutputFactory: Send + Sync {
    fn open(
        &self,
        paused: Arc<AtomicBool>,
        played_frames: Arc<AtomicU64>,
    ) -> Result<OpenedOutput, String>;
}

/// Largest ring per session: half a second at 48 kHz stereo is about 192 KiB,
/// and the cap keeps unusual device rates bounded as well.
fn ring_capacity_samples(format: OutputFormat) -> usize {
    let frames = (format.sample_rate / 2).clamp(8_192, 65_536) as usize;
    frames.saturating_mul(format.channels.max(1))
}

/// Production output factory backed by CPAL.
pub struct CpalOutputFactory;

impl OutputFactory for CpalOutputFactory {
    fn open(
        &self,
        paused: Arc<AtomicBool>,
        played_frames: Arc<AtomicU64>,
    ) -> Result<OpenedOutput, String> {
        let host = cpal::default_host();
        let device = host.default_output_device().ok_or_else(|| {
            "No audio output device is available. Connect speakers or headphones and try again."
                .to_string()
        })?;
        eprintln!("Raptor Music [audio]: opening output device");
        let supported = device.default_output_config().map_err(|error| {
            format!("The audio output device could not be opened: {error}")
        })?;
        let sample_format = supported.sample_format();
        let config: cpal::StreamConfig = supported.config();
        let format = OutputFormat {
            sample_rate: config.sample_rate.0,
            channels: config.channels as usize,
        };
        if format.sample_rate == 0 || format.channels == 0 {
            return Err("The audio output device reported an invalid format".into());
        }
        let (producer, consumer) = make_spsc(ring_capacity_samples(format));
        let error_slot = Arc::new(Mutex::new(None::<String>));
        let stream = match sample_format {
            cpal::SampleFormat::F32 => build_stream::<f32>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::I16 => build_stream::<i16>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::U16 => build_stream::<u16>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::I32 => build_stream::<i32>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            // Many USB DACs, HDMI sinks and PipeWire/PulseAudio bridges expose
            // 24-bit-in-32-bit, 64-bit float, or 8/16-bit integer formats.
            // Supporting each one avoids failing playback outright on those
            // devices.
            cpal::SampleFormat::I8 => build_stream::<i8>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::U8 => build_stream::<u8>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::U32 => build_stream::<u32>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::I64 => build_stream::<i64>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::U64 => build_stream::<u64>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            cpal::SampleFormat::F64 => build_stream::<f64>(
                &device,
                &config,
                format.channels,
                consumer,
                paused,
                played_frames,
                Arc::clone(&error_slot),
            ),
            other => {
                return Err(format!(
                    "The audio output device uses an unsupported sample format ({other:?})"
                ));
            }
        }
        .map_err(|error| format!("Could not open the audio output stream: {error}"))?;
        eprintln!(
            "Raptor Music [audio]: output format {} Hz / {} channels",
            format.sample_rate, format.channels
        );
        stream
            .play()
            .map_err(|error| format!("Could not start the audio output stream: {error}"))?;
        eprintln!("Raptor Music [audio]: output stream playing");
        Ok(OpenedOutput {
            output: Box::new(CpalOutput {
                _stream: stream,
                error_slot,
            }),
            format,
            producer,
        })
    }
}

struct CpalOutput {
    // Dropping the cpal stream stops the device and releases it.
    _stream: cpal::Stream,
    error_slot: Arc<Mutex<Option<String>>>,
}

impl AudioOutput for CpalOutput {
    fn error(&self) -> Option<String> {
        self.error_slot.lock().ok().and_then(|slot| slot.clone())
    }
}

/// Builds the real-time output callback for a sample format. The callback
/// never blocks: it copies ready frames from the lock-free ring and fills any
/// underrun with silence. A paused stream emits silence without consuming the
/// ring, which naturally back-pressures the decoder.
fn build_stream<T>(
    device: &cpal::Device,
    config: &cpal::StreamConfig,
    channels: usize,
    mut consumer: crate::engine::ringbuf::HeapConsumer<f32>,
    paused: Arc<AtomicBool>,
    played_frames: Arc<AtomicU64>,
    error_slot: Arc<Mutex<Option<String>>>,
) -> Result<cpal::Stream, cpal::BuildStreamError>
where
    T: SizedSample + FromSample<f32>,
{
    let mut scratch = Vec::<f32>::new();
    let error_cb = move |error: cpal::StreamError| {
        if let Ok(mut slot) = error_slot.lock() {
            if slot.is_none() {
                *slot = Some(error.to_string());
            }
        }
    };
    device.build_output_stream(
        config,
        move |data: &mut [T], _: &cpal::OutputCallbackInfo| {
            if paused.load(Ordering::Acquire) {
                for sample in data.iter_mut() {
                    *sample = T::from_sample(0.0f32);
                }
                return;
            }
            let zero = T::from_sample(0.0f32);
            scratch.resize(data.len(), 0.0);
            scratch.fill(0.0);
            let popped = pop_frames(&mut consumer, &mut scratch, channels);
            if popped > 0 {
                let frames = (popped / channels.max(1)) as u64;
                played_frames.fetch_add(frames, Ordering::Relaxed);
                for (out, value) in data.iter_mut().zip(scratch.iter()) {
                    *out = T::from_sample(*value);
                }
            } else {
                for sample in data.iter_mut() {
                    *sample = zero;
                }
            }
        },
        error_cb,
        None,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_size_is_bounded_for_every_device_rate() {
        let low = ring_capacity_samples(OutputFormat {
            sample_rate: 8_000,
            channels: 1,
        });
        let common = ring_capacity_samples(OutputFormat {
            sample_rate: 44_100,
            channels: 2,
        });
        let high = ring_capacity_samples(OutputFormat {
            sample_rate: 192_000,
            channels: 8,
        });
        assert_eq!(low, 8_192);
        assert_eq!(common, 22_050 * 2);
        assert_eq!(high, 65_536 * 8);
    }
}
