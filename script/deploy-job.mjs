// AgentJobV2 constructor: (uint64 evaluationWindow_), the seconds an evaluator has to decide after a submission.
import { compileAndDeploy } from "./_compile.mjs";
import { env } from "../lib/rsk.mjs";
await compileAndDeploy({
  sourcePath: new URL("../contracts/v2/AgentJobV2.sol", import.meta.url).pathname,
  contractName: "AgentJobV2",
  args: [BigInt(env().JOB_EVALUATION_WINDOW || "604800")], // seven days
  outFile: "AgentJobV2.json",
});
