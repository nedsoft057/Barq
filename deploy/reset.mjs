// Flattens both surfaces again between demo runs, without Barq trading on the way.
//
//   node reset.mjs

import { contract, loadDeployments, send, FLAT_SURFACE, log, sleep } from "./lib.mjs";

const d = loadDeployments();
const barq = contract("Barq", d.barq, "lasna");

await send("pause Barq", "lasna", barq.setPaused(true));
await send("Base surface", "base", contract("BarqPool", d.base.pool, "base").setSurface(FLAT_SURFACE));
await send("Unichain surface", "uni", contract("BarqPool", d.uni.pool, "uni").setSurface(FLAT_SURFACE));
log("  waiting 15s for Barq to see the flat surface...");
await sleep(15000);
if ((await barq.activeArb()) !== 0n) await send("clear stuck arb", "lasna", barq.clearActive());
await send("unpause Barq", "lasna", barq.setPaused(false));
log("\nSurface is flat. Ready for the next crease.");
