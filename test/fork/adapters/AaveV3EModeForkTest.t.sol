// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../ForkTest.t.sol";

import {IPool} from "@aave/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/contracts/interfaces/IPriceOracleGetter.sol";
import {AaveV3EModeAdapter} from "../../../src/adapters/AaveV3EModeAdapter.sol";

/// @dev Venue 0 runs AaveV3EModeAdapter, which puts each pod in the e-mode category its `data` names.
/// USDe has no LTV outside an e-mode, so it is collateral only through a category. weETH gets a higher LTV against WETH
/// inside one.
contract AaveV3EModeForkTest is ForkTest {
    using MathLib for uint128;
    using MathLib for uint256;
    using SafeTransferLib for address;

    uint256 internal constant AAVE_V3 = uint256(VenueId.AAVE_V3);

    uint8 internal constant USDE_STABLECOIN = 11; // USDe -> USDC, USDT
    uint8 internal constant WEETH_ETH = 26; // weETH -> WETH, wstETH

    /// @dev `UserHasAssetWithZeroLtv()`, the pool's revert when a zero-LTV asset is enabled as collateral. The vendored
    /// Aave sources predate it.
    bytes4 internal constant USER_HAS_ASSET_WITH_ZERO_LTV = 0x21e5c4ae;

    uint256 internal constant USDE_COLLATERAL = 100_000e18;
    uint256 internal constant USDE_DEBT = 89_000e6;

    address immutable liquidator = makeAddr("liquidator");

    IPool internal pool;
    address internal aaveV3Oracle;
    AaveV3EModeAdapter internal eModeAdapter;
    bytes internal usdeData;
    bytes internal weEthData;
    uint256 internal nextNonce;

    address internal usdc;
    address internal usdt;
    address internal weth;
    address internal weEth;
    address internal usde;
    address internal cbBtc;

    function setUp() public override {
        // The pool here runs revision 12, the one live on mainnet. The harness block runs revision 11.
        config.blockNumber = 26655000;
        super.setUp();

        // At this block the default "solver" label address carries EIP-7702 code, which sends its signatures down the
        // ERC-1271 path.
        (solver, solverPk) = makeAddrAndKey("iris-emode-fork-solver");
        require(solver.code.length == 0, "solver has code");

        pool = IPool(aaveV3Pool);
        aaveV3Oracle = pool.ADDRESSES_PROVIDER().getPriceOracle();
        eModeAdapter = new AaveV3EModeAdapter(aaveV3Pool);
        usdeData = abi.encode(aaveV3Pool, USDE_STABLECOIN);
        weEthData = abi.encode(aaveV3Pool, WEETH_ETH);
        vm.label(address(eModeAdapter), "eModeAdapter");
        vm.label(aaveV3Oracle, "aaveV3Oracle");

        usdc = getAddress("USDC");
        usdt = getAddress("USDT");
        weth = getAddress("WETH");
        weEth = getAddress("weETH");
        usde = getAddress("USDe");
        cbBtc = getAddress("cbBTC");

        vm.startPrank(owner);
        iris.setVenueAdapter(AAVE_V3, address(eModeAdapter));
        iris.enableData(keccak256(usdeData));
        iris.enableData(keccak256(weEthData));
        blm.setParams(usdc, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        blm.setParams(usdt, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        blm.setParams(weth, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        vm.stopPrank();
    }

    /* E-MODE ONLY COLLATERAL */

    function testAaveV3AdapterRejectsUsde() public {
        vm.prank(owner);
        iris.setVenueAdapter(AAVE_V3, address(aaveV3Adapter));

        Quote memory quote = _quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, "");
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(USER_HAS_ASSET_WITH_ZERO_LTV);
        iris.take(quote, signature);
    }

    function testNoCategoryRejectsUsde() public {
        Quote memory quote = _quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, "");
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(USER_HAS_ASSET_WITH_ZERO_LTV);
        iris.take(quote, signature);
    }

    function testTakeWithdrawRepayEscapeUsdeUsdc() public {
        _takeWithdrawRepayEscapeUsde(usdc);
    }

    function testTakeWithdrawRepayEscapeUsdeUsdt() public {
        _takeWithdrawRepayEscapeUsde(usdt);
    }

    function testSupplyCollateralUsde() public {
        address pod = _open(_quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, usdeData));

        uint256 topUp = 1_000e18;
        deal(usde, borrower, topUp);
        vm.startPrank(borrower);
        usde.safeApprove(address(iris), topUp);
        iris.supplyCollateral(pod, topUp);
        vm.stopPrank();

        // Each of the two supplies can round a wei against the pod.
        (uint256 venueCollateral,) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        assertApproxEqAbs(venueCollateral, USDE_COLLATERAL + topUp, 2);
        assertEq(iris.getPosition(pod).collateral, USDE_COLLATERAL + topUp);
    }

    /* CATEGORY CHECKS */

    function testRejectsDebtOutsideCategory() public {
        Quote memory quote = _quote(weEth, usdc, 10e18, 8_000e6, 30 days, weEthData);
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(AaveV3Errors.NotBorrowableInEMode.selector);
        iris.take(quote, signature);
    }

    function testRejectsAnotherPoolsCategory() public {
        bytes memory sparkLendData = abi.encode(getAddress("sparkLendPool"), USDE_STABLECOIN);
        vm.prank(owner);
        iris.enableData(keccak256(sparkLendData));

        Quote memory quote = _quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, sparkLendData);
        bytes memory signature = _fund(quote);

        vm.prank(borrower);
        vm.expectRevert(AaveV3EModeAdapter.PoolMismatch.selector);
        iris.take(quote, signature);

        vm.expectRevert(AaveV3EModeAdapter.PoolMismatch.selector);
        eModeAdapter.lltv(usde, usdc, sparkLendData);
    }

    /// @dev A collateral outside the category keeps its own threshold while the pod borrows a category reserve.
    function testCollateralOutsideCategoryKeepsReserveThreshold() public {
        uint256 debt = uint256(1e8).mulDivDown(eModeAdapter.price(cbBtc, weth, weEthData), ORACLE_PRICE_SCALE) / 2;
        address pod = _open(_quote(cbBtc, weth, 1e8, debt, 30 days, weEthData));

        assertEq(pool.getUserEMode(pod), WEETH_ETH);
        assertEq(eModeAdapter.lltv(cbBtc, weth, weEthData), aaveV3Adapter.lltv(cbBtc, weth, ""));
        _assertPoolThreshold(pod, cbBtc, weth, weEthData);

        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, cbBtc, weth, weEthData);
    }

    /* LIQUIDATION */

    function testLiquidateOverdueUsdeEarlyInTheRamp() public {
        address pod = _open(_quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, MIN_DURATION, usdeData));

        // A third of the way up the ramp the incentive is 5%.
        _forward(MIN_DURATION + TIME_TO_MAX_LIF / 3);

        uint256 repaid = _fundLiquidation(pod);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(pod, receiver);

        uint256 collateralPrice = eModeAdapter.price(usde, usdc, usdeData);
        uint256 lif = MAX_LIF.mulDivDown(TIME_TO_MAX_LIF / 3, TIME_TO_MAX_LIF);
        assertEq(seized, repaid.mulDivDown(WAD + lif, WAD).mulDivDown(ORACLE_PRICE_SCALE, collateralPrice));
        assertLt(seized, USDE_COLLATERAL);
        assertEq(usde.balanceOf(receiver), seized);
    }

    /// @dev At 89% LTV the collateral is worth less than 115% of the debt, so the maximum incentive seizes all of it.
    function testLiquidateOverdueUsdeAtMaxLifSeizesAllCollateral() public {
        address pod = _open(_quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, MIN_DURATION, usdeData));

        _forward(MIN_DURATION + TIME_TO_MAX_LIF + 1);

        _fundLiquidation(pod);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(pod, receiver);

        assertEq(seized, USDE_COLLATERAL);
        assertEq(usde.balanceOf(receiver), seized);
        assertEq(iris.getPosition(pod).collateral, 0);
    }

    function testLiquidateBondUsde() public {
        // A near-zero bond and no fixed leg: two days of Aave's floating rate put the bond underwater.
        vm.prank(owner);
        blm.setParams(usdc, 1e12, 0);
        Quote memory quote = _quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, usdeData);
        quote.fixedRate = 0;
        address pod = _open(quote);

        _forward(2 days);

        (, uint256 venueDebtBefore) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        uint256 receiverBalanceBefore = usdc.balanceOf(receiver);
        uint256 seized = iris.liquidateBond(pod, receiver);

        // The floating leg outgrew the bond, so all of it is slashed: `seized` goes to the receiver and the rest repays
        // the pool.
        assertEq(usdc.balanceOf(receiver) - receiverBalanceBefore, seized);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        assertApproxEqAbs(venueDebt, venueDebtBefore - (quote.bond - seized), 2);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.debt, 0);
        assertEq(pos.bondRequirement, 0);

        // The loan is resolved for Iris; the borrower closes the variable-rate venue position with escape.
        deal(usdc, borrower, venueDebt);
        vm.startPrank(borrower);
        usdc.safeApproveWithRetry(address(iris), venueDebt);
        iris.escape(pod, receiver);
        vm.stopPrank();
        _assertClosed(pod, usde, usdc, usdeData);
    }

    function testRebaseAfterAaveLiquidationUsde() public {
        address pod = _open(_quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, usdeData));
        Position memory pos = iris.getPosition(pod);

        // A 5% fall in USDe's price takes the pod below a health factor of 1 at the category's threshold.
        uint256 usdePrice = IPriceOracleGetter(aaveV3Oracle).getAssetPrice(usde);
        vm.mockCall(
            aaveV3Oracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (usde)), abi.encode(usdePrice * 95 / 100)
        );
        (,,,,, uint256 healthFactor) = pool.getUserAccountData(pod);
        assertLt(healthFactor, 1e18);

        (, uint256 debtBefore) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        uint256 debtToCover = debtBefore / 2;
        deal(usdc, liquidator, debtToCover);
        vm.startPrank(liquidator);
        usdc.safeApproveWithRetry(aaveV3Pool, debtToCover);
        pool.liquidationCall(usde, usdc, pod, debtToCover, false);
        vm.stopPrank();

        // The category's liquidation bonus keeps the collateral taken worth more than the debt repaid, so Iris
        // recognizes all of the repayment.
        (uint256 venueCollateral, uint256 venueDebt) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        uint256 liquidated = pos.collateral - venueCollateral;
        uint256 venueRepaid = pos.debt - venueDebt;
        assertGt(liquidated.mulDivDown(eModeAdapter.price(usde, usdc, usdeData), ORACLE_PRICE_SCALE), venueRepaid);

        iris.rebase(pod);

        Position memory newPos = iris.getPosition(pod);
        assertEq(newPos.collateral, venueCollateral);
        assertEq(newPos.debt, venueDebt);
        assertEq(newPos.bondRequirement, pos.bondRequirement);

        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, usde, usdc, usdeData);
    }

    /* CORRELATED PAIR */

    function testTakeRepayEscapeWeEthWeth() public {
        uint256 collateral = 10e18;
        uint256 debt = collateral.mulDivDown(eModeAdapter.price(weEth, weth, weEthData), ORACLE_PRICE_SCALE)
            .mulDivDown(0.92e18, WAD);

        address pod = _open(_quote(weEth, weth, collateral, debt, 30 days, weEthData));

        assertEq(pool.getUserEMode(pod), WEETH_ETH);
        assertGt(eModeAdapter.lltv(weEth, weth, weEthData), 0.92e18);
        assertLt(aaveV3Adapter.lltv(weEth, weth, ""), 0.92e18);
        _assertPoolThreshold(pod, weEth, weth, weEthData);

        _forward(10 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, weEth, weth, weEthData);
    }

    /* REFINANCE */

    function testRefinanceIntoAndOutOfCategory() public {
        uint256 collateral = 10e18;
        uint256 debt =
            collateral.mulDivDown(eModeAdapter.price(weEth, weth, ""), ORACLE_PRICE_SCALE).mulDivDown(0.7e18, WAD);

        address pod = _open(_quote(weEth, weth, collateral, debt, 30 days, ""));
        assertEq(pool.getUserEMode(pod), 0);

        _forward(1 days);
        _refinance(pod, weEthData);
        assertEq(pool.getUserEMode(pod), WEETH_ETH);
        assertEq(iris.getPosition(pod).data, weEthData);
        _assertPoolThreshold(pod, weEth, weth, weEthData);

        _forward(1 days);
        _refinance(pod, "");
        assertEq(pool.getUserEMode(pod), 0);
        _assertPoolThreshold(pod, weEth, weth, "");

        _forward(1 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, weEth, weth, "");
    }

    function testRefinanceOutOfCategoryRevertsForUsde() public {
        address pod = _open(_quote(usde, usdc, USDE_COLLATERAL, USDE_DEBT, 30 days, usdeData));

        _forward(1 days);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, usde, usdc, usdeData);
        deal(usdc, solver, venueDebt);
        vm.startPrank(solver);
        usdc.safeApproveWithRetry(address(iris), venueDebt);
        vm.expectRevert(USER_HAS_ASSET_WITH_ZERO_LTV);
        iris.refinance(pod, solver, AAVE_V3, "");
        vm.stopPrank();
    }

    /* NO CATEGORY */

    function testNoCategoryMatchesAaveV3Adapter() public {
        assertEq(eModeAdapter.lltv(cbBtc, usdc, ""), aaveV3Adapter.lltv(cbBtc, usdc, ""));
        assertEq(eModeAdapter.price(cbBtc, usdc, ""), aaveV3Adapter.price(cbBtc, usdc, ""));

        uint256 debt = uint256(1e8).mulDivDown(eModeAdapter.price(cbBtc, usdc, ""), ORACLE_PRICE_SCALE) / 2;
        address pod = _open(_quote(cbBtc, usdc, 1e8, debt, 30 days, ""));
        assertEq(pool.getUserEMode(pod), 0);
        _assertPoolThreshold(pod, cbBtc, usdc, "");

        _forward(10 days);
        _repay(pod, borrower);
        vm.prank(borrower);
        iris.escape(pod, receiver);
        _assertClosed(pod, cbBtc, usdc, "");
    }

    /* ADAPTER UPGRADE */

    /// @dev Loans opened through AaveV3Adapter keep working once venue 0 points at AaveV3EModeAdapter, and can move
    /// into a category.
    function testUpgradeFromAaveV3AdapterOnLiveLoans() public {
        vm.prank(owner);
        iris.setVenueAdapter(AAVE_V3, address(aaveV3Adapter));

        uint256 cbBtcDebt = uint256(1e8).mulDivDown(aaveV3Adapter.price(cbBtc, usdc, ""), ORACLE_PRICE_SCALE) / 2;
        uint256 weEthUsdcDebt =
            uint256(10e18).mulDivDown(aaveV3Adapter.price(weEth, usdc, ""), ORACLE_PRICE_SCALE).mulDivDown(0.7e18, WAD);
        uint256 weEthWethDebt =
            uint256(10e18).mulDivDown(aaveV3Adapter.price(weEth, weth, ""), ORACLE_PRICE_SCALE).mulDivDown(0.7e18, WAD);
        address repaidPod = _open(_quote(cbBtc, usdc, 1e8, cbBtcDebt, 30 days, ""));
        address liquidatedPod = _open(_quote(weEth, usdc, 10e18, weEthUsdcDebt, MIN_DURATION, ""));
        address refinancedPod = _open(_quote(weEth, weth, 10e18, weEthWethDebt, 30 days, ""));

        vm.prank(owner);
        iris.setVenueAdapter(AAVE_V3, address(eModeAdapter));

        uint256 topUp = 0.1e8;
        deal(cbBtc, borrower, topUp);
        vm.startPrank(borrower);
        cbBtc.safeApprove(address(iris), topUp);
        iris.supplyCollateral(repaidPod, topUp);
        iris.withdrawCollateral(repaidPod, topUp, receiver);
        vm.stopPrank();
        assertEq(cbBtc.balanceOf(receiver), topUp);

        _refinance(refinancedPod, weEthData);
        assertEq(pool.getUserEMode(refinancedPod), WEETH_ETH);
        _assertPoolThreshold(refinancedPod, weEth, weth, weEthData);

        _forward(MIN_DURATION + TIME_TO_MAX_LIF + 1);
        _fundLiquidation(liquidatedPod);
        vm.prank(liquidator);
        (, uint256 seized) = iris.liquidate(liquidatedPod, receiver);
        assertGt(seized, 0);
        assertEq(iris.getPosition(liquidatedPod).debt, 0);

        _forward(10 days);
        _repay(repaidPod, borrower);
        _repay(refinancedPod, borrower);
        vm.startPrank(borrower);
        iris.escape(repaidPod, receiver);
        iris.escape(refinancedPod, receiver);
        vm.stopPrank();
        _assertClosed(repaidPod, cbBtc, usdc, "");
        _assertClosed(refinancedPod, weEth, weth, weEthData);
    }

    /* HELPERS */

    /// @dev Takes a USDe loan at 89% LTV, withdraws up to the category's threshold, repays ten days in, then escapes.
    function _takeWithdrawRepayEscapeUsde(address debtAsset) internal {
        address pod = _open(_quote(usde, debtAsset, USDE_COLLATERAL, USDE_DEBT, 30 days, usdeData));
        assertEq(debtAsset.balanceOf(receiver), USDE_DEBT);

        assertEq(pool.getUserEMode(pod), USDE_STABLECOIN);
        assertGt(eModeAdapter.lltv(usde, debtAsset, usdeData), aaveV3Adapter.lltv(usde, debtAsset, ""));
        _assertPoolThreshold(pod, usde, debtAsset, usdeData);
        (,,,,, uint256 healthFactor) = pool.getUserAccountData(pod);
        assertGt(healthFactor, 1e18);

        // Iris checks a withdrawal against the category's threshold, not the reserve's own.
        vm.startPrank(borrower);
        iris.withdrawCollateral(pod, 2_000e18, receiver);
        vm.expectRevert(IIris.InsufficientCollateral.selector);
        iris.withdrawCollateral(pod, 3_000e18, receiver);
        vm.stopPrank();
        assertEq(usde.balanceOf(receiver), 2_000e18);

        _forward(10 days);
        _repay(pod, borrower);

        vm.prank(borrower);
        iris.escape(pod, receiver);
        assertApproxEqAbs(usde.balanceOf(receiver), USDE_COLLATERAL, 4);
        _assertClosed(pod, usde, debtAsset, usdeData);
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

    /// @dev The solver moves the loan to `newData` on venue 0, paying the venue debt the new position borrows back.
    function _refinance(address pod, bytes memory newData) internal {
        Loan memory loan = iris.getLoan(pod);
        Position memory pos = iris.getPosition(pod);
        (, uint256 venueDebt) = eModeAdapter.positionAssets(pod, loan.collateralToken, loan.debtToken, pos.data);

        deal(loan.debtToken, solver, venueDebt);
        vm.startPrank(solver);
        loan.debtToken.safeApproveWithRetry(address(iris), venueDebt);
        iris.refinance(pod, solver, AAVE_V3, newData);
        vm.stopPrank();
    }

    /// @dev Funds `payer` with the exact repay charge, then repays, as in EthCollateralForkTest.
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
        (,,, uint256 liquidationThreshold,,) = pool.getUserAccountData(pod);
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
        quote.venueBitmap = 1 << AAVE_V3;
        quote.venueId = AAVE_V3;
        quote.deadline = block.timestamp;
        quote.data = data;
        quote.bond = blm.bondRequirement(quote);
    }
}
