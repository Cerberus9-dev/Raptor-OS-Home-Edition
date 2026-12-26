//! Decoder worker.
//!
//! One worker runs per load, seek, or recovery. It resolves the source (when
//! needed), opens and positions the decoder, then decodes packets into
//! output-ready chunks on a bounded channel. The playback controller never
//! performs blocking I/O; when the listener moves on, the cancellation token
//! stops yt-dlp/downloads and stale generation events are ignored.

use crate::cancel::CancelToken;
use crate::engine::output::OutputFormat;
use crate::engine::processor::{AudioSettings, OutputProcessor};
use crate::source::{
    fallback_download, open_decoder, resolve_source, OpenError, ResolvedAudio,
};
use crossbeam_channel::Sender;
use raptor_core::models::PlaybackSource;
use std::panic::{catch_unwind, AssertUnwindSafe};

/// Capacity of the worker-to-controller chunk channel. Together with the
/// controller's single pending chunk and the ~0.5 s output ring this bounds
/// buffered audio to well under a second.
pub(crate) const CHUNK_CHANNEL_CAPACITY: usize = 8;

pub(crate) struct WorkerJob {
    pub generation: u64,
    pub tx: Sender<GenerationEvent>,
    pub cancel: CancelToken,
    /// Original source for fresh resolution or a fallback download.
    pub source: Option<PlaybackSource>,
    /// Already-resolved audio reused for a seek.
    pub resolved: Option<ResolvedAudio>,
    pub start_secs: f64,
    pub force_download: bool,
    pub format: OutputFormat,
    pub settings: AudioSettings,
}

pub(crate) enum WorkerEvent {
    Ready {
        duration_secs: Option<u64>,
        resolved: ResolvedAudio,
    },
    Chunk(Vec<f32>),
    Eof,
    /// A direct stream failed mid-read. The controller may retry from the
    /// current position through a complete download.
    StreamFailed {
        message: String,
    },
    Failed {
        message: String,
    },
    /// The worker stopped without a terminal event (for example a panic).
    Exited,
}

pub(crate) struct GenerationEvent {
    pub generation: u64,
    pub event: WorkerEvent,
}

fn envelope(generation: u64, event: WorkerEvent) -> GenerationEvent {
    GenerationEvent { generation, event }
}

pub(crate) fn spawn(job: WorkerJob) {
    let tx = job.tx.clone();
    let tx_for_failure = job.tx.clone();
    let generation = job.generation;
    let spawn_result = std::thread::Builder::new()
        .name("raptor-audio-decoder".into())
        .spawn(move || {
            let terminal = catch_unwind(AssertUnwindSafe(|| run_worker(&job))).unwrap_or(false);
            if !terminal {
                let _ = tx.send(envelope(generation, WorkerEvent::Exited));
            }
        });
    if let Err(error) = spawn_result {
        eprintln!("Raptor Music: could not start the audio decoder: {error}");
        let _ = tx_for_failure.send(envelope(
            generation,
            WorkerEvent::Failed {
                message: "Could not start the audio decoder. Try again or restart Raptor Music."
                    .into(),
            },
        ));
    }
}

fn short_reason(reason: &str) -> String {
    let reason = reason.trim();
    if reason.chars().count() <= 160 {
        reason.to_string()
    } else {
        format!("{}…", reason.chars().take(157).collect::<String>())
    }
}

