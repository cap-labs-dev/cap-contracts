// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.28;

import { IAgentRiskManager } from "../interfaces/IAgentRiskManager.sol";

/// @title Agent Risk Manager Storage Utils
/// @author kexley, Cap Labs
/// @notice Storage utilities for agent risk manager
abstract contract AgentRiskManagerStorageUtils {
    /// @dev keccak256(abi.encode(uint256(keccak256("cap.storage.AgentRiskManager")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant AgentRiskManagerStorageLocation =
        0xe34fec6bd16e06d9b063a7510946d228fbdf5ab654c401a0e2be9b938e4f6200;

    /// @dev Get agent risk manager storage
    /// @return $ Storage pointer
    function getAgentRiskManagerStorage() internal pure returns (IAgentRiskManager.AgentRiskManagerStorage storage $) {
        assembly {
            $.slot := AgentRiskManagerStorageLocation
        }
    }
}
