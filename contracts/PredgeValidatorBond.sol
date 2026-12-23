// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAgentJobV2} from "./v2/interfaces/IAgentJobV2.sol";

/// @title  PredgeValidatorBond
/// @notice Capital behind a verdict. The validation agent's blunt conclusion was that a
///         signed attestation is commodity — every competitor emits the same ed25519 + JCS
///         receipt, so matching the format is worth nothing. The one axis they cannot copy
///         is **skin in the game**: a validator that stakes money it loses if it is caught
///         lying. This contract is that stake, and — because Predge's acceptance test is
///         DETERMINISTIC (the provider submits the sha256 of its work, and it must equal
///         `expected`) — the slash is **trustless**: anyone can prove a dishonest verdict
///         on-chain. No DAO vote, no optimistic dispute, no trusted adjudicator.
///
///         The deliverable is NEVER supplied by the challenger. It is read from the job
///         contract, where the PROVIDER — a different party, a different key — committed it
///         in its own transaction. The slash is therefore a comparison of two independent
///         on-chain commitments, and there is nothing for a challenger to forge.
///
///         Flow, per validation:
///           1. `stakeAndCommit(requestHash, expected, jobId)` — the validator posts a bond
///              and commits the acceptance test (the hash the provider's deliverable must
///              equal) BEFORE the work exists. The job is bound here: its `specHash` must be
///              this `requestHash` and its evaluator must be this validator, so the bond can
///              only ever be attached to a job this validator actually judges.
///           2. `recordScore(requestHash, score)` — the validator records its verdict
///              (100 = delivered / 0 = failed), once the provider has submitted. This is the
///              claim its bond backs. If nothing was submitted by the job's expiry, `release`
///              returns the bond.
///           3. `challenge(requestHash)` — ANYONE can call, with no arguments to forge. The
///              contract reads the deliverable the provider submitted to the job and slashes
///              the bond to the challenger iff the recorded verdict contradicts it:
///                 score 100 but deliverable != expected → falsely passed → SLASH
///                 score 0   but deliverable == expected → falsely failed → SLASH
///              An honest verdict is unslashable: with both sides of the comparison fixed
///              on-chain by two different parties, a challenge against it always reverts.
///           4. `reclaim(requestHash)` — after the dispute window, measured FROM THE VERDICT
///              (`recordScore`), with no successful challenge, the validator withdraws its bond.
///
///         The stake size is the validator's choice per request, and it is an economic floor as
///         much as a moral one: below the gas a challenge costs on that chain, nobody sends one
///         and the bond secures nothing. Demo loops here stake dust deliberately; a production
///         validator sizes the stake far above challenge gas.
///
///         So the validator's attestation is not "trust our signature" — it is "we have
///         staked rBTC that anyone can take if we are wrong, and the test is public and
///         deterministic." That is the credible-commitment the receipt crowd lacks.
///
/// @dev    Bond is native value (rBTC on Rootstock). Deterministic
///         acceptance tests only: `void`/subjective scores are recorded in the ERC-8004
///         registry but are out of scope here, because only a deterministic test can be
///         re-run trustlessly on-chain. Tiny, non-upgradeable, checks-effects-interactions.
contract PredgeValidatorBond {
    struct Stake {
        bytes32 expected; // sha256 the deliverable must match (committed before work)
        uint96 bond; // native value staked behind the verdict
        uint64 stakedAt; // chain time of the commitment
        uint8 score; // recorded verdict: 100 delivered / 0 failed
        bool scored; // true once a verdict is recorded
        bool closed; // true once slashed or reclaimed (permanent)
        uint256 jobId; // the job whose provider-submitted deliverable settles a challenge
        uint64 scoredAt; // chain time the verdict was recorded; the dispute window runs from here
        address staker; // the validator key that posted the bond; only it can score, release or reclaim
    }

    address public owner;
    address public validator;
    IAgentJobV2 public immutable job; // the counterparty contract a challenge reads the deliverable from
    uint64 public disputeWindow; // seconds a verdict stays challengeable after scoring
    uint96 public totalBonded;
    uint64 public slashCount;

    mapping(bytes32 => Stake) public stakes;

    event Committed(bytes32 indexed requestHash, bytes32 expected, uint96 bond, uint64 stakedAt);
    event Scored(bytes32 indexed requestHash, uint8 score, uint64 scoredAt);
    event Slashed(bytes32 indexed requestHash, address indexed challenger, uint96 bond, uint8 recordedScore, bytes32 deliveredHash);
    event Reclaimed(bytes32 indexed requestHash, uint96 bond);
    event Released(bytes32 indexed requestHash, uint96 bond);
    event ValidatorUpdated(address indexed previousValidator, address indexed newValidator);

    error NotOwner();
    error NotValidator();
    error ZeroAddress();
    error ZeroHash();
    error ZeroBond();
    error AlreadyCommitted();
    error NotCommitted();
    error AlreadyScored();
    error NotScored();
    error Closed();
    error BadScore();
    error VerdictHonest();
    error WindowOpen();
    error TransferFailed();
    error JobNotBound();
    error NotSubmitted();
    error ProviderIsValidator();
    error JobNotOpen();
    error BondTooLarge();
    error SameBlock();
    error JobNotExpired();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }
    modifier onlyValidator() {
        if (msg.sender != validator) revert NotValidator();
        _;
    }

    constructor(address validator_, address job_, uint64 disputeWindow_) {
        if (validator_ == address(0) || job_ == address(0)) revert ZeroAddress();
        owner = msg.sender;
        validator = validator_;
        job = IAgentJobV2(job_);
        disputeWindow = disputeWindow_;
    }

    /// @notice Stake a bond and commit the acceptance test, BEFORE the work, against a job.
    /// @dev The job binding is what makes a later challenge unforgeable: the deliverable a
    ///      challenge compares against comes from the provider's own transaction on `job`,
    ///      never from the challenger. Binding is checked here, while the bond is being
    ///      posted, so a validator cannot point its bond at an unrelated job afterwards.
    function stakeAndCommit(bytes32 requestHash, bytes32 expected, uint256 jobId)
        external
        payable
        onlyValidator
    {
        if (expected == bytes32(0)) revert ZeroHash();
        if (msg.value == 0) revert ZeroBond();
        if (msg.value > type(uint96).max) revert BondTooLarge();
        Stake storage s = stakes[requestHash];
        if (s.stakedAt != 0) revert AlreadyCommitted();

        IAgentJobV2.Job memory j = job.getJob(jobId);
        // The job must be the one this verdict is about, and this validator must hold its
        // evaluator seat — otherwise the bond backs a claim about someone else's work.
        if (j.specHash != requestHash || j.evaluator != validator) revert JobNotBound();
        // A validator that is also the provider writes both sides of the comparison and can
        // never be caught, which would make the bond theatre.
        if (j.provider == validator) revert ProviderIsValidator();

        // Once the provider has submitted, a validator could copy the deliverable
        // into `expected` and make any verdict look honest, so the test must be committed first.
        if (j.state != IAgentJobV2.State.Open) revert JobNotOpen();

        s.expected = expected;
        s.bond = uint96(msg.value);
        s.stakedAt = uint64(block.timestamp);
        s.jobId = jobId;
        s.staker = msg.sender;
        totalBonded += uint96(msg.value);

        emit Committed(requestHash, expected, uint96(msg.value), s.stakedAt);
    }

    /// @notice Record the verdict the bond backs. 100 = delivered, 0 = failed.
    /// @dev Reverts until the provider has submitted. A verdict recorded earlier could not be
    ///      challenged yet, so its dispute window could run out before anyone was able to act.
    function recordScore(bytes32 requestHash, uint8 score) external {
        if (score != 0 && score != 100) revert BadScore();
        Stake storage s = stakes[requestHash];
        if (s.stakedAt == 0) revert NotCommitted();
        if (msg.sender != s.staker) revert NotValidator();
        if (s.scored) revert AlreadyScored();
        if (block.timestamp <= s.stakedAt) revert SameBlock();
        _delivered(s.jobId); // reverts NotSubmitted while there is nothing to judge
        s.score = score;
        s.scored = true;
        s.scoredAt = uint64(block.timestamp);
        emit Scored(requestHash, score, uint64(block.timestamp));
    }

    /// @notice Prove the recorded verdict contradicts what the provider actually delivered,
    ///         and take the bond. Takes no evidence from the caller: both sides of the
    ///         comparison are already on-chain, written by two different parties — `expected`
    ///         by the validator when it staked, `deliverable` by the provider when it
    ///         submitted to the job. So there is nothing here to forge, and an honest verdict
    ///         reverts no matter who calls or what they hold.
    function challenge(bytes32 requestHash) external {
        Stake storage s = stakes[requestHash];
        if (s.stakedAt == 0) revert NotCommitted();
        if (!s.scored) revert NotScored();
        if (s.closed) revert Closed();

        bytes32 delivered = _delivered(s.jobId);
        bool matches = delivered == s.expected;
        // A lie is a recorded verdict the provider's own submission contradicts.
        bool lied = (s.score == 100 && !matches) || (s.score == 0 && matches);
        if (!lied) revert VerdictHonest();

        uint96 bond = s.bond;
        s.closed = true; // effects before interaction
        s.bond = 0;
        totalBonded -= bond;
        slashCount += 1;
        emit Slashed(requestHash, msg.sender, bond, s.score, delivered);

        (bool ok, ) = payable(msg.sender).call{value: bond}("");
        if (!ok) revert TransferFailed();
    }

    /// @dev The provider's committed deliverable, or a revert while there is still nothing to
    ///      compare against. `submittedAt` is the test, not the state: a job that expired without
    ///      a submission has nothing to judge, and one that expired after a submission still does.
    ///      Once submitted, `deliverable` is final.
    function _delivered(uint256 jobId) internal view returns (bytes32) {
        IAgentJobV2.Job memory j = job.getJob(jobId);
        if (j.submittedAt == 0) revert NotSubmitted();
        return j.deliverable;
    }

    /// @notice After the dispute window with no successful challenge, the validator
    ///         withdraws its bond — the verdict stood.
    function reclaim(bytes32 requestHash) external {
        Stake storage s = stakes[requestHash];
        if (s.stakedAt == 0) revert NotCommitted();
        if (msg.sender != s.staker) revert NotValidator();
        if (!s.scored) revert NotScored();
        if (s.closed) revert Closed();
        // The dispute window runs from the VERDICT, not the stake. If it ran from `stakedAt`,
        // a validator could stake, let the window elapse, and only then record a score the
        // provider's on-chain deliverable contradicts — reclaiming in the same breath, with
        // no time left for anyone to challenge. `recordScore` has no deadline, so the window
        // has to start when the verdict (the thing a challenge checks) actually exists.
        if (block.timestamp < s.scoredAt + disputeWindow) revert WindowOpen();

        uint96 bond = s.bond;
        s.closed = true;
        s.bond = 0;
        totalBonded -= bond;
        emit Reclaimed(requestHash, bond);

        (bool ok, ) = payable(s.staker).call{value: bond}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Take the bond back when no work was submitted and no verdict was given.
    /// @dev Only once the job has expired. Until then the provider can still submit, and is working
    ///      on the understanding that the bond is there. Without this a provider that never submits would lock the bond forever, since
    ///      `recordScore` needs a submission. No verdict exists here, so nothing goes unbacked.
    ///      The request stays closed: it cannot be staked again.
    function release(bytes32 requestHash) external {
        Stake storage s = stakes[requestHash];
        if (s.stakedAt == 0) revert NotCommitted();
        if (msg.sender != s.staker) revert NotValidator();
        if (s.closed) revert Closed();
        if (s.scored) revert AlreadyScored();
        IAgentJobV2.Job memory j = job.getJob(s.jobId);
        if (j.submittedAt != 0) revert JobNotOpen();
        if (block.timestamp < j.expiredAt) revert JobNotExpired();

        uint96 bond = s.bond;
        s.closed = true;
        s.bond = 0;
        totalBonded -= bond;
        emit Released(requestHash, bond);

        (bool ok, ) = payable(s.staker).call{value: bond}("");
        if (!ok) revert TransferFailed();
    }

    /// @notice Is this verdict slashable right now? A free check before spending gas.
    function wouldSlash(bytes32 requestHash) external view returns (bool) {
        Stake storage s = stakes[requestHash];
        if (!s.scored || s.closed) return false;
        bool matches = _delivered(s.jobId) == s.expected; // scored, so there is a submission
        return (s.score == 100 && !matches) || (s.score == 0 && matches);
    }

    /// @notice Change who can post new bonds. Bonds already posted stay with the key that posted them.
    function setValidator(address newValidator) external onlyOwner {
        if (newValidator == address(0)) revert ZeroAddress();
        emit ValidatorUpdated(validator, newValidator);
        validator = newValidator;
    }
}