fn run_worker(job: &WorkerJob) -> bool {
    let tx = &job.tx;
    let generation = job.generation;
    let send = |event: WorkerEvent| {
        let _ = tx.send(envelope(generation, event));
    };
    let failed = |message: String| -> bool {
        send(WorkerEvent::Failed { message });
        true
    };

    if job.cancel.is_cancelled() {
        return true;
    }

    // 1. Resolve the source (or reuse one from a seek).
    let mut force_download = job.force_download;
    eprintln!(
        "Raptor Music [audio]: worker resolve start gen={} force_download={}",
        job.generation, job.force_download
    );
    let mut resolved = match job.resolved.clone() {
        Some(resolved) => resolved,
        None => {
            let Some(source) = job.source.clone() else {
                return failed("No playback source was provided".into());
            };
            let result = if force_download {
                fallback_download(&source, &job.cancel)
            } else {
                resolve_source(&source, &job.cancel)
            };
            match result {
                Ok(resolved) => {
                    eprintln!(
                        "Raptor Music [audio]: worker resolved gen={} -> {}",
                        job.generation,
                        resolved.description()
                    );
                    resolved
                }
                Err(error) => {
                    eprintln!("Raptor Music [audio]: worker resolve FAILED gen={}: {error}", job.generation);
                    if job.cancel.is_cancelled() {
                        return true;
                    }
                    return failed(error);
                }
            }
        }
    };

    // 2. Open the decoder, falling back to a complete download when a direct
    //    stream is rejected.
    let opened = loop {
        if job.cancel.is_cancelled() {
            return true;
        }
        match open_decoder(&resolved, job.start_secs, &job.cancel) {
            Ok(opened) => break opened,
            Err(OpenError::Cancelled) => return true,
            Err(OpenError::NeedsFallback(reason)) if !force_download && resolved.is_http() => {
                eprintln!(
                    "Raptor Music: direct stream unavailable for {} ({reason}); buffering the complete audio instead",
                    resolved.description()
                );
                let Some(source) = job.source.clone() else {
                    return failed(reason);
                };
                match fallback_download(&source, &job.cancel) {
                    Ok(fallback) => {
                        force_download = true;
                        resolved = fallback;
                        continue;
                    }
                    Err(error) => {
                        if job.cancel.is_cancelled() {
                            return true;
                        }
                        return failed(format!(
                            "{}; the complete download also failed: {error}",
                            short_reason(&reason)
                        ));
                    }
                }
            }
            Err(OpenError::NeedsFallback(reason)) | Err(OpenError::Fatal(reason)) => {
                // A damaged prefetched cache file is deleted and the track is
                // fetched again instead of failing playback.
                if resolved.is_prefetched() {
                    if let ResolvedAudio::LocalFile { path, .. } = &resolved {
                        let _ = std::fs::remove_file(path);
                    }
                    if let Some(source) = job.source.clone() {
                        if job.cancel.is_cancelled() {
                            return true;
                        }
                        let fresh = if force_download {
                            fallback_download(&source, &job.cancel)
                        } else {
                            resolve_source(&source, &job.cancel)
                        };
                        if let Ok(fresh) = fresh {
                            resolved = fresh;
                            continue;
                        }
                    }
                }
                return failed(reason);
            }
        }
    };

    let using_stream = resolved.is_http();
    let mut decoder = opened.decoder;
    let duration_secs = decoder.duration_secs();
    eprintln!(
        "Raptor Music [audio]: decoder opened gen={} rate={} channels={} duration={:?}",
        job.generation,
        decoder.sample_rate(),
        decoder.channels(),
        duration_secs
    );
    let decoder_rate = decoder.sample_rate();
    let decoder_channels = decoder.channels();
    let mut processor = match OutputProcessor::new(
        decoder_rate,
        decoder_channels,
        job.format.sample_rate,
        job.format.channels,
        opened.frames_to_skip,
        job.settings.clone(),
    ) {
        Ok(processor) => processor,
        Err(error) => return failed(error),
    };

    if tx
        .send(envelope(
            generation,
            WorkerEvent::Ready {
                duration_secs,
                resolved: resolved.clone(),
            },
        ))
        .is_err()
    {
        return true;
    }

    // 3. Decode packets into bounded, output-ready chunks.
    let mut chunks_sent = 0u64;
    loop {
        if job.cancel.is_cancelled() {
            return true;
        }
        match decoder.next_packet_samples() {
            Ok(Some(samples)) => match processor.process(&samples) {
                Ok(chunk) => {
                    if !chunk.is_empty() {
                        chunks_sent += 1;
                        if chunks_sent == 1 {
                            eprintln!(
                                "Raptor Music [audio]: first chunk ready gen={} samples={}",
                                job.generation,
                                chunk.len()
                            );
                        }
                        if tx
                            .send(envelope(generation, WorkerEvent::Chunk(chunk)))
                            .is_err()
                        {
                            return true;
                        }
                    }
                }
                Err(error) => {
                    eprintln!(
                        "Raptor Music [audio]: processor error gen={}: {error}",
                        job.generation
                    );
                    return failed(error);
                }
            },
            Ok(None) => {
                if let Ok(tail) = processor.flush() {
                    if !tail.is_empty() {
                        let _ = tx.send(envelope(generation, WorkerEvent::Chunk(tail)));
                    }
                }
                eprintln!(
                    "Raptor Music [audio]: worker EOF gen={} chunks_sent={}",
                    job.generation, chunks_sent
                );
                send(WorkerEvent::Eof);
                return true;
            }
            Err(error) => {
                if job.cancel.is_cancelled() {
                    return true;
                }
                if using_stream {
                    eprintln!(
                        "Raptor Music [audio]: stream failed mid-read gen={}: {error}",
                        job.generation
                    );
                    send(WorkerEvent::StreamFailed { message: error });
                } else {
                    eprintln!(
                        "Raptor Music [audio]: decode error gen={}: {error}",
                        job.generation
                    );
                    send(WorkerEvent::Failed {
                        message: format!("Audio decode error: {error}"),
                    });
                }
                return true;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_worker_channel_is_bounded() {
        // A bounded channel, one pending chunk in the controller, and the
        // output ring cap total buffered audio. The constant guards against
        // accidentally turning the pipeline into a full-track buffer.
        assert!(CHUNK_CHANNEL_CAPACITY <= 16);
        let (tx, rx) = crossbeam_channel::bounded::<u32>(CHUNK_CHANNEL_CAPACITY);
        for index in 0..CHUNK_CHANNEL_CAPACITY {
            tx.try_send(index as u32).unwrap();
        }
        assert!(tx.try_send(999).is_err());
        assert!(rx.try_recv().is_ok());
    }
}
