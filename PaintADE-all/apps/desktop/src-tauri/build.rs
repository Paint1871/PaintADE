fn main() {
    let msvc_target = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows")
        && std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc");

    if !msvc_target {
        tauri_build::build();
        return;
    }

    // `tauri-build` embeds the Common-Controls v6 manifest as a resource that
    // only the app binary links. Test harnesses pull in the same dependency
    // chain — `rfd` imports `comctl32!TaskDialogIndirect`, which the v5
    // assembly does not export — so they die at load time with
    // `STATUS_ENTRYPOINT_NOT_FOUND`. Embedding the manifest through the linker
    // instead applies it to every binary of this package, tests included.
    let manifest =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("windows-app-manifest.xml");

    tauri_build::try_build(
        tauri_build::Attributes::new()
            .windows_attributes(tauri_build::WindowsAttributes::new_without_app_manifest()),
    )
    .expect("failed to run tauri-build");

    println!("cargo:rerun-if-changed=windows-app-manifest.xml");
    println!("cargo:rustc-link-arg=/MANIFEST:EMBED");
    println!("cargo:rustc-link-arg=/MANIFESTINPUT:{}", manifest.display());
}
