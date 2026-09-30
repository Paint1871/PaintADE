//! Modifier-only hold keys (e.g. right ⌘ held alone = dictate).
//!
//! The global-shortcut plugin can only register a combo with a non-modifier
//! main key, so a lone modifier needs its own path. It polls the physical
//! modifier state instead of hooking key events: `CGEventSourceFlagsState`
//! (macOS) and `GetAsyncKeyState` (Windows) are permission-free, while an
//! event tap / global monitor would need Input Monitoring or Accessibility.
//!
//! A press only counts as a hold when the modifier stays down *alone* for
//! `HOLD_DELAY` — any other modifier or key in that window means the user
//! is typing a shortcut (right ⌘+C), and the key stays quiet until release.

use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use tauri::{AppHandle, Emitter};

const POLL_INTERVAL: Duration = Duration::from_millis(20);
const HOLD_DELAY: Duration = Duration::from_millis(180);

// Only right-hand keys are bindable — the left ones carry everyday shortcuts.
#[allow(clippy::enum_variant_names)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ModifierKey {
    RightCommand,
    RightOption,
    RightControl,
    RightShift,
}

impl ModifierKey {
    /// Tokens the webview stores in config (`voiceDictateKey: "RightCommand"`).
    pub fn parse(token: &str) -> Option<Self> {
        match token.trim() {
            "RightCommand" => Some(Self::RightCommand),
            "RightOption" | "RightAlt" => Some(Self::RightOption),
            "RightControl" => Some(Self::RightControl),
            "RightShift" => Some(Self::RightShift),
            _ => None,
        }
    }

    /// Whether this machine can report the key. Right ⌘ has no Windows
    /// counterpart worth binding (the Win key opens Start on release), and
    /// Linux has no permission-free global key state at all.
    pub fn supported(self) -> bool {
        match self {
            Self::RightCommand => cfg!(target_os = "macos"),
            _ => cfg!(any(target_os = "macos", windows)),
        }
    }
}

/// One poll of the physical keyboard, reduced to what the detector needs.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Sample {
    pub target_down: bool,
    /// Any other modifier is held.
    pub other_modifier: bool,
    /// Monotonic counter (macOS) or "any key down" flag (Windows) — a change
    /// between polls means a non-modifier key was pressed.
    pub key_activity: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Idle,
    Armed {
        since: Instant,
        activity: u64,
    },
    Active,
    /// Used in a combo — ignore until the target is released.
    Blocked,
}

/// Pure hold state machine; `step` returns `Some(pressed)` on a transition.
#[derive(Debug)]
pub struct HoldDetector {
    phase: Phase,
}

impl Default for HoldDetector {
    fn default() -> Self {
        Self { phase: Phase::Idle }
    }
}

impl HoldDetector {
    pub fn step(&mut self, sample: Sample, now: Instant) -> Option<bool> {
        match self.phase {
            Phase::Idle => {
                if sample.target_down {
                    self.phase = if sample.other_modifier {
                        Phase::Blocked
                    } else {
                        Phase::Armed {
                            since: now,
                            activity: sample.key_activity,
                        }
                    };
                }
                None
            }
            Phase::Armed { since, activity } => {
                if !sample.target_down {
                    self.phase = Phase::Idle;
                } else if sample.other_modifier || sample.key_activity != activity {
                    self.phase = Phase::Blocked;
                } else if now.duration_since(since) >= HOLD_DELAY {
                    self.phase = Phase::Active;
                    return Some(true);
                }
                None
            }
            Phase::Active => {
                if sample.target_down {
                    None
                } else {
                    self.phase = Phase::Idle;
                    Some(false)
                }
            }
            Phase::Blocked => {
                if !sample.target_down {
                    self.phase = Phase::Idle;
                }
                None
            }
        }
    }

    /// Drop the binding mid-hold: an active hold must still send its release
    /// so the webview stops recording instead of leaving a hot mic.
    fn reset(&mut self) -> bool {
        let was_active = self.phase == Phase::Active;
        self.phase = Phase::Idle;
        was_active
    }
}

struct Binding {
    key: ModifierKey,
    event: &'static str,
    detector: HoldDetector,
}

#[derive(Default)]
struct Watcher {
    app: Option<AppHandle>,
    /// Indexed by slot (push-to-talk, dictate).
    bindings: [Option<Binding>; 2],
    thread_started: bool,
}

