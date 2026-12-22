// Host and provider courtesy for real traffic. A hold file marks a timing-sensitive job on the
// host: while one exists, no real request may leave. A provider's Retry-After is kept per provider
// slug (one operator serves several chains) in a file that later runs on the host read too, so no
// candidate, reference or probe reaches that provider until the time has passed.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const HOLD_EXIT = 3;

// LIVE_HOLD_FILE lists hold files separated by the platform path delimiter. There is no default.
export function holdFiles() {
  return (process.env.LIVE_HOLD_FILE ?? "").split(path.delimiter).filter(Boolean);
}
export function activeHold() {
  return holdFiles().find((f) => fs.existsSync(f)) ?? null;
}
export function holdMessage(file) {
  return `a timing-sensitive job holds this host (${file.split(os.homedir()).join("~")} exists); no real traffic until it is gone`;
}

export class ProviderHolds {
  constructor(file) {
    this.file = file;
    this.local = {};
  }

  #read() {
    try { return JSON.parse(fs.readFileSync(this.file, "utf8")); } catch { return {}; }
  }

  // Milliseconds until `provider` may be contacted again; 0 when it is free.
  remainingMs(provider, now = Date.now()) {
    const until = Math.max(this.local[provider] ?? 0, this.#read()[provider]?.until ?? 0);
    return Math.max(0, until - now);
  }

  hold(provider, seconds, now = Date.now()) {
    const until = now + seconds * 1000;
    this.local[provider] = Math.max(this.local[provider] ?? 0, until);
    const all = this.#read();
    if ((all[provider]?.until ?? 0) < until) {
      all[provider] = { until, retryAfterS: seconds, at: new Date(now).toISOString() };
      fs.mkdirSync(path.dirname(this.file), { recursive: true });
      fs.writeFileSync(this.file + ".tmp", JSON.stringify(all, null, 2) + "\n");
      fs.renameSync(this.file + ".tmp", this.file);
    }
    return until;
  }
}
