// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import "./IdeaToken.sol";
import "./stubs/FundingPoolStub.sol";
import "./stubs/BuilderAgreementStub.sol";
import "./stubs/MilestoneStub.sol";
import "./stubs/RevenueReportStub.sol";
import "./stubs/IdeaDAOStub.sol";

/**
 * @title IdeaFactory
 * @notice Deploys the full suite of per-idea contracts when IdeaRegistry.createIdea()
 *         is called.  The registry is the only address authorised to trigger deployments.
 *
 * Deployment order
 * ----------------
 * 1. IdeaDAOStub        — needed as owner of IdeaToken
 * 2. FundingPoolStub    — needed as fundingPool arg in IdeaToken constructor
 * 3. IdeaToken          — constructed with (fundingPool, protocolMarket)
 *                         initial owner = address(this) (factory)
 * 4. IdeaToken.transferOwnership(ideaDAO)
 * 5. BuilderAgreementStub, MilestoneStub, RevenueReportStub
 * 6. registry.linkContracts(...)
 * 7. emit IdeaDeployed
 */
contract IdeaFactory {

    // ── State ────────────────────────────────────────────────────────────────

    address public immutable registry;
    address public immutable protocolTreasury;
    address public immutable protocolMarket;

    // ── Events ───────────────────────────────────────────────────────────────

    event IdeaDeployed(
        uint256 indexed ideaId,
        address token,
        address pool,
        address builderAgreement,
        address milestone,
        address revenueReport,
        address ideaDAO
    );

    // ── Modifiers ────────────────────────────────────────────────────────────

    modifier onlyRegistry() {
        require(msg.sender == registry, "IdeaFactory: caller is not the registry");
        _;
    }

    // ── Constructor ──────────────────────────────────────────────────────────

    /**
     * @param _registry         Address of the IdeaRegistry contract.
     * @param _protocolTreasury Address that receives protocol fees.
     * @param _protocolMarket   Address of the protocol market — whitelisted in every IdeaToken.
     */
    constructor(
        address _registry,
        address _protocolTreasury,
        address _protocolMarket
    ) {
        require(_registry         != address(0), "IdeaFactory: zero registry");
        require(_protocolTreasury != address(0), "IdeaFactory: zero treasury");
        require(_protocolMarket   != address(0), "IdeaFactory: zero market");

        registry         = _registry;
        protocolTreasury = _protocolTreasury;
        protocolMarket   = _protocolMarket;
    }

    // ── Core deployment ──────────────────────────────────────────────────────

    /**
     * @notice Deploy all per-idea contracts and register them with the registry.
     * @param ideaId   The idea ID assigned by the registry.
     * @param creator  The address that submitted the idea.
     * @param musd     Address of the mUSD payment token (may be address(0) for stubs).
     *
     * Only callable by the IdeaRegistry.
     */
    function deployIdeaContracts(
        uint256 ideaId,
        address creator,
        address musd   // reserved for FundingPool full implementation
    )
        external
        onlyRegistry
    {
        // Silence unused-variable warning for musd until FundingPool is implemented.
        (musd);

        // 1. Deploy IdeaDAO stub first — it will own the IdeaToken.
        IdeaDAOStub ideaDAO = new IdeaDAOStub(ideaId, creator);

        // 2. Deploy FundingPool stub — address needed by IdeaToken constructor.
        FundingPoolStub fundingPool = new FundingPoolStub(ideaId, creator);

        // 3. Deploy IdeaToken.
        //    - fundingPool  = the stub above (will mint tokens)
        //    - protocolMarket is whitelisted for secondary transfers
        //    - The factory (address(this)) is the initial Ownable owner so we
        //      can call transferOwnership below without a separate step.
        string memory tokenName   = _ideaTokenName(ideaId);
        string memory tokenSymbol = _ideaTokenSymbol(ideaId);

        IdeaToken token = new IdeaToken(
            tokenName,
            tokenSymbol,
            protocolMarket
        );

        // Wire the funding pool (one-time setter) then hand off ownership.
        token.initFundingPool(address(fundingPool));

        // 4. Hand ownership of the token to the IdeaDAO stub.
        token.transferOwnership(address(ideaDAO));

        // 5. Deploy remaining stubs.
        BuilderAgreementStub builderAgreement = new BuilderAgreementStub(ideaId, creator);
        MilestoneStub        milestone        = new MilestoneStub(ideaId, creator);
        RevenueReportStub    revenueReport    = new RevenueReportStub(ideaId, creator);

        // 6. Register all addresses in the registry.
        IIdeaRegistry(registry).linkContracts(
            ideaId,
            address(fundingPool),
            address(token),
            address(builderAgreement),
            address(milestone),
            address(revenueReport),
            address(ideaDAO)
        );

        // 7. Emit summary event.
        emit IdeaDeployed(
            ideaId,
            address(token),
            address(fundingPool),
            address(builderAgreement),
            address(milestone),
            address(revenueReport),
            address(ideaDAO)
        );
    }

    // ── Internal helpers ─────────────────────────────────────────────────────

    /**
     * @dev Generate a human-readable token name from the idea ID.
     *      e.g. ideaId = 42 => "IdeaFi Idea #42"
     */
    function _ideaTokenName(uint256 ideaId) internal pure returns (string memory) {
        return string(abi.encodePacked("IdeaFi Idea #", _toString(ideaId)));
    }

    /**
     * @dev Generate a compact ticker symbol from the idea ID.
     *      e.g. ideaId = 42 => "IDEA42"
     */
    function _ideaTokenSymbol(uint256 ideaId) internal pure returns (string memory) {
        return string(abi.encodePacked("IDEA", _toString(ideaId)));
    }

    /**
     * @dev Convert uint256 to its decimal string representation.
     *      Inlined to avoid pulling in a full Strings library dependency.
     */
    function _toString(uint256 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits--;
            buffer[digits] = bytes1(uint8(48 + (value % 10)));
            value /= 10;
        }
        return string(buffer);
    }
}

// ── Minimal interface used internally ────────────────────────────────────────

interface IIdeaRegistry {
    function linkContracts(
        uint256 ideaId,
        address pool,
        address token,
        address builderAgreement,
        address milestone,
        address revenueReport,
        address ideaDAO
    ) external;
}
