// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../ForkTest.t.sol";

import {IPool} from "@aave/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/contracts/interfaces/IPriceOracleGetter.sol";
import {SparkLendEModeAdapter} from "../../../src/adapters/SparkLendEModeAdapter.sol";

/// @dev SparkLend's v3.0 PoolConfigurator: an e-mode category carries a price source.
interface ISparkLendEModeConfigurator {
    function setEModeCategory(
        uint8 categoryId,
        uint16 ltv,
        uint16 liquidationThreshold,
        uint16 liquidationBonus,
        address oracle,
        string calldata label
    ) external;
}

/// @dev Venue 2 runs SparkLendEModeAdapter on the real SparkLend pool, whose one usable category is ETH: WETH and
/// wstETH, 92% LTV and a 93% threshold against each other. SparkLend reverts with Error(string) codes, and its ETH
/// prices revert once 25 h old, so every test that moves time pins the prices it reads.
contract SparkLendEModeForkTest is ForkTest {
    using MathLib for uint128;
    using MathLib for uint256;
    using SafeTransferLib for address;

    uint256 internal constant SPARK_LEND = 2;
    uint8 internal constant ETH = 1;
    uint8 internal constant USD = 2;
    /// @dev Spark's governance executor (the Sky SubProxy), SparkLend's pool admin.
    address internal constant SPARK_LEND_ADMIN = 0x3300f198988e4C9C63F75dF86De36421f06af8c4;

    address immutable liquidator = makeAddr("liquidator");

    IPool internal sparkLendPool;
    address internal sparkLendOracle;
    AaveV3Adapter internal sparkLendAdapter;
    SparkLendEModeAdapter internal eModeAdapter;
    bytes internal ethData;
    uint256 internal nextNonce;

    address internal usdc;
    address internal weth;
    address internal wstEth;
    address internal cbBtc;

    function setUp() public override {
        config.blockNumber = 26655000;
        super.setUp();

        // At this block the default "solver" label address carries EIP-7702 code, which sends its signatures down the
        // ERC-1271 path.
        (solver, solverPk) = makeAddrAndKey("iris-emode-fork-solver");
        require(solver.code.length == 0, "solver has code");

        sparkLendPool = IPool(getAddress("sparkLendPool"));
        sparkLendOracle = sparkLendPool.ADDRESSES_PROVIDER().getPriceOracle();
        sparkLendAdapter = new AaveV3Adapter(address(sparkLendPool));
        eModeAdapter = new SparkLendEModeAdapter(address(sparkLendPool));
        ethData = abi.encode(address(sparkLendPool), ETH);
        vm.label(sparkLendOracle, "sparkLendOracle");
        vm.label(address(sparkLendAdapter), "sparkLendAdapter");
        vm.label(address(eModeAdapter), "eModeAdapter");

        usdc = getAddress("USDC");
        weth = getAddress("WETH");
        wstEth = getAddress("wstETH");
        cbBtc = getAddress("cbBTC");

        vm.startPrank(owner);
        iris.setVenueAdapter(SPARK_LEND, address(eModeAdapter));
        iris.enableData(keccak256(ethData));
        blm.setParams(usdc, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        blm.setParams(weth, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        vm.stopPrank();
    }

    /* CATEGORY */

    function testNoCategoryCapsWstEthAtReserveLtv() public {
        Quote memory quote = _quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, "");
        bytes memory signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert(bytes("36"));
        iris.take(quote, signature);

        vm.prank(owner);
        iris.setVenueAdapter(SPARK_LEND, address(sparkLendAdapter));
        quote = _quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, "");
        signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert(bytes("36"));
        iris.take(quote, signature);
    }

    /// @dev Takes wstETH/WETH at 90% LTV, withdraws up to the category's threshold, repays ten days in, then escapes.
    function testTakeWithdrawRepayEscapeWstEthWeth() public {
        _pinSparkLendPrices();
        uint256 debt = _debt(wstEth, weth, 10e18, 0.9e18);
        address pod = _open(_quote(wstEth, weth, 10e18, debt, 30 days, ethData));
        assertEq(weth.balanceOf(receiver), debt);

        assertEq(sparkLendPool.getUserEMode(pod), ETH);
        assertEq(eModeAdapter.lltv(wstEth, weth, ethData), 0.93e18);
        assertEq(sparkLendAdapter.lltv(wstEth, weth, ""), 0.84e18);
        _assertPoolThreshold(pod, wstEth, weth, ethData);

        // Iris checks a withdrawal against the category's threshold, not the reserve's own.
        vm.startPrank(borrower);
        iris.withdrawCollateral(pod, 0.2e18, receiver);
        vm.expectRevert(IIris.InsufficientCollateral.selector);
        iris.withdrawCollateral(pod, 0.15e18, receiver);
        vm.stopPrank();
        assertEq(wstEth.balanceOf(receiver), 0.2e18);

        _forward(10 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertApproxEqAbs(wstEth.balanceOf(receiver), 10e18, 4);
        _assertClosed(pod, wstEth, weth, ethData);
    }

    function testSupplyCollateralWstEth() public {
        address pod = _open(_quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, ethData));

        uint256 topUp = 1e18;
        deal(wstEth, borrower, topUp);
        vm.startPrank(borrower);
        wstEth.safeApprove(address(iris), topUp);
        iris.supplyCollateral(pod, topUp);
        vm.stopPrank();

        // Each of the two supplies can round a wei against the pod.
        (uint256 venueCollateral,) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        assertApproxEqAbs(venueCollateral, 10e18 + topUp, 2);
        assertEq(iris.getPosition(pod).collateral, 10e18 + topUp);
    }

    function testRejectsDebtOutsideCategory() public {
        Quote memory quote = _quote(wstEth, usdc, 10e18, _debt(wstEth, usdc, 10e18, 0.5e18), 30 days, ethData);
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(bytes("58"));
        iris.take(quote, signature);
    }

    function testRejectsAnotherPoolsCategory() public {
        bytes memory aaveV3Data = abi.encode(aaveV3Pool, ETH);
        vm.prank(owner);
        iris.enableData(keccak256(aaveV3Data));

        Quote memory quote = _quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, aaveV3Data);
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(SparkLendEModeAdapter.PoolMismatch.selector);
        iris.take(quote, signature);

        vm.expectRevert(SparkLendEModeAdapter.PoolMismatch.selector);
        eModeAdapter.lltv(wstEth, weth, aaveV3Data);
    }

    /// @dev A collateral outside the category keeps its own threshold while the pod borrows a category reserve.
    function testCollateralOutsideCategoryKeepsReserveThreshold() public {
        address pod = _open(_quote(cbBtc, weth, 1e8, _debt(cbBtc, weth, 1e8, 0.5e18), 30 days, ethData));

        assertEq(sparkLendPool.getUserEMode(pod), ETH);
        assertEq(eModeAdapter.lltv(cbBtc, weth, ethData), sparkLendAdapter.lltv(cbBtc, weth, ""));
        _assertPoolThreshold(pod, cbBtc, weth, ethData);

        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, cbBtc, weth, ethData);
    }

    /// @dev USDC is in the USD category with no threshold of its own, so its lltv stays zero inside the category.
    function testZeroThresholdCollateralKeepsZeroLltvInsideCategory() public view {
        address usdt = getAddress("USDT");
        bytes memory usdData = abi.encode(address(sparkLendPool), USD);

        assertGt(sparkLendPool.getEModeCategoryData(USD).liquidationThreshold, 0);
        assertEq(eModeAdapter.lltv(usdc, usdt, ""), 0);
        assertEq(eModeAdapter.lltv(usdc, usdt, usdData), 0);
    }

    /* PRICE SOURCE */

    /// @dev Once the ETH category has a price source, the pool values a pod's wstETH at WETH's price. `price` keeps
    /// each asset's own oracle price, and no new loan enters the category.
    function testPriceSourceBlocksTakeAndLeavesPrice() public {
        uint256 debt = _debt(wstEth, weth, 10e18, 0.9e18);
        address pod = _open(_quote(wstEth, weth, 10e18, debt, 30 days, ethData));
        uint256 priceBefore = eModeAdapter.price(wstEth, weth, ethData);

        address configurator = sparkLendPool.ADDRESSES_PROVIDER().getPoolConfigurator();
        vm.prank(SPARK_LEND_ADMIN);
        ISparkLendEModeConfigurator(configurator).setEModeCategory(ETH, 9200, 9300, 10100, weth, "ETH");

        assertEq(eModeAdapter.price(wstEth, weth, ethData), priceBefore);
        (uint256 totalCollateralBase, uint256 totalDebtBase,,,,) = sparkLendPool.getUserAccountData(pod);
        assertApproxEqRel(totalCollateralBase.mulDivDown(debt, 10e18), totalDebtBase, 1e12);

        Quote memory quote = _quote(wstEth, weth, 10e18, debt, 30 days, ethData);
        bytes memory signature = _fund(quote);
        vm.prank(borrower);
        vm.expectRevert(SparkLendEModeAdapter.EModePriceSource.selector);
        iris.take(quote, signature);
    }

    /* LIQUIDATION */

    function testLiquidateOverdueWstEthEarlyInTheRamp() public {
        _pinSparkLendPrices();
        address pod = _open(_quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), MIN_DURATION, ethData));

        // A third of the way up the ramp the incentive is 5%.
        _forward(MIN_DURATION + TIME_TO_MAX_LIF / 3);

        uint256 repaid = _fundLiquidation(pod);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(pod, receiver);

        uint256 lif = MAX_LIF.mulDivDown(TIME_TO_MAX_LIF / 3, TIME_TO_MAX_LIF);
        uint256 collateralPrice = eModeAdapter.price(wstEth, weth, ethData);
        assertEq(seized, repaid.mulDivDown(WAD + lif, WAD).mulDivDown(ORACLE_PRICE_SCALE, collateralPrice));
        assertLt(seized, 10e18);
        assertEq(wstEth.balanceOf(receiver), seized);
        (uint256 venueCollateral, uint256 venueDebt) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        assertEq(venueDebt, 0);
        assertApproxEqAbs(venueCollateral, 10e18 - seized, 2);
    }

    function testLiquidateBondWstEth() public {
        _pinSparkLendPrices();
        // A near-zero bond and no fixed leg: two days of SparkLend's floating rate put the bond underwater.
        vm.prank(owner);
        blm.setParams(weth, 1e12, 0);
        Quote memory quote = _quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, ethData);
        quote.fixedRate = 0;
        address pod = _open(quote);

        _forward(2 days);

        (, uint256 venueDebtBefore) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        uint256 receiverBalanceBefore = weth.balanceOf(receiver);
        uint256 seized = iris.liquidateBond(pod, receiver);

        // The floating leg outgrew the bond, so all of it is slashed: `seized` goes to the receiver and the rest repays
        // the pool.
        assertEq(weth.balanceOf(receiver) - receiverBalanceBefore, seized);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        assertApproxEqAbs(venueDebt, venueDebtBefore - (quote.bond - seized), 2);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.debt, 0);
        assertEq(pos.bondRequirement, 0);

        // The loan is resolved for Iris; the borrower closes the variable-rate venue position with escape.
        deal(weth, borrower, venueDebt);
        vm.startPrank(borrower);
        weth.safeApproveWithRetry(address(iris), venueDebt);
        iris.escape(pod, receiver);
        vm.stopPrank();
        _assertClosed(pod, wstEth, weth, ethData);
    }

    function testRebaseAfterSparkLendLiquidationWstEth() public {
        uint256 debt = _debt(wstEth, weth, 10e18, 0.9e18);
        address pod = _open(_quote(wstEth, weth, 10e18, debt, 30 days, ethData));
        Position memory pos = iris.getPosition(pod);

        // A 4% fall in wstETH's price against WETH takes the pod below a health factor of 1 at the category's
        // threshold, where SparkLend closes up to half the debt.
        _setSparkLendPrice(wstEth, IPriceOracleGetter(sparkLendOracle).getAssetPrice(wstEth) * 96 / 100);
        (,,,,, uint256 healthFactor) = sparkLendPool.getUserAccountData(pod);
        assertLt(healthFactor, 1e18);

        deal(weth, liquidator, debt);
        vm.startPrank(liquidator);
        weth.safeApproveWithRetry(address(sparkLendPool), debt);
        sparkLendPool.liquidationCall(wstEth, weth, pod, type(uint256).max, false);
        vm.stopPrank();

        // The category's liquidation bonus keeps the collateral taken worth more than the debt repaid, so Iris
        // recognizes all of the repayment.
        (uint256 venueCollateral, uint256 venueDebt) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        uint256 liquidated = pos.collateral - venueCollateral;
        uint256 venueRepaid = pos.debt - venueDebt;
        assertGt(venueRepaid, 0);
        assertGt(liquidated.mulDivDown(eModeAdapter.price(wstEth, weth, ethData), ORACLE_PRICE_SCALE), venueRepaid);

        iris.rebase(pod);

        Position memory newPos = iris.getPosition(pod);
        assertEq(newPos.collateral, venueCollateral);
        assertEq(newPos.debt, venueDebt);
        assertEq(newPos.bondRequirement, pos.bondRequirement);

        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, wstEth, weth, ethData);
    }

    /* REFINANCE */

    function testRefinanceIntoAndOutOfCategory() public {
        _pinSparkLendPrices();
        address pod = _open(_quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.7e18), 30 days, ""));
        assertEq(sparkLendPool.getUserEMode(pod), 0);

        _forward(1 days);
        _refinance(pod, ethData);
        assertEq(sparkLendPool.getUserEMode(pod), ETH);
        assertEq(iris.getPosition(pod).data, ethData);
        _assertPoolThreshold(pod, wstEth, weth, ethData);

        _forward(1 days);
        _refinance(pod, "");
        assertEq(sparkLendPool.getUserEMode(pod), 0);
        _assertPoolThreshold(pod, wstEth, weth, "");

        _forward(1 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, wstEth, weth, "");
    }

    function testRefinanceOutOfCategoryRevertsAboveReserveLtv() public {
        _pinSparkLendPrices();
        address pod = _open(_quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.9e18), 30 days, ethData));

        _forward(1 days);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, wstEth, weth, ethData);
        deal(weth, solver, venueDebt);
        vm.startPrank(solver);
        weth.safeApproveWithRetry(address(iris), venueDebt);
        vm.expectRevert(bytes("36"));
        iris.refinance(pod, solver, SPARK_LEND, "");
        vm.stopPrank();
    }

    /* NO CATEGORY */

    function testNoCategoryMatchesSparkLendAdapter() public {
        assertEq(eModeAdapter.lltv(cbBtc, usdc, ""), sparkLendAdapter.lltv(cbBtc, usdc, ""));
        assertEq(eModeAdapter.price(cbBtc, usdc, ""), sparkLendAdapter.price(cbBtc, usdc, ""));
        assertEq(eModeAdapter.lltv(wstEth, weth, ""), sparkLendAdapter.lltv(wstEth, weth, ""));
        assertEq(eModeAdapter.price(wstEth, weth, ethData), sparkLendAdapter.price(wstEth, weth, ""));

        address pod = _open(_quote(cbBtc, usdc, 1e8, _debt(cbBtc, usdc, 1e8, 0.5e18), 30 days, ""));
        assertEq(sparkLendPool.getUserEMode(pod), 0);
        _assertPoolThreshold(pod, cbBtc, usdc, "");

        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, cbBtc, usdc, "");
    }

    /* ADAPTER UPGRADE */

    /// @dev Loans opened through AaveV3Adapter keep working once venue 2 points at SparkLendEModeAdapter, and can move
    /// into the category.
    function testUpgradeFromSparkLendAdapterOnLiveLoans() public {
        _pinSparkLendPrices();
        vm.prank(owner);
        iris.setVenueAdapter(SPARK_LEND, address(sparkLendAdapter));

        address cbBtcPod = _open(_quote(cbBtc, usdc, 1e8, _debt(cbBtc, usdc, 1e8, 0.5e18), 30 days, ""));
        address wstEthPod = _open(_quote(wstEth, weth, 10e18, _debt(wstEth, weth, 10e18, 0.7e18), 30 days, ""));

        vm.prank(owner);
        iris.setVenueAdapter(SPARK_LEND, address(eModeAdapter));

        uint256 topUp = 0.1e8;
        deal(cbBtc, borrower, topUp);
        vm.startPrank(borrower);
        cbBtc.safeApprove(address(iris), topUp);
        iris.supplyCollateral(cbBtcPod, topUp);
        iris.withdrawCollateral(cbBtcPod, topUp, receiver);
        vm.stopPrank();
        assertEq(cbBtc.balanceOf(receiver), topUp);

        _refinance(wstEthPod, ethData);
        assertEq(sparkLendPool.getUserEMode(wstEthPod), ETH);
        _assertPoolThreshold(wstEthPod, wstEth, weth, ethData);

        _forward(10 days);
        _repay(cbBtcPod, borrower);
        _repay(wstEthPod, borrower);
        vm.startPrank(borrower);
        iris.escape(cbBtcPod, receiver);
        iris.escape(wstEthPod, receiver);
        vm.stopPrank();
        _assertClosed(cbBtcPod, cbBtc, usdc, "");
        _assertClosed(wstEthPod, wstEth, weth, ethData);
    }

    /* HELPERS */

    /// @dev The debt that puts `collateral` at `ltv` against SparkLend's prices.
    function _debt(address collateralAsset, address debtAsset, uint256 collateral, uint256 ltv)
        internal
        view
        returns (uint256)
    {
        return collateral.mulDivDown(sparkLendAdapter.price(collateralAsset, debtAsset, ""), ORACLE_PRICE_SCALE)
            .mulDivDown(ltv, WAD);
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
        quote.debtToken.safeApprove(address(iris), quote.bond);
        vm.prank(quote.borrower);
        quote.collateralToken.safeApprove(address(iris), quote.collateral);
    }

    /// @dev The solver moves the loan to `newData` on venue 2, paying the venue debt the new position borrows back.
    function _refinance(address pod, bytes memory newData) internal {
        Loan memory loan = iris.getLoan(pod);
        Position memory pos = iris.getPosition(pod);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, loan.collateralToken, loan.debtToken, pos.data);

        deal(loan.debtToken, solver, venueDebt);
        vm.startPrank(solver);
        loan.debtToken.safeApproveWithRetry(address(iris), venueDebt);
        iris.refinance(pod, solver, SPARK_LEND, newData);
        vm.stopPrank();
    }

    /// @dev Funds `payer` with the exact repay charge, then repays, as in SparkLendForkTest. Iris also gets the pooled
    /// balance a live Iris holds, which absorbs the wei-level gap between its tracked debt and SparkLend's half-up
    /// venue debt.
    function _repay(address pod, address payer) internal {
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
        vm.startPrank(payer);
        loan.debtToken.safeApproveWithRetry(address(iris), charge);
        iris.repay(pod);
        vm.stopPrank();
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

    /// @dev The adapter's lltv is the liquidation threshold the pool applies to the pod.
    function _assertPoolThreshold(address pod, address collateralAsset, address debtAsset, bytes memory data)
        internal
        view
    {
        (,,, uint256 liquidationThreshold,,) = sparkLendPool.getUserAccountData(pod);
        assertEq(liquidationThreshold.mulDivDown(WAD, 1e4), eModeAdapter.lltv(collateralAsset, debtAsset, data));
    }

    function _assertClosed(address pod, address collateralAsset, address debtAsset, bytes memory data) internal view {
        (uint256 venueCollateral, uint256 venueDebt) =
            eModeAdapter.positionAssets(pod, collateralAsset, debtAsset, data);
        assertEq(venueCollateral, 0);
        assertEq(venueDebt, 0);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.collateral, 0);
        assertEq(pos.debt, 0);
    }

    /// @dev Pins SparkLend's prices for the test's assets at their current values, so they survive warps past the
    /// 25 h age limit.
    function _pinSparkLendPrices() internal {
        address[4] memory assets = [usdc, weth, wstEth, cbBtc];
        for (uint256 i; i < assets.length; ++i) {
            _setSparkLendPrice(assets[i], IPriceOracleGetter(sparkLendOracle).getAssetPrice(assets[i]));
        }
    }

    function _setSparkLendPrice(address asset, uint256 assetPrice) internal {
        vm.mockCall(sparkLendOracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (asset)), abi.encode(assetPrice));
    }

    function _quote(
        address collateralAsset,
        address debtAsset,
        uint256 collateral,
        uint256 debt,
        uint256 duration,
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
        quote.venueBitmap = 1 << SPARK_LEND;
        quote.venueId = SPARK_LEND;
        quote.deadline = block.timestamp;
        quote.data = data;
        quote.bond = blm.bondRequirement(quote);
    }
}
