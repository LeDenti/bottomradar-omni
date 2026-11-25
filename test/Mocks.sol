// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Stand-in for Reactive Network's system contract (0x8888...8888) in forge tests:
///         records subscriptions and callback requests instead of delivering them.
contract MockSystem {
    struct Sub {
        uint256 chainId;
        address contract_;
        uint256 topic0;
        bool active;
    }

    Sub[] public subs;
    ISystemContract.CallbackConfiguration_V_1_0[] internal callbacks;

    receive() external payable { }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function subscribe(uint256 chainId_, address contract_, uint256 topic0_, uint256, uint256, uint256) external {
        subs.push(Sub(chainId_, contract_, topic0_, true));
    }

    function unsubscribe(uint256 chainId_, address contract_, uint256 topic0_, uint256, uint256, uint256) external {
        for (uint256 i = 0; i < subs.length; i++) {
            Sub storage s = subs[i];
            if (s.active && s.chainId == chainId_ && s.contract_ == contract_ && s.topic0 == topic0_) s.active = false;
        }
    }

    function isSubscribed(uint256 chainId_, address contract_, uint256 topic0_) external view returns (bool) {
        for (uint256 i = 0; i < subs.length; i++) {
            Sub storage s = subs[i];
            if (s.active && s.chainId == chainId_ && s.contract_ == contract_ && s.topic0 == topic0_) return true;
        }
        return false;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory config_) external {
        callbacks.push(config_);
    }

    function callbackCount() external view returns (uint256) {
        return callbacks.length;
    }

    function callbackAt(uint256 i_) external view returns (ISystemContract.CallbackConfiguration_V_1_0 memory) {
        return callbacks[i_];
    }
}
