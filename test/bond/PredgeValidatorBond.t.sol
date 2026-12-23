// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PredgeValidatorBond} from "../../contracts/PredgeValidatorBond.sol";
import {AgentJobV2} from "../../contracts/v2/AgentJobV2.sol";
import {MockJob} from "./mocks/MockJob.sol";
import {ToggleReceiver, Reenterer} from "./utils/Actors.sol";

contract ReleaseReenterer {
    PredgeValidatorBond b;
    bytes32 r;

    function stake(PredgeValidatorBond bond, bytes32 req, uint256 id, uint256 v) external {
        bond.stakeAndCommit{value: v}(req, keccak256("expected"), id);
    }

    function release(PredgeValidatorBond bond, bytes32 req) external {
        (b, r) = (bond, req);
        bond.release(req);
    }

    receive() external payable {
        b.release(r);
    }
}

contract PredgeValidatorBondTest is Test {
    PredgeValidatorBond bond;
    AgentJobV2 job;
    address owner = makeAddr("owner");
    address val = makeAddr("validator");
    address val2 = makeAddr("validator2");
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address anyone = makeAddr("anyone");
    uint64 constant WINDOW = 1 days;
    uint64 constant EVAL_WINDOW = 7 days;
    uint64 constant EXPIRY = 30 days;
    bytes32 constant REQ = keccak256("request");
    bytes32 constant GOOD = keccak256("expected deliverable");
    bytes32 constant BAD = keccak256("garbage");
    uint96 constant B = 1 ether;
    uint256 jobId;

    event Committed(bytes32 indexed requestHash, bytes32 expected, uint96 bond, uint64 stakedAt);
    event Scored(bytes32 indexed requestHash, uint8 score, uint64 scoredAt);
    event Slashed(bytes32 indexed requestHash, address indexed challenger, uint96 bond, uint8 recordedScore, bytes32 deliveredHash);
    event Reclaimed(bytes32 indexed requestHash, uint96 bond);
    event Released(bytes32 indexed requestHash, uint96 bond);
    event ValidatorUpdated(address indexed previousValidator, address indexed newValidator);

    function setUp() public {
        vm.warp(1_700_000_000);
        job = new AgentJobV2(EVAL_WINDOW);
        vm.prank(owner);
        bond = new PredgeValidatorBond(val, address(job), WINDOW);
        vm.deal(val, 1_000 ether);
        vm.deal(client, 1_000 ether);
        jobId = _newJob(REQ, val);
    }

    function _newJob(bytes32 spec, address evaluator) internal returns (uint256 id) {
        vm.prank(client);
        id = job.createJob{value: 1 ether}(provider, evaluator, spec, uint64(block.timestamp) + EXPIRY);
    }

    function _stake() internal {
        vm.prank(val);
        bond.stakeAndCommit{value: B}(REQ, GOOD, jobId);
    }

    function _submit(bytes32 d) internal {
        vm.prank(provider);
        job.submit(jobId, d, "");
    }

    /// A verdict is only accepted after the block of the stake, so move on by one Rootstock block.
    function _score(uint8 s) internal {
        vm.warp(block.timestamp + 30);
        vm.prank(val);
        bond.recordScore(REQ, s);
    }

    function _stakeSubmitScore(bytes32 d, uint8 s) internal {
        _stake();
        _submit(d);
        _score(s);
    }

    function _stake_() internal view returns (PredgeValidatorBond.Stake memory) {
        return _stakeOf(REQ);
    }

    function _stakeOf(bytes32 req) internal view returns (PredgeValidatorBond.Stake memory) {
        (bool ok, bytes memory d) = address(bond).staticcall(abi.encodeCall(bond.stakes, (req)));
        assertTrue(ok);
        return abi.decode(d, (PredgeValidatorBond.Stake));
    }

    // ───────────── constructor / admin ─────────────
    function test_constructor() public view {
        assertEq(bond.owner(), owner);
        assertEq(bond.validator(), val);
        assertEq(address(bond.job()), address(job));
        assertEq(bond.disputeWindow(), WINDOW);
        assertEq(bond.totalBonded(), 0);
    }

    function test_constructor_revert_zeroValidator() public {
        vm.expectRevert(PredgeValidatorBond.ZeroAddress.selector);
        new PredgeValidatorBond(address(0), address(job), WINDOW);
    }

    function test_constructor_revert_zeroJob() public {
        vm.expectRevert(PredgeValidatorBond.ZeroAddress.selector);
        new PredgeValidatorBond(val, address(0), WINDOW);
    }

    function test_setValidator() public {
        vm.expectEmit(true, true, false, false, address(bond));
        emit ValidatorUpdated(val, val2);
        vm.prank(owner);
        bond.setValidator(val2);
        assertEq(bond.validator(), val2);
    }

    function test_setValidator_revert_notOwner() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotOwner.selector);
        bond.setValidator(val2);
    }

    function test_setValidator_revert_zero() public {
        vm.prank(owner);
        vm.expectRevert(PredgeValidatorBond.ZeroAddress.selector);
        bond.setValidator(address(0));
    }

    // ───────────── stakeAndCommit ─────────────
    function test_stake_records() public {
        vm.expectEmit(true, false, false, true, address(bond));
        emit Committed(REQ, GOOD, B, uint64(block.timestamp));
        _stake();
        PredgeValidatorBond.Stake memory s = _stake_();
        assertEq(s.expected, GOOD);
        assertEq(s.bond, B);
        assertEq(s.stakedAt, block.timestamp);
        assertEq(s.jobId, jobId);
        assertFalse(s.scored);
        assertFalse(s.closed);
        assertEq(bond.totalBonded(), B);
        assertEq(address(bond).balance, B);
    }

    function test_stake_revert_notValidator() public {
        vm.deal(anyone, 1 ether);
        vm.prank(anyone);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, jobId);
    }

    function test_stake_revert_zeroExpected() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.ZeroHash.selector);
        bond.stakeAndCommit{value: B}(REQ, bytes32(0), jobId);
    }

    function test_stake_revert_zeroBond() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.ZeroBond.selector);
        bond.stakeAndCommit(REQ, GOOD, jobId);
    }

    function test_stake_revert_alreadyCommitted() public {
        _stake();
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.AlreadyCommitted.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, jobId);
    }

    function test_stake_revert_specMismatch() public {
        uint256 other = _newJob(keccak256("other spec"), val);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotBound.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, other);
    }

    function test_stake_revert_evaluatorMismatch() public {
        uint256 other = _newJob(REQ, anyone);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotBound.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, other);
    }

    function test_stake_revert_nonexistentJob() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotBound.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, 999);
    }

    /// AgentJobV2 already refuses such a job; the bond checks again, for any other job contract.
    function test_stake_revert_providerIsValidator() public {
        vm.prank(client);
        vm.expectRevert(AgentJobV2.EvaluatorNotIndependent.selector);
        job.createJob{value: 1}(val, val, REQ, uint64(block.timestamp) + EXPIRY);
        MockJob mj = new MockJob();
        PredgeValidatorBond b2 = new PredgeValidatorBond(val, address(mj), WINDOW);
        mj.set(1, val, val, REQ, 0, 1);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.ProviderIsValidator.selector);
        b2.stakeAndCommit{value: B}(REQ, GOOD, 1);
    }

    /// The test must be committed before the work: once a deliverable is public, a validator
    /// could copy it into `expected` and make any verdict look honest.
    function test_stake_revert_afterSubmission() public {
        _submit(BAD);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotOpen.selector);
        bond.stakeAndCommit{value: B}(REQ, BAD, jobId);
    }

    function test_stake_revert_bondAbove96Bits() public {
        uint256 v = uint256(type(uint96).max) + 1;
        vm.deal(val, v);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.BondTooLarge.selector);
        bond.stakeAndCommit{value: v}(REQ, GOOD, jobId);
    }

    // ───────────── recordScore ─────────────
    function test_score_records() public {
        _stake();
        _submit(GOOD);
        vm.warp(block.timestamp + 10);
        vm.expectEmit(true, false, false, true, address(bond));
        emit Scored(REQ, 100, uint64(block.timestamp));
        vm.prank(val);
        bond.recordScore(REQ, 100);
        PredgeValidatorBond.Stake memory s = _stake_();
        assertTrue(s.scored);
        assertEq(s.score, 100);
        assertEq(s.scoredAt, block.timestamp);
    }

    function test_score_zeroAllowed() public {
        _stake();
        _submit(BAD);
        _score(0);
        assertTrue(_stake_().scored);
    }

    function testFuzz_score_revert_badScore(uint8 s) public {
        vm.assume(s != 0 && s != 100);
        _stake();
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.BadScore.selector);
        bond.recordScore(REQ, s);
    }

    function test_score_revert_notValidator() public {
        _stake();
        vm.prank(anyone);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.recordScore(REQ, 100);
    }

    function test_score_revert_notCommitted() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotCommitted.selector);
        bond.recordScore(REQ, 100);
    }

    function test_score_revert_alreadyScored() public {
        _stake();
        _submit(GOOD);
        _score(100);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.AlreadyScored.selector);
        bond.recordScore(REQ, 0);
    }

    // ───────────── challenge ─────────────
    function test_challenge_revert_notCommitted() public {
        vm.expectRevert(PredgeValidatorBond.NotCommitted.selector);
        bond.challenge(REQ);
    }

    function test_challenge_revert_notScored() public {
        _stake();
        _submit(BAD);
        vm.expectRevert(PredgeValidatorBond.NotScored.selector);
        bond.challenge(REQ);
    }

    /// A verdict before delivery cannot be challenged, so it must not be recordable at all.
    function test_score_revert_beforeSubmission() public {
        _stake();
        vm.warp(block.timestamp + 30);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotSubmitted.selector);
        bond.recordScore(REQ, 100);
    }

    function test_challenge_revert_honestPass() public {
        _stakeSubmitScore(GOOD, 100);
        vm.expectRevert(PredgeValidatorBond.VerdictHonest.selector);
        bond.challenge(REQ);
    }

    function test_challenge_revert_honestFail() public {
        _stakeSubmitScore(BAD, 0);
        vm.expectRevert(PredgeValidatorBond.VerdictHonest.selector);
        bond.challenge(REQ);
    }

    function test_challenge_slashesFalsePass() public {
        _stakeSubmitScore(BAD, 100);
        assertTrue(bond.wouldSlash(REQ));
        vm.expectEmit(true, true, false, true, address(bond));
        emit Slashed(REQ, anyone, B, 100, BAD);
        vm.prank(anyone);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
        assertEq(bond.totalBonded(), 0);
        assertEq(bond.slashCount(), 1);
        assertEq(address(bond).balance, 0);
        PredgeValidatorBond.Stake memory s = _stake_();
        assertTrue(s.closed);
        assertEq(s.bond, 0);
        assertFalse(bond.wouldSlash(REQ));
    }

    function test_challenge_slashesFalseFail() public {
        _stakeSubmitScore(GOOD, 0);
        vm.prank(anyone);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
    }

    function test_challenge_worksAfterCompleteAndReject() public {
        _stakeSubmitScore(BAD, 100);
        vm.prank(val);
        job.complete(jobId, keccak256("r"), ""); // state 3
        assertTrue(bond.wouldSlash(REQ));
        vm.prank(anyone);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
    }

    function test_challenge_revert_twice_noDoubleSlash() public {
        _stakeSubmitScore(BAD, 100);
        vm.prank(anyone);
        bond.challenge(REQ);
        vm.expectRevert(PredgeValidatorBond.Closed.selector);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
    }

    function test_challenge_revert_challengerCannotReceive() public {
        _stakeSubmitScore(BAD, 100);
        ToggleReceiver c = new ToggleReceiver();
        c.setAccept(false);
        vm.expectRevert(PredgeValidatorBond.TransferFailed.selector);
        c.exec(address(bond), 0, abi.encodeCall(PredgeValidatorBond.challenge, (REQ)));
        assertEq(bond.totalBonded(), B, "rolled back");
    }

    function test_challenge_reentrancyBlocked() public {
        _stakeSubmitScore(BAD, 100);
        Reenterer r = new Reenterer();
        r.arm(address(bond), abi.encodeCall(PredgeValidatorBond.challenge, (REQ)));
        r.exec(address(bond), 0, abi.encodeCall(PredgeValidatorBond.challenge, (REQ)));
        assertTrue(r.reentered());
        assertFalse(r.reentrySucceeded());
        assertEq(address(r).balance, B);
    }

    /// Note: there is no challenge deadline. A lie stays slashable after the window until the
    /// validator reclaims; that is a race the challenger can win. (Safe direction; informational.)
    function test_challenge_stillPossibleAfterWindowUntilReclaim() public {
        _stakeSubmitScore(BAD, 100);
        vm.warp(block.timestamp + WINDOW * 10);
        vm.prank(anyone);
        bond.challenge(REQ);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.Closed.selector);
        bond.reclaim(REQ);
    }

    // ───────────── reclaim ─────────────
    function test_reclaim_afterWindowFromScore() public {
        _stake();
        vm.warp(block.timestamp + WINDOW * 5); // long after stake
        _submit(GOOD);
        _score(100);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.WindowOpen.selector);
        bond.reclaim(REQ); // window runs from the score, not the stake (audit fix F1)
        vm.warp(block.timestamp + WINDOW - 1);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.WindowOpen.selector);
        bond.reclaim(REQ);
        vm.warp(block.timestamp + 1);
        uint256 before = val.balance;
        vm.expectEmit(true, false, false, true, address(bond));
        emit Reclaimed(REQ, B);
        vm.prank(val);
        bond.reclaim(REQ);
        assertEq(val.balance, before + B);
        assertEq(bond.totalBonded(), 0);
        assertTrue(_stake_().closed);
        vm.expectRevert(PredgeValidatorBond.Closed.selector);
        bond.challenge(REQ);
    }

    function test_reclaim_revert_notValidator() public {
        _stakeSubmitScore(GOOD, 100);
        vm.warp(block.timestamp + WINDOW);
        vm.prank(anyone);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.reclaim(REQ);
    }

    function test_reclaim_revert_notCommitted() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotCommitted.selector);
        bond.reclaim(REQ);
    }

    function test_reclaim_revert_notScored() public {
        _stake();
        vm.warp(block.timestamp + WINDOW * 2);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotScored.selector);
        bond.reclaim(REQ);
    }

    function test_reclaim_revert_closed() public {
        _stakeSubmitScore(GOOD, 100);
        vm.warp(block.timestamp + WINDOW);
        vm.startPrank(val);
        bond.reclaim(REQ);
        vm.expectRevert(PredgeValidatorBond.Closed.selector);
        bond.reclaim(REQ);
        vm.stopPrank();
    }

    function test_reclaim_revert_validatorCannotReceive() public {
        ToggleReceiver v = new ToggleReceiver();
        vm.deal(address(v), 10 ether);
        vm.prank(owner);
        bond.setValidator(address(v));
        uint256 id = _newJob(keccak256("t"), address(v));
        v.exec(address(bond), B, abi.encodeCall(PredgeValidatorBond.stakeAndCommit, (keccak256("t"), GOOD, id)));
        vm.prank(provider);
        job.submit(id, BAD, "");
        vm.warp(block.timestamp + 30);
        v.exec(address(bond), 0, abi.encodeCall(PredgeValidatorBond.recordScore, (keccak256("t"), 0)));
        vm.warp(block.timestamp + WINDOW);
        v.setAccept(false);
        vm.expectRevert(PredgeValidatorBond.TransferFailed.selector);
        v.exec(address(bond), 0, abi.encodeCall(PredgeValidatorBond.reclaim, (keccak256("t"))));
    }

    // ───────────── wouldSlash ─────────────
    function test_wouldSlash_branches() public {
        assertFalse(bond.wouldSlash(REQ), "no stake");
        _stake();
        assertFalse(bond.wouldSlash(REQ), "not scored");
        _submit(GOOD);
        assertFalse(bond.wouldSlash(REQ), "submitted, not scored");
        _score(100);
        assertFalse(bond.wouldSlash(REQ), "honest pass");
    }

    function test_wouldSlash_scoreZeroBranches() public {
        _stakeSubmitScore(BAD, 0);
        assertFalse(bond.wouldSlash(REQ), "honest fail");
    }

    function test_wouldSlash_scoreZeroLie() public {
        _stakeSubmitScore(GOOD, 0);
        assertTrue(bond.wouldSlash(REQ));
    }

    // ───────────── MockJob-driven edge cases ─────────────
    function test_mockJob_stateBoundaries() public {
        MockJob mj = new MockJob();
        vm.prank(owner);
        PredgeValidatorBond b2 = new PredgeValidatorBond(val, address(mj), WINDOW);
        vm.startPrank(val);
        for (uint8 st = 0; st < 6; st++) {
            if (st == 1) continue;
            mj.set(1, provider, val, REQ, BAD, st);
            vm.expectRevert(PredgeValidatorBond.JobNotOpen.selector);
            b2.stakeAndCommit{value: B}(REQ, GOOD, 1);
        }
        mj.set(1, provider, val, REQ, 0, 1);
        b2.stakeAndCommit{value: B}(REQ, GOOD, 1);
        vm.warp(block.timestamp + 30);
        vm.expectRevert(PredgeValidatorBond.NotSubmitted.selector);
        b2.recordScore(REQ, 100);
        mj.set(1, provider, val, REQ, BAD, 2); // first state with something to judge
        b2.recordScore(REQ, 100);
        vm.stopPrank();
        assertTrue(b2.wouldSlash(REQ));
        // the job contract is trusted: a mutable one could flip the deliverable after the fact
        mj.set(1, provider, val, REQ, GOOD, 4);
        assertFalse(b2.wouldSlash(REQ));
    }

    /// A stake bound to a job
    /// other than #1 must read THAT job's deliverable on challenge.
    function test_stake_bindsTheGivenJobId() public {
        bytes32 req2 = keccak256("request 2");
        uint256 id2 = _newJob(req2, val);
        assertEq(id2, 2);
        vm.prank(val);
        bond.stakeAndCommit{value: B}(req2, GOOD, id2);
        _submit(GOOD); // job #1 delivers GOOD
        vm.prank(provider);
        job.submit(id2, BAD, ""); // job #2 delivers BAD
        vm.warp(block.timestamp + 30);
        vm.prank(val);
        bond.recordScore(req2, 100);
        assertEq(_stakeOf(req2).jobId, id2);
        assertTrue(bond.wouldSlash(req2), "must compare against job #2, not job #1");
        vm.prank(anyone);
        bond.challenge(req2);
        assertEq(anyone.balance, B);
    }

    // ───────────── the dispute window and release ─────────────

    /// Regression: the window ran from the stake, so a validator could wait it out, record a
    /// false verdict and reclaim in the same block (reported by Delynith, Dec 2026).
    function test_reclaim_lateFalseVerdictStaysChallengeable() public {
        _stake();
        _submit(BAD);
        vm.warp(block.timestamp + 10 * WINDOW);
        _score(100);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.WindowOpen.selector);
        bond.reclaim(REQ);
        vm.warp(block.timestamp + WINDOW - 1);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.WindowOpen.selector);
        bond.reclaim(REQ);
        vm.prank(anyone);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
    }

    function test_release_returnsBondWhenNothingWasSubmitted() public {
        uint256 before = val.balance;
        _stake();
        vm.prank(anyone);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.release(REQ);
        vm.warp(block.timestamp + EXPIRY - 1);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotExpired.selector); // the provider can still submit
        bond.release(REQ);
        vm.warp(block.timestamp + 1);
        vm.expectEmit(true, false, false, true, address(bond));
        emit Released(REQ, B);
        vm.startPrank(val);
        bond.release(REQ);
        assertEq(val.balance, before);
        assertEq(bond.totalBonded(), 0);
        vm.expectRevert(PredgeValidatorBond.Closed.selector);
        bond.release(REQ);
        vm.expectRevert(PredgeValidatorBond.AlreadyCommitted.selector);
        bond.stakeAndCommit{value: B}(REQ, GOOD, jobId);
        vm.expectRevert(PredgeValidatorBond.NotSubmitted.selector);
        bond.recordScore(REQ, 100);
        vm.stopPrank();
    }

    /// The refund moves the job to Expired. That is a state above Submitted, but there is no work in it.
    function test_expiredWithoutSubmission_cannotBeScoredOnlyReleased() public {
        _stake();
        vm.warp(block.timestamp + EXPIRY);
        job.claimRefund(jobId);
        vm.startPrank(val);
        vm.expectRevert(PredgeValidatorBond.NotSubmitted.selector);
        bond.recordScore(REQ, 0);
        bond.release(REQ);
        vm.stopPrank();
        assertEq(bond.totalBonded(), 0);
    }

    /// If the evaluator stays silent the client is refunded, but the submitted work can still be judged.
    function test_expiredAfterSubmission_isStillJudged() public {
        _stake();
        _submit(BAD);
        vm.warp(block.timestamp + EVAL_WINDOW + EXPIRY);
        job.claimRefund(jobId);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotOpen.selector);
        bond.release(REQ);
        _score(100);
        vm.prank(anyone);
        bond.challenge(REQ);
        assertEq(anyone.balance, B);
    }

    /// Delynith #3: the stake has to be older than the verdict.
    function test_score_revert_inTheBlockOfTheStake() public {
        _stake();
        _submit(GOOD);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.SameBlock.selector);
        bond.recordScore(REQ, 100);
        vm.warp(block.timestamp + 1);
        vm.prank(val);
        bond.recordScore(REQ, 100);
    }

    function test_release_revert_onceSubmittedOrScored() public {
        _stake();
        _submit(BAD);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.JobNotOpen.selector);
        bond.release(REQ);
        _score(100);
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.AlreadyScored.selector);
        bond.release(REQ);
    }

    function test_release_revert_notCommitted() public {
        vm.prank(val);
        vm.expectRevert(PredgeValidatorBond.NotCommitted.selector);
        bond.release(REQ);
    }

    function test_release_reentrancyBlocked() public {
        ReleaseReenterer v = new ReleaseReenterer();
        vm.prank(owner);
        bond.setValidator(address(v));
        bytes32 a = keccak256("a");
        bytes32 b = keccak256("b");
        uint256 ja = _newJob(a, address(v));
        uint256 jb = _newJob(b, address(v));
        vm.deal(address(v), 2 * B);
        v.stake(bond, a, ja, B);
        v.stake(bond, b, jb, B);
        vm.warp(block.timestamp + EXPIRY);
        vm.expectRevert(PredgeValidatorBond.TransferFailed.selector);
        v.release(bond, a);
        assertEq(address(bond).balance, 2 * B);
    }

    // ───────────── key rotation and comparison ─────────────

    /// Rotating the validator key must not hand open bonds to the new key, which could be the
    /// job's own provider.
    function test_rotation_openStakesStayWithTheStaker() public {
        _stake();
        _submit(GOOD);
        vm.prank(owner);
        bond.setValidator(provider);
        vm.startPrank(provider);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.recordScore(REQ, 100);
        vm.stopPrank();
        _score(100);
        vm.warp(block.timestamp + WINDOW);
        vm.prank(provider);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.reclaim(REQ);
        uint256 before = val.balance;
        vm.prank(val);
        bond.reclaim(REQ);
        assertEq(val.balance, before + B);
    }

    /// The provider submits the sha256 itself; the contract compares the two hashes as they are.
    function test_comparisonIsRawEquality() public {
        _stake();
        _submit(sha256(abi.encodePacked(GOOD)));
        _score(100);
        assertTrue(bond.wouldSlash(REQ), "sha256(expected) is not accepted; raw equality only");
    }

    // ───────────── fuzz ─────────────
    function testFuzz_verdictSlashableIffLie(bytes32 expected, bytes32 delivered, bool pass) public {
        vm.assume(expected != bytes32(0) && delivered != bytes32(0)); // AgentJobV2 refuses an empty hash
        vm.prank(val);
        bond.stakeAndCommit{value: B}(REQ, expected, jobId);
        _submit(delivered);
        _score(pass ? 100 : 0);
        bool lie = pass ? delivered != expected : delivered == expected;
        assertEq(bond.wouldSlash(REQ), lie);
        vm.prank(anyone);
        if (lie) {
            bond.challenge(REQ);
            assertEq(anyone.balance, B);
        } else {
            vm.expectRevert(PredgeValidatorBond.VerdictHonest.selector);
            bond.challenge(REQ);
        }
    }

    function testFuzz_reclaimWindow(uint32 dt) public {
        _stakeSubmitScore(GOOD, 100);
        vm.warp(block.timestamp + dt);
        vm.prank(val);
        if (dt < WINDOW) {
            vm.expectRevert(PredgeValidatorBond.WindowOpen.selector);
            bond.reclaim(REQ);
        } else {
            bond.reclaim(REQ);
            assertEq(bond.totalBonded(), 0);
        }
    }

    function testFuzz_onlyValidator(address caller) public {
        vm.assume(caller != val);
        vm.deal(caller, 1 ether);
        vm.startPrank(caller);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.stakeAndCommit{value: 1}(REQ, GOOD, jobId);
        vm.stopPrank();
        _stake();
        vm.startPrank(caller);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.recordScore(REQ, 100);
        vm.expectRevert(PredgeValidatorBond.NotValidator.selector);
        bond.reclaim(REQ);
        vm.stopPrank();
    }

    function testFuzz_stakeBondAccounting(uint96 amt) public {
        amt = uint96(bound(amt, 1, 500 ether));
        vm.prank(val);
        bond.stakeAndCommit{value: amt}(REQ, GOOD, jobId);
        assertEq(bond.totalBonded(), amt);
        assertEq(address(bond).balance, amt);
    }
}
