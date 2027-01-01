// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm, console} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {ISafe} from "../src/ISafe.sol";
import {OffboardModule} from "../src/OffboardModule.sol";
import {OffboardReactive} from "../src/OffboardReactive.sol";
import {MockCallbackProxy} from "./mocks/MockCallbackProxy.sol";
import {MockSystem} from "./mocks/MockSystem.sol";
import {SafeKit, ISafeFull} from "./utils/SafeKit.sol";

interface IModules {
    function isModuleEnabled(address module) external view returns (bool);
}

/// @notice Random actions on one home Safe and two real destination Safes (1.4.1 and 1.3.0). Every callback goes
///         through `_callback`, which compares the whole Safe before and after.
contract OffboardHandler is SafeKit {
    uint256 internal constant ETH = 11155111;
    uint256 internal constant BASE = 84532;
    uint256 internal constant UNI = 1301;
    uint256 internal constant POOL = 8;

    /// @dev Safe storage layout, the same in 1.3.0 and 1.4.1: owners 2, ownerCount 3, threshold 4.
    uint256 internal constant OWNERS_SLOT = 2;

    bytes32 internal constant REMOVED = keccak256("Removed(bytes32,address,uint256,uint256)");
    bytes32 internal constant GONE = keccak256("AlreadyGone(bytes32,address)");
    bytes32 internal constant BLOCKED = keccak256("BlockedByFloor(bytes32,address,uint256,uint256)");
    bytes32 internal constant REFUSED = keccak256("SafeRefused(bytes32,address)");
    bytes32 internal constant REPLAYED = keccak256("Replayed(bytes32,address)");

    address[] internal pool;
    ISafeFull public home;
    ISafeFull[2] public safes;
    OffboardModule[2] public mods;
    uint256[2] internal chains = [BASE, UNI];
    OffboardReactive public rx;

    IReactive.LogRecord[] internal homeLogs;
    mapping(address module => mapping(bytes32 id => uint256)) internal settled;
    mapping(bytes32 topic => uint256) internal outcomes;
    uint256 public thresholdLowered;
    uint256 public forgedTried;
    uint256 public duplicateLogs;

    struct State {
        address[] owners;
        uint256 threshold;
        uint256 floor;
        uint256 nonce;
        bool enabled;
        bool handled;
    }

    constructor(bool home141_) {
        _installSystem();
        _deploySingletons();
        for (uint256 i; i < POOL; ++i) {
            pool.push(_signer(string.concat("pool", vm.toString(i))));
        }
        address[] memory o = new address[](6);
        for (uint256 i; i < 6; ++i) {
            o[i] = pool[i];
        }
        home = _newSafe(home141_, o, 1);
        rx = new OffboardReactive(ETH, address(home));
        for (uint256 i; i < 2; ++i) {
            proxyOf[chains[i]] = new MockCallbackProxy();
            safes[i] = _newSafe(i == 0, o, 2 + 2 * i);
            mods[i] = new OffboardModule(IPayable(payable(address(proxyOf[chains[i]]))), address(rx), safes[i]);
            _safeTx(safes[i], address(safes[i]), abi.encodeCall(ISafeFull.enableModule, (address(mods[i]))));
            _safeTx(safes[i], address(mods[i]), abi.encodeCall(OffboardModule.setFloor, (2)));
            rx.addDestination(chains[i], address(mods[i]));
            vm.deal(address(safes[i]), 1 ether);
            vm.deal(address(mods[i]), 1 ether);
        }
    }

    // ------------------------------------------------------------ home Safe

    function homeRemove(uint256 seed_) public {
        address[] memory o = home.getOwners();
        if (o.length == 1) return;
        vm.recordLogs();
        _removeOwner(home, o[seed_ % o.length], 1);
        _feed(vm.getRecordedLogs());
    }

    function homeSwap(uint256 seed_, uint256 seed2_) public {
        address[] memory o = home.getOwners();
        address out = o[seed_ % o.length];
        address in_ = pool[seed2_ % POOL];
        if (home.isOwner(in_)) return;
        vm.recordLogs();
        _safeTx(home, address(home), abi.encodeCall(ISafeFull.swapOwner, (_prevOf(home, out), out, in_)));
        _feed(vm.getRecordedLogs());
    }

    function homeAdd(uint256 seed_) public {
        address a = pool[seed_ % POOL];
        if (home.isOwner(a)) return;
        vm.recordLogs();
        _addOwner(home, a);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 before = sys.requestCount();
        _deliver(address(rx), ETH, logs);
        assertEq(sys.requestCount(), before, "an addition requests nothing");
    }

    /// @dev The network hands the same home log to react() again.
    function homeLogAgain(uint256 seed_) public {
        if (homeLogs.length == 0) return;
        uint256 before = sys.requestCount();
        vm.prank(SYSTEM_ADDR);
        rx.react(homeLogs[seed_ % homeLogs.length]);
        assertEq(sys.requestCount(), before, "a repeated log requests nothing");
        ++duplicateLogs;
    }

    function _feed(Vm.Log[] memory logs_) private {
        uint256 txHash = uint256(keccak256(abi.encode("home", ++txNonce)));
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].topics[0] != keccak256("RemovedOwner(address)")) continue;
            IReactive.LogRecord memory r = _record(ETH, logs_[i], txHash, i);
            homeLogs.push(r);
            uint256 before = sys.requestCount();
            vm.prank(SYSTEM_ADDR);
            rx.react(r);
            assertEq(sys.requestCount(), before + 2, "one request per destination");
        }
    }

    // ------------------------------------------------------------ callbacks

    /// @dev Any request made so far: out of order, late, repeated or never.
    function deliverRequest(uint256 seed_) public {
        uint256 n = sys.requestCount();
        if (n == 0) return;
        MockSystem.Req memory r = sys.request(seed_ % n);
        uint256 k = r.chainId == BASE ? 0 : 1;
        assertEq(r.recipient, address(mods[k]));
        _callback(k, r.payload);
    }

    /// @dev Worst case, a compromised callback path: any event id, any address.
    ///      Half the ids are new, half come from a small set and so repeat.
    function anyCallback(uint256 seed_, uint256 who_, uint256 id_) public {
        address[4] memory odd = [address(0), SENTINEL, address(safes[seed_ % 2]), address(mods[seed_ % 2])];
        address[] memory o = safes[seed_ % 2].getOwners();
        address who = o[(who_ >> 8) % o.length]; // two times in three a current owner
        if (who_ % 3 == 0) {
            who_ = (who_ >> 8) % (POOL + 4);
            who = who_ < POOL ? pool[who_] : odd[who_ - POOL];
        }
        _callback(
            seed_ % 2,
            abi.encodeCall(OffboardModule.offboard, (address(0), bytes32(id_ % 2 == 0 ? id_ : id_ % 64), who))
        );
    }

    function forgedCallback(uint256 seed_, uint256 who_, address from_) public {
        uint256 k = seed_ % 2;
        MockCallbackProxy proxy = proxyOf[chains[k]];
        if (from_ == address(proxy) || from_ == address(rx)) return;
        bytes memory payload =
            abi.encodeCall(OffboardModule.offboard, (address(rx), keccak256(abi.encode(who_)), pool[who_ % POOL]));
        bytes32 before = _hash(k);
        vm.recordLogs();
        vm.prank(from_);
        (bool ok,) = address(mods[k]).call(payload);
        assertFalse(ok, "wrong caller");
        vm.prank(address(rx));
        (ok,) = address(mods[k]).call(payload);
        assertFalse(ok, "the reactive contract itself is not the proxy");
        assertEq(vm.getRecordedLogs().length, 0);
        (ok,) = proxy.deliver(address(mods[k]), from_, rx.CALLBACK_GAS(), payload);
        assertFalse(ok, "wrong reactive contract");
        assertEq(_hash(k), before);
        ++forgedTried;
    }

    /// @dev Everything else a stranger can call.
    function stranger(uint256 seed_, address from_, uint256 x_) public {
        uint256 k = seed_ % 2;
        if (from_ == address(proxyOf[chains[k]]) || from_ == address(safes[k])) return;
        if (from_ == address(this) || from_ == SYSTEM_ADDR) return;
        bytes32 before = _hash(k);
        uint256 ethBefore = address(mods[k]).balance;
        vm.startPrank(from_);
        _mustFail(address(mods[k]), abi.encodeCall(OffboardModule.setFloor, (x_)));
        _mustFail(address(mods[k]), abi.encodeWithSignature("pay(uint256)", x_));
        _mustFail(address(rx), abi.encodeWithSignature("pay(uint256)", x_));
        _mustFail(address(rx), abi.encodeCall(OffboardReactive.setOwner, (from_)));
        _mustFail(address(rx), abi.encodeCall(OffboardReactive.addDestination, (1, from_)));
        _mustFail(address(rx), abi.encodeCall(OffboardReactive.removeDestination, (chains[k], address(mods[k]))));
        mods[k].coverDebt(); // open to all, moves nothing without a debt
        rx.coverDebt();
        vm.stopPrank();
        assertEq(address(mods[k]).balance, ethBefore);
        assertEq(rx.destinations().length, 2);
        assertEq(rx.owner(), address(this));
        assertEq(_hash(k), before);
    }

    function _mustFail(address to_, bytes memory data_) private {
        (bool ok,) = to_.call(data_);
        assertFalse(ok, "stranger got in");
    }

    // ------------------------------------------------------------ destination Safes acting on their own

    function destAdd(uint256 k_, uint256 seed_) public {
        ISafeFull s = safes[k_ % 2];
        for (uint256 i; i < 3; ++i) {
            address a = pool[(seed_ >> (8 * i)) % POOL];
            if (!s.isOwner(a)) _addOwner(s, a);
        }
    }

    function destRemove(uint256 k_, uint256 seed_, uint256 t_) public {
        ISafeFull s = safes[k_ % 2];
        address[] memory o = s.getOwners();
        if (o.length > 1) _removeOwner(s, o[seed_ % o.length], 1 + t_ % (o.length - 1));
    }

    function destSwap(uint256 k_, uint256 seed_, uint256 seed2_) public {
        ISafeFull s = safes[k_ % 2];
        address[] memory o = s.getOwners();
        address out = o[seed_ % o.length];
        address in_ = pool[seed2_ % POOL];
        if (s.isOwner(in_)) return;
        _safeTx(s, address(s), abi.encodeCall(ISafeFull.swapOwner, (_prevOf(s, out), out, in_)));
    }

    function destThreshold(uint256 k_, uint256 t_) public {
        ISafeFull s = safes[k_ % 2];
        t_ = 1 + t_ % s.getOwners().length;
        _safeTx(s, address(s), abi.encodeWithSignature("changeThreshold(uint256)", t_));
    }

    function destFloor(uint256 k_, uint256 floor_) public {
        k_ %= 2;
        _safeTx(safes[k_], address(mods[k_]), abi.encodeCall(OffboardModule.setFloor, (floor_ % 6)));
    }

    /// @dev Disables one time in four, so that most callbacks find the module enabled.
    function destToggleModule(uint256 k_, uint256 seed_) public {
        k_ %= 2;
        if (_enabled(k_) && seed_ % 4 != 0) return;
        ISafeFull s = safes[k_];
        _safeTx(
            s,
            address(s),
            _enabled(k_)
                ? abi.encodeCall(ISafeFull.disableModule, (SENTINEL, address(mods[k_])))
                : abi.encodeCall(ISafeFull.enableModule, (address(mods[k_])))
        );
    }

    // ------------------------------------------------------------ the checks

    function _callback(uint256 k_, bytes memory payload_) private {
        OffboardModule m = mods[k_];
        (bytes32 id, address who) = _args(payload_);
        State memory a = _state(k_, id);
        address prev = _prevOf(safes[k_], who);
        bool was = safes[k_].isOwner(who);
        uint64 gasLimit = rx.CALLBACK_GAS();

        vm.recordLogs();
        vm.startStateDiffRecording();
        (bool ok,) = proxyOf[chains[k_]].deliver(address(m), address(rx), gasLimit, payload_);
        Vm.AccountAccess[] memory diff = vm.stopAndReturnStateDiff();
        bytes32 outcome = _outcome(address(m), id, who, vm.getRecordedLogs());

        assertTrue(ok, "a genuine callback never reverts");
        _checkState(a, _state(k_, id), who, was, outcome);
        _checkDiff(diff, k_, id, who, prev);
        ++outcomes[outcome];
        if (outcome != REPLAYED && outcome != REFUSED) {
            assertEq(++settled[address(m)][id], 1, "settled at most once");
        }
    }

    function _checkState(State memory a, State memory b, address who_, bool was_, bytes32 outcome_) private {
        assertEq(b.floor, a.floor, "floor untouched");
        assertEq(b.nonce, a.nonce, "nonce untouched");
        assertEq(b.enabled, a.enabled, "module list untouched");
        assertLe(b.threshold, b.owners.length, "threshold reachable");
        assertGe(b.threshold, 1);
        assertEq(b.handled, outcome_ != REFUSED);

        if (outcome_ != REMOVED) {
            assertEq(b.owners, a.owners, "owners untouched");
            assertEq(b.threshold, a.threshold, "threshold untouched");
            // The reported reason is the true one, and a removal that should have happened did.
            if (outcome_ == REPLAYED) assertTrue(a.handled);
            else assertFalse(a.handled);
            if (outcome_ == GONE) assertFalse(was_);
            if (outcome_ == BLOCKED) assertTrue(was_ && (a.floor == 0 || a.owners.length <= a.floor));
            if (outcome_ == REFUSED) assertTrue(was_ && !a.enabled);
            return;
        }
        assertTrue(was_ && !a.handled && a.enabled && a.floor != 0, "removal allowed");
        assertGe(b.owners.length, a.floor, "floor holds");
        assertEq(b.owners.length, a.owners.length - 1);
        uint256 j;
        for (uint256 i; i < a.owners.length; ++i) {
            if (a.owners[i] != who_) assertEq(b.owners[j++], a.owners[i], "everyone else stays, in order");
        }
        if (a.threshold > b.owners.length) {
            assertEq(b.threshold, b.owners.length, "lowered to the owners left");
            ++thresholdLowered;
        } else {
            assertEq(b.threshold, a.threshold, "neither lowered nor raised");
        }
    }

    /// @dev From the EVM's own record: no ether, no creation, no other contract, no other storage slot.
    function _checkDiff(Vm.AccountAccess[] memory diff_, uint256 k_, bytes32 id_, address who_, address prev_)
        private
        view
    {
        address s = address(safes[k_]);
        address m = address(mods[k_]);
        for (uint256 i; i < diff_.length; ++i) {
            Vm.AccountAccess memory x = diff_[i];
            assertEq(x.value, 0, "no ether");
            assertEq(x.oldBalance, x.newBalance, "no balance change");
            assertTrue(x.kind != VmSafe.AccountAccessKind.Create && x.kind != VmSafe.AccountAccessKind.SelfDestruct);
            for (uint256 j; j < x.storageAccesses.length; ++j) {
                Vm.StorageAccess memory w = x.storageAccesses[j];
                if (!w.isWrite || w.reverted) continue;
                if (w.account == m) {
                    assertEq(w.slot, keccak256(abi.encode(id_, 1)), "module writes only handled[id]");
                } else {
                    assertEq(w.account, s, "no other contract is written");
                    assertTrue(
                        w.slot == bytes32(uint256(3)) || w.slot == bytes32(uint256(4))
                            || w.slot == keccak256(abi.encode(who_, OWNERS_SLOT))
                            || w.slot == keccak256(abi.encode(prev_, OWNERS_SLOT)),
                        "only owners, ownerCount, threshold"
                    );
                }
            }
        }
    }

    function _outcome(address m_, bytes32 id_, address who_, Vm.Log[] memory logs_)
        private
        pure
        returns (bytes32 outcome_)
    {
        for (uint256 i; i < logs_.length; ++i) {
            if (logs_[i].emitter != m_) continue;
            assertEq(outcome_, 0, "exactly one outcome");
            outcome_ = logs_[i].topics[0];
            assertEq(logs_[i].topics[1], id_);
            assertEq(logs_[i].topics[2], bytes32(uint256(uint160(who_))));
        }
        assertTrue(outcome_ != 0, "an outcome is reported");
    }

    function _state(uint256 k_, bytes32 id_) private view returns (State memory) {
        ISafeFull s = safes[k_];
        return State(s.getOwners(), s.getThreshold(), mods[k_].floor(), s.nonce(), _enabled(k_), mods[k_].handled(id_));
    }

    function _hash(uint256 k_) private view returns (bytes32) {
        return keccak256(abi.encode(_state(k_, 0), address(safes[k_]).balance));
    }

    function _enabled(uint256 k_) private view returns (bool) {
        return IModules(address(safes[k_])).isModuleEnabled(address(mods[k_]));
    }

    function _args(bytes memory p_) private pure returns (bytes32 id_, address who_) {
        assembly ("memory-safe") {
            id_ := mload(add(p_, 68))
            who_ := mload(add(p_, 100))
        }
    }

    // ------------------------------------------------------------ for the test contract

    function checkCoverage() external view {
        assertGt(outcomes[REMOVED], 0, "Removed");
        assertGt(outcomes[GONE], 0, "AlreadyGone");
        assertGt(outcomes[BLOCKED], 0, "BlockedByFloor");
        assertGt(outcomes[REFUSED], 0, "SafeRefused");
        assertGt(outcomes[REPLAYED], 0, "Replayed");
        assertGt(thresholdLowered, 0, "threshold lowered");
        assertGt(forgedTried, 0, "forged");
        assertGt(duplicateLogs, 0, "duplicate log");
        console.log("Removed %d, AlreadyGone %d", outcomes[REMOVED], outcomes[GONE]);
        console.log("BlockedByFloor %d, SafeRefused %d", outcomes[BLOCKED], outcomes[REFUSED]);
        console.log("Replayed %d, threshold lowered %d", outcomes[REPLAYED], thresholdLowered);
    }

    /// @notice Runs one action, chosen with its arguments from `r_`.
    function step(uint256 r_) external {
        uint256 a = uint256(keccak256(abi.encode(r_, "a")));
        uint256 b = uint256(keccak256(abi.encode(r_, "b")));
        uint256 c = uint256(keccak256(abi.encode(r_, "c")));
        r_ %= 16;
        if (r_ == 0) homeRemove(a);
        else if (r_ == 1) homeSwap(a, b);
        else if (r_ == 2) homeAdd(a);
        else if (r_ == 3) homeLogAgain(a);
        else if (r_ == 4) forgedCallback(a, b, address(uint160(c)));
        else if (r_ == 5) stranger(a, address(uint160(b)), c);
        else if (r_ == 6) destAdd(a, b);
        else if (r_ == 7) destRemove(a, b, c);
        else if (r_ == 8) destSwap(a, b, c);
        else if (r_ == 9) destThreshold(a, b);
        else if (r_ == 10) destFloor(a, b);
        else if (r_ == 11) destToggleModule(a, b);
        else if (r_ < 14) deliverRequest(a);
        else anyCallback(a, b, c);
    }
}

