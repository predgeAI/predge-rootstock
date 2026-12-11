// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";
import {AgentJobERC20} from "../contracts/v2/AgentJobERC20.sol";
import {IAgentJobV2} from "../contracts/v2/interfaces/IAgentJobV2.sol";
import {PredgeNoObjectionEvaluator as Eval} from "../contracts/rsk-poc/PredgeNoObjectionEvaluator.sol";
import {PredgeRealityKlerosAdapter as Adapter} from "../contracts/kleros/PredgeRealityKlerosAdapter.sol";
import {TestRealityArbitrator} from "../contracts/kleros/TestRealityArbitrator.sol";
import {IRealityETH} from "../contracts/kleros/IRealityETH.sol";
import {StdToken} from "./mocks/Tokens.sol";

/// Runs against the OFFICIAL Reality.eth v3.2 creation bytecode (fixtures/reality/RealityETH-3.2.bin, from
/// github.com/RealityETH/reality-eth-monorepo packages/contracts/bytecode). The deployed runtime is checked
/// to be byte-identical to Reality.eth v3.2 on Rootstock testnet (0xD9C1…D5bA) and mainnet (0x4396…cc66).
contract PredgeRealityKlerosAdapterTest is Test {
    bytes32 constant RSK_REALITY_32_RUNTIME_HASH = 0xf6f03ee9e23814e517cbefa3b67a3dc18b85dc7733bd15d444204addeb1ed979;
    uint64 constant OBJ = 10 days;
    uint64 constant WIN = 24 days;
    uint32 constant TIMEOUT = 2 days;
    uint256 constant MIN_BOND = 0.0001 ether;
    uint256 constant AMT = 25e18;
    bytes32 constant POLICY_HASH = keccak256("policy");

    IRealityETH reality;
    TestRealityArbitrator arb;
    StdToken tok;
    AgentJobERC20 job;
    Adapter adapter;
    Eval ev;

    address client = makeAddr("client");
    address provider = makeAddr("provider");
    address answerer = makeAddr("answerer");
    address stranger = makeAddr("stranger");
    bytes32 checklist = keccak256("checklist v1");
    bytes32[] files;

    function setUp() public {
        bytes memory code = vm.parseBytes(string.concat("0x", vm.readFile("fixtures/reality/RealityETH-3.2.bin")));
        address r;
        assembly {
            r := create(0, add(code, 0x20), mload(code))
        }
        require(r != address(0), "reality deploy");
        reality = IRealityETH(r);
        arb = new TestRealityArbitrator(r);
        tok = new StdToken();
        job = new AgentJobERC20(address(tok), WIN);
        adapter = new Adapter(r, address(arb), address(job), OBJ, TIMEOUT, MIN_BOND, "https://example.org/policy.md", POLICY_HASH);
        ev = adapter.evaluator();
        files.push(sha256("a.jpg"));
        files.push(sha256("b.jpg"));
        tok.mint(client, 1000e18);
        vm.deal(answerer, 10 ether);
        vm.deal(stranger, 10 ether);
    }

    // ------------------------------------------------------------ helpers

    function _open(address evaluator) internal returns (uint256 id) {
        vm.startPrank(client);
        tok.approve(address(job), AMT);
        id = job.createJob(provider, evaluator, ev.specHashFor(checklist, files.length), uint64(block.timestamp + 30 days), AMT);
        vm.stopPrank();
    }

    function _submit(uint256 id) internal {
        bytes memory m = abi.encode(checklist, files);
        bytes32 d = sha256(m);
        vm.prank(provider);
        job.submit(id, d, m);
    }

    function _objected() internal returns (uint256 id) {
        id = _open(address(ev));
        _submit(id);
        vm.prank(client);
        ev.object(id, keccak256("objection: item 2 photo shows the wrong wall"));
    }

    function _requested() internal returns (uint256 id, bytes32 q) {
        id = _objected();
        vm.prank(stranger);
        q = adapter.requestArbitration(id);
    }

    function _answer(bytes32 q, bytes32 a) internal {
        vm.prank(answerer);
        reality.submitAnswer{value: MIN_BOND}(q, a, 0);
    }

    function _finalAnswer(bytes32 a) internal returns (uint256 id, bytes32 q) {
        (id, q) = _requested();
        _answer(q, a);
        vm.warp(block.timestamp + TIMEOUT + 1);
        assertTrue(reality.isFinalized(q));
    }

    // ------------------------------------------------------------ deployment

    function test_officialRealityBytecode() public view {
        assertEq(keccak256(address(reality).code), RSK_REALITY_32_RUNTIME_HASH);
    }

    function test_constructorWiring() public {
        assertEq(ev.reviewer(), address(adapter));
        assertEq(address(ev.job()), address(job));
        assertEq(ev.objectionPeriod(), OBJ);
        assertEq(address(adapter.realitio()), address(reality));
        assertEq(adapter.arbitrator(), address(arb));
        vm.expectRevert(Adapter.BadTimeout.selector);
        new Adapter(address(reality), address(arb), address(job), OBJ, uint32(WIN - OBJ), MIN_BOND, "u", POLICY_HASH);
        vm.expectRevert(Adapter.BadTimeout.selector);
        new Adapter(address(reality), address(arb), address(job), OBJ, 0, MIN_BOND, "u", POLICY_HASH);
        vm.expectRevert(Adapter.EmptyPolicy.selector);
        new Adapter(address(reality), address(arb), address(job), OBJ, TIMEOUT, MIN_BOND, "", POLICY_HASH);
        vm.expectRevert(Adapter.ZeroAddress.selector);
        new Adapter(address(0), address(arb), address(job), OBJ, TIMEOUT, MIN_BOND, "u", POLICY_HASH);
    }

    // ------------------------------------------------------------ request

    function test_requestAsksTheQuestion() public {
        (uint256 id, bytes32 q) = _requested();
        assertEq(reality.getArbitrator(q), address(arb));
        assertEq(reality.getTimeout(q), TIMEOUT);
        assertEq(reality.getMinBond(q), MIN_BOND);
        string memory text = adapter.questionText(id);
        assertEq(reality.getContentHash(q), keccak256(abi.encodePacked(uint256(2), uint32(0), text)));
        assertEq(adapter.arbitrationOf(id).questionId, q);
        assertFalse(reality.isFinalized(q));
        vm.expectRevert(Adapter.AlreadyRequested.selector);
        adapter.requestArbitration(id);
    }

    function test_requestNeedsAnObjectedJobOfThisEvaluator() public {
        // wrong job: names another evaluator
        Eval other = new Eval(address(job), makeAddr("reviewer"), OBJ);
        uint256 foreign = _open(address(other));
        _submit(foreign);
        vm.expectRevert(Adapter.NotOurJob.selector);
        adapter.requestArbitration(foreign);
        // nonexistent job
        vm.expectRevert(Adapter.NotOurJob.selector);
        adapter.requestArbitration(999);
        // not submitted
        uint256 open = _open(address(ev));
        vm.expectRevert(Adapter.BadState.selector);
        adapter.requestArbitration(open);
        // submitted, no objection
        _submit(open);
        vm.expectRevert(Adapter.NoObjection.selector);
        adapter.requestArbitration(open);
    }

    function test_requestAfterWindowRefused() public {
        uint256 id = _objected();
        vm.warp(block.timestamp + WIN);
        vm.expectRevert(Adapter.DecisionWindowOver.selector);
        adapter.requestArbitration(id);
    }

    // ------------------------------------------------------------ answers

    function test_answer0PaysContractor() public {
        (uint256 id,) = _finalAnswer(bytes32(uint256(0)));
        vm.prank(stranger);
        adapter.executeAnswer(id);
        IAgentJobV2.Job memory j = job.getJob(id);
        assertEq(uint8(j.state), uint8(IAgentJobV2.State.Completed));
        assertEq(job.credit(provider), AMT);
        assertEq(job.credit(client), 0);
        assertTrue(ev.objectionOf(id).resolved);
        assertTrue(adapter.arbitrationOf(id).executed);
        vm.prank(provider);
        job.withdraw();
        assertEq(tok.balanceOf(provider), AMT);
    }

    function test_answer1RefundsClient() public {
        (uint256 id,) = _finalAnswer(bytes32(uint256(1)));
        adapter.executeAnswer(id);
        assertEq(uint8(job.getJob(id).state), uint8(IAgentJobV2.State.Rejected));
        assertEq(job.credit(client), AMT);
        assertEq(job.credit(provider), 0);
    }

    function test_invalidDoesNothingThenClaimRefund() public {
        (uint256 id,) = _finalAnswer(bytes32(type(uint256).max));
        vm.expectRevert(abi.encodeWithSelector(Adapter.NoActionableAnswer.selector, bytes32(type(uint256).max)));
        adapter.executeAnswer(id);
        assertEq(uint8(job.getJob(id).state), uint8(IAgentJobV2.State.Submitted));
        // any other value is also not actionable
        (uint256 id2,) = _finalAnswer(bytes32(uint256(2)));
        vm.expectRevert(abi.encodeWithSelector(Adapter.NoActionableAnswer.selector, bytes32(uint256(2))));
        adapter.executeAnswer(id2);
        // after the decision window: client refund by the escrow default
        vm.warp(block.timestamp + WIN);
        job.claimRefund(id);
        assertEq(job.credit(client), AMT);
    }

    function test_notFinalizedRefused() public {
        (uint256 id, bytes32 q) = _requested();
        vm.expectRevert(Adapter.NotFinalized.selector); // no answer at all
        adapter.executeAnswer(id);
        _answer(q, bytes32(uint256(0)));
        vm.warp(block.timestamp + TIMEOUT - 1);
        vm.expectRevert(Adapter.NotFinalized.selector); // answer still inside its timeout
        adapter.executeAnswer(id);
        // challenged with a doubled bond: the clock restarts
        vm.prank(stranger);
        reality.submitAnswer{value: 2 * MIN_BOND}(q, bytes32(uint256(1)), 0);
        vm.warp(block.timestamp + 2);
        vm.expectRevert(Adapter.NotFinalized.selector);
        adapter.executeAnswer(id);
        // pending arbitration is not final either
        vm.prank(answerer);
        arb.requestArbitration(q, 0);
        vm.warp(block.timestamp + TIMEOUT + 1);
        vm.expectRevert(Adapter.NotFinalized.selector);
        adapter.executeAnswer(id);
        // the arbitrator's ruling is final immediately and is what gets executed
        arb.rule(q, bytes32(uint256(0)), answerer);
        adapter.executeAnswer(id);
        assertEq(job.credit(provider), AMT);
    }

    function test_arbitratorRulingOverridesBondedAnswer() public {
        (uint256 id, bytes32 q) = _requested();
        _answer(q, bytes32(uint256(0)));
        vm.prank(client);
        arb.requestArbitration(q, 0);
        arb.rule(q, bytes32(uint256(1)), client);
        assertTrue(reality.isFinalized(q));
        adapter.executeAnswer(id);
        assertEq(job.credit(client), AMT);
        vm.prank(stranger);
        vm.expectRevert(TestRealityArbitrator.NotOwner.selector);
        arb.rule(q, bytes32(uint256(0)), stranger);
    }

    function test_afterWindowRefusedClientRefunded() public {
        (uint256 id, bytes32 q) = _requested();
        _answer(q, bytes32(uint256(0)));
        vm.warp(decisionEnd(id));
        assertTrue(reality.isFinalized(q));
        vm.expectRevert(Adapter.DecisionWindowOver.selector);
        adapter.executeAnswer(id);
        job.claimRefund(id);
        assertEq(job.credit(client), AMT);
        assertEq(job.credit(provider), 0);
    }

    function test_doubleExecutionRefused() public {
        (uint256 id,) = _finalAnswer(bytes32(uint256(0)));
        adapter.executeAnswer(id);
        vm.expectRevert(Adapter.AlreadyExecuted.selector);
        adapter.executeAnswer(id);
    }

    function test_wrongJobRefused() public {
        // job A has a final answer; job B (objected, never requested) cannot use it
        (uint256 a,) = _finalAnswer(bytes32(uint256(0)));
        uint256 b = _objected();
        vm.expectRevert(Adapter.NotRequested.selector);
        adapter.executeAnswer(b);
        vm.expectRevert(Adapter.NotRequested.selector);
        adapter.executeAnswer(999);
        // each job gets its own question
        bytes32 qb = adapter.requestArbitration(b);
        assertTrue(qb != adapter.arbitrationOf(a).questionId);
        vm.expectRevert(Adapter.NotFinalized.selector);
        adapter.executeAnswer(b);
        adapter.executeAnswer(a);
        assertEq(uint8(job.getJob(b).state), uint8(IAgentJobV2.State.Submitted));
    }

    function test_onlyAdapterCanResolve() public {
        uint256 id = _objected();
        vm.prank(stranger);
        vm.expectRevert(Eval.NotReviewer.selector);
        ev.resolve(id, true, keccak256("x"));
    }

    function test_silencePathUnchanged() public {
        uint256 id = _open(address(ev));
        _submit(id);
        vm.warp(block.timestamp + OBJ);
        ev.releaseOnSilence(id, checklist, files);
        assertEq(job.credit(provider), AMT);
    }

    function decisionEnd(uint256 id) internal view returns (uint256) {
        return adapter.decisionDeadline(id);
    }
}
