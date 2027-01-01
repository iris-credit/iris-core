// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../ForkTest.t.sol";

import {CompoundV3Adapter, IComet} from "../../../src/adapters/CompoundV3Adapter.sol";

/// @dev What the tests use of Comet beyond the adapter's calls.
interface ICometMarket is IComet {
    error BadAsset();
    error BadPrice();
    error NotCollateralized();
    error Paused();

    function absorb(address absorber, address[] calldata accounts) external;
    function accrueAccount(address account) external;
    function isLiquidatable(address account) external view returns (bool);
    function pause(bool supply, bool transfer, bool withdraw, bool absorb, bool buy) external;
    function pauseGuardian() external view returns (address);
    function supplyTo(address dst, address asset, uint256 amount) external;
}

/// @dev Compound V3's main USDC and USDT markets on CompoundV3Adapter.
/// Where Comet differs from Aave: a liquidation takes all of the collateral at a discount and leaves what exceeds the
/// debt as base supplied by the pod, a withdrawal has to stay under the borrow line rather than the liquidation line,
/// and repaying is a supply, so a supply pause stops it.
contract CompoundV3ForkTest is ForkTest {
    using MathLib for uint128;
    using MathLib for uint256;
    using SafeTransferLib for address;

    uint256 internal constant AAVE_V3 = uint256(VenueId.AAVE_V3);
    uint256 internal constant MORPHO_BLUE = uint256(VenueId.MORPHO_BLUE);
    /// @dev An id no other venue uses.
    uint256 internal constant COMPOUND_V3 = 11;

    ICometMarket internal constant COMET_USDC = ICometMarket(0xc3d688B66703497DAA19211EEdff47f25384cdc3);
    ICometMarket internal constant COMET_USDT = ICometMarket(0x3Afdc9BCA9213A35503b077a6072F3D0d5AB0840);
    /// @dev Another market whose base token is USDC, enabled only by the test that moves a loan between two Comets.
    ICometMarket internal constant COMET_USDC_2 = ICometMarket(0x207158a267CBD2598BB3d611D8CBdEE2709F2F8C);

    uint256 internal constant WBTC_COLLATERAL = 5e8;

    address immutable liquidator = makeAddr("liquidator");

    CompoundV3Adapter internal compoundV3Adapter;
    bytes internal usdcData = abi.encode(COMET_USDC);
    bytes internal usdtData = abi.encode(COMET_USDT);
    bytes internal morphoData;
    uint256 internal nextNonce;

    address internal usdc;
    address internal usdt;
    address internal wbtc;
    address internal wstEth;

    function setUp() public override {
        // At the harness block the USDC and USDT markets run an older implementation and COMET_USDC_2 does not exist.
        config.blockNumber = 26655000;
        super.setUp();

        // At this block the default "solver" label address carries EIP-7702 code, which sends its signatures down the
        // ERC-1271 path.
        (solver, solverPk) = makeAddrAndKey("iris-compound-fork-solver");
        require(solver.code.length == 0, "solver has code");

        usdc = getAddress("USDC");
        usdt = getAddress("USDT");
        wbtc = getAddress("WBTC");
        wstEth = getAddress("wstETH");

        compoundV3Adapter = new CompoundV3Adapter();
        morphoData = abi.encode(MorphoBlueUtils.idToMarketParams(morphoBlue, getMorphoMarketId("WBTC/USDC")));
        vm.label(address(compoundV3Adapter), "compoundV3Adapter");
        vm.label(address(COMET_USDC), "cometUsdc");
        vm.label(address(COMET_USDT), "cometUsdt");

        vm.startPrank(owner);
        iris.setVenueAdapter(COMPOUND_V3, address(compoundV3Adapter));
        iris.enableData(keccak256(usdcData));
        iris.enableData(keccak256(usdtData));
        blm.setParams(usdc, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        blm.setParams(usdt, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        vm.stopPrank();
    }

    /* LIFECYCLE */

    function testTakeRepayEscapeWbtcUsdc() public {
        _takeRepayEscape(wbtc, usdc, WBTC_COLLATERAL, 0.5e8, usdcData);
    }

    function testTakeRepayEscapeWstEthUsdc() public {
        _takeRepayEscape(wstEth, usdc, 100e18, 10e18, usdcData);
    }

    function testTakeRepayEscapeWstEthUsdt() public {
        _takeRepayEscape(wstEth, usdt, 100e18, 10e18, usdtData);
    }

    function testLeavesNoAllowance() public {
        address pod = _openWbtc(0.6e18, 30 days);
        _assertNoAllowance(pod);

        deal(wbtc, borrower, 1e8);
        vm.startPrank(borrower);
        wbtc.safeApproveWithRetry(address(iris), 1e8);
        iris.supplyCollateral(pod, 1e8);
        vm.stopPrank();
        _assertNoAllowance(pod);

        _forward(1 days);
        _refinance(pod, AAVE_V3, "");
        _assertNoAllowance(pod);
        _refinance(pod, COMPOUND_V3, usdcData);
        _assertNoAllowance(pod);

        _repay(pod, borrower);
        _assertNoAllowance(pod);
    }

    /* VIEWS */

    function testIndicesMatchCometAccrual() public {
        uint256[4] memory elapsed = [uint256(0), 1, 1 hours, 30 days];
        for (uint256 i; i < elapsed.length; i++) {
            vm.warp(vm.getBlockTimestamp() + elapsed[i]);
            (uint256 collateralIndex, uint256 debtIndex) = compoundV3Adapter.indices(wbtc, usdc, usdcData);
            COMET_USDC.accrueAccount(address(this));
            assertEq(collateralIndex, 1e27);
            assertEq(debtIndex, COMET_USDC.totalsBasic().baseBorrowIndex);
        }
    }

    function testPriceMatchesAaveV3() public view {
        assertApproxEqRel(compoundV3Adapter.price(wbtc, usdc, usdcData), aaveV3Adapter.price(wbtc, usdc, ""), 0.01e18);
        assertApproxEqRel(
            compoundV3Adapter.price(wstEth, usdt, usdtData), aaveV3Adapter.price(wstEth, usdt, ""), 0.01e18
        );
    }

    function testPriceFollowsBothFeeds() public {
        uint256 price = compoundV3Adapter.price(wbtc, usdc, usdcData);

        _setWbtcPrice(0.5e18);
        assertApproxEqRel(compoundV3Adapter.price(wbtc, usdc, usdcData), price / 2, 1e12);

        vm.clearMockedCalls();
        address basePriceFeed = COMET_USDC.baseTokenPriceFeed();
        vm.mockCall(
            basePriceFeed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), COMET_USDC.getPrice(basePriceFeed) / 2, block.timestamp, block.timestamp, uint80(1))
        );
        assertApproxEqRel(compoundV3Adapter.price(wbtc, usdc, usdcData), 2 * price, 1e12);
    }

    /// @dev Comet can liquidate the pod exactly when its LTV passes the adapter's lltv.
    function testLltvIsWhereCometLiquidates() public {
        address pod = _openWbtc(0.78e18, 30 days);
        uint256 lltv = compoundV3Adapter.lltv(wbtc, usdc, usdcData);

        _setWbtcPrice(WAD.mulDivDown(0.78e18, lltv - 0.001e18));
        assertLt(_ltv(pod), lltv);
        assertFalse(COMET_USDC.isLiquidatable(pod));

        _setWbtcPrice(WAD.mulDivDown(0.78e18, lltv + 0.001e18));
        assertGt(_ltv(pod), lltv);
        assertTrue(COMET_USDC.isLiquidatable(pod));
    }

    /* VENUE CHECKS */

    function testRejectsAnotherDebtToken() public {
        _expectTakeRevert(
            _quote(wbtc, usdt, WBTC_COLLATERAL, 10_000e6, 30 days, COMPOUND_V3, usdcData),
            abi.encodeWithSelector(IVenueAdapter.DebtTokenMismatch.selector)
        );
    }

    function testRejectsBaseTokenAsCollateral() public {
        _expectTakeRevert(
            _quote(usdc, usdc, 20_000e6, 10_000e6, 30 days, COMPOUND_V3, usdcData),
            abi.encodeWithSelector(IVenueAdapter.CollateralTokenMismatch.selector)
        );
    }

    function testRejectsUnlistedCollateral() public {
        _expectTakeRevert(
            _quote(usdt, usdc, 20_000e6, 10_000e6, 30 days, COMPOUND_V3, usdcData),
            abi.encodeWithSelector(ICometMarket.BadAsset.selector)
        );
    }

    /// @dev `enter` turns such a loan away, so Iris never reaches these checks. They are called on the adapter itself.
    function testEveryCallChecksItsTokens() public {
        vm.expectRevert(IVenueAdapter.CollateralTokenMismatch.selector);
        compoundV3Adapter.supplyCollateral(usdc, 1, usdcData);
        vm.expectRevert(IVenueAdapter.CollateralTokenMismatch.selector);
        compoundV3Adapter.withdrawCollateral(usdc, 1, receiver, usdcData);
        vm.expectRevert(IVenueAdapter.DebtTokenMismatch.selector);
        compoundV3Adapter.repay(wbtc, 1, usdcData);
        vm.expectRevert(IVenueAdapter.CollateralTokenMismatch.selector);
        compoundV3Adapter.exit(usdc, 1, usdc, 0, receiver, usdcData);
        vm.expectRevert(IVenueAdapter.DebtTokenMismatch.selector);
        compoundV3Adapter.exit(wbtc, 1, usdt, 0, receiver, usdcData);
    }

    /// @dev Iris accepts an enabled data on every venue.
    function testRejectsAnotherVenuesData() public {
        Quote memory quote = _quote(wbtc, usdc, WBTC_COLLATERAL, 10_000e6, 30 days, COMPOUND_V3, "");
        bytes memory signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert();
        iris.take(quote, signature);

        quote = _quote(wbtc, usdc, WBTC_COLLATERAL, 10_000e6, 30 days, COMPOUND_V3, morphoData);
        signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert();
        iris.take(quote, signature);
    }

    /// @dev Iris lets collateral out up to the liquidation line (85% for WBTC), Comet up to the borrow line (80%).
    function testWithdrawStopsAtCometsBorrowLine() public {
        address pod = _openWbtc(0.78e18, 30 days);

        vm.startPrank(borrower);
        iris.withdrawCollateral(pod, _withdrawalTo(0.78e18, 0.79e18), receiver);
        vm.expectRevert(ICometMarket.NotCollateralized.selector);
        iris.withdrawCollateral(pod, _withdrawalTo(0.79e18, 0.82e18), receiver);
        vm.expectRevert(IIris.InsufficientCollateral.selector);
        iris.withdrawCollateral(pod, _withdrawalTo(0.79e18, 0.87e18), receiver);
        vm.stopPrank();
    }

    /* REFINANCE */

    function testRefinanceFromAndToAaveV3AndMorphoBlue() public {
        uint256 debt = _debtAt(wbtc, usdc, WBTC_COLLATERAL, 0.6e18, usdcData);
        address pod = _open(_quote(wbtc, usdc, WBTC_COLLATERAL, debt, 30 days, AAVE_V3, ""));

        _forward(3 days);
        _refinance(pod, COMPOUND_V3, usdcData);
        _forward(3 days);
        _refinance(pod, MORPHO_BLUE, morphoData);
        _forward(3 days);
        _refinance(pod, COMPOUND_V3, usdcData);

        _forward(3 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod);
        assertApproxEqAbs(wbtc.balanceOf(receiver), WBTC_COLLATERAL, 5);
    }

    /* LIQUIDATION */

    function testLiquidateOverdue() public {
        address pod = _openWbtc(0.6e18, MIN_DURATION);

        _forward(MIN_DURATION + TIME_TO_MAX_LIF + 1);

        uint256 repaid = _fundLiquidation(pod);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(pod, receiver);

        uint256 collateralPrice = compoundV3Adapter.price(wbtc, usdc, usdcData);
        assertEq(seized, repaid.mulDivDown(WAD + MAX_LIF, WAD).mulDivDown(ORACLE_PRICE_SCALE, collateralPrice));
        assertEq(wbtc.balanceOf(receiver), seized);
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        assertEq(venueCollateral, WBTC_COLLATERAL - seized);
        assertEq(venueDebt, 0);

        vm.prank(borrower);
        iris.escape(pod, borrower);
        assertEq(wbtc.balanceOf(borrower), WBTC_COLLATERAL - seized);
        _assertClosed(pod);
    }

    function testLiquidateBond() public {
        // A near-zero bond and no fixed leg: two days of Comet's borrow rate put the bond underwater.
        vm.prank(owner);
        blm.setParams(usdc, 1e12, 0);
        uint256 debt = _debtAt(wbtc, usdc, WBTC_COLLATERAL, 0.6e18, usdcData);
        Quote memory quote = _quote(wbtc, usdc, WBTC_COLLATERAL, debt, 30 days, COMPOUND_V3, usdcData);
        quote.fixedRate = 0;
        address pod = _open(quote);

        _forward(2 days);

        (, uint256 venueDebtBefore) = _venuePosition(pod);
        uint256 seized = iris.liquidateBond(pod, liquidator);
        assertEq(usdc.balanceOf(liquidator), seized);
        _assertNoAllowance(pod);
        (, uint256 venueDebt) = _venuePosition(pod);
        assertApproxEqAbs(venueDebt, venueDebtBefore - (quote.bond - seized), 2);

        // The loan is resolved for Iris; the borrower closes the variable-rate venue position with escape.
        deal(usdc, borrower, venueDebt);
        vm.startPrank(borrower);
        usdc.safeApproveWithRetry(address(iris), venueDebt);
        iris.escape(pod, receiver);
        vm.stopPrank();
        _assertClosed(pod);
    }

    function testEscapePaysLeftoverOfCometLiquidation() public {
        address pod = _openThenAbsorb();
        uint256 leftover = COMET_USDC.balanceOf(pod);
        assertGt(leftover, 0);
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        assertEq(venueCollateral, 0);
        assertEq(venueDebt, 0);

        iris.rebase(pod);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.collateral, 0);
        assertEq(pos.debt, 0);
        assertEq(pos.bondRequirement, 0);

        // The fixed interest accrued before the liquidation is still owed.
        assertGt(pos.fixedLeg, 0);
        vm.prank(borrower);
        vm.expectRevert(IIris.LoanNotResolved.selector);
        iris.escape(pod, receiver);

        _repay(pod, borrower);
        uint256 receiverBalanceBefore = usdc.balanceOf(receiver);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertApproxEqAbs(usdc.balanceOf(receiver) - receiverBalanceBefore, leftover, 2);
        assertEq(COMET_USDC.balanceOf(pod), 0);
        _assertClosed(pod);
    }

    /// @dev The solver can refinance a liquidated pod until Iris rebases it. Aave and Morpho refuse its zero borrow,
    /// another Comet accepts it.
    function testRefinanceCannotStrandLeftover() public {
        bytes memory otherData = abi.encode(COMET_USDC_2);
        vm.prank(owner);
        iris.enableData(keccak256(otherData));
        address pod = _openThenAbsorb();
        assertGt(COMET_USDC.balanceOf(pod), 0);

        vm.prank(solver);
        vm.expectRevert(CompoundV3Adapter.LeftoverNotCollected.selector);
        iris.refinance(pod, solver, COMPOUND_V3, otherData);
    }

    /* VENUE FAILURES */

    function testPriceFailureBlocksPricedPathsOnly() public {
        address pod = _openWbtc(0.6e18, 30 days);

        _setWbtcPrice(0);
        vm.prank(borrower);
        vm.expectRevert(ICometMarket.BadPrice.selector);
        iris.withdrawCollateral(pod, 0.1e8, receiver);

        // Repay and escape read no price, so the borrower can still leave.
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod);
    }

    function testSupplyPauseBlocksRepayAndWithdrawPauseBlocksEscape() public {
        address pod = _openWbtc(0.6e18, 30 days);
        address pauseGuardian = COMET_USDC.pauseGuardian();

        vm.prank(pauseGuardian);
        COMET_USDC.pause(true, false, false, false, false);
        _fundRepay(pod, borrower);
        vm.prank(borrower);
        vm.expectRevert(ICometMarket.Paused.selector);
        iris.repay(pod);

        vm.prank(pauseGuardian);
        COMET_USDC.pause(false, false, true, false, false);
        vm.startPrank(borrower);
        iris.repay(pod);
        vm.expectRevert(ICometMarket.Paused.selector);
        iris.escape(pod, receiver);
        vm.stopPrank();

        vm.prank(pauseGuardian);
        COMET_USDC.pause(false, false, false, false, false);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod);
    }

    /// @dev Comet applies a new rate curve to the whole time since its last accrual. An index Iris stored from the old
    /// curve is then ahead of Comet's, and calls on the pod revert until interest catches up.
    function testRateCutBlocksPodUntilIndexCatchesUp() public {
        address pod = _openWbtc(0.6e18, 30 days);
        COMET_USDC.accrueAccount(address(this));

        vm.warp(vm.getBlockTimestamp() + 10 minutes);
        iris.rebase(pod);

        uint256 borrowRate = COMET_USDC.getBorrowRate(COMET_USDC.getUtilization());
        vm.mockCall(
            address(COMET_USDC),
            abi.encodeWithSelector(IComet.getBorrowRate.selector),
            abi.encode(uint64(borrowRate * 9 / 10))
        );
        // The new curve takes 10 / 0.9 = 11.1 minutes to the index the old one reached in ten.
        vm.warp(vm.getBlockTimestamp() + 1 minutes);
        vm.expectRevert(stdError.arithmeticError);
        iris.rebase(pod);

        vm.warp(vm.getBlockTimestamp() + 12 seconds);
        iris.rebase(pod);
    }

    /* DONATIONS */

    /// @dev Base the pod already holds goes to the receiver of the take. The pod still borrows the whole debt, so Comet
    /// still checks its collateral.
    function testTakeBorrowsTheWholeDebt() public {
        uint256 debt = _debtAt(wbtc, usdc, WBTC_COLLATERAL, 0.6e18, usdcData);
        uint256[4] memory supplied = [uint256(2), debt - 50e6, debt + 2, 3 * debt];
        uint256 snapshot = vm.snapshotState();

        for (uint256 i; i < supplied.length; i++) {
            _supplyTo(vm.computeCreateAddress(address(iris), vm.getNonce(address(iris))), usdc, supplied[i]);

            _expectTakeRevert(
                _quote(wbtc, usdc, 1, debt, 30 days, COMPOUND_V3, usdcData),
                abi.encodeWithSelector(ICometMarket.NotCollateralized.selector)
            );

            address pod = _openWbtc(0.6e18, 30 days);
            (, uint256 venueDebt) = _venuePosition(pod);
            assertApproxEqAbs(venueDebt, debt, 1);
            assertEq(COMET_USDC.balanceOf(pod), 0);
            vm.revertToState(snapshot);
        }
    }

    /// @dev Anyone can supply to the address the next pod will have, and to a live pod.
    function testSupplyToPodDoesNotBreakLoan() public {
        address next = vm.computeCreateAddress(address(iris), vm.getNonce(address(iris)));
        _supplyTo(next, usdc, 1_000e6);
        _supplyTo(next, wbtc, 1e4);

        address pod = _openWbtc(0.6e18, 30 days);
        assertEq(pod, next);

        // Base supplied before the take went to its receiver. An account with debt holds no base, so base supplied now
        // only lowers the debt.
        _supplyTo(pod, usdc, 500e6);
        assertEq(COMET_USDC.balanceOf(pod), 0);
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        assertEq(venueCollateral, WBTC_COLLATERAL + 1e4);
        assertApproxEqAbs(venueDebt, iris.getPosition(pod).debt - 500e6, 2);

        _forward(1 days);
        _refinance(pod, AAVE_V3, "");
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod);
    }

    /* HELPERS */

    /// @dev Takes at 70% LTV, tops up, withdraws twice the top-up, repays ten days in, then escapes.
    function _takeRepayEscape(
        address collateralAsset,
        address debtAsset,
        uint256 collateral,
        uint256 topUp,
        bytes memory data
    ) internal {
        uint256 debt = _debtAt(collateralAsset, debtAsset, collateral, 0.7e18, data);
        address pod = _open(_quote(collateralAsset, debtAsset, collateral, debt, 30 days, COMPOUND_V3, data));
        assertEq(debtAsset.balanceOf(receiver), debt);
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        assertEq(venueCollateral, collateral);
        assertApproxEqAbs(venueDebt, debt, 1);

        deal(collateralAsset, borrower, topUp);
        vm.startPrank(borrower);
        collateralAsset.safeApprove(address(iris), topUp);
        iris.supplyCollateral(pod, topUp);
        iris.withdrawCollateral(pod, 2 * topUp, receiver);
        vm.stopPrank();
        assertEq(collateralAsset.balanceOf(receiver), 2 * topUp);

        _forward(10 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertEq(collateralAsset.balanceOf(receiver), collateral + topUp);
        _assertClosed(pod);
    }

    function _openWbtc(uint256 ltv, uint256 duration) internal returns (address) {
        uint256 debt = _debtAt(wbtc, usdc, WBTC_COLLATERAL, ltv, usdcData);
        return _open(_quote(wbtc, usdc, WBTC_COLLATERAL, debt, duration, COMPOUND_V3, usdcData));
    }

    /// @dev Opens at 78% LTV, then a 10% fall in WBTC's price lets anyone liquidate the pod at Comet.
    function _openThenAbsorb() internal returns (address pod) {
        pod = _openWbtc(0.78e18, 30 days);
        _forward(5 days);
        _setWbtcPrice(0.9e18);
        assertTrue(COMET_USDC.isLiquidatable(pod));

        address[] memory accounts = new address[](1);
        accounts[0] = pod;
        COMET_USDC.absorb(liquidator, accounts);
    }

    /// @dev Sets WBTC's price on the USDC market to `scale` times the one at the fork block.
    function _setWbtcPrice(uint256 scale) internal {
        address priceFeed = COMET_USDC.getAssetInfoByAddress(wbtc).priceFeed;
        vm.clearMockedCalls();
        uint256 wbtcPrice = COMET_USDC.getPrice(priceFeed).mulDivDown(scale, WAD);
        vm.mockCall(
            priceFeed,
            abi.encodeWithSignature("latestRoundData()"),
            abi.encode(uint80(1), wbtcPrice, block.timestamp, block.timestamp, uint80(1))
        );
    }

    function _supplyTo(address account, address asset, uint256 amount) internal {
        deal(asset, address(this), amount);
        asset.safeApproveWithRetry(address(COMET_USDC), amount);
        COMET_USDC.supplyTo(account, asset, amount);
    }

    function _debtAt(address collateralAsset, address debtAsset, uint256 collateral, uint256 ltv, bytes memory data)
        internal
        view
        returns (uint256)
    {
        return collateral.mulDivDown(compoundV3Adapter.price(collateralAsset, debtAsset, data), ORACLE_PRICE_SCALE)
            .mulDivDown(ltv, WAD);
    }

    function _assertNoAllowance(address pod) internal view {
        assertEq(ERC20(wbtc).allowance(pod, address(COMET_USDC)), 0);
        assertEq(ERC20(usdc).allowance(pod, address(COMET_USDC)), 0);
    }

    function _ltv(address pod) internal view returns (uint256) {
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        uint256 collateralPrice = compoundV3Adapter.price(wbtc, usdc, usdcData);
        return venueDebt.mulDivDown(WAD, venueCollateral.mulDivDown(collateralPrice, ORACLE_PRICE_SCALE));
    }

    /// @dev The WBTC to withdraw to take a loan opened at 78% from one LTV to another.
    function _withdrawalTo(uint256 fromLtv, uint256 toLtv) internal pure returns (uint256) {
        return WBTC_COLLATERAL.mulDivDown(0.78e18, fromLtv) - WBTC_COLLATERAL.mulDivDown(0.78e18, toLtv);
    }

    function _venuePosition(address pod) internal view returns (uint256 venueCollateral, uint256 venueDebt) {
        Loan memory loan = iris.getLoan(pod);
        Position memory pos = iris.getPosition(pod);
        return IVenueAdapter(iris.venueAdapter(pos.venueId))
            .positionAssets(pod, loan.collateralToken, loan.debtToken, pos.data);
    }

    /// @dev Gives the quote the next solver nonce, then funds, signs and takes it.
    function _open(Quote memory quote) internal returns (address) {
        quote.nonce = nextNonce++;
        return _openLoan(quote);
    }

    /// @dev Gives the quote the next solver nonce, then funds and approves it without taking it.
    function _fund(Quote memory quote) internal returns (bytes memory signature) {
        quote.nonce = nextNonce++;
        signature = _signQuote(solverPk, quote);

        deal(quote.collateralToken, quote.borrower, quote.collateral);
        deal(quote.debtToken, quote.solver, quote.bond);

        vm.prank(quote.solver);
        quote.debtToken.safeApproveWithRetry(address(iris), quote.bond);
        vm.prank(quote.borrower);
        quote.collateralToken.safeApproveWithRetry(address(iris), quote.collateral);
    }

    function _expectTakeRevert(Quote memory quote, bytes memory revertData) internal {
        bytes memory signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert(revertData);
        iris.take(quote, signature);
    }

    /// @dev The solver moves the loan, paying the venue debt the new position borrows back.
    function _refinance(address pod, uint256 newVenueId, bytes memory newData) internal {
        address debtAsset = iris.getLoan(pod).debtToken;
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);

        deal(debtAsset, solver, venueDebt);
        vm.startPrank(solver);
        debtAsset.safeApproveWithRetry(address(iris), venueDebt);
        iris.refinance(pod, solver, newVenueId, newData);
        vm.stopPrank();

        (uint256 newVenueCollateral, uint256 newVenueDebt) = _venuePosition(pod);
        assertApproxEqAbs(newVenueCollateral, venueCollateral, 2);
        assertApproxEqAbs(newVenueDebt, venueDebt, 2);
        assertEq(debtAsset.balanceOf(solver), venueDebt);
    }

    function _repay(address pod, address payer) internal {
        _fundRepay(pod, payer);
        vm.prank(payer);
        iris.repay(pod);
    }

    /// @dev Funds and approves the exact repay charge, as in SparkLendForkTest.
    function _fundRepay(address pod, address payer) internal {
        Loan memory loan = iris.getLoan(pod);
        deal(loan.debtToken, address(iris), loan.debtToken.balanceOf(address(iris)) + MIN_TEST_AMOUNT);

        Position memory pos = iris.getPosition(pod);
        (,, uint256 fixedLeg, uint256 floatingLeg,) = iris.accrueLegsView(pod);
        if (block.timestamp < loan.maturity) {
            fixedLeg += pos.debt
            .mulDivDown((loan.maturity - block.timestamp) * loan.fixedRate * BP, SECONDS_PER_YEAR * WAD);
        }
        uint256 charge = pos.debt + fixedLeg + floatingLeg.zeroFloorSub(fixedLeg).zeroFloorSub(pos.bond);

        deal(loan.debtToken, payer, charge);
        vm.prank(payer);
        loan.debtToken.safeApproveWithRetry(address(iris), charge);
    }

    /// @dev Funds and approves the exact liquidation charge of an overdue loan, as in LiquidateForkTest.
    function _fundLiquidation(address pod) internal returns (uint256 repaid) {
        Loan memory loan = iris.getLoan(pod);
        deal(loan.debtToken, address(iris), loan.debtToken.balanceOf(address(iris)) + MIN_TEST_AMOUNT);

        Position memory pos = iris.getPosition(pod);
        (,, uint256 fixedLeg, uint256 floatingLeg,) = iris.accrueLegsView(pod);
        repaid = pos.debt + fixedLeg + floatingLeg.zeroFloorSub(fixedLeg).zeroFloorSub(pos.bond);

        deal(loan.debtToken, liquidator, repaid);
        vm.prank(liquidator);
        loan.debtToken.safeApproveWithRetry(address(iris), repaid);
    }

    function _assertClosed(address pod) internal view {
        (uint256 venueCollateral, uint256 venueDebt) = _venuePosition(pod);
        assertEq(venueCollateral, 0);
        assertEq(venueDebt, 0);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.collateral, 0);
        assertEq(pos.debt, 0);
    }

    function _quote(
        address collateralAsset,
        address debtAsset,
        uint256 collateral,
        uint256 debt,
        uint256 duration,
        uint256 venueId_,
        bytes memory data
    ) internal view returns (Quote memory quote) {
        quote.borrower = borrower;
        quote.solver = solver;
        quote.receiver = receiver;
        quote.blm = address(blm);
        quote.collateralToken = collateralAsset;
        quote.debtToken = debtAsset;
        quote.collateral = collateral;
        quote.debt = debt;
        quote.fixedRate = 0.05e18;
        quote.duration = duration;
        quote.overdueRate = 0.1e18;
        quote.overduePeriod = 0;
        quote.bondLltv = bondLltv;
        quote.venueBitmap = (1 << AAVE_V3) | (1 << MORPHO_BLUE) | (1 << COMPOUND_V3);
        quote.venueId = venueId_;
        quote.deadline = block.timestamp;
        quote.data = data;
        quote.bond = blm.bondRequirement(quote);
    }
}
