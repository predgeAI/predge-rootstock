# Predge staged-payment policy for Kleros arbitration (rules, v0.1)

This file is the policy referenced on-chain by `PredgeRealityKlerosAdapter`: every Reality.eth question the
adapter asks carries this file's URL and its sha256. It holds the rules jurors apply (sections 2 to 5 of the
v0.1 draft sent to Kleros on 9 December 2026). Status, open questions and contacts live outside this file.

Scope: a client pays a contractor in stages. Each stage is one escrow job on Rootstock in USDRIF
(`AgentJobERC20`), with its own amount, deadline and evidence checklist. This policy covers one question only:
**a client objected to a stage, so who gets that stage's money?** It does not cover the quality of the work,
damages, delays beyond the agreed deadline, or anything outside the stage's escrow.

## 2. How a stage works today (on-chain)

1. **Agreement.** Client and contractor agree a checklist of required evidence for the stage, with *n* items (for example "photo of the excavation before backfilling, from the north corner"). The checklist document is hashed. The client creates the job with that hash and *n*, and escrows the amount.
2. **Submission.** Before the deadline, the contractor submits one file hash per checklist item. The contract checks the package on-chain: bound to the committed checklist, exactly *n* items, none empty.
3. **Silence pays.** If the client does not object within the **objection period** (10 days on testnet), anyone can release the money to the contractor. Release needs the complete package; an incomplete one cannot be released and ends in the refund of step 5. If the contractor submits nothing before the deadline, the client is refunded after it.
4. **Objection holds.** If the client objects in time (the written objection is hashed on-chain), the money is held. Only the decision under this policy can move it.
5. **No decision refunds.** If nothing is decided before the job's **decision window** ends (24 days after submission on testnet), anyone can refund the client. That is the contract's default.

## 3. The record jurors decide from

Jurors decide only from these documents, all bound by hash to the on-chain job:

| Document | Who provides it | On-chain anchor |
|---|---|---|
| Evidence checklist (items, what each must show, deadline) | both parties, agreed before the job | `specHash` in the job |
| Submitted files, one per checklist item | contractor | file hashes in the submitted manifest |
| Written objection naming the checklist items it disputes | client | objection hash |
| Contractor's response (optional) | contractor | submitted as Kleros evidence |
| Job timestamps (created, submitted, objected) | contract | block times |

A document whose hash does not match its anchor is ignored. Files are shared with jurors as Kleros evidence (ERC-1497). Parties should know that evidence submitted this way becomes public.

## 4. The question

Asked through Reality.eth, single select, with this arbitrator and the policy URL:

> Job [jobId] on [escrow address], Rootstock. For each checklist item named in the client's objection, does the contractor's submitted file show what the agreed checklist requires for that item, and was the package submitted before the job's deadline?

Jurors answer from the record only:
- **Per item.** Does the submitted file show what the checklist says it must show (the right subject, viewpoint and stage of work, as written)? A missing file, a file with a different subject, or a hash that does not match counts as not evidenced.
- **On time.** The contract already rejects late submissions, so a submitted package is on time. If the checklist sets an earlier time for a specific item, that time applies.
- **Not decided:** whether the work itself was done well, whether the price was fair, or anything the checklist does not ask for. An objection that disputes only the quality of the work, with every named item evidenced, resolves for the contractor.

## 5. Answers and what the contract does

| Answer | Meaning | What the adapter does | Who gets the money |
|---|---|---|---|
| **0: Evidenced** | Every item named in the objection is evidenced as the checklist requires, and the package was on time | calls `resolve(jobId, payProvider = true, answerHash)` | Contractor (credited, then withdraws) |
| **1: Not evidenced** | At least one item named in the objection is missing or does not show what the checklist requires | calls `resolve(jobId, payProvider = false, answerHash)` | Client (refunded) |
| **Invalid** (`0xff…ff`) | The question cannot be answered from the record: the checklist is too vague to apply, the record is incomplete or tampered, or the objection names no checklist item | does nothing; at the end of the decision window anyone calls `claimRefund` | Client (contract default) |
| **No final answer in time** | Reality.eth or Kleros has not finalized before the decision window ends | does nothing; anyone calls `claimRefund` | Client (contract default) |

The answer is all-or-nothing per stage, because one stage is one escrow. Parties who want partial payment should split the work into smaller stages, each with its own checklist.

