// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {TimeLockMerkleDropH19} from "../src/TimeLockMerkleDropH19.sol";

/// @notice Reviewable local deployment. The real launch deploys the built bytecode through IMD's factory;
///         this script reads no environment and holds no keys.
contract DeployTimeLockMerkleDropH19 is Script {
    function deploy() public returns (TimeLockMerkleDropH19 drop) {
        drop = new TimeLockMerkleDropH19();
    }

    function run() external returns (TimeLockMerkleDropH19 drop) {
        vm.startBroadcast();
        drop = deploy();
        vm.stopBroadcast();
    }
}
