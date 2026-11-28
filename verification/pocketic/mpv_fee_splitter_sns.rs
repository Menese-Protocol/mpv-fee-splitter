//! The MPV fee splitter against the real SNS, on PocketIC: the NNS and SNS modules live on
//! mainnet, the MPV sns_init.yaml, the real ICP ledger and CMC, and the ICRC-1 ledger module
//! standing in for ckBTC and for MENES.
//!
//! The splitter is created and installed BEFORE the SNS exists, controlled by NNS Root, and
//! listed among the dapp canisters of the CreateServiceNervousSystem proposal, as it will be
//! on mainnet. It must bind to the SNS on its own after genesis. Then several periods run;
//! after each one every neuron's credit is recomputed here from the splitter's published
//! weights and governance's own ballots; the voting-power oracle used for that is itself
//! checked against the voting power governance writes into ballots. The DAO registers the
//! splitter's generic functions and changes the shares by proposal; permissioned principals
//! claim; a vote-only hotkey cannot.
//!
//! The shielded ledgers at 3pwrb and g5hy5 are the fee-rail mock (test/MockZk.mo) holding
//! real ICP and real stand-in ckBTC; the real zk_ledger module is exercised in the zk
//! ledger's own battery (docs/LEDGER-PATCH.md). The pool is test/MockPool.mo.
//!
//! Environment: as run_redemption_sim.sh for the NNS/SNS modules, plus MENESE_SNS_INIT_YAML,
//! MPV_SPLITTER_WASM, MPV_MOCKS_DIR, MPV_REPORT_JSON (optional).
//! MPV_UPGRADE_FROM_WASM (optional): install that module first, and upgrade it to
//! MPV_SPLITTER_WASM by an SNS UpgradeSnsControlledCanister proposal after the first period;
//! every later check runs on the upgraded module.

use candid::types::value::{IDLArgs, IDLValue};
use candid::{CandidType, Decode, Deserialize, Encode, Nat, Principal, idl_hash};
use ic_base_types::PrincipalId;
use ic_icrc1_ledger::{FeatureFlags, InitArgsBuilder, LedgerArgument};
use ic_ledger_core::Tokens;
use ic_nervous_system_agent::{helpers::sns as sns_agent_helpers, pocketic_impl::PocketIcAgent, sns::governance::GovernanceCanister};
use ic_nervous_system_common_test_utils::wasm_helpers::SMALLEST_VALID_WASM_BYTES;
use ic_nervous_system_integration_tests::pocket_ic_helpers::{NnsInstaller, add_wasms_to_sns_wasm, nns, sns};
use ic_nns_constants::{CYCLES_MINTING_CANISTER_ID, GOVERNANCE_CANISTER_ID, LEDGER_CANISTER_ID, ROOT_CANISTER_ID, SNS_WASM_CANISTER_ID};
use ic_nns_governance_api::CreateServiceNervousSystem;
use ic_sns_governance_api::pb::v1 as sns_pb;
use ic_sns_swap::pb::v1::Lifecycle;
use icp_ledger::{AccountIdentifier, DEFAULT_TRANSFER_FEE};
use icrc_ledger_types::icrc1::account::Account as IcrcAccount;
use pocket_ic::{PocketIcBuilder, nonblocking::PocketIc};
use std::collections::{BTreeMap, BTreeSet};
use std::path::PathBuf;
use std::time::Duration;

const DAY: u64 = 86_400;
const HOUR: u64 = 3_600;
const ICP_FEE: u128 = 10_000;
const BTC_FEE: u128 = 10;
const FIRST_PARTICIPANT: u64 = 1_000;
const PERMISSION_VOTE: i32 = 4;
const PERMISSION_DISBURSE: i32 = 5;
const PERMISSION_DISBURSE_MATURITY: i32 = 8;

// ── Candid text in, generic values out ───────────────────────────────────────────────

fn encode_or_panic(text: &str) -> Vec<u8> {
    let args = candid_parser::parse_idl_args(text).unwrap_or_else(|err| panic!("bad candid text {text}: {err}"));
    args.to_bytes().unwrap()
}

fn decode_or_panic(bytes: &[u8]) -> IDLValue {
    let args = IDLArgs::from_bytes(bytes).unwrap();
    args.args.into_iter().next().unwrap_or(IDLValue::Null)
}

fn field<'a>(value: &'a IDLValue, name: &str) -> &'a IDLValue {
    let IDLValue::Record(fields) = value else {
        panic!("not a record (looking for {name}): {value}");
    };
    let hash = idl_hash(name);
    let found = fields.iter().find(|f| f.id.get_id() == hash);
    let Some(found) = found else {
        panic!("no field {name} in {value}");
    };
    &found.val
}

fn variant<'a>(value: &'a IDLValue, name: &str) -> Option<&'a IDLValue> {
    let IDLValue::Variant(v) = value else {
        return None;
    };
    if v.0.id.get_id() == idl_hash(name) { Some(&v.0.val) } else { None }
}

fn to_u128(value: &IDLValue) -> u128 {
    match value {
        IDLValue::Nat(n) => n.0.to_string().parse::<u128>().unwrap(),
        IDLValue::Int(i) => i.0.to_string().parse::<u128>().unwrap(),
        IDLValue::Nat64(n) => *n as u128,
        IDLValue::Nat32(n) => *n as u128,
        IDLValue::Nat8(n) => *n as u128,
        IDLValue::Number(s) => s.parse::<u128>().unwrap(),
        other => panic!("not a number: {other}"),
    }
}

fn to_opt(value: &IDLValue) -> Option<&IDLValue> {
    match value {
        IDLValue::Opt(inner) => Some(inner),
        IDLValue::None | IDLValue::Null => None,
        other => Some(other),
    }
}

fn to_vec(value: &IDLValue) -> Vec<IDLValue> {
    match value {
        IDLValue::Vec(items) => items.clone(),
        other => panic!("not a vec: {other}"),
    }
}

fn to_text(value: &IDLValue) -> String {
    match value {
        IDLValue::Text(t) => t.clone(),
        other => format!("{other}"),
    }
}

fn to_bool(value: &IDLValue) -> bool {
    matches!(value, IDLValue::Bool(true))
}

fn blob_text(bytes: &[u8]) -> String {
    let escaped = bytes.iter().map(|b| format!("\\{b:02x}")).collect::<String>();
    format!("blob \"{escaped}\"")
}

fn hex_of(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
}

fn account_text(owner: Principal, subaccount: Option<&[u8]>) -> String {
    match subaccount {
        Some(s) => format!("record {{ owner = principal \"{owner}\"; subaccount = opt {} }}", blob_text(s)),
        None => format!("record {{ owner = principal \"{owner}\"; subaccount = null }}"),
    }
}

// ── Checks ───────────────────────────────────────────────────────────────────────────

struct Checks {
    results: Vec<(String, bool, String)>,
}

impl Checks {
    fn new() -> Self {
        Self { results: Vec::new() }
    }
    fn check(&mut self, id: &str, name: &str, passed: bool, detail: impl Into<String>) {
        let detail = detail.into();
        eprintln!("  {} {id:<5} {name}  {detail}", if passed { "ok  " } else { "FAIL" });
        self.results.push((format!("{id} {name}"), passed, detail));
    }
    fn eq<T: PartialEq + std::fmt::Debug>(&mut self, id: &str, name: &str, got: T, want: T) {
        let passed = got == want;
        self.check(id, name, passed, format!("got {got:?}, want {want:?}"));
    }
}


// ── Calls ────────────────────────────────────────────────────────────────────────────

async fn try_update(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, args: &str) -> Result<IDLValue, String> {
    match pic.update_call(canister, sender, method, encode_or_panic(args)).await {
        Ok(bytes) => Ok(decode_or_panic(&bytes)),
        Err(reject) => Err(format!("{reject:?}")),
    }
}

async fn update_or_panic(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, args: &str) -> IDLValue {
    try_update(pic, canister, sender, method, args).await.unwrap_or_else(|err| panic!("{method} on {canister}: {err}"))
}

async fn query_or_panic(pic: &PocketIc, canister: Principal, method: &str, args: &str) -> IDLValue {
    match pic.query_call(canister, Principal::anonymous(), method, encode_or_panic(args)).await {
        Ok(bytes) => decode_or_panic(&bytes),
        Err(reject) => panic!("{method} on {canister}: {reject:?}"),
    }
}

async fn typed_update<A: CandidType, R: CandidType + for<'a> Deserialize<'a>>(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, arg: &A) -> Result<R, String> {
    match pic.update_call(canister, sender, method, Encode!(arg).unwrap()).await {
        Ok(bytes) => Ok(Decode!(&bytes, R).unwrap()),
        Err(reject) => Err(format!("{reject:?}")),
    }
}

async fn now_seconds(pic: &PocketIc) -> u64 {
    pic.get_time().await.as_nanos_since_unix_epoch() / 1_000_000_000
}

async fn balance(pic: &PocketIc, ledger: Principal, owner: Principal, subaccount: Option<&[u8]>) -> u128 {
    to_u128(&query_or_panic(pic, ledger, "icrc1_balance_of", &format!("({})", account_text(owner, subaccount))).await)
}

