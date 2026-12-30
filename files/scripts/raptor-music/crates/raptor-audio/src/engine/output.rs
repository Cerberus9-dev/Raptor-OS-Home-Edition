//! Audio output boundary.
//!
//! The playback engine talks to an [`OutputFactory`] and an [`AudioOutput`].
//! The production factory opens a CPAL output device and owns the real-time
//! callback; callers can supply their own paced factory that consumes from the
//! same bounded ring buffer.
//!
//! Opening is defensive: the system default program can expose a device that
//! is busy, missing a default format, or only accepts one specific sample
//! format. The factory therefore tries the default device first, then every
//! other output device, and for each one several sample formats, channel
//! counts and sample rates before it gives up with a clear error.

use crate::engine::ringbuf::{make_spsc, pop_frames, HeapConsumer, HeapProducer};
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{FromSample, SampleFormat, SampleRate, SizedSample, StreamConfig};
use std::io::Write;
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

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

/// Opens an output device. Implementations are called on the engine thread;
/// a failure is reported to the listener as a playback error and leaves the
/// engine ready to retry on the next play.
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

/// Order candidate devices so the normal system bridge (PipeWire/PulseAudio
/// through ALSA's "default" PCM) is tried first and raw hardware PCMs last.
fn device_priority(name: &str) -> u8 {
    let lower = name.to_ascii_lowercase();
    if lower == "default" || lower.starts_with("default:") {
        0
    } else if lower.contains("pipewire") || lower.contains("pulse") {
        1
    } else if lower.contains("sysdefault") || lower.starts_with("plug") {
        2
    } else if lower.starts_with("hw:") || lower.contains(":hw:") {
        4
    } else {
        3
    }
}

/// Every enumerated output device except the default, ordered so the normal
/// system bridge (PipeWire/PulseAudio through the ALSA "pipewire"/"pulse"
/// PCMs) is tried first and raw hardware PCMs last. Enumerating opens each
/// ALSA PCM, so it only runs after the default device has already failed.
fn extra_output_device_candidates(host: &cpal::Host) -> Vec<(String, cpal::Device)> {
    let mut candidates: Vec<(String, cpal::Device)> = Vec::new();
    let mut seen: Vec<String> = vec!["default".to_string()];
    match host.output_devices() {
        Ok(devices) => {
            for device in devices {
                let name = match device.name() {
                    Ok(name) if !name.trim().is_empty() => name,
                    _ => continue,
                };
                if name.eq_ignore_ascii_case("null") || seen.iter().any(|item| item == &name) {
                    continue;
                }
                seen.push(name.clone());
                candidates.push((name, device));
            }
        }
        Err(error) => {
            eprintln!("Raptor Music [audio]: could not list output devices: {error}");
        }
    }
    candidates.sort_by_key(|(name, _)| device_priority(name));
    candidates.truncate(11);
    candidates
}

/// Formats to try on one device, best first: the device's own default, then
/// its supported ranges (preferring stereo F32/I16 at 48 kHz or 44.1 kHz), and
/// finally a few plain stereo fallbacks for bridges that reject the capability
/// query yet still accept a normal stream.
fn device_format_candidates(device: &cpal::Device) -> Vec<(SampleFormat, StreamConfig)> {
    let mut configs: Vec<(SampleFormat, StreamConfig)> = Vec::new();
    let mut push = |sample_format: SampleFormat, config: StreamConfig| {
        if config.channels == 0 || config.sample_rate.0 == 0 {
            return;
        }
        let duplicate = configs.iter().any(|(existing_format, existing)| {
            *existing_format == sample_format
                && existing.channels == config.channels
                && existing.sample_rate == config.sample_rate
        });
        if !duplicate {
            configs.push((sample_format, config));
        }
    };

    match device.default_output_config() {
        Ok(default) => push(default.sample_format(), default.config()),
        Err(error) => {
            eprintln!("Raptor Music [audio]: no default output format on this device: {error}");
        }
    }

    match device.supported_output_configs() {
        Ok(ranges) => {
            let mut ranges: Vec<_> = ranges.collect();
            ranges.sort_by_key(|range| {
                let channels = match range.channels() {
                    2 => 0u8,
                    1 => 1,
                    6 => 2,
                    _ => 3,
                };
                let format = match range.sample_format() {
                    SampleFormat::F32 => 0u8,
                    SampleFormat::I16 => 1,
                    SampleFormat::U16 => 2,
                    SampleFormat::I32 => 3,
                    _ => 4,
                };
                (channels, format)
            });
            for range in ranges.into_iter().take(16) {
                let min = range.min_sample_rate().0;
                let max = range.max_sample_rate().0;
                let rate = if min <= 48_000 && 48_000 <= max {
                    48_000
                } else if min <= 44_100 && 44_100 <= max {
                    44_100
                } else {
                    max.max(min)
                };
                if let Some(supported) = range.try_with_sample_rate(SampleRate(rate)) {
                    push(supported.sample_format(), supported.config());
                }
                if rate != 44_100 {
                    if let Some(supported) = range.try_with_sample_rate(SampleRate(44_100)) {
                        push(supported.sample_format(), supported.config());
                    }
                }
            }
        }
        Err(error) => {
            eprintln!("Raptor Music [audio]: could not query device formats: {error}");
        }
    }

    for (sample_format, rate) in [
        (SampleFormat::F32, 48_000u32),
        (SampleFormat::I16, 48_000),
        (SampleFormat::F32, 44_100),
        (SampleFormat::I16, 44_100),
    ] {
        push(
            sample_format,
            StreamConfig {
                channels: 2,
                sample_rate: SampleRate(rate),
                buffer_size: cpal::BufferSize::Default,
            },
        );
    }
    configs.truncate(16);
    configs
}

