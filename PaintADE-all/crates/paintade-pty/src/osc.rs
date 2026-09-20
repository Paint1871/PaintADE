//! OSC (`ESC ]`) interception — the provider-agnostic notification channel.
//!
//! xterm.js silently consumes OSC sequences it does not implement, so the
//! host scans the PTY byte stream itself: `printf '\e]9;done\a'` or
//! `printf '\e]777;notify;Build;all tests passed\e\\'` raises a PaintADE
//! notification. The raw bytes still pass through to the terminal
//! untouched — this is a tap on the stream, not a filter.

/// Longest sequence accepted before it is dropped as malformed — guards
/// against unbounded buffering on a runaway `ESC ]` with no terminator.
const MAX_SEQUENCE: usize = 4096;
/// Payload cap per title/body field reaching notifications and the inbox.
const MAX_TEXT: usize = 200;

/// A notification or progress request parsed from the output stream.
/// Payload text is sanitized (control characters stripped, length capped)
/// — it is untrusted terminal content.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OscEvent {
    /// `OSC 9` / `OSC 777 notify`. Title is empty for plain `OSC 9`.
    Notify { title: String, body: String },
    /// `OSC 9;4;state;progress` (ConEmu/Windows Terminal progress).
    Progress { state: u8, progress: u8 },
}

#[derive(Debug, Default)]
enum State {
    #[default]
    Ground,
    /// Saw ESC — if `]` follows, an OSC sequence starts.
    Esc,
    /// Inside `ESC ] …`, accumulating until BEL or ST.
    Osc,
    /// Saw ESC inside OSC — `\` terminates (ST), `]` restarts.
    OscEsc,
}

/// Stateful, split-safe scanner: sequences may span arbitrary chunk
/// boundaries because PTY reads do not align to escape sequences.
#[derive(Debug, Default)]
pub struct OscScanner {
    state: State,
    buf: Vec<u8>,
}

impl OscScanner {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feed one output chunk; returns every complete event found in it.
    pub fn feed(&mut self, data: &[u8]) -> Vec<OscEvent> {
        let mut events = Vec::new();
        for &byte in data {
            match self.state {
                State::Ground => {
                    if byte == 0x1b {
                        self.state = State::Esc;
                    }
                }
                State::Esc => match byte {
                    b']' => {
                        self.state = State::Osc;
                        self.buf.clear();
                    }
                    0x1b => {}
                    _ => self.state = State::Ground,
                },
                State::Osc => match byte {
                    0x07 => self.finish(&mut events),
                    0x1b => self.state = State::OscEsc,
                    _ => {
                        self.buf.push(byte);
                        if self.buf.len() > MAX_SEQUENCE {
                            self.state = State::Ground;
                            self.buf.clear();
                        }
                    }
                },
                State::OscEsc => match byte {
                    b'\\' => self.finish(&mut events),
                    b']' => {
                        self.state = State::Osc;
                        self.buf.clear();
                    }
                    0x1b => {}
                    _ => self.state = State::Ground,
                },
            }
        }
        events
    }

    fn finish(&mut self, events: &mut Vec<OscEvent>) {
        self.state = State::Ground;
        if let Some(event) = parse(&self.buf) {
            events.push(event);
        }
        self.buf.clear();
    }
}

fn parse(buf: &[u8]) -> Option<OscEvent> {
    let text = String::from_utf8_lossy(buf);
    let (code, rest) = text.split_once(';')?;
    match code {
        "9" => {
            // `OSC 9;4;st;pr` is a progress report, not a notification.
            if let Some(progress) = rest.strip_prefix("4;") {
                let mut fields = progress.split(';');
                let state = fields.next()?.parse().ok()?;
                let progress = fields.next().unwrap_or("0").parse().ok()?;
                Some(OscEvent::Progress { state, progress })
            } else {
                Some(OscEvent::Notify {
                    title: String::new(),
                    body: sanitize(rest),
                })
            }
        }
        "777" => {
            let (verb, rest) = rest.split_once(';').unwrap_or((rest, ""));
            if verb != "notify" {
                return None;
            }
            let (title, body) = rest.split_once(';').unwrap_or((rest, ""));
            Some(OscEvent::Notify {
                title: sanitize(title),
                body: sanitize(body),
            })
        }
        _ => None,
    }
}

