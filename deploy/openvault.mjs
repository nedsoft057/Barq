// Opens the vault if deploy.mjs could not: asks the Unichain executor to report its value,
// waits for Barq to relay it to Base, then mints the operator's shares.
//
//   node openvault.mjs

import { contract, loadDeployments, send, log, sleep } from "./lib.mjs";

const d = loadDeployments();
const v = contract("BarqVault", d.vault, "base");
if (await v.initialized()) {
  log("Vault is already open.");
  process.exit(0);
}
if ((await v.remoteUpdatedAt()) === 0n) {
  await send("Unichain executor reports its value", "uni", contract("BarqExecutor", d.uni.executor, "uni").pokeNav());
  log("  waiting for Barq to relay it to Base...");
  for (let i = 0; i < 24 && (await v.remoteUpdatedAt()) === 0n; i++) await sleep(5000);
}
if ((await v.remoteUpdatedAt()) === 0n) {
  log("Still no relay. Check Barq has REACT: node topup.mjs");
  process.exit(1);
}
await send("open vault (operator shares)", "base", v.initialize());
log("Vault is open. Anyone can deposit now.");
