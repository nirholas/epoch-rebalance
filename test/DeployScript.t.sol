// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

import {EpochRebalanceHook} from "src/hooks/EpochRebalanceHook.sol";
import {DeployEpochRebalance} from "script/Deploy.s.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/// @notice The deploy script takes the pool's weight schedule, fee and share token from the environment, because all
/// of them are constructor arguments that cannot change after deployment. These tests pin how that input is read and
/// that what it reads is accepted by the hook's constructor.
/// @dev Process environment variables are shared by every test Foundry runs in parallel, so exactly one test touches
/// the environment and the rest exercise the pure function the script builds on.
contract DeployScriptTest is ForgeTest {
    uint160 internal constant FLAGS = uint160(
        Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG
            | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG
    );

    DeployEpochRebalance internal script;

    function setUp() public {
        setUpForge();
        script = new DeployEpochRebalance();
    }

    function _two(uint256 a, uint256 b) private pure returns (uint256[] memory list) {
        list = new uint256[](2);
        list[0] = a;
        list[1] = b;
    }

    function test_readsTheScheduleAndTermsFromTheEnvironmentAndTheHookAcceptsThem() public {
        vm.setEnv("SCHEDULE_TIMES", "1800000000,1802592000");
        vm.setEnv("SCHEDULE_WEIGHTS_BPS", "8000,5000");
        vm.setEnv("SWAP_FEE_BPS", "30");
        vm.setEnv("SHARE_NAME", "Epoch LP");
        vm.setEnv("SHARE_SYMBOL", "EPOCH-LP");

        EpochRebalanceHook.Checkpoint[] memory schedule = script.scheduleFromEnv();
        assertEq(schedule.length, 2);
        assertEq(schedule[0].time, 1_800_000_000);
        assertEq(schedule[0].weight0Bps, 8_000);
        assertEq(schedule[1].time, 1_802_592_000);
        assertEq(schedule[1].weight0Bps, 5_000);

        (uint256 swapFeeBps, string memory shareName, string memory shareSymbol) = script.termsFromEnv();
        assertEq(swapFeeBps, 30);
        assertEq(shareName, "Epoch LP");
        assertEq(shareSymbol, "EPOCH-LP");

        EpochRebalanceHook hook = EpochRebalanceHook(
            deployHookTo(
                "src/hooks/EpochRebalanceHook.sol:EpochRebalanceHook",
                FLAGS,
                abi.encode(address(manager), schedule, swapFeeBps, shareName, shareSymbol)
            )
        );
        assertEq(hook.checkpointCount(), 2);
        assertEq(hook.weightAtBps(1_800_000_000 + 15 days), 6_500, "the glide the environment described");
        assertEq(hook.swapFeeBps(), 30);
        assertEq(hook.name(), "Epoch LP");
        assertEq(hook.symbol(), "EPOCH-LP");
    }

    function test_theTwoListsMustLineUp() public {
        uint256[] memory one = new uint256[](1);
        one[0] = 8_000;
        vm.expectRevert("SCHEDULE_TIMES and SCHEDULE_WEIGHTS_BPS must be the same length");
        script.buildSchedule(_two(1_800_000_000, 1_802_592_000), one);
    }

    function test_aValueTooWideForItsFieldIsRefusedRatherThanTruncated() public {
        vm.expectRevert();
        script.buildSchedule(_two(1_800_000_000, 1_802_592_000), _two(8_000, 70_000));
        vm.expectRevert();
        script.buildSchedule(_two(1_800_000_000, 2 ** 64), _two(8_000, 5_000));
    }
}
