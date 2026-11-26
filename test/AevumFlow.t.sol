// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import "forge-std/Test.sol";
import {AevumFlow} from "../src/AevumFlow.sol";
import {MockUSD8} from "../src/MockUSD8.sol";

contract AevumFlowTest is Test {
    MockUSD8 internal usd;
    AevumFlow internal flow;

    uint256 internal constant ISSUER_KEY = 0xA11CE;
    uint256 internal constant AGENT_KEY = 0xB0B;
    address internal issuer;
    address internal agent; // prepaid AI-agent wallet
    address internal stranger = makeAddr("stranger");

    uint256 internal constant AMOUNT = 500e6; // 500 tUSD8

    function setUp() public {
        issuer = vm.addr(ISSUER_KEY);
        agent = vm.addr(AGENT_KEY);
        usd = new MockUSD8();
        flow = new AevumFlow(address(usd), 100); // 1% fee
        usd.mint(agent, 10_000e6);
        usd.mint(stranger, 10_000e6);
        // agent deposits prepaid balance
        vm.startPrank(agent);
        usd.approve(address(flow), type(uint256).max);
        flow.deposit(2_000e6);
        vm.stopPrank();
    }

    function test_DepositFor_FundsAnotherParty() public {
        vm.prank(stranger);
        usd.approve(address(flow), type(uint256).max);
        vm.expectEmit(true, true, false, true, address(flow));
        emit AevumFlow.Funded(stranger, agent, 1_000e6);
        vm.prank(stranger);
        flow.depositFor(agent, 1_000e6);
        assertEq(flow.balances(agent), 3_000e6);
        assertEq(usd.balanceOf(address(flow)), 3_000e6);
    }

    function test_DepositFor_RevertsOnZeroAddress() public {
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.ZeroAddress.selector);
        flow.depositFor(address(0), 1);
    }

    function _create(uint64 deliverIn) internal returns (uint256 id) {
        vm.prank(issuer);
        id = flow.createInvoice(uint96(AMOUNT), agent, uint64(block.timestamp + deliverIn), keccak256("ORDER-1"));
    }

    function _sign(uint256 pk, uint256 id, address payer, uint96 amt, uint256 nonce, uint256 deadline)
        internal view returns (AevumFlow.SettleAuth memory a, uint8 v, bytes32 r, bytes32 s)
    {
        a = AevumFlow.SettleAuth({invoiceId: id, payer: payer, amount: amt, nonce: nonce, deadline: deadline});
        bytes32 digest = keccak256(abi.encodePacked(
            "\x19\x01",
            flow.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(
                flow.SETTLE_TYPEHASH(), id, payer, amt, nonce, deadline
            ))
        ));
        (v, r, s) = vm.sign(pk, digest);
    }

    // ------------------------------------------------------------ happy paths
    function test_directPay_then_issuerSettle() public {
        uint256 id = _create(1 days);
        vm.startPrank(agent);
        usd.approve(address(flow), AMOUNT);
        flow.payInvoice(id, uint96(AMOUNT));
        vm.stopPrank();
        assertEq(flow.paidAmount(id), AMOUNT);
        assertEq(uint8(flow.statusOf(id)), uint8(AevumFlow.Status.Funded));

        uint256 before = usd.balanceOf(issuer);
        vm.prank(issuer);
        flow.settle(id);
        // 1% fee on 500 = 5, issuer gets 495
        assertEq(usd.balanceOf(issuer) - before, 495e6);
        assertEq(usd.balanceOf(flow.owner()), 5e6);
        assertEq(uint8(flow.statusOf(id)), uint8(AevumFlow.Status.Settled));
    }

    function test_payFromBalance() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        assertEq(flow.balances(agent), 1_500e6);
        assertEq(usd.balanceOf(address(flow)), 2_000e6); // still held in escrow

        vm.prank(issuer);
        flow.settle(id);
        assertEq(usd.balanceOf(address(flow)), 1_500e6); // 500 released
    }

    function test_gasless_relayedSettle() public {
        uint256 id = _create(1 days);
        (AevumFlow.SettleAuth memory a, uint8 v, bytes32 r, bytes32 s) =
            _sign(AGENT_KEY, id, agent, uint96(AMOUNT), 0, block.timestamp + 1 hours);

        // stranger relays and pays gas; agent pays nothing but a signature
        vm.prank(stranger);
        flow.settleWithSignature(a, v, r, s);

        assertEq(flow.balances(agent), 1_500e6);
        assertEq(flow.paidAmount(id), AMOUNT);
        // nonce consumed — replay must fail
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.NonceUsed.selector);
        flow.settleWithSignature(a, v, r, s);
    }

    function test_nonceProgression_twoConsecutiveRelayedSettles() public {
        uint256 id1 = _create(1 days);
        uint256 id2 = _create(1 days);
        (AevumFlow.SettleAuth memory a1, uint8 v1, bytes32 r1, bytes32 s1) =
            _sign(AGENT_KEY, id1, agent, uint96(AMOUNT), 0, block.timestamp + 1 hours);
        vm.prank(stranger);
        flow.settleWithSignature(a1, v1, r1, s1);
        // currentNonce advanced — the next suggested nonce is 1, not 0
        assertEq(flow.currentNonce(agent), 1);
        (AevumFlow.SettleAuth memory a2, uint8 v2, bytes32 r2, bytes32 s2) =
            _sign(AGENT_KEY, id2, agent, uint96(AMOUNT), 1, block.timestamp + 1 hours);
        vm.prank(stranger);
        flow.settleWithSignature(a2, v2, r2, s2);
        assertEq(flow.currentNonce(agent), 2);
        assertEq(flow.paidAmount(id2), AMOUNT);
    }

    function test_refund_beforeDeadline() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        vm.prank(agent);
        flow.refund(id);
        // refund pushes tokens back to the payer wallet (not the prepaid balance)
        assertEq(flow.balances(agent), 1_500e6);
        assertEq(usd.balanceOf(agent), 8_500e6);
        assertEq(uint8(flow.statusOf(id)), uint8(AevumFlow.Status.Refunded));
    }

    function test_anyoneSettles_afterDeadline() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        vm.warp(block.timestamp + 2 days);
        vm.prank(stranger); // not the issuer
        flow.settle(id);
        assertEq(uint8(flow.statusOf(id)), uint8(AevumFlow.Status.Settled));
    }

    function test_partialPayments_fillInvoice() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, 200e6);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, 300e6);
        assertEq(flow.paidAmount(id), AMOUNT);
        assertEq(uint8(flow.statusOf(id)), uint8(AevumFlow.Status.Funded));
    }

    function test_openInvoice_anyPayer() public {
        vm.prank(issuer);
        uint256 id = flow.createInvoice(uint96(AMOUNT), address(0), uint64(block.timestamp + 1 days), bytes32(0));
        vm.prank(stranger);
        usd.approve(address(flow), AMOUNT);
        vm.prank(stranger);
        flow.payInvoice(id, uint96(AMOUNT));
        assertEq(flow.paidAmount(id), AMOUNT);
    }

    // ------------------------------------------------------------ reverts
    function test_revert_payerMismatch() public {
        vm.prank(issuer);
        uint256 id = flow.createInvoice(uint96(AMOUNT), agent, uint64(block.timestamp + 1 days), bytes32(0));
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.PayerMismatch.selector);
        flow.payInvoiceFromBalance(id, 100e6);
    }

    function test_revert_overpay() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        vm.expectRevert(AevumFlow.AmountExceedsInvoice.selector);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT + 1));
    }

    function test_revert_refund_afterDeadline() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        vm.warp(block.timestamp + 2 days);
        vm.prank(agent);
        vm.expectRevert(AevumFlow.DeadlinePassed.selector);
        flow.refund(id);
    }

    function test_revert_settle_beforeDeadline_byStranger() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.NotIssuer.selector);
        flow.settle(id);
    }

    function test_revert_badSignature() public {
        uint256 id = _create(1 days);
        // signed by the wrong key
        (AevumFlow.SettleAuth memory a, uint8 v, bytes32 r, bytes32 s) =
            _sign(ISSUER_KEY, id, agent, uint96(AMOUNT), 0, block.timestamp + 1 hours);
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.BadSignature.selector);
        flow.settleWithSignature(a, v, r, s);
    }

    function test_revert_expiredSignature() public {
        uint256 id = _create(1 days);
        (AevumFlow.SettleAuth memory a, uint8 v, bytes32 r, bytes32 s) =
            _sign(AGENT_KEY, id, agent, uint96(AMOUNT), 0, block.timestamp + 10);
        vm.warp(block.timestamp + 20);
        vm.prank(stranger);
        vm.expectRevert(AevumFlow.SignatureExpired.selector);
        flow.settleWithSignature(a, v, r, s);
    }

    function test_revert_deadlineTooSoon() public {
        vm.prank(issuer);
        vm.expectRevert(AevumFlow.DeadlineTooSoon.selector);
        flow.createInvoice(uint96(AMOUNT), agent, uint64(block.timestamp + 1 minutes), bytes32(0));
    }

    function test_revert_cancel_afterFunded() public {
        uint256 id = _create(1 days);
        vm.prank(agent);
        flow.payInvoiceFromBalance(id, uint96(AMOUNT));
        vm.prank(issuer);
        vm.expectRevert(AevumFlow.BadStatus.selector);
        flow.cancelInvoice(id);
    }

    function test_revert_feeCap() public {
        vm.expectRevert(AevumFlow.FeeTooHigh.selector);
        new AevumFlow(address(usd), 501);
    }

    function test_withdraw_prepaid() public {
        vm.prank(agent);
        flow.withdraw(500e6);
        assertEq(flow.balances(agent), 1_500e6);
        assertEq(usd.balanceOf(agent), 8_500e6);
    }
}
