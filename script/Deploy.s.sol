// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Script.sol";
import {AevumFlow} from "../src/AevumFlow.sol";

/// @notice Deploy AevumFlow to QDay Aevum Testnet (chain 44005).
///         Run with a legacy type-0 transaction:
///   forge script script/Deploy.s.sol:AevumFlowDeploy \
///     --rpc-url https://rpc-test.qday.info --legacy --broadcast
contract AevumFlowDeploy is Script {
    // tUSD8 on Aevum Testnet (6 decimals)
    address constant TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;
    uint16 constant FEE_BPS = 100; // 1% protocol fee, cap 500

    function run() external returns (AevumFlow flow) {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        vm.startBroadcast(pk);
        flow = new AevumFlow(TUSD8, FEE_BPS);
        vm.stopBroadcast();
        console2.log("AevumFlow deployed:", address(flow));
        console2.log("tUSD8:", TUSD8);
        console2.log("feeBps:", FEE_BPS);
    }
}
