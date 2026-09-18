//! Microphone capture and speaker playback for Realtime Voice.
//!
//! Port of the `AVAudioEngine` half of `GrokRealtimeVoice.swift`: the wire
//! format is fixed (PCM s16le, 24 kHz, mono) while device rates vary, so both
//! directions run a linear resampler. cpal streams live only inside a
//! realtime session; dropping the struct stops the hardware immediately.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use cpal::{SampleFormat, Stream};

/// Wire format for Grok Realtime — same numbers as the Swift session config.
pub const WIRE_RATE: u32 = 24_000;

#[derive(Debug)]
pub enum AudioError {
    NoInputDevice,
    NoOutputDevice,
    Stream(String),
    UnsupportedInput(SampleFormat),
    UnsupportedOutput(SampleFormat),
}

impl std::fmt::Display for AudioError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AudioError::NoInputDevice => write!(f, "No microphone is available."),
            AudioError::NoOutputDevice => write!(f, "No audio output device is available."),
            AudioError::Stream(reason) => write!(f, "Audio stream failed: {reason}"),
            AudioError::UnsupportedInput(format) => {
                write!(f, "Unsupported microphone format: {format:?}")
            }
            AudioError::UnsupportedOutput(format) => {
                write!(f, "Unsupported playback format: {format:?}")
            }
        }
    }
}

impl std::error::Error for AudioError {}

/// Downmix channels to mono, then linear-resample to `target_rate`.
/// Pure so the whole DSP path is unit-testable without hardware.
pub fn resample_to_wire(samples: &[f32], channels: usize, source_rate: u32) -> Vec<i16> {
    if samples.is_empty() || channels == 0 || source_rate == 0 {
        return Vec::new();
    }
    let mono: Vec<f32> = if channels == 1 {
        samples.to_vec()
    } else {
        samples
            .chunks(channels)
            .map(|frame| frame.iter().sum::<f32>() / frame.len() as f32)
            .collect()
    };
    if source_rate == WIRE_RATE {
        return mono.iter().map(|s| f32_to_i16(*s)).collect();
    }
    let ratio = source_rate as f64 / WIRE_RATE as f64;
    let out_len = (mono.len() as f64 / ratio).floor() as usize;
    (0..out_len)
        .map(|i| {
            let pos = i as f64 * ratio;
            let idx = pos.floor() as usize;
            let frac = (pos - idx as f64) as f32;
            let a = mono.get(idx).copied().unwrap_or(0.0);
            let b = mono.get(idx + 1).copied().unwrap_or(a);
            f32_to_i16(a + (b - a) * frac)
        })
        .collect()
}

/// 24 kHz wire PCM → device-rate f32 for the output callback.
pub fn resample_from_wire(pcm: &[i16], target_rate: u32) -> Vec<f32> {
    if pcm.is_empty() || target_rate == 0 {
        return Vec::new();
    }
    if target_rate == WIRE_RATE {
        return pcm.iter().map(|s| i16_to_f32(*s)).collect();
    }
    let ratio = WIRE_RATE as f64 / target_rate as f64;
    let out_len = (pcm.len() as f64 / ratio).floor() as usize;
    (0..out_len)
        .map(|i| {
            let pos = i as f64 * ratio;
            let idx = pos.floor() as usize;
            let frac = (pos - idx as f64) as f32;
            let a = pcm.get(idx).copied().unwrap_or(0);
            let b = pcm.get(idx + 1).copied().unwrap_or(a);
            i16_to_f32(a) + (i16_to_f32(b) - i16_to_f32(a)) * frac
        })
        .collect()
}

fn f32_to_i16(sample: f32) -> i16 {
    (sample.clamp(-1.0, 1.0) * i16::MAX as f32) as i16
}

fn i16_to_f32(sample: i16) -> f32 {
    sample as f32 / i16::MAX as f32
}

/// Captures the default microphone, resamples to wire format and forwards
/// chunks through `on_chunk` (a `Fn` so the realtime task can post straight
/// into its websocket sender).
pub struct MicCapture {
    _stream: Stream,
}

impl MicCapture {
    pub fn start<F>(on_chunk: F) -> Result<Self, AudioError>
    where
        F: Fn(Vec<i16>) + Send + 'static,
    {
        let host = cpal::default_host();
        let device = host
            .default_input_device()
            .ok_or(AudioError::NoInputDevice)?;
        let config = device
            .default_input_config()
            .map_err(|e| AudioError::Stream(e.to_string()))?;
        let channels = config.channels() as usize;
        let rate = config.sample_rate();
        let err = |e| eprintln!("mic stream error: {e}");
        let stream = match config.sample_format() {
            SampleFormat::F32 => device.build_input_stream(
                &config.config(),
                move |data: &[f32], _| on_chunk(resample_to_wire(data, channels, rate)),
                err,
                None,
            ),
            SampleFormat::I16 => device.build_input_stream(
                &config.config(),
                move |data: &[i16], _| {
                    let floats: Vec<f32> = data.iter().map(|s| i16_to_f32(*s)).collect();
                    on_chunk(resample_to_wire(&floats, channels, rate));
                },
                err,
                None,
            ),
            other => return Err(AudioError::UnsupportedInput(other)),
        }
        .map_err(|e| AudioError::Stream(e.to_string()))?;
        stream
            .play()
            .map_err(|e| AudioError::Stream(e.to_string()))?;
        Ok(Self { _stream: stream })
    }
}

