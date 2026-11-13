#!/usr/bin/env bash
# Run the fee splitter against a real SNS on PocketIC.
#
# 1. Install the splitter under NNS root before any SNS exists.
# 2. Launch the SNS from its sns_init.yaml, with the splitter as a dapp canister.
# 3. Check that the splitter binds itself.
# 4. Run several periods against the real SNS governance, the ICP ledger and the CMC.
# 5. Change the shares by DAO proposal.
# 6. Claim as neuron controllers.
# 7. Check that the buy-back burns on a real ICRC ledger.
#
# The NNS and SNS modules are the ones live on mainnet. The ckBTC and MENES stand-ins use
# the SNS ledger module.
#
# Usage:
#   SIM_ASSETS=<dir> IC_CHECKOUT=<dir> SNS_INIT_YAML=<file> run_sns_sim.sh [splitter.wasm]
#
#   SIM_ASSETS    directory holding bin/pocket-ic-server and the modules
#   MODULES_DIR   the module directory (default: $SIM_ASSETS/wasms-mainnet)
#   IC_CHECKOUT   a dfinity/ic checkout with mpv_fee_splitter_sns.rs in
#                 rs/nervous_system/integration_tests/tests/
#   SNS_INIT_YAML the sns_init.yaml to launch; its dapp canisters must include the
#                 splitter's id and the two shielded ledgers' ids
#   MOCKS_DIR     the built test modules (default: build/test)
#   REPORT_JSON   optional: where to write the per-check report
set -euo pipefail
SIM_ASSETS="${SIM_ASSETS:?set SIM_ASSETS}"; IC_CHECKOUT="${IC_CHECKOUT:?set IC_CHECKOUT}"
SNS_INIT_YAML="${SNS_INIT_YAML:?set SNS_INIT_YAML}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
abs(){ echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }
SPLITTER="$(abs "${1:-$REPO_ROOT/build/splitter.wasm}")"
MOCKS="$(cd "${MOCKS_DIR:-$REPO_ROOT/build/test}" && pwd)"
SIM_ASSETS="$(cd "$SIM_ASSETS" && pwd)"; SNS_INIT_YAML="$(abs "$SNS_INIT_YAML")"
W="${MODULES_DIR:-$SIM_ASSETS/wasms-mainnet}"
[ -d "$W" ] || { echo "no such module directory: $W" >&2; exit 1; }

export MAINNET_REGISTRY_CANISTER_WASM_PATH="${REGISTRY_WASM:-$W/registry.wasm.gz}"
export MAINNET_GOVERNANCE_CANISTER_WASM_PATH="$W/governance.wasm.gz"
export MAINNET_ICP_LEDGER_CANISTER_WASM_PATH="$W/ledger.wasm.gz"
export MAINNET_ROOT_CANISTER_WASM_PATH="$W/root.wasm.gz"
export MAINNET_LIFELINE_CANISTER_WASM_PATH="$W/lifeline.wasm.gz"
export MAINNET_SNS_WASM_CANISTER_WASM_PATH="$W/sns-wasm.wasm.gz"
export MAINNET_NODE_REWARDS_CANISTER_WASM_PATH="$W/node-rewards.wasm.gz"
export MAINNET_CYCLES_MINTING_CANISTER_WASM_PATH="$W/cycles-minting.wasm.gz"
export MAINNET_SNS_ROOT_CANISTER_WASM_PATH="$W/sns_root.wasm.gz"
export MAINNET_SNS_GOVERNANCE_CANISTER_WASM_PATH="$W/sns_governance.wasm.gz"
export MAINNET_SNS_SWAP_CANISTER_WASM_PATH="$W/swap.wasm.gz"
export MAINNET_IC_ICRC1_LEDGER_WASM_PATH="$W/sns_ledger.wasm.gz"
export MAINNET_IC_ICRC1_ARCHIVE_WASM_PATH="$W/sns_archive.wasm.gz"
export MAINNET_IC_ICRC1_INDEX_NG_WASM_PATH="$W/sns_index.wasm.gz"
export POCKET_IC_BIN="$SIM_ASSETS/bin/pocket-ic-server"
export MENESE_SNS_INIT_YAML="$SNS_INIT_YAML" MPV_SPLITTER_WASM="$SPLITTER" MPV_MOCKS_DIR="$MOCKS"
[ -n "${REPORT_JSON:-}" ] && { mkdir -p "$(dirname "$REPORT_JSON")"; export MPV_REPORT_JSON="$(abs "$REPORT_JSON")"; }
export RUST_BACKTRACE=1
echo "splitter: sha256 $(sha256sum "$SPLITTER" | cut -d' ' -f1)"
cd "$IC_CHECKOUT"
exec nice -n 10 cargo test --release --test mpv_fee_splitter_sns -p ic-nervous-system-integration-tests \
    -- --nocapture --test-threads=1
