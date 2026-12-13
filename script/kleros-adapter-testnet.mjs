// Rootstock TESTNET only: deploy PredgeRealityKlerosAdapter (+ TestRealityArbitrator) against the live
// AgentJobERC20 (USDRIF) escrow and the Reality.eth v3.2 instance already on testnet, then run two
// end-to-end cases on the public testnet:
//   A  objected job -> Reality.eth answer 0 (bonded, unchallenged, timeout) -> executeAnswer -> contractor paid
//   B  objected job -> answer 0 -> client requests arbitration -> test arbitrator rules 1 -> executeAnswer -> client refunded
// Resumable: progress is written to deploy/PredgeRealityKlerosAdapter-testnet.json after every tx.
// Keys are never printed. Needs CONFIRM_TESTNET=rootstock-testnet. Build first: `forge build`.
//
//   CONFIRM_TESTNET=rootstock-testnet node script/kleros-adapter-testnet.mjs
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { Contract, ContractFactory, Wallet, parseEther, keccak256, toUtf8Bytes, sha256, AbiCoder, zeroPadValue, toBeHex } from "ethers";
import { env, makeProvider, makeSigner, CHAIN_ID, txLink } from "../lib/rsk.mjs";

if (process.env.CONFIRM_TESTNET !== "rootstock-testnet") throw new Error("set CONFIRM_TESTNET=rootstock-testnet");

const ROOT = new URL("..", import.meta.url).pathname;
// RPC_OVERRIDE (e.g. an anvil fork of testnet) is a rehearsal: its state goes to a *.local.json (git-ignored).
const FORK = process.env.RPC_OVERRIDE;
const STATE = join(ROOT, FORK ? "deploy/PredgeRealityKlerosAdapter-testnet.fork.local.json" : "deploy/PredgeRealityKlerosAdapter-testnet.json");
const ESCROW = JSON.parse(readFileSync(join(ROOT, "deploy/AgentJobERC20-USDRIF.json"), "utf8"));
const REALITY = "0xD9C19E152948FF34A817c75D022af9b7Ac8BD5bA"; // Reality.eth v3.2, chain 31 (RealityETH registry)
const POLICY_COMMIT = "9398be384ebba0153ca50350aba4746d177df5e2";
const POLICY_URI = `https://github.com/predgeAI/predge-rootstock/blob/${POLICY_COMMIT}/docs/kleros/staged-payment-policy.md`;
const POLICY_SHA256 = sha256(readFileSync(join(ROOT, "docs/kleros/staged-payment-policy.md")));
const OBJECTION_PERIOD = 10n * 86400n; // as the live evaluator (10 days)
const ANSWER_TIMEOUT = 300; // TESTNET demo value: 5 minutes
const MIN_BOND = 10n ** 12n; // 0.000001 tRBTC
const AMOUNT = 10n ** 18n; // 1 USDRIF per job

const provider = makeProvider(FORK || env().ROOTSTOCK_RPC);
const net = await provider.getNetwork();
if (net.chainId !== BigInt(CHAIN_ID)) throw new Error(`wrong chain ${net.chainId}`);

const envKey = /^PRIVATE_KEY=(0x[0-9a-fA-F]{64})$/m.exec(readFileSync(join(ROOT, ".env"), "utf8"))[1];
const keysDir = process.env.PREDGE_RSK_KEYS || join(homedir(), ".predge-rsk");
const roles = JSON.parse(readFileSync(join(keysDir, "testnet-roles.json"), "utf8"));
const holderKey = JSON.parse(readFileSync(join(keysDir, "testnet-deployer.json"), "utf8")).privateKey;
const W = {
  deployer: await makeSigner(envKey, provider), // also owner of the test arbitrator and the Reality.eth answerer
  client: await makeSigner(roles.client.privateKey, provider),
  provider: await makeSigner(roles.provider.privateKey, provider),
  holder: await makeSigner(holderKey, provider), // holds testnet USDRIF
};

if (FORK) for (const w of Object.values(W)) await provider.send("anvil_setBalance", [w.address, "0xde0b6b3a7640000"]); // rehearsal gas only

const S = existsSync(STATE) ? JSON.parse(readFileSync(STATE, "utf8")) : { chainId: CHAIN_ID, txs: {} };
const save = () => writeFileSync(STATE, JSON.stringify(S, null, 2) + "\n");
const art = (n) => JSON.parse(readFileSync(join(ROOT, `out/${n}.sol/${n}.json`), "utf8"));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function step(key, fn) {
  if (S.txs[key]) { console.log(`= ${key} ${S.txs[key]}`); return null; }
  const tx = await fn();
  const rc = await tx.wait();
  if (rc.status !== 1) throw new Error(`${key} failed ${tx.hash}`);
  S.txs[key] = tx.hash;
  save();
  console.log(`+ ${key} ${txLink(tx.hash)}`);
  return rc;
}

const erc20 = ["function approve(address,uint256) returns (bool)", "function transfer(address,uint256) returns (bool)", "function balanceOf(address) view returns (uint256)"];
const tokenAs = (w) => new Contract(ESCROW.token, erc20, w);

// ---------------------------------------------------------------- funding (testnet coins only)
await step("fund_client_usdrif", () => tokenAs(W.holder).transfer(W.client.address, 2n * AMOUNT));
await step("fund_client_rbtc", () => W.deployer.sendTransaction({ to: W.client.address, value: parseEther("0.00002") }));
await step("fund_provider_rbtc", () => W.deployer.sendTransaction({ to: W.provider.address, value: parseEther("0.00001") }));

