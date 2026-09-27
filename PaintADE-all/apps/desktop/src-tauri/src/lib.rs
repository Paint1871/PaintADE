mod acp_host;
mod holdkey;
mod host;
mod mcp;
mod pty_host;
mod voice;

use host::{
    agenda_next, agent_activities, agent_close, agent_diff_text, agent_diffs, agent_progress,
    agent_rename, agent_restart, agent_spawn, arrange_now, browser_layout_update,
    browser_view_hide, browser_view_history, browser_view_navigate, browser_view_reload,
    browser_view_sync, canvas_viewport, close_browser, config_get, config_set, confirm_answer,
    confirm_no, confirm_yes, editor_close, editor_layout_update, editor_load, editor_open,
    editor_write, exit_focus, export_transcript, focus_agent, focus_browser, layout_update,
    media_control, media_now_playing, media_open_player, media_watch, memory_write, onboarding_set,
    onboarding_state, peer_broadcast, peer_send_user, preview_open, project_create, project_forget,
    project_list, project_open, project_select, provider_probe, pty_platform, pty_resize,
    pty_scrollback, pty_write, reveal_workspace, voice_dictate_bind, voice_dictate_start,
    voice_dictate_stop, voice_hotkeys_suspend, voice_key_clear, voice_key_set, voice_ptt_bind,
    voice_speak, voice_start, voice_status, voice_stop, wallpaper_data, wallpaper_import,
    workspace_snapshot, worktree_merge, worktree_prune, DesktopHost,
};
use tauri::Manager;

fn linked_crates() -> [&'static str; 4] {
    [
        paintade_core::name(),
        paintade_pty::name(),
        paintade_bridge::name(),
        paintade_acp::name(),
    ]
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let _ = linked_crates();
    tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_notification::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        // Hold keys are bound with per-shortcut handlers in
        // `voice_ptt_bind`/`voice_dictate_bind` — the plugin invokes a
        // registered shortcut's handler AND the builder-level global one,
        // so a global handler here would double-emit `voice:ptt` and could
        // not tell the two keys apart.
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .invoke_handler(tauri::generate_handler![
            agent_spawn,
            agent_close,
            agent_activities,
            agent_diffs,
            agent_progress,
            worktree_prune,
            worktree_merge,
            agent_diff_text,
            agent_restart,
            peer_broadcast,
            agent_rename,
            export_transcript,
            workspace_snapshot,
            peer_send_user,
            memory_write,
            confirm_yes,
            confirm_no,
            confirm_answer,
            pty_write,
            pty_resize,
            pty_scrollback,
            pty_platform,
            config_get,
            config_set,
            onboarding_state,
            onboarding_set,
            project_list,
            project_create,
            project_select,
            project_open,
            project_forget,
            arrange_now,
            canvas_viewport,
            layout_update,
            browser_layout_update,
            focus_agent,
            focus_browser,
            exit_focus,
            reveal_workspace,
            close_browser,
            editor_open,
            editor_write,
            editor_load,
            editor_close,
            editor_layout_update,
            preview_open,
            browser_view_sync,
            browser_view_hide,
            browser_view_navigate,
            browser_view_history,
            browser_view_reload,
            provider_probe,
            wallpaper_import,
            wallpaper_data,
            media_now_playing,
            media_control,
            media_open_player,
            media_watch,
            agenda_next,
            voice_ptt_bind,
            voice_dictate_bind,
            voice_hotkeys_suspend,
            voice_key_set,
            voice_key_clear,
            voice_dictate_start,
            voice_dictate_stop,
            voice_status,
            voice_start,
            voice_stop,
            voice_speak,
        ])
        .setup(|app| {
            let host = DesktopHost::new().map_err(Box::<dyn std::error::Error>::from)?;
            app.manage(host.clone());
            host.initialize(app.handle().clone())
                .map_err(Box::<dyn std::error::Error>::from)?;
            if let Some(window) = app.get_webview_window("main") {
                // macOS keeps native chrome (overlay titlebar + traffic
                // lights). On Windows/Linux the title bar renders white
                // and its menu row ignores dark mode, so those builds
                // strip decorations and the DOM titlebar takes over —
                // the canvas runs edge to edge.
                #[cfg(not(target_os = "macos"))]
                let _ = window.set_decorations(false);
                let _ = window.show();
            }
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|app, event| {
            if let tauri::RunEvent::Exit = event {
                let host = app.state::<DesktopHost>();
                host.release_mcp_leases();
                host.close_all_browser_views();
            }
        });
}

#[cfg(test)]
mod tests {
    #[test]
    fn links_workspace_crates() {
        assert_eq!(
            super::linked_crates(),
            [
                "paintade-core",
                "paintade-pty",
                "paintade-bridge",
                "paintade-acp"
            ]
        );
    }
}
