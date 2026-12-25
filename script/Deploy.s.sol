// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {BurrowRouter} from "../src/BurrowRouter.sol";

/// STAKER=0x.. OPS=0x.. CREDIT_SINK=0x.. KEEPER=0x.. forge script script/Deploy.s.sol --rpc-url base --broadcast --account <keystore>
contract Deploy is Script {
    address constant ANTS = 0xa87EE81b2C0Bc659307ca2D9ffdC38514DD85263;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant SWAP_ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;

    function run() external returns (BurrowRouter r) {
        address staker = vm.envAddress("STAKER");
        address ops = vm.envAddress("OPS");
        address keeper = vm.envAddress("KEEPER");
        uint16 opsBps = uint16(vm.envOr("OPS_BPS", uint256(1_000)));
        address sink = vm.envAddress("CREDIT_SINK"); // receives the USDC credit leg; immutable
        uint16 creditMaxBps = uint16(vm.envOr("CREDIT_MAX_BPS", uint256(3_000)));
        vm.startBroadcast();
        r = new BurrowRouter(ANTS, USDC, SWAP_ROUTER, staker, ops, opsBps, sink, creditMaxBps, keeper);
        vm.stopBroadcast();
        console.log("BurrowRouter", address(r));
    }
}