async fn icrc_transfer_or_panic(pic: &PocketIc, ledger: Principal, from: Principal, to: Principal, amount: u128) {
    let r = update_or_panic(pic, ledger, from, "icrc1_transfer", &format!(
        "(record {{ to = {}; amount = {amount} : nat; fee = null; memo = null; from_subaccount = null; created_at_time = null }})",
        account_text(to, None)
    )).await;
    assert!(variant(&r, "Ok").is_some(), "transfer of {amount} on {ledger} failed: {r}");
}

#[derive(CandidType, Deserialize)]
struct UpdateIcpXdrConversionRatePayload {
    data_source: String,
    timestamp_seconds: u64,
    xdr_permyriad_per_icp: u64,
}

// ── Governance ───────────────────────────────────────────────────────────────────────

async fn list_all_neurons(pic: &PocketIc, governance: PrincipalId) -> Vec<sns_pb::Neuron> {
    let canister = GovernanceCanister::new(governance);
    let mut all = Vec::<sns_pb::Neuron>::new();
    let mut start_page_at: Option<sns_pb::NeuronId> = None;
    loop {
        let page = canister
            .list_neurons(pic, sns_pb::ListNeurons { limit: 100, start_page_at: start_page_at.clone(), of_principal: None })
            .await
            .unwrap()
            .neurons;
        let page_len = page.len();
        if let Some(last) = page.last() {
            start_page_at = last.id.clone();
        }
        all.extend(page);
        if page_len < 100 {
            return all;
        }
    }
}

async fn manage_neuron(pic: &PocketIc, governance: Principal, sender: Principal, request: sns_pb::ManageNeuron) -> Result<sns_pb::ManageNeuronResponse, String> {
    typed_update(pic, governance, sender, "manage_neuron", &request).await
}

/// Neurons that may vote, each with a principal holding Vote on it.
async fn list_voters(pic: &PocketIc, governance: PrincipalId, minimum_delay: u64) -> Vec<(sns_pb::NeuronId, PrincipalId)> {
    let now = now_seconds(pic).await;
    let mut voters = Vec::new();
    for neuron in list_all_neurons(pic, governance).await {
        if dissolve_delay_at(&neuron, now) < minimum_delay {
            continue;
        }
        let voter = neuron.permissions.iter().find(|p| p.permission_type.contains(&PERMISSION_VOTE)).and_then(|p| p.principal);
        let Some(voter) = voter else { continue };
        voters.push((neuron.id.clone().unwrap(), voter));
    }
    voters
}

async fn submit_and_vote(pic: &PocketIc, governance: Principal, voters: &[(sns_pb::NeuronId, PrincipalId)], proposal: sns_pb::Proposal) -> Result<u64, String> {
    let proposer = &voters[0];
    let response = manage_neuron(pic, governance, Principal::from(proposer.1), sns_pb::ManageNeuron {
        subaccount: proposer.0.id.clone(),
        command: Some(sns_pb::manage_neuron::Command::MakeProposal(proposal)),
    })
    .await?;
    let id = match response.command {
        Some(sns_pb::manage_neuron_response::Command::MakeProposal(made)) => made.proposal_id.ok_or("no proposal id")?.id,
        Some(sns_pb::manage_neuron_response::Command::Error(error)) => return Err(error.error_message),
        other => return Err(format!("unexpected reply {other:?}")),
    };
    for (neuron_id, voter) in voters.iter().skip(1) {
        let _vote = manage_neuron(pic, governance, Principal::from(*voter), sns_pb::ManageNeuron {
            subaccount: neuron_id.id.clone(),
            command: Some(sns_pb::manage_neuron::Command::RegisterVote(sns_pb::manage_neuron::RegisterVote {
                proposal: Some(sns_pb::ProposalId { id }),
                vote: 1,
            })),
        })
        .await;
    }
    Ok(id)
}

async fn get_proposal(pic: &PocketIc, governance: Principal, id: u64) -> sns_pb::ProposalData {
    let response = sns::governance::get_proposal(pic, PrincipalId::from(governance), sns_pb::ProposalId { id }, PrincipalId::new_anonymous())
        .await
        .unwrap();
    let Some(sns_pb::get_proposal_response::Result::Proposal(data)) = response.result else {
        panic!("get_proposal {id}: {:?}", response.result);
    };
    data
}

fn dissolve_delay_at(neuron: &sns_pb::Neuron, now: u64) -> u64 {
    match neuron.dissolve_state {
        Some(sns_pb::neuron::DissolveState::DissolveDelaySeconds(d)) => d,
        Some(sns_pb::neuron::DissolveState::WhenDissolvedTimestampSeconds(t)) => t.saturating_sub(now),
        None => 0,
    }
}

/// Voting power, written out here from rs/sns/governance/src/neuron.rs
/// (Neuron::voting_power), independently of the splitter's Logic.mo.
fn voting_power_oracle(neuron: &sns_pb::Neuron, now: u64, p: &sns_pb::NervousSystemParameters) -> u128 {
    let stake = (neuron.cached_neuron_stake_e8s.saturating_sub(neuron.neuron_fees_e8s) + neuron.staked_maturity_e8s_equivalent.unwrap_or(0)) as u128;
    let max_d = p.max_dissolve_delay_seconds.unwrap() as u128;
    let max_a = p.max_neuron_age_for_age_bonus.unwrap() as u128;
    let d = (dissolve_delay_at(neuron, now) as u128).min(max_d);
    let d_stake = stake + if max_d > 0 { stake * d * p.max_dissolve_delay_bonus_percentage.unwrap() as u128 / (100 * max_d) } else { 0 };
    let a = (now.saturating_sub(neuron.aging_since_timestamp_seconds) as u128).min(max_a);
    let ad_stake = d_stake + if max_a > 0 { d_stake * a * p.max_age_bonus_percentage.unwrap() as u128 / (100 * max_a) } else { 0 };
    ad_stake * neuron.voting_power_percentage_multiplier as u128 / 100
}

fn neuron_hex(neuron: &sns_pb::Neuron) -> String {
    hex_of(&neuron.id.as_ref().unwrap().id)
}

/// Shares in the order stakers, buy-back, DAO treasury, voters, private holders.
fn splitter_config_text(shares: (u64, u64, u64, u64, u64)) -> String {
    format!(
        "record {{ shares = record {{ stakersBps = {} : nat; buybackBps = {} : nat; daoBps = {} : nat; votersBps = {} : nat; shieldedBps = {} : nat }}; \
         periodSeconds = {DAY} : nat; cycleFloor = 1_000_000_000_000_000_000 : nat; cycleTarget = 1_000_000_000_000_000_000 : nat; \
         maxCyclesIcpPerPeriod = 100_000_000 : nat; buyMinE8s = 1_000_000 : nat; buyMaxE8s = 5_000_000 : nat; \
         buyDelayMinSeconds = 600 : nat; buyDelayMaxSeconds = 1_800 : nat; maxIcpE8sPerMenes = 2_000_000 : nat; \
         ballotReadSeconds = 600 : nat }}",
        shares.0, shares.1, shares.2, shares.3, shares.4
    )
}

fn period_totals(period: &IDLValue, token: Principal) -> IDLValue {
    for t in to_vec(field(period, "totals")) {
        if matches!(field(&t, "token"), IDLValue::Principal(p) if *p == token) {
            return t;
        }
    }
    panic!("no totals for {token}");
}

// ── The run ──────────────────────────────────────────────────────────────────────────

/// Rounds with the clock standing still, so every call in flight is answered before the
/// clock jumps. The splitter sits at its mainnet id, on another subnet than the shielded
/// ledgers, so its calls to them take several rounds; a jump of an hour in the middle of one
/// would expire its 300-second deadline, which real time never does.
async fn drain(pic: &PocketIc) {
    for _ in 0..12 {
        pic.tick().await;
    }
}

struct Run {
    pic: PocketIc,
    checks: Checks,
    splitter: Principal,
    /// The holder canister: neurons it holds permissions on earn nothing.
    holder: Principal,
    governance: Principal,
    btc: Principal,
    menes: Principal,
    zk_icp: Principal,
    zk_btc: Principal,
    payer: Principal,
    minter: Principal,
    /// A canister that forwards calls: the splitter takes reconcile from canisters only.
    proxy: Principal,
    /// Ballots as governance reported them, kept by this test (governance clears them later).
    ballots: BTreeMap<u64, BTreeMap<String, u128>>,
    verified_periods: usize,
    /// Per verified period: (proposals shared, neurons credited a voter share).
    shared: BTreeMap<usize, (usize, usize)>,
    /// The module to upgrade to by SNS proposal, when the run starts from an earlier one.
    upgrade_to: Option<Vec<u8>>,
    init_arg: Vec<u8>,
    sns_root: Principal,
}

fn gz_or_panic(var: &str) -> Vec<u8> {
    let path = std::env::var(var).unwrap_or_else(|_| panic!("{var} is not set"));
    std::fs::read(&path).unwrap_or_else(|err| panic!("could not read {path}: {err}"))
}

