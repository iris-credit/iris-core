// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.0;

import "../../ForkTest.t.sol";

import {IPool} from "@aave/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/contracts/interfaces/IPriceOracleGetter.sol";
import {AaveV3EModeAdapter} from "../../../src/adapters/AaveV3EModeAdapter.sol";
import {SparkLendEModeAdapter} from "../../../src/adapters/SparkLendEModeAdapter.sol";

/// @dev Refinances a wstETH/WETH loan between venues, into an e-mode category and back. Venue 0 runs AaveV3EModeAdapter
/// and venue 2 SparkLendEModeAdapter. Outside a category wstETH's LTV is 79% on Aave and 83% on SparkLend, so a loan at
/// 90% fits only a category or the Morpho market.
contract EModeRefinanceForkTest is ForkTest {
    using MathLib for uint128;
    using MathLib for uint256;
    using SafeTransferLib for address;

    uint256 internal constant AAVE_V3 = uint256(VenueId.AAVE_V3);
    uint256 internal constant MORPHO_BLUE = uint256(VenueId.MORPHO_BLUE);
    uint256 internal constant SPARK_LEND = 2;

    /// @dev The ETH category has the same id on both pools.
    uint8 internal constant ETH = 1;
    /// @dev wstETH/WETH, 96.5% LLTV.
    Id internal constant WSTETH_WETH = Id.wrap(0xb8fc70e82bc5bb53e773626fcc6a23f7eefa036918d7ef216ecfb1950a94a85e);

    uint256 internal constant COLLATERAL = 10e18;

    IPool internal sparkLendPool;
    bytes internal aaveV3Data;
    bytes internal morphoBlueData;
    bytes internal sparkLendData;

    address internal weth;
    address internal wstEth;

    function setUp() public override {
        config.blockNumber = 26655000;
        super.setUp();

        // At this block the default "solver" label address carries EIP-7702 code, which sends its signatures down the
        // ERC-1271 path.
        (solver, solverPk) = makeAddrAndKey("iris-emode-fork-solver");
        require(solver.code.length == 0, "solver has code");

        weth = getAddress("WETH");
        wstEth = getAddress("wstETH");

        sparkLendPool = IPool(getAddress("sparkLendPool"));
        aaveV3Data = abi.encode(aaveV3Pool, ETH);
        morphoBlueData = abi.encode(MorphoBlueUtils.idToMarketParams(morphoBlue, WSTETH_WETH));
        sparkLendData = abi.encode(address(sparkLendPool), ETH);

        vm.startPrank(owner);
        iris.setVenueAdapter(AAVE_V3, address(new AaveV3EModeAdapter(aaveV3Pool)));
        iris.setVenueAdapter(SPARK_LEND, address(new SparkLendEModeAdapter(address(sparkLendPool))));
        iris.enableData(keccak256(aaveV3Data));
        iris.enableData(keccak256(morphoBlueData));
        iris.enableData(keccak256(sparkLendData));
        blm.setParams(weth, DEFAULT_SLOPE, DEFAULT_INTERCEPT);
        vm.stopPrank();

        // SparkLend's ETH prices revert once 25 h old, and the tests move time past that.
        _pinSparkLendPrice(weth);
        _pinSparkLendPrice(wstEth);
    }

    /* AAVE V3 E-MODE */

    function testAaveV3EModeFromAndToMorphoBlue() public {
        _refinanceIntoAndBack(MORPHO_BLUE, morphoBlueData, AAVE_V3, aaveV3Data, 0.9e18);
    }

    function testAaveV3EModeFromAndToSparkLend() public {
        _refinanceIntoAndBack(SPARK_LEND, "", AAVE_V3, aaveV3Data, 0.7e18);
    }

    function testAaveV3EModeFromAndToSparkLendEMode() public {
        _refinanceIntoAndBack(SPARK_LEND, sparkLendData, AAVE_V3, aaveV3Data, 0.9e18);
    }

    /* SPARKLEND E-MODE */

    function testSparkLendEModeFromAndToMorphoBlue() public {
        _refinanceIntoAndBack(MORPHO_BLUE, morphoBlueData, SPARK_LEND, sparkLendData, 0.9e18);
    }

    function testSparkLendEModeFromAndToAaveV3() public {
        _refinanceIntoAndBack(AAVE_V3, "", SPARK_LEND, sparkLendData, 0.7e18);
    }

    /* HELPERS */

    /// @dev Opens a loan at `ltv` on `venueId`, refinances it into the category and back a day apart, then closes it.
    function _refinanceIntoAndBack(
        uint256 venueId,
        bytes memory data,
        uint256 eModeVenueId,
        bytes memory eModeData,
        uint256 ltv
    ) internal {
        address pod = _openLoan(_quote(venueId, data, ltv));

        _forward(1 days);
        _refinance(pod, eModeVenueId, eModeData);
        _forward(1 days);
        _refinance(pod, venueId, data);

        _forward(1 days);
        _repay(pod);
        vm.prank(borrower);
        iris.escape(pod, receiver);

        // Each of the three supplies can round against the pod.
        assertApproxEqAbs(wstEth.balanceOf(receiver), COLLATERAL, 6);
        _assertVenueClosed(pod, venueId, data);
        Position memory pos = iris.getPosition(pod);
        assertEq(pos.collateral, 0);
        assertEq(pos.debt, 0);
    }

    /// @dev The solver moves the loan, paying the venue debt the new position borrows back.
    function _refinance(address pod, uint256 newVenueId, bytes memory newData) internal {
        Position memory pos = iris.getPosition(pod);
        (uint256 venueCollateral, uint256 venueDebt) =
            IVenueAdapter(iris.venueAdapter(pos.venueId)).positionAssets(pod, wstEth, weth, pos.data);

        deal(weth, solver, venueDebt);
        vm.startPrank(solver);
        weth.safeApproveWithRetry(address(iris), venueDebt);
        iris.refinance(pod, solver, newVenueId, newData);
        vm.stopPrank();

        (uint256 newVenueCollateral, uint256 newVenueDebt) =
            IVenueAdapter(iris.venueAdapter(newVenueId)).positionAssets(pod, wstEth, weth, newData);
        assertApproxEqAbs(newVenueCollateral, venueCollateral, 2);
        assertApproxEqAbs(newVenueDebt, venueDebt, 2);
        assertEq(weth.balanceOf(solver), venueDebt);
        _assertVenueClosed(pod, pos.venueId, pos.data);

        pos = iris.getPosition(pod);
        assertEq(pos.venueId, newVenueId);
        assertEq(pos.data, newData);
        if (newVenueId != MORPHO_BLUE) _assertPoolCategory(pod, newVenueId, newData);
    }

    /// @dev The pool has the pod in the category `data` names, and applies the adapter's lltv to it.
    function _assertPoolCategory(address pod, uint256 venueId, bytes memory data) internal view {
        IPool pool = venueId == AAVE_V3 ? IPool(aaveV3Pool) : sparkLendPool;
        assertEq(pool.getUserEMode(pod), data.length == 0 ? 0 : ETH);

        (,,, uint256 liquidationThreshold,,) = pool.getUserAccountData(pod);
        uint256 lltv = IVenueAdapter(iris.venueAdapter(venueId)).lltv(wstEth, weth, data);
        assertEq(liquidationThreshold.mulDivDown(WAD, 1e4), lltv);
    }

    function _assertVenueClosed(address pod, uint256 venueId, bytes memory data) internal view {
        (uint256 venueCollateral, uint256 venueDebt) =
            IVenueAdapter(iris.venueAdapter(venueId)).positionAssets(pod, wstEth, weth, data);
        assertEq(venueCollateral, 0);
        assertEq(venueDebt, 0);
    }

    /// @dev Funds the borrower with the exact repay charge, then repays, as in EthCollateralForkTest.
    function _repay(address pod) internal {
        Loan memory loan = iris.getLoan(pod);
        deal(weth, address(iris), weth.balanceOf(address(iris)) + MIN_TEST_AMOUNT);

        Position memory pos = iris.getPosition(pod);
        (,, uint256 fixedLeg, uint256 floatingLeg,) = iris.accrueLegsView(pod);
        fixedLeg += pos.debt.mulDivDown((loan.maturity - block.timestamp) * loan.fixedRate * BP, SECONDS_PER_YEAR * WAD);
        uint256 charge = pos.debt + fixedLeg + floatingLeg.zeroFloorSub(fixedLeg).zeroFloorSub(pos.bond);

        deal(weth, borrower, charge);
        vm.startPrank(borrower);
        weth.safeApproveWithRetry(address(iris), charge);
        iris.repay(pod);
        vm.stopPrank();
    }

    /// @dev Pins SparkLend's price for `asset` at its current value.
    function _pinSparkLendPrice(address asset) internal {
        address oracle = sparkLendPool.ADDRESSES_PROVIDER().getPriceOracle();
        uint256 assetPrice = IPriceOracleGetter(oracle).getAssetPrice(asset);
        vm.mockCall(oracle, abi.encodeCall(IPriceOracleGetter.getAssetPrice, (asset)), abi.encode(assetPrice));
    }

    function _quote(uint256 venueId, bytes memory data, uint256 ltv) internal view returns (Quote memory quote) {
        uint256 price = IVenueAdapter(iris.venueAdapter(venueId)).price(wstEth, weth, data);

        quote.borrower = borrower;
        quote.solver = solver;
        quote.receiver = receiver;
        quote.blm = address(blm);
        quote.collateralToken = wstEth;
        quote.debtToken = weth;
        quote.collateral = COLLATERAL;
        quote.debt = COLLATERAL.mulDivDown(price, ORACLE_PRICE_SCALE).mulDivDown(ltv, WAD);
        quote.fixedRate = 0.05e18;
        quote.duration = 30 days;
        quote.overdueRate = 0.1e18;
        quote.overduePeriod = 0;
        quote.bondLltv = bondLltv;
        quote.venueBitmap = (1 << AAVE_V3) | (1 << MORPHO_BLUE) | (1 << SPARK_LEND);
        quote.venueId = venueId;
        quote.deadline = block.timestamp;
        quote.nonce = 0;
        quote.data = data;
        quote.bond = blm.bondRequirement(quote);
    }
}
