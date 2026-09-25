//! Provider argv and the Unix `exec` handoff line.

/// Known provider IDs and the binary they exec as PTY root.
pub const PROVIDER_COMMANDS: &[(&str, &str)] = &[
    ("codex", "codex"),
    ("claude", "claude"),
    ("gemini", "agy"),
    ("grok", "grok"),
    ("qwen", "qwen"),
    ("opencode", "opencode"),
    ("devin", "devin"),
];

/// Resolve the launch binary for a provider card. Plain terminals have none.
pub fn provider_command(provider_id: &str) -> Option<&'static str> {
    let id = provider_id.trim();
    if id.is_empty() || id.eq_ignore_ascii_case("terminal") {
        return None;
    }
    PROVIDER_COMMANDS
        .iter()
        .find(|(key, _)| key.eq_ignore_ascii_case(id))
        .map(|(_, command)| *command)
}

/// Replace the bootstrap shell with the provider once the shell has handed
/// off the PTY. Empty or whitespace-only commands are returned unchanged so
/// the host does not invent an `exec`.
pub fn command_for_pty(command: Option<&str>) -> Option<String> {
    match command {
        None => None,
        Some(command) if command.trim().is_empty() => Some(command.to_string()),
        Some(command) if cfg!(windows) => Some(command.to_string()),
        Some(command) => Some(format!("exec {command}")),
    }
}

/// First whitespace-separated token of a launch command, used as the missing-
/// CLI detector token.
pub fn command_token(command: &str) -> Option<&str> {
    command
        .split_whitespace()
        .next()
        .filter(|token| !token.is_empty())
}

/// POSIX single-quote one token — `shellQuote` parity.
fn shell_quote(token: &str) -> String {
    format!("'{}'", token.replace('\'', "'\"'\"'"))
}

/// Windows provider resolution helpers. `portable-pty` performs a PATHEXT
/// search for the spawn target, but `CreateProcessW` cannot execute `.cmd`/
/// `.bat` shims — which is how npm installs most provider CLIs. When the
/// resolved program is a batch file the spawn goes through `cmd.exe /c`
/// instead. Compiled on non-Windows test builds too so the pure logic is
/// exercised cross-platform.
#[cfg(any(windows, test))]
pub mod windows_spawn {
    use std::path::{Path, PathBuf};

    /// Fallback extension list when `PATHEXT` is absent — the OS default
    /// search order.
    const DEFAULT_PATHEXT: &[&str] = &[".COM", ".EXE", ".BAT", ".CMD"];

    /// Resolve a bare program name against `PATH` directories using the
    /// `PATHEXT` list, mirroring the shell's lookup order. A program that is
    /// already a path is returned only when it exists.
    pub fn resolve_program(
        program: &str,
        path_env: Option<&str>,
        pathext: Option<&str>,
    ) -> Option<PathBuf> {
        if program.trim().is_empty() {
            return None;
        }
        let has_separator = program.contains(['\\', '/', ':']);
        if has_separator {
            let candidate = PathBuf::from(program);
            return candidate.is_file().then_some(candidate);
        }
        let path_env = path_env?;
        let extensions: Vec<String> = pathext
            .map(|value| {
                value
                    .split(';')
                    .map(str::trim)
                    .filter(|ext| !ext.is_empty())
                    .map(|ext| {
                        if ext.starts_with('.') {
                            ext.to_string()
                        } else {
                            format!(".{ext}")
                        }
                    })
                    .collect::<Vec<_>>()
            })
            .filter(|exts: &Vec<String>| !exts.is_empty())
            .unwrap_or_else(|| DEFAULT_PATHEXT.iter().map(|ext| ext.to_string()).collect());
        let has_extension = Path::new(program).extension().is_some();
        for dir in path_env
            .split(';')
            .map(str::trim)
            .filter(|dir| !dir.is_empty())
        {
            let dir = Path::new(dir);
            let exact = dir.join(program);
            if exact.is_file() {
                return Some(exact);
            }
            if has_extension {
                continue;
            }
            for ext in &extensions {
                let candidate = dir.join(format!("{program}{ext}"));
                if candidate.is_file() {
                    return Some(candidate);
                }
            }
        }
        None
    }

    /// True when `path` needs `cmd.exe` as its interpreter — `CreateProcess`
    /// cannot run batch files directly.
    pub fn needs_cmd_shim(path: &Path) -> bool {
        path.extension()
            .and_then(|ext| ext.to_str())
            .map(|ext| ext.eq_ignore_ascii_case("cmd") || ext.eq_ignore_ascii_case("bat"))
            .unwrap_or(false)
    }

    /// Build the single `cmd /c` argument: every token is double-quoted
    /// (embedded quotes double up, the cmd convention) and the whole line is
    /// wrapped in one outer quote pair — `/s` then keeps the inner quoting
    /// verbatim for the batch interpreter.
    pub fn cmd_shim_line(program: &Path, args: &[String]) -> String {
        let quote = |token: &str| -> String { format!("\"{}\"", token.replace('"', "\"\"")) };
        let mut line = quote(&program.to_string_lossy());
        for arg in args {
            line.push(' ');
            line.push_str(&quote(arg));
        }
        format!("\"{line}\"")
    }
}

