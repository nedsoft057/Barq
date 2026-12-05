// Refills Barq's REACT balance on Lasna and pays any outstanding debt, which reactivates it.
// A reactive contract that runs out of REACT stops receiving events until its debt is paid.
//
//   node topup.mjs 0.6        send 0.6 REACT to Barq, then cover its debt
//   node topup.mjs            just show balance and debt

import { ethers } from "ethers";
import { contract, loadDeployments, send, wallet, log } from "./lib.mjs";

const d = loadDeployments();
const w = wallet("lasna");
const sys = new ethers.Contract("0x8888888888888888888888888888888888888888", ["function debt(address) view returns (uint256)"], w);

async function show(label) {
  const [bal, debt, mine] = await Promise.all([w.provider.getBalance(d.barq), sys.debt(d.barq), w.provider.getBalance(w.address)]);
  log(`${label}: Barq balance ${ethers.formatEther(bal)} REACT, debt ${ethers.formatEther(debt)} REACT, your wallet ${ethers.formatEther(mine)} REACT`);
  return { bal, debt };
}

await show("Before");
const amount = process.argv[2];
if (amount) {
  await send(`send ${amount} REACT to Barq`, "lasna", w.sendTransaction({ to: d.barq, value: ethers.parseEther(amount) }));
  const { debt } = await show("Funded");
  if (debt > 0n) await send("cover debt", "lasna", contract("Barq", d.barq, "lasna").coverDebt());
  await show("After");
  log("\nBarq is active again. It missed any events while it was inactive, so run `node reset.mjs` before the next crease.");
}
