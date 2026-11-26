// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @title AevumFlow — x402-native invoice escrow for AI-agent payments on QDay Aevum
/// @notice Merchants issue on-chain invoices settled in tUSD8. Payers (humans or
///         AI agents) fund invoices either directly (approve + transferFrom) or
///         from a prepaid in-contract balance. The prepaid path supports a
///         gasless x402 flow: the agent signs an EIP-712 SettleAuth intent and
///         any relayer submits it, so the agent never needs tQDAY gas.
/// @dev Targets QDay Aevum testnet (chain 44005, Shanghai EVM — no TSTORE/MCOPY,
///      storage-based reentrancy guard, legacy type-0 transactions).
contract AevumFlow {
    // ---------------------------------------------------------------- errors
    error NotIssuer();
    error NotPayer();
    error ZeroAmount();
    error ZeroAddress();
    error BadStatus();
    error DeadlineTooSoon();
    error DeadlinePassed();
    error DeadlineNotReached();
    error NothingPaid();
    error InsufficientBalance();
    error BadSignature();
    error SignatureExpired();
    error NonceUsed();
    error FeeTooHigh();
    error NotOwner();
    error TokenTransferFailed();
    error PayerMismatch();
    error AmountExceedsInvoice();

    // ---------------------------------------------------------------- types
    enum Status {
        None,     // 0 unused
        Open,     // 1 awaiting payment
        Funded,   // 2 paid, funds in escrow
        Settled,  // 3 released to issuer
        Refunded, // 4 returned to payer(s)
        Canceled  // 5 voided by issuer
    }

    struct Invoice {
        uint96 amount;     // total invoice amount (tUSD8, 6 decimals)
        address issuer;    // merchant / creditor
        address payer;     // expected payer, address(0) = open to anyone
        uint64 createdAt;
        uint64 deliverBy;  // after this, refund right lapses and settlement finalizes
        bytes32 ref;       // merchant-side reference hash (order id, PO, etc.)
        Status status;
    }

    struct Receipt {
        address payer;
        uint96 amount;
        uint64 paidAt;
    }

    /// @notice EIP-712 intent signed by a prepaid agent to settle an invoice.
    struct SettleAuth {
        uint256 invoiceId;
        address payer;
        uint96 amount;
        uint256 nonce;
        uint256 deadline;
    }

    // ---------------------------------------------------------------- events
    event InvoiceCreated(uint256 indexed id, address indexed issuer, address indexed payer, uint256 amount, uint64 deliverBy, bytes32 ref);
    event InvoiceFunded(uint256 indexed id, address indexed payer, uint256 amount, uint256 totalPaid);
    event InvoiceSettled(uint256 indexed id, address indexed issuer, uint256 issuerAmount, uint256 fee);
    event InvoiceRefunded(uint256 indexed id, address indexed payer, uint256 amount);
    event InvoiceCanceled(uint256 indexed id);
    event Deposited(address indexed account, uint256 amount);
    event Funded(address indexed from, address indexed to, uint256 amount);
    event Withdrawn(address indexed account, uint256 amount);
    event FeeUpdated(uint16 feeBps);
    event RelayedSettle(uint256 indexed id, address indexed relayer, address indexed payer);

    // ---------------------------------------------------------------- storage
    bytes32 private constant _DOMAIN_TYPEHASH = keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant SETTLE_TYPEHASH = keccak256("SettleAuth(uint256 invoiceId,address payer,uint256 amount,uint256 nonce,uint256 deadline)");
    uint16 public constant FEE_CAP_BPS = 500; // hard cap: 5%
    uint64 public constant MIN_DELIVER_WINDOW = 10 minutes;

    address public immutable usd8;
    bytes32 public immutable DOMAIN_SEPARATOR;

    address public owner;
    uint16 public feeBps;
    uint256 public nextId = 1;
    uint256 public totalFees;

    mapping(uint256 => Invoice) public invoices;
    mapping(uint256 => Receipt) public receipts;
    mapping(uint256 => uint256) public paidAmount;               // invoiceId -> total funded
    mapping(uint256 => mapping(address => uint256)) public contributed; // invoiceId -> payer -> funded
    mapping(address => uint256) public balances;                 // prepaid agent balances
    mapping(address => uint256) public nonces;                   // per-payer EIP-712 nonces
    mapping(address => mapping(uint256 => bool)) public usedNonces; // replay protection

    bool private _locked;

    modifier nonReentrant() {
        require(!_locked, "reentrant");
        _locked = true;
        _;
        _locked = false;
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    // ---------------------------------------------------------------- setup
    /// @param usd8_ tUSD8 token address on Aevum Testnet
    /// @param feeBps_ protocol fee in basis points, charged on settlement
    constructor(address usd8_, uint16 feeBps_) {
        if (feeBps_ > FEE_CAP_BPS) revert FeeTooHigh();
        usd8 = usd8_;
        owner = msg.sender;
        feeBps = feeBps_;
        DOMAIN_SEPARATOR = keccak256(abi.encode(
            _DOMAIN_TYPEHASH,
            keccak256(bytes("AevumFlow")),
            keccak256(bytes("1")),
            block.chainid,
            address(this)
        ));
    }

    function setFeeBps(uint16 bps) external onlyOwner {
        if (bps > FEE_CAP_BPS) revert FeeTooHigh();
        feeBps = bps;
        emit FeeUpdated(bps);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        owner = newOwner;
    }

    // ---------------------------------------------------------------- merchant
    /// @notice Issue an invoice.
    /// @param amount total amount in tUSD8 (6 decimals)
    /// @param payer expected payer, or address(0) to allow any payer
    /// @param deliverBy timestamp after which the payer loses refund rights and
    ///        anyone may finalize settlement (escrow protection window)
    /// @param ref merchant-side reference hash (keccak of order id / PO string)
    function createInvoice(uint96 amount, address payer, uint64 deliverBy, bytes32 ref) external returns (uint256 id) {
        if (amount == 0) revert ZeroAmount();
        if (deliverBy < block.timestamp + MIN_DELIVER_WINDOW) revert DeadlineTooSoon();
        id = nextId++;
        invoices[id] = Invoice({
            amount: amount,
            issuer: msg.sender,
            payer: payer,
            createdAt: uint64(block.timestamp),
            deliverBy: deliverBy,
            ref: ref,
            status: Status.Open
        });
        emit InvoiceCreated(id, msg.sender, payer, amount, deliverBy, ref);
    }

    function cancelInvoice(uint256 id) external {
        Invoice storage inv = invoices[id];
        if (inv.issuer != msg.sender) revert NotIssuer();
        if (inv.status != Status.Open) revert BadStatus();
        inv.status = Status.Canceled;
        emit InvoiceCanceled(id);
    }

    // ---------------------------------------------------------------- payment paths
    /// @notice Pay directly with tUSD8. Caller must have approved this contract.
    function payInvoice(uint256 id, uint96 amount) external nonReentrant {
        _fund(id, msg.sender, amount, true);
    }

    /// @notice Pay from the caller's prepaid balance (deposited via deposit()).
    function payInvoiceFromBalance(uint256 id, uint96 amount) external nonReentrant {
        _fund(id, msg.sender, amount, false);
        _debit(msg.sender, amount);
    }

    /// @notice Deposit tUSD8 into the contract as prepaid payment balance.
    ///         Caller must have approved this contract for `amount`.
    function deposit(uint256 amount) external nonReentrant {
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        balances[msg.sender] += amount;
        emit Deposited(msg.sender, amount);
    }

    /// @notice Fund another party's prepaid balance (e.g. an operator topping up
    ///         an AI agent so the agent never needs tQDAY gas). Caller must have
    ///         approved this contract for `amount`.
    function depositFor(address payer, uint256 amount) external nonReentrant {
        if (payer == address(0)) revert ZeroAddress();
        if (amount == 0) revert ZeroAmount();
        _pull(msg.sender, amount);
        balances[payer] += amount;
        emit Funded(msg.sender, payer, amount);
    }

    function withdraw(uint256 amount) external nonReentrant {
        if (balances[msg.sender] < amount) revert InsufficientBalance();
        balances[msg.sender] -= amount;
        _push(msg.sender, amount);
        emit Withdrawn(msg.sender, amount);
    }

    /// @notice Gasless x402 settlement: the agent signs a SettleAuth intent and
    ///         any relayer submits this transaction, paying from the agent's
    ///         prepaid balance. Signature is single-use (nonce) and time-bound.
    function settleWithSignature(SettleAuth calldata a, uint8 v, bytes32 r, bytes32 s) external nonReentrant {
        if (block.timestamp > a.deadline) revert SignatureExpired();
        if (usedNonces[a.payer][a.nonce]) revert NonceUsed();
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            DOMAIN_SEPARATOR,
            keccak256(abi.encode(SETTLE_TYPEHASH, a.invoiceId, a.payer, a.amount, a.nonce, a.deadline))
        ));
        address recovered = ecrecover(digest, v, r, s);
        if (recovered == address(0) || recovered != a.payer) revert BadSignature();
        usedNonces[a.payer][a.nonce] = true;
        nonces[a.payer] = a.nonce + 1; // monotonic: currentNonce() always yields the next unused nonce
        _fund(a.invoiceId, a.payer, a.amount, false);
        _debit(a.payer, a.amount);
        emit RelayedSettle(a.invoiceId, msg.sender, a.payer);
    }

    // ---------------------------------------------------------------- escrow resolution
    /// @notice Release escrowed funds to the issuer. Issuer may settle any time
    ///         after funding (declares delivery); after `deliverBy` anyone may
    ///         finalize — the payer's refund window has lapsed.
    function settle(uint256 id) external nonReentrant {
        Invoice storage inv = invoices[id];
        if (inv.status != Status.Funded) revert BadStatus();
        if (msg.sender != inv.issuer && block.timestamp < inv.deliverBy) revert NotIssuer();
        _resolve(id, inv, true);
    }

    /// @notice Refund the caller's contribution while the escrow window is open
    ///         (strictly before `deliverBy`). After that, settlement is final.
    function refund(uint256 id) external nonReentrant {
        Invoice storage inv = invoices[id];
        if (inv.status != Status.Funded) revert BadStatus();
        if (block.timestamp >= inv.deliverBy) revert DeadlinePassed();
        uint256 amt = contributed[id][msg.sender];
        if (amt == 0) revert NothingPaid();
        contributed[id][msg.sender] = 0;
        paidAmount[id] -= amt;
        if (paidAmount[id] == 0) inv.status = Status.Refunded;
        _push(msg.sender, amt);
        emit InvoiceRefunded(id, msg.sender, amt);
    }

    // ---------------------------------------------------------------- internals
    function _fund(uint256 id, address payer, uint96 amount, bool pullToken) internal {
        Invoice storage inv = invoices[id];
        if (inv.status != Status.Open) revert BadStatus();
        if (amount == 0) revert ZeroAmount();
        if (inv.payer != address(0) && inv.payer != payer) revert PayerMismatch();
        if (paidAmount[id] + amount > inv.amount) revert AmountExceedsInvoice();
        if (pullToken) _pull(payer, amount);
        paidAmount[id] += amount;
        contributed[id][payer] += amount;
        receipts[id] = Receipt({payer: payer, amount: amount, paidAt: uint64(block.timestamp)});
        if (paidAmount[id] == inv.amount) inv.status = Status.Funded;
        emit InvoiceFunded(id, payer, amount, paidAmount[id]);
    }

    function _resolve(uint256 id, Invoice storage inv, bool) internal {
        uint256 gross = paidAmount[id];
        uint256 fee = (gross * feeBps) / 10_000;
        uint256 net = gross - fee;
        inv.status = Status.Settled;
        totalFees += fee;
        if (fee > 0) _push(owner, fee);
        if (net > 0) _push(inv.issuer, net);
        emit InvoiceSettled(id, inv.issuer, net, fee);
    }

    function _debit(address account, uint96 amount) internal {
        if (balances[account] < amount) revert InsufficientBalance();
        balances[account] -= amount;
    }

    function _pull(address from, uint256 amount) internal {
        (bool ok, ) = usd8.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", from, address(this), amount));
        if (!ok) revert TokenTransferFailed();
    }

    function _push(address to, uint256 amount) internal {
        (bool ok, ) = usd8.call(abi.encodeWithSignature("transfer(address,uint256)", to, amount));
        if (!ok) revert TokenTransferFailed();
    }

    // ---------------------------------------------------------------- views
    /// @notice Quote for the x402 402-response: remaining amount and fee split.
    function quote(uint256 id) external view returns (uint256 remaining, uint256 fee, uint256 issuerReceives) {
        Invoice storage inv = invoices[id];
        remaining = inv.amount - paidAmount[id];
        fee = (remaining * feeBps) / 10_000;
        issuerReceives = remaining - fee;
    }

    function statusOf(uint256 id) external view returns (Status) {
        return invoices[id].status;
    }

    function receiptOf(uint256 id) external view returns (Receipt memory) {
        return receipts[id];
    }

    function currentNonce(address payer) external view returns (uint256) {
        return nonces[payer];
    }

    /// @notice EIP-712 digest an agent must sign to authorize settlement.
    function settleDigest(uint256 invoiceId, address payer, uint96 amount, uint256 nonce, uint256 deadline)
        external view returns (bytes32)
    {
        return keccak256(abi.encodePacked(
            "\x19\x01",
            DOMAIN_SEPARATOR,
            keccak256(abi.encode(SETTLE_TYPEHASH, invoiceId, payer, amount, nonce, deadline))
        ));
    }
}
