# EpochRebalance

EpochRebalance is a Uniswap v4 hook that turns a pool into a two-token index whose target weights follow a schedule written at deployment: the weight on currency0 glides linearly between up to 8 checkpoints, and nobody, including the deployer, can change the schedule afterwards. It replaces the swap curve with the weighted geometric mean `x^w * y^(1-w) = k` where `w` moves with time. The schedule, swap fee and share token are fixed at deployment, one hook serves one pool, and it has no owner. Unaudited.

- **Site:** https://epoch-rebalance.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/EpochRebalanceHook.sol`](src/hooks/EpochRebalanceHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Curve | Weighted geometric mean `x^w * y^(1-w) = k`, with `w` the target weight on currency0 at the current block time, read from the schedule. |
| Schedule | 1 to 8 checkpoints `(time, weight0Bps)`, strictly ascending in time, each weight between 1000 and 9000 basis points. Linear between checkpoints, flat before the first and after the last. |
| Callbacks | `beforeInitialize`, `beforeAddLiquidity`, `beforeRemoveLiquidity`, `beforeSwap`, `beforeSwapReturnsDelta` (5 of 14). Mask `0x2a88`. |
| Fee | One static fee, `swapFeeBps`, fixed at deployment. It stays in the reserves for providers; the hook keeps nothing for itself. |
| Where the funds sit | In the hook, as ERC-6909 claims on the `PoolManager`. Providers hold an ERC-20 share token and burn it to withdraw pro rata. |
| Pools served | Exactly one. The first pool that initializes with the hook binds it. |
| Admin | None. No owner, pause, upgrade path or schedule setter in the contract. |

## How it works

A weighted pool is already an index fund: holding `x^w * y^(1-w)` constant keeps the value split at `w` to `1-w`, because arbitrageurs trade the pool back to that split whenever the market price moves. That is Balancer's result. What a managed index also needs is a target that changes, and the usual way is an owner call that starts a gradual weight update, which means a provider's exposure can be changed by whoever holds the key.

EpochRebalance writes the whole future into the constructor instead. `weightAtBps(timestamp)` returns the weight on currency0 at any time, and `schedule()` returns every checkpoint, so a provider can read the pool's allocation on every future date before depositing. `time` is an absolute Unix timestamp in seconds, not an offset from deployment; a schedule may start in the past or in the future, and a pool deployed ahead of its first checkpoint holds that checkpoint's weight until it arrives.

The glide is linear and computed in whole basis points, so the weight changes in steps of 1 bp (on a 3000 bp move over 30 days that is one step about every 14 minutes) rather than in one jump at a date. A test walks the schedule a day at a time and asserts that no single day moves the weight by more than one day's share of the glide.

The hook never trades on its own. When the weight changes the pool's reserves do not, so the price it quotes moves: `spotPrice()` is `(y / (1 - w)) / (x / w)` for reserves `x` and `y`. Arbitrageurs then trade the reserves towards the new split, and that is the rebalance. The providers bear what those trades cost, so the glide spreads the cost over its length rather than removing it. A test holds the reserves still across a checkpoint and asserts the quoted price moved.

Selling `dx` of currency0 returns `dy = y * (1 - (x / (x + dx))^(w / (1 - w)))` at the weight in force at that block. The exponent is a real number, so the maths runs in 60.18 fixed point on PRB Math's `pow`, and every quote rounds against the trader, with the power widened by one part in 1e14 to cover `pow`'s own approximation error. The fee is charged on the unspecified side of the swap and joins the reserves. `quote`, `quoteGross` and `quoteFee` return the numbers a swap will settle at.

The hook replaces the swap in `beforeSwap`: it takes the whole specified amount, settles the quoted amount and returns a delta, so v4's own swap step has nothing left to price and the pool key's `fee` field is never charged. Liquidity does not use ticks. Providers call `addLiquidity` and `removeLiquidity` on the hook itself (the `PoolManager` path reverts with `LiquidityOnlyViaHook`), the first deposit mints the geometric mean of what it supplied (1000 shares locked in the hook for good), and later deposits are trimmed to the reserve ratio, with the amounts taken rounded up so a deposit never pays less than its shares are worth. Shares go to the account that called `addLiquidity`.

A two-checkpoint schedule that starts at a high weight and falls, for example 9000 then 5000 basis points, has the shape of a liquidity bootstrapping pool.

## Prior art

Weighted pools as self-rebalancing indices are Balancer's, as are gradual weight updates, which are triggered by an owner. Liquidity bootstrapping pools are the two-point case. Making the entire weight schedule immutable and set before the first deposit, so the pool's future allocation is a property a provider can verify rather than a promise a key holder can revise, is the contribution here, along with the observation that a continuous glide removes the single arbitrageable print a stepped reconstitution creates.

## Where it does not help

The schedule cannot respond to anything. An index that needs to react to a delisting, a merger or a depeg cannot be expressed here, and pretending otherwise by picking a schedule that happens to look right is worse than using a pool with a keeper. The glide also does not eliminate rebalancing cost, it spreads it: the pool still trades into the new weight and still pays for that, it simply does not hand the whole trade to one participant in one block.

