// OP_WRAP_CDP_MINT, execute-only: Tacit's harness (contracts/sp1/confidential/harnesses/exec-wrapcdpmint.rs @ 71237ff)
// with the ELF read through contracts/lib/tacit and its proving tail replaced by an execute. OP_FILE in, PV_OUT out.
// CPU/CUDA Groth16 prover for OP_WRAP_CDP_MINT (1-click cUSD): consume pending deposit(s) as collateral →
// mint a confidential CDP debt note in one settle. Reads wrapcdpmint_op.json. Mirrors exec-prove.rs; witness
// layout = OP_WRAP_CDP_MINT (30).
use sp1_sdk::{
    blocking::{ProveRequest, Prover, ProverClient},
    Elf, HashableKey, ProvingKey, SP1Stdin,
};
const ELF: &[u8] = include_bytes!("../../../../lib/tacit/sp1/confidential/elf/cxfer-guest");
fn hexv(s: &str) -> Vec<u8> { hex::decode(s.trim_start_matches("0x")).unwrap() }
fn u64f(v: &serde_json::Value) -> u64 {
    v.as_u64().or_else(|| v.as_str().and_then(|s| s.parse::<u64>().ok())).unwrap_or(0)
}
fn assert_expected_vkey(vk: &str) {
    if let Ok(expect) = std::env::var("EXPECT_VKEY") {
        assert_eq!(
            vk.trim().trim_start_matches("0x").to_lowercase(),
            expect.trim().trim_start_matches("0x").to_lowercase(),
            "EXPECT_VKEY mismatch"
        );
    }
}
fn main() {
    let f: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(
            std::env::var("OP_FILE").unwrap_or_else(|_| "wrap_mint_op.json".to_string()),
        ).unwrap(),
    ).unwrap();
    let mut stdin = SP1Stdin::new();
    stdin.write(&hexv(f["chainBinding"].as_str().unwrap()));
    stdin.write(&vec![0u8; 32]); // spendRoot = 0 (deposit-collateral; no tree membership)
    stdin.write(&vec![0u8; 32]); // bitcoinSpentRoot = 0
    stdin.write(&vec![0u8; 32]); // bitcoinBurnRoot = 0
    stdin.write(&vec![0u8; 32]); // lockSetRoot = 0
    stdin.write(&vec![0u8; 32]); // cdpPositionRoot = 0
    stdin.write(&1u32);
    stdin.write(&30u8); // OP_WRAP_CDP_MINT
    stdin.write(&hexv(f["controller"].as_str().unwrap())); // 20-byte controller
    stdin.write(&hexv(f["owner"].as_str().unwrap()));
    stdin.write(&u64f(&f["debtValue"]));
    stdin.write(&hexv(f["nonce"].as_str().unwrap()));
    stdin.write(&hexv(f["rateSnapshot"].as_str().unwrap()));
    // `fee` + the DEBT COMMITMENT move ahead of the deposit legs so each deposit's authorization BINDS
    // them: the relayer cannot change the debt commitment or the fee.
    stdin.write(&u64f(&f["fee"]));
    {
        let d = &f["debt"];
        stdin.write(&hexv(d["cx"].as_str().unwrap()));
        stdin.write(&hexv(d["cy"].as_str().unwrap()));
        stdin.write(&hexv(d["debtOwner"].as_str().unwrap()));
        stdin.write(&hexv(d["sigR"].as_str().unwrap()));
        stdin.write(&hexv(d["sigZ"].as_str().unwrap()));
    }
    let legs = f["legs"].as_array().unwrap();
    stdin.write(&(legs.len() as u32));
    for leg in legs {
        stdin.write(&hexv(leg["asset"].as_str().unwrap()));
        stdin.write(&u64f(&leg["value"]));
        stdin.write(&hexv(leg["cx"].as_str().unwrap()));
        stdin.write(&hexv(leg["cy"].as_str().unwrap()));
        stdin.write(&hexv(leg["sigR"].as_str().unwrap()));
        stdin.write(&hexv(leg["sigZ"].as_str().unwrap()));
    }


    // CP-04: feed keccak256("") memo hashes; the guest reads exactly its (leaves+lock_leaves) count, tests settle with matching empty memos.

    { let empty = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"; let mh: Vec<String> = f.get("memoHashes").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect()).unwrap_or_default(); if f.get("memoHashes").is_some() { for h in &mh { stdin.write(&hexv(h)); } } else { let m = std::env::var("MODE").unwrap_or_default(); assert!(m != "groth16", "memoHashes missing: a real groth16 proof needs the actual keccak256(memo) per leaf+lock_leaf, or it commits a placeholder memoRoot that reverts MemoLeafMismatch on submission"); for _ in 0..64usize { stdin.write(&hexv(empty)); } } }

    // Execute only (no proof): validates the witness and writes the guest's exact public output.
    let client = ProverClient::builder().light().build();
    let (public_values, report) = client.execute(Elf::Static(ELF), stdin).run().expect("execute failed");
    println!("EXECUTE_OK cycles={} pv_bytes={}", report.total_instruction_count(), public_values.as_slice().len());
    std::fs::write(std::env::var("PV_OUT").unwrap_or("public_values.hex".into()), hex::encode(public_values.as_slice())).unwrap();
}
