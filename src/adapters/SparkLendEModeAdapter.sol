// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.35;

import {SafeTransferLib} from "@solady/utils/SafeTransferLib.sol";
import {ERC20} from "@solady/tokens/ERC20.sol";
import {IPool} from "@aave/contracts/interfaces/IPool.sol";
import {IPriceOracleGetter} from "@aave/contracts/interfaces/IPriceOracleGetter.sol";
import {DataTypes} from "@aave/contracts/protocol/libraries/types/DataTypes.sol";
import {ReserveConfiguration} from "@aave/contracts/protocol/libraries/configuration/ReserveConfiguration.sol";

import {WAD, ORACLE_PRICE_SCALE} from "../libraries/ConstantsLib.sol";
import {MathLib} from "../libraries/MathLib.sol";
import {IVenueAdapter} from "../interfaces/IVenueAdapter.sol";

/// @dev `data` is empty for no e-mode, `abi.encode(pool, categoryId)` otherwise. The pool is included because
/// @dev Category ids are per pool, while Iris accepts an enabled data on every venue.
/// @dev Requires the e-mode of Aave v3.0 or v3.1.
contract SparkLendEModeAdapter is IVenueAdapter {
    using SafeTransferLib for address;
    using MathLib for uint256;

    error PoolMismatch();
    error EModePriceSource();

    uint256 internal constant VARIABLE_RATE = 2;
    uint256 internal constant EMODE_CATEGORY_START_BIT_POSITION = 168;

    IPool public immutable POOL;

    constructor(address pool) {
        require(pool != address(0), ZeroAddress());
        POOL = IPool(pool);
    }

    /* DELEGATE FUNCTIONS */

    function supplyCollateral(address token, uint256 amount, bytes calldata) external {
        token.safeApproveWithRetry(address(POOL), amount);
        POOL.supply(token, amount, address(this), 0);
    }

    function withdrawCollateral(address token, uint256 amount, address receiver, bytes calldata) external {
        POOL.withdraw(token, amount, receiver);
    }

    function repay(address token, uint256 amount, bytes calldata) external {
        if (amount == 0) return;
        token.safeApproveWithRetry(address(POOL), amount);
        POOL.repay(token, amount, VARIABLE_RATE, address(this));
    }

    /// @dev Aave sends the borrowed underlying to `msg.sender`.
    /// @dev Refuses a category with a price source. the pool's prices would differ from `price`.
    function enter(
        address collateralToken,
        uint256 collateral,
        address debtToken,
        uint256 debt,
        address receiver,
        bytes calldata data
    ) external {
        uint8 categoryId = _categoryId(data);
        if (categoryId != 0) {
            require(POOL.getEModeCategoryData(categoryId).priceSource == address(0), EModePriceSource());
        }
        POOL.setUserEMode(categoryId);
        collateralToken.safeApproveWithRetry(address(POOL), collateral);
        POOL.supply(collateralToken, collateral, address(this), 0);
        POOL.setUserUseReserveAsCollateral(collateralToken, true);
        POOL.borrow(debtToken, debt, VARIABLE_RATE, 0, address(this));
        debtToken.safeTransfer(receiver, debt);
    }

    function exit(
        address collateralToken,
        uint256 collateral,
        address debtToken,
        uint256 debt,
        address receiver,
        bytes calldata
    ) external {
        if (debt != 0) {
            debtToken.safeApproveWithRetry(address(POOL), debt);
            POOL.repay(debtToken, debt, VARIABLE_RATE, address(this));
        }
        if (collateral != 0) POOL.withdraw(collateralToken, collateral, receiver);
    }

    /* DELEGATE VIEW FUNCTIONS */

    function positionAssets(address pod, address collateralToken, address debtToken, bytes calldata)
        external
        view
        returns (uint256, uint256)
    {
        return (ERC20(_aToken(collateralToken)).balanceOf(pod), ERC20(_variableDebtToken(debtToken)).balanceOf(pod));
    }

    /* VIEW FUNCTIONS */

    function price(address collateralToken, address debtToken, bytes calldata) external view returns (uint256) {
        IPriceOracleGetter oracle = IPriceOracleGetter(POOL.ADDRESSES_PROVIDER().getPriceOracle());
        uint256 collateralPrice = oracle.getAssetPrice(collateralToken);
        uint256 debtPrice = oracle.getAssetPrice(debtToken);
        uint256 collateralUnit = 10 ** ERC20(collateralToken).decimals();
        uint256 debtUnit = 10 ** ERC20(debtToken).decimals();

        return (collateralPrice * debtUnit).mulDivDown(ORACLE_PRICE_SCALE, debtPrice * collateralUnit);
    }

    /// @dev The pool ignores a collateral whose own threshold is zero, even inside a category.
    function lltv(address collateralToken, address, bytes calldata data) external view returns (uint256) {
        uint8 categoryId = _categoryId(data);
        DataTypes.ReserveConfigurationMap memory configuration = POOL.getConfiguration(collateralToken);
        uint256 liquidationThreshold = ReserveConfiguration.getLiquidationThreshold(configuration);

        if (categoryId != 0 && liquidationThreshold != 0 && _eModeCategory(configuration) == categoryId) {
            liquidationThreshold = POOL.getEModeCategoryData(categoryId).liquidationThreshold;
        }

        return liquidationThreshold.mulDivDown(WAD, 1e4);
    }

    function indices(address collateralToken, address debtToken, bytes calldata)
        external
        view
        returns (uint256, uint256)
    {
        return (POOL.getReserveNormalizedIncome(collateralToken), POOL.getReserveNormalizedVariableDebt(debtToken));
    }

    /* INTERNAL FUNCTIONS */

    function _categoryId(bytes calldata data) internal view returns (uint8) {
        if (data.length == 0) return 0;
        (address pool, uint8 categoryId) = abi.decode(data, (address, uint8));
        require(pool == address(POOL), PoolMismatch());
        return categoryId;
    }

    function _eModeCategory(DataTypes.ReserveConfigurationMap memory configuration) internal pure returns (uint256) {
        return (configuration.data >> EMODE_CATEGORY_START_BIT_POSITION) & 0xFF;
    }

    function _aToken(address asset) internal view returns (address) {
        return POOL.getReserveData(asset).aTokenAddress;
    }

    function _variableDebtToken(address asset) internal view returns (address) {
        return POOL.getReserveData(asset).variableDebtTokenAddress;
    }
}
