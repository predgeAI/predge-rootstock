// Predge on Rootstock — capital behind a verdict, denominated in BITCOIN.
//
// The bond contract accepts native value (msg.value). On Circle Arc that means USDC (Arc's
// USDC-gas chain). On Rootstock that means **rBTC** — Bitcoin brought over the 2-way peg,
// merge-mined and secured by ~80% of Bitcoin hashrate. So on Rootstock a "slashable bond
// behind an agent's verdict" is literally Bitcoin at risk. Nobody else in the x402 / ERC-8004
// space ships that: not aibtcdev, not stx402-agents, not x402-recourse-stacks, not any of the
// 5+ x402-on-Rootstock repos.
//
// The acceptance test is deterministic: the provider submits the sha256 of its work to the
// job contract, and the bond compares it with the hash the validator committed before the
// work. A challenger supplies no evidence, so there is nothing to forge. An honest verdict
// can't be slashed; a dishonest one loses its Bitcoin stake to whoever challenges it.
//
// Run: node bond.mjs demo                     (live on Rootstock testnet)
//      node bond.mjs reclaim <requestHash>    (after the dispute window)

import crypto from "node:crypto";
import { readFileSync, existsSync } from "node:fs";
import { Contract, Wallet, keccak256, toUtf8Bytes, parseEther, formatEther } from "ethers";
import { env, makeProvider, makeSigner, withRetry, txLink, addressLink } from "./lib/rsk.mjs";

const DEPLOYMENT = new URL("./deploy/PredgeValidatorBond.json", import.meta.url).pathname;
if (!existsSync(DEPLOYMENT)) {
  console.error("No deploy/PredgeValidatorBond.json — run `node script/deploy-bond.mjs` first.");
  process.exit(1);
}
const dep = JSON.parse(readFileSync(DEPLOYMENT, "utf8"));

const BOND_ABI = [
  "function stakeAndCommit(bytes32 requestHash, bytes32 expected, uint256 jobId) external payable",
  "function job() view returns (address)",
  "function recordScore(bytes32 requestHash, uint8 score) external",
  "function challenge(bytes32 requestHash) external",
  "function reclaim(bytes32 requestHash) external",
  "function wouldSlash(bytes32 requestHash) view returns (bool)",
  "function slashCount() view returns (uint64)",
  "function totalBonded() view returns (uint96)",
  "function disputeWindow() view returns (uint64)",
  "event Slashed(bytes32 indexed requestHash, address indexed challenger, uint96 bond, uint8 recordedScore, bytes32 deliveredHash)",
  "error NotValidator()","error ZeroHash()","error ZeroBond()","error AlreadyCommitted()","error NotCommitted()",
  "error AlreadyScored()","error NotScored()","error Closed()","error BadScore()","error VerdictHonest()","error WindowOpen()","error TransferFailed()",
  "error JobNotBound()","error NotSubmitted()","error ProviderIsValidator()","error JobNotOpen()","error BondTooLarge()","error SameBlock()","error JobNotExpired()",
];
const JOB_ABI = [
  "function createJob(address provider, address evaluator, bytes32 specHash, uint64 expiredAt) external payable returns (uint256)",
  "function submit(uint256 jobId, bytes32 deliverable, bytes data) external",
  "event JobCreated(uint256 indexed jobId, address indexed client, address indexed evaluator, address provider, uint256 escrow, uint64 expiredAt, bytes32 specHash)",
];

const sha256hex = (b) => "0x" + crypto.createHash("sha256").update(b).digest("hex");

function revertName(e) {
  if (e?.revert?.name) return e.revert.name;
  const s = (e?.shortMessage || e?.message || "") + " " + (e?.info?.error?.message || "");
  const m = /(VerdictHonest|NotSubmitted|SameBlock|JobNotExpired|JobNotOpen|EvaluatorNotIndependent|NotScored|NotCommitted|AlreadyScored|Closed|WindowOpen|BadScore|ZeroBond)/.exec(s);
  return m ? m[1] : (e?.shortMessage || "reverted");
}

const e = env();
const provider = makeProvider(e.ROOTSTOCK_RPC);
const wallet = await makeSigner(e.PRIVATE_KEY, provider);
const contract = new Contract(dep.address, BOND_ABI, wallet);

const send = async (label, fn) => {
  const tx = await withRetry(label, fn);
  const rc = await withRetry("wait", () => tx.wait());
  return { tx, rc };
};

