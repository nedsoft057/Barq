// Flattens both surfaces again between demo runs, without Barq trading on the way.
// Only quotes that differ from the flat surface are rewritten: every quote event costs Barq REACT
// on Lasna, so rewriting all 16 each time burns funds for nothing.
//
//   node reset.mjs

import { contract, loadDeployments, send, FLAT_SURFACE, log, sleep } from "./lib.mjs";

const d = loadDeployments();
const barq = contract("Barq", d.barq, "lasna");
const pools = { base: contract("BarqPool", d.base.pool, "base"), uni: contract("BarqPool", d.uni.pool, "uni") };

const changes = [];
for (const [key, pool] of Object.entries(pools)) {
  const s = await pool.surface();
  for (let e = 0; e < 2; e++) for (let k = 0; k < 4; k++) {
    const want = FLAT_SURFACE[e * 4 + k];
    if (s[e][k] !== want) changes.push({ key, pool, e, k, want });
  }
}

if (changes.length === 0) {
  log("Both surfaces are already flat. Nothing to do.");
  process.exit(0);
}

await send("pause Barq", "lasna", barq.setPaused(true));
for (const c of changes) {
  await send(`${c.key} expiry ${c.e} strike ${c.k} back to flat`, c.key, c.pool.setQuote(c.e, c.k, c.want));
}
log("  waiting 15s for Barq to see the flat surface...");
await sleep(15000);
if ((await barq.activeArb()) !== 0n) await send("clear stuck arb", "lasna", barq.clearActive());
await send("unpause Barq", "lasna", barq.setPaused(false));
log(`\nSurface is flat (${changes.length} quote${changes.length > 1 ? "s" : ""} reset). Ready for the next crease.`);
