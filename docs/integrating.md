# Integrating EpochRebalance

## From Solidity

```solidity
import {EpochRebalanceHook} from "epoch-rebalance/src/hooks/EpochRebalanceHook.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

PoolKey memory key = PoolKey({
    currency0: currencyA,          // must sort below currency1
    currency1: currencyB,
    fee: 3000,
    tickSpacing: 60,
    hooks: IHooks(address(hook))
});

// The schedule, fee and share token are constructor arguments. 80% on currency0
// falling to 50% over 30 days, 0.30% fee.
EpochRebalanceHook.Checkpoint[] memory schedule = new EpochRebalanceHook.Checkpoint[](2);
schedule[0] = EpochRebalanceHook.Checkpoint({time: uint64(block.timestamp), weight0Bps: 8_000});
schedule[1] = EpochRebalanceHook.Checkpoint({time: uint64(block.timestamp + 30 days), weight0Bps: 5_000});
// Deployed to an address carrying the 0x2a88 flag bits (see deploying.md).
EpochRebalanceHook hook = new EpochRebalanceHook{salt: salt}(poolManager, schedule, 30, "Epoch LP", "EPOCH-LP");

poolManager.initialize(key, startingSqrtPriceX96); // the curve ignores the price: the first deposit sets it

// Liquidity goes through the hook (the PoolManager path reverts with LiquidityOnlyViaHook).
// Ticks are ignored. Shares are minted to msg.sender.
hook.addLiquidity(params);
```

`fee` in the key is never charged: the hook's own `swapFeeBps` is. One hook serves one pool, and a second `initialize` with it is rejected.

## From TypeScript

`@hookforge/sdk` is not published to npm. Build it from a clone of [HookForge](https://github.com/nirholas/hookforge) (`npm run build -w @hookforge/registry -w @hookforge/sdk`).

```ts
import {getHook, hookAddress, poolKeyFor, poolId} from "@hookforge/sdk";

const hook = getHook("epoch-rebalance");
const address = hookAddress("epoch-rebalance", 8453);              // Base
const key = poolKeyFor({
  hook: address,
  currencyA: USDC,
  currencyB: WETH,
  tickSpacing: 60,
});
console.log(poolId(key));
```

## Identifying the hook from an address

Any caller holding only a hook address can find out what it is, without a registry:

```solidity
IHookMetadata(hookAddress).hookName();   // "EpochRebalance"
IHookMetadata(hookAddress).specURI();    // points at hook.json
```

The permission bits are in the address itself, so a caller can also decode what the hook participates in with no call at all:

```ts
import {permissionsOf} from "@hookforge/sdk";
permissionsOf(address);
```

## Things that will bite you

- **Deterministic addresses are not deployments.** An address published before a deploy is where the hook *will* be. There is no code at it until the deploy runs.

More at https://epoch-rebalance.pages.dev.