async function cmdDemo() {
  const window = await withRetry("disputeWindow", () => contract.disputeWindow());
  const jobAddr = await withRetry("job", () => contract.job());
  const job = new Contract(jobAddr, JOB_ABI, wallet);
  const bond = parseEther("0.00001");
  const escrow = parseEther("0.000001");
  const stamp = Date.now();
  // The provider must not be the validator, so the demo makes a throwaway provider key.
  const worker = await makeSigner(Wallet.createRandom().privateKey, provider);
  await send("fund provider", () => wallet.sendTransaction({ to: worker.address, value: parseEther("0.00005") }));

  console.log("Predge on Rootstock testnet: capital behind a verdict, in rBTC");
  console.log(`  PredgeValidatorBond   ${addressLink(dep.address)}`);
  console.log(`  AgentJobV2            ${addressLink(jobAddr)}`);
  console.log(`  dispute window ${window}s, bond ${formatEther(bond)} tRBTC per verdict\n`);

  // The evaluator cannot be the client, so the demo makes a throwaway client key too.
  const client = await makeSigner(Wallet.createRandom().privateKey, provider);
  await send("fund client", () => wallet.sendTransaction({ to: client.address, value: parseEther("0.00006") }));
  const expiry = Math.floor(Date.now() / 1000) + 86400;

  // Opens a job, bonds the acceptance test, lets the provider submit, records the verdict.
  async function run(name, wanted, delivered, score) {
    const req = keccak256(toUtf8Bytes(`bond-${name}-${stamp}`));
    const { rc } = await send("createJob", () => job.connect(client).createJob(worker.address, wallet.address, req, expiry, { value: escrow }));
    const jobId = rc.logs.map((l) => { try { return job.interface.parseLog(l); } catch { return null; } }).find((l) => l?.name === "JobCreated").args.jobId;
    const stake = await send("stakeAndCommit", () => contract.stakeAndCommit(req, sha256hex(wanted), jobId, { value: bond }));
    let early = "no revert";
    try { await contract.recordScore.staticCall(req, score); } catch (err) { early = revertName(err); }
    const sub = await send("submit", () => job.connect(worker).submit(jobId, sha256hex(delivered), "0x"));
    const sc = await send("recordScore", () => contract.recordScore(req, score));
    console.log(`      job ${jobId}: bond and test committed  ${txLink(stake.tx.hash)}`);
    console.log(`      scoring right after the stake, before any work is submitted: ${early}`);
    console.log(`      provider submitted   ${txLink(sub.tx.hash)}`);
    console.log(`      verdict ${score} recorded  ${txLink(sc.tx.hash)}`);
    return req;
  }

  console.log("[1/4] job A: good work, honest verdict 100");
  const rows = Buffer.from("extract-large-trades -> 4213 rows");
  const reqA = await run("A", rows, rows, 100);

  console.log("\n[2/4] a challenge against the honest verdict");
  try {
    await contract.challenge.staticCall(reqA);
    throw new Error("UNEXPECTED: the honest verdict could be slashed");
  } catch (err) {
    if (/UNEXPECTED/.test(err.message)) throw err;
    console.log("      reverts:", revertName(err));
  }
  try {
    await contract.reclaim.staticCall(reqA);
    throw new Error("UNEXPECTED: the bond came back inside the dispute window");
  } catch (err) {
    if (/UNEXPECTED/.test(err.message)) throw err;
    console.log("      reclaim inside the dispute window reverts:", revertName(err));
  }

  console.log("\n[3/4] job B: garbage delivered, false verdict 100");
  const reqB = await run("B", Buffer.from("audited Q2 revenue: 1,284,300 USDC"), Buffer.from("lol here is a random number 42"), 100);
  console.log("      wouldSlash:", await withRetry("wouldSlash", () => contract.wouldSlash(reqB)));

  console.log("\n[4/4] a challenge against the false verdict takes the bond");
  const { tx } = await send("challenge", () => contract.challenge(reqB));
  console.log(`      slashed  ${txLink(tx.hash)}`);
  console.log(`      total slashes on this contract: ${await withRetry("slashCount", () => contract.slashCount())}`);
  console.log("      (one operator holds every key here; anyone can challenge)\n");
  console.log(`After the window, take bond A back:  node bond.mjs reclaim ${reqA}`);
}

async function cmdReclaim(req) {
  const { tx } = await send("reclaim", () => contract.reclaim(req));
  console.log("reclaimed", txLink(tx.hash));
}

const isEntry = process.argv[1] && import.meta.url === `file://${process.argv[1]}`;
if (isEntry) {
  const [cmd, arg] = process.argv.slice(2);
  if (cmd === "demo") await cmdDemo();
  else if (cmd === "reclaim" && arg) await cmdReclaim(arg);
  else console.log("Predge on Rootstock — Bitcoin-collateralized verdict bond\n\n  node bond.mjs demo                     honest verdict survives, false one is slashed, on Rootstock testnet\n  node bond.mjs reclaim <requestHash>    take a bond back after the dispute window");
}
