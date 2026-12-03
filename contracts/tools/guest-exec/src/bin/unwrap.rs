// OP_UNWRAP, execute-only: Tacit's harness (contracts/sp1/confidential/harnesses/exec-unwrap.rs @ 71237ff) with the pinned
// mainnet ELF and its proving tail replaced by an execute. OP_FILE in, PV_OUT out.
use sp1_sdk::{blocking::{ProveRequest, Prover, ProverClient}, Elf, HashableKey, ProvingKey, SP1Stdin};
const ELF: &[u8] = include_bytes!("../../../../lib/tacit/sp1/confidential/elf/cxfer-guest");
fn hexv(s: &str) -> Vec<u8> {
    hex::decode(s.trim_start_matches("0x")).unwrap()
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
// OP_UNWRAP: spend a note to a public recipient (the escrow pays out). stdin order = the guest's io::read for an
// OP_UNWRAP batch: header roots, then op 0 fields.
fn main() {
    let f: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(std::env::var("OP_FILE").unwrap_or_else(|_| "unwrap_op.json".to_string())).unwrap()).unwrap();
    let mut stdin = SP1Stdin::new();
    stdin.write(&hexv(f["chainBinding"].as_str().unwrap()));
    stdin.write(&hexv(f["spendRoot"].as_str().unwrap())); // OP_UNWRAP requires membership
    stdin.write(&vec![0u8; 32]); // bitcoin_spent_root = 0 (Ethereum-only)
    stdin.write(&vec![0u8; 32]); // bitcoin_burn_root = 0
    stdin.write(&vec![0u8; 32]); // lock_set_root = 0
    stdin.write(&vec![0u8; 32]); // cdp_position_root = 0
    stdin.write(&1u32); // num_ops
    stdin.write(&2u8); // OP_UNWRAP
    stdin.write(&hexv(f["asset"].as_str().unwrap()));
    stdin.write(&hexv(f["cx"].as_str().unwrap()));
    stdin.write(&hexv(f["cy"].as_str().unwrap()));
    stdin.write(&hexv(f["owner"].as_str().unwrap()));
    stdin.write(&f["leafIndex"].as_u64().unwrap());
    for p in f["path"].as_array().unwrap() {
        stdin.write(&hexv(p.as_str().unwrap()));
    }
    stdin.write(&f["value"].as_str().unwrap().parse::<u64>().unwrap());
    stdin.write(&hexv(f["recipient"].as_str().unwrap())); // 20-byte address
    stdin.write(&f["fee"].as_str().map(|s| s.parse::<u64>().unwrap()).unwrap_or(0)); // 0 = self-settle
    stdin.write(&f["deadline"].as_str().map(|s| s.parse::<u64>().unwrap()).unwrap_or(0));
    stdin.write(&hexv(f["sigR"].as_str().unwrap()));
    stdin.write(&hexv(f["sigZ"].as_str().unwrap()));
    stdin.write(&hexv(f["nk"].as_str().unwrap()));
    { let empty = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"; let mh: Vec<String> = f.get("memoHashes").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect()).unwrap_or_default(); if f.get("memoHashes").is_some() { for h in &mh { stdin.write(&hexv(h)); } } else { for _ in 0..64usize { stdin.write(&hexv(empty)); } } }
    // Execute only (no proof): validates the witness and writes the guest's exact public output.
    let client = ProverClient::builder().light().build();
    let (public_values, report) = client.execute(Elf::Static(ELF), stdin).run().expect("execute failed");
    println!("EXECUTE_OK cycles={} pv_bytes={}", report.total_instruction_count(), public_values.as_slice().len());
    std::fs::write(std::env::var("PV_OUT").unwrap_or("public_values.hex".into()), hex::encode(public_values.as_slice())).unwrap();
    let _ = assert_expected_vkey; // (kept from the harness; unused when only executing)
}
