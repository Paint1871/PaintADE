import { copyFileSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const appDir = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const repoDir = resolve(appDir, "../..");
const resourceDir = join(appDir, "src-tauri", "resources", "bin");
const debug = process.env.TAURI_ENV_DEBUG === "true";
const profile = debug ? "debug" : "release";
const target = process.env.TAURI_ENV_TARGET_TRIPLE;
const cargoArgs = ["build", "-p", "paintade-cli", "-p", "paintade-mcp"];
if (!debug) cargoArgs.push("--release");
if (target) cargoArgs.push("--target", target);

const result = spawnSync("cargo", cargoArgs, { cwd: repoDir, stdio: "inherit" });
if (result.status !== 0) process.exit(result.status ?? 1);

const targetDir = target ? join(repoDir, "target", target, profile) : join(repoDir, "target", profile);
mkdirSync(resourceDir, { recursive: true });
for (const entry of readdirSync(resourceDir)) {
  if (entry === ".gitkeep" || entry === ".gitignore") continue;
  rmSync(join(resourceDir, entry), { force: true, recursive: true });
}

const extension = process.platform === "win32" || target?.includes("windows") ? ".exe" : "";
for (const name of ["paintade", "paintade-mcp"]) {
  const source = join(targetDir, `${name}${extension}`);
  const destination = join(resourceDir, `${name}${extension}`);
  try {
    copyFileSync(source, destination);
  } catch (error) {
    console.error(`Could not bundle ${name}: ${error}`);
    process.exit(1);
  }
}