async fn install_icrc_ledger(pic: &PocketIc, symbol: &str, minter: Principal, fee: u64) -> Principal {
    let wasm = gz_or_panic("MAINNET_IC_ICRC1_LEDGER_WASM_PATH");
    let init = InitArgsBuilder::with_symbol_and_name(symbol, format!("{symbol} stand-in"))
        .with_minting_account(IcrcAccount { owner: minter, subaccount: None })
        .with_transfer_fee(fee)
        .with_decimals(8)
        .with_feature_flags(FeatureFlags { icrc2: true, icrc152: false })
        .build();
    let app = pic.topology().await.get_app_subnets()[0];
    let id = pic.create_canister_on_subnet(None, None, app).await;
    pic.add_cycles(id, 100_000_000_000_000).await;
    pic.install_canister(id, wasm, Encode!(&LedgerArgument::Init(init)).unwrap(), None).await;
    id
}

#[tokio::test]
async fn mpv_fee_splitter_against_the_sns() {
    let yaml_path = PathBuf::from(std::env::var("MENESE_SNS_INIT_YAML").expect("MENESE_SNS_INIT_YAML"));
    let splitter_wasm = std::fs::read(std::env::var("MPV_SPLITTER_WASM").expect("MPV_SPLITTER_WASM")).unwrap();
    let upgrade_from = std::env::var("MPV_UPGRADE_FROM_WASM").ok().map(|p| std::fs::read(p).expect("MPV_UPGRADE_FROM_WASM"));
    let installed_wasm = upgrade_from.clone().unwrap_or_else(|| splitter_wasm.clone());
    let mocks = PathBuf::from(std::env::var("MPV_MOCKS_DIR").expect("MPV_MOCKS_DIR"));
    let mock = |name: &str| std::fs::read(mocks.join(format!("{name}.wasm"))).unwrap();
    let mut checks = Checks::new();
    eprintln!("=== MPV fee splitter against the SNS modules live on mainnet ===");
    eprintln!("module: {} bytes, sha256 {}", splitter_wasm.len(), hex_of(&ic_crypto_sha2::Sha256::hash(&splitter_wasm)));

    // ── Launch: NNS, SNS-W, the dapp canisters, the splitter, then the SNS ──────────
    let mut csns: CreateServiceNervousSystem = ic_sns_cli::read_create_service_nervous_system_from_init_yaml(&yaml_path).unwrap();
    let swap_parameters = csns.swap_parameters.clone().unwrap();
    let participant_count = swap_parameters.minimum_participants.unwrap();
    let min_raise = swap_parameters.minimum_direct_participation_icp.unwrap().e8s.unwrap();
    let min_each = swap_parameters.minimum_participant_icp.unwrap().e8s.unwrap();
    let max_each = swap_parameters.maximum_participant_icp.unwrap().e8s.unwrap();
    let each = min_raise.div_ceil(participant_count).max(min_each).min(max_each);
    let participants = (0..participant_count).map(|i| PrincipalId::new_user_test_id(FIRST_PARTICIPANT + i)).collect::<Vec<PrincipalId>>();
    let payer = PrincipalId::new_user_test_id(900);
    let minter = Principal::from(PrincipalId::new_user_test_id(901));

    let pic = PocketIcBuilder::new().with_nns_subnet().with_sns_subnet().with_application_subnet().build_async().await;
    let mut balances = participants.iter().map(|p| (AccountIdentifier::new(*p, None), Tokens::from_e8s(each + DEFAULT_TRANSFER_FEE.get_e8s()))).collect::<Vec<(AccountIdentifier, Tokens)>>();
    balances.push((AccountIdentifier::new(payer, None), Tokens::from_e8s(100_000 * 100_000_000)));
    let mut installer = NnsInstaller::default();
    installer.with_mainnet_nns_canister_versions();
    installer.with_cycles_minting_canister();
    installer.with_ledger_balances(balances);
    installer.install(&pic).await;
    add_wasms_to_sns_wasm(&pic, true /* mainnet SNS canisters */).await.unwrap();

    let btc = install_icrc_ledger(&pic, "ckBTC", minter, BTC_FEE as u64).await;
    let menes = install_icrc_ledger(&pic, "MENES", minter, 10_000).await;
    let app = pic.topology().await.get_app_subnets()[0];
    let pool = pic.create_canister_on_subnet(None, None, app).await;
    pic.add_cycles(pool, 100_000_000_000_000).await;
    pic.install_canister(pool, mock("MockPool"), encode_or_panic(&format!("(record {{ icp = principal \"{}\"; menes = principal \"{menes}\" }})", LEDGER_CANISTER_ID.get().0)), None).await;
    icrc_transfer_or_panic(&pic, menes, minter, pool, 1_000_000_000_000_000).await;

    let root_settings = ic_management_canister_types::CanisterSettings { controllers: Some(vec![ROOT_CANISTER_ID.get().0]), ..Default::default() };
    let zk_icp_id = Principal::from_text("3pwrb-oiaaa-aaaao-bbqba-cai").unwrap();
    let zk_btc_id = Principal::from_text("g5hy5-3yaaa-aaaao-bbsea-cai").unwrap();
    // The splitter's own id on mainnet, and the holder canister's: both dapp canisters of the
    // SNS. The splitter is installed at its id; the holder canister is left empty here (its
    // own run is in the menese-redemption repository).
    let splitter_id = Principal::from_text("2t23t-taaaa-aaaae-ahfoa-cai").unwrap();
    let holder_id = Principal::from_text("ecx5m-jaaaa-aaaak-qzfyq-cai").unwrap();
    let mut dapps = Vec::<PrincipalId>::new();
    let (mut zk_icp, mut zk_btc) = (None, None);
    let mut splitter_at = None;
    for canister in csns.dapp_canisters.clone() {
        let requested = Principal::from(canister.id.unwrap());
        let id = match pic.create_canister_with_id(Some(ROOT_CANISTER_ID.get().0), Some(root_settings.clone()), requested).await {
            Ok(id) => id,
            Err(_) => pic.create_canister_on_subnet(Some(ROOT_CANISTER_ID.get().0), Some(root_settings.clone()), app).await,
        };
        if requested == splitter_id {
            splitter_at = Some(id);
            continue;
        }
        pic.add_cycles(id, 100_000_000_000_000).await;
        let (wasm, arg) = if requested == zk_icp_id {
            zk_icp = Some(id);
            (mock("MockZk"), encode_or_panic(&format!("(record {{ token = principal \"{}\"; admin = principal \"{}\" }})", LEDGER_CANISTER_ID.get().0, Principal::from(payer))))
        } else if requested == zk_btc_id {
            zk_btc = Some(id);
            (mock("MockZk"), encode_or_panic(&format!("(record {{ token = principal \"{btc}\"; admin = principal \"{}\" }})", Principal::from(payer))))
        } else {
            (SMALLEST_VALID_WASM_BYTES.to_vec(), vec![])
        };
        pic.install_canister(id, wasm, arg, Some(ROOT_CANISTER_ID.get().0)).await;
        dapps.push(PrincipalId::from(id));
    }
    let (zk_icp, zk_btc) = (zk_icp.expect("3pwrb is not among the dapp canisters"), zk_btc.expect("g5hy5 is not among the dapp canisters"));

    // The splitter: installed at its id before the SNS exists, controlled by NNS Root.
    let splitter = splitter_at.expect("2t23t is not among the dapp canisters");
    pic.add_cycles(splitter, 1_000_000_000_000_000).await;
    let icp = LEDGER_CANISTER_ID.get().0;
    let init = format!(
        "(record {{ icpLedger = principal \"{icp}\"; cmc = principal \"{}\"; snsWasm = principal \"{}\"; menesLedger = principal \"{menes}\"; \
         menesPool = principal \"{pool}\"; holderCanister = principal \"{holder_id}\"; ledgers = vec {{ record {{ zkLedger = principal \"{zk_icp}\"; token = principal \"{icp}\" }}; \
         record {{ zkLedger = principal \"{zk_btc}\"; token = principal \"{btc}\" }} }}; config = {} }})",
        CYCLES_MINTING_CANISTER_ID.get().0, SNS_WASM_CANISTER_ID.get().0, splitter_config_text((6_500, 2_000, 1_000, 500, 0))
    );
    let init_arg = encode_or_panic(&init);
    pic.install_canister(splitter, installed_wasm.clone(), init_arg.clone(), Some(ROOT_CANISTER_ID.get().0)).await;
    dapps.push(PrincipalId::from(splitter));
    csns.dapp_canisters = dapps.iter().map(|id| ic_nervous_system_proto::pb::v1::Canister { id: Some(*id) }).collect();
    let status = pic.canister_status(splitter, Some(ROOT_CANISTER_ID.get().0)).await.unwrap();
    checks.eq("B0", "the installed module hash is the given module's sha256 (what voters check)", status.module_hash.map(|h| hex_of(&h)), Some(hex_of(&ic_crypto_sha2::Sha256::hash(&installed_wasm))));
    for _ in 0..4 {
        pic.advance_time(Duration::from_secs(16)).await;
        pic.tick().await;
    }
    let b = query_or_panic(&pic, splitter, "getBinding", "()").await;
    checks.check("B1", "before the SNS exists the splitter is unbound (NNS Root is no SNS root)", to_opt(field(&b, "binding")).is_none(), to_text(field(&b, "note")));

    let (sns, _) = nns::governance::propose_to_deploy_sns_and_wait(&pic, csns.clone(), "mpv").await;
    let governance = Principal::from(sns.governance.canister_id);
    for _ in 0..4 {
        pic.advance_time(Duration::from_secs(16)).await;
        pic.tick().await;
    }
    let b = query_or_panic(&pic, splitter, "getBinding", "()").await;
    checks.check("B2", "while the swap runs it is not bound: NNS Root is still a co-controller", to_opt(field(&b, "binding")).is_none(), to_text(field(&b, "note")));
    let mut during = pic.get_controllers(splitter).await;
    during.sort();
    let mut want = vec![Principal::from(sns.root.canister_id), ROOT_CANISTER_ID.get().0];
    want.sort();
    checks.eq("B3", "during the swap its controllers are SNS root and NNS Root (as SNS-W sets them)", during, want);
    checks.eq("B4", "no period while the swap runs", to_u128(field(&query_or_panic(&pic, splitter, "status", "()").await, "nextPeriodAt")), 0);

    sns::swap::await_swap_lifecycle(&pic, sns.swap.canister_id, Lifecycle::Open).await.unwrap();
    for p in &participants {
        let agent = PocketIcAgent::new(&pic, *p);
        sns_agent_helpers::participate_in_swap(&agent, ic_nervous_system_agent::sns::swap::SwapCanister::new(sns.swap.canister_id), Tokens::from_e8s(each), swap_parameters.confirmation_text.clone())
            .await
            .unwrap();
    }
    let due = sns::swap::get_init(&pic, sns.swap.canister_id).await.init.unwrap().swap_due_timestamp_seconds.unwrap();
    drain(&pic).await;
    pic.advance_time(Duration::from_secs((due + DAY).saturating_sub(now_seconds(&pic).await))).await;
    for _ in 0..40 {
        pic.tick().await;
    }
    sns::swap::await_swap_finalization_status(&pic, sns.swap.canister_id, sns::swap::SwapFinalizationStatus::Committed).await.unwrap();
    eprintln!("swap committed: {} participants", participants.len());
    // The splitter tries to bind on its own timer; give it up to 40 timer rounds.
    let mut rounds = 0;
    let b = loop {
        pic.advance_time(Duration::from_secs(16)).await;
        pic.tick().await;
        pic.tick().await;
        rounds += 1;
        let b = query_or_panic(&pic, splitter, "getBinding", "()").await;
        if to_opt(field(&b, "binding")).is_some() || rounds >= 40 {
            break b;
        }
    };
    eprintln!("bound after {rounds} timer rounds");
    let bound = to_opt(field(&b, "binding")).cloned();
    let bound_ok = bound.as_ref().is_some_and(|x| {
        matches!(field(x, "governance"), IDLValue::Principal(p) if *p == governance)
            && matches!(field(x, "root"), IDLValue::Principal(p) if *p == Principal::from(sns.root.canister_id))
            && matches!(field(x, "ledger"), IDLValue::Principal(p) if *p == Principal::from(sns.ledger.canister_id))
    });
    checks.check("B5", "once the swap committed it bound itself to this SNS's root, governance and ledger, with no admin", bound_ok, to_text(field(&b, "note")));
    checks.eq("B6", "its only controller is now SNS root", pic.get_controllers(splitter).await, vec![Principal::from(sns.root.canister_id)]);

    let proxy = pic.create_canister_on_subnet(None, None, app).await;
    pic.add_cycles(proxy, 100_000_000_000_000).await;
    pic.install_canister(proxy, mock("Proxy"), encode_or_panic("()"), None).await;
    let mut run = Run {
        pic, checks, splitter, governance, btc, menes, zk_icp, zk_btc,
        holder: holder_id, payer: Principal::from(payer), minter, proxy, ballots: BTreeMap::new(), verified_periods: 0, shared: BTreeMap::new(),
        upgrade_to: upgrade_from.is_some().then(|| splitter_wasm.clone()), init_arg, sns_root: Principal::from(sns.root.canister_id),
    };
    run.main_sequence(icp, sns.governance.canister_id).await;
}

