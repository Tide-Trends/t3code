// oxlint-disable effecttsgo/node-builtin-import -- Invokes local .mine/rebuild.sh for personal fork updates on macOS.
import * as HostProcess from "@t3tools/shared/HostProcess";
import * as NodeChildProcess from "node:child_process";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

interface ForkAutoUpdater {
  readonly channel: string | null;
  emit(eventName: string, ...args: Array<unknown>): boolean;
}

interface UpdaterAppInternals {
  readonly app?: {
    readonly isPackaged?: boolean;
    readonly quit?: () => void;
  };
}

export interface StagedForkUpdate {
  readonly version: string;
  readonly downloadedFile: string;
}

const MINE_APP_NAME = "T3 Code (Nightly)";

function minePaths() {
  const home = NodeOS.homedir();
  const repo = NodePath.join(home, "Projects", "t3code-mine");
  const rebuildScript = NodePath.join(repo, ".mine", "rebuild.sh");
  const stateDir = NodePath.join(home, "Library", "Application Support", "t3code-mine");
  const stagedApp = NodePath.join(stateDir, "staged", `${MINE_APP_NAME}.app`);
  const stagedBuildFile = NodePath.join(stateDir, "staged-build");
  const lastErrorFile = NodePath.join(stateDir, "last-error");
  return { repo, rebuildScript, stateDir, stagedApp, stagedBuildFile, lastErrorFile };
}

function getUpdaterApp(updater: ForkAutoUpdater) {
  return (updater as unknown as UpdaterAppInternals).app;
}

export function isMineForkUpdaterActive(updater: ForkAutoUpdater): boolean {
  if (HostProcess.Platform.defaultValue() !== "darwin") return false;
  if (!process.versions.electron) return false;
  if (getUpdaterApp(updater)?.isPackaged !== true) return false;
  return NodeFS.existsSync(minePaths().rebuildScript);
}

function readStagedVersion(): string | null {
  const { stagedApp, stagedBuildFile } = minePaths();
  if (!NodeFS.existsSync(stagedApp)) return null;
  try {
    const firstLine = NodeFS.readFileSync(stagedBuildFile, "utf8").split("\n")[0]?.trim() ?? "";
    const tag = firstLine.split(/\s+/)[0] ?? "";
    const version = tag.replace(/^v/, "");
    return version.length > 0 ? version : null;
  } catch {
    return null;
  }
}

function readLastError(): string | null {
  try {
    const text = NodeFS.readFileSync(minePaths().lastErrorFile, "utf8").trim();
    return text.length > 0 ? text : null;
  } catch {
    return null;
  }
}

export function findMatchingStagedForkUpdate(
  updater: ForkAutoUpdater,
  checkResult: unknown,
): StagedForkUpdate | null {
  if (!isMineForkUpdaterActive(updater)) return null;
  const isUpdateAvailable =
    typeof checkResult === "object" &&
    checkResult !== null &&
    "isUpdateAvailable" in checkResult &&
    (checkResult as { isUpdateAvailable?: unknown }).isUpdateAvailable === true;
  if (!isUpdateAvailable) return null;

  const offeredVersion =
    typeof checkResult === "object" &&
    checkResult !== null &&
    "updateInfo" in checkResult &&
    typeof (checkResult as { updateInfo?: { version?: unknown } }).updateInfo?.version === "string"
      ? (checkResult as { updateInfo: { version: string } }).updateInfo.version
      : null;
  if (!offeredVersion) return null;

  const stagedVersion = readStagedVersion();
  if (!stagedVersion || stagedVersion !== offeredVersion) return null;

  return {
    version: stagedVersion,
    downloadedFile: minePaths().stagedApp,
  };
}

export function emitStagedForkUpdate(updater: ForkAutoUpdater, staged: StagedForkUpdate): void {
  updater.emit("update-downloaded", staged);
}

export async function downloadForkUpdate(updater: ForkAutoUpdater): Promise<void> {
  if (updater.channel === "latest") {
    throw new Error(
      "Personal fork builds track the Nightly update channel. Switch Update track to Nightly to rebuild.",
    );
  }

  const { rebuildScript, stagedApp } = minePaths();
  if (!NodeFS.existsSync(rebuildScript)) {
    throw new Error(`Personal fork rebuild script not found at ${rebuildScript}.`);
  }

  let currentPercent = 5;
  const reportProgress = (percent: number) => {
    if (percent > currentPercent) {
      currentPercent = percent;
      updater.emit("download-progress", { percent: currentPercent });
    }
  };

  updater.emit("download-progress", { percent: currentPercent });

  await new Promise<void>((resolve, reject) => {
    const child = NodeChildProcess.spawn("/bin/bash", [rebuildScript, "--stage-only"], {
      env: {
        ...process.env,
        MINE_NO_PROMPT: "1",
      },
      stdio: ["ignore", "pipe", "pipe"],
    });

    let buffer = "";
    const handleChunk = (chunk: Buffer | string) => {
      buffer += String(chunk);
      const lines = buffer.split(/\r?\n/);
      buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (line.includes("Inputs:")) reportProgress(15);
        else if (line.includes("== install deps")) reportProgress(30);
        else if (line.includes("== typecheck")) reportProgress(50);
        else if (line.includes("== build ")) reportProgress(70);
        else if (line.includes("== staged ")) reportProgress(95);
      }
    };

    child.stdout?.on("data", handleChunk);
    child.stderr?.on("data", handleChunk);
    child.once("error", reject);
    child.once("close", (code) => {
      if (code === 0) {
        resolve();
        return;
      }
      const detail = readLastError();
      reject(
        new Error(
          detail
            ? `Fork rebuild failed: ${detail}`
            : `Fork rebuild failed with exit code ${code ?? "unknown"}. See ~/Library/Logs/t3code-mine/.`,
        ),
      );
    });
  });

  const stagedVersion = readStagedVersion();
  if (!stagedVersion || !NodeFS.existsSync(stagedApp)) {
    throw new Error(
      "Fork rebuild finished without staging an app bundle. See ~/Library/Logs/t3code-mine/.",
    );
  }

  reportProgress(100);
  updater.emit("update-downloaded", {
    version: stagedVersion,
    downloadedFile: stagedApp,
  });
}

export function quitAndInstallForkUpdate(updater: ForkAutoUpdater, isForceRunAfter: boolean): void {
  const { rebuildScript, stagedApp } = minePaths();
  if (!NodeFS.existsSync(rebuildScript)) {
    throw new Error(`Personal fork rebuild script not found at ${rebuildScript}.`);
  }
  if (!NodeFS.existsSync(stagedApp)) {
    throw new Error(`No staged fork build found at ${stagedApp}.`);
  }
  const app = getUpdaterApp(updater);
  if (typeof app?.quit !== "function") {
    throw new Error("Electron app handle unavailable for fork update restart.");
  }

  const child = NodeChildProcess.spawn(
    "/bin/bash",
    [rebuildScript, "--install-after-exit", String(process.pid)],
    {
      detached: true,
      stdio: "ignore",
      env: {
        ...process.env,
        MINE_RELAUNCH: isForceRunAfter ? "1" : "0",
      },
    },
  );
  child.unref();
  app.quit();
}
