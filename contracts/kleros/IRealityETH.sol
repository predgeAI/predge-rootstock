// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

/// @notice The slice of Reality.eth v3 (RealityETH-3.x, native-currency bonds) that Predge contracts use.
///         Signatures as in RealityETH-3.2 (github.com/RealityETH/reality-eth-monorepo,
///         packages/contracts/flat/RealityETH-3.2.sol).
interface IRealityETH {
    function askQuestionWithMinBond(
        uint256 template_id,
        string calldata question,
        address arbitrator,
        uint32 timeout,
        uint32 opening_ts,
        uint256 nonce,
        uint256 min_bond
    ) external payable returns (bytes32);

    function submitAnswer(bytes32 question_id, bytes32 answer, uint256 max_previous) external payable;
    function notifyOfArbitrationRequest(bytes32 question_id, address requester, uint256 max_previous) external;
    function submitAnswerByArbitrator(bytes32 question_id, bytes32 answer, address answerer) external;

    function isFinalized(bytes32 question_id) external view returns (bool);
    function resultFor(bytes32 question_id) external view returns (bytes32);
    function getFinalizeTS(bytes32 question_id) external view returns (uint32);
    function getArbitrator(bytes32 question_id) external view returns (address);
    function getTimeout(bytes32 question_id) external view returns (uint32);
    function getMinBond(bytes32 question_id) external view returns (uint256);
    function getContentHash(bytes32 question_id) external view returns (bytes32);
}