// ---------------------------------------------------------------- deploy
if (!S.testArbitrator) {
  const a = art("TestRealityArbitrator");
  const c = await new ContractFactory(a.abi, a.bytecode.object, W.deployer).deploy(REALITY);
  await c.waitForDeployment();
  S.testArbitrator = await c.getAddress();
  S.txs.deploy_testArbitrator = c.deploymentTransaction().hash;
  save();
  console.log(`+ TestRealityArbitrator ${S.testArbitrator}`);
}
if (!S.adapter) {
  const a = art("PredgeRealityKlerosAdapter");
  const c = await new ContractFactory(a.abi, a.bytecode.object, W.deployer).deploy(
    REALITY, S.testArbitrator, ESCROW.agentJobERC20, OBJECTION_PERIOD, ANSWER_TIMEOUT, MIN_BOND, POLICY_URI, POLICY_SHA256
  );
  await c.waitForDeployment();
  S.adapter = await c.getAddress();
  S.txs.deploy_adapter = c.deploymentTransaction().hash;
  S.evaluator = await c.evaluator();
  Object.assign(S, {
    realityEth: REALITY, escrow: ESCROW.agentJobERC20, token: ESCROW.token, policyURI: POLICY_URI, policySha256: POLICY_SHA256,
    objectionPeriodSeconds: Number(OBJECTION_PERIOD), answerTimeoutSeconds: ANSWER_TIMEOUT, minBondWei: MIN_BOND.toString(),
    deployer: W.deployer.address, compiler: "solc 0.8.26, optimizer 200 runs, evm cancun (foundry.toml)",
  });
  save();
  console.log(`+ PredgeRealityKlerosAdapter ${S.adapter} (evaluator ${S.evaluator})`);
}

const adapterAbi = art("PredgeRealityKlerosAdapter").abi;
const evalAbi = art("PredgeNoObjectionEvaluator").abi;
const jobAbi = art("AgentJobERC20").abi;
const arbAbi = art("TestRealityArbitrator").abi;
const realityAbi = art("IRealityETH").abi;
const adapter = new Contract(S.adapter, adapterAbi, W.deployer);
const ev = new Contract(S.evaluator, evalAbi, provider);
const job = new Contract(ESCROW.agentJobERC20, jobAbi, provider);
const reality = new Contract(REALITY, realityAbi, provider);

const checklist = keccak256(toUtf8Bytes("Predge Kleros adapter testnet e2e checklist v1"));
const files = ["before.jpg", "after.jpg"].map((f) => sha256(toUtf8Bytes(f)));
const manifest = AbiCoder.defaultAbiCoder().encode(["bytes32", "bytes32[]"], [checklist, files]);

async function runCase(name, answerAfterArbitration) {
  const C = (S[name] ??= {});
  const k = (s) => `${name}_${s}`;
  if (C.jobId === undefined) {
    const spec = await ev.specHashFor(checklist, files.length);
    await step(k("approve"), () => tokenAs(W.client).approve(ESCROW.agentJobERC20, AMOUNT));
    const expiry = BigInt(Math.floor(Date.now() / 1000) + 7 * 86400);
    const rc = await step(k("createJob"), () => job.connect(W.client).createJob(W.provider.address, S.evaluator, spec, expiry, AMOUNT));
    C.jobId = Number(rc.logs.map((l) => { try { return job.interface.parseLog(l); } catch { return null; } }).find((e) => e?.name === "JobCreated").args.jobId);
    save();
  }
  const id = C.jobId;
  console.log(`  ${name}: job ${id}`);
  await step(k("submit"), () => job.connect(W.provider).submit(id, sha256(manifest), manifest));
  await step(k("object"), () => ev.connect(W.client).object(id, keccak256(toUtf8Bytes(`${name}: objection to item 2 (after.jpg)`))));
  if (!C.questionId) {
    await step(k("requestArbitration"), () => adapter.connect(W.deployer).requestArbitration(id));
    C.questionId = (await adapter.arbitrationOf(id)).questionId;
    save();
  }
  const q = C.questionId;
  console.log(`  ${name}: question ${q}`);
  await step(k("submitAnswer0"), () => reality.connect(W.deployer).submitAnswer(q, zeroPadValue(toBeHex(0), 32), 0, { value: MIN_BOND }));
  if (answerAfterArbitration !== undefined) {
    const arb = new Contract(S.testArbitrator, arbAbi, provider);
    await step(k("arbitrationRequest"), () => arb.connect(W.client).requestArbitration(q, 0));
    await step(k("arbitratorRules"), () => arb.connect(W.deployer).rule(q, zeroPadValue(toBeHex(answerAfterArbitration), 32), W.client.address));
  } else {
    while (!(await reality.isFinalized(q))) { console.log("  waiting for the Reality.eth timeout…"); await sleep(30000); }
  }
  C.finalAnswer = await reality.resultFor(q);
  await step(k("executeAnswer"), () => adapter.connect(W.deployer).executeAnswer(id));
  const j = await job.getJob(id);
  C.finalState = ["None", "Open", "Submitted", "Completed", "Rejected", "Expired"][Number(j.state)];
  save();
}

await runCase("caseA_answer0_pays_contractor");
await runCase("caseB_arbitrated_1_refunds_client", 1);

// withdraw the credits so the tokens visibly move
const creditP = await job.credit(W.provider.address);
if (creditP > 0n) await step("caseA_provider_withdraw", () => job.connect(W.provider).withdraw());
const creditC = await job.credit(W.client.address);
if (creditC > 0n) await step("caseB_client_withdraw", () => job.connect(W.client).withdraw());
S.finalBalances = {
  client: (await tokenAs(provider).balanceOf(W.client.address)).toString(),
  provider: (await tokenAs(provider).balanceOf(W.provider.address)).toString(),
};
S.completedAt = new Date().toISOString();
save();
console.log(JSON.stringify(S, null, 2));