/// Tries every usable format on one device. Errors are collected for the
/// final message so the caller can move on to the next device.
fn try_open_device(
    label: &str,
    device: &cpal::Device,
    paused: &Arc<AtomicBool>,
    played_frames: &Arc<AtomicU64>,
    failures: &mut Vec<String>,
) -> Option<OpenedOutput> {
    for (sample_format, config) in device_format_candidates(device) {
        let format = OutputFormat {
            sample_rate: config.sample_rate.0,
            channels: config.channels as usize,
        };
        if format.sample_rate == 0 || format.channels == 0 {
            continue;
        }
        let (producer, consumer) = make_spsc(ring_capacity_samples(format));
        let error_slot = Arc::new(Mutex::new(None::<String>));
        let built = build_stream_for_format(
            sample_format,
            device,
            &config,
            format.channels,
            consumer,
            Arc::clone(paused),
            Arc::clone(played_frames),
            Arc::clone(&error_slot),
        );
        let stream = match built {
            Ok(stream) => stream,
            Err(error) => {
                failures.push(format!(
                    "{label} ({sample_format:?}, {} Hz, {} ch): {error}",
                    format.sample_rate, format.channels
                ));
                continue;
            }
        };
        if let Err(error) = stream.play() {
            failures.push(format!(
                "{label} ({} Hz, {} ch) could not start: {error}",
                format.sample_rate, format.channels
            ));
            continue;
        }
        eprintln!(
            "Raptor Music [audio]: output stream playing on '{label}' ({} Hz / {} channels, {sample_format:?})",
            format.sample_rate, format.channels
        );
        return Some(OpenedOutput {
            output: Box::new(CpalOutput {
                _stream: stream,
                error_slot,
            }),
            format,
            producer,
        });
    }
    None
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
        let mut failures: Vec<String> = Vec::new();
        let mut tried = 0usize;

        // The default device is by far the usual path (PipeWire or PulseAudio
        // through ALSA's "default" PCM), and trying it does not enumerate or
        // open every other sound card.
        if let Some(device) = host.default_output_device() {
            tried += 1;
            if let Some(opened) =
                try_open_device("default", &device, &paused, &played_frames, &mut failures)
            {
                return Ok(opened);
            }
        }

        // The default failed. Try every other output device, preferring the
        // sound-server bridges before raw hardware.
        for (label, device) in extra_output_device_candidates(&host) {
            tried += 1;
            if let Some(opened) =
                try_open_device(&label, &device, &paused, &played_frames, &mut failures)
            {
                return Ok(opened);
            }
        }

        // CPAL could not open an ALSA device. Raptor OS runs PipeWire, so a
        // native PipeWire player (pw-play) or mpv can still play the same
        // raw Float32 stereo stream even when the ALSA bridge is busy or
        // misconfigured. This keeps playback working instead of leaving the
        // app on a silent error.
        if let Ok(opened) = open_raw_player_fallback(
            &paused,
            &played_frames,
            &mut failures,
        ) {
            return Ok(opened);
        }

        if tried == 0 {
            failures.insert(
                0,
                "No audio output device is available. Connect speakers or headphones, make sure the audio server (PipeWire or PulseAudio) is running, and try again."
                    .to_string(),
            );
        }
        // Keep the latest failures: fallback errors are appended last and
        // matter most when every ALSA format also failed.
        let summary = failures
            .iter()
            .rev()
            .take(5)
            .cloned()
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect::<Vec<_>>()
            .join("; ");
        Err(format!(
            "No audio output device could be opened. Tried {} device(s): {}",
            tried,
            if summary.is_empty() {
                "no usable output formats were reported".to_string()
            } else {
                summary
            }
        ))
    }
}

