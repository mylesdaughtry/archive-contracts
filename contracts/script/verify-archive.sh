#!/usr/bin/env bash
# Verifies the deployed Archive series on Etherscan: the renderer, factory, sale, token and board, then every piece.
# (`forge script --verify` can't do the pieces: the factory creates them, not the script.)
#
#   cd contracts
#   ETHERSCAN_API_KEY=... RPC=https://... bash script/verify-archive.sh            # uses deployments/archive-1.json
#   DRY=1 RPC=... bash script/verify-archive.sh                                    # print the commands, send nothing
#
# Constructor arguments are read from the chain (sale, token) and from the deployments file (pieces), so they always
# match what was deployed. Pieces are submitted without waiting; Etherscan processes them in the background (check
# with `forge verify-check`). Rerunning skips contracts Etherscan already has verified.
set -euo pipefail
F=${DEPLOYMENTS:-deployments/archive-1.json}
: "${RPC:?set RPC to a mainnet RPC URL}"
[ -n "${DRY:-}" ] || : "${ETHERSCAN_API_KEY:?set ETHERSCAN_API_KEY (free at etherscan.io/myapikey)}"
[ -f "$F" ] || { echo "no $F: deploy first (forge script ... --broadcast writes it)"; exit 1; }

field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$F" "$1"; }
pool=$(field pool); renderer=$(field renderer); factory=$(field factory); sale=$(field sale); token=$(field token); artist=$(field artist)
board=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("board", "0x0000000000000000000000000000000000000000"))' "$F")
chain=$(cast chain-id --rpc-url "$RPC")
[ "$chain" = "$(field chainId)" ] || { echo "RPC is chain $chain, but $F is for chain $(field chainId)"; exit 1; }

verify() { # address, contract, [abi-encoded constructor args]
  local cmd=(forge verify-contract "$1" "$2" --chain "$chain" --via-ir --num-of-optimizations 1 --compiler-version 0.8.36)
  [ -n "${3:-}" ] && cmd+=(--constructor-args "$3")
  if [ -n "${DRY:-}" ]; then echo "${cmd[*]}"; return; fi
  "${cmd[@]}" --etherscan-api-key "$ETHERSCAN_API_KEY" ${WATCH:+--watch} || echo "!! $2 at $1 was not accepted (see above); rerun to retry"
}

echo "== shared contracts"
verify "$renderer" src/ArchiveRenderer.sol:ArchiveRenderer
verify "$factory" src/ArchiveFactory.sol:ArchiveFactory "$(cast abi-encode 'f(address,address)' "$pool" "$renderer")"
size=$(cast call --rpc-url "$RPC" "$sale" 'SIZE()(uint32)')
verify "$sale" src/ArchiveSale.sol:ArchiveSale "$(cast abi-encode 'f(address,address,uint32)' "$factory" "$artist" "$size")"
if [ "$token" != "0x0000000000000000000000000000000000000000" ]; then
  name=$(cast call --rpc-url "$RPC" "$token" 'name()(string)' | sed 's/^"//; s/"$//')
  symbol=$(cast call --rpc-url "$RPC" "$token" 'symbol()(string)' | sed 's/^"//; s/"$//')
  reserve=$(cast call --rpc-url "$RPC" "$token" 'RESERVE()(address)')
  team=$(cast call --rpc-url "$RPC" "$token" 'TEAM()(address)')
  router=$(cast call --rpc-url "$RPC" "$token" 'ROUTER()(address)')
  per=$(cast call --rpc-url "$RPC" "$token" 'PER_MINIMUM()(uint256)' | awk '{print $1}')
  max=$(cast call --rpc-url "$RPC" "$token" 'MAX_SHARES()(uint256)' | awk '{print $1}')
  bps=$(cast call --rpc-url "$RPC" "$token" 'RESERVE_BPS()(uint256)' | awk '{print $1}')
  verify "$token" src/ArchiveToken.sol:ArchiveToken \
    "$(cast abi-encode 'f(string,string,address,address,address,address,uint256,uint256,uint256)' "$name" "$symbol" "$sale" "$reserve" "$team" "$router" "$per" "$max" "$bps")"
fi
if [ "$board" != "0x0000000000000000000000000000000000000000" ]; then
  verify "$board" src/ArchiveBoard.sol:ArchiveBoard "$(cast abi-encode 'f(address)' "$sale")"
fi

echo "== pieces"
python3 -c 'import json,sys
for p in json.load(open(sys.argv[1]))["pieces"]: print(p["seed"], p["address"], p["constructorArgs"])' "$F" |
while read -r seed address args; do
  echo "N° $(printf %03d "$seed")"
  verify "$address" src/ArchiveEdition.sol:ArchiveEdition "$args"
  [ -n "${DRY:-}" ] || sleep 0.25 # Etherscan allows a few requests a second on a free key
done
echo "done: pieces submitted; Etherscan shows each as verified once it has processed it"
