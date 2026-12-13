// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessSale} from "../../src/WitnessSale.sol";

interface IWitFork {
    function balanceOf(address) external view returns (uint256);
    function transfer(address, uint256) external returns (bool);
    function transferFrom(address, address, uint256) external returns (bool);
    function burn(address, uint256) external;
    function mint(address, uint256) external;
}

interface IPoolFork {
    function wrap(bytes32 assetId, uint256 amount, bytes32 commit) external payable;
}

/// The routes AROUND the sale, against live mainnet: the real WIT token and Tacit's real pool, which is
/// WIT's minter and can burn any holder's balance. Can an attacker make WIT leave a funded sale without
/// calling the sale at all?
///
/// Run with: MAINNET_RPC_URL=<url> forge test --match-path test/fork/WitnessSaleHeistFork.t.sol
contract WitnessSaleHeistForkTest is Test {
    address constant WIT = 0xFBA0c16c438153bAf330fB080903e8b34F7f84F9;
    address constant POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    address constant ARTIST = 0xa20beb377b1c0326c62D0AF7F5a1a79F1DF54AbC;
    bytes32 constant WIT_ID = 0xc55f302823220160c6a5fa345e6e211bc1add2edf30e8a090c63d813d2b9ff39;
    address attacker = address(0xBAD);
    WitnessSale sale;
    uint256 held;

    function setUp() public {
        string memory rpc = vm.envOr("MAINNET_RPC_URL", string(""));
        if (bytes(rpc).length == 0) return;
        vm.createSelectFork(rpc);
        sale = new WitnessSale(
            WIT, ARTIST, 2_500_000 ether, 1 ether, 3.3 ether, 24 hours, 24 hours, 0.25 ether, 180 days,
            72 hours, 2_000_000 ether
        );
        // The deploy sends the whole seed; keep 1e12 wei back so the own-wrap test below has WIT to wrap.
        vm.prank(ARTIST);
        IWitFork(WIT).transfer(address(sale), 17_850_000 ether - 1e12);
        held = IWitFork(WIT).balanceOf(address(sale));
        vm.deal(attacker, 10 ether);
    }

    function _live() internal view returns (bool) { return address(sale) != address(0); }

    /// The pool burns on wrap. Wrapping more WIT than you hold must fail rather than burn someone else's.
    function test_wrapping_without_wit_cannot_burn_the_sales_wit() public {
        if (!_live()) return;
        vm.startPrank(attacker);
        vm.expectRevert();
        IPoolFork(POOL).wrap(WIT_ID, held, keccak256("attacker note"));
        vm.expectRevert();
        IPoolFork(POOL).wrap(WIT_ID, 1e10, keccak256("attacker note 2"));
        vm.stopPrank();
        assertEq(IWitFork(WIT).balanceOf(address(sale)), held, "the sale's WIT moved");
    }

    /// A real wrap by someone who DOES hold WIT burns only their own balance.
    function test_a_real_wrap_burns_only_the_wrappers_own_wit() public {
        if (!_live()) return;
        vm.prank(ARTIST);
        IWitFork(WIT).transfer(attacker, 1e10 * 100);
        vm.prank(attacker);
        IPoolFork(POOL).wrap(WIT_ID, 1e10 * 100, keccak256("own note"));
        assertEq(IWitFork(WIT).balanceOf(attacker), 0, "the wrapper's own WIT went into the pool");
        assertEq(IWitFork(WIT).balanceOf(address(sale)), held, "and the sale's did not");
    }

    /// Nobody but the pool can call burn or mint, and the sale never grants an allowance.
    function test_direct_token_routes_are_closed() public {
        if (!_live()) return;
        vm.startPrank(attacker);
        vm.expectRevert();
        IWitFork(WIT).burn(address(sale), held);
        vm.expectRevert();
        IWitFork(WIT).mint(attacker, 1 ether);
        vm.expectRevert();
        IWitFork(WIT).transferFrom(address(sale), attacker, 1);
        vm.stopPrank();
        assertEq(IWitFork(WIT).balanceOf(address(sale)), held);
    }

    /// Sending ETH straight at the sale (not through buy) is refused, so nobody's books can be confused.
    function test_plain_eth_sends_are_refused() public {
        if (!_live()) return;
        vm.prank(attacker);
        (bool ok,) = address(sale).call{value: 1 ether}("");
        assertFalse(ok);
    }
}
