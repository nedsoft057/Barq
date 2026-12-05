// Barq on REAL markets: two live Uniswap v3 WETH/USDC pools, Base Sepolia and Unichain Sepolia.
//
//   node spot.mjs deploy     deploy both executors + Barq, fund them, give Barq its first prices
//   node spot.mjs trigger    make a small real swap on Base's pool from your wallet: Barq should arb
//   node spot.mjs status     every arb with tx links and latency
//
// Env: PRIVATE_KEY. Optional SPOT_EXEC_ETH (0.0008), SPOT_REACT (1.5), SPOT_USDC (8), SPOT_WETH (0.001)

import fs from "node:fs";
import { ethers } from "ethers";
import { CHAINS, deploy, send, wallet, contract, artifact, log, sleep } from "./lib.mjs";

const P = {
  base: { pool: "0x46880b404CD35c165EDdefF7421019F8dD25F4Ad", usdc: "0x036CbD53842c5426634e7929541eC2318f3dCF7e", router: "0x94cC0AaC535CCDB3C01d6787D6413C739ae12bc4" },
  uni: { pool: "0x8F463126bBEA80A10DF9Bf6FF5455B6B0292B34e", usdc: "0x31d0220469e10c4E71834a79b1f276d740d3768F" },
};
const WETH = "0x4200000000000000000000000000000000000006";
const FILE = new URL("./spot.json", import.meta.url);
const ERC20 = ["function transfer(address,uint256) returns (bool)", "function approve(address,uint256) returns (bool)", "function balanceOf(address) view returns (uint256)", "function deposit() payable"];

const EXEC_ETH = ethers.parseEther(process.env.SPOT_EXEC_ETH || "0.0008");
const REACT = ethers.parseEther(process.env.SPOT_REACT || "1.5");
const USDC_FUND = ethers.parseUnits(process.env.SPOT_USDC || "8", 6);
const WETH_FUND = ethers.parseEther(process.env.SPOT_WETH || "0.001");

async function doDeploy() {
  const me = wallet("base").address;
  const startBlocks = {};
  for (const k of ["base", "uni", "lasna"]) startBlocks[k] = await wallet(k).provider.getBlockNumber();

  log("== Executors on the real pools ==");
  const exB = await deploy("BarqSpotExecutor", "base", [CHAINS.base.proxy, P.base.pool], EXEC_ETH);
  const exU = await deploy("BarqSpotExecutor", "uni", [CHAINS.uni.proxy, P.uni.pool], EXEC_ETH);
  const exBA = await exB.getAddress(), exUA = await exU.getAddress();

  log("\n== Funding ==");
  await send(`send ${ethers.formatUnits(USDC_FUND, 6)} USDC to Base executor`, "base", new ethers.Contract(P.base.usdc, ERC20, wallet("base")).transfer(exBA, USDC_FUND));
  const wU = new ethers.Contract(WETH, ERC20, wallet("uni"));
  await send(`wrap ${ethers.formatEther(WETH_FUND)} ETH on Unichain`, "uni", wU.deposit({ value: WETH_FUND }));
  await send("send WETH to Unichain executor", "uni", wU.transfer(exUA, WETH_FUND));

  log("\n== Barq on Reactive Lasna ==");
  const barq = await deploy("BarqSpot", "lasna", [
    [CHAINS.base.chainId, P.base.pool, exBA],
    [CHAINS.uni.chainId, P.uni.pool, exUA],
    200,                                  // act on gaps of 2% or more
    ethers.parseUnits("1.7", 6),          // USDC spent buying ETH on the cheap chain
    ethers.parseEther("0.0005"),          // WETH sold on the expensive chain
    1_000_000,                            // callback gas
    30,                                   // seconds between arbs
  ], REACT);
  const barqA = await barq.getAddress();
  await send("Base executor -> Barq", "base", contract("BarqSpotExecutor", exBA, "base").setBarq(barqA));
  await send("Unichain executor -> Barq", "uni", contract("BarqSpotExecutor", exUA, "uni").setBarq(barqA));
  fs.writeFileSync(FILE, JSON.stringify({ barq: barqA, base: { executor: exBA, ...P.base }, uni: { executor: exUA, ...P.uni }, startBlocks, deployer: me }, null, 2));
  log("  saved deploy/spot.json");

  log("\n== Giving Barq its first prices ==");
  log("  waiting 30s for subscriptions...");
  await sleep(30000);
  await send("tiny swap on Base pool (price only)", "base", contract("BarqSpotExecutor", exBA, "base").ownerSwap(true, 100000n));
  await send("tiny swap on Unichain pool (price only)", "uni", contract("BarqSpotExecutor", exUA, "uni").ownerSwap(false, 10n ** 13n));
  log(`\nDone. Barq: ${barqA}\nNext: wait ~20s, then  node spot.mjs trigger`);
}

