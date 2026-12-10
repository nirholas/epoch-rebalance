// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {HookMiner} from "@uniswap/v4-periphery/test/shared/HookMiner.sol";

import {Chains} from "src/libraries/Chains.sol";
import {IHookMetadata} from "src/interfaces/IHookMetadata.sol";
import {EpochRebalanceHook} from "src/hooks/EpochRebalanceHook.sol";

/**
 * @title DeployEpochRebalance
 * @notice Deploys EpochRebalance deterministically to any chain with a Uniswap v4 `PoolManager`.
 *
 * @dev A v4 hook only works at an address whose low fourteen bits spell out the callbacks it implements, so the
 * deployment starts by mining a CREATE2 salt. Mining against `Chains.CREATE2_DEPLOYER` makes the result
 * reproducible: anyone can re-run this script and derive the same address without trusting a published one.
 *
 * The address is not the same on every chain, because the hook takes its `PoolManager` as a constructor argument
 * and that changes the init code. What is guaranteed is that the address is a pure function of (source, compiler
 * settings, chain).
 *
 * Usage:
 *
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL                       # dry run, sends nothing
 *   forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify  # for real
 *
 * Salt mining is a view loop that never reaches the chain, but it does consume script gas; some chains need
 * `--gas-limit 30000000000` or it fails with `EvmError: OutOfGas` inside the miner.
 *
 * Requires `SCHEDULE_TIMES`, `SCHEDULE_WEIGHTS_BPS`, `SWAP_FEE_BPS`, `SHARE_NAME` and `SHARE_SYMBOL` in the
 * environment: the weight schedule, the swap fee and the share token are constructor arguments that cannot change
 * afterwards. For example, a glide from 80/20 to 50/50 over 30 days:
 *
 *   SCHEDULE_TIMES=1830000000,1832592000 SCHEDULE_WEIGHTS_BPS=8000,5000 SWAP_FEE_BPS=30 \
 *   SHARE_NAME="Epoch LP" SHARE_SYMBOL=EPOCH-LP
 *
 * Also requires `PRIVATE_KEY` in the environment (or `--account` / `--ledger`). Re-running is safe: a hook already
 * deployed at its mined address is reported and skipped rather than redeployed.
 */
contract DeployEpochRebalance is Script {
    uint160 internal constant FLAGS = uint160(Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG);

    /// @notice The weight schedule from `SCHEDULE_TIMES` (ascending Unix timestamps in seconds, comma separated) and
    /// `SCHEDULE_WEIGHTS_BPS` (the target weight on currency0 at each of those times, in basis points from 1000 to
    /// 9000, comma separated, same length).
    function scheduleFromEnv() public view returns (EpochRebalanceHook.Checkpoint[] memory) {
        return buildSchedule(vm.envUint("SCHEDULE_TIMES", ","), vm.envUint("SCHEDULE_WEIGHTS_BPS", ","));
    }

    /// @notice Pairs the two lists into the checkpoints the hook's constructor takes. The hook's constructor checks
    /// the order and the weight band; this only refuses lists that do not line up or do not fit the field widths.
    function buildSchedule(uint256[] memory times, uint256[] memory weightsBps)
        public
        pure
        returns (EpochRebalanceHook.Checkpoint[] memory schedule)
    {
        require(times.length == weightsBps.length, "SCHEDULE_TIMES and SCHEDULE_WEIGHTS_BPS must be the same length");
        schedule = new EpochRebalanceHook.Checkpoint[](times.length);
        for (uint256 i = 0; i < times.length; i++) {
            schedule[i] = EpochRebalanceHook.Checkpoint({
                time: SafeCast.toUint64(times[i]),
                weight0Bps: SafeCast.toUint16(weightsBps[i])
            });
        }
    }

    /// @notice The rest of the pool's terms, from `SWAP_FEE_BPS` (basis points, below 10000), `SHARE_NAME` and
    /// `SHARE_SYMBOL` (the ERC-20 liquidity share token).
    function termsFromEnv() public view returns (uint256 swapFeeBps, string memory shareName, string memory shareSymbol) {
        swapFeeBps = vm.envUint("SWAP_FEE_BPS");
        shareName = vm.envString("SHARE_NAME");
        shareSymbol = vm.envString("SHARE_SYMBOL");
    }

    function run() external {
        IPoolManager manager = Chains.poolManager(block.chainid);
        require(address(manager) != address(0), "no Uniswap v4 PoolManager known for this chain");

        EpochRebalanceHook.Checkpoint[] memory schedule = scheduleFromEnv();
        (uint256 swapFeeBps, string memory shareName, string memory shareSymbol) = termsFromEnv();

        bytes memory creationCode = type(EpochRebalanceHook).creationCode;
        bytes memory constructorArgs = abi.encode(manager, schedule, swapFeeBps, shareName, shareSymbol);

        (address predicted, bytes32 salt) =
            HookMiner.find(Chains.CREATE2_DEPLOYER, FLAGS, creationCode, constructorArgs);

        console2.log("chain          ", block.chainid);
        console2.log("PoolManager    ", address(manager));
        console2.log("EpochRebalance ", predicted);

        if (predicted.code.length > 0) {
            console2.log("already deployed; nothing to do");
            return;
        }

        vm.startBroadcast();
        EpochRebalanceHook hook = new EpochRebalanceHook{salt: salt}(manager, schedule, swapFeeBps, shareName, shareSymbol);
        vm.stopBroadcast();

        require(address(hook) == predicted, "mined address did not match the deployment");
        // A hook that cannot say what it is defeats the point of the catalogue, so prove it answers before finishing.
        require(
            keccak256(bytes(IHookMetadata(address(hook)).hookName())) == keccak256(bytes("EpochRebalance")),
            "deployed hook does not identify itself"
        );

        console2.log("deployed and verified self-description");
    }
}
