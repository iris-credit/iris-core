// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.35;

import {SafeTransferLib} from "@solady/utils/SafeTransferLib.sol";

import {WAD, ORACLE_PRICE_SCALE} from "../libraries/ConstantsLib.sol";
import {MathLib} from "../libraries/MathLib.sol";
import {IVenueAdapter} from "../interfaces/IVenueAdapter.sol";

interface IComet {
    struct AssetInfo {
        uint8 offset;
        address asset;
        address priceFeed;
        uint64 scale;
        uint64 borrowCollateralFactor;
        uint64 liquidateCollateralFactor;
        uint64 liquidationFactor;
        uint128 supplyCap;
    }

    struct TotalsBasic {
        uint64 baseSupplyIndex;
        uint64 baseBorrowIndex;
        uint64 trackingSupplyIndex;
        uint64 trackingBorrowIndex;
        uint104 totalSupplyBase;
        uint104 totalBorrowBase;
        uint40 lastAccrualTime;
        uint8 pauseFlags;
    }

    function supply(address asset, uint256 amount) external;
    function withdrawTo(address to, address asset, uint256 amount) external;
    function balanceOf(address account) external view returns (uint256);
    function borrowBalanceOf(address account) external view returns (uint256);
    function collateralBalanceOf(address account, address asset) external view returns (uint128);
    function baseToken() external view returns (address);
    function baseTokenPriceFeed() external view returns (address);
    function baseScale() external view returns (uint256);
    function getAssetInfoByAddress(address asset) external view returns (AssetInfo memory);
    function getPrice(address priceFeed) external view returns (uint256);
    function getUtilization() external view returns (uint256);
    function getBorrowRate(uint256 utilization) external view returns (uint64);
    function totalsBasic() external view returns (TotalsBasic memory);
}

/// @dev `data` is `abi.encode(comet)`, the market whose base token is the debt token.
/// @dev Enabling a market opens every collateral it ever lists. Enable only markets under Compound's timelock.
/// @dev Comet's `supply` repays debt when the token is the base token, and adds collateral when it is any other.
contract CompoundV3Adapter is IVenueAdapter {
    using SafeTransferLib for address;
    using MathLib for uint256;

    error LeftoverNotCollected();

    /* DELEGATE FUNCTIONS */

    function supplyCollateral(address token, uint256 amount, bytes calldata data) external {
        IComet comet = abi.decode(data, (IComet));
        require(comet.baseToken() != token, CollateralTokenMismatch());
        token.safeApproveWithRetry(address(comet), amount);
        comet.supply(token, amount);
    }

    function withdrawCollateral(address token, uint256 amount, address receiver, bytes calldata data) external {
        IComet comet = abi.decode(data, (IComet));
        require(comet.baseToken() != token, CollateralTokenMismatch());
        comet.withdrawTo(receiver, token, amount);
    }

    function repay(address token, uint256 amount, bytes calldata data) external {
        if (amount == 0) return;

        IComet comet = abi.decode(data, (IComet));
        require(comet.baseToken() == token, DebtTokenMismatch());
        token.safeApproveWithRetry(address(comet), amount);
        comet.supply(token, amount);
    }

    function enter(
        address collateralToken,
        uint256 collateral,
        address debtToken,
        uint256 debt,
        address receiver,
        bytes calldata data
    ) external {
        IComet comet = abi.decode(data, (IComet));
        address baseToken = comet.baseToken();

        require(baseToken != collateralToken, CollateralTokenMismatch());
        require(baseToken == debtToken, DebtTokenMismatch());

        collateralToken.safeApproveWithRetry(address(comet), collateral);
        comet.supply(collateralToken, collateral);
        // Comet pays out base the pod already holds before it lends, and anyone can supply some beforehand.
        if (comet.balanceOf(address(this)) != 0) comet.withdrawTo(receiver, debtToken, type(uint256).max);
        comet.withdrawTo(receiver, debtToken, debt);
    }

    /// @dev A Comet liquidation takes all of the collateral, the solver's surplus included, and leaves what exceeds
    /// the debt as base supplied by the pod. The borrower collects it on `escape`. A refinance would strand it.
    function exit(
        address collateralToken,
        uint256 collateral,
        address debtToken,
        uint256 debt,
        address receiver,
        bytes calldata data
    ) external {
        IComet comet = abi.decode(data, (IComet));
        address baseToken = comet.baseToken();

        require(baseToken != collateralToken, CollateralTokenMismatch());
        require(baseToken == debtToken, DebtTokenMismatch());

        if (debt != 0) {
            debtToken.safeApproveWithRetry(address(comet), debt);
            comet.supply(debtToken, debt);
        }
        if (collateral != 0) comet.withdrawTo(receiver, collateralToken, collateral);

        if (receiver == msg.sender || comet.balanceOf(address(this)) == 0) return;
        require(receiver != address(this), LeftoverNotCollected());
        comet.withdrawTo(receiver, debtToken, type(uint256).max);
    }

    /* DELEGATE VIEW FUNCTIONS */

    function positionAssets(address pod, address collateralToken, address, bytes calldata data)
        external
        view
        returns (uint256, uint256)
    {
        IComet comet = abi.decode(data, (IComet));
        return (comet.collateralBalanceOf(pod, collateralToken), comet.borrowBalanceOf(pod));
    }

    /* VIEW FUNCTIONS */

    function price(address collateralToken, address, bytes calldata data) external view returns (uint256) {
        IComet comet = abi.decode(data, (IComet));
        IComet.AssetInfo memory asset = comet.getAssetInfoByAddress(collateralToken);
        uint256 collateralPrice = comet.getPrice(asset.priceFeed);
        uint256 debtPrice = comet.getPrice(comet.baseTokenPriceFeed());

        return (collateralPrice * comet.baseScale()).mulDivDown(ORACLE_PRICE_SCALE, debtPrice * asset.scale);
    }

    /// @dev Comet checks withdrawals against the lower `borrowCollateralFactor`, which is zero once delisted.
    function lltv(address collateralToken, address, bytes calldata data) external view returns (uint256) {
        IComet comet = abi.decode(data, (IComet));
        return comet.getAssetInfoByAddress(collateralToken).liquidateCollateralFactor;
    }

    /// @dev Pinned collateral index to 1e27.
    /// @dev Comet's collateral is idle, so the collateral index never grows.
    /// @dev Comet stores its borrow index as of the last accrual, so it is projected to now at the current rate.
    /// A cut to the rate curve can lower it below an earlier reading, and Iris then reverts until it catches up.
    function indices(address, address, bytes calldata data) external view returns (uint256, uint256) {
        IComet comet = abi.decode(data, (IComet));
        IComet.TotalsBasic memory totals = comet.totalsBasic();
        uint256 borrowRate = comet.getBorrowRate(comet.getUtilization());
        uint256 elapsed = block.timestamp - totals.lastAccrualTime;
        uint256 debtIndex = totals.baseBorrowIndex;

        return (1e27, debtIndex + debtIndex.mulDivDown(borrowRate * elapsed, WAD));
    }
}