## Using it

The schedule, fee and share token are constructor arguments, fixed for the life of the hook. Deploy one hook per pool, then initialize the pool with the hook's address in the key.

```solidity
// 80% on currency0 falling to 50% over 30 days, 0.30% fee, ERC-20 share token "Epoch LP".
EpochRebalanceHook.Checkpoint[] memory schedule = new EpochRebalanceHook.Checkpoint[](2);
schedule[0] = EpochRebalanceHook.Checkpoint({time: uint64(block.timestamp), weight0Bps: 8_000});
schedule[1] = EpochRebalanceHook.Checkpoint({time: uint64(block.timestamp + 30 days), weight0Bps: 5_000});

EpochRebalanceHook hook = new EpochRebalanceHook{salt: salt}(poolManager, schedule, 30, "Epoch LP", "EPOCH-LP");

poolManager.initialize(key, startingSqrtPriceX96); // key.hooks = IHooks(address(hook))

// Liquidity goes through the hook, not the PoolManager.
hook.addLiquidity(
    BaseCustomAccounting.AddLiquidityParams({
        amount0Desired: 80e18,
        amount1Desired: 20e18,
        amount0Min: 0,
        amount1Min: 0,
        deadline: block.timestamp + 1,
        tickLower: 0,
        tickUpper: 0,
        userInputSalt: bytes32(0)
    })
);
```

On a live chain the hook address must carry the flag bits, so `script/Deploy.s.sol` mines a CREATE2 salt and reads the constructor arguments from the environment (see Deploy below). Swaps then go through any v4 router; read `hook.quote(zeroForOne, exactInput, amount)` first and `hook.currentWeightBps()` for the weight in force.

### Parameters

| Parameter | Unit | Limits |
| --- | --- | --- |
| `schedule` (`time`) | Unix timestamp in seconds, as a `uint64`. | Strictly ascending, else `InvalidSchedule()`. |
| `schedule` (`weight0Bps`) | Target weight on currency0 in basis points (`5000` = 50%), as a `uint16`. | 1000 to 9000 inclusive, else `InvalidSchedule()`. |
| `schedule` (length) | Number of checkpoints. | 1 to 8 (`MAX_CHECKPOINTS`), else `InvalidSchedule()`. One checkpoint is a fixed-weight pool. |
| `swapFeeBps` | Basis points of the curve's quoted amount. | Below 10000, else `InvalidFee()`. Nothing else bounds it, so a deployer can set a fee of 99.99%. |
| `shareName`, `shareSymbol` | Name and symbol of the ERC-20 liquidity share token. | Any strings. |

The `sqrtPriceX96` passed to `initialize` is not read by the curve. The opening price comes from the first deposit: the pool quotes `(y / (1 - w)) / (x / w)`, so 100 of each into a pool at 80% weight opens at a price of 4 currency1 per currency0, not 1. A first deposit whose value is not split at the current weight opens at a price the market will trade away. A pool with no liquidity cannot be quoted (`NoLiquidity()`).

## What it does not do

- It does not rebalance by itself. The reserves only change when someone swaps or adds or removes liquidity; the schedule moves the price the pool quotes, and traders do the rebalancing.
- It does not let the schedule, fee or share token change after deployment, and has no owner to change anything.
- It does not serve more than one pool. A second `initialize` with the same hook reverts (`AlreadyInitialized`), so deploy one hook per pool.
- It does not use ticks or ranges. There is no concentrated liquidity: the curve covers the whole price range.
- It does not take a fee for itself. The only fee is `swapFeeBps`, and it stays in the reserves.
- It does not protect providers from the cost of the glide. A pool on a schedule loses to arbitrage as its weight moves, and the fee is what offsets that.
- It does not credit anyone but the caller of `addLiquidity`. Shares are minted to `msg.sender`.

## What it reverts with

| Error | Meaning |
| --- | --- |
| `AlreadyInitialized()` | Hook was already initialized. |
| `AmountTooSmall()` | A deposit was too small to mint any shares, or a withdrawal too small to return anything. |
| `ERC20InsufficientAllowance(address,uint256,uint256)` | Indicates a failure with the `spender`’s `allowance`. Used in transfers. |
| `ERC20InsufficientBalance(address,uint256,uint256)` | Indicates an error related to the current `balance` of a `sender`. Used in transfers. |
| `ERC20InvalidApprover(address)` | Indicates a failure with the `approver` of a token to be approved. Used in approvals. |
| `ERC20InvalidReceiver(address)` | Indicates a failure with the token `receiver`. Used in transfers. |
| `ERC20InvalidSender(address)` | Indicates a failure with the token `sender`. Used in transfers. |
| `ERC20InvalidSpender(address)` | Indicates a failure with the `spender` to be approved. Used in approvals. |
| `ExpiredPastDeadline()` | A liquidity modification order was attempted to be executed after the deadline. |
| `InsufficientInitialLiquidity()` | The first deposit must exceed the permanently locked minimum. |
| `InsufficientReserves()` | The pool cannot fill this swap without emptying the side being bought. |
| `InvalidFee()` | The fee must be below 100%. |
| `InvalidNativePayer(address)` | The native currency was settled on behalf of a `payer` other than the contract paying it. |
| `InvalidNativeValue()` | Native currency was not sent with the correct amount. |
| `InvalidSchedule()` | The schedule was empty, too long, out of order, or carried a weight outside the usable band. |
| `LiquidityOnlyViaHook()` | Liquidity was attempted to be added or removed via the `PoolManager` instead of the hook. |
| `NoLiquidity()` | A quote was requested against an empty pool. |
| `PoolNotInitialized()` | Pool was not initialized. |
| `SafeERC20FailedOperation(address)` | An operation with an ERC-20 token failed. |
| `TooMuchSlippage()` | Principal delta of liquidity modification resulted in too much slippage. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 5 of the fourteen:

- `beforeInitialize`
- `beforeAddLiquidity`
- `beforeRemoveLiquidity`
- `beforeSwap`
- `beforeSwapReturnsDelta`

Mask: `0x2a88`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # EpochRebalance
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # curve, index, rebalancing, schedule, no-admin
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/epoch-rebalance
cd epoch-rebalance
forge build
forge test
```

Foundry (the tests here run on 1.10.1), Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage).

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY`, `SCHEDULE_TIMES`, `SCHEDULE_WEIGHTS_BPS`, `SWAP_FEE_BPS`, `SHARE_NAME` and `SHARE_SYMBOL` in the environment (copy `.env.example`) and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** It extends OpenZeppelin's `BaseCustomCurve` hook base and is tested against a real `PoolManager` (21 Foundry tests, two of them fuzzed). No third party has reviewed it. Read "where it does not help" above before putting money behind it. Not affiliated with Uniswap Labs.

## FAQ

### What is EpochRebalance and how is it different from a Balancer weighted pool?

Both hold a weighted geometric mean. In a Balancer weighted pool a gradual weight update is started by the pool's owner. EpochRebalance has no owner and no setter: the whole weight schedule is passed to the constructor, readable through `schedule()` and `weightAtBps(timestamp)`, and cannot be revised, so a provider knows the pool's allocation on every future date when they deposit.

### How does the weight schedule work?

You pass 1 to 8 checkpoints, each an absolute Unix time and a weight on currency0 in basis points (1000 to 9000), with times strictly ascending. The weight is linear between checkpoints, flat at the first weight before the first checkpoint and flat at the last weight after the last one. `currentWeightBps()` returns it now.

### Can I build a liquidity bootstrapping pool with it?

A two-checkpoint schedule that starts at a high weight on the token being sold and falls, for example 9000 then 5000 basis points, has that shape. Weights are limited to 1000 to 9000, so the extremes a dedicated bootstrapping pool might use are not available.

### Can the schedule be changed after deployment?

No. There is no owner and no function that writes the schedule. To change it, deploy a new hook.

### What price does the pool open at?

The one the first deposit implies: `(y / (1 - w)) / (x / w)` at the weight in force. The `sqrtPriceX96` passed to `initialize` is ignored. Deposit your value split at the current weight (for 80% on currency0, 80 of currency0's value and 20 of currency1's) or the pool opens mispriced.

### Who pays for the rebalancing?

Liquidity providers. When the weight moves the quoted price moves with no trade, and arbitrageurs trade the reserves towards the new split. The glide spreads that over its length instead of concentrating it in one block, which does not make it free. The swap fee, which stays in the reserves, is what offsets it.

### Can one deployment serve several pools?

No. The hook binds to the first pool that initializes with it and refuses a second one. Deploy one hook per pool, each with its own schedule, fee and share token.

### How do I add or remove liquidity?

Call `addLiquidity` and `removeLiquidity` on the hook, not on the `PoolManager` (that path reverts with `LiquidityOnlyViaHook`). You receive ERC-20 shares at `msg.sender`, burn them to withdraw both tokens pro rata, and the first deposit locks 1000 shares in the hook permanently. `tickLower` and `tickUpper` are ignored.

### Is it audited or deployed, and how do I deploy it?

It is unaudited, and nothing in this repository is a deployment: `hook.json` lists no deployed addresses. Set `SCHEDULE_TIMES` and `SCHEDULE_WEIGHTS_BPS` (comma-separated lists of the same length), `SWAP_FEE_BPS`, `SHARE_NAME` and `SHARE_SYMBOL` (see `.env.example`) plus `PRIVATE_KEY` and `RPC_URL`, then run `forge script script/Deploy.s.sol --rpc-url $RPC_URL` for a dry run and add `--broadcast --verify` to send it. `test/DeployScript.t.sol` proves the script's arguments are the ones the hook constructor accepts. An earlier version of the script did not compile at all (it declared the schedule with a type that does not exist in Solidity).

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/epoch-rebalance/issues) or [start a discussion](https://github.com/nirholas/epoch-rebalance/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