fn watcher() -> &'static Mutex<Watcher> {
    static WATCHER: OnceLock<Mutex<Watcher>> = OnceLock::new();
    WATCHER.get_or_init(|| Mutex::new(Watcher::default()))
}

pub const SLOT_PTT: usize = 0;
pub const SLOT_DICTATE: usize = 1;

/// Install (or clear with `None`) the modifier binding for a slot.
pub fn set_binding(app: &AppHandle, slot: usize, binding: Option<(ModifierKey, &'static str)>) {
    let mut state = watcher().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(old) = state.bindings[slot].as_mut() {
        if old.detector.reset() {
            let _ = app.emit(old.event, false);
        }
    }
    state.bindings[slot] = binding.map(|(key, event)| Binding {
        key,
        event,
        detector: HoldDetector::default(),
    });
    state.app = Some(app.clone());
    if state.bindings.iter().any(Option::is_some) && !state.thread_started {
        state.thread_started = true;
        if let Err(error) = std::thread::Builder::new()
            .name("paintade-holdkey".into())
            .spawn(poll_loop)
        {
            eprintln!("[holdkey] poller failed to start: {error}");
            state.thread_started = false;
        }
    }
}

fn poll_loop() {
    loop {
        std::thread::sleep(POLL_INTERVAL);
        let mut state = watcher().lock().unwrap_or_else(|e| e.into_inner());
        let Some(app) = state.app.clone() else {
            continue;
        };
        if state.bindings.iter().all(Option::is_none) {
            continue;
        }
        let now = Instant::now();
        for binding in state.bindings.iter_mut().flatten() {
            let Some(sample) = platform::sample(binding.key) else {
                continue;
            };
            if let Some(pressed) = binding.detector.step(sample, now) {
                let _ = app.emit(binding.event, pressed);
            }
        }
    }
}

#[cfg(target_os = "macos")]
mod platform {
    use super::{ModifierKey, Sample};

    // IOLLEvent.h device-dependent modifier bits — they tell left from right.
    const LCTL: u64 = 0x0000_0001;
    const LSHIFT: u64 = 0x0000_0002;
    const RSHIFT: u64 = 0x0000_0004;
    const LCMD: u64 = 0x0000_0008;
    const RCMD: u64 = 0x0000_0010;
    const LALT: u64 = 0x0000_0020;
    const RALT: u64 = 0x0000_0040;
    const RCTL: u64 = 0x0000_2000;
    const ALL: u64 = LCTL | LSHIFT | RSHIFT | LCMD | RCMD | LALT | RALT | RCTL;
    const FN: u64 = 0x0080_0000;

    const HID_SYSTEM_STATE: i32 = 1;
    const KEY_DOWN: u32 = 10;

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventSourceFlagsState(state: i32) -> u64;
        fn CGEventSourceCounterForEventType(state: i32, event_type: u32) -> u32;
    }

    pub fn sample(key: ModifierKey) -> Option<Sample> {
        let bit = match key {
            ModifierKey::RightCommand => RCMD,
            ModifierKey::RightOption => RALT,
            ModifierKey::RightControl => RCTL,
            ModifierKey::RightShift => RSHIFT,
        };
        // SAFETY: both are plain C queries of the HID event source state.
        let (flags, counter) = unsafe {
            (
                CGEventSourceFlagsState(HID_SYSTEM_STATE),
                CGEventSourceCounterForEventType(HID_SYSTEM_STATE, KEY_DOWN),
            )
        };
        Some(Sample {
            target_down: flags & bit != 0,
            other_modifier: flags & ALL & !bit != 0 || flags & FN != 0,
            key_activity: u64::from(counter),
        })
    }
}

#[cfg(windows)]
mod platform {
    use super::{ModifierKey, Sample};

    #[link(name = "user32")]
    extern "system" {
        fn GetAsyncKeyState(v_key: i32) -> i16;
    }

