// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {PredgeAgentValidator} from "../contracts/PredgeAgentValidator.sol";
import {VerdictAnchor} from "../contracts/VerdictAnchor.sol";
import {AgentJobV2} from "../contracts/v2/AgentJobV2.sol";
import {AgentJobERC20} from "../contracts/v2/AgentJobERC20.sol";
import {IAgentJobV2} from "../contracts/v2/interfaces/IAgentJobV2.sol";
import {PullCredit} from "../contracts/v2/access/PullCredit.sol";
import {PredgeNoObjectionEvaluator as Eval} from "../contracts/rsk-poc/PredgeNoObjectionEvaluator.sol";
import {StdToken} from "./mocks/Tokens.sol";
import {ToggleReceiver} from "./bond/utils/Actors.sol";

/// Regression tests for findings #2 to #6 of the Delynith Security review of 22 Dec 2026.
/// Finding #1 and the bond side of #3 and #5 are in test/bond/.
contract DelynithFindingsTest is Test {
    uint64 constant OBJ = 10 days;
    uint64 constant WIN = 24 days;
    uint256 constant AMT = 25e18;

    address validator = makeAddr("validator");
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address reviewer = makeAddr("reviewer");
    address attacker = makeAddr("attacker");
    bytes32 checklist = keccak256("checklist");
    PredgeAgentValidator reg;
    AgentJobERC20 job;
    Eval ev;
    StdToken tok;

    function setUp() public {
        vm.warp(1_700_000_000);
        reg = new PredgeAgentValidator(validator);
        tok = new StdToken();
        job = new AgentJobERC20(address(tok), WIN);
        ev = new Eval(address(job), reviewer, OBJ);
        tok.mint(client, 1000e18);
        vm.deal(client, 10 ether);
    }

    // ---------------------------------------------------------------- #2

    function test_F2_onlyTheValidatorRecordsRequests() public {
        bytes32 req = keccak256("job spec");
        vm.prank(attacker);
        vm.expectRevert(PredgeAgentValidator.NotValidator.selector);
        reg.validationRequest(validator, 999, "ipfs://attacker", req);

        vm.prank(validator);
        reg.validationRequest(validator, 101, "ipfs://spec", req);
        vm.warp(block.timestamp + 30);
        vm.prank(validator);
        reg.validationResponse(req, 100, "", keccak256("verdict"), "");
        bytes32[] memory h = new bytes32[](1);
        h[0] = req;
        (uint64 n, uint8 avg) = reg.getSummary(101, h);
        assertEq(n, 1);
        assertEq(avg, 100);
        (n,) = reg.getSummary(999, h);
        assertEq(n, 0);
    }

    // ---------------------------------------------------------------- #3

    function test_F3_noAnswerInTheBlockOfTheRequest() public {
        bytes32 req = keccak256("job spec");
        vm.startPrank(validator);
        reg.validationRequest(validator, 1, "", req);
        vm.expectRevert(PredgeAgentValidator.SameBlock.selector);
        reg.validationResponse(req, 100, "", keccak256("verdict"), "");
        vm.warp(block.timestamp + 1);
        reg.validationResponse(req, 100, "", keccak256("verdict"), "");
        assertEq(reg.commitLeadTime(req), 1);
    }

    // ---------------------------------------------------------------- #4

    function _files(uint256 n) internal pure returns (bytes32[] memory f) {
        f = new bytes32[](n);
        for (uint256 i; i < n; ++i) f[i] = keccak256(abi.encode("file", i));
    }

    function _open(uint256 n) internal returns (uint256 id) {
        bytes32 spec = ev.specHashFor(checklist, n);
        vm.startPrank(client);
        tok.approve(address(job), AMT);
        id = job.createJob(provider, address(ev), spec, uint64(block.timestamp + 30 days), AMT);
        vm.stopPrank();
    }

    function _submit(uint256 id, bytes memory manifest) internal {
        bytes32 d = sha256(manifest);
        vm.prank(provider);
        job.submit(id, d, manifest);
    }

    function _refusedThenRefunded(uint256 id, bytes32[] memory f) internal {
        assertFalse(ev.packageComplete(id, checklist, f));
        vm.warp(block.timestamp + OBJ);
        vm.expectRevert(Eval.IncompletePackage.selector);
        ev.releaseOnSilence(id, checklist, f);
        vm.warp(block.timestamp + WIN);
        job.claimRefund(id);
        assertEq(job.credit(client), AMT);
        assertEq(job.credit(provider), 0);
    }

    function test_F4_oneFileCannotFillTheChecklist() public {
        bytes32[] memory f = _files(5);
        f[4] = f[1];
        uint256 id = _open(5);
        _submit(id, ev.manifestFor(id, checklist, f));
        _refusedThenRefunded(id, f);
    }

    function test_F4_manifestOfAnotherJobIsRefused() public {
        bytes32[] memory f = _files(3);
        uint256 a = _open(3);
        uint256 b = _open(3);
        bytes memory m = ev.manifestFor(a, checklist, f);
        _submit(a, m);
        _submit(b, m); // the same bytes again
        assertTrue(ev.packageComplete(a, checklist, f));
        _refusedThenRefunded(b, f);
    }

    function test_F4_manifestBindsChainAndEvaluator() public {
        bytes32[] memory f = _files(3);
        Eval other = new Eval(address(job), reviewer, OBJ);
        bytes32 m = keccak256(ev.manifestFor(1, checklist, f));
        assertNotEq(m, keccak256(other.manifestFor(1, checklist, f)));
        vm.chainId(30);
        assertNotEq(m, keccak256(ev.manifestFor(1, checklist, f)));
    }

    /// The hash set must agree with comparing every pair, also when many hashes share their low bits.
    function testFuzz_F4_distinctCheckMatchesPairwise(uint8 len, uint8 spread, uint256 seed) public {
        uint256 n = bound(len, 1, 40);
        uint256 range = bound(spread, 1, 255);
        bytes32[] memory f = new bytes32[](n);
        bool ok = true;
        for (uint256 i; i < n; ++i) {
            uint256 v = uint256(keccak256(abi.encode(seed, i))) % range;
            f[i] = bytes32(seed % 2 == 0 ? v : v << 128); // odd seeds: every low bit is equal
            if (v == 0) ok = false;
            for (uint256 k; k < i; ++k) if (f[k] == f[i]) ok = false;
        }
        uint256 id = _open(n);
        _submit(id, ev.manifestFor(id, checklist, f));
        assertEq(ev.packageComplete(id, checklist, f), ok);
    }

    /// Hashes picked to collide in the set are the worst case. Release still fits in a Rootstock block (6.8M).
    function test_F4_worstCaseReleaseFitsInABlock() public {
        uint256 n = ev.MAX_ITEMS();
        bytes32[] memory f = new bytes32[](n);
        for (uint256 i; i < n; ++i) f[i] = bytes32((i + 1) << 128);
        uint256 id = _open(n);
        _submit(id, ev.manifestFor(id, checklist, f));
        vm.warp(block.timestamp + OBJ);
        uint256 g = gasleft();
        ev.releaseOnSilence(id, checklist, f);
        assertLt(g - gasleft(), 4_000_000);
        assertEq(job.credit(provider), AMT);
    }

    // ---------------------------------------------------------------- #5

    function test_F5_evaluatorMustBeIndependent() public {
        AgentJobV2 native = new AgentJobV2(7 days);
        uint64 exp = uint64(block.timestamp + 1 days);
        vm.startPrank(client);
        vm.expectRevert(AgentJobV2.EvaluatorNotIndependent.selector);
        native.createJob{value: 1 ether}(provider, client, keccak256("s"), exp);
        vm.expectRevert(AgentJobV2.EvaluatorNotIndependent.selector);
        native.createJob{value: 1 ether}(provider, provider, keccak256("s"), exp);
    }

    function test_F5_stalledJobsAreRefunded() public {
        AgentJobV2 native = new AgentJobV2(7 days);
        vm.startPrank(client);
        uint256 a = native.createJob{value: 1 ether}(provider, validator, keccak256("a"), uint64(block.timestamp + 1 days));
        uint256 b = native.createJob{value: 2 ether}(provider, validator, keccak256("b"), uint64(block.timestamp + 1 days));
        vm.stopPrank();
        vm.prank(provider);
        native.submit(b, keccak256("work"), "");
        vm.expectRevert(AgentJobV2.NotExpired.selector);
        native.claimRefund(a);
        vm.warp(block.timestamp + 1 days);
        native.claimRefund(a); // never submitted
        vm.expectRevert(AgentJobV2.NotExpired.selector);
        native.claimRefund(b);
        vm.warp(block.timestamp + 6 days);
        native.claimRefund(b); // submitted, evaluator silent
        uint256 before = client.balance;
        vm.prank(client);
        native.withdraw();
        assertEq(client.balance, before + 3 ether);
        assertEq(address(native).balance, 0);
    }

    function test_F5_aRecipientThatRevertsCannotBlockTheDecision() public {
        AgentJobV2 native = new AgentJobV2(7 days);
        ToggleReceiver bad = new ToggleReceiver();
        bad.setAccept(false);
        vm.prank(client);
        uint256 id = native.createJob{value: 1 ether}(address(bad), validator, keccak256("s"), uint64(block.timestamp + 1 days));
        bad.exec(address(native), 0, abi.encodeCall(native.submit, (id, keccak256("work"), "")));
        vm.prank(validator);
        native.complete(id, keccak256("verdict"), "");
        assertEq(uint8(native.getJob(id).state), uint8(IAgentJobV2.State.Completed));
        vm.expectRevert(PullCredit.TransferFailed.selector);
        bad.exec(address(native), 0, abi.encodeCall(PullCredit.withdraw, ()));
        bad.exec(address(native), 0, abi.encodeCall(PullCredit.withdrawTo, (payable(provider))));
        assertEq(provider.balance, 1 ether);
    }

    // ---------------------------------------------------------------- #6

    function test_F6_objectionPeriodLeavesTimeToSettle() public {
        uint64 min = ev.MIN_SETTLEMENT_TIME();
        vm.expectRevert(Eval.BadPeriod.selector);
        new Eval(address(job), reviewer, WIN - 1);
        vm.expectRevert(Eval.BadPeriod.selector);
        new Eval(address(job), reviewer, WIN - min + 1);
        vm.expectRevert(Eval.BadPeriod.selector);
        new Eval(address(job), reviewer, type(uint64).max);
        new Eval(address(job), reviewer, WIN - min);
    }

    function test_F6_btcAnchorIsCompleteAndWrittenOnce() public {
        VerdictAnchor a = new VerdictAnchor(validator);
        vm.startPrank(validator);
        uint64 id = a.commitRoot(keccak256("root"), 3);
        bytes32 txid = keccak256("txid");
        vm.expectRevert(VerdictAnchor.EmptyBtcAnchor.selector);
        a.recordBtcAnchor(id, bytes32(0), 880000, 1766400000);
        vm.expectRevert(VerdictAnchor.EmptyBtcAnchor.selector);
        a.recordBtcAnchor(id, txid, 0, 1766400000);
        vm.expectRevert(VerdictAnchor.EmptyBtcAnchor.selector);
        a.recordBtcAnchor(id, txid, 880000, 0);
        a.recordBtcAnchor(id, txid, 880000, 1766400000);
        vm.expectRevert(VerdictAnchor.AlreadyAnchored.selector);
        a.recordBtcAnchor(id, keccak256("other"), 880001, 1766400600);
    }
}
