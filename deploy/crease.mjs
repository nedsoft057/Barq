// Creates a crease in the surface so Barq has something to fix.
//
//   node crease.mjs same        Unichain near 190 call 4 -> 6   (same strike, cross-chain)
//   node crease.mjs butterfly   Base far 180 call 13 -> 17      (butterfly, legs on both chains)
//   node crease.mjs calendar    near 160 call 19 -> 30 on both venues, above the far 160 at 25 (calendar)
//   node crease.mjs chaos       arms the Unichain executor to fail, then the same crease: watch the unwind
//
// Then run `node status.mjs` to see the full loop with tx links and latency.

import { contract, loadDeployments, send, usdc, log, sleep } from "./lib.mjs";

const d = loadDeployments();
const which = process.argv[2] || "same";
const poolBase = contract("BarqPool", d.base.pool, "base");
const poolUni = contract("BarqPool", d.uni.pool, "uni");

switch (which) {
  case "same":
    await send("Unichain near 190 call -> 6.00", "uni", poolUni.setQuote(0, 3, usdc(6)));
    break;
  case "butterfly":
    await send("Base far 180 call -> 17.00", "base", poolBase.setQuote(1, 2, usdc(17)));
    break;
  case "calendar": {
    const barq = contract("Barq", d.barq, "lasna");
    await send("pause Barq", "lasna", barq.setPaused(true));
    await send("Base near 160 call -> 30.00", "base", poolBase.setQuote(0, 0, usdc(30)));
    await send("Unichain near 160 call -> 30.00", "uni", poolUni.setQuote(0, 0, usdc(30)));
    log("  waiting 15s for Barq to see both quotes...");
    await sleep(15000);
    await send("unpause Barq", "lasna", barq.setPaused(false));
    await send("rescan", "lasna", barq.rescan());
    break;
  }
  case "chaos": {
    const execUni = contract("BarqExecutor", d.uni.executor, "uni");
    await send("arm chaos on Unichain executor", "uni", execUni.armChaos(true));
    await send("Unichain near 190 call -> 6.00", "uni", poolUni.setQuote(0, 3, usdc(6)));
    break;
  }
  default:
    log(`Unknown scenario "${which}". Use: same | butterfly | calendar | chaos`);
    process.exit(1);
}
log("\nCrease placed. Run `node status.mjs` in ~15s.");
