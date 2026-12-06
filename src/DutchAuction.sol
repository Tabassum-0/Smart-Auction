// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title DutchAuctionHouse
/// @author Tabassum
/// @notice Hosts many independent linear-decay Dutch auctions that sell ERC-20 tokens for
///         either native ETH or another ERC-20 ("payment token").
/// @dev Design notes:
///  - The seller escrows the full sale amount up front, so a buyer can never be rugged.
///  - The price falls linearly from `startPrice` to `endPrice` between `startTime` and `endTime`.
///  - Prices are quoted in payment-token base units per ONE WHOLE sale token
///    (i.e. per `10 ** saleToken.decimals()` base units).
///  - Buyers may purchase any fraction (above `minPurchase`) until the lot is sold out.
///  - Rounding always favours the seller (cost is rounded up) so the contract can never be drained
///    by dust-sized purchases.
///  - Proceeds and fees use a pull pattern, so a reverting seller/recipient cannot block buyers.
///  - The protocol fee is snapshotted per auction at creation, so the owner cannot change terms
///    on a live auction.
///  - Fee-on-transfer / rebasing sale tokens are rejected at creation.
contract DutchAuctionHouse is Ownable2Step, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /*//////////////////////////////////////////////////////////////
                                 TYPES
    //////////////////////////////////////////////////////////////*/

    /// @dev Packed into 4 storage slots + a proceeds slot.
    struct Auction {
        // slot 0
        address seller;
        uint40 startTime;
        uint40 endTime;
        uint16 feeBps; // protocol fee snapshot
        bool closed; // true once the seller reclaimed unsold tokens
        // slot 1
        IERC20 saleToken;
        // slot 2
        address paymentToken; // address(0) == native ETH
        // slot 3
        uint128 remaining; // sale-token base units still for sale
        uint128 startPrice; // payment base units per whole sale token
        // slot 4
        uint128 endPrice;
        uint128 minPurchase; // minimum sale-token base units per buy (unless buying the remainder)
        // slot 5
        uint256 tokenUnit; // 10 ** saleToken.decimals()
        // slot 6
        uint256 sellerProceeds; // net proceeds not yet withdrawn
    }

    struct CreateParams {
        IERC20 saleToken;
        address paymentToken; // address(0) for ETH
        uint128 amount; // sale-token base units to sell
        uint128 startPrice; // payment base units per whole sale token
        uint128 endPrice; // reserve (floor) price, must be <= startPrice
        uint128 minPurchase; // 0 = no minimum
        uint40 startTime; // 0 = start now
        uint40 duration; // seconds
    }

    enum Status {
        Pending, // before startTime
        Active, // buyable
        SoldOut, // remaining == 0
        Ended, // past endTime with tokens left (awaiting close)
        Closed // seller reclaimed unsold tokens / cancelled
    }

    /*//////////////////////////////////////////////////////////////
                               CONSTANTS
    //////////////////////////////////////////////////////////////*/

    uint16 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 500; // 5%
    uint40 public constant MIN_DURATION = 1 minutes;
    uint40 public constant MAX_DURATION = 365 days;

    /*//////////////////////////////////////////////////////////////
                                STORAGE
    //////////////////////////////////////////////////////////////*/

    uint256 public nextAuctionId;
    uint16 public feeBps;
    address public feeRecipient;

    mapping(uint256 id => Auction) internal _auctions;
    /// @notice Accrued protocol fees per payment token (address(0) == ETH).
    mapping(address paymentToken => uint256) public accruedFees;

    /*//////////////////////////////////////////////////////////////
                                 EVENTS
    //////////////////////////////////////////////////////////////*/

    event AuctionCreated(
        uint256 indexed id,
        address indexed seller,
        address indexed saleToken,
        address paymentToken,
        uint256 amount,
        uint256 startPrice,
        uint256 endPrice,
        uint256 minPurchase,
        uint40 startTime,
        uint40 endTime,
        uint16 feeBps
    );
    event Purchase(
        uint256 indexed id,
        address indexed buyer,
        address indexed recipient,
        uint256 tokenAmount,
        uint256 pricePerToken,
        uint256 cost
    );
    event AuctionClosed(uint256 indexed id, address indexed caller, uint256 unsoldReturned);
    event ProceedsWithdrawn(uint256 indexed id, address indexed seller, uint256 amount);
    event FeesWithdrawn(address indexed paymentToken, address indexed to, uint256 amount);
    event FeeUpdated(uint16 feeBps);
    event FeeRecipientUpdated(address feeRecipient);

    /*//////////////////////////////////////////////////////////////
                                 ERRORS
    //////////////////////////////////////////////////////////////*/

    error ZeroAddress();
    error ZeroAmount();
    error InvalidPrices();
    error InvalidDuration();
    error InvalidStartTime();
    error InvalidMinPurchase();
    error SameToken();
    error UnsupportedToken();
    error AuctionNotFound();
    error NotStarted();
    error AuctionOver();
    error AlreadyClosed();
    error NotSeller();
    error NotYetEnded();
    error AmountTooSmall();
    error ExceedsRemaining();
    error PriceAboveMax(uint256 currentPrice, uint256 maxPrice);
    error InsufficientPayment(uint256 required, uint256 provided);
    error UnexpectedETH();
    error NothingToWithdraw();
    error FeeTooHigh();
    error TransferFailed();

    /*//////////////////////////////////////////////////////////////
                               CONSTRUCTOR
    //////////////////////////////////////////////////////////////*/

    constructor(address owner_, address feeRecipient_, uint16 feeBps_) Ownable(owner_) {
        if (feeRecipient_ == address(0)) revert ZeroAddress();
        if (feeBps_ > MAX_FEE_BPS) revert FeeTooHigh();
        feeRecipient = feeRecipient_;
        feeBps = feeBps_;
        emit FeeRecipientUpdated(feeRecipient_);
        emit FeeUpdated(feeBps_);
    }

    /*//////////////////////////////////////////////////////////////
                            SELLER ACTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Create an auction and escrow `p.amount` of the sale token from the caller.
    /// @dev Caller must have approved this contract for `p.amount` of `p.saleToken`.
    function createAuction(CreateParams calldata p)
        external
        nonReentrant
        whenNotPaused
        returns (uint256 id)
    {
        if (address(p.saleToken) == address(0)) revert ZeroAddress();
        if (p.amount == 0) revert ZeroAmount();
        if (p.startPrice == 0 || p.endPrice > p.startPrice) revert InvalidPrices();
        if (p.duration < MIN_DURATION || p.duration > MAX_DURATION) revert InvalidDuration();
        if (p.minPurchase > p.amount) revert InvalidMinPurchase();
        if (p.paymentToken == address(p.saleToken)) revert SameToken();

        uint40 start = p.startTime == 0 ? uint40(block.timestamp) : p.startTime;
        if (start < block.timestamp) revert InvalidStartTime();
        // Guards against uint40 overflow of the end time.
        if (uint256(start) + p.duration > type(uint40).max) revert InvalidStartTime();
        uint40 end = start + p.duration;

        uint8 decimals = IERC20Metadata(address(p.saleToken)).decimals();
        if (decimals > 36) revert UnsupportedToken();

        id = nextAuctionId++;
        Auction storage a = _auctions[id];
        a.seller = msg.sender;
        a.startTime = start;
        a.endTime = end;
        a.feeBps = feeBps;
        a.saleToken = p.saleToken;
        a.paymentToken = p.paymentToken;
        a.remaining = p.amount;
        a.startPrice = p.startPrice;
        a.endPrice = p.endPrice;
        a.minPurchase = p.minPurchase;
        a.tokenUnit = 10 ** decimals;

        // Escrow, rejecting fee-on-transfer tokens.
        uint256 balBefore = p.saleToken.balanceOf(address(this));
        p.saleToken.safeTransferFrom(msg.sender, address(this), p.amount);
        if (p.saleToken.balanceOf(address(this)) - balBefore != p.amount) {
            revert UnsupportedToken();
        }

        emit AuctionCreated(
            id,
            msg.sender,
            address(p.saleToken),
            p.paymentToken,
            p.amount,
            p.startPrice,
            p.endPrice,
            p.minPurchase,
            start,
            end,
            a.feeBps
        );
    }

    /// @notice Close an auction and return unsold tokens to the seller.
    /// @dev Before `endTime` only the seller may call (acts as cancel). After `endTime` anyone may
    ///      call, so unsold tokens can never be stuck. Already-earned proceeds stay withdrawable.
    function closeAuction(uint256 id) external nonReentrant {
        Auction storage a = _get(id);
        if (a.closed) revert AlreadyClosed();
        if (block.timestamp < a.endTime && a.remaining != 0 && msg.sender != a.seller) {
            revert NotSeller();
        }

        uint256 unsold = a.remaining;
        a.closed = true;
        a.remaining = 0;

        if (unsold != 0) a.saleToken.safeTransfer(a.seller, unsold);
        emit AuctionClosed(id, msg.sender, unsold);
    }

    /// @notice Withdraw net sale proceeds to the seller.
    function withdrawProceeds(uint256 id) external nonReentrant {
        Auction storage a = _get(id);
        if (msg.sender != a.seller) revert NotSeller();

        uint256 amount = a.sellerProceeds;
        if (amount == 0) revert NothingToWithdraw();
        a.sellerProceeds = 0;

        _pay(a.paymentToken, a.seller, amount);
        emit ProceedsWithdrawn(id, a.seller, amount);
    }

    /*//////////////////////////////////////////////////////////////
                              BUYER ACTIONS
    //////////////////////////////////////////////////////////////*/

    /// @notice Buy `tokenAmount` sale-token base units at the current price.
    /// @param id Auction id.
    /// @param tokenAmount Amount of sale token (base units) to buy.
    /// @param maxPricePerToken Slippage guard: revert if the current price is higher.
    /// @param recipient Receiver of the purchased tokens.
    /// @return cost Total payment taken (ETH sent in excess is refunded).
    function buy(uint256 id, uint256 tokenAmount, uint256 maxPricePerToken, address recipient)
        external
        payable
        nonReentrant
        whenNotPaused
        returns (uint256 cost)
    {
        if (recipient == address(0)) revert ZeroAddress();
        Auction storage a = _get(id);

        if (a.closed) revert AlreadyClosed();
        if (block.timestamp < a.startTime) revert NotStarted();
        if (block.timestamp >= a.endTime) revert AuctionOver();

        uint256 remaining = a.remaining;
        if (tokenAmount == 0) revert ZeroAmount();
        if (tokenAmount > remaining) revert ExceedsRemaining();
        // Dust guard — the final remainder may always be bought in full.
        if (tokenAmount < a.minPurchase && tokenAmount != remaining) revert AmountTooSmall();

        uint256 price = _price(a);
        if (price > maxPricePerToken) revert PriceAboveMax(price, maxPricePerToken);

        // Round UP: the seller is never shortchanged by rounding.
        cost = Math.mulDiv(tokenAmount, price, a.tokenUnit, Math.Rounding.Ceil);

        // ---- effects ----
        a.remaining = uint128(remaining - tokenAmount);
        uint256 fee = (cost * a.feeBps) / BPS;
        a.sellerProceeds += cost - fee;
        address paymentToken = a.paymentToken;
        if (fee != 0) accruedFees[paymentToken] += fee;

        // ---- interactions ----
        if (paymentToken == address(0)) {
            if (msg.value < cost) revert InsufficientPayment(cost, msg.value);
            uint256 excess = msg.value - cost;
            if (excess != 0) _sendETH(msg.sender, excess);
        } else {
            if (msg.value != 0) revert UnexpectedETH();
            _pullExact(IERC20(paymentToken), msg.sender, cost);
        }

        a.saleToken.safeTransfer(recipient, tokenAmount);
        emit Purchase(id, msg.sender, recipient, tokenAmount, price, cost);
    }

    /*//////////////////////////////////////////////////////////////
                                  VIEWS
    //////////////////////////////////////////////////////////////*/

    /// @notice Current price per whole sale token, in payment base units.
    /// @dev Returns `startPrice` before the start and `endPrice` after the end.
    function currentPrice(uint256 id) public view returns (uint256) {
        return _price(_get(id));
    }

    /// @notice Cost (rounded up) to buy `tokenAmount` right now. Useful for sizing `msg.value`.
    function quote(uint256 id, uint256 tokenAmount) external view returns (uint256) {
        Auction storage a = _get(id);
        return Math.mulDiv(tokenAmount, _price(a), a.tokenUnit, Math.Rounding.Ceil);
    }

    function status(uint256 id) public view returns (Status) {
        Auction storage a = _get(id);
        if (a.closed) return Status.Closed;
        if (a.remaining == 0) return Status.SoldOut;
        if (block.timestamp < a.startTime) return Status.Pending;
        if (block.timestamp >= a.endTime) return Status.Ended;
        return Status.Active;
    }

    function getAuction(uint256 id) external view returns (Auction memory) {
        return _get(id);
    }

    /*//////////////////////////////////////////////////////////////
                                  ADMIN
    //////////////////////////////////////////////////////////////*/

    /// @notice Applies only to auctions created after this call.
    function setFeeBps(uint16 newFeeBps) external onlyOwner {
        if (newFeeBps > MAX_FEE_BPS) revert FeeTooHigh();
        feeBps = newFeeBps;
        emit FeeUpdated(newFeeBps);
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(newRecipient);
    }

    /// @notice Send accrued fees for `paymentToken` to the fee recipient. Permissionless.
    function withdrawFees(address paymentToken) external nonReentrant {
        uint256 amount = accruedFees[paymentToken];
        if (amount == 0) revert NothingToWithdraw();
        accruedFees[paymentToken] = 0;
        _pay(paymentToken, feeRecipient, amount);
        emit FeesWithdrawn(paymentToken, feeRecipient, amount);
    }

    /// @notice Pause creating auctions and buying. Sellers can still close and withdraw.
    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /*//////////////////////////////////////////////////////////////
                               INTERNALS
    //////////////////////////////////////////////////////////////*/

    function _get(uint256 id) internal view returns (Auction storage a) {
        a = _auctions[id];
        if (a.seller == address(0)) revert AuctionNotFound();
    }

    function _price(Auction storage a) internal view returns (uint256) {
        uint256 start = a.startTime;
        uint256 end = a.endTime;
        if (block.timestamp <= start) return a.startPrice;
        if (block.timestamp >= end) return a.endPrice;

        uint256 startPrice = a.startPrice;
        uint256 drop = startPrice - a.endPrice;
        // Round the discount DOWN so the price is rounded UP (seller-favourable, monotonic).
        return startPrice - (drop * (block.timestamp - start)) / (end - start);
    }

    /// @dev Pull exactly `amount`; rejects fee-on-transfer payment tokens so accounting stays exact.
    function _pullExact(IERC20 token, address from, uint256 amount) internal {
        uint256 balBefore = token.balanceOf(address(this));
        token.safeTransferFrom(from, address(this), amount);
        if (token.balanceOf(address(this)) - balBefore != amount) revert UnsupportedToken();
    }

    function _pay(address token, address to, uint256 amount) internal {
        if (token == address(0)) _sendETH(to, amount);
        else IERC20(token).safeTransfer(to, amount);
    }

    function _sendETH(address to, uint256 amount) internal {
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }
}