async function doTrigger() {
  const d = JSON.parse(fs.readFileSync(FILE));
  const w = wallet("base");
  const usdc = new ethers.Contract(P.base.usdc, ERC20, w);
  const amt = 100000n; // 0.10 USDC
  await send("approve router", "base", usdc.approve(P.base.router, amt));
  const router = new ethers.Contract(P.base.router, ["function exactInputSingle((address,address,uint24,address,uint256,uint256,uint160)) payable returns (uint256)"], w);
  await send("real swap on Base Sepolia's Uniswap pool (0.10 USDC -> WETH)", "base", router.exactInputSingle([P.base.usdc, WETH, 3000, w.address, amt, 0, 0]));
  log("\nOutside swap done. Barq should see the gap and trade both chains. Run  node spot.mjs status  in ~30s.");
}

async function logs(chainKey, address, abiName, from) {
  const p = wallet(chainKey).provider, iface = new ethers.Interface(artifact(abiName).abi);
  const latest = await p.getBlockNumber(); const out = []; let step = 5000;
  for (let f = from; f <= latest;) {
    const t = Math.min(f + step - 1, latest);
    let raw;
    try { raw = await p.getLogs({ address, fromBlock: f, toBlock: t }); }
    catch (e) { const m = (JSON.stringify(e.info ?? "") + e.message).match(/limited to a (\d+) range/); step = m ? Number(m[1]) : Math.floor(step / 2); continue; }
    for (const l of raw) { let x = null; try { x = iface.parseLog(l); } catch {} if (x) out.push({ name: x.name, args: x.args, tx: l.transactionHash }); }
    f = t + 1;
  }
  return out;
}

async function doStatus() {
  const d = JSON.parse(fs.readFileSync(FILE));
  const [r, b, u] = await Promise.all([
    logs("lasna", d.barq, "BarqSpot", d.startBlocks.lasna),
    logs("base", d.base.executor, "BarqSpotExecutor", d.startBlocks.base),
    logs("uni", d.uni.executor, "BarqSpotExecutor", d.startBlocks.uni),
  ]);
  const prices = r.filter((e) => e.name === "PriceSeen");
  for (const e of prices.slice(-4)) log(`price ${e.args.venue == 0n ? "Base" : "Unichain"}: ${(Number(e.args.ethPriceE6) / 1e6).toFixed(2)} USDC/ETH  ${CHAINS.lasna.explorer}${e.tx}`);
  for (const g of r.filter((e) => e.name === "GapFound")) {
    const id = g.args.arbId;
    log(`\n#${id} gap ${(Number(g.args.gapBps) / 100).toFixed(1)}%  cheap ${g.args.cheap == 0n ? "Base" : "Unichain"} ${(Number(g.args.cheapPriceE6) / 1e6).toFixed(2)} vs ${(Number(g.args.richPriceE6) / 1e6).toFixed(2)} USDC/ETH`);
    const oc = g.args.originChainId == 84532n ? "base" : "uni";
    log(`  origin    ${CHAINS[oc].explorer}${ethers.toBeHex(g.args.originTxHash, 32)}`);
    log(`  reactive  ${CHAINS.lasna.explorer}${g.tx}`);
    for (const [k, list] of [["base", b], ["uni", u]]) for (const e of list) if (e.args.arbId === id) {
      if (e.name === "Filled") log(`  filled    ${CHAINS[k].name}: ${CHAINS[k].explorer}${e.tx}  (${Number(e.args.execTs - e.args.originTs)}s)  in ${e.args.amountIn} out ${e.args.amountOut}`);
      if (e.name === "Failed") log(`  FAILED    ${CHAINS[k].name}: ${CHAINS[k].explorer}${e.tx}`);
      if (e.name === "Unwound") log(`  unwound   ${CHAINS[k].name}: ${CHAINS[k].explorer}${e.tx}`);
    }
  }
  if (!r.some((e) => e.name === "GapFound")) log("\nNo arbs yet.");
}

const cmd = process.argv[2];
if (cmd === "deploy") await doDeploy();
else if (cmd === "trigger") await doTrigger();
else if (cmd === "status") await doStatus();
else log("Use: node spot.mjs deploy | trigger | status");
