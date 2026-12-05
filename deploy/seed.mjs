// Puts the same (arbitrage-free) surface on both venues. Barq starts scanning once it has
// seen all 16 quotes. A flat surface must NOT trigger any trade.
//
//   node seed.mjs

import { contract, loadDeployments, send, FLAT_SURFACE, log } from "./lib.mjs";

const d = loadDeployments();
log("Seeding the same surface on both venues...");
await send("Base Sepolia surface", "base", contract("BarqPool", d.base.pool, "base").setSurface(FLAT_SURFACE));
await send("Unichain Sepolia surface", "uni", contract("BarqPool", d.uni.pool, "uni").setSurface(FLAT_SURFACE));
log("\nDone. Give Barq ~10s, then check `node status.mjs`: seenMask should be 65535 and no arbs.");