    const MODIFIERS: [i32; 8] = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0x5B, 0x5C];
    /// Mouse buttons, generic Shift/Ctrl/Alt aliases and lock keys — none of
    /// them are "typing another key".
    const IGNORED: [i32; 11] = [
        0x01, 0x02, 0x04, 0x05, 0x06, 0x10, 0x11, 0x12, 0x14, 0x90, 0x91,
    ];

    fn down(vk: i32) -> bool {
        // SAFETY: GetAsyncKeyState is a stateless query.
        unsafe { GetAsyncKeyState(vk) as u16 & 0x8000 != 0 }
    }

    pub fn sample(key: ModifierKey) -> Option<Sample> {
        let vk = match key {
            ModifierKey::RightCommand => return None,
            ModifierKey::RightOption => 0xA5,
            ModifierKey::RightControl => 0xA3,
            ModifierKey::RightShift => 0xA1,
        };
        let other_modifier = MODIFIERS.iter().any(|&m| m != vk && down(m));
        let other_key = (0x01..=0xFE)
            .filter(|vk| !MODIFIERS.contains(vk) && !IGNORED.contains(vk))
            .any(down);
        Some(Sample {
            target_down: down(vk),
            other_modifier,
            key_activity: u64::from(other_key),
        })
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
mod platform {
    use super::{ModifierKey, Sample};

    pub fn sample(_key: ModifierKey) -> Option<Sample> {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(base: Instant, ms: u64) -> Instant {
        base + Duration::from_millis(ms)
    }

    fn s(target_down: bool, other_modifier: bool, key_activity: u64) -> Sample {
        Sample {
            target_down,
            other_modifier,
            key_activity,
        }
    }

    #[test]
    fn lone_hold_presses_after_delay_and_releases() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        assert_eq!(d.step(s(true, false, 7), at(t, 0)), None);
        assert_eq!(d.step(s(true, false, 7), at(t, 100)), None);
        assert_eq!(d.step(s(true, false, 7), at(t, 200)), Some(true));
        assert_eq!(d.step(s(true, false, 7), at(t, 900)), None);
        assert_eq!(d.step(s(false, false, 7), at(t, 920)), Some(false));
    }

    #[test]
    fn quick_tap_never_fires() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        d.step(s(true, false, 0), at(t, 0));
        assert_eq!(d.step(s(false, false, 0), at(t, 100)), None);
        assert_eq!(d.step(s(false, false, 0), at(t, 400)), None);
    }

    #[test]
    fn combo_keystroke_blocks_until_release() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        d.step(s(true, false, 3), at(t, 0));
        // Right ⌘+C: the key-down counter moves inside the delay.
        assert_eq!(d.step(s(true, false, 4), at(t, 80)), None);
        assert_eq!(d.step(s(true, false, 4), at(t, 600)), None);
        assert_eq!(d.step(s(false, false, 4), at(t, 650)), None);
        // A later lone hold works again.
        d.step(s(true, false, 4), at(t, 700));
        assert_eq!(d.step(s(true, false, 4), at(t, 900)), Some(true));
    }

    #[test]
    fn other_modifier_blocks_whether_first_or_during_delay() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        d.step(s(true, true, 0), at(t, 0));
        assert_eq!(d.step(s(true, false, 0), at(t, 400)), None);
        d.step(s(false, false, 0), at(t, 450));
        d.step(s(true, false, 0), at(t, 500));
        assert_eq!(d.step(s(true, true, 0), at(t, 550)), None);
        assert_eq!(d.step(s(true, false, 0), at(t, 900)), None);
    }

    #[test]
    fn typing_after_activation_keeps_the_hold() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        d.step(s(true, false, 0), at(t, 0));
        assert_eq!(d.step(s(true, false, 0), at(t, 200)), Some(true));
        assert_eq!(d.step(s(true, true, 5), at(t, 400)), None);
        assert_eq!(d.step(s(false, false, 5), at(t, 500)), Some(false));
    }

    #[test]
    fn reset_reports_an_active_hold() {
        let t = Instant::now();
        let mut d = HoldDetector::default();
        d.step(s(true, false, 0), at(t, 0));
        d.step(s(true, false, 0), at(t, 200));
        assert!(d.reset());
        assert!(!d.reset());
    }

    #[test]
    fn tokens_parse_and_gate_by_platform() {
        assert_eq!(
            ModifierKey::parse("RightCommand"),
            Some(ModifierKey::RightCommand)
        );
        assert_eq!(
            ModifierKey::parse("RightAlt"),
            Some(ModifierKey::RightOption)
        );
        assert_eq!(ModifierKey::parse("F7"), None);
        assert_eq!(ModifierKey::parse("Control+V"), None);
        assert_eq!(
            ModifierKey::RightCommand.supported(),
            cfg!(target_os = "macos")
        );
    }
}
