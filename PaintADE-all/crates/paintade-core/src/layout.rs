//! Pure canvas geometry and project visibility policies shared by the desktop.

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AutoArrangeMode {
    Manual,
    NewCards,
    Automatic,
}

impl AutoArrangeMode {
    pub fn resolve(raw: Option<&str>) -> Self {
        match raw.unwrap_or_default() {
            "newCards" | "new_cards" => Self::NewCards,
            "automatic" => Self::Automatic,
            _ => Self::Manual,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Manual => "manual",
            Self::NewCards => "newCards",
            Self::Automatic => "automatic",
        }
    }
}

pub struct SpawnWorkspace;
impl SpawnWorkspace {
    pub fn resolve(source: Option<&str>, current: Option<&str>) -> Option<String> {
        source
            .map(str::to_owned)
            .or_else(|| current.map(str::to_owned))
    }
}

pub struct ProjectWindowScope;
impl ProjectWindowScope {
    pub fn is_visible(workspace: Option<&str>, current: Option<&str>) -> bool {
        match current {
            None => true,
            Some(current) => workspace.is_some_and(|workspace| {
                // A card spawned into a managed git worktree keeps its parent
                // project page: strip the `/.paintade/worktrees/<slug>`
                // suffix before comparing (projectScope.ts mirrors this).
                normalize(crate::worktree::scope_path(workspace))
                    == normalize(crate::worktree::scope_path(current))
            }),
        }
    }
}
fn normalize(path: &str) -> String {
    std::fs::canonicalize(path)
        .unwrap_or_else(|_| std::path::PathBuf::from(path))
        .to_string_lossy()
        .to_lowercase()
}

/// Minimum card footprint — Swift `minWindowSize` (`Windows.swift`).
pub const MIN_WINDOW_WIDTH: f64 = 380.0;
pub const MIN_WINDOW_HEIGHT: f64 = 260.0;

pub struct WindowLayout;
impl WindowLayout {
    pub fn frames(agent_count: usize, browser_count: usize, canvas: Rect, gap: f64) -> Vec<Rect> {
        Self::frames_count(agent_count.saturating_add(browser_count), canvas, gap)
    }
    pub fn frames_count(count: usize, canvas: Rect, gap: f64) -> Vec<Rect> {
        if count == 0 {
            return Vec::new();
        }
        let gap = gap.max(0.0);
        // NSRect.integral rounds outward to whole points, like Swift.
        let rect = |x: f64, y: f64, width: f64, height: f64| Rect {
            x: x.floor(),
            y: y.floor(),
            width: ((x + width).ceil() - x.floor()).max(1.0),
            height: ((y + height).ceil() - y.floor()).max(1.0),
        };
        match count {
            1 => {
                let width = (canvas.width * 0.56)
                    .max(MIN_WINDOW_WIDTH)
                    .min(canvas.width);
                let height = (canvas.height * 0.62)
                    .max(MIN_WINDOW_HEIGHT)
                    .min(canvas.height);
                vec![rect(
                    canvas.x + (canvas.width - width) / 2.0,
                    canvas.y + (canvas.height - height) / 2.0,
                    width,
                    height,
                )]
            }
            2 => {
                let half_width = (canvas.width - gap) / 2.0;
                let width = (half_width * 0.94).min((canvas.width * 0.42).max(MIN_WINDOW_WIDTH));
                let height =
                    ((canvas.height * 0.64).max(MIN_WINDOW_HEIGHT)).min(canvas.height * 0.72);
                let x = canvas.x + (canvas.width - (width * 2.0 + gap)).max(0.0) / 2.0;
                let y = canvas.y + (canvas.height - height).max(0.0) / 2.0;
                vec![
                    rect(x, y, width, height),
                    rect(x + width + gap, y, width, height),
                ]
            }
            3 => {
                let inset = (gap * 0.5).max(8.0);
                let u = Rect {
                    x: canvas.x + inset,
                    y: canvas.y + inset,
                    width: (canvas.width - 2.0 * inset).max(1.0),
                    height: (canvas.height - 2.0 * inset).max(1.0),
                };
                let primary = (u.width - gap) * 0.54;
                let side = u.width - primary - gap;
                let h = (u.height - gap) / 2.0;
                vec![
                    rect(u.x, u.y, primary, u.height),
                    rect(u.x + primary + gap, u.y + h + gap, side, h),
                    rect(u.x + primary + gap, u.y, side, h),
                ]
            }
            4 => {
                let inset = (gap * 0.5).max(8.0);
                let u = Rect {
                    x: canvas.x + inset,
                    y: canvas.y + inset,
                    width: (canvas.width - 2.0 * inset).max(1.0),
                    height: (canvas.height - 2.0 * inset).max(1.0),
                };
                let w = (u.width - gap) / 2.0;
                let h = (u.height - gap) / 2.0;
                vec![
                    rect(u.x, u.y + h + gap, w, h),
                    rect(u.x + w + gap, u.y + h + gap, w, h),
                    rect(u.x, u.y, w, h),
                    rect(u.x + w + gap, u.y, w, h),
                ]
            }
            _ => {
                let cols = (count as f64).sqrt().ceil() as usize;
                let rows = count.div_ceil(cols);
                let inset = (gap * 0.4).max(6.0);
                let u = Rect {
                    x: canvas.x + inset,
                    y: canvas.y + inset,
                    width: (canvas.width - 2.0 * inset).max(1.0),
                    height: (canvas.height - 2.0 * inset).max(1.0),
                };
                let w = (u.width - gap * (cols - 1) as f64) / cols as f64;
                let h = (u.height - gap * (rows - 1) as f64) / rows as f64;
                (0..count)
                    .map(|i| {
                        let row = i / cols;
                        let col = i % cols;
                        rect(
                            u.x + col as f64 * (w + gap),
                            u.y + u.height - (row + 1) as f64 * h - row as f64 * gap,
                            w,
                            h,
                        )
                    })
                    .collect()
            }
        }
    }
}

