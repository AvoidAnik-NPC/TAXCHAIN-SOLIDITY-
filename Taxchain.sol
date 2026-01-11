pragma solidity ^0.8.19;


contract NBRIncomeTaxSystem {
    address public nbr;                    // NBR admin (owner / deployer)
    address public treasury;               // address representing treasury (can be updated by NBR)

    enum IncomeCategory { Unknown, Salary, Interest, Agriculture, Other }

    // --- Role management ---
    mapping(address => bool) public banks;
    mapping(address => mapping(address => bool)) public bankEmployees; // bank => (employee => authorized)

    modifier onlyNBR() {
        require(msg.sender == nbr, "Only NBR");
        _;
    }

    modifier onlyBank() {
        require(banks[msg.sender], "Only registered bank");
        _;
    }

    modifier onlyBankEmployee(address bankAddr) {
        require(bankEmployees[bankAddr][msg.sender], "Only authorized bank employee for that bank");
        _;
    }

    // --- Taxpayer & Accounts ---
    struct Taxpayer {
        bool exists;
        string tid; // TIN (string because might have leading zeros)
        address[] accounts; // up to 3 bank account addresses (just identifiers)
        // You can store more off-chain, only necessary linkage here
    }
    // Map NID string => taxpayer
    mapping(string => Taxpayer) public taxpayers; // NID => Taxpayer

    // Limit accounts per taxpayer
    uint8 public constant MAX_ACCOUNTS = 3;

    // --- Tax policy configuration ---
    struct SalarySlab {
        uint256 upperMonthly; // inclusive upper bound (monthly BDT)
        uint8 ratePercent;    // percent (e.g., 10 for 10%)
    }
    SalarySlab[] public salarySlabs; // ordered ascending by upperMonthly

    uint256 public salaryMonthlyExemption; // first monthly exempt portion (BDT 31,250 in paper example)
    uint8 public interestFlatPercent;      // e.g., 10
    uint256 public agriMonthlyExemption;  // e.g., 41,667 (500k/year)
    uint8 public agriRatePercent;         // e.g., 5

    // adjustable tax year for testing / management
    uint256 public activeTaxYear;

    // --- Per-taxpayer yearly records (simple totals) ---
    struct YearlyRecord {
        uint256 totalIncome;      // sum of all declared incomes for year (BDT)
        uint256 withheldPool;     // sum of monthly/point-of-credit deducted & moved to treasury
        uint256 taxPaidToTreasury; // cumulative (for auditing)
        bool reconciled;
        uint256 finalLiability;   // computed at reconciliation
        int256 netResult;         // withheldPool - finalLiability (positive => refund, negative => outstanding)
    }
    // mapping: taxYear => NID => YearlyRecord
    mapping(uint256 => mapping(string => YearlyRecord)) public yearlyRecords;

    // For testing: simulate treasury / taxpayer refundable balances
    mapping(string => uint256) public refundableBalances; // NID => amount to refund to taxpayer (simulate)
    mapping(string => uint256) public outstandingBalances; // NID => outstanding owed amount to be paid by taxpayer

    // --- Events (audit trail) ---
    event BankRegistered(address bank);
    event BankEmployeeAuthorized(address bank, address employee, bool authorized);
    event TaxpayerRegistered(string NID, string TIN);
    event AccountAdded(string NID, address bank, address accountIdentifier);
    event DepositRecorded(string NID, address bank, address operator, IncomeCategory category, uint256 amount, uint256 tdsDeducted, string note);
    event TDSTransferredToTreasury(string NID, uint256 amount, uint256 taxYear);
    event YearEndReconciled(string NID, uint256 taxYear, uint256 finalLiability, int256 netResult);
    event RefundIssued(string NID, uint256 amount);
    event OutstandingMarked(string NID, uint256 amount);

    // --- Constructor ---
    constructor(address _treasury, uint256 _activeTaxYear) {
        nbr = msg.sender;
        treasury = _treasury == address(0) ? msg.sender : _treasury;
        activeTaxYear = _activeTaxYear;
        // default policy values from the paper (2025-26 example monthly equivalents)
        salaryMonthlyExemption = 31250; // BDT 31,250 monthly (first 375k annually)
        // Salary slabs (upperMonthly, ratePercent)
        // i. 31,251–56,250 at 10%,
        // ii. 56,251–89,583 at 15%,
        // iii. 89,584–131,250 at 20%,
        // iv. 131,251–297,917 at 25%,
        // v. Above 297,917 at 30%.
        salarySlabs.push(SalarySlab({upperMonthly: 56250, ratePercent: 10}));
        salarySlabs.push(SalarySlab({upperMonthly: 89583, ratePercent: 15}));
        salarySlabs.push(SalarySlab({upperMonthly: 131250, ratePercent: 20}));
        salarySlabs.push(SalarySlab({upperMonthly: 297917, ratePercent: 25}));
        // the above does not include "above" top slab; handled in calculation as > last upperMonthly -> 30%
        interestFlatPercent = 10;
        agriMonthlyExemption = 41667; // 500,000/year -> 41,667 monthly
        agriRatePercent = 5;
    }

    // --- NBR administrative functions ---
    function setTreasury(address _treasury) external onlyNBR {
        require(_treasury != address(0), "Invalid treasury");
        treasury = _treasury;
    }

    function setActiveTaxYear(uint256 y) external onlyNBR {
        activeTaxYear = y;
    }

    function updateSalaryMonthlyExemption(uint256 amt) external onlyNBR {
        salaryMonthlyExemption = amt;
    }

    // replace salary slabs entirely (useful for new Paripatra)
    function setSalarySlabs(SalarySlab[] calldata newSlabs) external onlyNBR {
        delete salarySlabs;
        for (uint256 i = 0; i < newSlabs.length; i++) {
            salarySlabs.push(newSlabs[i]);
        }
    }

    function setInterestFlatPercent(uint8 p) external onlyNBR {
        interestFlatPercent = p;
    }

    function setAgriPolicy(uint256 monthlyExemption, uint8 ratePercent) external onlyNBR {
        agriMonthlyExemption = monthlyExemption;
        agriRatePercent = ratePercent;
    }

    // --- Bank registration & employee authorization (NBR) ---
    function registerBank(address bankAddr) external onlyNBR {
        require(bankAddr != address(0), "Invalid bank");
        banks[bankAddr] = true;
        emit BankRegistered(bankAddr);
    }

    function setBankEmployee(address bankAddr, address employee, bool authorized) external onlyNBR {
        require(banks[bankAddr], "Bank not registered");
        bankEmployees[bankAddr][employee] = authorized;
        emit BankEmployeeAuthorized(bankAddr, employee, authorized);
    }

    // --- Taxpayer registration (NBR) ---
    function registerTaxpayer(string calldata NID, string calldata TIN) external onlyNBR {
        require(bytes(NID).length > 0 && bytes(TIN).length > 0, "Invalid identifiers");
        Taxpayer storage t = taxpayers[NID];
        require(!t.exists, "Taxpayer already exists");
        t.exists = true;
        t.tid = TIN;
        emit TaxpayerRegistered(NID, TIN);
    }

    // --- Bank creates account for taxpayer (bank or authorized employee) ---
    // accountIdentifier is an address used as an identifier (in real system could be account number)
    function addAccountForTaxpayer(string calldata NID, address accountIdentifier) external {
        require(bytes(NID).length > 0, "Invalid NID");
        require(accountIdentifier != address(0), "Invalid account identifier");
        Taxpayer storage t = taxpayers[NID];
        require(t.exists, "Taxpayer not registered");
        // Only bank or bank employee for that bank may add accounts.
        // Allow both banks themselves and bankEmployees[bank][msg.sender] where bank==tx.origin? Simpler:
        // Only a registered bank contract address can call this, or an authorized employee of a registered bank can.
        if (!banks[msg.sender]) {
            // if caller isn't a bank, require that they are authorized employee of some registered bank.
            bool isAuthorized = false;
            // Find a bank for which caller is authorized - expensive; instead require caller be authorized with a single known bank address.
            // To keep simple, require banks to call addAccount via their own address (or bank employee address directly by NBR mapping).
            // We'll accept calls by bank employees if they have been authorized under any bank by NBR.
            // Scan banks mapping isn't trivial on-chain - so we'll require the caller be marked as a bankEmployee under the bank they represent.
            revert("Only banks should call addAccount (call via bank address)");
        }
        require(t.accounts.length < MAX_ACCOUNTS, "Max accounts reached");
        t.accounts.push(accountIdentifier);
        emit AccountAdded(NID, msg.sender, accountIdentifier);
    }

    // Alternate bank-employee flow: bank calls on behalf of employee. This is easier:
    function bankAddAccountForTaxpayer(string calldata NID, address accountIdentifier) external onlyBank {
        require(bytes(NID).length > 0, "Invalid NID");
        require(accountIdentifier != address(0), "Invalid account identifier");
        Taxpayer storage t = taxpayers[NID];
        require(t.exists, "Taxpayer not registered");
        require(t.accounts.length < MAX_ACCOUNTS, "Max accounts reached");
        t.accounts.push(accountIdentifier);
        emit AccountAdded(NID, msg.sender, accountIdentifier);
    }

    // --- Deposit handling ---
    // Banks (or their authorized employee via bankAddDepositForTaxpayer) will call this to record a deposit & compute/deduct TDS
    // For simplicity in this demo, only bank addresses call deposit. In production a bank employee would call via bank contract.
    struct DepositRecord {
        uint256 amount;
        IncomeCategory category;
        uint256 tds;
        uint256 timestamp;
        string note;
    }

    // (Optional) store deposit records: mapping taxYear => NID => array index mapping; arrays on-chain can be expensive; we store totals + emit events.
    // Main flow: compute tds according to category, update yearlyRecords and treasury bookkeeping.

    function recordDeposit_Salary(string calldata NID, uint256 monthlySalaryAmount, uint256 declaredMinimumCut, string calldata note)
        external onlyBank
    {
        require(taxpayers[NID].exists, "Taxpayer not registered");
        require(monthlySalaryAmount > 0, "Salary must be > 0");

        // compute required slab-based deduction for monthly salary
        uint256 requiredTDS = _computeMonthlySalaryTDS(monthlySalaryAmount);

        uint256 toDeduct;
        if (declaredMinimumCut < requiredTDS) {
            toDeduct = requiredTDS;
        } else {
            toDeduct = declaredMinimumCut;
        }

        // update yearly record
        YearlyRecord storage rec = yearlyRecords[activeTaxYear][NID];
        rec.totalIncome += monthlySalaryAmount;
        rec.withheldPool += toDeduct;
        rec.taxPaidToTreasury += toDeduct;

        // simulate treasury transfer: in real deployment this would be transferred to Treasury account
        // Here we just record that treasury received 'toDeduct' (taxPaidToTreasury) and emit event
        emit DepositRecorded(NID, msg.sender, msg.sender, IncomeCategory.Salary, monthlySalaryAmount, toDeduct, note);
        emit TDSTransferredToTreasury(NID, toDeduct, activeTaxYear);
    }

    function recordDeposit_Interest(string calldata NID, uint256 amount, string calldata note)
        external onlyBank
    {
        require(taxpayers[NID].exists, "Taxpayer not registered");
        require(amount > 0, "Amount must be > 0");
        uint256 tds = (amount * interestFlatPercent) / 100;

        YearlyRecord storage rec = yearlyRecords[activeTaxYear][NID];
        rec.totalIncome += amount;
        rec.withheldPool += tds;
        rec.taxPaidToTreasury += tds;

        emit DepositRecorded(NID, msg.sender, msg.sender, IncomeCategory.Interest, amount, tds, note);
        emit TDSTransferredToTreasury(NID, tds, activeTaxYear);
    }

    function recordDeposit_Agriculture(string calldata NID, uint256 amount, string calldata note)
        external onlyBank
    {
        require(taxpayers[NID].exists, "Taxpayer not registered");
        require(amount > 0, "Amount must be > 0");
        uint256 taxable = 0;
        if (amount > agriMonthlyExemption) {
            taxable = amount - agriMonthlyExemption;
        }
        uint256 tds = (taxable * agriRatePercent) / 100;

        YearlyRecord storage rec = yearlyRecords[activeTaxYear][NID];
        rec.totalIncome += amount;
        rec.withheldPool += tds;
        rec.taxPaidToTreasury += tds;

        emit DepositRecorded(NID, msg.sender, msg.sender, IncomeCategory.Agriculture, amount, tds, note);
        emit TDSTransferredToTreasury(NID, tds, activeTaxYear);
    }

    function recordDeposit_Other(string calldata NID, uint256 amount, uint8 customRatePercent, string calldata note)
        external onlyBank
    {
        require(taxpayers[NID].exists, "Taxpayer not registered");
        require(amount > 0, "Amount must be > 0");
        uint256 tds = (amount * customRatePercent) / 100;

        YearlyRecord storage rec = yearlyRecords[activeTaxYear][NID];
        rec.totalIncome += amount;
        rec.withheldPool += tds;
        rec.taxPaidToTreasury += tds;

        emit DepositRecorded(NID, msg.sender, msg.sender, IncomeCategory.Other, amount, tds, note);
        emit TDSTransferredToTreasury(NID, tds, activeTaxYear);
    }

    // --- Salary TDS computation ---
    // The slabs are monthly upper bounds with rates. We compute TDS on the part ABOVE exemption across slabs.
    function _computeMonthlySalaryTDS(uint256 monthlySalary) internal view returns (uint256) {
        if (monthlySalary <= salaryMonthlyExemption) {
            return 0;
        }
        uint256 taxable = monthlySalary - salaryMonthlyExemption;
        uint256 tax = 0;
        uint256 lowerBound = 0;
        // iterate slabs
        for (uint i = 0; i < salarySlabs.length; i++) {
            uint256 slabUpper = salarySlabs[i].upperMonthly;
            if (taxable <= 0) break;
            uint256 slabSize;
            if (slabUpper > lowerBound) {
                uint256 upperRel = slabUpper - salaryMonthlyExemption; // convert to relative to exemption
                if (upperRel > lowerBound) {
                    uint256 slabTop = upperRel;
                    // determine how much falls into this slab
                    uint256 slabAvailable;
                    if (taxable + lowerBound <= slabTop) {
                        slabAvailable = taxable;
                    } else {
                        slabAvailable = slabTop - lowerBound;
                    }
                    tax += (slabAvailable * salarySlabs[i].ratePercent) / 100;
                    // reduce taxable
                    if (taxable <= slabAvailable) {
                        taxable = 0;
                    } else {
                        taxable -= slabAvailable;
                    }
                    lowerBound = slabTop;
                } else {
                    // slab top already below previous lowerBound: continue
                    lowerBound = slabUpper;
                }
            }
        }
        // Any remaining taxable above last slab
        if (taxable > 0) {
            // last slab beyond top: 30% as per paper
            tax += (taxable * 30) / 100;
        }
        return tax;
    }

    // --- Year-end reconciliation ---
    // Called by NBR to finalize a taxpayer's tax for a specific year (activeTaxYear or provided)
    function reconcileYear(string calldata NID, uint256 taxYear) external onlyNBR {
        require(taxpayers[NID].exists, "Taxpayer not registered");
        YearlyRecord storage rec = yearlyRecords[taxYear][NID];
        require(!rec.reconciled, "Already reconciled");
        // compute final liability for the year:
        // For demonstration we will annualize totalIncome as-is and compute:
        // Salary progressive yearly calculation is complex; here we assume the TDS done monthly aggregated
        // but implement a simple progressive annual tax calculator (approximate) for fairness.
        uint256 totalAnnualIncome = rec.totalIncome; // assume totalIncome already aggregated across months and categories
        uint256 finalLiability = _computeAnnualTaxLiability(totalAnnualIncome);
        rec.finalLiability = finalLiability;
        int256 net = int256(rec.withheldPool) - int256(finalLiability);
        rec.netResult = net;
        rec.reconciled = true;

        if (net > 0) {
            // refund scenario
            uint256 refundAmt = uint256(net);
            refundableBalances[NID] += refundAmt;
            emit YearEndReconciled(NID, taxYear, finalLiability, net);
            emit RefundIssued(NID, refundAmt);
        } else if (net < 0) {
            uint256 outstanding = uint256(-net);
            outstandingBalances[NID] += outstanding;
            emit YearEndReconciled(NID, taxYear, finalLiability, net);
            emit OutstandingMarked(NID, outstanding);
        } else {
            emit YearEndReconciled(NID, taxYear, finalLiability, net);
        }
    }

    // Annual progressive calculation (simple approximation using slabs scaled to annual)
    function _computeAnnualTaxLiability(uint256 annualIncome) internal view returns (uint256) {
        // Use the monthly slab boundaries multiplied by 12 to form annual slabs, and exemption is monthlyExemption*12
        uint256 annualExemption = salaryMonthlyExemption * 12;
        if (annualIncome <= annualExemption) return 0;
        uint256 taxable = annualIncome - annualExemption;
        uint256 tax = 0;
        uint256 lowerBound = 0;
        for (uint i = 0; i < salarySlabs.length; i++) {
            uint256 slabAnnualUpper = salarySlabs[i].upperMonthly * 12;
            uint256 upperRel = slabAnnualUpper - annualExemption;
            if (taxable <= 0) break;
            if (upperRel > lowerBound) {
                uint256 slabTop = upperRel;
                uint256 slabAvailable;
                if (taxable + lowerBound <= slabTop) slabAvailable = taxable;
                else slabAvailable = slabTop - lowerBound;
                tax += (slabAvailable * salarySlabs[i].ratePercent) / 100;
                if (taxable <= slabAvailable) taxable = 0;
                else taxable -= slabAvailable;
                lowerBound = slabTop;
            } else {
                lowerBound = slabAnnualUpper;
            }
        }
        if (taxable > 0) {
            tax += (taxable * 30) / 100;
        }
        return tax;
    }

    // --- Taxpayer actions (withdraw refunds / pay outstanding) ---
    function withdrawRefund(string calldata NID) external {
        // For demo: require that msg.sender equals one of the taxpayer's registered account identifiers
        Taxpayer storage t = taxpayers[NID];
        require(t.exists, "Taxpayer not registered");
        bool authorized = false;
        for (uint i = 0; i < t.accounts.length; i++) {
            if (t.accounts[i] == msg.sender) {
                authorized = true;
                break;
            }
        }
        require(authorized, "Caller not a registered account for NID");
        uint256 amt = refundableBalances[NID];
        require(amt > 0, "No refund available");
        refundableBalances[NID] = 0;
        // In real system: transfer funds from treasury; here we just simulate by emitting event
        emit RefundIssued(NID, amt);
        // In Remix testing you can examine refundableBalances and use this to simulate payment out-of-band
    }

    // Allow taxpayer to mark payment for outstanding (simulate paying outstanding to treasury)
    function payOutstanding(string calldata NID, uint256 amount) external {
        Taxpayer storage t = taxpayers[NID];
        require(t.exists, "Taxpayer not registered");
        bool authorized = false;
        for (uint i = 0; i < t.accounts.length; i++) {
            if (t.accounts[i] == msg.sender) {
                authorized = true;
                break;
            }
        }
        require(authorized, "Caller not a registered account for NID");
        require(amount > 0, "Invalid amount");
        uint256 owed = outstandingBalances[NID];
        require(owed > 0, "No outstanding");
        if (amount >= owed) {
            outstandingBalances[NID] = 0;
            // In a real system, transfer to treasury. Here just emit event.
            emit TDSTransferredToTreasury(NID, owed, activeTaxYear);
        } else {
            outstandingBalances[NID] = owed - amount;
            emit TDSTransferredToTreasury(NID, amount, activeTaxYear);
        }
    }

    // --- View helpers ---
    function getSalarySlabsCount() external view returns (uint256) {
        return salarySlabs.length;
    }

    function getSalarySlab(uint idx) external view returns (uint256 upperMonthly, uint8 ratePercent) {
        require(idx < salarySlabs.length, "Invalid index");
        return (salarySlabs[idx].upperMonthly, salarySlabs[idx].ratePercent);
    }

    function getYearlyRecord(string calldata NID, uint256 taxYear) external view returns (YearlyRecord memory) {
        return yearlyRecords[taxYear][NID];
    }
}
