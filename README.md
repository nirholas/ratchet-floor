# RatchetFloor

RatchetFloor is a Uniswap v4 hook that records the highest tick a pool has reached and reverts any swap that would leave the pool more than a fixed number of ticks below it, so the pool's price floor can rise but never fall.

**Unaudited.** No third party has reviewed this code. This repository publishes no deployed address: the deterministic addresses in `hook.json` have no code at them, so you mine a salt and deploy your own copy.

- **Site:** https://ratchet-floor.pages.dev
- **Catalogue:** https://hookforge.pages.dev
- **Contract:** [`src/hooks/RatchetFloorHook.sol`](src/hooks/RatchetFloorHook.sol)
- **Licence:** Apache-2.0

## What it does

| | |
| --- | --- |
| Callbacks | `afterInitialize`, `afterSwap` (2 of 14) |
| Address mask | `0x1040` (`AFTER_INITIALIZE` 1<<12, `AFTER_SWAP` 1<<6) |
| Floor rule | `floor = max(floor, highWaterTick - offsetTicks)`. The opening floor is the opening tick minus `offsetTicks`. After each swap the hook reads the pool's price, reverts with `BelowFloor` if it is under the floor price (it compares prices rather than ticks, because a sell that stops exactly on an initialized floor tick is recorded as `floorTick - 1`), and raises the floor if the tick is a new high. |
| Which price | The pool tick, so the price of `currency0` in `currency1`. The floor protects holders of `currency0`. |
| Pool fee | Untouched. It does not override the fee and works with any fee tier. |
| Funds | None held, none taken. No return-delta flags are set. Storage is two ticks per pool. |
| Pools served | Any number. Each pool key is configured separately. |
| Admin | None. No owner, no setter, no pause, no upgrade path, so nobody can lower a floor. |

## What it does not do

- It does not buy anything. It holds no capital, so it does not defend the floor with a bid: once the price reaches the floor, selling into the pool stops until the price recovers.
- It does not stop liquidity from leaving. Providers can withdraw at any price.
- It does not stop trading on other venues, so the market price can sit below the floor elsewhere.
- It does not ignore manipulation of the high. Any swap that ends above the old high raises the floor permanently, so one large buy in a thin pool moves the floor up and nothing moves it back.
- It does not partially fill a sell for a caller that passes no price limit: that swap reverts. A caller that passes `sqrtPriceFloorX96(id)` as the limit fills up to the floor and stops.
- It does not allow the offset to change once the pool exists.

## How it works

A token's floor price is normally a promise: a treasury that says it will bid, a team that says it will buy back. Promises are only as good as the balance behind them and the people holding the keys. This hook makes the floor a property of the pool instead.

It records the highest tick the pool has ever reached and refuses to let the price settle more than `offsetTicks` below it: floor = max(floor, highWaterTick - offsetTicks) The floor is monotone by construction. It has no setter, no owner and no emergency path, so it cannot be lowered by anyone, including whoever deployed the pool. A rally raises it permanently; a decline never moves it.

How a swap meets the floor matters, so it is worth being precise. Uniswap v4 swaps already take a `sqrtPriceLimitX96`, and {sqrtPriceFloorX96} returns exactly the value to pass: a swap carrying it fills as much as the floor allows and stops there, which is the behaviour a seller wants. The `afterSwap` check is the backstop for callers that pass no limit, and for those the swap reverts rather than partially filling.

Routers should read the floor; the revert exists so that a router which does not cannot break the invariant. One tick is one basis point to within rounding, so `offsetTicks = 2000` is a floor twenty percent below the high.

## Prior art

Floor prices are usually a treasury commitment (protocol-owned liquidity, OHM-style backing) or a buyback hook that spends fees defending a level. Both depend on a balance and on whoever can move it. Enforcing a monotone floor as an invariant of the pool, with no treasury and no key, is a different construction: nothing is spent defending it and nothing can lower it.

## Where it does not help

This guarantees the pool will not print below the floor. It does not guarantee anyone can sell at the floor, because it holds no capital: once the price reaches the floor there is simply no more selling into the pool, and a holder who wants out has to wait for the price to recover or trade elsewhere. It converts a liquidity risk into a liquidity halt, honestly and predictably, but it does not make the risk disappear. A pool that needs a real bid at the floor needs a treasury behind it, and this is not that.

## Using it

The constructor takes one argument, the chain's Uniswap v4 `PoolManager`. The address must carry the `0x1040` permission bits, so it is deployed with a mined CREATE2 salt (`script/Deploy.s.sol` mines it and resolves the `PoolManager` from the chain id).

Uniswap v4 removed `hookData` from `initialize`, so per-pool parameters arrive out of band. Call `configure` for a pool key whose pool does not exist yet, then initialize. Once the pool exists the offset is final. Until then anyone can call `configure` again for the same key and replace it, so configure and initialize in one transaction (or read `configOf` right before you initialize).

```solidity
RatchetFloorHook hook = new RatchetFloorHook{salt: salt}(poolManager);

hook.configure(key, RatchetFloorHook.Config({offsetTicks: 2000}));

poolManager.initialize(key, startingSqrtPriceX96);
```

One tick is a 0.01% price step, so `offsetTicks: 2000` puts the floor about 18% below the high (1.0001^-2000 is 0.819). Sellers should pass the floor as the swap's price limit:

```solidity
uint160 limit = hook.sqrtPriceFloorX96(poolId); // price at the current floor tick
// swap(..., sqrtPriceLimitX96: limit) fills up to the floor and stops
```

Read the state with `floorOf(id)` (high-water tick and floor tick), `floorTick(id)` and `configOf(id)`. `FloorRaised` is emitted when a new high raises the floor and never for a decline.

