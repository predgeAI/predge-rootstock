// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IRealityETH} from "./IRealityETH.sol";

/// @title  TestRealityArbitrator
/// @notice TESTNET ONLY. A stand-in for the Kleros arbitrator on Rootstock testnet, where Kleros has no
///         deployment. It speaks the Reality.eth arbitrator protocol and nothing else: anyone may request
///         arbitration of a question that names it (free), and the owner (a Predge test wallet) submits the
///         ruling. There are no jurors, no appeals and no fees. On mainnet the adapter names the Kleros
///         arbitrator instead; this contract is never used there.
contract TestRealityArbitrator {
    IRealityETH public immutable realitio;
    address public immutable owner;

    event ArbitrationRequested(bytes32 indexed questionId, address indexed requester);
    event Ruled(bytes32 indexed questionId, bytes32 answer, address answerer);

    error NotOwner();

    constructor(address realitio_) {
        realitio = IRealityETH(realitio_);
        owner = msg.sender;
    }

    /// @notice Reality.eth arbitrator interface: free on testnet.
    function getDisputeFee(bytes32) external pure returns (uint256) {
        return 0;
    }

    /// @notice Freeze a question that already has an answer, pending this arbitrator's ruling.
    function requestArbitration(bytes32 questionId, uint256 maxPrevious) external payable returns (bool) {
        realitio.notifyOfArbitrationRequest(questionId, msg.sender, maxPrevious);
        emit ArbitrationRequested(questionId, msg.sender);
        return true;
    }

    /// @notice The ruling. Owner only. `answerer` is credited for bond claims on Reality.eth.
    function rule(bytes32 questionId, bytes32 answer, address answerer) external {
        if (msg.sender != owner) revert NotOwner();
        emit Ruled(questionId, answer, answerer);
        realitio.submitAnswerByArbitrator(questionId, answer, answerer);
    }
}
