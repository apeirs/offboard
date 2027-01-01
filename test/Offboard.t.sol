// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Vm, console} from "forge-std/Test.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {ISafe} from "../src/ISafe.sol";
import {OffboardModule} from "../src/OffboardModule.sol";
import {OffboardReactive} from "../src/OffboardReactive.sol";
import {MockCallbackProxy} from "./mocks/MockCallbackProxy.sol";
import {SafeKit, ISafeFull} from "./utils/SafeKit.sol";

/// @notice Home Safe on "Ethereum Sepolia", destination Safes on "Base Sepolia" (1.4.1) and "Unichain Sepolia"
///         (1.3.0). Real Safe code; the Reactive system contract and callback proxies are mocks. One EVM.
abstract contract OffboardTest is SafeKit {
    uint256 internal constant ETH = 11155111;
    uint256 internal constant BASE = 84532;
    uint256 internal constant UNI = 1301;

    address internal alice;
    address internal bob;
    address internal carol;
    address internal dave;
    address[] internal team;

    ISafeFull internal home;
    ISafeFull internal safeB;
    ISafeFull internal safeU;
    OffboardModule internal modB;
    OffboardModule internal modU;
    OffboardReactive internal rx;

    /// @dev Which Safe version the home Safe runs (decides how RemovedOwner is encoded).
    function _homeIs141() internal pure virtual returns (bool);

    function setUp() public {
        _installSystem();
        _deploySingletons();
        alice = _signer("alice");
        bob = _signer("bob");
        carol = _signer("carol");
        dave = _signer("dave");
        team = [alice, bob, carol, dave];
        proxyOf[BASE] = new MockCallbackProxy();
        proxyOf[UNI] = new MockCallbackProxy();

        home = _newSafe(_homeIs141(), team, 2);
        safeB = _newSafe(true, team, 2);
        safeU = _newSafe(false, team, 2);

        rx = new OffboardReactive(ETH, address(home));
        modB = _attach(BASE, safeB, 2);
        modU = _attach(UNI, safeU, 2);
    }

    // ------------------------------------------------------------ helpers

    function _attach(uint256 chainId_, ISafeFull safe_, uint256 floor_) internal returns (OffboardModule m_) {
        m_ = new OffboardModule(IPayable(payable(address(proxyOf[chainId_]))), address(rx), safe_);
        _safeTx(safe_, address(safe_), abi.encodeCall(ISafeFull.enableModule, (address(m_))));
        if (floor_ != 0) _safeTx(safe_, address(m_), abi.encodeCall(OffboardModule.setFloor, (floor_)));
        rx.addDestination(chainId_, address(m_));
    }

    /// @dev A fresh Safe with its own module, outside the reactive contract's destination list.
    function _single(address[] memory owners_, uint256 threshold_, uint256 floor_)
        internal
        returns (ISafeFull s_, OffboardModule m_)
    {
        s_ = _newSafe(true, owners_, threshold_);
        m_ = _attach(BASE, s_, floor_);
    }

    function _homeRemoves(address who_) internal returns (Vm.Log[] memory logs_) {
        vm.recordLogs();
        _removeOwner(home, who_, home.getThreshold());
        logs_ = vm.getRecordedLogs();
    }

    function _call(OffboardModule m_, bytes32 id_, address who_) internal returns (bool ok_) {
        bytes memory payload = abi.encodeCall(OffboardModule.offboard, (address(0), id_, who_));
        (ok_,) = proxyOf[BASE].deliver(address(m_), address(rx), rx.CALLBACK_GAS(), payload);
    }

    function _find(Vm.Log[] memory logs_, bytes32 topic0_) internal pure returns (Vm.Log memory) {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].topics[0] == topic0_) return logs_[i];
        }
        revert("log not found");
    }

    function _react(IReactive.LogRecord memory r_) internal {
        vm.prank(SYSTEM_ADDR);
        rx.react(r_);
    }

    // ------------------------------------------------------------ end to end

    /// Signed removal on the home Safe -> its log -> react() -> callbacks -> gone on both destination Safes.
    function test_e2e_homeRemovalPropagates() public {
        Vm.Log[] memory logs = _homeRemoves(carol);
        Vm.Log memory log = _find(logs, keccak256("RemovedOwner(address)"));
        assertEq(log.topics.length, _homeIs141() ? 2 : 1, "encoding under test");
        assertEq(log.data.length, _homeIs141() ? 0 : 32, "encoding under test");

        assertEq(_deliver(address(rx), ETH, logs), 1, "one matching log");
        assertEq(sys.requestCount(), 2);
        assertTrue(safeB.isOwner(carol) && safeU.isOwner(carol), "not yet");
        assertEq(_relay(), 0);

        assertFalse(home.isOwner(carol));
        assertFalse(safeB.isOwner(carol));
        assertFalse(safeU.isOwner(carol));
        assertEq(safeB.getOwners().length, 3);
        assertEq(safeB.getThreshold(), 2, "threshold untouched");
        // Both Safes still work with the signers left.
        _addOwner(safeB, _signer("erin"));
        _addOwner(safeU, _signer("erin"));
    }

    /// swapOwner at home also emits RemovedOwner. The old key goes; the new one is NOT added.
    function test_e2e_swapAtHomeOnlyRemoves() public {
        address erin = _signer("erin");
        vm.recordLogs();
        _safeTx(home, address(home), abi.encodeCall(ISafeFull.swapOwner, (_prevOf(home, bob), bob, erin)));
        _deliver(address(rx), ETH, vm.getRecordedLogs());
        assertEq(_relay(), 0);
        assertFalse(safeB.isOwner(bob));
        assertFalse(safeB.isOwner(erin));
        assertEq(safeB.getOwners().length, 3);
    }

    /// The first destination's callback reverts outright: the second still goes through.
    function test_e2e_oneFailingDestinationDoesNotBlockTheOther() public {
        vm.mockCallRevert(address(modB), abi.encodeWithSelector(OffboardModule.offboard.selector), "down");
        _deliver(address(rx), ETH, _homeRemoves(carol));
        assertEq(_relay(), 1, "first destination fails");
        assertTrue(safeB.isOwner(carol));
        assertFalse(safeU.isOwner(carol));
    }

    // ------------------------------------------------------------ reactive contract

    function test_react_duplicateLogRequestsOnce() public {
        Vm.Log memory log = _find(_homeRemoves(carol), keccak256("RemovedOwner(address)"));
        IReactive.LogRecord memory r = _record(ETH, log, 7, 3);
        _react(r);
        _react(r);
        assertEq(sys.requestCount(), 2, "two destinations, once each");
    }

    function test_react_ignoresUnrelatedLogs() public {
        Vm.Log memory log = _find(_homeRemoves(carol), keccak256("RemovedOwner(address)"));
        IReactive.LogRecord memory r = _record(ETH, log, 7, 3);
        r.contractAddress = address(safeB); // another Safe
        _react(r);
        r = _record(BASE, log, 7, 3); // same address, another chain
        _react(r);
        r = _record(ETH, log, 7, 3);
        r.topic0 = uint256(keccak256("AddedOwner(address)"));
        _react(r);
        r = _record(ETH, log, 7, 3);
        r.opCode = 3; // neither known encoding
        _react(r);
        r = _record(ETH, log, 7, 3);
        r.opCode = 1;
        r.data = abi.encode(uint256(uint160(carol)) | (1 << 200)); // not an address
        _react(r);
        assertEq(sys.requestCount(), 0);
    }

    function test_react_onlySystem() public {
        IReactive.LogRecord memory r;
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        rx.react(r);
    }

    function test_destinations_ownerOnlyAndDeduplicated() public {
        vm.expectRevert(OffboardReactive.BadConfig.selector);
        rx.addDestination(BASE, address(modB));
        rx.removeDestination(BASE, address(modB));
        assertEq(rx.destinations().length, 1);
        rx.setOwner(address(0));
        vm.expectRevert(OffboardReactive.NotOwner.selector);
        rx.addDestination(BASE, address(modB));
        vm.expectRevert(OffboardReactive.NotOwner.selector);
        rx.removeDestination(UNI, address(modU));
    }

    // ------------------------------------------------------------ module: who may call

    function test_forgedCallback_reverts() public {
        // not the proxy, even when naming the right reactive contract
        vm.expectRevert(
            abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxyOf[BASE]))
        );
        modB.offboard(address(rx), bytes32("x"), carol);

        // the real proxy, delivering for somebody else's reactive contract
        address evil = makeAddr("evil reactive");
        vm.prank(address(proxyOf[BASE]));
        vm.expectRevert(abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, evil, address(rx)));
        modB.offboard(evil, bytes32("x"), carol);
        // same thing through the proxy, with the payload claiming to be ours: the proxy overwrites the claim
        bytes memory payload = abi.encodeCall(OffboardModule.offboard, (address(rx), bytes32("x"), carol));
        (bool ok,) = proxyOf[BASE].deliver(address(modB), evil, 600_000, payload);
        assertFalse(ok);
        assertTrue(safeB.isOwner(carol));
    }

    function test_setFloor_onlySafe() public {
        vm.expectRevert(OffboardModule.OnlySafe.selector);
        modB.setFloor(1);
        vm.prank(address(proxyOf[BASE]));
        vm.expectRevert(OffboardModule.OnlySafe.selector);
        modB.setFloor(1);
        assertEq(modB.floor(), 2);
    }

    // ------------------------------------------------------------ module: outcomes

    /// 3-of-3 with floor 2: the threshold has to come down with the owner count, to 2-of-2.
    function test_thresholdFollowsOwnerCount() public {
        address[] memory o = new address[](3);
        (o[0], o[1], o[2]) = (alice, bob, carol);
        (ISafeFull s, OffboardModule m) = _single(o, 3, 2);
        vm.expectEmit(address(m));
        emit OffboardModule.Removed("1", bob, 2, 2);
        assertTrue(_call(m, "1", bob));
        assertEq(s.getThreshold(), 2);
        assertEq(s.getOwners().length, 2);

        // the next one would go below the floor: nothing changes
        vm.expectEmit(address(m));
        emit OffboardModule.BlockedByFloor("2", carol, 2, 2);
        assertTrue(_call(m, "2", carol));
        assertEq(s.getThreshold(), 2);
        assertTrue(s.isOwner(carol));
    }

    function test_lastOwnerStays() public {
        address[] memory o = new address[](1);
        o[0] = alice;
        (ISafeFull s, OffboardModule m) = _single(o, 1, 1);
        vm.expectEmit(address(m));
        emit OffboardModule.BlockedByFloor("1", alice, 1, 1);
        assertTrue(_call(m, "1", alice));
        assertTrue(s.isOwner(alice));
    }

    function test_unconfiguredFloorBlocksEverything() public {
        (ISafeFull s, OffboardModule m) = _single(team, 2, 0);
        vm.expectEmit(address(m));
        emit OffboardModule.BlockedByFloor("1", alice, 4, 0);
        assertTrue(_call(m, "1", alice));
        assertTrue(s.isOwner(alice));
    }

    function test_absentSentinelAndZero_areAlreadyGone() public {
        address[3] memory who = [makeAddr("stranger"), SENTINEL, address(0)];
        for (uint256 i; i < 3; ++i) {
            vm.expectEmit(address(modB));
            emit OffboardModule.AlreadyGone(bytes32(i), who[i]);
            assertTrue(_call(modB, bytes32(i), who[i]));
        }
        assertEq(safeB.getOwners().length, 4);
    }

    /// The same origin event twice: the second delivery does nothing, even if the signer was re-added in between.
    function test_replayAfterReAdd_keepsSigner() public {
        assertTrue(_call(modB, "1", carol));
        assertFalse(safeB.isOwner(carol));
        _addOwner(safeB, carol);
        vm.expectEmit(address(modB));
        emit OffboardModule.Replayed("1", carol);
        assertTrue(_call(modB, "1", carol));
        assertTrue(safeB.isOwner(carol), "re-added signer stays");

        // A new removal at home is a new event and does remove them.
        assertTrue(_call(modB, "2", carol));
        assertFalse(safeB.isOwner(carol));
    }

    /// The documented limit: a FIRST delivery that arrives after a remove + re-add here still removes the signer.
    function test_limit_lateFirstDeliveryRemovesReAddedSigner() public {
        _removeOwner(safeB, carol, 2);
        _addOwner(safeB, carol);
        assertTrue(_call(modB, "1", carol));
        assertFalse(safeB.isOwner(carol));
    }

    /// Module not enabled: visible, not reverting, and not settled, so a later delivery works.
    function test_safeRefuses_thenLaterDeliveryWorks() public {
        _safeTx(safeB, address(safeB), abi.encodeCall(ISafeFull.disableModule, (SENTINEL, address(modB))));
        vm.expectEmit(address(modB));
        emit OffboardModule.SafeRefused("1", carol);
        assertTrue(_call(modB, "1", carol));
        assertFalse(modB.handled("1"));
        assertTrue(safeB.isOwner(carol));

        _safeTx(safeB, address(safeB), abi.encodeCall(ISafeFull.enableModule, (address(modB))));
        assertTrue(_call(modB, "1", carol));
        assertFalse(safeB.isOwner(carol));
    }

    // ------------------------------------------------------------ module: properties

    /// Any sequence of callbacks: owners only ever leave, the floor holds, the threshold is reachable, and the
    /// Safe's ether and module list are untouched.
    function testFuzz_onlyRemoves_neverBelowFloor(uint8 n_, uint8 threshold_, uint8 floor_, uint256 seed_) public {
        uint256 n = bound(n_, 1, 8);
        uint256 threshold = bound(threshold_, 1, n);
        uint256 min = bound(floor_, 1, n);
        address[] memory o = new address[](n);
        for (uint256 i; i < n; ++i) {
            o[i] = _signer(string.concat("s", vm.toString(i)));
        }
        (ISafeFull s, OffboardModule m) = _single(o, threshold, min);
        vm.deal(address(s), 1 ether);

        uint256 count = n;
        for (uint256 i; i < 10; ++i) {
            address who = o[uint256(keccak256(abi.encode(seed_, i))) % n];
            bool was = s.isOwner(who);
            uint256 tBefore = s.getThreshold();
            assertTrue(_call(m, bytes32(i), who), "never reverts");
            uint256 nowCount = s.getOwners().length;
            if (was && count > min) assertEq(nowCount, count - 1, "allowed removal happens");
            else assertEq(nowCount, count, "nothing else changes");
            count = nowCount;
            assertGe(count, min);
            assertLe(s.getThreshold(), count, "Safe stays usable");
            if (s.getThreshold() != tBefore) {
                assertLt(s.getThreshold(), tBefore);
                assertGe(s.getThreshold(), min, "never lowered below the floor");
            }
        }
        assertEq(address(s).balance, 1 ether);
    }

    /// Worst case: last of 50 owners, cold storage, threshold lowered too. Must fit the requested callback gas.
    function test_gasOffboard50Owners() public {
        address[] memory o = new address[](50);
        for (uint256 i; i < 50; ++i) {
            o[i] = _signer(string.concat("g", vm.toString(i)));
        }
        (ISafeFull s, OffboardModule m) = _single(o, 50, 1);
        vm.cool(address(s));
        vm.cool(address(m));
        vm.cool(singleton141);
        bytes memory payload = abi.encodeCall(OffboardModule.offboard, (address(0), "1", o[49]));
        (bool ok, uint256 used) = proxyOf[BASE].deliver(address(m), address(rx), rx.CALLBACK_GAS(), payload);
        assertTrue(ok);
        assertFalse(s.isOwner(o[49]));
        assertEq(s.getThreshold(), 49);
        console.log("offboard, 50 owners: gas %d of %d", used, rx.CALLBACK_GAS());
    }
}

contract OffboardHome130Test is OffboardTest {
    function _homeIs141() internal pure override returns (bool) {
        return false;
    }
}

contract OffboardHome141Test is OffboardTest {
    function _homeIs141() internal pure override returns (bool) {
        return true;
    }
}
