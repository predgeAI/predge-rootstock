// PredgeValidatorBond constructor: (address validator_, address job_, uint64 disputeWindow_)
// `job_` is the AgentJobV2 the bond reads the provider's submission from.
import { readFileSync } from "node:fs";
import { compileAndDeploy } from "./_compile.mjs";
import { env } from "../lib/rsk.mjs";
const e = env();
const validator = e.VALIDATOR_ADDRESS || e.DEPLOYER_ADDRESS;
const job = e.AGENT_JOB_ADDRESS || JSON.parse(readFileSync(new URL("../deploy/AgentJobV2.json", import.meta.url), "utf8")).address;
const disputeWindow = BigInt(e.BOND_DISPUTE_WINDOW || "86400"); // one day
if (disputeWindow < 3600n) {
  console.error("BOND_DISPUTE_WINDOW is under an hour: nobody would have time to challenge a verdict.");
  process.exit(1);
}
await compileAndDeploy({
  sourcePath: new URL("../contracts/PredgeValidatorBond.sol", import.meta.url).pathname,
  contractName: "PredgeValidatorBond",
  args: [validator, job, disputeWindow],
  outFile: "PredgeValidatorBond.json",
});