/// Shared playback buffer: realtime task pushes wire PCM, the output
/// callback drains device-rate f32. `clear` is the barge-in path — buffered
/// audio from a stale response is dropped synchronously like the Swift
/// `player.stop()` teardown.
#[derive(Clone, Default)]
pub struct PlaybackQueue {
    inner: Arc<Mutex<VecDeque<f32>>>,
}

impl PlaybackQueue {
    pub fn push_wire(&self, pcm: &[i16], device_rate: u32) {
        let resampled = resample_from_wire(pcm, device_rate);
        if let Ok(mut queue) = self.inner.lock() {
            queue.extend(resampled);
        }
    }

    pub fn clear(&self) {
        if let Ok(mut queue) = self.inner.lock() {
            queue.clear();
        }
    }

    /// Buffered audio in milliseconds at `device_rate` — used by the batch
    /// tracker to delay `response.create` until scheduled speech has mostly
    /// played out (Swift `pendingScheduledMs`).
    pub fn buffered_ms(&self, device_rate: u32) -> u64 {
        self.inner
            .lock()
            .map(|q| (q.len() as u64 * 1_000) / device_rate.max(1) as u64)
            .unwrap_or(0)
    }
}

pub struct SpeakerPlayback {
    queue: PlaybackQueue,
    device_rate: u32,
    _stream: Stream,
}

impl SpeakerPlayback {
    pub fn start() -> Result<Self, AudioError> {
        let host = cpal::default_host();
        let device = host
            .default_output_device()
            .ok_or(AudioError::NoOutputDevice)?;
        let config = device
            .default_output_config()
            .map_err(|e| AudioError::Stream(e.to_string()))?;
        let device_rate = config.sample_rate();
        let channels = config.channels() as usize;
        let queue = PlaybackQueue::default();
        let queue_for_cb = queue.clone();
        let err = |e| eprintln!("playback stream error: {e}");
        let stream = match config.sample_format() {
            SampleFormat::F32 => {
                let q = queue_for_cb;
                device.build_output_stream(
                    &config.config(),
                    move |data: &mut [f32], _| {
                        fill_output(&q, data, channels);
                    },
                    err,
                    None,
                )
            }
            SampleFormat::I16 => {
                let q = queue_for_cb;
                device.build_output_stream(
                    &config.config(),
                    move |data: &mut [i16], _| {
                        let mut buf = vec![0.0f32; data.len()];
                        fill_output(&q, &mut buf, channels);
                        for (dst, src) in data.iter_mut().zip(buf) {
                            *dst = f32_to_i16(src);
                        }
                    },
                    err,
                    None,
                )
            }
            other => return Err(AudioError::UnsupportedOutput(other)),
        }
        .map_err(|e| AudioError::Stream(e.to_string()))?;
        stream
            .play()
            .map_err(|e| AudioError::Stream(e.to_string()))?;
        Ok(Self {
            queue,
            device_rate,
            _stream: stream,
        })
    }

    pub fn queue(&self) -> PlaybackQueue {
        self.queue.clone()
    }

    pub fn device_rate(&self) -> u32 {
        self.device_rate
    }
}

fn fill_output(queue: &PlaybackQueue, data: &mut [f32], channels: usize) {
    if let Ok(mut q) = queue.inner.lock() {
        for frame in data.chunks_mut(channels.max(1)) {
            let sample = q.pop_front().unwrap_or(0.0);
            for slot in frame.iter_mut() {
                *slot = sample;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn downmixes_stereo_to_mono() {
        // Left=1.0, Right=-1.0 averages to silence.
        let stereo = [1.0f32, -1.0, 1.0, -1.0];
        let out = resample_to_wire(&stereo, 2, WIRE_RATE);
        assert!(out.iter().all(|s| s.abs() < 64));
    }

    #[test]
    fn resamples_48k_to_24k_halving_length() {
        let input = vec![0.5f32; 4_800]; // 100 ms at 48 kHz
        let out = resample_to_wire(&input, 1, 48_000);
        assert!((out.len() as i64 - 2_400).abs() <= 2);
        assert!(out.iter().all(|s| (*s - i16::MAX / 2).abs() < 256));
    }

    #[test]
    fn wire_to_device_roundtrip_shape() {
        let wire = vec![i16::MAX / 4; 2_400]; // 100 ms of speech-ish level
        let up = resample_from_wire(&wire, 48_000);
        assert_eq!(up.len(), 4_800);
        assert!(up.iter().all(|s| (*s - 0.25).abs() < 0.01));
        let same = resample_from_wire(&wire, WIRE_RATE);
        assert_eq!(same.len(), 2_400);
    }

    #[test]
    fn playback_queue_reports_buffered_ms() {
        let queue = PlaybackQueue::default();
        queue.push_wire(&vec![0; 24_000], WIRE_RATE); // one second of audio
        assert_eq!(queue.buffered_ms(WIRE_RATE), 1_000);
        queue.clear();
        assert_eq!(queue.buffered_ms(WIRE_RATE), 0);
    }

    #[test]
    fn clipping_is_applied() {
        let out = resample_to_wire(&[2.0f32, -2.0], 1, WIRE_RATE);
        assert_eq!(out, vec![i16::MAX, i16::MIN + 1]);
    }
}