impl Run {
    /// What an upgrade must keep: the binding, every recorded period's split, the config, and
    /// the books' claim and DAO lines. (The buy-back lines are left out: a buy may run while the
    /// proposal executes.)
    async fn digest(&self) -> String {
        let b = query_or_panic(&self.pic, self.splitter, "getBinding", "()").await;
        let n = self.period_count().await;
        let periods = to_vec(&query_or_panic(&self.pic, self.splitter, "periods", &format!("(0 : nat, {n} : nat)")).await).clone();
        let mut out = format!("binding {}\n", field(&b, "binding"));
        for r in &periods {
            for t in &to_vec(field(r, "totals")) {
                out += &format!("period {} {} {:?}\n", to_u128(field(r, "index")), field(t, "token"),
                    ["shareable", "stakers", "buyback", "dao", "voters"].map(|f| to_u128(field(t, f))));
            }
        }
        let cfg = query_or_panic(&self.pic, self.splitter, "getConfig", "()").await;
        let c = field(&cfg, "config");
        let sh = field(c, "shares");
        out += &format!("shares {:?}\n", ["stakersBps", "buybackBps", "daoBps", "votersBps"].map(|f| to_u128(field(sh, f))));
        out += &format!("config {:?}\n", ["periodSeconds", "cycleFloor", "cycleTarget", "maxCyclesIcpPerPeriod", "buyMinE8s", "buyMaxE8s", "maxIcpE8sPerMenes", "ballotReadSeconds"].map(|f| to_u128(field(c, f))));
        for line in &to_vec(&query_or_panic(&self.pic, self.splitter, "books", "()").await) {
            out += &format!("books {} {:?}\n", field(line, "token"), ["owed", "daoReserve", "paidClaims", "paidTreasury"].map(|f| to_u128(field(line, f))));
        }
        out
    }

    /// Advance the clock in short steps, so root's background install finishes.
    async fn settle(&self, steps: usize) {
        for _ in 0..steps {
            self.pic.advance_time(Duration::from_secs(1)).await;
            self.pic.tick().await;
        }
    }

    async fn module_hash(&self) -> Option<String> {
        self.pic.canister_status(self.splitter, Some(self.sns_root)).await.unwrap().module_hash.map(|h| hex_of(&h))
    }

    /// Submit an upgrade of the splitter, vote it through, and wait for it to execute or fail.
    async fn propose_upgrade(&self, voters: &[(sns_pb::NeuronId, PrincipalId)], wasm: &[u8], keep: bool) -> (u64, bool, String) {
        let proposal = sns_pb::Proposal {
            title: "Upgrade the fee splitter".to_string(),
            summary: "The private holders' share and the deposit campaign.".to_string(),
            url: String::new(),
            action: Some(sns_pb::proposal::Action::UpgradeSnsControlledCanister(sns_pb::UpgradeSnsControlledCanister {
                canister_id: Some(PrincipalId::from(self.splitter)),
                new_canister_wasm: wasm.to_vec(),
                canister_upgrade_arg: Some(self.init_arg.clone()),
                mode: Some(3), // Upgrade
                chunked_canister_wasm: None,
                canister_upgrade_options: keep.then_some(sns_pb::upgrade_sns_controlled_canister::CanisterUpgradeOptions {
                    skip_pre_upgrade: None,
                    wasm_memory_persistence: Some(1), // Keep
                }),
            })),
        };
        let id = submit_and_vote(&self.pic, self.governance, voters, proposal).await.expect("upgrade proposal");
        for _ in 0..240 {
            self.pic.advance_time(Duration::from_secs(5)).await;
            self.pic.tick().await;
            let d = get_proposal(&self.pic, self.governance, id).await;
            if d.executed_timestamp_seconds > 0 {
                return (id, true, String::new());
            }
            if d.failed_timestamp_seconds > 0 {
                return (id, false, format!("{:?}", d.failure_reason));
            }
        }
        (id, false, "neither executed nor failed".to_string())
    }

