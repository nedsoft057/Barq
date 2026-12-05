// Deploys Barq end to end: USDC + pool + executor on Base Sepolia and Unichain Sepolia,
// then the Barq reactive contract on Reactive Lasna, then links the executors to Barq.
//
//   node deploy.mjs
//
// Env (deploy/.env): PRIVATE_KEY, optional BASE_RPC / UNI_RPC / LASNA_RPC,
// optional EXECUTOR_ETH (default 0.02), VAULT_ETH (default 0.002), BARQ_REACT (default 5), IMPACT_BPS (default 500)

import { ethers } from "ethers";
import { CHAINS, deploy, send, wallet, saveDeployments, usdc, log, sleep } from "./lib.mjs";

const EXECUTOR_ETH = ethers.parseEther(process.env.EXECUTOR_ETH || "0.02");
const BARQ_REACT = ethers.parseEther(process.env.BARQ_REACT || "5");
const IMPACT_BPS = BigInt(process.env.IMPACT_BPS || "500");
const SPOT = usdc(175);
const CAP = usdc(300);
const STRIKES = [160, 170, 180, 190].map(usdc);
const POOL_LIQUIDITY = usdc(1_000_000);
const EXECUTOR_USDC = usdc(2_500);
const VAULT_ETH = ethers.parseEther(process.env.VAULT_ETH || "0.002");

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

  log(`\n== Vault on Base Sepolia ==`);
  const vault = await deploy("BarqVault", "base", [CHAINS.base.proxy, base.usdc, base.executor], VAULT_ETH);
  const vaultAddr = await vault.getAddress();
  const { contract: c0 } = await import("./lib.mjs");
  await send("Base executor -> vault", "base", c0("BarqExecutor", base.executor, "base").setVault(vaultAddr));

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
      vaultAddr,
    ],
    BARQ_REACT,
  );
  const barqAddr = await barq.getAddress();

  log(`\n== Linking executors ==`);
  const { contract } = await import("./lib.mjs");
  await send("Base executor -> Barq", "base", contract("BarqExecutor", base.executor, "base").setBarq(barqAddr));
  await send("Unichain executor -> Barq", "uni", contract("BarqExecutor", uni.executor, "uni").setBarq(barqAddr));
  await send("vault -> Barq", "base", contract("BarqVault", vaultAddr, "base").setBarq(barqAddr));

  saveDeployments({ deployer: me, startBlocks, vault: vaultAddr, deployedAt: new Date().toISOString(), base, uni, barq: barqAddr, params: { ...params, minEdge: params.minEdge.toString(), cap: params.cap.toString() } });
  log("  saved deploy/deployments.json");

  log(`\n== Opening the vault ==`);
  try {
  log("  waiting 30s for Barq's subscriptions...");
  await sleep(30000);
  const v = contract("BarqVault", vaultAddr, "base");
  for (let attempt = 0; attempt < 4 && (await v.remoteUpdatedAt()) === 0n; attempt++) {
    await send("Unichain executor reports its value", "uni", contract("BarqExecutor", uni.executor, "uni").pokeNav());
    log("  waiting for Barq to relay it to the vault on Base...");
    for (let i = 0; i < 12 && (await v.remoteUpdatedAt()) === 0n; i++) await sleep(5000);
  }
  if ((await v.remoteUpdatedAt()) === 0n) {
    log("  Barq has not relayed the Unichain value yet. Run  node openvault.mjs  in a minute.");
  } else {
    await send("open vault (operator shares)", "base", v.initialize());
  }
  } catch (e) {
    log("  Opening the vault hit an RPC hiccup: " + (e.shortMessage || e.message) + ". Run  node openvault.mjs  to finish.");
  }

  saveDeployments({ deployer: me, startBlocks, vault: vaultAddr, deployedAt: new Date().toISOString(), base, uni, barq: barqAddr, params: { ...params, minEdge: params.minEdge.toString(), cap: params.cap.toString() } });
  log(`\nDone. Saved deploy/deployments.json`);
  log(`Barq: ${barqAddr}`);
  log(`Vault: ${vaultAddr}`);
  log(`Next: node seed.mjs`);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
