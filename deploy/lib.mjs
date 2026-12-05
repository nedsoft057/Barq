import "dotenv/config";
import { ethers } from "ethers";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));

export const CHAINS = {
  base: {
    name: "Base Sepolia",
    chainId: 84532,
    rpc: process.env.BASE_RPC || "https://sepolia.base.org",
    proxy: "0x476F44b11F5C942c58f4c8E3d0300E5710743585",
    explorer: "https://sepolia.basescan.org/tx/",
  },
  uni: {
    name: "Unichain Sepolia",
    chainId: 1301,
    rpc: process.env.UNI_RPC || "https://sepolia.unichain.org",
    proxy: "0x775c9B990ADe401060B78D0e98684eEf8d2466C1",
    explorer: "https://sepolia.uniscan.xyz/tx/",
  },
  lasna: {
    name: "Reactive Lasna",
    chainId: 5318007,
    rpc: process.env.LASNA_RPC || "https://lasna-rpc.rnk.dev/",
    explorer: "https://lasna.reactscan.net/tx/",
  },
};

// Surface used on both venues at the start: near row then far row, strikes 160/170/180/190.
export const FLAT_SURFACE = [19, 12, 7, 4, 25, 18.5, 13, 9].map((x) => ethers.parseUnits(String(x), 6));

export function artifact(name) {
  return JSON.parse(fs.readFileSync(path.join(here, "artifacts", `${name}.json`), "utf8"));
}

const _signers = {};

/// One signer per chain, wrapped in a NonceManager so back-to-back txs never reuse a nonce.
export function wallet(chainKey) {
  if (_signers[chainKey]) return _signers[chainKey];
  const pk = process.env.PRIVATE_KEY;
  if (!pk) throw new Error("Set PRIVATE_KEY in deploy/.env");
  const provider = new ethers.JsonRpcProvider(CHAINS[chainKey].rpc, CHAINS[chainKey].chainId, {
    staticNetwork: true,
    cacheTimeout: -1,
  });
  const w = new ethers.NonceManager(new ethers.Wallet(pk, provider));
  w.address = new ethers.Wallet(pk).address;
  _signers[chainKey] = w;
  return w;
}

export function contract(name, address, chainKey) {
  return new ethers.Contract(address, artifact(name).abi, wallet(chainKey));
}

export async function deploy(name, chainKey, args = [], value = 0n) {
  const a = artifact(name);
  const f = new ethers.ContractFactory(a.abi, a.bytecode, wallet(chainKey));
  const c = await f.deploy(...args, { value });
  const tx = c.deploymentTransaction();
  log(`  ${name} on ${CHAINS[chainKey].name}: tx ${tx.hash}`);
  await c.waitForDeployment();
  const addr = await c.getAddress();
  log(`  -> ${addr}`);
  return c;
}

export async function send(label, chainKey, txPromise) {
  const tx = await txPromise;
  const r = await tx.wait();
  log(`  ${label}: ${CHAINS[chainKey].explorer}${r.hash}`);
  return r;
}

const DEPLOYMENTS = path.join(here, "deployments.json");

export function loadDeployments() {
  if (!fs.existsSync(DEPLOYMENTS)) throw new Error("No deployments.json yet. Run: node deploy.mjs");
  return JSON.parse(fs.readFileSync(DEPLOYMENTS, "utf8"));
}

export function saveDeployments(d) {
  fs.writeFileSync(DEPLOYMENTS, JSON.stringify(d, null, 2));
}

export function log(...a) {
  console.log(...a);
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
export const usdc = (x) => ethers.parseUnits(String(x), 6);
export const fmt = (x) => Number(ethers.formatUnits(x, 6)).toFixed(2);
