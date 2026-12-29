// Tells why OMP cannot load saved resets (issue #8). `omp usage reset --json`
// leaves out whether Anthropic refused for asking too often; the lookup itself
// knows. This only lists resets and never spends one. It prints no account.
//
//   omp -p --no-session --no-title --no-extensions -e tests/reset-probe.ts x
//
// It lists twice in a row, because spending one reset needs two lookups that
// succeed: OMP lists the resets, then looks the account up again before it
// spends. It ends OMP before the prompt "x" is sent. OMP waits 30 seconds for
// this handler and then sends it, so there is a limit on both together.
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

const LIMIT_MS = 20_000;

export default function probe(pi: ExtensionAPI): void {
  pi.on("session_start", async (_event, ctx) => {
    try {
      const signal = AbortSignal.timeout(LIMIT_MS);
      const lists: string[] = [];
      for (let turn = 0; turn < 2; turn++) {
        const accounts = await ctx.modelRegistry.authStorage.resets.list({ provider: "anthropic", signal });
        const results = accounts.map(({ error, retryAfterMs, credits }) => {
          if (!error) return `ok(${credits.length})`;
          if (retryAfterMs === undefined) return "failed";
          // OMP says 0 when the refusal named no time to wait.
          return retryAfterMs === 0 ? "429" : `429(wait ${Math.round(retryAfterMs / 1000)} s)`;
        });
        lists.push(results.join(" "));
      }
      process.stdout.write(`${lists.join(" | ")}\n`);
    } catch (error) {
      process.stdout.write(`probe failed: ${error instanceof Error ? error.name : "unknown"}\n`);
    }
    process.exit(0);
  });
}
