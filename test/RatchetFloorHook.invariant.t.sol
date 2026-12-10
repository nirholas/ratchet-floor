// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {RatchetFloorHook} from "src/hooks/RatchetFloorHook.sol";
import {ForgeTest} from "./utils/ForgeTest.sol";

/**
 * @title RatchetFloorHandler
 * @notice Drives a floored pool through random buys, sells (unlimited, limited at the floor, or limited a few ticks
 * down), and liquidity entering and leaving at random ranges. Keeps its own ledger of the highest tick any swap left
 * the pool at, and counts anything that broke a per-call rule.
 */
contract RatchetFloorHandler is Test {
    using StateLibrary for IPoolManager;

    RatchetFloorHook internal immutable hook;
    IPoolManager internal immutable manager;
    PoolSwapTest internal immutable swapRouter;
    PoolModifyLiquidityTest internal immutable liquidityRouter;
    PoolKey internal key;
    PoolId internal immutable id;

    struct Position {
        int24 lower;
        int24 upper;
        uint128 liquidity;
        bytes32 salt;
    }

    Position[] internal positions;
    uint256 internal saltNonce;

    /// @notice The highest tick any successful swap left the pool at, starting from the opening tick.
    int24 public ghostHighWater;

    /// @notice Times a call lowered the floor or the high-water mark. Must stay zero.
    uint256 public ratchetWentDown;
    /// @notice Times a successful call left the pool priced under its floor. Must stay zero.
    uint256 public settledBelowFloor;
    /// @notice Times a sell that carried `sqrtPriceFloorX96` as its limit, from above the floor, was refused. Must
    /// stay zero: that is the path the hook tells every router to take.
    uint256 public floorLimitedSellRefused;
    /// @notice Times a swap or a liquidity change that the floor has no business with moved the floor anyway.
    uint256 public floorMovedWithoutANewHigh;

    uint256 public buys;
    uint256 public sells;
    uint256 public sellsRefused;
    uint256 public liquidityChanges;

    constructor(
        RatchetFloorHook _hook,
        IPoolManager _manager,
        PoolSwapTest _swapRouter,
        PoolModifyLiquidityTest _liquidityRouter,
        PoolKey memory _key,
        int24 openingTick
    ) {
        hook = _hook;
        manager = _manager;
        swapRouter = _swapRouter;
        liquidityRouter = _liquidityRouter;
        key = _key;
        id = _key.toId();
        ghostHighWater = openingTick;

        IERC20 token0 = IERC20(Currency.unwrap(_key.currency0));
        IERC20 token1 = IERC20(Currency.unwrap(_key.currency1));
        deal(address(token0), address(this), 1e30);
        deal(address(token1), address(this), 1e30);
        token0.approve(address(_swapRouter), type(uint256).max);
        token1.approve(address(_swapRouter), type(uint256).max);
        token0.approve(address(_liquidityRouter), type(uint256).max);
        token1.approve(address(_liquidityRouter), type(uint256).max);
    }

    function positionCount() external view returns (uint256) {
        return positions.length;
    }

    function positionAt(uint256 i) external view returns (Position memory) {
        return positions[i];
    }

    function _price() private view returns (uint160 sqrtPriceX96, int24 tick) {
        (sqrtPriceX96, tick,,) = manager.getSlot0(id);
    }

    function _swap(bool zeroForOne, int256 amountSpecified, uint160 limit) private returns (bool ok) {
        try swapRouter.swap(
            key,
            SwapParams({zeroForOne: zeroForOne, amountSpecified: amountSpecified, sqrtPriceLimitX96: limit}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        ) {
            return true;
        } catch {
            return false;
        }
    }

    /// @dev Checks every rule a single call must keep, given the state just before it.
    function _afterCall(int24 highBefore, int24 floorBefore, bool swapped) private {
        (int24 highAfter, int24 floorAfter) = hook.floorOf(id);
        if (highAfter < highBefore || floorAfter < floorBefore) ratchetWentDown++;

        (uint160 sqrtPriceX96, int24 tick) = _price();
        if (sqrtPriceX96 < TickMath.getSqrtPriceAtTick(floorAfter)) settledBelowFloor++;

        if (swapped && tick > ghostHighWater) ghostHighWater = tick;
        bool newHigh = swapped && tick > highBefore;
        if (!newHigh && (highAfter != highBefore || floorAfter != floorBefore)) floorMovedWithoutANewHigh++;
    }

    /// @notice A buy (currency1 in, price up), exact-in or exact-out, limited a bounded number of ticks above the
    /// current price so one trade cannot run the price off the end of the liquidity.
    function buy(bool exactIn, uint256 amount, uint256 tickMove) external {
        amount = bound(amount, 1e9, 40e18);
        tickMove = bound(tickMove, 1, 4000);
        (, int24 tick) = _price();
        int256 target = int256(tick) + int256(tickMove);
        if (target >= TickMath.MAX_TICK - 1) return;

        (int24 highBefore, int24 floorBefore) = hook.floorOf(id);
        bool ok = _swap(false, exactIn ? -int256(amount) : int256(amount), TickMath.getSqrtPriceAtTick(int24(target)));
        if (!ok) return;
        buys++;
        _afterCall(highBefore, floorBefore, true);
    }

    /// @notice A sell (currency0 in, price down) with one of three limits: the floor price (the documented router
    /// path), no limit at all (the backstop must refuse anything that ends under the floor), or a bounded number of
    /// ticks down (which may or may not reach the floor).
    function sell(bool exactIn, uint256 amount, uint256 limitMode, uint256 tickMove) external {
        amount = bound(amount, 1e9, 40e18);
        limitMode = limitMode % 3;
        (uint160 sqrtPriceX96, int24 tick) = _price();
        uint160 floorPrice = hook.sqrtPriceFloorX96(id);

        uint160 limit;
        if (limitMode == 0) {
            // At the floor already: a limit at or above the price is a PoolManager error, not a floor decision.
            if (sqrtPriceX96 <= floorPrice) return;
            limit = floorPrice;
        } else if (limitMode == 1) {
            limit = TickMath.MIN_SQRT_PRICE + 1;
        } else {
            int256 target = int256(tick) - int256(bound(tickMove, 1, 4000));
            if (target <= TickMath.MIN_TICK + 1) return;
            limit = TickMath.getSqrtPriceAtTick(int24(target));
            if (limit >= sqrtPriceX96) return;
        }

        (int24 highBefore, int24 floorBefore) = hook.floorOf(id);
        bool ok = _swap(true, exactIn ? -int256(amount) : int256(amount), limit);
        if (!ok) {
            sellsRefused++;
            if (limitMode == 0) floorLimitedSellRefused++;
            return;
        }
        sells++;
        _afterCall(highBefore, floorBefore, true);
    }

    /// @notice Liquidity enters at a random range. The hook does not gate liquidity, and adding it
    /// does not move the price, so it must never touch the floor.
    function addLiquidity(uint256 lowerSeed, uint256 widthSeed, uint256 liquidity) external {
        int24 lower = int24(int256(bound(lowerSeed, 0, 400)) - 200) * 600;
        int24 upper = lower + int24(int256(bound(widthSeed, 1, 200))) * 60;
        _addLiquidity(lower, upper, liquidity);
    }

    /// @notice Liquidity whose lower edge is the floor itself, so the floor is an initialized tick. A sell that stops
    /// on an initialized tick is where the PoolManager records the tick one below the price, which is exactly the
    /// case a tick comparison gets wrong.
    function addLiquidityOnTheFloor(uint256 widthSeed, uint256 liquidity) external {
        int24 lower = hook.floorTick(id);
        _addLiquidity(lower, lower + int24(int256(bound(widthSeed, 1, 3000))), liquidity);
    }

    function _addLiquidity(int24 lower, int24 upper, uint256 liquidity) private {
        uint128 amount = uint128(bound(liquidity, 1e15, 1e19));
        bytes32 salt = bytes32(++saltNonce);

        (int24 highBefore, int24 floorBefore) = hook.floorOf(id);
        try liquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(lower, upper, int256(uint256(amount)), salt), ""
        ) {
            positions.push(Position(lower, upper, amount, salt));
            liquidityChanges++;
            _afterCall(highBefore, floorBefore, false);
        } catch {}
    }

    /// @notice A random position leaves in full, wherever the price is, including at the floor.
    function removeLiquidity(uint256 index) external {
        if (positions.length == 0) return;
        index = index % positions.length;
        Position memory p = positions[index];

        (int24 highBefore, int24 floorBefore) = hook.floorOf(id);
        try liquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(p.lower, p.upper, -int256(uint256(p.liquidity)), p.salt), ""
        ) {
            positions[index] = positions[positions.length - 1];
            positions.pop();
            liquidityChanges++;
            _afterCall(highBefore, floorBefore, false);
        } catch {}
    }
}

