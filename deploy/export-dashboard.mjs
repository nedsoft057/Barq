// Writes dashboard/config.json from deploy/deployments.json so the dashboard reads your live contracts.
//
//   node export-dashboard.mjs

import fs from "node:fs";
import { CHAINS, loadDeployments } from "./lib.mjs";

const d = loadDeployments();
const cfg = {
  barq: d.barq,
  vault: d.vault,
  usdc: d.base.usdc,
  base: { pool: d.base.pool, executor: d.base.executor },
  uni: { pool: d.uni.pool, executor: d.uni.executor },
  startBlocks: d.startBlocks,
  chainIds: { base: CHAINS.base.chainId, uni: CHAINS.uni.chainId, lasna: CHAINS.lasna.chainId },
  rpc: {
    base: process.env.DASH_BASE_RPC || CHAINS.base.rpc,
    uni: process.env.DASH_UNI_RPC || CHAINS.uni.rpc,
    lasna: process.env.DASH_LASNA_RPC || CHAINS.lasna.rpc,
  },
  pollMs: 2000,
};
fs.writeFileSync(new URL("../dashboard/config.json", import.meta.url), JSON.stringify(cfg, null, 2));
console.log("Wrote dashboard/config.json");
