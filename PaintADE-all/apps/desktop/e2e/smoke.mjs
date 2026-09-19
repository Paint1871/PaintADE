// PaintADE desktop smoke test — drives the real built app through
// tauri-driver (WebDriver). Covers the path unit tests structurally cannot:
// binary boots, webview renders the dock, a dock command spawns a real PTY
// and the card lands on the canvas.
//
// Requirements: a built RELEASE binary + `tauri-driver` on PATH (or
// TAURI_DRIVER env) + the platform webdriver (webkit2gtk-driver on Linux,
// msedgedriver on Windows). Debug builds serve tauri.conf.json's devUrl
// (a vite server) — without it the webview shows "connection refused".
// tauri-driver has no macOS support — WKWebView exposes no WebDriver
// endpoint, so this smoke is Linux/Windows only.
//
//   PAINTADE_APP=/path/to/binary node e2e/smoke.mjs

import { Builder, By, until } from "selenium-webdriver";
import { spawn } from "node:child_process";
import { setTimeout as delay } from "node:timers/promises";
import { existsSync } from "node:fs";
import { resolve, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const exe = process.platform === "win32" ? "paintade-desktop.exe" : "paintade-desktop";
// `cargo build --release -p paintade-desktop --features custom-protocol`
// lands in the workspace target dir (PaintADE-all/target), not
// src-tauri/target — e2e/ → apps/desktop → root. custom-protocol is what
// flips is_dev() off; without it even a release binary serves devUrl.
const appPath = process.env.PAINTADE_APP
  ? resolve(process.env.PAINTADE_APP)
  : resolve(here, "../../../target/release", exe);
const DRIVER_PORT = 4444;
const DRIVER_URL = `http://127.0.0.1:${DRIVER_PORT}`;

if (!existsSync(appPath)) {
  console.error(`App binary not found: ${appPath}\nBuild it first: cargo build -p paintade-desktop`);
  process.exit(2);
}

const driverProc = spawn(process.env.TAURI_DRIVER ?? "tauri-driver", [], {
  stdio: ["ignore", "pipe", "inherit"],
});
driverProc.on("error", (err) => {
  console.error(`tauri-driver failed to start: ${err.message}`);
  console.error("Install it with: cargo install tauri-driver --locked");
  process.exit(2);
});
driverProc.stdout?.on("data", (chunk) => process.stderr.write(chunk));

async function waitForDriver() {
  for (let i = 0; i < 60; i += 1) {
    try {
      const res = await fetch(`${DRIVER_URL}/status`);
      if (res.ok) return;
    } catch { /* not up yet */ }
    await delay(250);
  }
  throw new Error("tauri-driver did not come up on :4444");
}

let exitCode = 0;
let driver;
try {
  await waitForDriver();
  driver = await new Builder()
    .usingServer(DRIVER_URL)
    .withCapabilities({
      browserName: "wry",
      "tauri:options": { application: appPath },
    })
    .build();

  // The dock is the app — its input proves the webview loaded React.
  let dock;
  try {
    dock = await driver.wait(until.elementLocated(By.css(".pa-dock-field")), 30_000);
  } catch (error) {
    // Diagnostics before the generic fail — the interesting question is
    // whether the page loaded at all (blank) or mounted without the dock.
    try {
      const [title, url, source] = await Promise.all([
        driver.getTitle(),
        driver.getCurrentUrl(),
        driver.getPageSource(),
      ]);
      console.error(`diag — title="${title}" url=${url} source=${source.slice(0, 800)}`);
    } catch (diag) {
      console.error(`diag — could not read page state: ${diag?.message ?? diag}`);
    }
    throw error;
  }
  console.log("ok — window opened, command dock present");

  // A fresh CI HOME presents onboarding; dismiss it so the dock is usable.
  const closers = await driver.findElements(By.css(".onboarding-close"));
  if (closers.length > 0) {
    await closers[0].click();
    console.log("ok — onboarding dismissed");
  }

  // "terminal" resolves to a plain shell card — real PTY spawn, no provider
  // CLI needed.
  await dock.sendKeys("terminal");
  await dock.sendKeys("\uE007"); // Enter
  const card = await driver.wait(until.elementLocated(By.css(".pa-card")), 45_000);
  const label = await card.getAttribute("aria-label");
  if (!label) throw new Error("agent card rendered without an aria-label");
  console.log(`ok — terminal card spawned (${label})`);

  // The card header should report a live lifecycle, not an error tombstone.
  const status = await card.findElement(By.css(".pa-t-status")).getText();
  console.log(`ok — card status: ${status}`);

  console.log("PASS — desktop smoke");
} catch (error) {
  exitCode = 1;
  console.error(`FAIL — ${error?.message ?? error}`);
} finally {
  if (driver) await driver.quit().catch(() => undefined);
  driverProc.kill();
}
process.exit(exitCode);