    async fn upgrade_by_proposal(&mut self, voters: &[(sns_pb::NeuronId, PrincipalId)], new: Vec<u8>) {
        let old_hash = self.module_hash().await;
        let new_hash = hex_of(&ic_crypto_sha2::Sha256::hash(&new));
        let before = self.digest().await;
        // SNS root acknowledges change_canister and installs in the background, so governance
        // marks a dapp upgrade executed once root has accepted it, whatever the install does.
        // Without the persistence option the management canister refuses to upgrade a module
        // with enhanced orthogonal persistence: the proposal reads executed, and the module and
        // the state stay as they were. Only the module hash tells.
        let (p0, done0, why0) = self.propose_upgrade(voters, &new, false).await;
        // Like every proposal, its votes are shared by the splitter; the period checks track it.
        self.ballots.insert(p0, BTreeMap::new());
        self.settle(120).await;
        let hash0 = self.module_hash().await;
        self.checks.check(
            "UG0",
            "an upgrade proposal without wasm_memory_persistence is marked executed, yet the module and the state are unchanged",
            done0 && hash0 == old_hash && self.digest().await == before,
            format!("proposal {p0} executed={done0} {why0}; module {hash0:?}"),
        );
        let (p1, done1, why1) = self.propose_upgrade(voters, &new, true).await;
        self.ballots.insert(p1, BTreeMap::new());
        let mut hash1 = self.module_hash().await;
        for _ in 0..120 {
            if hash1.as_deref() == Some(new_hash.as_str()) {
                break;
            }
            self.settle(1).await;
            hash1 = self.module_hash().await;
        }
        self.checks.check("UG1", "the upgrade proposal with wasm_memory_persistence = keep is marked executed", done1, format!("proposal {p1} {why1}"));
        self.checks.eq("UG2", "the module is now the new build (read from the IC)", hash1, Some(new_hash));
        let after = self.digest().await;
        self.checks.check("UG3", "binding, every recorded period, the config and the claim and DAO books kept exactly", after == before, if after == before { String::new() } else { format!("before:\n{before}\nafter:\n{after}") });
        let cfg = query_or_panic(&self.pic, self.splitter, "getConfig", "()").await;
        let books = to_vec(&query_or_panic(&self.pic, self.splitter, "books", "()").await).clone();
        let fresh = to_u128(field(field(field(&cfg, "config"), "shares"), "shieldedBps")) == 0
            && books.iter().all(|l| to_u128(field(l, "shieldedReserve")) == 0 && to_u128(field(l, "paidYield")) == 0 && to_opt(field(l, "yieldAccount")).is_none());
        self.checks.check("UG4", "the new lines start empty: the private holders' share 0, its reserve and paid line 0, no yield account", fresh, "");
        let periods_ok = {
            let n = self.period_count().await;
            to_vec(&query_or_panic(&self.pic, self.splitter, "periods", &format!("(0 : nat, {n} : nat)")).await)
                .iter()
                .all(|r| to_vec(field(r, "totals")).iter().all(|t| to_u128(field(t, "shielded")) == 0))
        };
        self.checks.check("UG5", "every period recorded before the upgrade shows a 0 private holders' share", periods_ok, "");
    }

    async fn status(&self) -> IDLValue {
        query_or_panic(&self.pic, self.splitter, "status", "()").await
    }

    async fn period_count(&self) -> usize {
        to_u128(field(&self.status().await, "period")) as usize
    }

    /// Fees earned by the shielded ledgers since the last period.
    async fn earn_fees(&self, icp: Principal, icp_e8s: u128, btc_units: u128) {
        icrc_transfer_or_panic(&self.pic, icp, self.payer, self.zk_icp, icp_e8s).await;
        update_or_panic(&self.pic, self.zk_icp, self.payer, "addRevenue", &format!("({icp_e8s} : nat)")).await;
        icrc_transfer_or_panic(&self.pic, self.btc, self.minter, self.zk_btc, btc_units).await;
        update_or_panic(&self.pic, self.zk_btc, self.payer, "addRevenue", &format!("({btc_units} : nat)")).await;
    }

    /// Keep this test's own copy of the ballots of every proposal it tracks.
    async fn read_ballots(&mut self) {
        let ids = self.ballots.keys().cloned().collect::<Vec<u64>>();
        for id in ids {
            let data = get_proposal(&self.pic, self.governance, id).await;
            if data.ballots.is_empty() {
                continue;
            }
            let used = data
                .ballots
                .iter()
                .filter(|(_, b)| b.vote == 1 || b.vote == 2)
                .map(|(k, b)| (k.clone(), b.voting_power as u128))
                .collect::<BTreeMap<String, u128>>();
            self.ballots.insert(id, used);
        }
    }

    /// One hour on, the splitter's timer running; verify any period that finished.
    async fn hour(&mut self, icp: Principal, governance_id: PrincipalId) {
        drain(&self.pic).await;
        self.pic.advance_time(Duration::from_secs(HOUR - 48)).await;
        for _ in 0..3 {
            self.pic.advance_time(Duration::from_secs(16)).await;
            self.pic.tick().await;
            self.pic.tick().await;
        }
        self.read_ballots().await;
        while self.verified_periods < self.period_count().await {
            let k = self.verified_periods;
            self.verify_period(k, icp, governance_id).await;
            self.verified_periods += 1;
            self.earn_fees(icp, 1_000_000_000, 100_000).await;
        }
    }

    /// Every neuron's credit in period k, recomputed from the splitter's published weights and
    /// governance's own ballots, and the weights recomputed from governance's neurons.
    async fn verify_period(&mut self, k: usize, icp: Principal, governance_id: PrincipalId) {
        eprintln!("\n-- period {k} --");
        let record = to_vec(&query_or_panic(&self.pic, self.splitter, "periods", &format!("({k} : nat, 1 : nat)")).await)[0].clone();
        let snap = to_opt(&query_or_panic(&self.pic, self.splitter, "snapshot", "()").await).cloned().expect("no snapshot");
        let at = to_u128(field(&snap, "at")) as u64;
        let weights = to_vec(field(&snap, "weights"))
            .iter()
            .map(|e| {
                let IDLValue::Record(pair) = e else { panic!("weight entry {e}") };
                (to_text(&pair[0].val), to_u128(&pair[1].val))
            })
            .collect::<BTreeMap<String, u128>>();
        let params = sns::governance::get_nervous_system_parameters(&self.pic, governance_id).await;
        let min_delay = params.neuron_minimum_dissolve_delay_to_vote_seconds.unwrap();
        let neurons = list_all_neurons(&self.pic, governance_id).await;
        // Neurons the holder canister controls, read from governance here, independently of
        // the splitter.
        let holder = PrincipalId::from(self.holder);
        let held = neurons
            .iter()
            .filter(|n| n.permissions.iter().any(|p| p.principal == Some(holder) && !p.permission_type.is_empty()))
            .map(neuron_hex)
            .collect::<BTreeSet<String>>();
        let reported = to_vec(field(&snap, "heldByHolder")).iter().map(to_text).collect::<BTreeSet<String>>();
        self.checks.check(
            &format!("S{k}h"),
            "the nine genesis neurons the holder canister controls (read from governance) are exactly the ones the splitter passed over",
            reported == held && held.len() == 9,
            format!("{} held, {} passed over", held.len(), reported.len()),
        );
        let oracle = neurons
            .iter()
            .filter(|n| !held.contains(&neuron_hex(n)))
            .filter(|n| dissolve_delay_at(n, at) >= min_delay)
            .map(|n| (neuron_hex(n), voting_power_oracle(n, at, &params)))
            .filter(|(_, vp)| *vp > 0)
            .collect::<BTreeMap<String, u128>>();
        self.checks.eq(&format!("S{k}a"), "the splitter's snapshot period is this period", to_u128(field(&snap, "period")) as usize, k);
        self.checks.check(
            &format!("S{k}b"),
            "every eligible neuron's weight equals the SNS formula (independent oracle), and no other neuron has one",
            weights == oracle,
            format!("{} weighted of {} neurons; minimum delay {min_delay} s", weights.len(), neurons.len()),
        );
        let assigned = {
            let mut ids = Vec::new();
            for id in self.ballots.keys() {
                let r = to_opt(&query_or_panic(&self.pic, self.splitter, "ballotRecord", &format!("({id} : nat64)")).await).cloned();
                if let Some(r) = r {
                    if to_opt(field(&r, "period")).map(to_u128) == Some(k as u128) {
                        ids.push(*id);
                    }
                }
            }
            ids
        };
        let mut voter_weights = BTreeMap::<String, u128>::new();
        for id in &assigned {
            for (n, vp) in &self.ballots[id] {
                if held.contains(n) {
                    continue;
                }
                *voter_weights.entry(n.clone()).or_insert(0) += vp;
            }
        }
        self.checks.eq(&format!("S{k}c"), "the proposals this period shared, as the splitter recorded them", to_u128(field(&record, "proposals")) as usize, assigned.len());
        self.shared.insert(k, (assigned.len(), voter_weights.len()));
        let w_total = weights.values().sum::<u128>();
        let u_total = voter_weights.values().sum::<u128>();
        for (token, name) in [(icp, "ICP"), (self.btc, "ckBTC")] {
            let totals = period_totals(&record, token);
            let (stakers, voters) = (to_u128(field(&totals, "stakers")), to_u128(field(&totals, "voters")));
            let mut mismatches = Vec::<String>::new();
            let mut expected_sum = 0u128;
            let all_ids = weights.keys().chain(voter_weights.keys()).cloned().collect::<BTreeSet<String>>();
            for id in &all_ids {
                let s = if w_total == 0 { 0 } else { stakers * weights.get(id).copied().unwrap_or(0) / w_total };
                let v = if u_total == 0 { 0 } else { voters * voter_weights.get(id).copied().unwrap_or(0) / u_total };
                let want = s + v;
                expected_sum += want;
                let bytes = (0..id.len()).step_by(2).map(|i| u8::from_str_radix(&id[i..i + 2], 16).unwrap()).collect::<Vec<u8>>();
                let accounts = to_vec(&query_or_panic(&self.pic, self.splitter, "neuronAccounts", &format!("({})", blob_text(&bytes))).await);
                let got = accounts
                    .iter()
                    .find_map(|e| {
                        let IDLValue::Record(pair) = e else { return None };
                        let IDLValue::Principal(p) = &pair[0].val else { return None };
                        if *p != token || to_u128(field(&pair[1].val, "lastPeriod")) as usize != k { return None }
                        Some(to_u128(field(&pair[1].val, "lastAmount")))
                    })
                    .unwrap_or(0);
                if got != want {
                    mismatches.push(format!("{}: got {got} want {want}", &id[..8]));
                }
            }
            let recorded = to_u128(field(&totals, "stakersRecorded")) + to_u128(field(&totals, "votersRecorded"));
            self.checks.check(
                &format!("S{k}d-{name}"),
                "every neuron's credit this period = floor(stakers x w / W) + floor(voters x u / U)",
                mismatches.is_empty() && recorded == expected_sum,
                format!("{} neurons, {} voters, stakers {stakers}, voters {voters}; {}", all_ids.len(), voter_weights.len(), mismatches.iter().take(3).cloned().collect::<Vec<String>>().join(", ")),
            );
        }
        // Every read must hold; a read taken while a transfer is in flight is not "consistent"
        // (both sides are not the same moment), so read again until one is.
        let mut always_held = true;
        let mut rows = Vec::new();
        for _ in 0..20 {
            let arg = Encode!(&self.splitter, &"reconcile".to_string(), &encode_or_panic("()")).unwrap();
            let reply = self.pic.update_call(self.proxy, Principal::anonymous(), "call", arg).await.unwrap_or_else(|e| panic!("reconcile via the proxy: {e:?}"));
            rows = to_vec(&decode_or_panic(&Decode!(&reply, Vec<u8>).unwrap()));
            for r in &rows {
                let IDLValue::Principal(token) = field(r, "token") else { panic!("token") };
                let bal = balance(&self.pic, *token, self.splitter, None).await;
                let (owed, res, fly, unc) = (to_u128(field(r, "owed")), to_u128(field(r, "reserves")), to_u128(field(r, "inFlight")), to_u128(field(r, "uncertain")));
                always_held &= unc <= fly && bal >= owed + res && bal + unc >= owed + res + fly;
            }
            if rows.iter().all(|r| to_bool(field(r, "consistent")) && to_u128(field(r, "uncertain")) == 0) {
                break;
            }
            // Let the splitter's timer finish what is in flight.
            self.pic.advance_time(Duration::from_secs(16)).await;
            self.pic.tick().await;
            self.pic.tick().await;
        }
        let holds = always_held && rows.iter().all(|r| to_bool(field(r, "consistent")) && to_u128(field(r, "uncertain")) == 0);
        self.checks.check(&format!("S{k}e"), "the books hold for every token, on every read and on a consistent one", holds && rows.len() == 2, rows.iter().map(|r| format!("{r}")).collect::<Vec<String>>().join(" | ").replace('\n', " "));
    }

