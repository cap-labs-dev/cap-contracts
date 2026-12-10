// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IStakedCapV1 } from "./IStakedCapV1.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @title IFeeReceiverV1
/// @author kexley, Cap Labs
/// @notice Interface for the v1 FeeReceiver as upgraded by {FeeReceiverV1Upgrade}
/// @dev Matches the v1 surface, plus {stakedCapToken}, which v1 does not have.
interface IFeeReceiverV1 {
    /// @dev v1 storage, at `cap.storage.FeeReceiver`
    /// @param capToken The cUSD collected here
    /// @param stakedCapToken The staked token the cUSD is sent to
    /// @param protocolFeeReceiver The protocol fee recipient
    /// @param protocolFeePercentage The protocol's share of each distribution in ray decimals
    struct FeeReceiverStorage {
        IERC20 capToken;
        IStakedCapV1 stakedCapToken;
        address protocolFeeReceiver;
        uint256 protocolFeePercentage;
    }

    /// @notice Emitted when the cap token is set
    /// @param capToken The new cap token
    event CapTokenSet(address capToken);

    /// @notice Emitted when the fees are distributed
    /// @param amount The cUSD sent to the staked token
    event FeesDistributed(uint256 amount);

    /// @notice Emitted when the protocol fee is claimed
    /// @param amount The cUSD sent to the protocol fee receiver
    event ProtocolFeeClaimed(uint256 amount);

    /// @notice Emitted when the protocol fee percentage is set
    /// @param protocolFeePercentage The new percentage in ray decimals
    event ProtocolFeePercentageSet(uint256 protocolFeePercentage);

    /// @notice Emitted when the protocol fee receiver is set
    /// @param protocolFeeReceiver The new receiver
    event ProtocolFeeReceiverSet(address protocolFeeReceiver);

    /// @notice Emitted when the staked cap token is set
    /// @param stakedCapToken The new staked token
    event StakedCapTokenSet(address stakedCapToken);

    /// @notice The v1 AccessControl does not let the caller run this function
    error AccessDenied();

    /// @notice The protocol fee percentage exceeds one ray
    error InvalidProtocolFeePercentage();

    /// @notice No protocol fee receiver is set
    error NoProtocolFeeReceiverSet();

    /// @notice A zero address was given
    error ZeroAddressNotValid();

    /// @notice Get the staked token the collected cUSD is sent to
    /// @dev Added by the upgrade in step 1 of the {IMigrator} runbook; v1 has no getter.
    /// @return token The staked token
    function stakedCapToken() external view returns (address token);

    /// @notice Send the collected cUSD to the staked token, notifying it once its last release is over
    /// @dev Takes the protocol fee first when one is set. Asks the staked token for `lastNotify` and
    /// `lockDuration`, so it reverts against an address that cannot answer them.
    function distribute() external;

    /// @notice Set the cap token
    /// @param capToken The cap token
    function setCapToken(address capToken) external;

    /// @notice Set the staked token the collected cUSD is sent to
    /// @param stakedCapToken The staked token
    function setStakedCapToken(address stakedCapToken) external;

    /// @notice Set the protocol's share of each distribution
    /// @dev Requires a protocol fee receiver. At most one ray.
    /// @param protocolFeePercentage The percentage in ray decimals
    function setProtocolFeePercentage(uint256 protocolFeePercentage) external;

    /// @notice Set the protocol fee receiver
    /// @param protocolFeeReceiver The receiver
    function setProtocolFeeReceiver(address protocolFeeReceiver) external;
}