/**
 * @title RatchetFloorHookInvariantTest
 * @notice Stateful properties of the floor that must hold after any sequence of buys, sells and liquidity moves: the
 * floor and the high-water mark only rise, the floor is exactly the offset below the highest price the pool has
 * printed, the pool is never priced under its floor, a floor-limited sell is never refused, and liquidity can always
 * leave.
 */
contract RatchetFloorHookInvariantTest is ForgeTest {
    using StateLibrary for IPoolManager;

    RatchetFloorHook internal hook;
    RatchetFloorHandler internal handler;
    PoolKey internal poolKey;
    PoolId internal poolId;

    uint24 internal constant OFFSET = 500;
    /// @dev Spacing 1, so any tick (the floor included) can be a position edge.
    int24 internal constant SPACING = 1;

    int24 internal lastHighWater;
    int24 internal lastFloor;

    function setUp() public {
        setUpForge();

        hook = RatchetFloorHook(
            deployHookTo(
                "src/hooks/RatchetFloorHook.sol:RatchetFloorHook",
                uint160(Hooks.AFTER_INITIALIZE_FLAG | Hooks.AFTER_SWAP_FLAG),
                abi.encode(address(manager))
            )
        );
        poolKey = PoolKey(currency0, currency1, 3000, SPACING, IHooks(address(hook)));
        poolId = poolKey.toId();
        hook.configure(poolKey, RatchetFloorHook.Config(OFFSET));
        manager.initialize(poolKey, SQRT_PRICE_1_1);

        // Background depth the handler cannot pull, so every run has a market to trade against.
        modifyLiquidityRouter.modifyLiquidity(
            poolKey, ModifyLiquidityParams(-60000, 60000, 1e19, bytes32(0)), ZERO_BYTES
        );

        handler = new RatchetFloorHandler(hook, manager, swapRouter, modifyLiquidityRouter, poolKey, 0);
        (lastHighWater, lastFloor) = hook.floorOf(poolId);

        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = RatchetFloorHandler.buy.selector;
        selectors[1] = RatchetFloorHandler.sell.selector;
        selectors[2] = RatchetFloorHandler.addLiquidity.selector;
        selectors[3] = RatchetFloorHandler.addLiquidityOnTheFloor.selector;
        selectors[4] = RatchetFloorHandler.removeLiquidity.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function _expectedFloor(int24 highWater) private pure returns (int24) {
        int256 floor = int256(highWater) - int256(uint256(OFFSET));
        return floor < TickMath.MIN_TICK ? TickMath.MIN_TICK : int24(floor);
    }

    /// @notice Monotone: across the whole sequence, neither the floor nor the high-water mark ever went down, at
    /// any call, and both are at or above where they were at the last check.
    function invariant_theRatchetOnlyRises() public {
        assertEq(handler.ratchetWentDown(), 0, "a call lowered the floor or the high-water mark");
        (int24 highWater, int24 floor) = hook.floorOf(poolId);
        assertGe(highWater, lastHighWater, "high-water fell between checks");
        assertGe(floor, lastFloor, "floor fell between checks");
        (lastHighWater, lastFloor) = (highWater, floor);
    }

    /// @notice The hook's high-water mark is exactly the highest tick any swap has left the pool at, and the floor is
    /// exactly the offset below it: nothing else raises the floor, and no new high is missed.
    function invariant_floorIsTheOffsetBelowTheHighestPricePrinted() public view {
        (int24 highWater, int24 floor) = hook.floorOf(poolId);
        assertEq(highWater, handler.ghostHighWater(), "high-water != highest post-swap tick");
        assertEq(floor, _expectedFloor(highWater), "floor != high-water - offset");
        assertEq(hook.floorTick(poolId), floor, "floorTick view disagrees with floorOf");
        assertEq(hook.sqrtPriceFloorX96(poolId), TickMath.getSqrtPriceAtTick(floor), "floor price disagrees");
        assertEq(handler.floorMovedWithoutANewHigh(), 0, "the floor moved without a new high");
    }

    /// @notice The core promise: the pool is never left priced under its floor, after any call or at rest.
    function invariant_poolNeverPricesBelowTheFloor() public view {
        assertEq(handler.settledBelowFloor(), 0, "a call left the pool below its floor");
        (uint160 sqrtPriceX96, int24 tick,,) = manager.getSlot0(poolId);
        int24 floor = hook.floorTick(poolId);
        assertGe(sqrtPriceX96, hook.sqrtPriceFloorX96(poolId), "pool price under the floor price");
        // The tick may read `floor - 1` only when the price is exactly the floor price on an initialized tick.
        assertGe(tick, floor - 1, "pool tick more than one under the floor");
    }

    /// @notice The documented router path works: no sell limited at the floor, from above it, was ever refused.
    function invariant_aFloorLimitedSellIsNeverRefused() public view {
        assertEq(handler.floorLimitedSellRefused(), 0, "a sell limited at sqrtPriceFloorX96 was refused");
    }

    /// @notice Liveness from any state, on a snapshot: a sell limited at the floor fills when the price is above it
    /// and leaves the pool at or above the floor; a small buy always fills; and every position can leave in full.
    function invariant_marketStaysUsableAndLiquidityCanLeave() public {
        uint256 snapshot = vm.snapshotState();
        uint160 floorPrice = hook.sqrtPriceFloorX96(poolId);

        if (poolSqrtPrice(poolKey) > floorPrice) {
            swapRouter.swap(
                poolKey,
                SwapParams({zeroForOne: true, amountSpecified: -1e30, sqrtPriceLimitX96: floorPrice}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ZERO_BYTES
            );
            assertEq(poolSqrtPrice(poolKey), floorPrice, "an unbounded floor-limited sell did not stop at the floor");
        }

        swapRouter.swap(
            poolKey,
            SwapParams({zeroForOne: false, amountSpecified: -1e12, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );

        uint256 count = handler.positionCount();
        for (uint256 i = 0; i < count; i++) {
            RatchetFloorHandler.Position memory p = handler.positionAt(i);
            vm.prank(address(handler));
            modifyLiquidityRouter.modifyLiquidity(
                poolKey, ModifyLiquidityParams(p.lower, p.upper, -int256(uint256(p.liquidity)), p.salt), ZERO_BYTES
            );
            (uint128 left,,) = manager.getPositionInfo(
                poolId, address(modifyLiquidityRouter), p.lower, p.upper, p.salt
            );
            assertEq(left, 0, "a position could not leave in full");
        }
        vm.revertToState(snapshot);
    }

    /// @notice A run that never traded would pass every invariant vacuously; refuse that.
    function afterInvariant() public view {
        assertGt(handler.buys(), 0, "the handler never bought");
        assertGt(handler.sells(), 0, "the handler never sold");
    }
}
