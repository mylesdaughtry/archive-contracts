// OP_BID (a standing bid filled), execute-only: Tacit's harness (contracts/sp1/confidential/harnesses/exec-bid.rs @ 71237ff) with
// the pinned mainnet ELF and its proving tail replaced by an execute. OP_FILE in, PV_OUT out. build_stdin is copied as is;
// do not hand-edit it.
use sp1_sdk::{blocking::{ProveRequest, Prover, ProverClient}, Elf, SP1Stdin};

const ELF: &[u8] = include_bytes!("../../../../lib/tacit/sp1/confidential/elf/cxfer-guest");
fn hexv(s: &str) -> Vec<u8> {
    hex::decode(s.trim_start_matches("0x")).unwrap()
}
fn note(stdin: &mut SP1Stdin, n: &serde_json::Value) {
    stdin.write(&hexv(n["cx"].as_str().unwrap()));
    stdin.write(&hexv(n["cy"].as_str().unwrap()));
}
fn sig(stdin: &mut SP1Stdin, n: &serde_json::Value) {
    stdin.write(&hexv(n["sigR"].as_str().unwrap()));
    stdin.write(&hexv(n["sigZ"].as_str().unwrap()));
}

fn build_stdin(f: &serde_json::Value) -> SP1Stdin {
    let mut s = SP1Stdin::new();
    s.write(&hexv(f["chainBinding"].as_str().unwrap()));
    s.write(&hexv(f["spendRoot"].as_str().unwrap()));
    s.write(&vec![0u8; 32]); // bitcoinSpentRoot = 0
    s.write(&vec![0u8; 32]); // bitcoinBurnRoot = 0
    s.write(&vec![0u8; 32]); // lockSetRoot = 0 (no adaptor claim/refund in this batch)
    s.write(&vec![0u8; 32]); // cdpPositionRoot = 0 (no CDP close/liquidate in this batch)
    s.write(&1u32); // numOps
    s.write(&10u8); // OP_BID
    s.write(&hexv(f["assetA"].as_str().unwrap()));
    s.write(&hexv(f["assetB"].as_str().unwrap()));
    s.write(&f["minFill"].as_u64().unwrap());
    s.write(&f["maxFill"].as_u64().unwrap());
    s.write(&f["price"].as_u64().unwrap());
    s.write(&f["increment"].as_u64().unwrap());
    s.write(&hexv(f["buyerOwner"].as_str().unwrap()));
    let fund = &f["fund"];
    note(&mut s, fund);
    s.write(&fund["leafIndex"].as_u64().unwrap());
    for p in fund["path"].as_array().unwrap() {
        s.write(&hexv(p.as_str().unwrap()));
    }
    s.write(&hexv(fund["nk"].as_str().unwrap())); // buyer funding note secret nk (native_nu reads it after the path)
    sig(&mut s, fund);
    let chosen_f = f["chosenF"].as_u64().unwrap();
    s.write(&chosen_f);
    note(&mut s, &f["buyerRecvA"]);
    sig(&mut s, &f["buyerRecvA"]);
    if chosen_f < f["maxFill"].as_u64().unwrap() {
        let r = &f["refund"];
        note(&mut s, r);
        sig(&mut s, r);
    }
    let si = &f["sellerIn"];
    note(&mut s, si);
    s.write(&hexv(f["sellerOwner"].as_str().unwrap()));
    s.write(&si["leafIndex"].as_u64().unwrap());
    for p in si["path"].as_array().unwrap() {
        s.write(&hexv(p.as_str().unwrap()));
    }
    s.write(&hexv(si["nk"].as_str().unwrap())); // seller input secret nk (native_nu reads it after the path, before amount)
    s.write(&si["amount"].as_u64().unwrap());
    sig(&mut s, si);
    let has_change = f["sellerHasChange"].as_u64().unwrap() as u8;
    s.write(&has_change);
    if has_change == 1 {
        note(&mut s, &f["sellerChange"]);
        sig(&mut s, &f["sellerChange"]);
    }
    note(&mut s, &f["sellerRecvB"]);
    sig(&mut s, &f["sellerRecvB"]);
    s.write(&f["deadline"].as_u64().unwrap_or(0)); // op_deadline (guest main.rs:917)
    s.write(&f["fee"].as_u64().unwrap_or(0)); // seller-payment relay fee in asset_b (0 = self-settle), last read
    s
}

fn main() {
    let f: serde_json::Value = serde_json::from_str(
        &std::fs::read_to_string(
            std::env::var("OP_FILE")
                .unwrap_or_else(|_| "/root/work/cxfer/fixtures/bid_op.json".to_string()),
        )
        .unwrap(),
    )
    .unwrap();
    let mut stdin = build_stdin(&f);
    // CP-04: feed keccak256("") memo hashes; the guest reads exactly its (leaves+lock_leaves) count, tests settle with matching empty memos.
    { let empty = "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"; let mh: Vec<String> = f.get("memoHashes").and_then(|v| v.as_array()).map(|a| a.iter().filter_map(|x| x.as_str().map(|s| s.to_string())).collect()).unwrap_or_default(); if f.get("memoHashes").is_some() { for h in &mh { stdin.write(&hexv(h)); } } else { for _ in 0..64usize { stdin.write(&hexv(empty)); } } }

    // Execute only (no proof): validates the witness and writes the guest's exact public output.
    let client = ProverClient::builder().light().build();
    let (public_values, report) = client.execute(Elf::Static(ELF), stdin).run().expect("execute failed");
    println!("EXECUTE_OK cycles={} pv_bytes={}", report.total_instruction_count(), public_values.as_slice().len());
    std::fs::write(std::env::var("PV_OUT").unwrap_or("public_values.hex".into()), hex::encode(public_values.as_slice())).unwrap();
}
