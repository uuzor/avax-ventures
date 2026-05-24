// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

// ---------------------------------------------------------------------------
// Minimal interfaces
// ---------------------------------------------------------------------------

interface IIdeaRegistry {
    function getIdeaDAO(uint256 ideaId) external view returns (address);
    function getBuilderAgreement(uint256 ideaId) external view returns (address);
}

interface IBuilderAgreement {
    function getBuilder() external view returns (address);
}

interface IFundingPool {
    function deposits(address lp) external view returns (uint256);
}

// ---------------------------------------------------------------------------
// RevenueReport
// ---------------------------------------------------------------------------

contract RevenueReport {

    // -----------------------------------------------------------------------
    // Structs
    // -----------------------------------------------------------------------

    struct Report {
        uint256   reportId;
        uint256   ideaId;
        uint256   periodStart;
        uint256   periodEnd;
        bytes32   reportHash;
        address[] tokensReported;
        uint256[] amountsReported;
        bool      lpAcknowledged;
        bool      disputed;
        uint256   acknowledgementCount;
        uint256   disputeDeadline;
    }

    // -----------------------------------------------------------------------
    // State
    // -----------------------------------------------------------------------

    uint256 public immutable ideaId;
    address public immutable registry;
    address public immutable fundingPool;

    mapping(uint256 => Report) public reports;
    uint256 public reportCount;

    // Per-report acknowledgement & dispute tracking
    mapping(uint256 => mapping(address => bool)) public hasAcknowledged;
    mapping(uint256 => mapping(address => bool)) public hasDisputed;

    // LP tracking for majority calculation
    // We track LPs by address; when a new LP acknowledges for the first time
    // we record them as a known LP and increment lpCount.
    mapping(address => bool) public isKnownLP;
    uint256 public lpCount;

    // -----------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------

    event ReportSubmitted(
        uint256 indexed reportId,
        address indexed builder,
        uint256 periodStart,
        uint256 periodEnd,
        bytes32 reportHash
    );
    event Acknowledged(uint256 indexed reportId, address indexed lp, uint256 newCount);
    event MajorityAcknowledged(uint256 indexed reportId);
    event DisputeRaised(uint256 indexed reportId, address indexed lp, bytes32 evidenceHash);
    event DisputeResolved(uint256 indexed reportId, bool builderGuilty, string recommendation);

    // -----------------------------------------------------------------------
    // Modifiers
    // -----------------------------------------------------------------------

    modifier onlyBuilder() {
        address agreementAddr = IIdeaRegistry(registry).getBuilderAgreement(ideaId);
        address builder = IBuilderAgreement(agreementAddr).getBuilder();
        require(msg.sender == builder, "RevenueReport: caller is not the builder");
        _;
    }

    modifier onlyLP() {
        uint256 deposited = IFundingPool(fundingPool).deposits(msg.sender);
        require(deposited > 0, "RevenueReport: caller has no LP deposit");
        _;
    }

    modifier onlyDAO() {
        require(msg.sender == IIdeaRegistry(registry).getIdeaDAO(ideaId), "RevenueReport: caller is not the DAO");
        _;
    }

    // -----------------------------------------------------------------------
    // Constructor
    // -----------------------------------------------------------------------

    constructor(
        uint256 _ideaId,
        address _registry,
        address _fundingPool
    ) {
        require(_registry    != address(0), "RevenueReport: zero registry");
        require(_fundingPool != address(0), "RevenueReport: zero fundingPool");

        ideaId      = _ideaId;
        registry    = _registry;
        fundingPool = _fundingPool;
    }

    // -----------------------------------------------------------------------
    // Builder actions
    // -----------------------------------------------------------------------

    /// @notice Submit a new revenue report for a given period.
    /// @param periodStart  Unix timestamp for period start.
    /// @param periodEnd    Unix timestamp for period end.
    /// @param reportHash   IPFS / content hash of the full report document.
    /// @param tokens       ERC-20 token addresses included in this report.
    /// @param amounts      Corresponding distribution amounts per token.
    function submitReport(
        uint256          periodStart,
        uint256          periodEnd,
        bytes32          reportHash,
        address[] calldata tokens,
        uint256[] calldata amounts
    ) external onlyBuilder {
        require(periodEnd > periodStart,          "RevenueReport: invalid period");
        require(tokens.length == amounts.length,  "RevenueReport: array length mismatch");

        uint256 reportId = reportCount;
        reportCount++;

        Report storage r = reports[reportId];
        r.reportId             = reportId;
        r.ideaId               = ideaId;
        r.periodStart          = periodStart;
        r.periodEnd            = periodEnd;
        r.reportHash           = reportHash;
        r.lpAcknowledged       = false;
        r.disputed             = false;
        r.acknowledgementCount = 0;
        r.disputeDeadline      = block.timestamp + 30 days;

        for (uint256 i = 0; i < tokens.length; i++) {
            r.tokensReported.push(tokens[i]);
            r.amountsReported.push(amounts[i]);
        }

        emit ReportSubmitted(reportId, msg.sender, periodStart, periodEnd, reportHash);
    }

    // -----------------------------------------------------------------------
    // LP actions
    // -----------------------------------------------------------------------

    /// @notice Acknowledge a revenue distribution report.
    ///         When >= 50 % of known LPs have acknowledged, the report is
    ///         marked as lpAcknowledged.
    /// @param reportId ID of the report to acknowledge.
    function acknowledgeDistribution(uint256 reportId) external onlyLP {
        require(reportId < reportCount,                       "RevenueReport: invalid reportId");
        require(!hasAcknowledged[reportId][msg.sender],       "RevenueReport: already acknowledged");

        // Track this LP if we haven't seen them before
        if (!isKnownLP[msg.sender]) {
            isKnownLP[msg.sender] = true;
            lpCount++;
        }

        hasAcknowledged[reportId][msg.sender] = true;
        reports[reportId].acknowledgementCount++;

        uint256 count = reports[reportId].acknowledgementCount;
        emit Acknowledged(reportId, msg.sender, count);

        // Majority check: count / lpCount >= 50 % → count * 10000 / lpCount >= 5000
        if (!reports[reportId].lpAcknowledged && lpCount > 0) {
            if (count * 10_000 / lpCount >= 5_000) {
                reports[reportId].lpAcknowledged = true;
                emit MajorityAcknowledged(reportId);
            }
        }
    }

    /// @notice Raise a dispute against a revenue report.
    /// @param reportId     ID of the report to dispute.
    /// @param evidenceHash Hash of supporting evidence (e.g. IPFS CID).
    function raiseDispute(uint256 reportId, bytes32 evidenceHash) external onlyLP {
        require(reportId < reportCount,                             "RevenueReport: invalid reportId");
        require(block.timestamp <= reports[reportId].disputeDeadline, "RevenueReport: dispute deadline passed");
        require(!hasDisputed[reportId][msg.sender],                 "RevenueReport: already disputed");

        hasDisputed[reportId][msg.sender] = true;
        reports[reportId].disputed = true;

        emit DisputeRaised(reportId, msg.sender, evidenceHash);
    }

    // -----------------------------------------------------------------------
    // DAO actions
    // -----------------------------------------------------------------------

    /// @notice Resolve a disputed report.
    ///         If builderGuilty == true, the DAO should separately call
    ///         BuilderAgreement.slash() to execute the on-chain penalty.
    /// @param reportId     ID of the disputed report.
    /// @param builderGuilty Whether the builder is found to be at fault.
    function resolveDispute(uint256 reportId, bool builderGuilty) external onlyDAO {
        require(reportId < reportCount,          "RevenueReport: invalid reportId");
        require(reports[reportId].disputed,      "RevenueReport: report not disputed");

        // Mark dispute as resolved regardless of outcome
        reports[reportId].disputed = false;

        string memory recommendation = builderGuilty
            ? "SLASH_BUILDER: call BuilderAgreement.slash() to execute penalty"
            : "NO_ACTION: dispute resolved in builder's favour";

        emit DisputeResolved(reportId, builderGuilty, recommendation);
    }

    // -----------------------------------------------------------------------
    // View helpers
    // -----------------------------------------------------------------------

    /// @notice Return the token and amount arrays for a given report.
    function getReportTokens(uint256 reportId)
        external
        view
        returns (address[] memory tokens, uint256[] memory amounts)
    {
        require(reportId < reportCount, "RevenueReport: invalid reportId");
        Report storage r = reports[reportId];
        return (r.tokensReported, r.amountsReported);
    }

    /// @notice Check whether a report's dispute window is still open.
    function isDisputeWindowOpen(uint256 reportId) external view returns (bool) {
        require(reportId < reportCount, "RevenueReport: invalid reportId");
        return block.timestamp <= reports[reportId].disputeDeadline;
    }
}