fn find_player_binary(name: &str) -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("PATH") {
        for directory in std::env::split_paths(&path) {
            let candidate = directory.join(name);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    let fallback = std::path::Path::new("/usr/bin").join(name);
    fallback.is_file().then_some(fallback)
}

/// Playback through a command-line player that reads raw Float32 stereo PCM
/// from standard input. `pw-play` talks to PipeWire directly without ALSA;
/// `mpv` is the second option when pw-play is missing.
struct RawPlayerOutput {
    child: Option<Child>,
    stop: Arc<AtomicBool>,
    error_slot: Arc<Mutex<Option<String>>>,
}

impl Drop for RawPlayerOutput {
    fn drop(&mut self) {
        // Do not kill the player at once: audio already written to its stdin
        // (the tail of the track) has not been heard yet. The writer stops
        // and closes stdin, the player drains its buffer and exits on its
        // own. A watchdog reaps it, and kills it only if it hangs.
        self.stop.store(true, Ordering::Release);
        let Some(mut child) = self.child.take() else {
            return;
        };
        let _ = std::thread::Builder::new()
            .name("raptor-audio-reap".into())
            .spawn(move || {
                let deadline = Instant::now() + Duration::from_secs(3);
                loop {
                    match child.try_wait() {
                        Ok(Some(_)) => return,
                        Ok(None) if Instant::now() < deadline => {
                            std::thread::sleep(Duration::from_millis(25));
                        }
                        _ => {
                            let _ = child.kill();
                            let _ = child.wait();
                            return;
                        }
                    }
                }
            });
    }
}

impl AudioOutput for RawPlayerOutput {
    fn error(&self) -> Option<String> {
        self.error_slot.lock().ok().and_then(|slot| slot.clone())
    }
}

fn set_output_error(slot: &Arc<Mutex<Option<String>>>, message: String) {
    if let Ok(mut guard) = slot.lock() {
        if guard.is_none() {
            *guard = Some(message);
        }
    }
}

fn open_raw_player_fallback(
    paused: &Arc<AtomicBool>,
    played_frames: &Arc<AtomicU64>,
    failures: &mut Vec<String>,
) -> Result<OpenedOutput, String> {
    const RATE: u32 = 48_000;
    const CHANNELS: usize = 2;
    let candidates: [(&str, &[&str]); 2] = [
        (
            "pw-play",
            &[
                "--raw",
                "--rate",
                "48000",
                "--channels",
                "2",
                "--format",
                "f32",
                "--latency",
                "100ms",
                "-",
            ],
        ),
        (
            "mpv",
            &[
                "--no-video",
                "--really-quiet",
                "--no-terminal",
                "--demuxer=rawaudio",
                // These are rawaudio demuxer options; --audio-format and
                // --audio-samplerate only configure output and would leave
                // mpv parsing stdin as s16le at 44.1 kHz.
                "--demuxer-rawaudio-format=floatle",
                "--demuxer-rawaudio-rate=48000",
                "--demuxer-rawaudio-channels=2",
                "fd://0",
            ],
        ),
    ];
    for (name, args) in candidates {
        let Some(binary) = find_player_binary(name) else {
            failures.push(format!("fallback {name} is not installed"));
            continue;
        };
        let format = OutputFormat {
            sample_rate: RATE,
            channels: CHANNELS,
        };
        let (producer, mut consumer) = make_spsc(ring_capacity_samples(format));
        let mut child = match Command::new(&binary)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        {
            Ok(child) => child,
            Err(error) => {
                failures.push(format!("{} could not start: {error}", binary.display()));
                continue;
            }
        };
        let Some(mut stdin) = child.stdin.take() else {
            let _ = child.kill();
            let _ = child.wait();
            failures.push(format!("{} has no input pipe", binary.display()));
            continue;
        };
        // A player that exits at once (no PipeWire session, no audio device)
        // is a failure; try the next candidate instead of reporting success.
        std::thread::sleep(Duration::from_millis(80));
        if let Ok(Some(status)) = child.try_wait() {
            failures.push(format!("{} exited immediately ({status})", binary.display()));
            continue;
        }
        let error_slot = Arc::new(Mutex::new(None::<String>));
        let error_writer = Arc::clone(&error_slot);
        let paused_writer = Arc::clone(paused);
        let played_writer = Arc::clone(played_frames);
        let stop_flag = Arc::new(AtomicBool::new(false));
        let stop_writer = Arc::clone(&stop_flag);
        let label = binary.display().to_string();
        let label_for_writer = label.clone();
        let spawned = std::thread::Builder::new()
            .name("raptor-audio-pipe".into())
            .spawn(move || {
                let mut scratch = vec![0.0f32; 4096 * CHANNELS];
                let mut bytes = Vec::with_capacity(4096 * CHANNELS * 4);
                let silence = vec![0u8; 512 * CHANNELS * 4];
                // Pace writes to real time so the pipe holds at most one
                // small chunk and played_frames stays close to the audio
                // the listener has actually heard.
                let mut next_deadline = Instant::now();
                loop {
                    if stop_writer.load(Ordering::Acquire) {
                        break;
                    }
                    if paused_writer.load(Ordering::Acquire) {
                        // Keep the player alive with silence without taking
                        // frames from the ring, so pause back-pressures the
                        // decoder like the CPAL callback does.
                        if let Err(error) = stdin.write_all(&silence) {
                            if !stop_writer.load(Ordering::Acquire) {
                                set_output_error(
                                    &error_writer,
                                    format!("Audio output stopped while paused: {error}"),
                                );
                            }
                            break;
                        }
                        std::thread::sleep(Duration::from_millis(20));
                        next_deadline = Instant::now();
                        continue;
                    }
                    let popped = pop_frames(&mut consumer, &mut scratch, CHANNELS);
                    if popped == 0 {
                        std::thread::sleep(Duration::from_millis(4));
                        continue;
                    }
                    let now = Instant::now();
                    if next_deadline > now {
                        std::thread::sleep(next_deadline - now);
                        if stop_writer.load(Ordering::Acquire) {
                            break;
                        }
                    }
                    bytes.clear();
                    for sample in &scratch[..popped] {
                        bytes.extend_from_slice(&sample.to_le_bytes());
                    }
                    if let Err(error) = stdin.write_all(&bytes) {
                        if !stop_writer.load(Ordering::Acquire) {
                            set_output_error(
                                &error_writer,
                                format!("{label_for_writer} stopped playing audio: {error}"),
                            );
                        }
                        break;
                    }
                    let frames = (popped / CHANNELS) as u64;
                    played_writer.fetch_add(frames, Ordering::Relaxed);
                    next_deadline = Instant::now()
                        + Duration::from_secs_f64(frames as f64 / RATE as f64);
                }
            });
        if let Err(error) = spawned {
            let _ = child.kill();
            let _ = child.wait();
            failures.push(format!("could not start the audio writer: {error}"));
            continue;
        }
        // A player that is still running after 80 ms is accepted. If it dies
        // later, its writer reports the error and the engine surfaces it.
        eprintln!(
            "Raptor Music [audio]: ALSA output failed; playing through {label} (48000 Hz / 2 channels, F32 raw)"
        );
        return Ok(OpenedOutput {
            output: Box::new(RawPlayerOutput {
                child: Some(child),
                stop: stop_flag,
                error_slot,
            }),
            format,
            producer,
        });
    }
    failures.push("no fallback audio player (pw-play or mpv) could be used".to_string());
    Err("no fallback audio player is available".to_string())
}

fn build_stream_for_format(
    sample_format: SampleFormat,
    device: &cpal::Device,
    config: &StreamConfig,
    channels: usize,
    consumer: HeapConsumer<f32>,
    paused: Arc<AtomicBool>,
    played_frames: Arc<AtomicU64>,
    error_slot: Arc<Mutex<Option<String>>>,
) -> Result<cpal::Stream, String> {
    macro_rules! build {
        ($sample:ty) => {
            build_stream::<$sample>(
                device,
                config,
                channels,
                consumer,
                paused,
                played_frames,
                error_slot,
            )
        };
    }
    // Many USB DACs, HDMI sinks and PipeWire/PulseAudio bridges expose
    // 24-bit-in-32-bit, 64-bit float, or 8/16-bit integer formats. Support
    // every format CPAL can convert to instead of failing on those devices.
    let result = match sample_format {
        SampleFormat::F32 => build!(f32),
        SampleFormat::I16 => build!(i16),
        SampleFormat::U16 => build!(u16),
        SampleFormat::I32 => build!(i32),
        SampleFormat::I8 => build!(i8),
        SampleFormat::U8 => build!(u8),
        SampleFormat::U32 => build!(u32),
        SampleFormat::I64 => build!(i64),
        SampleFormat::U64 => build!(u64),
        SampleFormat::F64 => build!(f64),
        other => return Err(format!("unsupported sample format ({other:?})")),
    };
    result.map_err(|error| error.to_string())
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
