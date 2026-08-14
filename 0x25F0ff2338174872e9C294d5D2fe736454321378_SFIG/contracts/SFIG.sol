// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

interface ISFIGRouter {
    function swapExactTokensForTokensSupportingFeeOnTransferTokens(
        uint256 amountIn,
        uint256 amountOutMin,
        address[] calldata path,
        address to,
        uint256 deadline
    ) external;
}

contract SFIG is ERC20, Ownable {
    using SafeERC20 for IERC20;

    uint256 public constant TOTAL_SUPPLY = 10_000_000_000 * 1e18;
    uint256 public constant SELL_TAX_BPS = 200;
    uint256 private constant BPS_DENOMINATOR = 10_000;

    address public taxReceiver;
    address public taxRouter;
    address public usdtToken;

    bool public whitelistEnabled = true;
    bool public whitelistPermanentlyDisabled;
    bool private inTaxSwap;

    mapping(address => bool) public automatedMarketMakerPairs;
    mapping(address => bool) public whitelist;
    mapping(address => bool) public isFeeExempt;
    address[] private taxSwapPath;

    event TaxReceiverUpdated(address indexed oldReceiver, address indexed newReceiver);
    event TaxRouterUpdated(address indexed oldRouter, address indexed newRouter);
    event UsdtTokenUpdated(address indexed oldToken, address indexed newToken);
    event TaxSwapPathUpdated(address[] path);
    event PairUpdated(address indexed pair, bool enabled);
    event WhitelistUpdated(address indexed account, bool allowed);
    event FeeExemptUpdated(address indexed account, bool exempt);
    event WhitelistDisabled();
    event SellTaxCollected(
        address indexed seller,
        address indexed collector,
        uint256 taxAmount,
        uint256 sellAmount
    );
    event SellTaxSwapped(
        address indexed receiver,
        uint256 sfigAmount,
        uint256 usdtAmount
    );

    error ZeroAddress(string field);
    error BuyRestricted(address buyer);
    error WhitelistAlreadyDisabled();
    error InvalidTaxSwapPath();
    error TaxSwapNotConfigured();

    constructor(
        address projectWallet,
        address admin,
        address taxReceiver_,
        address[] memory initialWhitelist
    ) ERC20("SFIG", "SFIG") Ownable(msg.sender) {
        if (projectWallet == address(0)) revert ZeroAddress("projectWallet");
        if (admin == address(0)) revert ZeroAddress("admin");
        if (taxReceiver_ == address(0)) revert ZeroAddress("taxReceiver");

        taxReceiver = taxReceiver_;

        isFeeExempt[projectWallet] = true;
        isFeeExempt[admin] = true;
        isFeeExempt[taxReceiver_] = true;
        isFeeExempt[address(this)] = true;

        whitelist[projectWallet] = true;
        whitelist[admin] = true;
        whitelist[taxReceiver_] = true;

        uint256 len = initialWhitelist.length;
        for (uint256 i = 0; i < len; ) {
            address account = initialWhitelist[i];
            if (account == address(0)) revert ZeroAddress("initialWhitelist");
            whitelist[account] = true;
            emit WhitelistUpdated(account, true);
            unchecked { ++i; }
        }

        _mint(projectWallet, TOTAL_SUPPLY);
    }

    function setTaxReceiver(address newReceiver) external onlyOwner {
        if (newReceiver == address(0)) revert ZeroAddress("taxReceiver");
        address oldReceiver = taxReceiver;
        taxReceiver = newReceiver;
        emit TaxReceiverUpdated(oldReceiver, newReceiver);
    }

    function setTaxRouter(address newRouter) external onlyOwner {
        if (newRouter == address(0)) revert ZeroAddress("taxRouter");
        address oldRouter = taxRouter;
        taxRouter = newRouter;
        emit TaxRouterUpdated(oldRouter, newRouter);
    }

    function setUsdtToken(address newUsdtToken) external onlyOwner {
        if (newUsdtToken == address(0)) revert ZeroAddress("usdtToken");
        address oldToken = usdtToken;
        usdtToken = newUsdtToken;
        emit UsdtTokenUpdated(oldToken, newUsdtToken);
    }

    function setTaxSwapPath(address[] calldata newPath) external onlyOwner {
        if (
            newPath.length < 2 ||
            newPath[0] != address(this) ||
            usdtToken == address(0) ||
            newPath[newPath.length - 1] != usdtToken
        ) {
            revert InvalidTaxSwapPath();
        }
        delete taxSwapPath;
        uint256 len = newPath.length;
        for (uint256 i = 0; i < len; ) {
            if (newPath[i] == address(0)) revert ZeroAddress("taxSwapPath");
            taxSwapPath.push(newPath[i]);
            unchecked { ++i; }
        }
        emit TaxSwapPathUpdated(newPath);
    }

    function getTaxSwapPath() external view returns (address[] memory) { return taxSwapPath; }

    function setPair(address pair, bool enabled) external onlyOwner {
        if (pair == address(0)) revert ZeroAddress("pair");
        automatedMarketMakerPairs[pair] = enabled;
        emit PairUpdated(pair, enabled);
    }

    function setWhitelist(address account, bool allowed) external onlyOwner {
        if (account == address(0)) revert ZeroAddress("account");
        whitelist[account] = allowed;
        emit WhitelistUpdated(account, allowed);
    }

    function setWhitelistBatch(address[] calldata accounts, bool allowed) external onlyOwner {
        uint256 len = accounts.length;
        for (uint256 i = 0; i < len; ) {
            address account = accounts[i];
            if (account == address(0)) revert ZeroAddress("account");
            whitelist[account] = allowed;
            emit WhitelistUpdated(account, allowed);
            unchecked { ++i; }
        }
    }

    function setFeeExempt(address account, bool exempt) external onlyOwner {
        if (account == address(0)) revert ZeroAddress("account");
        isFeeExempt[account] = exempt;
        emit FeeExemptUpdated(account, exempt);
    }

    function disableWhitelist() external onlyOwner {
        if (whitelistPermanentlyDisabled) revert WhitelistAlreadyDisabled();
        whitelistEnabled = false;
        whitelistPermanentlyDisabled = true;
        emit WhitelistDisabled();
    }

    function processCollectedTax() external {
        if (!_isTaxSwapConfigured()) revert TaxSwapNotConfigured();
        _swapCollectedTaxToUsdt();
    }

    function _isTaxSwapConfigured() internal view returns (bool) {
        return
            taxRouter != address(0) &&
            usdtToken != address(0) &&
            taxSwapPath.length >= 2 &&
            taxSwapPath[0] == address(this) &&
            taxSwapPath[taxSwapPath.length - 1] == usdtToken;
    }

    function _swapCollectedTaxToUsdt() private {
        inTaxSwap = true;
        uint256 sfigAmount = balanceOf(address(this));
        if (sfigAmount > 0) {
            IERC20(address(this)).forceApprove(taxRouter, sfigAmount);
            uint256 usdtBefore = IERC20(usdtToken).balanceOf(taxReceiver);
            ISFIGRouter(taxRouter).swapExactTokensForTokensSupportingFeeOnTransferTokens(
                sfigAmount, 0, taxSwapPath, taxReceiver, block.timestamp
            );
            uint256 usdtAfter = IERC20(usdtToken).balanceOf(taxReceiver);
            emit SellTaxSwapped(taxReceiver, sfigAmount, usdtAfter - usdtBefore);
        }
        inTaxSwap = false;
    }

    function _update(address from, address to, uint256 amount) internal override {
        if (from == address(0) || to == address(0) || amount == 0) {
            super._update(from, to, amount);
            return;
        }
        bool isBuy = automatedMarketMakerPairs[from];
        bool isSell = automatedMarketMakerPairs[to];
        if (whitelistEnabled && isBuy && !whitelist[to]) {
            revert BuyRestricted(to);
        }
        if (isSell && !isFeeExempt[from]) {
            uint256 taxAmount = (amount * SELL_TAX_BPS) / BPS_DENOMINATOR;
            if (taxAmount > 0) {
                super._update(from, address(this), taxAmount);
                emit SellTaxCollected(from, address(this), taxAmount, amount);
            }
            super._update(from, to, amount - taxAmount);
            return;
        }
        super._update(from, to, amount);
    }
}
