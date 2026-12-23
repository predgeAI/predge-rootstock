// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IAgentJobV2} from "../../../contracts/v2/interfaces/IAgentJobV2.sol";

/// @notice Programmable stand-in for AgentJobV2's `getJob`, so the bond can be driven through job
///         states the real contract only reaches via its own flow, or never reaches.
contract MockJob {
    mapping(uint256 => IAgentJobV2.Job) internal _j;

    /// A job counts as submitted when `deliverable` is not empty.
    function set(uint256 id, address provider, address evaluator, bytes32 specHash, bytes32 deliverable, uint8 state) external {
        IAgentJobV2.Job storage j = _j[id];
        j.client = address(0xC11E);
        j.provider = provider;
        j.evaluator = evaluator;
        j.specHash = specHash;
        j.deliverable = deliverable;
        j.submittedAt = deliverable == bytes32(0) ? 0 : uint64(block.timestamp);
        j.state = IAgentJobV2.State(state);
    }

    function getJob(uint256 id) external view returns (IAgentJobV2.Job memory) {
        return _j[id];
    }
}