/// Terminal output is untrusted: drop control characters and cap length
/// before it can reach an OS notification or the inbox.
fn sanitize(text: &str) -> String {
    text.chars()
        .filter(|c| !c.is_control())
        .take(MAX_TEXT)
        .collect::<String>()
        .trim()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan(chunks: &[&[u8]]) -> Vec<OscEvent> {
        let mut scanner = OscScanner::new();
        chunks
            .iter()
            .flat_map(|chunk| scanner.feed(chunk))
            .collect()
    }

    #[test]
    fn osc9_notify_bel() {
        assert_eq!(
            scan(&[b"\x1b]9;build finished\x07"]),
            vec![OscEvent::Notify {
                title: String::new(),
                body: "build finished".into()
            }]
        );
    }

    #[test]
    fn osc777_notify_st() {
        assert_eq!(
            scan(&[b"\x1b]777;notify;Tests;42 passed\x1b\\"]),
            vec![OscEvent::Notify {
                title: "Tests".into(),
                body: "42 passed".into()
            }]
        );
    }

    #[test]
    fn sequence_split_across_feeds() {
        assert_eq!(
            scan(&[b"plain \x1b]77", b"7;notify;Ti", b"tle;bo", b"dy\x07"]),
            vec![OscEvent::Notify {
                title: "Title".into(),
                body: "body".into()
            }]
        );
    }

    #[test]
    fn osc9_progress() {
        assert_eq!(
            scan(&[b"\x1b]9;4;3;55\x07"]),
            vec![OscEvent::Progress {
                state: 3,
                progress: 55
            }]
        );
    }

    #[test]
    fn non_notify_777_and_unknown_codes_ignored() {
        assert!(scan(&[b"\x1b]777;set-icon;foo\x07"]).is_empty());
        assert!(scan(&[b"\x1b]0;window title\x07"]).is_empty());
        assert!(scan(&[b"\x1b]8;;https://example.com\x07link\x1b]8;;\x07"]).is_empty());
    }

    #[test]
    fn surrounding_stream_untouched() {
        // CSI and plain text around an OSC must not break detection.
        assert_eq!(
            scan(&[b"\x1b[31mred \x1b]9;ping\x07 done\x1b[0m"]),
            vec![OscEvent::Notify {
                title: String::new(),
                body: "ping".into()
            }]
        );
    }

    #[test]
    fn controls_and_length_sanitized() {
        let events = scan(&[b"\x1b]9;first\nsecond\t\x07"]);
        assert_eq!(
            events,
            vec![OscEvent::Notify {
                title: String::new(),
                body: "firstsecond".into()
            }]
        );
        let long = format!("\x1b]9;{}\x07", "x".repeat(500));
        let body = match scan(&[long.as_bytes()]).as_slice() {
            [OscEvent::Notify { body, .. }] => body.clone(),
            other => panic!("unexpected {other:?}"),
        };
        assert_eq!(body.len(), MAX_TEXT);
    }

    #[test]
    fn unterminated_oversize_dropped() {
        let mut scanner = OscScanner::new();
        let mut payload = b"\x1b]9;".to_vec();
        payload.extend(std::iter::repeat(b'x').take(MAX_SEQUENCE + 10));
        assert!(scanner.feed(&payload).is_empty());
        // Recovery: a later well-formed sequence still parses.
        assert_eq!(
            scanner.feed(b"\x1b]9;ok\x07"),
            vec![OscEvent::Notify {
                title: String::new(),
                body: "ok".into()
            }]
        );
    }

    #[test]
    fn esc_restart_inside_sequence() {
        assert_eq!(
            scan(&[b"\x1b]9;abandoned\x1b]9;real\x07"]),
            vec![OscEvent::Notify {
                title: String::new(),
                body: "real".into()
            }]
        );
    }
}