/// Render a provider argv as the line the Unix handoff types after `exec`.
/// Tokens that are unambiguous under shell rules stay bare so the terminal
/// echo and missing-CLI detection keep working; anything else is single-
/// quoted. Windows never parses this — it spawns the argv directly.
pub fn shell_join(argv: &[String]) -> String {
    argv.iter()
        .map(|token| {
            if !token.is_empty()
                && token
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_./:=@%+".contains(c))
            {
                token.clone()
            } else {
                shell_quote(token)
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gemini_execs_agy() {
        assert_eq!(provider_command("gemini"), Some("agy"));
        assert_eq!(provider_command("terminal"), None);
        assert_eq!(provider_command(""), None);
        assert_eq!(provider_command("codex"), Some("codex"));
        assert_eq!(provider_command("devin"), Some("devin"));
    }

    #[cfg(not(windows))]
    #[test]
    fn pty_handoff_prefixes_exec() {
        assert_eq!(
            command_for_pty(Some("codex --help")),
            Some("exec codex --help".to_string())
        );
        assert_eq!(command_for_pty(None), None);
        assert_eq!(command_for_pty(Some("  ")), Some("  ".to_string()));
    }

    #[cfg(windows)]
    #[test]
    fn conpty_handoff_does_not_send_posix_exec() {
        assert_eq!(
            command_for_pty(Some("codex --help")),
            Some("codex --help".to_string())
        );
    }

    #[test]
    fn shell_join_quotes_only_ambiguous_tokens() {
        assert_eq!(
            shell_join(&["codex".to_string(), "--auto".to_string()]),
            "codex --auto"
        );
        assert_eq!(
            shell_join(&[
                "claude".to_string(),
                "--mcp-config".to_string(),
                "/tmp/paintade/claude-session.json".to_string()
            ]),
            "claude --mcp-config /tmp/paintade/claude-session.json"
        );
        assert_eq!(
            shell_join(&[
                "claude".to_string(),
                "--mcp-config".to_string(),
                "/tmp/paintade dir/claude-session.json".to_string()
            ]),
            "claude --mcp-config '/tmp/paintade dir/claude-session.json'"
        );
        // TOML `-c` expressions keep their spaces and quotes intact.
        assert_eq!(
            shell_join(&[
                "codex".to_string(),
                "-c".to_string(),
                "mcp_servers.paintade.command = \"paintade-mcp\"".to_string()
            ]),
            "codex -c 'mcp_servers.paintade.command = \"paintade-mcp\"'"
        );
        assert_eq!(
            shell_join(&["codex".to_string(), "it's".to_string()]),
            "codex 'it'\"'\"'s'"
        );
    }

    mod windows_spawn_tests {
        use super::windows_spawn::*;
        use std::io::Write;

        fn dir_with(files: &[&str]) -> (tempfile::TempDir, String) {
            let dir = tempfile::tempdir().unwrap();
            for name in files {
                let path = dir.path().join(name);
                let mut file = std::fs::File::create(&path).unwrap();
                file.write_all(b"REM shim").unwrap();
            }
            let path = dir.path().display().to_string();
            (dir, path)
        }

        #[test]
        fn pathext_resolves_cmd_shims_and_exes() {
            let (dir, path) = dir_with(&["codex.cmd", "claude.exe", "qwen"]);
            // Lowercase PATHEXT keeps the assertion meaningful on
            // case-sensitive filesystems (Linux CI).
            let pathext = Some(".com;.exe;.bat;.cmd");
            let path = Some(path.as_str());
            assert_eq!(
                resolve_program("codex", path, pathext)
                    .unwrap()
                    .file_name()
                    .unwrap(),
                "codex.cmd"
            );
            assert_eq!(
                resolve_program("claude", path, pathext)
                    .unwrap()
                    .file_name()
                    .unwrap(),
                "claude.exe"
            );
            // Bare extensionless files resolve too — PATHEXT is the fallback.
            assert_eq!(
                resolve_program("qwen", path, pathext)
                    .unwrap()
                    .file_name()
                    .unwrap(),
                "qwen"
            );
            assert!(resolve_program("missing", path, pathext).is_none());
            drop(dir);
        }

        #[test]
        fn explicit_paths_resolve_directly() {
            let (dir, _) = dir_with(&["provider.cmd"]);
            let full = dir.path().join("provider.cmd");
            assert_eq!(
                resolve_program(&full.display().to_string(), None, None).unwrap(),
                full
            );
            assert!(resolve_program("C:\\missing\\x.cmd", None, None).is_none());
        }

        #[test]
        fn batch_extensions_need_the_cmd_shim() {
            assert!(needs_cmd_shim(std::path::Path::new("codex.cmd")));
            assert!(needs_cmd_shim(std::path::Path::new("setup.BAT")));
            assert!(!needs_cmd_shim(std::path::Path::new("codex.exe")));
            assert!(!needs_cmd_shim(std::path::Path::new("codex")));
        }

        #[test]
        fn shim_line_quotes_everything_and_doubles_inner_quotes() {
            let line = cmd_shim_line(
                std::path::Path::new("C:\\tools\\codex.cmd"),
                &[
                    "-c".to_string(),
                    "mcp_servers.paintade.command = \"paintade-mcp\"".to_string(),
                ],
            );
            assert_eq!(
                line,
                "\"\"C:\\tools\\codex.cmd\" \"-c\" \"mcp_servers.paintade.command = \"\"paintade-mcp\"\"\"\""
            );
        }
    }
}