pub struct FocusLayout;
impl FocusLayout {
    pub fn frames(count: usize, canvas: Rect, gap: f64) -> Vec<Rect> {
        if count == 0 {
            return Vec::new();
        }
        let inset = 22.0;
        let u = Rect {
            x: canvas.x + inset,
            y: canvas.y + inset,
            width: (canvas.width - 2.0 * inset).max(1.0),
            height: (canvas.height - 2.0 * inset).max(1.0),
        };
        if count == 1 {
            let width = (u.width * 0.76).max(MIN_WINDOW_WIDTH).min(u.width);
            let height = (u.height * 0.88).max(MIN_WINDOW_HEIGHT).min(u.height);
            return vec![Rect {
                x: u.x + (u.width - width) / 2.0,
                y: u.y + (u.height - height) / 2.0,
                width,
                height,
            }];
        }
        let rail = (u.width * 0.22)
            .clamp(236.0, 320.0)
            .min((u.width - gap - 160.0).max(1.0));
        let primary = (u.width - rail - gap).max(1.0);
        let mut result = vec![Rect {
            x: u.x,
            y: u.y,
            width: primary,
            height: u.height,
        }];
        let row_gap = (gap * 0.35).clamp(2.0, 8.0);
        let h = ((u.height - row_gap * (count - 2) as f64) / (count - 1) as f64).max(1.0);
        for i in 0..count - 1 {
            result.push(Rect {
                x: u.x + primary + gap,
                y: u.y + u.height - (i + 1) as f64 * h - i as f64 * row_gap,
                width: rail,
                height: h,
            });
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mixed_layout_has_all_slots() {
        let f = WindowLayout::frames(
            2,
            1,
            Rect {
                x: 0.0,
                y: 0.0,
                width: 1200.0,
                height: 800.0,
            },
            20.0,
        );
        assert_eq!(f.len(), 3);
        assert!(f.iter().all(|r| r.width > 0.0 && r.height > 0.0));
    }
    #[test]
    fn project_scope_matches_only_selected_project() {
        assert!(ProjectWindowScope::is_visible(
            Some("/tmp/a"),
            Some("/tmp/a")
        ));
        assert!(!ProjectWindowScope::is_visible(
            Some("/tmp/a"),
            Some("/tmp/b")
        ));
        assert!(!ProjectWindowScope::is_visible(None, Some("/tmp/b")));
    }
    #[test]
    fn project_scope_keeps_worktree_cards_on_parent_project() {
        // A managed worktree under <repo>/.paintade/worktrees scopes to the
        // repo root — the card stays visible on the parent project page.
        assert!(ProjectWindowScope::is_visible(
            Some("/tmp/a/.paintade/worktrees/keno"),
            Some("/tmp/a")
        ));
        // …but never leaks onto a different project.
        assert!(!ProjectWindowScope::is_visible(
            Some("/tmp/a/.paintade/worktrees/keno"),
            Some("/tmp/b")
        ));
    }
    #[test]
    fn single_card_floors_at_min_window_size() {
        // Swift: min(canvas, max(minWindowSize, share)) — a small canvas must
        // not shrink the only card below 380×260.
        let f = WindowLayout::frames_count(
            1,
            Rect {
                x: 0.0,
                y: 0.0,
                width: 640.0,
                height: 400.0,
            },
            20.0,
        );
        assert_eq!(f.len(), 1);
        assert!(f[0].width >= MIN_WINDOW_WIDTH);
        assert!(f[0].height >= MIN_WINDOW_HEIGHT);
        assert!(f[0].width <= 640.0 && f[0].height <= 400.0);
    }
    #[test]
    fn two_tiles_match_swift_share() {
        // Swift: tileH = min(max(260, 0.64·h), 0.72·h) — not a flat 0.72.
        let canvas = Rect {
            x: 0.0,
            y: 0.0,
            width: 1400.0,
            height: 900.0,
        };
        let f = WindowLayout::frames_count(2, canvas, 20.0);
        assert_eq!(f.len(), 2);
        let expected_h = (900.0_f64 * 0.64).clamp(MIN_WINDOW_HEIGHT, 900.0 * 0.72);
        assert!((f[0].height - expected_h).abs() <= 1.0);
        assert_eq!(f[0].height, f[1].height);
        // Centered pair with one gap between.
        let total = f[0].width * 2.0 + 20.0;
        assert!((f[0].x - (1400.0 - total) / 2.0).abs() <= 1.0);
    }
    #[test]
    fn focus_primary_is_dominant() {
        let f = FocusLayout::frames(
            3,
            Rect {
                x: 0.0,
                y: 0.0,
                width: 1200.0,
                height: 800.0,
            },
            18.0,
        );
        assert!(f[0].width > f[1].width);
    }
}
