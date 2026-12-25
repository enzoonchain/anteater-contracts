// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {BurrowRouter} from "../src/BurrowRouter.sol";

/// OWNER=0x.. KEEPER=0x.. STAKER=0x.. OPS=0x.. CREDIT_SINK=0x.. forge script script/Deploy.s.sol --rpc-url base --broadcast --account <keystore>
contract Deploy is Script {
    address constant ANTS = 0xa87EE81b2C0Bc659307ca2D9ffdC38514DD85263;
    address constant USDC = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    address constant WETH = 0x4200000000000000000000000000000000000006;
    address constant SWAP_ROUTER = 0x2626664c2603336E57B271c5C0b26F421741e481;

    function run() external returns (BurrowRouter r) {
        BurrowRouter.Config memory c;
        c.ants = ANTS;
        c.usdc = USDC;
        c.weth = WETH;
        c.swapRouter = SWAP_ROUTER;
        c.owner = vm.envAddress("OWNER");
        c.keeper = vm.envAddress("KEEPER");
        c.staker = vm.envAddress("STAKER");
        c.ops = vm.envAddress("OPS");
        c.creditSink = vm.envAddress("CREDIT_SINK"); // receives the USDC credit leg; immutable
        uint256 opsBps = vm.envOr("OPS_BPS", uint256(1_000));
        uint256 creditMaxBps = vm.envOr("CREDIT_MAX_BPS", uint256(3_000));
        require(opsBps <= 2_000 && creditMaxBps <= 3_000, "bps");
        c.opsBps = uint16(opsBps);
        c.creditMaxBps = uint16(creditMaxBps);
        // One hot key must not hold two roles.
        require(c.owner != c.keeper && c.owner != c.staker && c.keeper != c.staker, "owner, keeper and staker must differ");

        c.paths = new bytes[](3);
        c.paths[0] = abi.encodePacked(WETH, uint24(500), USDC, uint24(10_000), ANTS);
        c.paths[1] = abi.encodePacked(WETH, uint24(500), USDC);
        c.paths[2] = abi.encodePacked(USDC, uint24(10_000), ANTS);

        vm.startBroadcast();
        r = new BurrowRouter(c);
        vm.stopBroadcast();
        console.log("BurrowRouter", address(r));
    }
}
