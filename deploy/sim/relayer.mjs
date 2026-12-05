// Local-only: plays the role of Reactive Network across three anvil chains so the full loop
// can be tested offline. Not used on testnet.
//
//   anvil x3 (8545 base / 8546 uni / 8547 lasna) with MockSystem + MockProxy etched, then:
//   node sim/relayer.mjs

import { ethers } from "ethers";
import { loadDeployments } from "../lib.mjs";

const d = process.env.BARQ ? { barq: process.env.BARQ } : loadDeployments();
const SYS = "0x8888888888888888888888888888888888888888";
const RPC = { 84532: "http://127.0.0.1:8545", 1301: "http://127.0.0.1:8546", 5318007: "http://127.0.0.1:8547" };
const PROXY = { 84532: "0x476F44b11F5C942c58f4c8E3d0300E5710743585", 1301: "0x775c9B990ADe401060B78D0e98684eEf8d2466C1" };
const prov = Object.fromEntries(Object.entries(RPC).map(([k, u]) => [k, new ethers.JsonRpcProvider(u, Number(k), { staticNetwork: true, cacheTimeout: -1 })]));

const sysAbi = [
  "function subs(uint256) view returns (uint256 chainId, address c, uint256 t0)",
  "function subCount() view returns (uint256)",
  "function drain() returns ((uint256 chainId, address recipient, uint64 gasLimit, bytes payload)[])",
];
const reactAbi = ["function react((uint256 chainId,address contractAddress,uint256 topic0,uint256 topic1,uint256 topic2,uint256 topic3,bytes data,uint256 blockNumber,uint256 opCode,uint256 blockHash,uint256 txHash,uint256 logIndex))"];
const proxyAbi = ["function deliver(address recipient, bytes payload, address rvm) returns (bool)"];

async function impersonated(chainId, addr) {
  await prov[chainId].send("anvil_impersonateAccount", [addr]);
  await prov[chainId].send("anvil_setBalance", [addr, "0x56BC75E2D63100000"]);
  return prov[chainId].getSigner(addr);
}

const sysRead = new ethers.Contract(SYS, sysAbi, prov[5318007]);
const n = Number(await sysRead.subCount());
const subs = [];
for (let i = 0; i < n; i++) {
  const s = await sysRead.subs(i);
  subs.push({ chainId: Number(s.chainId), c: s.c.toLowerCase(), t0: BigInt(s.t0) });
}
console.log(`relayer: ${n} subscriptions loaded`);

const sysSigner = await impersonated(5318007, SYS);
const barq = new ethers.Contract(d.barq, reactAbi, sysSigner);
const sysW = new ethers.Contract(SYS, sysAbi, sysSigner);
const relayer = { 84532: await impersonated(84532, "0x000000000000000000000000000000000000bEEF"), 1301: await impersonated(1301, "0x000000000000000000000000000000000000bEEF") };

const last = { 84532: await prov[84532].getBlockNumber(), 1301: await prov[1301].getBlockNumber() };

async function pumpChain(chainId) {
  const head = await prov[chainId].getBlockNumber();
  if (head <= last[chainId]) return;
  const logs = await prov[chainId].getLogs({ fromBlock: last[chainId] + 1, toBlock: head });
  last[chainId] = head;
  for (const l of logs) {
    const t0 = BigInt(l.topics[0]);
    if (!subs.some((s) => s.chainId === chainId && s.c === l.address.toLowerCase() && s.t0 === t0)) continue;
    const t = l.topics.map((x) => BigInt(x));
    const rec = [chainId, l.address, t[0], t[1] ?? 0n, t[2] ?? 0n, t[3] ?? 0n, l.data, l.blockNumber, 0, BigInt(l.blockHash), BigInt(l.transactionHash), l.index];
    await (await barq.react(rec, { gasLimit: 5_000_000 })).wait();
  }
}

async function deliver() {
  const q = await sysW.drain.staticCall();
  if (q.length === 0) return;
  await (await sysW.drain()).wait();
  for (const cb of q) {
    const cid = Number(cb.chainId);
    const p = new ethers.Contract(PROXY[cid], proxyAbi, relayer[cid]);
    await (await p.deliver(cb.recipient, cb.payload, d.barq, { gasLimit: cb.gasLimit + 200_000n })).wait();
    console.log(`relayer: delivered callback to ${cid === 84532 ? "base" : "uni"}`);
  }
}

for (;;) {
  try {
    await pumpChain(84532);
    await pumpChain(1301);
    await deliver();
  } catch (e) {
    console.error("relayer error:", e.shortMessage || e.message);
  }
  await new Promise((r) => setTimeout(r, 500));
}
