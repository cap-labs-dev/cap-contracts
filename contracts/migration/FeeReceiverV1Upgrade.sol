// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.36;

import { IAccessControlV1 } from "./IAccessControlV1.sol";
import { IFeeReceiverV1 } from "./IFeeReceiverV1.sol";
import { IStakedCapV1 } from "./IStakedCapV1.sol";
import { Initializable } from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @title FeeReceiverV1Upgrade
/// @author kexley, Cap Labs
/// @notice Implementation the live v1 FeeReceiver proxy is upgraded to in step 1 of the {IMigrator}
/// runbook. Same storage and behaviour as v1, plus the {stakedCapToken} getter the migrator checks.
contract FeeReceiverV1Upgrade is IFeeReceiverV1, Initializable, UUPSUpgradeable {
    using SafeERC20 for IERC20;

    /// @dev keccak256(abi.encode(uint256(keccak256("cap.storage.FeeReceiver")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant FEE_RECEIVER_STORAGE = 0x22a89b069b09957a754cd7ed12b4d4d4fefa3dc957ead0f6120654eb51bf3900;

    /// @dev keccak256(abi.encode(uint256(keccak256("cap.storage.Access")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant ACCESS_STORAGE = 0xb413d65cb88f23816c329284a0d3eb15a99df7963ab7402ade4c5da22bff6b00;

    /// @dev Revert unless the v1 AccessControl lets the caller run `_selector` here
    modifier checkAccess(bytes4 _selector) {
        _checkAccess(_selector);
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IFeeReceiverV1
    function distribute() external {
        FeeReceiverStorage storage $ = _storage();
        if ($.capToken.balanceOf(address(this)) > 0) {
            if ($.protocolFeePercentage > 0) _claimProtocolFees();
            uint256 bal = $.capToken.balanceOf(address(this));
            $.capToken.safeTransfer(address($.stakedCapToken), bal);
            emit FeesDistributed(bal);
        }

        if ($.stakedCapToken.lastNotify() + $.stakedCapToken.lockDuration() < block.timestamp) {
            $.stakedCapToken.notify();
        }
    }

    /// @inheritdoc IFeeReceiverV1
    function stakedCapToken() external view returns (address token) {
        token = address(_storage().stakedCapToken);
    }

    /// @inheritdoc IFeeReceiverV1
    function setCapToken(address _capToken) external checkAccess(this.setCapToken.selector) {
        if (_capToken == address(0)) revert ZeroAddressNotValid();
        _storage().capToken = IERC20(_capToken);
        emit CapTokenSet(_capToken);
    }

    /// @inheritdoc IFeeReceiverV1
    function setStakedCapToken(address _stakedCapToken) external checkAccess(this.setStakedCapToken.selector) {
        if (_stakedCapToken == address(0)) revert ZeroAddressNotValid();
        _storage().stakedCapToken = IStakedCapV1(_stakedCapToken);
        emit StakedCapTokenSet(_stakedCapToken);
    }

    /// @inheritdoc IFeeReceiverV1
    function setProtocolFeePercentage(uint256 _protocolFeePercentage)
        external
        checkAccess(this.setProtocolFeePercentage.selector)
    {
        FeeReceiverStorage storage $ = _storage();
        if (_protocolFeePercentage > 1e27) revert InvalidProtocolFeePercentage();
        if ($.protocolFeeReceiver == address(0)) revert NoProtocolFeeReceiverSet();
        $.protocolFeePercentage = _protocolFeePercentage;
        emit ProtocolFeePercentageSet(_protocolFeePercentage);
    }

    /// @inheritdoc IFeeReceiverV1
    function setProtocolFeeReceiver(address _protocolFeeReceiver)
        external
        checkAccess(this.setProtocolFeeReceiver.selector)
    {
        if (_protocolFeeReceiver == address(0)) revert ZeroAddressNotValid();
        _storage().protocolFeeReceiver = _protocolFeeReceiver;
        emit ProtocolFeeReceiverSet(_protocolFeeReceiver);
    }

    /// @dev Send the protocol's share of the collected cUSD to the protocol fee receiver
    function _claimProtocolFees() private {
        FeeReceiverStorage storage $ = _storage();
        uint256 balance = $.capToken.balanceOf(address(this));
        uint256 protocolFee = (balance * $.protocolFeePercentage) / 1e27;
        if (protocolFee > 0) $.capToken.safeTransfer($.protocolFeeReceiver, protocolFee);
        emit ProtocolFeeClaimed(protocolFee);
    }

    /// @dev Ask the v1 AccessControl whether the caller may run `_selector` on this proxy
    /// @param _selector Function selector
    function _checkAccess(bytes4 _selector) private view {
        address accessControl;
        bytes32 slot = ACCESS_STORAGE;
        assembly {
            accessControl := sload(slot)
        }
        if (!IAccessControlV1(accessControl).checkAccess(_selector, address(this), msg.sender)) revert AccessDenied();
    }

    /// @dev The v1 FeeReceiver storage, at its original namespace
    function _storage() private pure returns (FeeReceiverStorage storage $) {
        assembly {
            $.slot := FEE_RECEIVER_STORAGE
        }
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address) internal view override {
        _checkAccess(bytes4(0));
    }
}
