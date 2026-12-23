// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {AgentJobERC20} from "../contracts/v2/AgentJobERC20.sol";
import {IAgentJobV2} from "../contracts/v2/interfaces/IAgentJobV2.sol";
import {PredgeNoObjectionEvaluator as Eval} from "../contracts/rsk-poc/PredgeNoObjectionEvaluator.sol";
import {StdToken} from "./mocks/Tokens.sol";

/// Regression tests for the Savant audit of 30 Nov 2026 (SAV-001, SAV-002).
contract SavantFindingsTest is Test {
    uint64 constant OBJ = 10 days;
    uint64 constant WIN = 24 days;
    uint256 constant AMT = 25e18;

    AgentJobERC20 job;
    Eval ev;
    StdToken tok;
    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address reviewer = makeAddr("reviewer");
    bytes32 checklist = keccak256("checklist");

    function setUp() public {
        tok = new StdToken();
        job = new AgentJobERC20(address(tok), WIN);
        ev = new Eval(address(job), reviewer, OBJ);
        tok.mint(client, 1000e18);
        tok.mint(reviewer, 1000e18);
    }

    function _files(uint256 n) internal pure returns (bytes32[] memory f) {
        f = new bytes32[](n);
        for (uint256 i; i < n; ++i) f[i] = keccak256(abi.encode("file", i));
    }

    function _open(address c, address p, bytes32 spec) internal returns (uint256 id) {
        vm.startPrank(c);
        tok.approve(address(job), AMT);
        id = job.createJob(p, address(ev), spec, uint64(block.timestamp + 30 days), AMT);
        vm.stopPrank();
    }

    function _submit(uint256 id, address p, bytes32[] memory f) internal {
        bytes memory m = ev.manifestFor(id, checklist, f);
        bytes32 d = sha256(m);
        vm.prank(p);
        job.submit(id, d, m);
    }

    // ---------------------------------------------------------------- SAV-001

    /// A client can no longer commit an item count whose release would not fit in a block.
    function test_SAV001_specHashRejectsUnboundedItemCount() public {
        uint256 tooMany = ev.MAX_ITEMS() + 1;
        vm.expectRevert(Eval.BadItemCount.selector);
        ev.specHashFor(checklist, tooMany);
        vm.expectRevert(Eval.BadItemCount.selector);
        ev.specHashFor(checklist, 6000);
        vm.expectRevert(Eval.BadItemCount.selector);
        ev.specHashFor(checklist, 0);
    }

    /// packageComplete refuses oversized packages without doing the expensive work.
    function test_SAV001_packageCompleteRejectsOversizedPackage() public {
        bytes32[] memory big = _files(ev.MAX_ITEMS() + 1);
        assertFalse(ev.packageComplete(1, checklist, big));
    }

    /// At the cap, a complete package releases to the provider well inside a Rootstock block (6.8M gas).
    function test_SAV001_maxItemsReleaseFitsInBlock() public {
        uint256 n = ev.MAX_ITEMS();
        bytes32[] memory f = _files(n);
        uint256 id = _open(client, provider, ev.specHashFor(checklist, n));
        _submit(id, provider, f);
        vm.warp(block.timestamp + OBJ);
        uint256 g = gasleft();
        ev.releaseOnSilence(id, checklist, f);
        uint256 used = g - gasleft();
        assertLt(used, 1_000_000, "release gas");
        assertEq(uint8(job.getJob(id).state), uint8(IAgentJobV2.State.Completed));
        assertEq(job.credit(provider), AMT);
    }

    // ---------------------------------------------------------------- SAV-002

    /// Reviewer as client: an objection would deadlock resolve, so it is refused and the
    /// contractor's complete package is still released on silence.
    function test_SAV002_reviewerAsClientCannotFreezeJob() public {
        bytes32[] memory f = _files(3);
        uint256 id = _open(reviewer, provider, ev.specHashFor(checklist, 3));
        _submit(id, provider, f);
        vm.prank(reviewer);
        vm.expectRevert(Eval.ReviewerIsParty.selector);
        ev.object(id, keccak256("objection"));
        vm.warp(block.timestamp + OBJ);
        ev.releaseOnSilence(id, checklist, f);
        assertEq(uint8(job.getJob(id).state), uint8(IAgentJobV2.State.Completed));
        assertEq(job.credit(provider), AMT);
        assertEq(job.credit(reviewer), 0);
    }

    /// Reviewer hired as provider: the client cannot put the job on hold, so delivered work is paid.
    function test_SAV002_reviewerAsProviderCannotBeFrozenByClient() public {
        bytes32[] memory f = _files(3);
        uint256 id = _open(client, reviewer, ev.specHashFor(checklist, 3));
        _submit(id, reviewer, f);
        vm.prank(client);
        vm.expectRevert(Eval.ReviewerIsParty.selector);
        ev.object(id, keccak256("objection"));
        vm.warp(block.timestamp + OBJ);
        ev.releaseOnSilence(id, checklist, f);
        assertEq(job.credit(reviewer), AMT);
        assertEq(job.credit(client), 0);
    }

    /// Control: with an independent reviewer, objection and resolve work as before.
    function test_SAV002_independentReviewerStillResolves() public {
        bytes32[] memory f = _files(3);
        uint256 id = _open(client, provider, ev.specHashFor(checklist, 3));
        _submit(id, provider, f);
        vm.prank(client);
        ev.object(id, keccak256("objection"));
        vm.prank(reviewer);
        ev.resolve(id, true, keccak256("pay"));
        assertEq(job.credit(provider), AMT);
    }
}