/// @notice Random walks through the handler. The per-callback checks live there: any failed assertion fails the walk.
abstract contract OffboardInvariantTest is Test {
    OffboardHandler internal h;

    function _homeIs141() internal pure virtual returns (bool);

    function setUp() public {
        h = new OffboardHandler(_homeIs141());
    }

    function testFuzz_anySequence(uint256 seed_) public {
        _walk(seed_, 150);
    }

    /// One long fixed walk that must reach every outcome, so the fuzz test can't pass by never getting anywhere.
    function test_walkReachesEveryOutcome() public {
        _walk(1, 1500);
        h.checkCoverage();
    }

    function _walk(uint256 seed_, uint256 steps_) private {
        for (uint256 i; i < steps_; ++i) {
            h.step(uint256(keccak256(abi.encode(seed_, i))));
            for (uint256 k; k < 2; ++k) {
                ISafeFull s = h.safes(k);
                assertGe(s.getThreshold(), 1);
                assertLe(s.getThreshold(), s.getOwners().length);
                assertEq(address(s).balance, 1 ether);
                assertEq(address(h.mods(k)).balance, 1 ether);
            }
        }
    }
}

contract OffboardInvariantHome130Test is OffboardInvariantTest {
    function _homeIs141() internal pure override returns (bool) {
        return false;
    }
}