### Parameters

| Parameter | Type | Units |
| --- | --- | --- |
| `offsetTicks` | `uint24` | ticks below the high-water tick. Must not be zero. A value wider than the whole tick range (1,774,544) puts the floor at the lowest tick |

## What it reverts with

| Error | Meaning |
| --- | --- |
| `BelowFloor(int24,int24)` | The swap would leave the pool below its floor. Pass `sqrtPriceFloorX96` as the swap's price limit. |
| `InvalidOffset()` | `offsetTicks` was zero, which would pin the floor to the current price and stop the pool trading down. |
| `PoolAlreadyInitialized()` | The pool already exists, so its configuration is final. |
| `PoolNotConfigured()` | The pool was initialized without a configuration for this hook. |

## The callbacks it claims

Uniswap v4 reads a hook's permissions from the low fourteen bits of its own address, which is why deploying one means mining a CREATE2 salt. This hook claims 2 of the fourteen:

- `afterInitialize`
- `afterSwap`

Mask: `0x1040`, so every deployment of this hook has an address ending in those bits.

## It says what it is, on-chain

Every hook in this family implements `IHookMetadata`: four view functions that let an indexer, a wallet, a router or an agent identify a hook from its address alone, with no registry in the loop.

```bash
cast call $HOOK "hookName()(string)"    # RatchetFloor
cast call $HOOK "hookVersion()(string)" # 1.0.0
cast call $HOOK "specURI()(string)"     # the machine-readable manifest
cast call $HOOK "hookTags()(string[])"  # price-floor, launch, no-admin, oracle-free
```

The manifest this repository ships as [`hook.json`](hook.json) is what `specURI()` points at.

## Build and test

```bash
git clone --recurse-submodules https://github.com/nirholas/ratchet-floor
cd ratchet-floor
forge build
forge test
```

Solidity 0.8.26, EVM version `cancun` (Uniswap v4 requires transient storage). The tests were run with Foundry 1.10.1.

## Deploy

```bash
# Dry run: mines the salt and prints the address without sending anything.
forge script script/Deploy.s.sol --rpc-url $RPC_URL

# For real.
forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --verify
```

Needs `PRIVATE_KEY` in the environment and a funded deployer on the target chain. See [`docs/deploying.md`](docs/deploying.md).

## Status

**Unaudited.** The hook extends OpenZeppelin's `BaseHook` from the `uniswap-hooks` library and is tested against a real `PoolManager`. No third party has reviewed it. Read "where it does not help" above before putting money behind it.

Not affiliated with Uniswap Labs.

## FAQ

### What is RatchetFloor?

A Uniswap v4 hook (`RatchetFloorHook`) that keeps a per-pool floor tick. The floor is the highest tick the pool has reached minus `offsetTicks`. It can only go up, and a swap that would end below it reverts.

### How is it different from a treasury floor or a buyback?

A treasury or buyback floor is a promise backed by a balance and by whoever controls it. RatchetFloor holds no balance and has no key: the floor is an invariant of the pool, so nothing is spent defending it and nothing can lower it. The cost is that it gives sellers no bid (see the next answer).

### Can I always sell at the floor?

No. The hook refuses swaps that would price the pool below the floor, but it buys nothing. Once the price reaches the floor, there is nobody to sell to inside this pool until the price recovers. It turns a falling price into a halt.

### What does a swap that hits the floor do?

If the swap carries `sqrtPriceFloorX96(id)` as its `sqrtPriceLimitX96`, it fills as far as the floor allows and stops. If it carries no useful limit, the `afterSwap` check reverts with `BelowFloor(tick, floorTick)`. Routers should read the floor and pass it as the limit.

### Can the floor be lowered?

No. There is no setter, no owner and no emergency path, and the code only ever replaces the floor with a higher value. The offset is fixed when the pool is created.

### Can someone push the floor up on purpose?

Yes. Any swap that ends above the old high raises the floor by the same amount, permanently. In a thin pool a single large buy can ratchet the floor far above where the market later settles, and the pool then cannot trade below it. Size the liquidity and the offset with that in mind.

### Which price does it protect?

The pool tick, which is the price of `currency0` measured in `currency1`. A holder of `currency0` is protected from the price falling below the floor. For a pool where the token you care about is `currency1`, the floor is on the wrong side.

### Can the offset change after the pool exists?

No. `configure` reverts with `PoolAlreadyInitialized` once the pool exists. Before that it has no one-shot guard, so anyone can call it again for the same key and overwrite the offset: configure and initialize in one transaction.

### Which permission bits does it need, and is it deployed or audited?

`afterInitialize` and `afterSwap`: mask `0x1040`. It is unaudited and this repository lists no live deployment. `forge test` runs 12 tests (two are fuzz tests), and `script/Deploy.s.sol` takes only the `PoolManager` for the current chain.

<!-- three.ws:growth -->
## More from the same author

- [All repositories by nirholas](https://github.com/nirholas/nirholas#readme): the full catalog, grouped by topic
- [three.ws](https://three.ws): the platform for 3D AI agents with Solana wallets, a skill marketplace and x402 payments
- Questions or ideas: [open an issue](https://github.com/nirholas/ratchet-floor/issues) or [start a discussion](https://github.com/nirholas/ratchet-floor/discussions)

<!-- /three.ws:growth -->

<!-- nirholas:watermark -->

---

<p align="center">
  Built by <a href="https://github.com/nirholas"><b>nirholas</b></a> · <a href="https://x.com/nichxbt">@nichxbt</a> · <a href="https://github.com/nirholas">github.com/nirholas</a>
</p>

<!-- /nirholas:watermark -->
