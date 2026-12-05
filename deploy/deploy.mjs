// Deploys Barq end to end: USDC + pool + executor on Base Sepolia and Unichain Sepolia,
// then the Barq reactive contract on Reactive Lasna, then links the executors to Barq.
//
//   node deploy.mjs
//
// Env (deploy/.env): PRIVATE_KEY, optional BASE_RPC / UNI_RPC / LASNA_RPC,
// optional EXECUTOR_ETH (default 0.02), BARQ_REACT (default 5), IMPACT_BPS (default 500)

import { ethers } from "ethers";
import { CHAINS, deploy, send, wallet, saveDeployments, usdc, log } from "./lib.mjs";

const EXECUTOR_ETH = ethers.parseEther(process.env.EXECUTOR_ETH || "0.02");
const BARQ_REACT = ethers.parseEther(process.env.BARQ_REACT || "5");
const IMPACT_BPS = BigInt(process.env.IMPACT_BPS || "500");
const SPOT = usdc(175);
const CAP = usdc(500);
const STRIKES = [160, 170, 180, 190].map(usdc);
const POOL_LIQUIDITY = usdc(1_000_000);
const EXECUTOR_USDC = usdc(50_000);

async function venue(key) {
  const c = CHAINS[key];
  log(`\n== ${c.name} ==`);
  const now = Math.floor(Date.now() / 1000);
  const expiries = [now + 7 * 86400, now + 30 * 86400];

  const token = await deploy("MockUSDC", key);
  const pool = await deploy("BarqPool", key, [
    await token.getAddress(), c.name, SPOT, CAP, IMPACT_BPS, expiries, STRIKES,
  ]);
  await send("pool liquidity", key, token.mint(await pool.getAddress(), POOL_LIQUIDITY));
  const exec = await deploy("BarqExecutor", key, [c.proxy, await pool.getAddress()], EXECUTOR_ETH);
  await send("executor inventory", key, token.mint(await exec.getAddress(), EXECUTOR_USDC));

  return {
    chainId: c.chainId,
    usdc: await token.getAddress(),
    pool: await pool.getAddress(),
    executor: await exec.getAddress(),
    expiries,
  };
}

async function main() {
  const me = wallet("lasna").address;
  log(`Deployer: ${me}`);
  for (const k of ["base", "uni", "lasna"]) {
    const bal = await wallet(k).provider.getBalance(me);
    log(`  ${CHAINS[k].name}: ${ethers.formatEther(bal)}`);
    if (bal === 0n) throw new Error(`No funds on ${CHAINS[k].name}`);
  }

  const startBlocks = {};
  for (const k of ["base", "uni", "lasna"]) startBlocks[k] = await wallet(k).provider.getBlockNumber();

  const base = await venue("base");
  const uni = await venue("uni");

  log(`\n== Reactive Lasna ==`);
  const params = {
    minEdge: usdc(1),     // act on creases worth 1 USDC or more
    qty: 1,
    slippageBps: 300,
    timeoutSecs: 30,
    gasLimit: 1_500_000,
    cap: CAP,
    impactBps: Number(IMPACT_BPS),
  };
  const barq = await deploy(
    "Barq",
    "lasna",
    [
      [base.chainId, base.pool, base.executor],
      [uni.chainId, uni.pool, uni.executor],
      params,
      [EXECUTOR_USDC, EXECUTOR_USDC],
    ],
    BARQ_REACT,
  );
  const barqAddr = await barq.getAddress();

  log(`\n== Linking executors ==`);
  const { contract } = await import("./lib.mjs");
  await send("Base executor -> Barq", "base", contract("BarqExecutor", base.executor, "base").setBarq(barqAddr));
  await send("Unichain executor -> Barq", "uni", contract("BarqExecutor", uni.executor, "uni").setBarq(barqAddr));

  saveDeployments({ deployer: me, startBlocks, deployedAt: new Date().toISOString(), base, uni, barq: barqAddr, params: { ...params, minEdge: params.minEdge.toString(), cap: params.cap.toString() } });
  log(`\nDone. Saved deploy/deployments.json`);
  log(`Barq: ${barqAddr}`);
  log(`Next: wait ~30s for subscriptions, then run  node seed.mjs`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