    async fn main_sequence(&mut self, icp: Principal, governance_id: PrincipalId) {
        let pic = &self.pic;
        let payload = UpdateIcpXdrConversionRatePayload { data_source: "mpv-fee-splitter-sim".to_string(), timestamp_seconds: now_seconds(pic).await, xdr_permyriad_per_icp: 50_000 };
        let rate: Result<Result<(), String>, String> = typed_update(pic, CYCLES_MINTING_CANISTER_ID.get().0, GOVERNANCE_CANISTER_ID.get().0, "set_icp_xdr_conversion_rate", &payload).await;
        assert!(matches!(rate, Ok(Ok(()))), "set rate: {rate:?}");
        for zk in [self.zk_icp, self.zk_btc] {
            update_or_panic(pic, zk, self.payer, "setRecipient", &format!("(opt {})", account_text(self.splitter, None))).await;
            update_or_panic(pic, zk, self.payer, "refreshFee", "()").await;
        }
        self.earn_fees(icp, 1_000_000_000, 100_000).await;
        let treasury_before = balance(&self.pic, icp, self.governance, None).await;

        // The first period, then the DAO registers the splitter's config function.
        while self.verified_periods < 1 {
            self.hour(icp, governance_id).await;
        }
        let record = to_vec(&query_or_panic(&self.pic, self.splitter, "periods", "(0 : nat, 1 : nat)").await)[0].clone();
        if std::env::var("MPV_DEBUG").is_ok() {
            eprintln!("DEBUG period 0 record: {record}");
        }
        let tops = to_vec(field(&record, "topUps"));
        let topped = tops.iter().filter(|t| to_opt(field(t, "result")).map(to_text).unwrap_or_default().contains("topped up")).count();
        self.checks.check("Y1", "the real CMC accepted the splitter's top-ups (TPUP memo, CMC subaccount, notify)", topped >= 1 && topped == tops.len(), format!("{topped} of {}", tops.len()));
        let dao_icp = to_u128(field(&period_totals(&record, icp), "dao"));
        self.checks.eq("Y2", "the ICP DAO share reached the SNS treasury, less one fee", balance(&self.pic, icp, self.governance, None).await - treasury_before, dao_icp - ICP_FEE);

        let minimum = sns::governance::get_nervous_system_parameters(&self.pic, governance_id).await.neuron_minimum_dissolve_delay_to_vote_seconds.unwrap();
        let voters = list_voters(&self.pic, governance_id, minimum).await;
        eprintln!("{} neurons may vote", voters.len());
        if let Some(new) = self.upgrade_to.clone() {
            self.upgrade_by_proposal(&voters, new).await;
        }
        let register = sns_pb::Proposal {
            title: "Register the fee splitter's config function".to_string(),
            summary: "Lets the DAO change the fee splitter's shares, period and limits.".to_string(),
            url: String::new(),
            action: Some(sns_pb::proposal::Action::AddGenericNervousSystemFunction(sns_pb::NervousSystemFunction {
                id: 1_100,
                name: "fee splitter: update config".to_string(),
                description: Some("dao_update_config".to_string()),
                function_type: Some(sns_pb::nervous_system_function::FunctionType::GenericNervousSystemFunction(
                    sns_pb::nervous_system_function::GenericNervousSystemFunction {
                        target_canister_id: Some(PrincipalId::from(self.splitter)),
                        target_method_name: Some("dao_update_config".to_string()),
                        validator_canister_id: Some(PrincipalId::from(self.splitter)),
                        validator_method_name: Some("validate_update_config".to_string()),
                        topic: Some(sns_pb::topics::Topic::ApplicationBusinessLogic),
                    },
                )),
            })),
        };
        let p1 = submit_and_vote(&self.pic, self.governance, &voters, register).await.expect("register proposal");
        self.ballots.insert(p1, BTreeMap::new());
        {
            // The voting-power oracle the weight checks use, against governance's own numbers: each
            // ballot carries the neuron's voting power at the proposal's creation.
            let data = get_proposal(&self.pic, self.governance, p1).await;
            let params = sns::governance::get_nervous_system_parameters(&self.pic, governance_id).await;
            let neurons = list_all_neurons(&self.pic, governance_id).await;
            let at = data.proposal_creation_timestamp_seconds;
            let mut mismatches = Vec::new();
            for (id, ballot) in &data.ballots {
                let n = neurons.iter().find(|n| &neuron_hex(n) == id).expect("ballot of an unknown neuron");
                let want = voting_power_oracle(n, at, &params);
                if want != ballot.voting_power as u128 {
                    mismatches.push(format!("{}: governance {} oracle {want}", &id[..8], ballot.voting_power));
                }
            }
            self.checks.check("O1", "the voting-power oracle equals governance's own ballot voting power for every eligible neuron", mismatches.is_empty() && !data.ballots.is_empty(), format!("{} ballots; {}", data.ballots.len(), mismatches.iter().take(3).cloned().collect::<Vec<String>>().join(", ")));
        }
        let mut executed = false;
        for _ in 0..(8 * 24) {
            self.hour(icp, governance_id).await;
            if get_proposal(&self.pic, self.governance, p1).await.executed_timestamp_seconds > 0 { executed = true; break; }
        }
        self.checks.check("D1", "the DAO registered dao_update_config with its validator", executed, format!("proposal {p1}"));

        // The yield account: the DAO registers the function, refuses an account the pool does not
        // name, and sets the one it does.
        let register_yield = sns_pb::Proposal {
            title: "Register the fee splitter's yield account function".to_string(),
            summary: "Lets the DAO name where the private holders' share is paid.".to_string(),
            url: String::new(),
            action: Some(sns_pb::proposal::Action::AddGenericNervousSystemFunction(sns_pb::NervousSystemFunction {
                id: 1_101,
                name: "fee splitter: set yield account".to_string(),
                description: Some("dao_set_yield_account".to_string()),
                function_type: Some(sns_pb::nervous_system_function::FunctionType::GenericNervousSystemFunction(
                    sns_pb::nervous_system_function::GenericNervousSystemFunction {
                        target_canister_id: Some(PrincipalId::from(self.splitter)),
                        target_method_name: Some("dao_set_yield_account".to_string()),
                        validator_canister_id: Some(PrincipalId::from(self.splitter)),
                        validator_method_name: Some("validate_set_yield_account".to_string()),
                        topic: Some(sns_pb::topics::Topic::ApplicationBusinessLogic),
                    },
                )),
            })),
        };
        let p3 = submit_and_vote(&self.pic, self.governance, &voters, register_yield).await.expect("register yield proposal");
        self.ballots.insert(p3, BTreeMap::new());
        let mut executed = false;
        for _ in 0..(8 * 24) {
            self.hour(icp, governance_id).await;
            if get_proposal(&self.pic, self.governance, p3).await.executed_timestamp_seconds > 0 { executed = true; break; }
        }
        self.checks.check("D6", "the DAO registered dao_set_yield_account with its validator", executed, format!("proposal {p3}"));
        // The campaign's two functions, as proposals 4 and 5 register them, at the ids the
        // proposals use (1100-1103, clear of the swap package's 1000-1016).
        for (id, method, validator, check) in [(1_102u64, "dao_open_campaign", "validate_open_campaign", "D11"), (1_103u64, "dao_close_campaign", "validate_close_campaign", "D12")] {
            let reg = sns_pb::Proposal {
                title: format!("Register the fee splitter method {method}"),
                summary: format!("Lets the DAO call the fee splitter's {method}."),
                url: String::new(),
                action: Some(sns_pb::proposal::Action::AddGenericNervousSystemFunction(sns_pb::NervousSystemFunction {
                    id,
                    name: format!("fee splitter: {method}"),
                    description: Some(method.to_string()),
                    function_type: Some(sns_pb::nervous_system_function::FunctionType::GenericNervousSystemFunction(
                        sns_pb::nervous_system_function::GenericNervousSystemFunction {
                            target_canister_id: Some(PrincipalId::from(self.splitter)),
                            target_method_name: Some(method.to_string()),
                            validator_canister_id: Some(PrincipalId::from(self.splitter)),
                            validator_method_name: Some(validator.to_string()),
                            topic: Some(sns_pb::topics::Topic::ApplicationBusinessLogic),
                        },
                    )),
                })),
            };
            let pr = submit_and_vote(&self.pic, self.governance, &voters, reg).await.expect("register campaign function");
            self.ballots.insert(pr, BTreeMap::new());
            let mut executed = false;
            for _ in 0..(8 * 24) {
                self.hour(icp, governance_id).await;
                if get_proposal(&self.pic, self.governance, pr).await.executed_timestamp_seconds > 0 { executed = true; break; }
            }
            self.checks.check(check, &format!("the DAO registered {method} with its validator, as function {id}"), executed, format!("proposal {pr}"));
        }
        {
            // The four functions as governance lists them: each id with its method and validator.
            let listed = query_or_panic(&self.pic, self.governance, "list_nervous_system_functions", "()").await;
            let fns = to_vec(field(&listed, "functions"));
            let want = [(1_100u128, "dao_update_config", "validate_update_config"), (1_101, "dao_set_yield_account", "validate_set_yield_account"), (1_102, "dao_open_campaign", "validate_open_campaign"), (1_103, "dao_close_campaign", "validate_close_campaign")];
            let all = want.iter().all(|(id, m, v)| {
                fns.iter().any(|f| to_u128(field(f, "id")) == *id && {
                    let t = format!("{f}");
                    t.contains(&format!("\"{m}\"")) && t.contains(&format!("\"{v}\"")) && t.contains(&self.splitter.to_text())
                })
            });
            let none_in_swap_range = fns.iter().all(|f| !(1_000..=1_016).contains(&to_u128(field(f, "id"))));
            self.checks.check("D13", "governance lists the four splitter functions at 1100-1103, each with its method and validator on the splitter, and none in 1000-1016", all && none_in_swap_range, format!("{} functions", fns.len()));
        }
        let named = query_or_panic(&self.pic, self.zk_icp, "yield_account", "()").await;
        let yield_sub: Vec<u8> = match to_opt(field(&named, "subaccount")) {
            Some(IDLValue::Blob(b)) => b.clone(),
            Some(IDLValue::Vec(v)) => v.iter().map(|x| match x { IDLValue::Nat8(n) => *n, _ => panic!("subaccount byte") }).collect(),
            other => panic!("the pool's yield account has no subaccount: {other:?}"),
        };
        let blob = |b: &[u8]| b.iter().map(|x| format!("\\{x:02x}")).collect::<String>();
        let setting = |sub: &[u8]| format!("(record {{ token = principal \"{icp}\"; to = opt record {{ owner = principal \"{}\"; subaccount = opt blob \"{}\" }} }})", self.zk_icp, blob(sub));
        let wrong = sns_pb::Proposal {
            title: "A yield account the pool does not name".to_string(), summary: "Refused by the validator.".to_string(), url: String::new(),
            action: Some(sns_pb::proposal::Action::ExecuteGenericNervousSystemFunction(sns_pb::ExecuteGenericNervousSystemFunction {
                function_id: 1_101, payload: encode_or_panic(&setting(&[3u8; 32])),
            })),
        };
        let refused = submit_and_vote(&self.pic, self.governance, &voters, wrong).await;
        self.checks.check("D7", "governance refuses a yield account the pool does not name", refused.as_ref().is_err_and(|e| e.contains("another account")), format!("{refused:?}"));
        let set = sns_pb::Proposal {
            title: "Pay the private holders' ICP share to the pool".to_string(), summary: "The account the pool names.".to_string(), url: String::new(),
            action: Some(sns_pb::proposal::Action::ExecuteGenericNervousSystemFunction(sns_pb::ExecuteGenericNervousSystemFunction {
                function_id: 1_101, payload: encode_or_panic(&setting(&yield_sub)),
            })),
        };
        let p4 = submit_and_vote(&self.pic, self.governance, &voters, set).await.expect("yield proposal");
        self.ballots.insert(p4, BTreeMap::new());
        let mut executed = false;
        for _ in 0..(8 * 24) {
            self.hour(icp, governance_id).await;
            if get_proposal(&self.pic, self.governance, p4).await.executed_timestamp_seconds > 0 { executed = true; break; }
        }
        let books = to_vec(&query_or_panic(&self.pic, self.splitter, "books", "()").await).clone();
        let icp_line = books.iter().find(|b| matches!(field(b, "token"), IDLValue::Principal(p) if *p == icp)).expect("books line").clone();
        let set_to = to_opt(field(&icp_line, "yieldAccount")).cloned();
        self.checks.check(
            "D8",
            "the DAO set the ICP yield account to the one the pool names",
            executed && set_to.as_ref().is_some_and(|a| matches!(field(a, "owner"), IDLValue::Principal(p) if *p == self.zk_icp)),
            format!("proposal {p4}; {set_to:?}"),
        );
        let yield_before = balance(&self.pic, icp, self.zk_icp, Some(&yield_sub)).await;
        self.checks.eq("D8b", "the pool's yield account holds nothing before the share changes", yield_before, 0);

        // A share change the validator refuses never reaches a vote.
        let bad = sns_pb::Proposal {
            title: "Bad shares".to_string(), summary: "Shares that do not add up.".to_string(), url: String::new(),
            action: Some(sns_pb::proposal::Action::ExecuteGenericNervousSystemFunction(sns_pb::ExecuteGenericNervousSystemFunction {
                function_id: 1_100, payload: encode_or_panic(&format!("({})", splitter_config_text((5_000, 3_000, 1_500, 400, 0)))),
            })),
        };
        let refused = submit_and_vote(&self.pic, self.governance, &voters, bad).await;
        self.checks.check("D2", "governance refuses a proposal the splitter's validator rejects", refused.as_ref().is_err_and(|e| e.contains("10,000")), format!("{refused:?}"));

        let change = sns_pb::Proposal {
            title: "Shares 65/20/0/5/10".to_string(), summary: "The DAO's 10% to private holders.".to_string(), url: String::new(),
            action: Some(sns_pb::proposal::Action::ExecuteGenericNervousSystemFunction(sns_pb::ExecuteGenericNervousSystemFunction {
                function_id: 1_100, payload: encode_or_panic(&format!("({})", splitter_config_text((6_500, 2_000, 0, 500, 1_000)))),
            })),
        };
        let p2 = submit_and_vote(&self.pic, self.governance, &voters, change).await.expect("share proposal");
        self.ballots.insert(p2, BTreeMap::new());
        let mut executed = false;
        for _ in 0..(8 * 24) {
            self.hour(icp, governance_id).await;
            if get_proposal(&self.pic, self.governance, p2).await.executed_timestamp_seconds > 0 { executed = true; break; }
        }
        let cfg = query_or_panic(&self.pic, self.splitter, "getConfig", "()").await;
        let sh = field(field(&cfg, "config"), "shares");
        self.checks.check("D3", "the DAO's proposal changed the shares to 65/20/0/5/10", executed && to_u128(field(sh, "daoBps")) == 0 && to_u128(field(sh, "shieldedBps")) == 1_000 && to_u128(field(sh, "buybackBps")) == 2_000, format!("proposal {p2}"));
        let changed_at = self.period_count().await;
        while self.verified_periods < changed_at + 2 {
            self.hour(icp, governance_id).await;
        }
        let later = to_vec(&query_or_panic(&self.pic, self.splitter, "periods", &format!("({} : nat, 1 : nat)", changed_at + 1)).await)[0].clone();
        let t = period_totals(&later, icp);
        let s = to_u128(field(&t, "shareable"));
        self.checks.eq(
            "D4",
            "the next period splits 65/20/0/5/10 (buy-back, DAO, voters, private holders)",
            (to_u128(field(&t, "buyback")), to_u128(field(&t, "dao")), to_u128(field(&t, "voters")), to_u128(field(&t, "shielded"))),
            (s * 2_000 / 10_000, 0, s * 500 / 10_000, s * 1_000 / 10_000),
        );
        // The private holders' share, end to end: every period's ICP share reached the account the
        // pool names (the real ICP ledger), less one fee; ckBTC, with no yield account, stays in
        // its reserve.
        while to_bool(field(&query_or_panic(&self.pic, self.splitter, "status", "()").await, "active")) {
            self.hour(icp, governance_id).await;
        }
        let count = self.period_count().await;
        let all = to_vec(&query_or_panic(&self.pic, self.splitter, "periods", &format!("(0 : nat, {count} : nat)")).await).clone();
        // What leaves the splitter for a period is its whole share (the paid counters count the
        // splitter's own debit, fee included, as `paidTreasury` does); the pool receives it less
        // one fee.
        let (mut debit_icp, mut want_icp, mut want_btc, mut paid_periods) = (0u128, 0u128, 0u128, 0usize);
        for r in &all {
            let si = to_u128(field(&period_totals(r, icp), "shielded"));
            if si > ICP_FEE { debit_icp += si; want_icp += si - ICP_FEE; paid_periods += 1; }
            want_btc += to_u128(field(&period_totals(r, self.btc), "shielded"));
        }
        let books = to_vec(&query_or_panic(&self.pic, self.splitter, "books", "()").await).clone();
        let line = |t: Principal| books.iter().find(|b| matches!(field(b, "token"), IDLValue::Principal(p) if *p == t)).expect("books line").clone();
        let (bi, bb) = (line(icp), line(self.btc));
        let got = balance(&self.pic, icp, self.zk_icp, Some(&yield_sub)).await;
        self.checks.check(
            "D9",
            "the private holders' ICP share reached the pool's yield account on the ICP ledger: received == every period's share less one fee; the splitter's paid line == every period's share; nothing left in the reserve",
            paid_periods >= 2 && got == want_icp && to_u128(field(&bi, "paidYield")) == debit_icp && to_u128(field(&bi, "shieldedReserve")) == 0,
            format!("{paid_periods} periods; ledger {got} want {want_icp}; paid {} want {debit_icp}; reserve {}", to_u128(field(&bi, "paidYield")), to_u128(field(&bi, "shieldedReserve"))),
        );
        self.checks.check(
            "D10",
            "ckBTC has no yield account: its private holders' share is all in its reserve, none paid",
            want_btc > 0 && to_u128(field(&bb, "shieldedReserve")) == want_btc && to_u128(field(&bb, "paidYield")) == 0,
            format!("reserve {}, want {want_btc}", to_u128(field(&bb, "shieldedReserve"))),
        );
        // Both proposals close (4-day voting period) and their votes are shared in a later period.
        let mut assigned = BTreeMap::<u64, usize>::new();
        for _ in 0..(10 * 24) {
            for id in [p1, p2] {
                if !assigned.contains_key(&id) {
                    let r = to_opt(&query_or_panic(&self.pic, self.splitter, "ballotRecord", &format!("({id} : nat64)")).await).cloned();
                    if let Some(k) = r.as_ref().and_then(|r| to_opt(field(r, "period")).map(to_u128)) {
                        assigned.insert(id, k as usize);
                    }
                }
            }
            if assigned.len() == 2 && assigned.values().all(|k| *k < self.verified_periods) {
                break;
            }
            self.hour(icp, governance_id).await;
        }
        let voted = assigned.values().map(|k| self.shared.get(k).copied().unwrap_or((0, 0))).collect::<Vec<(usize, usize)>>();
        self.checks.check(
            "D5",
            "both proposals' votes were shared in a verified period, with every voter credited exactly (S<k>d)",
            assigned.len() == 2 && voted.iter().all(|(p, v)| *p >= 1 && *v >= 1),
            format!("periods {assigned:?}; (proposals, voters) {voted:?}"),
        );

        // ── Claims by permissioned principals ─────────────────────────────────────
        let neurons = list_all_neurons(&self.pic, governance_id).await;
        let mut claimed = 0;
        let mut refused_hotkey = false;
        for n in neurons.iter().take(400) {
            let id = n.id.as_ref().unwrap().id.clone();
            let accounts = to_vec(&query_or_panic(&self.pic, self.splitter, "neuronAccounts", &format!("({})", blob_text(&id))).await);
            let icp_claimable = accounts.iter().find_map(|e| {
                let IDLValue::Record(pair) = e else { return None };
                let IDLValue::Principal(p) = &pair[0].val else { return None };
                if *p == icp { Some(to_u128(field(&pair[1].val, "claimable"))) } else { None }
            }).unwrap_or(0);
            if icp_claimable <= ICP_FEE || claimed >= 3 { continue; }
            let owner = n.permissions.iter().find(|p| p.permission_type.contains(&PERMISSION_DISBURSE) || p.permission_type.contains(&PERMISSION_DISBURSE_MATURITY)).and_then(|p| p.principal);
            let Some(owner) = owner else { continue };
            let owner = Principal::from(owner);
            if !refused_hotkey {
                // A vote-only hotkey, added by the neuron's own controller, cannot claim.
                let hotkey = Principal::from(PrincipalId::new_user_test_id(950));
                let added = manage_neuron(&self.pic, self.governance, owner, sns_pb::ManageNeuron {
                    subaccount: id.clone(),
                    command: Some(sns_pb::manage_neuron::Command::AddNeuronPermissions(sns_pb::manage_neuron::AddNeuronPermissions {
                        principal_id: Some(PrincipalId::from(hotkey)),
                        permissions_to_add: Some(sns_pb::NeuronPermissionList { permissions: vec![PERMISSION_VOTE] }),
                    })),
                }).await;
                let r = update_or_panic(&self.pic, self.splitter, hotkey, "claim", &format!("(record {{ neuron = {}; token = principal \"{icp}\"; to = {} }})", blob_text(&id), account_text(hotkey, None))).await;
                refused_hotkey = variant(&r, "err").is_some();
                self.checks.check("C1", "a vote-only hotkey cannot claim", refused_hotkey && added.is_ok(), result_text_of(&r));
            }
            let before = balance(&self.pic, icp, owner, None).await;
            let r = update_or_panic(&self.pic, self.splitter, owner, "claim", &format!("(record {{ neuron = {}; token = principal \"{icp}\"; to = {} }})", blob_text(&id), account_text(owner, None))).await;
            let after = balance(&self.pic, icp, owner, None).await;
            self.checks.eq(&format!("C{}", claimed + 2), "a neuron's controller claims its balance less one fee", after - before, icp_claimable - ICP_FEE);
            let _ = r;
            claimed += 1;
        }
        self.checks.check("C9", "claims were made", claimed >= 1, format!("{claimed}"));

        // ── Buy-back and burn on the real ICRC ledger ─────────────────────────────
        let ys = query_or_panic(&self.pic, self.splitter, "buyStats", "()").await;
        let supply = to_u128(&query_or_panic(&self.pic, self.menes, "icrc1_total_supply", "()").await);
        let pool_fees = 10_000u128 * to_u128(&query_or_panic(&self.pic, to_principal(&query_or_panic(&self.pic, self.splitter, "getConfig", "()").await, "menesPool"), "swapCount", "()").await);
        // menesBought counts what the pool reported; a reply lost to the call's timeout still
        // delivers MENES, and the burn takes the whole balance, so burnt >= reported.
        self.checks.check("Y3", "buys happened and at least every MENES the pool reported was burnt", to_u128(field(&ys, "buys")) >= 1 && to_u128(field(&ys, "menesBurnt")) >= to_u128(field(&ys, "menesBought")), format!("{ys}"));
        self.checks.eq("Y4", "the real MENES ledger's supply fell by exactly what was burnt (plus the pool's send fees)", supply, 1_000_000_000_000_000 - to_u128(field(&ys, "menesBurnt")) - pool_fees);
        self.checks.eq("Y5", "the splitter holds no MENES", balance(&self.pic, self.menes, self.splitter, None).await, 0);

        let failed = self.checks.results.iter().filter(|r| !r.1).map(|r| r.0.clone()).collect::<Vec<String>>();
        eprintln!("\nperiods verified: {}   checks: {}   failures: {}", self.verified_periods, self.checks.results.len(), failed.len());
        if let Ok(path) = std::env::var("MPV_REPORT_JSON") {
            let rows = self.checks.results.iter().map(|(n, p, d)| format!("{{\"check\":{:?},\"passed\":{p},\"detail\":{:?}}}", n, d)).collect::<Vec<String>>().join(",\n");
            std::fs::write(path, format!("[\n{rows}\n]\n")).unwrap();
        }
        assert!(failed.is_empty(), "failed: {failed:?}");
    }
}

fn to_principal(record: &IDLValue, name: &str) -> Principal {
    match field(record, name) {
        IDLValue::Principal(p) => *p,
        other => panic!("{name} is not a principal: {other}"),
    }
}

fn result_text_of(v: &IDLValue) -> String {
    variant(v, "ok").or(variant(v, "err")).map(to_text).unwrap_or_else(|| format!("{v}"))
}
