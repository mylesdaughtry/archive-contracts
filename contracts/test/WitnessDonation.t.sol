// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessDonation} from "../src/WitnessDonation.sol";

contract MockWit {
    mapping(address => uint256) public balanceOf;

    constructor(address to, uint256 amount) {
        balanceOf[to] = amount;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function transfer(address to, uint256 amount) external virtual returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract FalseWit is MockWit {
    constructor() MockWit(address(0), 0) {}

    function transfer(address, uint256) external pure override returns (bool) {
        return false;
    }
}

contract MockResolver {
    mapping(bytes32 => address) public addr;

    function set(bytes32 node, address a) external {
        addr[node] = a;
    }
}

/// @dev A resolver with no addr() function, to prove donee() degrades instead of reverting.
contract DumbResolver {}

contract MockRegistry {
    mapping(bytes32 => address) public resolver;

    function set(bytes32 node, address r) external {
        resolver[node] = r;
    }
}

contract WitnessDonationTest is Test {
    MockWit wit;
    MockRegistry registry;
    MockResolver resolver;
    WitnessDonation gift;

    address artist = address(0xA27157);
    address ross = address(0x0551);
    address stranger = address(0x5721A6E);

    bytes32 constant NODE = 0xa5b4d411903b3ea236b2defe1f96e5a68505e58362e3d8d323fde0b6f8be8ad5;
    uint256 constant AMOUNT = 210_000 ether; // 1% of 21,000,000

    function setUp() public {
        wit = new MockWit(artist, 21_000_000 ether);

        // Put a controllable ENS registry at the real registry address so the contract's constant resolves.
        registry = new MockRegistry();
        resolver = new MockResolver();
        vm.etch(0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e, address(registry).code);
        registry = MockRegistry(0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e);
        registry.set(NODE, address(resolver));
        resolver.set(NODE, ross);

        gift = new WitnessDonation(address(wit));
        vm.prank(artist);
        wit.transfer(address(gift), AMOUNT);
    }

    // ───────────── the commitment is legible ─────────────

    function test_the_commitment_is_readable_from_the_contract() public view {
        assertEq(gift.DONEE_NAME(), "z0r0z.eth", "who it is for, in words");
        assertEq(gift.DONEE_NODE(), NODE, "namehash(z0r0z.eth), verifiable with cast namehash");
        assertEq(gift.ENS_REGISTRY(), 0x00000000000C2E074eC69A0dFb2997BA6C7d2e1e);
        assertEq(gift.available(), AMOUNT);
        assertEq(AMOUNT, 21_000_000 ether / 100, "exactly 1% of supply");
    }

    function test_donee_resolves_through_ens() public view {
        assertEq(gift.donee(), ross);
    }

    function test_constructor_rejects_a_zero_token() public {
        vm.expectRevert(WitnessDonation.BadConfig.selector);
        new WitnessDonation(address(0));
    }

    // ───────────── the artist has no power over it ─────────────

    /// The whole point: no setter, no owner, no reclaim. A settable recipient would be no commitment at
    /// all, because it could simply be pointed at another of the artist's wallets.
    function test_the_artist_cannot_redirect_or_reclaim_it() public {
        (bool ok,) = address(gift).call(abi.encodeWithSignature("setDonee(address)", artist));
        assertFalse(ok, "no setDonee()");
        (ok,) = address(gift).call(abi.encodeWithSignature("recover()"));
        assertFalse(ok, "no recover()");
        (ok,) = address(gift).call(abi.encodeWithSignature("withdraw()"));
        assertFalse(ok, "no withdraw()");
        (ok,) = address(gift).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "no owner()");

        vm.prank(artist);
        vm.expectRevert(WitnessDonation.NotDonee.selector);
        gift.claim();

        assertEq(gift.available(), AMOUNT, "nothing moved");
    }

    function test_only_the_resolved_name_can_claim() public {
        vm.prank(stranger);
        vm.expectRevert(WitnessDonation.NotDonee.selector);
        gift.claim();
        assertEq(gift.available(), AMOUNT);
    }

    // ───────────── claiming ─────────────

    function test_claim_sends_the_whole_balance_to_the_name() public {
        vm.prank(ross);
        gift.claim();
        assertEq(wit.balanceOf(ross), AMOUNT);
        assertEq(gift.available(), 0);
    }

    function test_claim_reverts_on_an_empty_balance() public {
        vm.prank(ross);
        gift.claim();

        vm.prank(ross);
        vm.expectRevert(WitnessDonation.NothingToClaim.selector);
        gift.claim();
    }

    /// IMD finding-6 lesson: no once-only flag, so a later top-up is still reachable.
    function test_a_later_top_up_can_still_be_claimed() public {
        vm.prank(ross);
        gift.claim();

        vm.prank(artist);
        wit.transfer(address(gift), 50_000 ether);

        vm.prank(ross);
        gift.claim();
        assertEq(wit.balanceOf(ross), AMOUNT + 50_000 ether, "a one-shot flag would have stranded this");
    }

    /// He moves wallets, repoints his own ENS, and the gift follows with no action from the artist.
    function test_the_gift_follows_the_name_when_he_moves_wallets() public {
        address newWallet = address(0xBEEF);
        resolver.set(NODE, newWallet);

        assertEq(gift.donee(), newWallet);

        vm.prank(ross);
        vm.expectRevert(WitnessDonation.NotDonee.selector);
        gift.claim(); // the old address is no longer the name

        vm.prank(newWallet);
        gift.claim();
        assertEq(wit.balanceOf(newWallet), AMOUNT);
    }

    // ───────────── unresolved states ─────────────

    function test_an_unset_resolver_blocks_the_claim_without_bricking() public {
        registry.set(NODE, address(0));
        assertEq(gift.donee(), address(0));

        vm.prank(ross);
        vm.expectRevert(WitnessDonation.Unresolved.selector);
        gift.claim();

        registry.set(NODE, address(resolver)); // recovers the moment the name resolves again
        vm.prank(ross);
        gift.claim();
        assertEq(wit.balanceOf(ross), AMOUNT);
    }

    function test_a_resolver_without_addr_degrades_instead_of_reverting() public {
        registry.set(NODE, address(new DumbResolver()));
        assertEq(gift.donee(), address(0), "donee() must not revert on an odd resolver");

        vm.prank(ross);
        vm.expectRevert(WitnessDonation.Unresolved.selector);
        gift.claim();
    }

    function test_an_empty_address_record_blocks_the_claim() public {
        resolver.set(NODE, address(0));
        assertEq(gift.donee(), address(0));

        vm.prank(stranger);
        vm.expectRevert(WitnessDonation.Unresolved.selector);
        gift.claim();
    }

    function test_a_false_returning_transfer_reverts_the_claim() public {
        FalseWit bad = new FalseWit();
        WitnessDonation g = new WitnessDonation(address(bad));
        bad.mint(address(g), AMOUNT);

        vm.prank(ross);
        vm.expectRevert(WitnessDonation.TransferFailed.selector);
        g.claim();
    }
}
