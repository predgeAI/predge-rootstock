// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAgentJobV2} from "../v2/interfaces/IAgentJobV2.sol";
import {PredgeNoObjectionEvaluator} from "../rsk-poc/PredgeNoObjectionEvaluator.sol";
import {IRealityETH} from "./IRealityETH.sol";

/// @title  PredgeRealityKlerosAdapter
/// @notice Decides an OBJECTED stage of Predge's staged-payment escrow with a Reality.eth question whose
///         arbitrator is Kleros, instead of with a reviewer wallet. Implements sections 4 and 5 of the Predge
///         staged-payment policy (docs/kleros/staged-payment-policy.md; its URL and sha256 are fixed at deploy
///         and written into every question).
///
///         Wiring, without changing the escrow or the evaluator:
///           The constructor deploys its own, unchanged `PredgeNoObjectionEvaluator` for the escrow, with
///           `reviewer = this adapter`. Jobs that want Kleros arbitration name THAT evaluator (`evaluator()`)
///           in `createJob`. For them the release-on-silence path is unchanged, and the only way to decide an
///           objection is the answer to the job's Reality.eth question, executed here.
///
///         Per objected job:
///           1. Anyone calls `requestArbitration(jobId)` (payable: any value is forwarded to Reality.eth as the
///              question bounty, which also covers an arbitrator question fee if one is set). The adapter asks
///              one single-select question (template 2): outcome 0 "Evidenced", outcome 1 "Not evidenced".
///           2. Answers are given on Reality.eth with bonds; a disputed answer goes to the arbitrator.
///           3. Once the question is final, anyone calls `executeAnswer(jobId)`:
///                0  -> evaluator.resolve(jobId, payProvider = true,  decisionHash)  contractor credited
///                1  -> evaluator.resolve(jobId, payProvider = false, decisionHash)  client credited
///                anything else (Invalid = 0xff..ff, settled-too-soon = 0xff..fe, other values) -> reverts,
///                nothing happens; at the end of the decision window anyone calls `claimRefund` on the escrow.
///              If no final answer exists before the decision window ends, `executeAnswer` reverts and the
///              client is refunded by `claimRefund` (the escrow default).
///
///         The adapter holds no escrow funds. It has no owner, no admin and no mutable parameter.
///         UNAUDITED. Rootstock testnet only until audited.
contract PredgeRealityKlerosAdapter {
    /// @notice Reality.eth built-in template 2: single-select ("title", outcomes, description, lang).
    uint256 public constant TEMPLATE_SINGLE_SELECT = 2;
    bytes32 public constant ANSWER_EVIDENCED = bytes32(uint256(0));
    bytes32 public constant ANSWER_NOT_EVIDENCED = bytes32(uint256(1));
    bytes32 public constant ANSWER_INVALID = bytes32(type(uint256).max);
    bytes32 public constant DECISION_TAG = keccak256("predge.kleros-adapter.reality-answer.v1");

    IRealityETH public immutable realitio;
    /// @notice The arbitrator named in every question (Kleros on mainnet).
    address public immutable arbitrator;
    IAgentJobV2 public immutable escrow;
    /// @notice The evaluator this adapter deployed and reviews for. Jobs must name it.
    PredgeNoObjectionEvaluator public immutable evaluator;
    /// @notice Reality.eth answer timeout (seconds an unchallenged answer needs to become final).
    uint32 public immutable answerTimeout;
    /// @notice Minimum first bond on each question (native coin, wei).
    uint256 public immutable minBond;
    /// @notice sha256 of the policy file, written into every question.
    bytes32 public immutable policyHash;
    /// @notice Where the policy file is published, written into every question.
    string public policyURI;

    struct Arbitration {
        bytes32 questionId;
        uint64 requestedAt;
        bool executed;
    }

    mapping(uint256 => Arbitration) private _arbitrations;

    event ArbitrationRequested(uint256 indexed jobId, bytes32 indexed questionId, address indexed requester, string question);
    event AnswerExecuted(uint256 indexed jobId, bytes32 indexed questionId, bytes32 answer, bool paidProvider, bytes32 decisionHash);

    error ZeroAddress();
    error BadTimeout();
    error EmptyPolicy();
    error NotOurJob();
    error BadState();
    error NoObjection();
    error AlreadyResolved();
    error AlreadyRequested();
    error NotRequested();
    error AlreadyExecuted();
    error NotFinalized();
    error DecisionWindowOver();
    error NoActionableAnswer(bytes32 answer);

    /// @param realitio_       Reality.eth v3 (native bonds)
    /// @param arbitrator_     arbitrator named in every question (Kleros on mainnet; a test arbitrator on testnet)
    /// @param escrow_         the AgentJobERC20 (or AgentJobV2) escrow
    /// @param objectionPeriod_ objection period of the evaluator this adapter deploys (must be < escrow window)
    /// @param answerTimeout_  Reality.eth timeout; must leave room inside the decision window
    /// @param minBond_        minimum first answer bond (wei)
    /// @param policyURI_      URL of the policy file
    /// @param policyHash_     sha256 of the policy file
    constructor(
        address realitio_,
        address arbitrator_,
        address escrow_,
        uint64 objectionPeriod_,
        uint32 answerTimeout_,
        uint256 minBond_,
        string memory policyURI_,
        bytes32 policyHash_
    ) {
        if (realitio_ == address(0) || arbitrator_ == address(0) || escrow_ == address(0)) revert ZeroAddress();
        if (bytes(policyURI_).length == 0 || policyHash_ == bytes32(0)) revert EmptyPolicy();
        // The evaluator checks objectionPeriod_ < window (BadPeriod). The answer must also fit after it.
        PredgeNoObjectionEvaluator ev = new PredgeNoObjectionEvaluator(escrow_, address(this), objectionPeriod_);
        if (answerTimeout_ == 0 || uint256(answerTimeout_) >= ev.evaluationWindow() - objectionPeriod_) revert BadTimeout();
        realitio = IRealityETH(realitio_);
        arbitrator = arbitrator_;
        escrow = IAgentJobV2(escrow_);
        evaluator = ev;
        answerTimeout = answerTimeout_;
        minBond = minBond_;
        policyURI = policyURI_;
        policyHash = policyHash_;
    }

    // ---------------------------------------------------------------- views

    function arbitrationOf(uint256 jobId) external view returns (Arbitration memory) {
        return _arbitrations[jobId];
    }

    /// @notice End of the job's decision window (escrow `submittedAt + evaluationWindow`); 0 if not submitted.
    function decisionDeadline(uint256 jobId) public view returns (uint256) {
        IAgentJobV2.Job memory j = escrow.getJob(jobId);
        return j.submittedAt == 0 ? 0 : uint256(j.submittedAt) + evaluator.evaluationWindow();
    }

    /// @notice The exact Reality.eth question string (template 2 parameters) for a job.
    function questionText(uint256 jobId) public view returns (string memory) {
        IAgentJobV2.Job memory j = escrow.getJob(jobId);
        bytes32 objectionHash = evaluator.objectionOf(jobId).hash;
        string memory sep = unicode"␟";
        string memory title = string.concat(
            "Job ",
            _uint(jobId),
            " on ",
            _hex(abi.encodePacked(address(escrow))),
            ", Rootstock (chain ",
            _uint(block.chainid),
            "). For each checklist item named in the client's objection, does the contractor's submitted file show what the agreed checklist requires for that item, and was the package submitted before the job's deadline?"
        );
        string memory description = string.concat(
            "Answer under the Predge staged-payment policy: ",
            policyURI,
            " (sha256 ",
            _hex(abi.encodePacked(policyHash)),
            "). Evidenced = every item named in the objection is evidenced as the checklist requires; Not evidenced = at least one is missing or does not show what the checklist requires; Invalid = cannot be answered from the record. Record anchors: specHash ",
            _hex(abi.encodePacked(j.specHash)),
            ", deliverable ",
            _hex(abi.encodePacked(j.deliverable)),
            ", objection ",
            _hex(abi.encodePacked(objectionHash)),
            ", evaluator ",
            _hex(abi.encodePacked(address(evaluator))),
            "."
        );
        return string.concat(title, sep, unicode"\"Evidenced\",\"Not evidenced\"", sep, description, sep, "en");
    }

    // ---------------------------------------------------------------- actions

    /// @notice Ask the Reality.eth question for an objected job. Anyone may call, once per job, before the
    ///         decision window ends. `msg.value` is forwarded as the question bounty.
    function requestArbitration(uint256 jobId) external payable returns (bytes32 questionId) {
        _checkOpenObjection(jobId);
        Arbitration storage a = _arbitrations[jobId];
        if (a.questionId != bytes32(0)) revert AlreadyRequested();
        if (block.timestamp >= decisionDeadline(jobId)) revert DecisionWindowOver();

        string memory q = questionText(jobId);
        // nonce = jobId: the question id is unique per (adapter, job) and cannot be pre-empted by anyone else,
        // because Reality.eth hashes msg.sender (this adapter) into it.
        questionId = realitio.askQuestionWithMinBond{value: msg.value}(
            TEMPLATE_SINGLE_SELECT, q, arbitrator, answerTimeout, 0, jobId, minBond
        );
        a.questionId = questionId;
        a.requestedAt = uint64(block.timestamp);
        emit ArbitrationRequested(jobId, questionId, msg.sender, q);
    }

    /// @notice Execute the final Reality.eth answer for a job. Anyone may call, once, before the decision
    ///         window ends. 0 pays the contractor, 1 refunds the client; anything else reverts (no action).
    function executeAnswer(uint256 jobId) external {
        Arbitration storage a = _arbitrations[jobId];
        bytes32 qid = a.questionId;
        if (qid == bytes32(0)) revert NotRequested();
        if (a.executed) revert AlreadyExecuted();
        _checkOpenObjection(jobId);
        if (block.timestamp >= decisionDeadline(jobId)) revert DecisionWindowOver();
        if (!realitio.isFinalized(qid)) revert NotFinalized();

        bytes32 answer = realitio.resultFor(qid);
        bool payProvider;
        if (answer == ANSWER_EVIDENCED) payProvider = true;
        else if (answer == ANSWER_NOT_EVIDENCED) payProvider = false;
        else revert NoActionableAnswer(answer);

        a.executed = true;
        bytes32 decisionHash = keccak256(abi.encode(DECISION_TAG, block.chainid, address(realitio), qid, answer));
        emit AnswerExecuted(jobId, qid, answer, payProvider, decisionHash);
        evaluator.resolve(jobId, payProvider, decisionHash);
    }

    // ---------------------------------------------------------------- internals

    function _checkOpenObjection(uint256 jobId) private view {
        IAgentJobV2.Job memory j = escrow.getJob(jobId);
        if (j.evaluator != address(evaluator)) revert NotOurJob();
        if (j.state != IAgentJobV2.State.Submitted) revert BadState();
        PredgeNoObjectionEvaluator.Objection memory o = evaluator.objectionOf(jobId);
        if (o.hash == bytes32(0)) revert NoObjection();
        if (o.resolved) revert AlreadyResolved();
    }

    function _uint(uint256 v) private pure returns (string memory) {
        if (v == 0) return "0";
        uint256 len;
        for (uint256 t = v; t != 0; t /= 10) ++len;
        bytes memory b = new bytes(len);
        for (; v != 0; v /= 10) b[--len] = bytes1(uint8(48 + (v % 10)));
        return string(b);
    }

    function _hex(bytes memory data) private pure returns (string memory) {
        bytes16 digits = "0123456789abcdef";
        bytes memory out = new bytes(2 + data.length * 2);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i; i < data.length; ++i) {
            out[2 + 2 * i] = digits[uint8(data[i]) >> 4];
            out[3 + 2 * i] = digits[uint8(data[i]) & 0x0f];
        }
        return string(out);
    }
}
