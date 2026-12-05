// Prints Barq's state and every arb's full loop: origin tx -> reactive tx -> callback txs,
// with origin-to-fill latency. This is the evidence for the submission.
//
//   node status.mjs            all arbs
//   node status.mjs --json     also writes deploy/loop.json for the dashboard / README

import fs from "node:fs";
import { ethers } from "ethers";
import { CHAINS, artifact, contract, loadDeployments, wallet, fmt, log } from "./lib.mjs";

const d = loadDeployments();
const KINDS = { 1: "SAME_STRIKE", 2: "VERTICAL", 3: "BUTTERFLY", 4: "CALENDAR" };
const STATUS = ["NONE", "PENDING", "DONE", "FAILING", "UNWINDING", "UNWOUND", "ABORTED"];
const SIDE = { 0: "base", 1: "uni" };
const CHAIN_BY_ID = { 84532: "base", 1301: "uni", 5318007: "lasna" };

// Public RPCs cap eth_getLogs ranges (Base Sepolia: 200 blocks). Start wide and shrink to whatever the RPC allows.
const STEP = {};
async function logsOf(chainKey, address, abiName, fromBlock) {
  const p = wallet(chainKey).provider;
  const iface = new ethers.Interface(artifact(abiName).abi);
  const latest = await p.getBlockNumber();
  const out = [];
  let step = STEP[chainKey] ?? 5000;
  let from = fromBlock;
  while (from <= latest) {
    const to = Math.min(from + step - 1, latest);
    let raw;
    try {
      raw = await p.getLogs({ address, fromBlock: from, toBlock: to });
    } catch (e) {
      const msg = JSON.stringify(e.info ?? "") + (e.message ?? "");
      const m = msg.match(/limited to a (\d+) range/) || msg.match(/(\d+) block range/);
      const next = m ? Number(m[1]) : Math.floor(step / 2);
      if (next >= step || step <= 1) throw e;
      step = STEP[chainKey] = next;
      continue;
    }
    for (const l of raw) {
      let d = null;
      try { d = iface.parseLog(l); } catch {}
      if (d) out.push({ name: d.name, args: d.args, tx: l.transactionHash, block: l.blockNumber });
    }
    from = to + 1;
  }
  return out;
}

const barq = contract("Barq", d.barq, "lasna");
const [seen, active, next] = await Promise.all([barq.seenMask(), barq.activeArb(), barq.nextArbId()]);
const inv = [await barq.inventory(0), await barq.inventory(1)];
log(`Barq ${d.barq}`);
log(`  surface seen: ${seen === 65535n ? "complete (16/16)" : `partial (mask ${seen})`}`);
log(`  arbs so far: ${next - 1n}   active: ${active}`);
log(`  executor USDC: Base ${fmt(inv[0])}  Unichain ${fmt(inv[1])}`);

const [rLogs, bLogs, uLogs] = await Promise.all([
  logsOf("lasna", d.barq, "Barq", d.startBlocks.lasna),
  logsOf("base", d.base.executor, "BarqExecutor", d.startBlocks.base),
  logsOf("uni", d.uni.executor, "BarqExecutor", d.startBlocks.uni),
]);

const arbs = {};
const get = (id) => (arbs[id] ??= { id: Number(id), sides: {}, unwinds: {} });

for (const e of rLogs) {
  const a = e.args;
  if (e.name === "CreaseFound") {
    const x = get(a.arbId);
    const oc = CHAIN_BY_ID[Number(a.originChainId)];
    Object.assign(x, {
      kind: KINDS[Number(a.kind)],
      expiry: Number(a.expiry),
      strike: Number(a.strike),
      edge: fmt(a.edge),
      originTs: Number(a.originTs),
      originChain: oc,
      originTx: a.originTxHash === 0n ? null : ethers.toBeHex(a.originTxHash, 32),
      reactiveTx: e.tx,
    });
  } else if (e.name === "ArbCompleted") get(a.arbId).completedTx = e.tx;
  else if (e.name === "UnwindDispatched") get(a.arbId).unwindReason = a.why;
  else if (e.name === "ArbAborted") get(a.arbId).abortedReason = a.why;
}

for (const [key, list] of [["base", bLogs], ["uni", uLogs]]) {
  for (const e of list) {
    const a = e.args;
    if (!["LegsFilled", "LegsFailed", "LegsUnwound"].includes(e.name)) continue;
    const x = get(a.arbId);
    if (e.name === "LegsFilled") {
      x.sides[key] = { ok: true, tx: e.tx, execTs: Number(a.execTs), latency: Number(a.execTs) - Number(a.originTs), cash: fmt(a.cashFlow) };
    } else if (e.name === "LegsFailed") {
      let reason = a.reason;
      try { reason = ethers.toUtf8String(a.reason); } catch {}
      x.sides[key] = { ok: false, tx: e.tx, execTs: Number(a.execTs), latency: Number(a.execTs) - Number(a.originTs), reason };
    } else if (e.name === "LegsUnwound") {
      x.unwinds[key] = { ok: a.success, tx: e.tx, cash: fmt(a.cashFlow) };
    }
  }
}

for (const id of Object.keys(arbs).sort((a, b) => a - b)) {
  const x = arbs[id];
  const st = STATUS[Number((await barq.arbs(id)).status)];
  log(`\n#${id} ${x.kind ?? "?"}  expiry ${x.expiry} strike ${x.strike}  edge ${x.edge} USDC  -> ${st}`);
  if (x.originTx) log(`  origin    ${CHAINS[x.originChain].name}: ${CHAINS[x.originChain].explorer}${x.originTx}`);
  log(`  reactive  Lasna: ${CHAINS.lasna.explorer}${x.reactiveTx}`);
  for (const k of ["base", "uni"]) {
    const s = x.sides[k];
    if (!s) continue;
    log(`  ${s.ok ? "filled  " : "FAILED  "}  ${CHAINS[k].name}: ${CHAINS[k].explorer}${s.tx}  (${s.latency}s after origin)${s.ok ? `  cash ${s.cash}` : `  reason: ${s.reason}`}`);
  }
  for (const k of ["base", "uni"]) {
    const u = x.unwinds[k];
    if (u) log(`  unwound   ${CHAINS[k].name}: ${CHAINS[k].explorer}${u.tx}  ${u.ok ? "ok" : "FAILED"}  cash ${u.cash}  (${x.unwindReason})`);
  }
  if (x.abortedReason) log(`  aborted: ${x.abortedReason}`);
  x.status = st;
}

if (process.argv.includes("--json")) {
  fs.writeFileSync(new URL("./loop.json", import.meta.url), JSON.stringify({ barq: d.barq, arbs: Object.values(arbs) }, null, 2));
  log("\nWrote deploy/loop.json");
}
