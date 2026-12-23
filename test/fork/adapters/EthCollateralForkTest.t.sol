// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../ForkTest.t.sol";

import {IPool} from "@aave/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/contracts/interfaces/IPriceOracleGetter.sol";

/// @dev WETH and weETH as collateral for USDC and USDT debt, on Aave V3 (venue 0) and SparkLend (venue 2). Neither
/// venue takes market data, so the pairs need nothing enabled beyond the empty data.
/// WETH is a borrowed reserve: it earns supply yield, which Iris books as the solver's surplus, and the pool can only
/// pay out the WETH borrowers have left in it. weETH has next to no borrowers on either venue.
contract EthCollateralForkTest is ForkTest {
    using MathLib for uint128;
    using MathLib for uint256;
    using SafeTransferLib for address;

    uint256 internal constant AAVE_V3 = uint256(VenueId.AAVE_V3);
    uint256 internal constant SPARK_LEND = 2;
    uint256 internal constant BOTH_VENUES = (1 << AAVE_V3) | (1 << SPARK_LEND);

    uint256 internal constant COLLATERAL = 10e18;
    uint256 internal constant DEBT = 8_000e6;

    address immutable liquidator = makeAddr("liquidator");
    address immutable wethBorrower = makeAddr("wethBorrower");

    IPool internal sparkLendPool;
    address internal sparkLendOracle;

    address internal usdc;
    address internal usdt;
    address internal weth;
    address internal weEth;

    function setUp() public override {
        super.setUp();

        sparkLendPool = IPool(getAddress("sparkLendPool"));
        sparkLendOracle = sparkLendPool.ADDRESSES_PROVIDER().getPriceOracle();
        AaveV3Adapter sparkLendAdapter = new AaveV3Adapter(address(sparkLendPool));
        vm.label(sparkLendOracle, "sparkLendOracle");
        vm.label(address(sparkLendAdapter), "sparkLendAdapter");

        usdc = getAddress("USDC");
        usdt = getAddress("USDT");
        weth = getAddress("WETH");
        weEth = getAddress("weETH");

        vm.startPrank(owner);
        iris.setVenueAdapter(SPARK_LEND, address(sparkLendAdapter));
        blm.setParams(usdc, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        blm.setParams(usdt, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        vm.stopPrank();
    }

    /* LIFECYCLE */

    function testAaveV3TakeRepayEscapeWeEthUsdc() public {
        _takeRepayEscape(AAVE_V3, weEth, usdc);
    }

    function testAaveV3TakeRepayEscapeWeEthUsdt() public {
        _takeRepayEscape(AAVE_V3, weEth, usdt);
    }

    function testSparkLendTakeRepayEscapeWeEthUsdt() public {
        _takeRepayEscape(SPARK_LEND, weEth, usdt);
    }

    function testAaveV3TakeRepayEscapeWethUsdc() public {
        _takeRepayEscape(AAVE_V3, weth, usdc);
    }

    function testAaveV3TakeRepayEscapeWethUsdt() public {
        _takeRepayEscape(AAVE_V3, weth, usdt);
    }

    function testSparkLendTakeRepayEscapeWethUsdt() public {
        _takeRepayEscape(SPARK_LEND, weth, usdt);
    }

    /* LIQUIDATION */

    function testAaveV3LiquidateOverdueWeEthUsdc() public {
        _liquidateOverdue(AAVE_V3, weEth, usdc);
    }

    function testSparkLendLiquidateOverdueWeEthUsdt() public {
        _liquidateOverdue(SPARK_LEND, weEth, usdt);
    }

    function testAaveV3LiquidateOverdueWethUsdc() public {
        _liquidateOverdue(AAVE_V3, weth, usdc);
    }

    /* COLLATERAL YIELD */

    function testAaveV3WethYieldGoesToTheSolver() public {
        address pod = _openLoan(_quote(weth, usdc, 30 days, AAVE_V3, 1 << AAVE_V3));

        _forward(30 days);
        (,,,, uint256 surplus) = iris.accrueLegsView(pod);
        assertGt(surplus, 0);

        _repay(pod, borrower);
        assertEq(iris.claimable(weth, solver), surplus);
        assertEq(weth.balanceOf(address(iris)), surplus);

        // The borrower gets back the collateral supplied, without the yield it earned.
        uint256 receiverBalanceBefore = weth.balanceOf(receiver);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertApproxEqAbs(weth.balanceOf(receiver) - receiverBalanceBefore, COLLATERAL, 2);
    }

    /* NO WETH LIQUIDITY */

    function testAaveV3NoWethLiquidityBlocksRepayWithdrawAndRefinance() public {
        address pod = _openLoan(_quote(weth, usdc, 30 days, AAVE_V3, BOTH_VENUES));

        _forward(1 days);
        uint256 borrowed = _borrowAllAaveV3Weth();

        // A repayment withdraws the surplus the collateral has earned, and the reserve has no WETH to pay it with.
        _fundRepay(pod, borrower);
        vm.prank(borrower);
        vm.expectRevert(stdError.arithmeticError);
        iris.repay(pod);

        vm.prank(borrower);
        vm.expectRevert(stdError.arithmeticError);
        iris.withdrawCollateral(pod, 1e18, receiver);

        // Moving the position to SparkLend withdraws all of the collateral.
        (, uint256 venueDebt) = aaveV3Adapter.positionAssets(pod, weth, usdc, "");
        deal(usdc, solver, venueDebt);
        vm.startPrank(solver);
        usdc.safeApproveWithRetry(address(iris), venueDebt);
        vm.expectRevert(stdError.arithmeticError);
        iris.refinance(pod, solver, SPARK_LEND, "");
        vm.stopPrank();

        // Once WETH is back in the reserve, the same repayment goes through.
        _repayAaveV3Weth(borrowed);
        vm.prank(borrower);
        iris.repay(pod);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, AAVE_V3, weth, usdc);
    }

    function testAaveV3NoWethLiquidityRepayOnceTheSurplusIsSupplied() public {
        address pod = _openLoan(_quote(weth, usdc, 30 days, AAVE_V3, 1 << AAVE_V3));

        _forward(1 days);
        uint256 borrowed = _borrowAllAaveV3Weth();

        // The repayment takes only the surplus out of the reserve: supplying that much WETH to Aave lets it through.
        (,,,, uint256 surplus) = iris.accrueLegsView(pod);
        deal(weth, borrower, surplus);
        vm.startPrank(borrower);
        weth.safeApprove(aaveV3Pool, surplus);
        IPool(aaveV3Pool).supply(weth, surplus, borrower, 0);
        vm.stopPrank();
        _repay(pod, borrower);
        assertEq(iris.getPosition(pod).debt, 0);

        // The loan is repaid, and the collateral stays in the reserve until WETH returns to it.
        vm.prank(borrower);
        vm.expectRevert(stdError.arithmeticError);
        iris.escape(pod, receiver);

        _repayAaveV3Weth(borrowed);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, AAVE_V3, weth, usdc);
    }

    function testAaveV3NoWethLiquidityBlocksLiquidation() public {
        address pod = _openLoan(_quote(weth, usdc, MIN_DURATION, AAVE_V3, 1 << AAVE_V3));

        _forward(MIN_DURATION + TIME_TO_MAX_LIF + 1);
        uint256 borrowed = _borrowAllAaveV3Weth();

        uint256 repaid = _fundLiquidation(pod);
        vm.prank(liquidator);
        vm.expectRevert(stdError.arithmeticError);
        iris.liquidate(pod, receiver);

        _repayAaveV3Weth(borrowed);
        vm.prank(liquidator);
        (uint256 charged,) = iris.liquidate(pod, receiver);
        assertEq(charged, repaid);
        assertEq(iris.getPosition(pod).debt, 0);
    }

    /* HELPERS */

    /// @dev Take, top up and withdraw collateral, repay ten days in, then escape.
    function _takeRepayEscape(uint256 venueId, address collateralAsset, address debtAsset) internal {
        uint256 topUp = 1e18;
        IVenueAdapter adapter = IVenueAdapter(iris.venueAdapter(venueId));
        if (venueId == SPARK_LEND) _pinSparkLendPrice(collateralAsset);

        uint256 receiverDebtBefore = debtAsset.balanceOf(receiver);
        address pod = _openLoan(_quote(collateralAsset, debtAsset, 30 days, venueId, 1 << venueId));

        (uint256 venueCollateral, uint256 venueDebt) = adapter.positionAssets(pod, collateralAsset, debtAsset, "");
        assertApproxEqAbs(venueCollateral, COLLATERAL, 1);
        assertApproxEqAbs(venueDebt, DEBT, 1);
        assertEq(debtAsset.balanceOf(receiver) - receiverDebtBefore, DEBT);

        uint256 receiverCollateralBefore = collateralAsset.balanceOf(receiver);
        deal(collateralAsset, borrower, topUp);
        vm.startPrank(borrower);
        collateralAsset.safeApprove(address(iris), topUp);
        iris.supplyCollateral(pod, topUp);
        iris.withdrawCollateral(pod, 2 * topUp, receiver);
        vm.stopPrank();
        assertEq(collateralAsset.balanceOf(receiver) - receiverCollateralBefore, 2 * topUp);

        _forward(10 days);
        _repay(pod, borrower);

        // Each of the two supplies and the two withdrawals can round a wei against the pod.
        receiverCollateralBefore = collateralAsset.balanceOf(receiver);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertApproxEqAbs(collateralAsset.balanceOf(receiver) - receiverCollateralBefore, COLLATERAL - topUp, 4);
        _assertClosed(pod, venueId, collateralAsset, debtAsset);
    }

    /// @dev Liquidates a loan past its maturity at the maximum liquidation incentive.
    function _liquidateOverdue(uint256 venueId, address collateralAsset, address debtAsset) internal {
        IVenueAdapter adapter = IVenueAdapter(iris.venueAdapter(venueId));
        if (venueId == SPARK_LEND) _pinSparkLendPrice(collateralAsset);
        address pod = _openLoan(_quote(collateralAsset, debtAsset, MIN_DURATION, venueId, 1 << venueId));

        _forward(MIN_DURATION + TIME_TO_MAX_LIF + 1);

        uint256 repaid = _fundLiquidation(pod);
        uint256 receiverBalanceBefore = collateralAsset.balanceOf(receiver);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(pod, receiver);

        // At the maximum incentive the liquidator receives collateral worth 115% of what it repaid.
        uint256 collateralPrice = adapter.price(collateralAsset, debtAsset, "");
        assertEq(seized, repaid.mulDivDown(WAD + MAX_LIF, WAD).mulDivDown(ORACLE_PRICE_SCALE, collateralPrice));
        assertEq(debtAsset.balanceOf(liquidator), 0);
        assertEq(collateralAsset.balanceOf(receiver) - receiverBalanceBefore, seized);

        (uint256 venueCollateral, uint256 venueDebt) = adapter.positionAssets(pod, collateralAsset, debtAsset, "");
        assertEq(venueDebt, 0);
        assertApproxEqAbs(venueCollateral, COLLATERAL - seized, 2);

        Position memory pos = iris.getPosition(pod);
        assertEq(pos.debt, 0);
        assertEq(pos.bondRequirement, 0);
        assertApproxEqAbs(pos.collateral, COLLATERAL - seized, 2);
    }

    /// @dev An account outside Iris borrows every WETH the Aave V3 reserve can lend, against stablecoins supplied up to
    /// their caps: the reserve is left at 100% utilization.
    function _borrowAllAaveV3Weth() internal returns (uint256 borrowed) {
        IPool pool = IPool(aaveV3Pool);
        address[2] memory stablecoins = [usdc, usdt];

        vm.startPrank(wethBorrower);
        for (uint256 i; i < stablecoins.length; i++) {
            uint256 amount = AaveV3Utils.maxSupplyCapacity(aaveV3Pool, stablecoins[i]);
            deal(stablecoins[i], wethBorrower, amount);
            stablecoins[i].safeApproveWithRetry(aaveV3Pool, amount);
            pool.supply(stablecoins[i], amount, wethBorrower, 0);
        }

        borrowed = pool.getVirtualUnderlyingBalance(weth);
        pool.borrow(weth, borrowed, 2, 0, wethBorrower);
        vm.stopPrank();

        assertEq(pool.getVirtualUnderlyingBalance(weth), 0);
    }

    /// @dev Returns the WETH taken by `_borrowAllAaveV3Weth` to the reserve.
    function _repayAaveV3Weth(uint256 amount) internal {
        vm.startPrank(wethBorrower);
        weth.safeApprove(aaveV3Pool, amount);
        IPool(aaveV3Pool).repay(weth, amount, 2, wethBorrower);
        vm.stopPrank();
    }

    /// @dev Funds `payer` with the exact repay charge, then repays.
    function _repay(address pod, address payer) internal {
        _fundRepay(pod, payer);
        vm.prank(payer);
        iris.repay(pod);
        assertEq(iris.getLoan(pod).debtToken.balanceOf(payer), 0);
    }

    /// @dev Funds and approves the exact repay charge: the accrued legs, the pre-maturity residual _settleLegs adds and
    /// any bad bond, as in RepayForkTest. Iris also gets the pooled balance a live Iris holds, which absorbs the
    /// wei-level gap between its tracked debt and the venue debt.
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

    function _assertClosed(address pod, uint256 venueId, address collateralAsset, address debtAsset) internal view {
        (uint256 venueCollateral, uint256 venueDebt) =
            IVenueAdapter(iris.venueAdapter(venueId)).positionAssets(pod, collateralAsset, debtAsset, "");
        assertEq(venueCollateral, 0);
        assertEq(venueDebt, 0);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.collateral, 0);
        assertEq(pos.debt, 0);
    }

    /// @dev Pins SparkLend's price for `asset` at its current value, so it survives warps past the 25 h age limit of
    /// the sources behind SparkLend's ETH price.
    function _pinSparkLendPrice(address asset) internal {
        uint256 assetPrice = IPriceOracleGetter(sparkLendOracle).getAssetPrice(asset);
        vm.mockCall(sparkLendOracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (asset)), abi.encode(assetPrice));
    }

    function _quote(address collateralAsset, address debtAsset, uint256 duration, uint256 venueId_, uint256 venueBitmap)
        internal
        view
        returns (Quote memory quote)
    {
        quote.borrower = borrower;
        quote.solver = solver;
        quote.receiver = receiver;
        quote.blm = address(blm);
        quote.collateralToken = collateralAsset;
        quote.debtToken = debtAsset;
        quote.collateral = COLLATERAL;
        quote.debt = DEBT;
        quote.fixedRate = 0.05e18;
        quote.duration = duration;
        quote.overdueRate = 0.1e18;
        quote.overduePeriod = 0;
        quote.bondLltv = bondLltv;
        quote.venueBitmap = venueBitmap;
        quote.venueId = venueId_;
        quote.deadline = block.timestamp;
        quote.nonce = 0;
        quote.data = "";
        quote.bond = blm.bondRequirement(quote);
    }
}
