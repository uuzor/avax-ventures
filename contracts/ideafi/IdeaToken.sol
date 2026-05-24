// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title IdeaToken
 * @notice ERC20 token representing ownership/participation in a single IdeaFi idea.
 *
 * Transfer restrictions
 * ---------------------
 * Only whitelisted addresses may appear as `from` or `to` in a transfer.
 * Minting (from == address(0)) and burning (to == address(0)) are always
 * allowed; the whitelist only restricts secondary-market transfers so that
 * the token stays inside the protocol until governance lifts the restriction.
 *
 * Snapshot mechanism
 * ------------------
 * OZ v5 removed ERC20Snapshot.  We implement a lightweight replacement:
 *   - snapshotId counter (starts at 0, increments with each snapshot() call)
 *   - snapshots[snapshotId][account] stores the balance at snapshot time
 *   - _update() lazily records balances before they change
 *   - balanceOfAt(account, snapshotId) reads a historical balance
 *
 * Deployment order
 * ----------------
 * Because FundingPool also needs the IdeaToken address at construction, there
 * is a circular dependency.  Resolution:
 *   1. Deploy IdeaToken (fundingPool is address(0) initially).
 *   2. Deploy FundingPool (passing IdeaToken address).
 *   3. Call IdeaToken.initFundingPool(fundingPool) — owner-only, one-time.
 *   4. Transfer IdeaToken ownership to IdeaDAO.
 */
contract IdeaToken is ERC20, Ownable {

    // ── State ────────────────────────────────────────────────────────────────

    address public fundingPool;
    address public immutable protocolMarket;
    bool    private _fundingPoolSet;

    /// @notice Addresses that are allowed to send or receive this token.
    mapping(address => bool) public transferWhitelist;

    // ── Snapshot storage ─────────────────────────────────────────────────────

    uint256 public currentSnapshotId;

    /// snapshots[id][account] = balance of account at snapshot `id`
    mapping(uint256 => mapping(address => uint256)) public snapshots;

    /// Whether we have already captured a particular account in the current
    /// snapshot window (so we only record the *pre-change* balance once).
    mapping(uint256 => mapping(address => bool)) private _snapshotted;

    // ── Events ───────────────────────────────────────────────────────────────

    event WhitelistAdded(address indexed account);
    event WhitelistRemoved(address indexed account);
    event Snapshot(uint256 indexed snapshotId);

    // ── Modifiers ────────────────────────────────────────────────────────────

    modifier onlyFundingPool() {
        require(msg.sender == fundingPool, "IdeaToken: caller is not the funding pool");
        _;
    }

    // ── Constructor ──────────────────────────────────────────────────────────

    /**
     * @param name_           Token name (e.g. "Idea #1 Token")
     * @param symbol_         Token symbol (e.g. "IDEA1")
     * @param _protocolMarket Address of the protocol market contract — whitelisted for trading
     *
     * NOTE: Ownable is initialised with msg.sender (the deployer / IdeaFactory).
     *       Call initFundingPool() then transferOwnership(ideaDAO) after wiring.
     */
    constructor(
        string memory name_,
        string memory symbol_,
        address _protocolMarket
    )
        ERC20(name_, symbol_)
        Ownable(msg.sender)
    {
        require(_protocolMarket != address(0), "IdeaToken: zero protocolMarket");

        protocolMarket = _protocolMarket;

        // Whitelist zero address (mints/burns) and the market.
        _addToWhitelist(address(0));
        _addToWhitelist(_protocolMarket);
    }

    // ── One-time funding pool initialisation ─────────────────────────────────

    /**
     * @notice Bind the FundingPool address. Owner-only, irreversible.
     *         Must be called before the first deposit.
     */
    function initFundingPool(address _fundingPool) external onlyOwner {
        require(!_fundingPoolSet,           "IdeaToken: fundingPool already set");
        require(_fundingPool != address(0), "IdeaToken: zero fundingPool");
        fundingPool     = _fundingPool;
        _fundingPoolSet = true;
        _addToWhitelist(_fundingPool);
    }

    // ── Whitelist management ─────────────────────────────────────────────────

    function addToWhitelist(address account) external onlyOwner {
        _addToWhitelist(account);
    }

    function removeFromWhitelist(address account) external onlyOwner {
        transferWhitelist[account] = false;
        emit WhitelistRemoved(account);
    }

    function _addToWhitelist(address account) internal {
        transferWhitelist[account] = true;
        emit WhitelistAdded(account);
    }

    // ── Minting ──────────────────────────────────────────────────────────────

    /// @notice Mint tokens to a contributor — callable only by the FundingPool.
    function mint(address to, uint256 amount) external onlyFundingPool {
        _mint(to, amount);
    }

    /// @notice Mint builder allocation — called by IdeaDAO via governance.
    function mintBuilderAllocation(address to, uint256 amount) external onlyOwner {
        _mint(to, amount);
    }

    // ── Snapshot ─────────────────────────────────────────────────────────────

    /**
     * @notice Create a new snapshot of current balances.
     * @return The new snapshot id.
     */
    function snapshot() external onlyOwner returns (uint256) {
        currentSnapshotId += 1;
        emit Snapshot(currentSnapshotId);
        return currentSnapshotId;
    }

    /**
     * @notice Return the balance of `account` at the time snapshot `snapshotId` was taken.
     * @dev    If the account was not touched before or during that snapshot, its current
     *         balance equals its historical balance — we return balanceOf() in that case.
     *         If snapshotId > currentSnapshotId the balance is undefined; we revert.
     */
    function balanceOfAt(address account, uint256 snapshotId) external view returns (uint256) {
        require(snapshotId > 0 && snapshotId <= currentSnapshotId, "IdeaToken: invalid snapshotId");

        if (_snapshotted[snapshotId][account]) {
            return snapshots[snapshotId][account];
        }
        // Account was not modified in that snapshot window — return current balance.
        return balanceOf(account);
    }

    // ── Internal overrides ───────────────────────────────────────────────────

    /**
     * @dev Hook called by ERC20 before any token movement.
     *      1. Lazily captures pre-change balances for the active snapshot.
     *      2. Enforces the transfer whitelist for non-mint, non-burn transfers.
     */
    function _update(address from, address to, uint256 amount) internal override {
        // ── Snapshot capture ─────────────────────────────────────────────────
        if (currentSnapshotId > 0) {
            _captureSnapshot(from);
            _captureSnapshot(to);
        }

        // ── Whitelist enforcement ─────────────────────────────────────────────
        // Mints (from == address(0)) and burns (to == address(0)) bypass the check.
        if (from != address(0) && to != address(0)) {
            require(
                transferWhitelist[from] || transferWhitelist[to],
                "IdeaToken: transfer not whitelisted"
            );
        }

        super._update(from, to, amount);
    }

    /**
     * @dev Record the current balance of `account` into the active snapshot
     *      if it has not been captured yet in this snapshot window.
     */
    function _captureSnapshot(address account) internal {
        if (account == address(0)) return;
        uint256 id = currentSnapshotId;
        if (!_snapshotted[id][account]) {
            _snapshotted[id][account] = true;
            snapshots[id][account] = balanceOf(account);
        }
    }
}
