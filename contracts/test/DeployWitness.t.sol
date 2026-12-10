// SPDX-License-Identifier: MIT
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";
import {WitnessCurve} from "../src/WitnessCurve.sol";
import {Witness} from "../src/Witness.sol";
import {DeployWitness} from "../script/DeployWitness.s.sol";

/// Minimal ConfidentialPool stand-in for the two calls the deploy path makes (successor, registerMinted),
/// etched at the pinned mainnet address so the chain-1 deploy pins can be exercised in a plain unit test
/// (no fork / no RPC). Closes the re-audit info item: none of the DeployWitness pins was covered by any
/// test, so each require could be deleted or inverted with the suite still green.
contract StubPool {
    mapping(bytes32 => address) public tokenOf;

    function successor() external pure returns (address) {
        return address(0); // not retired
    }

    function registerMinted(address token, string calldata, string calldata, uint8) external returns (bytes32 id) {
        require(Witness(token).MINTER() == address(this), "minter");
        id = keccak256(abi.encodePacked("stub-asset", token));
        tokenOf[id] = token;
    }
}

/// Exercises every DeployWitness pin in ONE sequential function. vm.setEnv writes the process-global
/// environment, and Foundry runs separate test functions in parallel threads sharing it, so splitting these
/// into many functions races (one case's POOL override bleeds into another). Kept in one function, the env
/// mutations are strictly sequential. The one case that reverts INSIDE vm.startBroadcast (broadcaster !=
/// ARTIST) is run LAST, so the leaked broadcast flag cannot reach another scenario's startBroadcast.
contract DeployWitnessTest is Test {
    address constant MAINNET_POOL = 0x000000000Ed1eabD231Be41d93b719056F7febFC;
    bytes32 constant ROOT = 0x955abdaadfada1b60d5fcaef5c9b39d54cbef50f6d1f719401eddc62ce1851ca;
    // secp256k1 generator x (prefix 2): a valid on-curve compressed-pubkey x.
    string constant GX = "0x79be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798";
    // (2*G).x, another valid on-curve x -- the curve check must accept it too (prefix 3).
    string constant G2X = "0xc6047f9441ed7d6d3045406e95c07cd85c778e4b8cef3ca7abac09b95c709ee5";

    address broadcaster; // the address vm.startBroadcast() (no account) resolves to in this context

    function setUp() public {
        vm.chainId(1);
        vm.etch(MAINNET_POOL, address(new StubPool()).code);
        // Discover the broadcaster the script's own vm.startBroadcast() will use, and pin ARTIST to it.
        vm.startBroadcast();
        (, broadcaster,) = vm.readCallers();
        vm.stopBroadcast();
        _setValidEnv();
    }

    function _setValidEnv() internal {
        vm.setEnv("POOL", vm.toString(MAINNET_POOL));
        vm.setEnv("ARTIST", vm.toString(broadcaster));
        vm.setEnv("AIRDROP_ROOT", vm.toString(ROOT));
        vm.setEnv("SKIM_PREFIX", "2");
        vm.setEnv("SKIM_X", GX);
    }

    /// Construct the script FIRST so expectRevert binds to run(), not to the `new DeployWitness()` ctor.
    function _expectRunRevert(bytes memory reason) internal {
        DeployWitness d = new DeployWitness();
        vm.expectRevert(reason);
        d.run();
    }

    function test_deploy_pins() public {
        // ── happy path: the pinned mainnet values deploy cleanly ──
        (WitnessCurve wit, Witness token, bytes32 assetId) = new DeployWitness().run();
        assertEq(wit.ARTIST(), broadcaster, "artist == broadcaster");
        assertEq(wit.AIRDROP_ROOT(), ROOT, "committed root wired in");
        assertEq(token.MINTER(), MAINNET_POOL, "token minter == pool");
        assertTrue(assetId != bytes32(0), "asset registered");

        // ── pin: on chain 1 the POOL must be exactly the live mainnet pool (reverts before broadcast) ──
        vm.setEnv("POOL", vm.toString(address(0xBEEF)));
        _expectRunRevert(bytes("POOL != mainnet pool"));
        _setValidEnv();

        // ── pin: the AIRDROP_ROOT must equal the committed launch root ──
        vm.setEnv("AIRDROP_ROOT", vm.toString(bytes32(uint256(1))));
        _expectRunRevert(bytes("AIRDROP_ROOT != committed launch root"));
        _setValidEnv();

        // ── skim: prefix outside {2,3} is refused ──
        vm.setEnv("SKIM_PREFIX", "4");
        _expectRunRevert(bytes("SKIM_PREFIX must be 2 or 3"));
        _setValidEnv();

        // ── skim: x == 0 is refused ──
        vm.setEnv("SKIM_X", vm.toString(bytes32(0)));
        _expectRunRevert(bytes("SKIM_X not in (0, p)"));
        _setValidEnv();

        // ── skim (re-audit A): x = 5 is NOT on secp256k1 (5^3 + 7 = 132 is a non-residue mod p) ──
        vm.setEnv("SKIM_X", "0x0000000000000000000000000000000000000000000000000000000000000005");
        _expectRunRevert(bytes("SKIM_X not on secp256k1 (no compressed pubkey has this x)"));
        _setValidEnv();

        // ── skim: the (0x00, 0x0) placeholder is refused on mainnet (no silent pass) ──
        vm.setEnv("SKIM_PREFIX", "0");
        vm.setEnv("SKIM_X", vm.toString(bytes32(0)));
        _expectRunRevert(bytes("SKIM recipient required on mainnet: set SKIM_PREFIX (2|3) + SKIM_X"));
        _setValidEnv();

        // ── skim: a second on-curve x (prefix 3) also deploys -- the check accepts every valid pubkey ──
        vm.setEnv("SKIM_PREFIX", "3");
        vm.setEnv("SKIM_X", G2X);
        (WitnessCurve wit2,,) = new DeployWitness().run();
        assertEq(wit2.ARTIST(), broadcaster, "on-curve prefix-3 recipient accepted");
        _setValidEnv();

        // ── pin: the broadcasting wallet must be the ARTIST. This reverts INSIDE vm.startBroadcast, which
        //    leaks the broadcast flag, so it runs LAST with no further run() after it. ──
        vm.setEnv("ARTIST", vm.toString(address(0xA27157)));
        _expectRunRevert(bytes("broadcaster != ARTIST"));
    }
}