contract OffboardInvariantHome141Test is OffboardInvariantTest {
    function _homeIs141() internal pure override returns (bool) {
        return true;
    }
}

/// @notice Cases picked by hand that random sequences would miss.
contract OffboardAttackTest is SafeKit {
    uint256 internal constant ETH = 11155111;
    uint256 internal constant BASE = 84532;

    ISafeFull internal home;
    OffboardReactive internal rx;
    MockCallbackProxy internal proxy;
    address[] internal team;

    function setUp() public {
        _installSystem();
        _deploySingletons();
        proxy = proxyOf[BASE] = new MockCallbackProxy();
        team = _owners(4);
        home = _newSafe(true, team, 2);
        rx = new OffboardReactive(ETH, address(home));
    }

    function _owners(uint256 n_) internal returns (address[] memory o_) {
        o_ = new address[](n_);
        for (uint256 i; i < n_; ++i) {
            o_[i] = _signer(string.concat("o", vm.toString(i)));
        }
    }

    function _module(ISafeFull safe_, uint256 floor_) internal returns (OffboardModule m_) {
        m_ = new OffboardModule(IPayable(payable(address(proxy))), address(rx), safe_);
        vm.startPrank(address(safe_));
        safe_.enableModule(address(m_));
        m_.setFloor(floor_);
        vm.stopPrank();
    }

    function _send(OffboardModule m_, bytes32 id_, address who_) internal returns (bool ok_, uint256 gas_) {
        return proxy.deliver(
            address(m_),
            address(rx),
            rx.CALLBACK_GAS(),
            abi.encodeCall(OffboardModule.offboard, (address(0), id_, who_))
        );
    }

    function _homeRemoves(address who_) internal {
        vm.recordLogs();
        _removeOwner(home, who_, home.getThreshold());
        _deliver(address(rx), ETH, vm.getRecordedLogs());
    }

    // ------------------------------------------------------------ gas

    /// @dev Last owner in the list, everything cold, n-of-n so the threshold is rewritten too.
    function _coldRemoval(bool v141_, uint256 n_) internal returns (bool ok_, uint256 gas_) {
        address[] memory o = _owners(n_);
        ISafeFull s = _newSafe(v141_, o, n_);
        OffboardModule m = _module(s, 1);
        vm.cool(address(s));
        vm.cool(address(m));
        vm.cool(v141_ ? singleton141 : singleton130);
        (ok_, gas_) = _send(m, "1", o[n_ - 1]);
        ok_ = ok_ && !s.isOwner(o[n_ - 1]);
    }

    function test_gas_5_20_50_owners() public {
        uint256[3] memory n = [uint256(5), 20, 50];
        for (uint256 i; i < 3; ++i) {
            (bool ok, uint256 used) = _coldRemoval(true, n[i]);
            assertTrue(ok);
            (bool ok130, uint256 used130) = _coldRemoval(false, n[i]);
            assertTrue(ok130);
            console.log("%d owners: gas %d (1.4.1), %d (1.3.0)", n[i], used, used130);
        }
    }

    /// Where the callback gas runs out: past this size the signer stays.
    function test_gas_ownerLimit() public {
        (bool ok,) = _coldRemoval(true, 100);
        assertTrue(ok, "100 owners fit");
        (ok,) = _coldRemoval(true, 160);
        assertFalse(ok, "160 owners don't");
        uint256 lo = 100;
        uint256 hi = 160;
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            (ok,) = _coldRemoval(true, mid);
            if (ok) lo = mid;
            else hi = mid;
        }
        console.log("largest Safe that fits: %d owners", lo);
    }

    /// react() has 900k gas on Reactive Network, whatever the number of destinations.
    function test_gas_react16Destinations() public {
        for (uint256 i = 1; i <= 16; ++i) {
            rx.addDestination(i, makeAddr("module"));
        }
        vm.expectRevert(OffboardReactive.BadConfig.selector);
        rx.addDestination(17, makeAddr("module"));

        IReactive.LogRecord memory r = _log(2, uint256(uint160(team[0])), "");
        sys.setLean(true);
        vm.cool(address(rx));
        vm.cool(SYSTEM_ADDR);
        vm.prank(SYSTEM_ADDR);
        uint256 g = gasleft();
        rx.react(r);
        g -= gasleft();
        // The live system contract costs about 14k per request (eth_estimateGas, 2026-12-22); the mock costs less.
        console.log("react(), 16 destinations: gas %d with a mock system contract", g);
        assertLt(g + 16 * 15_000, 900_000);
    }

    // ------------------------------------------------------------ odd logs

    function _log(uint256 opCode_, uint256 topic1_, bytes memory data_)
        internal
        view
        returns (IReactive.LogRecord memory r_)
    {
        r_.chainId = ETH;
        r_.contractAddress = address(home);
        r_.topic0 = rx.REMOVED_OWNER_TOPIC_0();
        r_.topic1 = topic1_;
        r_.opCode = opCode_;
        r_.data = data_;
        r_.txHash = 1;
    }

    function _react(IReactive.LogRecord memory r_) internal {
        vm.prank(SYSTEM_ADDR);
        rx.react(r_);
    }

    function test_react_malformedLogsRequestNothing() public {
        rx.addDestination(BASE, makeAddr("module"));
        uint256 who = uint256(uint160(team[0]));
        IReactive.LogRecord[8] memory bad = [
            _log(2, who, abi.encode(who)), // both encodings at once
            _log(2, who | (1 << 160), ""), // topic is no address
            _log(1, who, ""), // no data
            _log(1, 0, abi.encode(who, who)), // too long
            _log(1, 0, abi.encodePacked(team[0])), // 20 bytes
            _log(1, 0, abi.encode(type(uint256).max)),
            _log(0, who, ""),
            _log(type(uint256).max, who, abi.encode(who))
        ];
        for (uint256 i; i < bad.length; ++i) {
            _react(bad[i]);
        }
        assertEq(sys.requestCount(), 0);
        // A bad log doesn't use up the event id.
        _react(_log(2, who, ""));
        assertEq(sys.requestCount(), 1);
    }

    /// The Safe never emits these; if anything did, the module finds no such owner.
    function test_react_zeroSentinelAndSafeAreHarmless() public {
        ISafeFull s = _newSafe(false, team, 2);
        rx.addDestination(BASE, address(_module(s, 1)));
        address[4] memory odd = [address(0), SENTINEL, address(s), address(home)];
        for (uint256 i; i < 4; ++i) {
            IReactive.LogRecord memory r = _log(1, 0, abi.encode(odd[i]));
            r.logIndex = i;
            vm.prank(SYSTEM_ADDR);
            rx.react(r);
        }
        assertEq(sys.requestCount(), 4);
        assertEq(_relay(), 0);
        assertEq(s.getOwners(), team);
    }

    /// Two removals in one home transaction are two events.
    function test_react_twoRemovalsInOneTransaction() public {
        ISafeFull s = _newSafe(true, team, 2);
        rx.addDestination(BASE, address(_module(s, 1)));
        vm.recordLogs();
        _removeOwner(home, team[0], 2);
        _removeOwner(home, team[1], 2);
        assertEq(_deliver(address(rx), ETH, vm.getRecordedLogs()), 2);
        assertEq(_relay(), 0);
        assertEq(s.getOwners().length, 2);
    }

    // ------------------------------------------------------------ odd set-ups

    /// Two modules on one Safe: the lower floor is the one that counts, and an event acts once per module.
    function test_sameSafeTwice_lowerFloorWins() public {
        ISafeFull s = _newSafe(true, team, 2);
        OffboardModule strict = _module(s, 4);
        OffboardModule loose = _module(s, 1);
        rx.addDestination(BASE, address(strict));
        rx.addDestination(BASE, address(loose));
        _homeRemoves(team[3]);
        assertEq(_relay(), 0);
        assertFalse(s.isOwner(team[3]), "the loose module removed what the strict one blocked");
        assertTrue(strict.handled(_lastId()) && loose.handled(_lastId()));
    }

    /// The home Safe as its own destination: nothing to do, and re-adding in between can't start an endless loop.
    function test_ownDestination_terminates() public {
        OffboardModule m = _module(home, 1);
        rx.addDestination(BASE, address(m));
        _homeRemoves(team[3]);
        _addOwner(home, team[3]); // before the callback lands: the documented late-delivery limit
        uint256 rounds;
        while (relayed < sys.requestCount()) {
            vm.recordLogs();
            assertEq(_relay(), 0);
            _deliver(address(rx), ETH, vm.getRecordedLogs());
            assertLt(++rounds, 4, "loops");
        }
        assertEq(rounds, 2, "one removal, one AlreadyGone");
        assertEq(home.getOwners().length, 3);
    }

    /// After SafeRefused the module would accept the event again, but our reactive contract never asks again.
    function test_limit_refusedEventIsNotRequestedAgain() public {
        ISafeFull s = _newSafe(true, team, 2);
        OffboardModule m = new OffboardModule(IPayable(payable(address(proxy))), address(rx), s); // never enabled
        vm.prank(address(s));
        m.setFloor(1);
        rx.addDestination(BASE, address(m));
        IReactive.LogRecord memory r = _log(2, uint256(uint160(team[0])), "");
        vm.prank(SYSTEM_ADDR);
        rx.react(r);
        assertEq(_relay(), 0);
        assertFalse(m.handled(_lastId()));
        vm.prank(SYSTEM_ADDR);
        rx.react(r);
        assertEq(sys.requestCount(), 1, "no second request");
        assertTrue(s.isOwner(team[0]));
    }

    /// Floor equal to the threshold, as the README suggests: a forged run down to the floor lets ONE remaining key
    /// holder block every Safe transaction.
    function test_limit_atTheFloorOneKeyCanBlockTheSafe() public {
        ISafeFull s = _newSafe(true, team, 2);
        OffboardModule m = _module(s, 2);
        _send(m, "1", team[0]);
        _send(m, "2", team[1]);
        assertEq(s.getOwners().length, 2);
        assertEq(s.getThreshold(), 2, "2 of 2: both must sign");
    }

    // ------------------------------------------------------------ the README's trust and limits

    /// Home 2-of-4, destination 3-of-4, floor 2: the two keys of the home quorum end up controlling both Safes.
    function test_limit_floorBelowThresholdLetsHomeQuorumTakeOver() public {
        (ISafeFull s,) = _homeQuorumRemovesTheOthers(2);
        assertEq(s.getOwners().length, 2);
        assertEq(s.getThreshold(), 2);
        assertTrue(_twoKeysSpend(s), "two keys control a Safe that needed three");
    }

    /// The same Safes with the floor at the destination's threshold: the two keys get nowhere.
    function test_floorAtThreshold_stopsHomeQuorumTakeover() public {
        (ISafeFull s, OffboardModule m) = _homeQuorumRemovesTheOthers(3);
        assertEq(m.floor(), 3);
        assertEq(s.getOwners().length, 3, "one removal, then the floor");
        assertTrue(s.isOwner(team[3]));
        assertEq(s.getThreshold(), 3);
        assertFalse(_twoKeysSpend(s), "still needs a third key");
    }

    /// @dev team[0] and team[1] are the only keys used, on the home Safe only.
    function _homeQuorumRemovesTheOthers(uint256 floor_) internal returns (ISafeFull s_, OffboardModule m_) {
        s_ = _newSafe(true, team, 3);
        vm.deal(address(s_), 1 ether);
        m_ = _module(s_, floor_);
        rx.addDestination(BASE, address(m_));
        assertFalse(_twoKeysSpend(s_), "two keys are not enough before");
        for (uint256 i = 2; i < 4; ++i) {
            bytes memory data = abi.encodeCall(ISafe.removeOwner, (_prevOf(home, team[i]), team[i], 2));
            vm.recordLogs();
            assertTrue(_twoKeyTx(home, address(home), 0, data));
            _deliver(address(rx), ETH, vm.getRecordedLogs());
            assertEq(_relay(), 0);
        }
        assertEq(home.getOwners().length, 2);
    }

    function _twoKeysSpend(ISafeFull s_) internal returns (bool ok_) {
        address to = makeAddr("thief");
        ok_ = _twoKeyTx(s_, to, 1 ether, "");
        assertEq(to.balance, ok_ ? 1 ether : 0);
    }

    /// @dev False if the Safe rejects a transaction signed by team[0] and team[1] alone.
    function _twoKeyTx(ISafeFull s_, address to_, uint256 value_, bytes memory data_) internal returns (bool ok_) {
        (address a, address b) = team[0] < team[1] ? (team[0], team[1]) : (team[1], team[0]);
        uint256 nonce = s_.nonce();
        bytes32 h = s_.getTransactionHash(to_, value_, data_, 0, 0, 0, 0, address(0), address(0), nonce);
        bytes memory sigs = bytes.concat(_sign(a, h), _sign(b, h));
        try s_.execTransaction(to_, value_, data_, 0, 0, 0, 0, address(0), payable(0), sigs) returns (bool ok) {
            return ok;
        } catch {
            return false;
        }
    }

    /// A signer who exists only on the destination goes too, once added and removed at home.
    function test_limit_homeCanRemoveADestinationOnlySigner() public {
        address[] memory o = _owners(5);
        ISafeFull s = _newSafe(true, o, 2);
        rx.addDestination(BASE, address(_module(s, 2)));
        assertFalse(home.isOwner(o[4]));
        _addOwner(home, o[4]);
        _homeRemoves(o[4]);
        assertEq(_relay(), 0);
        assertFalse(s.isOwner(o[4]));
    }

    /// Removals made at home before a destination is added never reach it.
    function test_limit_removalBeforeDestinationIsNotApplied() public {
        ISafeFull s = _newSafe(true, team, 2);
        OffboardModule m = _module(s, 2);
        _homeRemoves(team[3]);
        rx.addDestination(BASE, address(m));
        assertEq(_relay(), 0);
        assertTrue(s.isOwner(team[3]));
    }

    /// The same home log at another index, as after a reorg, is a new event: it removes a signer who was added back.
    function test_limit_movedLogIndexIsANewEvent() public {
        ISafeFull s = _newSafe(true, team, 2);
        rx.addDestination(BASE, address(_module(s, 2)));
        IReactive.LogRecord memory r = _log(2, uint256(uint160(team[3])), "");
        _react(r);
        assertEq(_relay(), 0);
        _addOwner(s, team[3]);
        r.logIndex = 1;
        _react(r);
        assertEq(_relay(), 0);
        assertFalse(s.isOwner(team[3]));
    }

    /// Rotations at home only remove here, so they bring the destination down to its floor and then stop working.
    function test_limit_rotationsEndAtTheFloor() public {
        ISafeFull s = _newSafe(true, team, 2);
        rx.addDestination(BASE, address(_module(s, 2)));
        address[] memory o = _owners(8);
        for (uint256 i = 1; i < 4; ++i) {
            vm.recordLogs();
            bytes memory data = abi.encodeCall(ISafeFull.swapOwner, (_prevOf(home, team[i]), team[i], o[i + 4]));
            _safeTx(home, address(home), data);
            _deliver(address(rx), ETH, vm.getRecordedLogs());
            assertEq(_relay(), 0);
        }
        assertEq(home.getOwners().length, 4);
        assertEq(s.getOwners().length, 2);
        assertTrue(!home.isOwner(team[3]) && s.isOwner(team[3]), "the last rotation is blocked here");
    }

    function _lastId() internal view returns (bytes32 id_) {
        bytes memory p = sys.request(sys.requestCount() - 1).payload;
        assembly ("memory-safe") {
            id_ := mload(add(p, 68))
        }
    }

    // ------------------------------------------------------------ money

    function test_constructors_rejectBadConfig() public {
        IPayable p = IPayable(payable(address(proxy)));
        vm.expectRevert(OffboardModule.BadConfig.selector);
        new OffboardModule(IPayable(payable(address(0))), address(rx), home);
        vm.expectRevert(OffboardModule.BadConfig.selector);
        new OffboardModule(p, address(0), home);
        vm.expectRevert(OffboardModule.BadConfig.selector);
        new OffboardModule(p, address(rx), ISafe(makeAddr("no code")));
        vm.expectRevert(OffboardReactive.BadConfig.selector);
        new OffboardReactive(0, address(home));
        vm.expectRevert(OffboardReactive.BadConfig.selector);
        new OffboardReactive(ETH, address(0));
        // Both take ether at construction.
        assertEq(address(new OffboardReactive{value: 1}(ETH, address(home))).balance, 1);
        assertEq(address(new OffboardModule{value: 1}(p, address(rx), home)).balance, 1);
    }

    /// Debt: only the provider is ever paid, only what is owed, and a contract that ran dry recovers once funded.
    function test_debt_paidOnlyToProviderAndRecoverable() public {
        OffboardModule m = _module(home, 1);
        address payable[2] memory who = [payable(address(m)), payable(address(rx))];
        address[2] memory provider = [address(proxy), SYSTEM_ADDR];
        for (uint256 i; i < 2; ++i) {
            vm.mockCall(provider[i], abi.encodeWithSignature("debt(address)", who[i]), abi.encode(3 ether));
            vm.expectRevert(abi.encodeWithSelector(AbstractPayer.InsufficientFunds.selector, 3 ether, 0));
            OffboardModule(who[i]).coverDebt(); // same function on both

            vm.deal(address(this), 5 ether);
            (bool ok,) = who[i].call{value: 5 ether}(""); // anyone can top it up
            assertTrue(ok);
            uint256 before = provider[i].balance;
            vm.prank(makeAddr("anyone"));
            OffboardModule(who[i]).coverDebt();
            assertEq(who[i].balance, 2 ether);
            assertEq(provider[i].balance, before + 3 ether);
            vm.prank(provider[i]);
            OffboardModule(who[i]).pay(2 ether);
            assertEq(who[i].balance, 0);
        }
    }

    /// Anyone's reactive contract can aim callbacks at our contracts, with any selector; the network overwrites the
    /// first argument with that contract's address. `pay` and `react` accept the network as caller, so check that the
    /// overwritten argument makes them useless.
    function testFuzz_foreignCallbackCannotReachPayOrReact(address evil_) public {
        // An address below 2**64 would need 96 zero bits.
        vm.assume(uint160(evil_) > type(uint64).max);
        OffboardModule m = _module(home, 1);
        vm.deal(address(m), 10 ether);
        vm.deal(address(rx), 10 ether);
        (bool ok,) = proxy.deliver(address(m), evil_, 600_000, abi.encodeWithSignature("pay(uint256)", 10 ether));
        assertFalse(ok);

        rx.addDestination(BASE, address(m));
        bytes memory p = abi.encodeCall(IReactive.react, (_log(2, uint256(uint160(team[0])), "")));
        vm.prank(SYSTEM_ADDR);
        (ok,) = address(rx).call(p);
        assertTrue(ok, "accepted as it is");
        assertEq(sys.requestCount(), 1);
        assembly ("memory-safe") {
            mstore(add(p, 36), evil_)
        }
        vm.prank(SYSTEM_ADDR);
        (ok,) = address(rx).call(p);
        assertFalse(ok, "rejected once overwritten");
        assertEq(address(m).balance + address(rx).balance, 20 ether);
    }
}
