//! The MPV fee splitter against failure-injecting mocks, on PocketIC (which can move time,
//! so whole periods run). The splitter module is the real build; the ledgers, the shielded
//! ledgers, the SNS (root + governance + SNS-W in one canister), the CMC and the pool are
//! the Motoko mocks under test/ in the splitter repository.
//!
//! What it proves, each as a value comparison:
//!   B  binding: refused before an SNS controls it, refused for a root SNS-W does not list,
//!      then bound once, permanently; DAO methods refused until then.
//!   P  periods: none before the SNS leaves its swap; collection, cycles, shares exactly as an
//!      independent oracle computes them; idempotent periods that resume after failures.
//!   C  claims: permissions, the fee floor, lost replies, rejects, the dedup window closing.
//!   Y  buy-back: buys under the price limit, refusals, a reject after the pool took the ICP,
//!      and the burn.
//!   D  DAO: config change by governance only, reserve withdrawal, transfer resolution.
//!   U  upgrade keeps everything.
//!   K  the books after every step: balance >= owed + reserves + in flight, for every token.
//!
//! Environment: POCKET_IC_BIN, MPV_SPLITTER_WASM, MPV_MOCKS_DIR (the build/test/ directory),
//! MPV_REPORT_JSON (optional).

use candid::types::value::{IDLArgs, IDLValue};
use candid::{CandidType, Deserialize, Encode, Principal, idl_hash};
use pocket_ic::{PocketIcBuilder, nonblocking::PocketIc};
use std::path::PathBuf;
use std::time::Duration;

const DAY: u64 = 86_400;
const ICP_FEE: u128 = 10_000;
const BTC_FEE: u128 = 10;
const MENES_FEE: u128 = 10_000;
const MIN_VOTE_DELAY: u64 = 2_629_800;
const MAX_DELAY: u64 = 252_460_800;
const MAX_AGE: u64 = 126_230_400;

// ── Candid text in, generic values out ───────────────────────────────────────────────

fn encode_or_panic(text: &str) -> Vec<u8> {
    let args = candid_parser::parse_idl_args(text).unwrap_or_else(|err| panic!("bad candid text {text}: {err}"));
    args.to_bytes().unwrap()
}

/// A fault queue of DIFFERENT variants must be encoded from a typed value: the text encoder
/// gives a vec the first element's one-case variant type, so `vec { variant { a }; variant { b } }`
/// cannot carry `b`.
#[derive(CandidType, Deserialize, Clone, Copy)]
enum ApproveFault {
    #[serde(rename = "pass")]
    Pass,
    #[serde(rename = "tooOld")]
    TooOld,
}
#[derive(CandidType, Deserialize, Clone, Copy)]
enum CmcFault {
    #[serde(rename = "processing")]
    Processing,
    #[serde(rename = "reject")]
    Reject,
}

async fn update_typed(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, bytes: Vec<u8>) {
    pic.update_call(canister, sender, method, bytes).await.unwrap_or_else(|err| panic!("{method} on {canister}: {err:?}"));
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
        self.write_report();
    }
    /// Written after every check, so a run that stops early still says which checks failed.
    fn write_report(&self) {
        if let Ok(path) = std::env::var("MPV_REPORT_JSON") {
            let rows = self.results.iter().map(|(n, p, d)| format!("{{\"check\":{:?},\"passed\":{p},\"detail\":{:?}}}", n, d)).collect::<Vec<String>>().join(",\n");
            std::fs::write(path, format!("[\n{rows}\n]\n")).unwrap();
        }
    }
    fn eq<T: PartialEq + std::fmt::Debug>(&mut self, id: &str, name: &str, got: T, want: T) {
        let passed = got == want;
        self.check(id, name, passed, format!("got {got:?}, want {want:?}"));
    }
}

// ── The world ────────────────────────────────────────────────────────────────────────

struct World {
    pic: PocketIc,
    admin: Principal,
    icp: Principal,
    btc: Principal,
    menes: Principal,
    zk_icp: Principal,
    zk_btc: Principal,
    sns: Principal,
    mpv_ledger: Principal,
    cmc: Principal,
    pool: Principal,
    splitter: Principal,
    splitter_wasm: Vec<u8>,
    /// The holder canister's id, as the splitter is installed with it.
    holder: Principal,
    /// A canister that forwards calls: tick, bind and reconcile are taken from canisters only.
    proxy: Principal,
}

fn user(n: u8) -> Principal {
    Principal::from_slice(&[0x10, n, 0x01])
}

async fn try_update(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, args: &str) -> Result<IDLValue, String> {
    match pic.update_call(canister, sender, method, encode_or_panic(args)).await {
        Ok(bytes) => Ok(decode_or_panic(&bytes)),
        Err(reject) => Err(format!("{reject:?}")),
    }
}

async fn update_or_panic(pic: &PocketIc, canister: Principal, sender: Principal, method: &str, args: &str) -> IDLValue {
    try_update(pic, canister, sender, method, args)
        .await
        .unwrap_or_else(|err| panic!("{method} on {canister}: {err}"))
}

async fn query_or_panic(pic: &PocketIc, canister: Principal, method: &str, args: &str) -> IDLValue {
    match pic.query_call(canister, Principal::anonymous(), method, encode_or_panic(args)).await {
        Ok(bytes) => decode_or_panic(&bytes),
        Err(reject) => panic!("{method} on {canister}: {reject:?}"),
    }
}

async fn create_with(pic: &PocketIc, admin: Principal, wasm: &[u8], arg: &str) -> Principal {
    let id = pic.create_canister_with_settings(Some(admin), None).await;
    pic.add_cycles(id, 100_000_000_000_000_000).await;
    pic.install_canister(id, wasm.to_vec(), encode_or_panic(arg), Some(admin)).await;
    id
}

fn read_or_panic(path: &PathBuf) -> Vec<u8> {
    std::fs::read(path).unwrap_or_else(|err| panic!("could not read {}: {err}", path.display()))
}

fn config_text(shares: (u64, u64, u64, u64), period_seconds: u64) -> String {
    format!(
        "record {{ shares = record {{ stakersBps = {} : nat; buybackBps = {} : nat; daoBps = {} : nat; votersBps = {} : nat }}; \
         periodSeconds = {period_seconds} : nat; cycleFloor = 2_000_000_000_000 : nat; cycleTarget = 5_000_000_000_000 : nat; \
         maxCyclesIcpPerPeriod = 100_000_000 : nat; buyMinE8s = 1_000_000 : nat; buyMaxE8s = 5_000_000 : nat; \
         buyDelayMinSeconds = 600 : nat; buyDelayMaxSeconds = 1_800 : nat; maxIcpE8sPerMenes = 2_000_000 : nat; \
         ballotReadSeconds = 600 : nat }}",
        shares.0, shares.1, shares.2, shares.3
    )
}

impl World {
    async fn new() -> World {
        let splitter_wasm = read_or_panic(&PathBuf::from(std::env::var("MPV_SPLITTER_WASM").expect("MPV_SPLITTER_WASM")));
        let mocks = PathBuf::from(std::env::var("MPV_MOCKS_DIR").expect("MPV_MOCKS_DIR"));
        let wasm = |name: &str| read_or_panic(&mocks.join(format!("{name}.wasm")));
        let pic = PocketIcBuilder::new().with_application_subnet().build_async().await;
        let admin = user(1);
        let menes_minting = user(2);
        let icrc = wasm("MockIcrc");
        let icp = create_with(&pic, admin, &icrc, &format!("(record {{ fee = {ICP_FEE} : nat; minting = principal \"{}\"; minBurn = 10_000 : nat }})", user(3))).await;
        let btc = create_with(&pic, admin, &icrc, &format!("(record {{ fee = {BTC_FEE} : nat; minting = principal \"{}\"; minBurn = 10 : nat }})", user(4))).await;
        let menes = create_with(&pic, admin, &icrc, &format!("(record {{ fee = {MENES_FEE} : nat; minting = principal \"{menes_minting}\"; minBurn = 10_000 : nat }})")).await;
        let mpv_ledger = create_with(&pic, admin, &icrc, &format!("(record {{ fee = 10_000 : nat; minting = principal \"{}\"; minBurn = 10_000 : nat }})", user(5))).await;
        let zk = wasm("MockZk");
        let zk_icp = create_with(&pic, admin, &zk, &format!("(record {{ token = principal \"{icp}\"; admin = principal \"{admin}\" }})")).await;
        let zk_btc = create_with(&pic, admin, &zk, &format!("(record {{ token = principal \"{btc}\"; admin = principal \"{admin}\" }})")).await;
        let sns = create_with(&pic, admin, &wasm("MockSns"), &format!("(record {{ ledger = principal \"{mpv_ledger}\" }})")).await;
        let cmc = create_with(&pic, admin, &wasm("MockCmc"), "()").await;
        let pool = create_with(&pic, admin, &wasm("MockPool"), &format!("(record {{ icp = principal \"{icp}\"; menes = principal \"{menes}\" }})")).await;
        let holder = user(90);
        let proxy = create_with(&pic, admin, &wasm("Proxy"), "()").await;
        // The splitter is created by an outside party (the admin here), as it is before it is
        // handed to NNS Root: no SNS controls it yet.
        let init = format!(
            "(record {{ icpLedger = principal \"{icp}\"; cmc = principal \"{cmc}\"; snsWasm = principal \"{sns}\"; \
             menesLedger = principal \"{menes}\"; menesPool = principal \"{pool}\"; holderCanister = principal \"{holder}\"; \
             ledgers = vec {{ record {{ zkLedger = principal \"{zk_icp}\"; token = principal \"{icp}\" }}; \
                             record {{ zkLedger = principal \"{zk_btc}\"; token = principal \"{btc}\" }} }}; \
             config = {} }})",
            config_text((6_500, 2_000, 1_000, 500), DAY)
        );
        let splitter = create_with(&pic, admin, &splitter_wasm, &init).await;
        World { pic, admin, icp, btc, menes, zk_icp, zk_btc, sns, mpv_ledger, cmc, pool, splitter, splitter_wasm, holder, proxy }
    }

    async fn call(&self, canister: Principal, method: &str, args: &str) -> IDLValue {
        update_or_panic(&self.pic, canister, self.admin, method, args).await
    }

    /// A call to the splitter made by a canister (the proxy), not by an ingress message.
    async fn via_proxy(&self, method: &str, args: &str) -> Result<IDLValue, String> {
        let arg = Encode!(&self.splitter, &method.to_string(), &encode_or_panic(args)).unwrap();
        match self.pic.update_call(self.proxy, self.admin, "call", arg).await {
            Ok(bytes) => match decode_or_panic(&bytes) {
                IDLValue::Blob(inner) => Ok(decode_or_panic(&inner)),
                IDLValue::Vec(v) => Ok(decode_or_panic(&v.iter().map(|x| match x { IDLValue::Nat8(b) => *b, _ => panic!("blob") }).collect::<Vec<u8>>())),
                other => Err(format!("unexpected proxy reply {other}")),
            },
            Err(e) => Err(format!("{e:?}")),
        }
    }

    async fn proxied(&self, method: &str, args: &str) -> IDLValue {
        self.via_proxy(method, args).await.unwrap_or_else(|e| panic!("{method} via the proxy: {e}"))
    }

    /// Let the splitter's 15-second timer run `rounds` times.
    async fn run(&self, rounds: usize) {
        for _ in 0..rounds {
            self.pic.advance_time(Duration::from_secs(16)).await;
            self.pic.tick().await;
            self.pic.tick().await;
        }
    }

    async fn jump(&self, seconds: u64) {
        self.pic.advance_time(Duration::from_secs(seconds)).await;
        self.run(3).await;
    }

    async fn now_seconds(&self) -> u64 {
        self.pic.get_time().await.as_nanos_since_unix_epoch() / 1_000_000_000
    }

    async fn balance(&self, ledger: Principal, owner: Principal, subaccount: Option<&[u8]>) -> u128 {
        to_u128(&query_or_panic(&self.pic, ledger, "icrc1_balance_of", &format!("({})", account_text(owner, subaccount))).await)
    }

    async fn mint(&self, ledger: Principal, owner: Principal, subaccount: Option<&[u8]>, amount: u128) {
        self.call(ledger, "mint", &format!("({}, {amount} : nat)", account_text(owner, subaccount))).await;
    }

    async fn status(&self) -> IDLValue {
        query_or_panic(&self.pic, self.splitter, "status", "()").await
    }

    async fn period_count(&self) -> u128 {
        to_u128(field(&self.status().await, "period"))
    }

    async fn periods(&self) -> Vec<IDLValue> {
        to_vec(&query_or_panic(&self.pic, self.splitter, "periods", "(0 : nat, 100 : nat)").await)
    }

    async fn neuron_account(&self, neuron: &[u8], token: Principal) -> Option<IDLValue> {
        let all = to_vec(&query_or_panic(&self.pic, self.splitter, "neuronAccounts", &format!("({})", blob_text(neuron))).await);
        for entry in all {
            let IDLValue::Record(pair) = &entry else { continue };
            if let IDLValue::Principal(p) = &pair[0].val {
                if *p == token {
                    return Some(pair[1].val.clone());
                }
            }
        }
        None
    }

    async fn claimable(&self, neuron: &[u8], token: Principal) -> u128 {
        match self.neuron_account(neuron, token).await {
            Some(a) => to_u128(field(&a, "claimable")),
            None => 0,
        }
    }

    async fn book(&self, token: Principal) -> IDLValue {
        let all = to_vec(&query_or_panic(&self.pic, self.splitter, "books", "()").await);
        for b in all {
            if let IDLValue::Principal(p) = field(&b, "token") {
                if *p == token {
                    return b;
                }
            }
        }
        panic!("no book for {token}");
    }

    /// K: both sides of the books for every token; consistent and holding.
    /// The books, recomputed here from the ledgers' own balances: what the splitter owes and
    /// holds in reserve is always covered; what is in flight is covered except the part whose
    /// outcome is not known yet, which can never exceed what is in flight.
    async fn check_books(&self, checks: &mut Checks, id: &str) {
        let rows = to_vec(&self.proxied("reconcile", "()").await);
        let mut all_hold = true;
        let mut detail = String::new();
        for r in &rows {
            let IDLValue::Principal(token) = field(r, "token") else { panic!("token") };
            let bal = self.balance(*token, self.splitter, None).await;
            let (owed, res, fly, unc) = (to_u128(field(r, "owed")), to_u128(field(r, "reserves")), to_u128(field(r, "inFlight")), to_u128(field(r, "uncertain")));
            let holds = unc <= fly && bal >= owed + res && bal + unc >= owed + res + fly;
            all_hold &= holds && to_bool(field(r, "holds")) == holds;
            detail.push_str(&format!("[bal {bal} owed {owed} res {res} fly {fly} uncertain {unc}{}] ", if holds { "" } else { " SHORT" }));
        }
        checks.check(id, "books hold for every token (from the ledgers): balance + uncertain >= owed + reserves + in flight", all_hold && rows.len() == 2, detail);
    }
}

/// The SNS voting power, written out independently of the splitter's Logic.mo, from
/// rs/sns/governance/src/neuron.rs (Neuron::voting_power).
fn voting_power_oracle(stake: u128, delay: u64, age: u64) -> u128 {
    let d = delay.min(MAX_DELAY) as u128;
    let d_stake = stake + stake * d * 100 / (100 * MAX_DELAY as u128);
    let a = age.min(MAX_AGE) as u128;
    d_stake + d_stake * a * 25 / (100 * MAX_AGE as u128)
}

fn neuron_text(id: &[u8], stake_e8s: u64, dissolve: &str, aging_since: u64, permissions: &[(Principal, &[i32])]) -> String {
    let perms = permissions
        .iter()
        .map(|(p, ts)| {
            let types = ts.iter().map(|t| format!("{t} : int32")).collect::<Vec<String>>().join("; ");
            format!("record {{ \"principal\" = opt principal \"{p}\"; permission_type = vec {{ {types} }} }}")
        })
        .collect::<Vec<String>>()
        .join("; ");
    format!(
        "(record {{ id = opt record {{ id = {} }}; staked_maturity_e8s_equivalent = opt (0 : nat64); permissions = vec {{ {perms} }}; \
         cached_neuron_stake_e8s = {stake_e8s} : nat64; aging_since_timestamp_seconds = {aging_since} : nat64; \
         dissolve_state = opt variant {{ {dissolve} }}; voting_power_percentage_multiplier = 100 : nat64; neuron_fees_e8s = 0 : nat64 }})",
        blob_text(id)
    )
}

fn proposal_text(id: u64, created: u64, voting_seconds: u64, ballots: &[(&[u8], i32, u64)]) -> String {
    let b = ballots
        .iter()
        .map(|(n, vote, vp)| {
            format!("record {{ \"{}\"; record {{ vote = {vote} : int32; cast_timestamp_seconds = 0 : nat64; voting_power = {vp} : nat64 }} }}", hex_of(n))
        })
        .collect::<Vec<String>>()
        .join("; ");
    format!(
        "(record {{ id = opt record {{ id = {id} : nat64 }}; ballots = vec {{ {b} }}; proposal_creation_timestamp_seconds = {created} : nat64; \
         initial_voting_period_seconds = {voting_seconds} : nat64; wait_for_quiet_state = null; decided_timestamp_seconds = 0 : nat64 }})"
    )
}

fn claim_text(neuron: &[u8], token: Principal, to: &str) -> String {
    format!("(record {{ neuron = {}; token = principal \"{token}\"; to = {to} }})", blob_text(neuron))
}

fn is_ok_result(v: &IDLValue) -> bool {
    variant(v, "ok").is_some()
}

fn result_text(v: &IDLValue) -> String {
    variant(v, "ok").or(variant(v, "err")).map(to_text).unwrap_or_else(|| format!("{v}"))
}

fn cmc_subaccount(canister: Principal) -> Vec<u8> {
    let bytes = canister.as_slice();
    let mut sub = vec![0u8; 32];
    sub[0] = bytes.len() as u8;
    sub[1..=bytes.len()].copy_from_slice(bytes);
    sub
}

fn period_totals(period: &IDLValue, token: Principal) -> IDLValue {
    for t in to_vec(field(period, "totals")) {
        if let IDLValue::Principal(p) = field(&t, "token") {
            if *p == token {
                return t;
            }
        }
    }
    panic!("no totals for {token}");
}

/// Expected credits for one neuron: floor(pool * w / W) over the stakers and the voters.
fn share_of(pool: u128, weight: u128, total: u128) -> u128 {
    if total == 0 { 0 } else { pool * weight / total }
}

#[tokio::test]
async fn mpv_fee_splitter_against_mocks() {
    let w = World::new().await;
    let mut checks = Checks::new();
    let (alice, bob, carol, dave) = (user(11), user(12), user(13), user(14));
    let n1 = [1u8; 32];
    let n2 = [2u8; 32];
    let n3 = [3u8; 32];
    let n4 = [4u8; 32];
    eprintln!("splitter {}  sns {}  icp {}  ckbtc {}", w.splitter, w.sns, w.icp, w.btc);

    // ── B: binding after genesis ──────────────────────────────────────────────────
    eprintln!("\n-- B: binding after genesis --");
    w.call(w.sns, "setDapps", &format!("(vec {{ principal \"{}\" }})", w.splitter)).await;
    w.call(w.sns, "setAnswersAsRoot", "(false)").await;
    w.run(2).await;
    let b = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    checks.check("B1", "not bound while no SNS controls it", to_opt(field(&b, "binding")).is_none(), to_text(field(&b, "note")));
    let v = w.call(w.splitter, "validate_update_config", &format!("({})", config_text((6_500, 2_000, 1_000, 500), DAY))).await;
    checks.check("B2", "a validator refuses before binding", variant(&v, "Err").is_some(), format!("{v}"));
    let r = try_update(&w.pic, w.sns, w.admin, "execUpdateConfig", &format!("(principal \"{}\", {})", w.splitter, config_text((6_500, 2_000, 1_000, 500), DAY))).await;
    checks.check("B3", "a DAO method traps before binding, even called by the would-be governance", r.is_err(), format!("{r:?}").chars().take(120).collect::<String>());

    // During the swap SNS root shares control with NNS Root: not yet the DAO's.
    w.call(w.sns, "setAnswersAsRoot", "(true)").await;
    w.pic.set_controllers(w.splitter, Some(w.admin), vec![w.admin, w.sns]).await.unwrap();
    w.run(2).await;
    let b = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    let note = to_text(field(&b, "note"));
    checks.check("B4", "an SNS root that is still a co-controller (the swap) is not bound to", to_opt(field(&b, "binding")).is_none() && note.contains("sole controller"), note);

    // The swap commits: SNS root takes sole control.
    w.call(w.sns, "setAnswersAsRoot", "(false)").await;
    w.pic.set_controllers(w.splitter, Some(w.admin), vec![w.sns]).await.unwrap();
    w.run(2).await;
    let b = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    let note = to_text(field(&b, "note"));
    checks.check("B4b", "a sole controller that does not answer as an SNS root is not bound to", to_opt(field(&b, "binding")).is_none() && note.contains("not an SNS root"), note);

    w.call(w.sns, "setAnswersAsRoot", "(true)").await;
    w.call(w.sns, "setListedBySnsW", "(false)").await;
    w.run(2).await;
    let b = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    let note = to_text(field(&b, "note"));
    checks.check("B5", "a root that SNS-W does not list is refused", to_opt(field(&b, "binding")).is_none() && note.contains("SNS-W"), note);

    w.call(w.sns, "setListedBySnsW", "(true)").await;
    w.run(2).await;
    let b = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    let bound = to_opt(field(&b, "binding")).cloned();
    let bound_ok = match &bound {
        Some(x) => matches!(field(x, "governance"), IDLValue::Principal(p) if *p == w.sns)
            && matches!(field(x, "root"), IDLValue::Principal(p) if *p == w.sns)
            && matches!(field(x, "ledger"), IDLValue::Principal(p) if *p == w.mpv_ledger),
        None => false,
    };
    checks.check("B6", "bound to the SNS root, governance and ledger SNS-W lists", bound_ok, format!("{b}"));
    w.call(w.sns, "setListedBySnsW", "(false)").await;
    let again = w.proxied("bind", "()").await;
    w.run(2).await;
    let b2 = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    checks.check("B7", "the binding is permanent", to_text(&again) == "already bound" && format!("{}", field(&b2, "binding")) == format!("{}", field(&b, "binding")), to_text(&again));

    // ── P0: no period before the SNS leaves its swap ──────────────────────────────
    eprintln!("\n-- P0: the swap --");
    let now = w.now_seconds().await;
    w.call(w.sns, "putNeuron", &neuron_text(&n1, 10_000_000_000, &format!("DissolveDelaySeconds = {MAX_DELAY} : nat64"), 0, &[(alice, &[5]), (bob, &[4])])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&n2, 5_000_000_000, &format!("DissolveDelaySeconds = {} : nat64", MIN_VOTE_DELAY - 1), 0, &[(alice, &[5])])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&n3, 3_000_000_000, &format!("WhenDissolvedTimestampSeconds = {} : nat64", now + MAX_DELAY + 90 * DAY), u64::MAX, &[(carol, &[8])])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&n4, 1_000_000_000, "DissolveDelaySeconds = 31_557_600 : nat64", u64::MAX, &[(dave, &[5])])).await;
    let vp1 = voting_power_oracle(10_000_000_000, MAX_DELAY, u64::MAX);
    let vp3 = voting_power_oracle(3_000_000_000, MAX_DELAY, 0);
    let vp4 = voting_power_oracle(1_000_000_000, 31_557_600, 0);
    let staker_weight = vp1 + vp3 + vp4;
    // P1 ends inside the first period: N1 yes, N4 no, N3 did not vote.
    w.call(w.sns, "putProposal", &proposal_text(1, now, DAY / 2, &[(&n1, 1, vp1 as u64), (&n3, 0, vp3 as u64), (&n4, 2, vp4 as u64)])).await;
    w.jump(2 * DAY).await;
    checks.eq("P0", "no period while governance is in its swap mode", w.period_count().await, 0);
    w.call(w.sns, "setMode", "(1 : int32)").await;
    w.run(2).await;
    let next_at = to_u128(field(&w.status().await, "nextPeriodAt"));
    checks.check("P0b", "the first period is scheduled once governance is normal", next_at > 0, format!("{next_at}"));

    // ── P1: the first period ──────────────────────────────────────────────────────
    eprintln!("\n-- P1: the first period --");
    let icp_revenue: u128 = 1_000_000_000;
    let btc_revenue: u128 = 100_000;
    w.mint(w.icp, w.zk_icp, None, icp_revenue).await;
    w.call(w.zk_icp, "addRevenue", &format!("({icp_revenue} : nat)")).await;
    w.call(w.zk_icp, "refreshFee", "()").await;
    w.mint(w.btc, w.zk_btc, None, btc_revenue).await;
    w.call(w.zk_btc, "addRevenue", &format!("({btc_revenue} : nat)")).await;
    w.call(w.zk_btc, "refreshFee", "()").await;
    for zk in [w.zk_icp, w.zk_btc] {
        w.call(zk, "setRecipient", &format!("(opt {})", account_text(w.splitter, None))).await;
    }
    w.call(w.sns, "setCycles", &format!("(principal \"{}\", 1_000_000_000_000 : nat)", w.sns)).await;
    w.call(w.sns, "setCycles", &format!("(principal \"{}\", 1_500_000_000_000 : nat)", w.mpv_ledger)).await;
    w.call(w.sns, "setCycles", &format!("(principal \"{}\", 10_000_000_000_000 : nat)", w.splitter)).await;
    w.mint(w.menes, w.pool, None, 1_000_000_000_000_000).await;
    w.jump(DAY).await;
    w.run(40).await;
    checks.eq("P1", "exactly one period has run", w.period_count().await, 1);
    let p1 = w.periods().await[0].clone();
    let icp1 = period_totals(&p1, w.icp);
    let btc1 = period_totals(&p1, w.btc);
    let collected_icp = icp_revenue - 2 * ICP_FEE; // sweep fee, withdraw fee
    let topups1 = 80_000_000 + 19_980_000 + 2 * ICP_FEE;
    let s_icp = collected_icp - topups1;
    checks.eq("P2", "ICP shared = collected less the cycles bought (fees included)", to_u128(field(&icp1, "shareable")), s_icp);
    checks.eq("P3", "ckBTC shared = collected", to_u128(field(&btc1, "shareable")), btc_revenue - 2 * BTC_FEE);
    let t = to_vec(field(&p1, "topUps"));
    checks.eq("P4", "two canisters under the floor were topped up", t.len(), 2);
    checks.eq("P5", "the emptiest got its full need, at the CMC subaccount", w.balance(w.icp, w.cmc, Some(&cmc_subaccount(w.sns))).await, 80_000_000);
    checks.eq("P6", "the next got what the cap left", w.balance(w.icp, w.cmc, Some(&cmc_subaccount(w.mpv_ledger))).await, 19_980_000);
    checks.eq("P7", "the canister above the floor got nothing", w.balance(w.icp, w.cmc, Some(&cmc_subaccount(w.splitter))).await, 0);
    let notified = to_vec(&query_or_panic(&w.pic, w.cmc, "notifications", "()").await);
    checks.eq("P8", "the CMC was notified of both top-ups", notified.len(), 2);
    let buyback = s_icp * 2_000 / 10_000;
    let dao = s_icp * 1_000 / 10_000;
    let voters = s_icp * 500 / 10_000;
    let stakers = s_icp - buyback - dao - voters;
    checks.eq("P9", "the split is 65/20/10/5, stakers take the rounding", (to_u128(field(&icp1, "stakers")), to_u128(field(&icp1, "buyback")), to_u128(field(&icp1, "dao")), to_u128(field(&icp1, "voters"))), (stakers, buyback, dao, voters));
    checks.eq("P10", "eligible neurons: N1, N3, N4 (N2 is under the voting minimum)", to_u128(field(&p1, "neurons")), 3);
    checks.eq("P11", "voters: N1 and N4 (N3 did not vote)", to_u128(field(&p1, "voters")), 2);
    let voter_weight = vp1 + vp4;
    let want_n1 = share_of(stakers, vp1, staker_weight) + share_of(voters, vp1, voter_weight);
    let want_n3 = share_of(stakers, vp3, staker_weight);
    let want_n4 = share_of(stakers, vp4, staker_weight) + share_of(voters, vp4, voter_weight);
    checks.eq("P12", "N1's ICP credit equals the oracle (stakers + voters)", w.claimable(&n1, w.icp).await, want_n1);
    checks.eq("P13", "N3's ICP credit equals the oracle (stakers only)", w.claimable(&n3, w.icp).await, want_n3);
    checks.eq("P14", "N4's ICP credit equals the oracle", w.claimable(&n4, w.icp).await, want_n4);
    checks.eq("P15", "N2 gets nothing", w.neuron_account(&n2, w.icp).await.is_none(), true);
    let s_btc = btc_revenue - 2 * BTC_FEE;
    let btc_stakers = s_btc - s_btc * 2_000 / 10_000 - s_btc * 1_000 / 10_000 - s_btc * 500 / 10_000;
    let want_n3_btc = share_of(btc_stakers, vp3, staker_weight);
    checks.eq("P16", "N3's ckBTC credit equals the oracle", w.claimable(&n3, w.btc).await, want_n3_btc);
    checks.eq("P17", "the ICP DAO share went to the SNS treasury, less one fee", w.balance(w.icp, w.sns, None).await, dao - ICP_FEE);
    checks.eq("P18", "the ckBTC DAO share is held in the DAO reserve", to_u128(field(&w.book(w.btc).await, "daoReserve")), s_btc * 1_000 / 10_000);
    w.run(20).await;
    checks.eq("P19", "running on does not run the period again", w.period_count().await, 1);
    w.check_books(&mut checks, "K1").await;

    // ── C: claims ─────────────────────────────────────────────────────────────────
    eprintln!("\n-- C: claims --");
    let to_alice = account_text(alice, None);
    let r = update_or_panic(&w.pic, w.splitter, bob, "claim", &claim_text(&n1, w.icp, &account_text(bob, None))).await;
    checks.check("C1", "a Vote-only hotkey cannot claim", !is_ok_result(&r) && result_text(&r).contains("neither"), result_text(&r));
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.icp, &to_alice)).await;
    checks.check("C2", "a Disburse holder claims", is_ok_result(&r), result_text(&r));
    checks.eq("C2b", "it pays the balance less one fee", w.balance(w.icp, alice, None).await, want_n1 - ICP_FEE);
    checks.eq("C2c", "and the balance is cleared", w.claimable(&n1, w.icp).await, 0);
    let a1 = w.neuron_account(&n1, w.icp).await.unwrap();
    checks.eq("C2d", "claimed equals earned", to_u128(field(&a1, "claimed")), to_u128(field(&a1, "earned")));
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.icp, &to_alice)).await;
    checks.check("C3", "nothing is paid at or below one fee", !is_ok_result(&r) && result_text(&r).contains("at or below"), result_text(&r));
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n2, w.icp, &to_alice)).await;
    checks.check("C4", "an ineligible neuron has nothing to claim", !is_ok_result(&r), result_text(&r));
    let short = vec![7u8; 31];
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.btc, &account_text(alice, Some(&short)))).await;
    checks.check("C5", "a 31-byte subaccount is refused", !is_ok_result(&r) && result_text(&r).contains("32 bytes"), result_text(&r));
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.btc, &account_text(Principal::anonymous(), None))).await;
    checks.check("C6", "the anonymous principal is refused as a destination", !is_ok_result(&r), result_text(&r));
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.btc, &account_text(w.splitter, None))).await;
    checks.check("C6b", "the splitter itself is refused as a destination", !is_ok_result(&r) && result_text(&r).contains("splitter itself"), result_text(&r));

    // A reply lost after the transfer landed: repeated exactly, answered Duplicate, paid once.
    w.call(w.btc, "inject", "(\"icrc1_transfer\", vec { variant { lostReply } })").await;
    let r = update_or_panic(&w.pic, w.splitter, carol, "claim", &claim_text(&n3, w.btc, &account_text(carol, None))).await;
    checks.check("C7", "a lost reply leaves the claim on its way", is_ok_result(&r) && result_text(&r).contains("on its way"), result_text(&r));
    // Before the retry: the transfer has left the balance but is still in flight, so only
    // the "uncertain" term keeps the books whole.
    let rec = to_vec(&w.proxied("reconcile", "()").await);
    let unc_btc = rec.iter().find(|r| matches!(field(r, "token"), IDLValue::Principal(p) if *p == w.btc)).map(|r| to_u128(field(r, "uncertain"))).unwrap();
    checks.check("C7u", "the landed claim whose reply was lost counts as uncertain", unc_btc > 0, format!("uncertain {unc_btc}"));
    w.check_books(&mut checks, "K2a").await;
    w.run(3).await;
    checks.eq("C7b", "repeated and settled: paid exactly once", w.balance(w.btc, carol, None).await, want_n3_btc - BTC_FEE);
    checks.eq("C7c", "nothing left pending", to_u128(field(&w.status().await, "pendingTransfers")), 0);

    // A REJECT: repeated by the timer until it lands.
    w.call(w.icp, "inject", "(\"icrc1_transfer\", vec { variant { reject }; variant { reject } })").await;
    let r = update_or_panic(&w.pic, w.splitter, dave, "claim", &claim_text(&n4, w.icp, &account_text(dave, None))).await;
    checks.check("C8", "a rejected transfer stays written", is_ok_result(&r), result_text(&r));
    w.run(4).await;
    checks.eq("C8b", "and is paid once by the timer", w.balance(w.icp, dave, None).await, want_n4 - ICP_FEE);

    // The dedup window closes before the outcome is known: held in flight, resolved by the DAO.
    let n1_btc = w.claimable(&n1, w.btc).await;
    w.call(w.btc, "setWindowNs", "(1_000_000_000 : nat)").await;
    w.call(w.btc, "inject", "(\"icrc1_transfer\", vec { variant { reject } })").await;
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.btc, &to_alice)).await;
    checks.check("C9", "first attempt rejected", is_ok_result(&r), result_text(&r));
    w.jump(30).await;
    let st = w.status().await;
    checks.eq("C9b", "after the window it is ambiguous, held in flight", to_u128(field(&st, "ambiguousTransfers")), 1);
    checks.eq("C9c", "nothing was paid", w.balance(w.btc, alice, None).await, 0);
    w.check_books(&mut checks, "K2").await;
    let key = format!("claim/{}|{}", w.btc, hex_of(&n1));
    let v = w.call(w.splitter, "validate_resolve_transfer", &format!("(record {{ key = \"{key}\"; landedAtBlock = null }})")).await;
    checks.check("C9d", "the validator describes the resolution", variant(&v, "Ok").is_some(), format!("{v}"));
    let r = try_update(&w.pic, w.splitter, w.admin, "dao_resolve_transfer", &format!("(record {{ key = \"{key}\"; landedAtBlock = null }})")).await;
    checks.check("C9e", "only governance may resolve", r.is_err(), "");
    w.call(w.sns, "execResolve", &format!("(principal \"{}\", record {{ key = \"{key}\"; landedAtBlock = null }})", w.splitter)).await;
    checks.eq("C9f", "resolved as not landed: the balance is back", w.claimable(&n1, w.btc).await, n1_btc);
    w.call(w.btc, "setWindowNs", "(86_400_000_000_000 : nat)").await;
    let r = update_or_panic(&w.pic, w.splitter, alice, "claim", &claim_text(&n1, w.btc, &to_alice)).await;
    checks.check("C9g", "and claimed again it is paid once", is_ok_result(&r) && w.balance(w.btc, alice, None).await == n1_btc - BTC_FEE, result_text(&r));

    // ── Y: buy-back ───────────────────────────────────────────────────────────────
    eprintln!("\n-- Y: buy-back --");
    w.jump(2 * 3_600).await;
    w.run(30).await;
    let ys = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    let bought = to_u128(field(&ys, "menesBought"));
    let spent = to_u128(field(&ys, "icpSpent"));
    checks.check("Y1", "buys happened", to_u128(field(&ys, "buys")) >= 1, format!("{ys}"));
    checks.eq("Y2", "every MENES bought is burnt", to_u128(field(&ys, "menesBurnt")), bought);
    checks.eq("Y3", "the splitter holds no MENES", w.balance(w.menes, w.splitter, None).await, 0);
    let reserve_now = to_u128(field(&w.book(w.icp).await, "buybackReserve"));
    let in_flight = to_u128(field(&w.book(w.icp).await, "inFlight"));
    checks.eq("Y4", "the reserve fell by exactly what the buys spent (and what is in flight)", reserve_now + spent + in_flight, buyback);
    let pool_icp = w.balance(w.icp, w.pool, None).await;
    checks.eq("Y5", "the pool received the ICP of the buys (2 fees per buy spent besides)", pool_icp + 2 * ICP_FEE * to_u128(field(&ys, "buys")), spent);
    // The price limit: at 10 MENES per ICP (0.1 ICP each) the 0.02 limit refuses every buy.
    w.call(w.pool, "setRateMicro", "(10_000_000 : nat)").await;
    let refused_before = to_u128(field(&ys, "refused"));
    let swaps_before = to_u128(&query_or_panic(&w.pic, w.pool, "swapCount", "()").await);
    w.jump(3_600).await;
    w.run(30).await;
    let ys2 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    let refused = to_u128(field(&ys2, "refused")) - refused_before;
    checks.check("Y6", "buys over the price limit are refused, not retried at a worse price", refused >= 1 && to_u128(&query_or_panic(&w.pic, w.pool, "swapCount", "()").await) == swaps_before, format!("{ys2}"));
    let reserve2 = to_u128(field(&w.book(w.icp).await, "buybackReserve"));
    checks.eq("Y7", "the reserve accounts for every e8 after refused buys", reserve2 + to_u128(field(&ys2, "icpSpent")) + to_u128(field(&w.book(w.icp).await, "inFlight")), buyback);
    checks.eq("Y7b", "a refused buy costs its approve fee and the revoke of its allowance, nothing more", to_u128(field(&ys2, "icpSpent")) - spent, 2 * ICP_FEE * refused);
    checks.eq("Y7c", "no allowance is left to the pool after a refused buy", to_u128(field(&query_or_panic(&w.pic, w.icp, "icrc2_allowance", &format!("(record {{ account = {}; spender = {} }})", account_text(w.splitter, None), account_text(w.pool, None))).await, "allowance")), 0);
    // A REJECT after the pool took the ICP: counted from the allowance, never a second buyMenes.
    w.call(w.pool, "setRateMicro", "(100_000_000 : nat)").await;
    w.call(w.pool, "inject", "(opt variant { rejectAfterPull })").await;
    let bought_before = to_u128(field(&ys2, "menesBought"));
    w.jump(3_600).await;
    w.run(30).await;
    let ys3 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    checks.check("Y8", "after the reject the buy-back carries on", to_u128(field(&ys3, "buys")) > to_u128(field(&ys2, "buys")), format!("{ys3}"));
    let pool_icp3 = w.balance(w.icp, w.pool, None).await;
    let reserve3 = to_u128(field(&w.book(w.icp).await, "buybackReserve"));
    let fly3 = to_u128(field(&w.book(w.icp).await, "inFlight"));
    checks.eq("Y9", "the reserve still accounts for every e8 (spent + held + in flight)", reserve3 + to_u128(field(&ys3, "icpSpent")) + fly3, buyback);
    let swaps3 = to_u128(&query_or_panic(&w.pic, w.pool, "swapCount", "()").await);
    let buys3 = to_u128(field(&ys3, "buys"));
    checks.check(
        "Y10",
        "the rejected buy took ICP and sent no MENES: exactly one buy counted as spent has no completed swap",
        pool_icp3 > pool_icp && buys3 == swaps3 + 1 && to_u128(field(&ys3, "menesBought")) >= bought_before,
        format!("pool {pool_icp} -> {pool_icp3}; buys {buys3}, completed swaps {swaps3}"),
    );
    checks.eq("Y11", "every MENES that arrived is burnt", to_u128(field(&ys3, "menesBurnt")), to_u128(field(&ys3, "menesBought")));
    let supply = to_u128(field(&query_or_panic(&w.pic, w.menes, "stats", "()").await, "supply"));
    checks.eq(
        "Y12",
        "the burns went to the minting account: supply = minted - burnt - the pool's send fees",
        supply,
        1_000_000_000_000_000 - to_u128(field(&ys3, "menesBurnt")) - MENES_FEE * swaps3,
    );
    w.check_books(&mut checks, "K3").await;

    // ── D: the DAO ────────────────────────────────────────────────────────────────
    eprintln!("\n-- D: the DAO --");
    let r = try_update(&w.pic, w.splitter, w.admin, "dao_update_config", &format!("({})", config_text((5_000, 3_000, 1_500, 500), DAY))).await;
    checks.check("D1", "a non-governance caller cannot change the config", r.is_err(), "");
    let v = w.call(w.splitter, "validate_update_config", &format!("({})", config_text((5_000, 3_000, 1_500, 400), DAY))).await;
    checks.check("D2", "the validator refuses shares that do not add up", variant(&v, "Err").is_some(), format!("{v}"));
    let r = try_update(&w.pic, w.sns, w.admin, "execUpdateConfig", &format!("(principal \"{}\", {})", w.splitter, config_text((5_000, 3_000, 1_500, 400), DAY))).await;
    checks.check("D3", "and execution refuses them too", r.is_err(), "");
    w.call(w.sns, "execUpdateConfig", &format!("(principal \"{}\", {})", w.splitter, config_text((5_000, 3_000, 1_500, 500), DAY))).await;
    let cfg = query_or_panic(&w.pic, w.splitter, "getConfig", "()").await;
    checks.eq("D4", "governance changed the shares", to_u128(field(field(field(&cfg, "config"), "shares"), "stakersBps")), 5_000);
    let reserve_btc = to_u128(field(&w.book(w.btc).await, "daoReserve"));
    let to20 = account_text(user(20), None);
    let v = w.call(w.splitter, "validate_withdraw_reserve", &format!("(record {{ token = principal \"{}\"; reserve = variant {{ Dao }}; to = {to20}; amount = {} : nat }})", w.icp, 1_000)).await;
    checks.check("D5", "ICP reserves cannot be withdrawn by proposal", variant(&v, "Err").is_some(), format!("{v}"));
    let v = w.call(w.splitter, "validate_withdraw_reserve", &format!("(record {{ token = principal \"{}\"; reserve = variant {{ Dao }}; to = {to20}; amount = {} : nat }})", w.btc, reserve_btc)).await;
    checks.check("D6", "a withdrawal must leave room for the fee", variant(&v, "Err").is_some(), format!("{v}"));
    w.call(w.sns, "execWithdrawReserve", &format!("(principal \"{}\", record {{ token = principal \"{}\"; reserve = variant {{ Dao }}; to = {to20}; amount = {} : nat }})", w.splitter, w.btc, reserve_btc - BTC_FEE)).await;
    w.run(2).await;
    checks.eq("D7", "the ckBTC DAO reserve was paid to the account the proposal named", w.balance(w.btc, user(20), None).await, reserve_btc - BTC_FEE);
    checks.eq("D8", "and the reserve is empty", to_u128(field(&w.book(w.btc).await, "daoReserve")), 0);
    let v = w.call(w.splitter, "validate_add_ledger", &format!("(record {{ zkLedger = principal \"{}\"; token = principal \"{}\" }})", w.zk_icp, w.icp)).await;
    checks.check("D9", "a ledger already on the list is refused", variant(&v, "Err").is_some(), format!("{v}"));
    // A shielded ledger is added only for the token it says it holds.
    let zk3 = create_with(&w.pic, w.admin, &read_or_panic(&PathBuf::from(std::env::var("MPV_MOCKS_DIR").unwrap()).join("MockZk.wasm")),
        &format!("(record {{ token = principal \"{}\"; admin = principal \"{}\" }})", w.icp, w.admin)).await;
    let wrong = format!("(record {{ zkLedger = principal \"{zk3}\"; token = principal \"{}\" }})", w.btc);
    let v = w.call(w.splitter, "validate_add_ledger", &wrong).await;
    checks.check("D10", "a ledger named with a token it does not hold is refused", format!("{v}").contains("holds"), format!("{v}"));
    let r = try_update(&w.pic, w.sns, w.admin, "execAddLedger", &format!("(principal \"{}\", record {{ zkLedger = principal \"{zk3}\"; token = principal \"{}\" }})", w.splitter, w.btc)).await;
    checks.check("D11", "and execution refuses it too", r.is_err(), "");
    let v = w.call(w.splitter, "validate_add_ledger", &format!("(record {{ zkLedger = principal \"{zk3}\"; token = principal \"{}\" }})", w.icp)).await;
    checks.check("D12", "the same ledger named with the token it holds is accepted", variant(&v, "Ok").is_some(), format!("{v}"));
    w.check_books(&mut checks, "K4").await;

    // ── P2: a second period, with failures injected ───────────────────────────────
    eprintln!("\n-- P2: a period with failures --");
    let now = w.now_seconds().await;
    // P2 ends inside the second period; its ballots are read, then cleared before a final read.
    w.call(w.sns, "putProposal", &proposal_text(2, now, 6 * 3_600, &[(&n3, 1, vp3 as u64), (&n1, 0, vp1 as u64)])).await;
    w.run(50).await; // ballots are read at least once (every 600 s)
    w.call(w.sns, "clearBallots", "(2 : nat64)").await;
    let icp_revenue2: u128 = 500_000_000;
    w.mint(w.icp, w.zk_icp, None, icp_revenue2).await;
    w.call(w.zk_icp, "addRevenue", &format!("({icp_revenue2} : nat)")).await;
    w.call(w.zk_icp, "inject", "(vec { variant { pendingOnce } })").await;
    w.mint(w.btc, w.zk_btc, None, 50_000).await;
    w.call(w.zk_btc, "addRevenue", "(50_000 : nat)").await;
    w.call(w.zk_btc, "inject", "(vec { variant { notAdmin } })").await;
    update_typed(&w.pic, w.cmc, w.admin, "inject", Encode!(&vec![CmcFault::Processing, CmcFault::Reject]).unwrap()).await;
    checks.eq("P25a", "the CMC holds both injected faults (typed encoding)", to_u128(&query_or_panic(&w.pic, w.cmc, "faultsLeft", "()").await), 2);
    // A donation is shared like any fee.
    w.mint(w.icp, w.splitter, None, 12_345).await;
    let rec = to_vec(&w.proxied("reconcile", "()").await);
    let unshared_icp = rec.iter().find(|r| matches!(field(r, "token"), IDLValue::Principal(p) if *p == w.icp)).map(|r| to_u128(field(r, "unshared"))).unwrap();
    let unshared_btc = rec.iter().find(|r| matches!(field(r, "token"), IDLValue::Principal(p) if *p == w.btc)).map(|r| to_u128(field(r, "unshared"))).unwrap();
    let before_count = w.period_count().await;
    w.call(w.pool, "inject", "(opt variant { paused })").await; // no buys while the period is checked
    w.jump(DAY).await;
    w.run(60).await;
    checks.eq("P20", "exactly one more period", w.period_count().await, before_count + 1);
    let p2 = w.periods().await[1].clone();
    let icp2 = period_totals(&p2, w.icp);
    let s_icp2 = unshared_icp + (icp_revenue2 - 2 * ICP_FEE) - topups1;
    checks.eq("P21", "a pending intent on the ledger was resumed and collected once; the remainder and the donation are shared", to_u128(field(&icp2, "shareable")), s_icp2);
    checks.eq("P22", "the zk ledger's pending slot is empty", to_bool(field(&query_or_panic(&w.pic, w.zk_icp, "counters", "()").await, "pending")), false);
    checks.eq("P23", "a refused ledger is skipped this period: ckBTC shares only its remainder", to_u128(field(&period_totals(&p2, w.btc), "shareable")), unshared_btc);
    let collected_notes = format!("{}", field(&p2, "collected"));
    checks.check("P24", "the refusal is written in the period's record", collected_notes.contains("refused"), collected_notes.chars().take(200).collect::<String>());
    let t2 = to_vec(field(&p2, "topUps"));
    let t2_ok = t2.iter().all(|t| to_text(to_opt(field(t, "result")).unwrap_or(&IDLValue::Text(String::new()))).contains("topped up"));
    checks.eq("P25b", "the CMC really answered Processing and a reject (both injected faults used)", to_u128(&query_or_panic(&w.pic, w.cmc, "faultsLeft", "()").await), 0);
    checks.check("P25", "top-ups notified despite Processing and a reject", t2_ok && t2.len() == 2, format!("{}", field(&p2, "topUps")).chars().take(200).collect::<String>());
    checks.eq("P26", "the new shares apply: 50/30/15/5", to_u128(field(&icp2, "buyback")), s_icp2 * 3_000 / 10_000);
    checks.eq("P27", "voters: N3 alone, from the reading before the ballots were cleared", (to_u128(field(&p2, "voters")), to_u128(field(&p2, "proposals")), to_u128(field(&p2, "proposalsReadBeforeDeadlineOnly"))), (1, 1, 1));
    let n3_before = want_n3;
    let s2_stakers = s_icp2 - s_icp2 * 3_000 / 10_000 - s_icp2 * 1_500 / 10_000 - s_icp2 * 500 / 10_000;
    let want_n3_2 = n3_before + share_of(s2_stakers, vp3, staker_weight) + s_icp2 * 500 / 10_000;
    checks.eq("P28", "N3's ICP: both periods' staker shares plus the whole voter share of period 2", w.claimable(&n3, w.icp).await, want_n3_2);
    w.check_books(&mut checks, "K5").await;

    // ── P3 and U: the skipped fees arrive next period; an upgrade keeps everything ─
    eprintln!("\n-- P3, U --");
    let books_before = format!("{}", query_or_panic(&w.pic, w.splitter, "books", "()").await);
    let n3_account = format!("{:?}", w.neuron_account(&n3, w.icp).await);
    let wasm = w.splitter_wasm.clone();
    let init_again = "(record { icpLedger = principal \"aaaaa-aa\"; cmc = principal \"aaaaa-aa\"; snsWasm = principal \"aaaaa-aa\"; menesLedger = principal \"aaaaa-aa\"; menesPool = principal \"aaaaa-aa\"; holderCanister = principal \"aaaaa-aa\"; ledgers = vec {}; config = ".to_string()
        + &config_text((6_500, 2_000, 1_000, 500), DAY) + " })";
    let up = w.pic.upgrade_eop_canister(w.splitter, wasm, encode_or_panic(&init_again), Some(w.sns)).await;
    checks.check("U1", "the splitter upgrades with its memory kept", up.is_ok(), format!("{up:?}"));
    let cfg = query_or_panic(&w.pic, w.splitter, "getConfig", "()").await;
    checks.check("U2", "the upgrade argument changes nothing: the ledgers and shares are the DAO's", matches!(field(&cfg, "icpLedger"), IDLValue::Principal(p) if *p == w.icp) && matches!(field(&cfg, "holderCanister"), IDLValue::Principal(p) if *p == w.holder) && to_u128(field(field(field(&cfg, "config"), "shares"), "stakersBps")) == 5_000, "");
    let b3 = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    checks.eq("U3", "the binding survives", format!("{}", field(&b3, "binding")), format!("{}", field(&b, "binding")));
    checks.eq("U4", "the books survive", format!("{}", query_or_panic(&w.pic, w.splitter, "books", "()").await), books_before);
    checks.eq("U5", "the neuron accounts survive", format!("{:?}", w.neuron_account(&n3, w.icp).await), n3_account);
    w.jump(DAY).await;
    w.run(60).await;
    let p3 = w.periods().await[2].clone();
    let btc3 = to_u128(field(&period_totals(&p3, w.btc), "shareable"));
    checks.check("P29", "the ckBTC skipped in period 2 is collected in period 3", btc3 >= 50_000 - 2 * BTC_FEE, format!("{btc3}"));
    checks.eq("P30", "three periods, each once", w.period_count().await, 3);
    w.check_books(&mut checks, "K6").await;

    // ── H: a buy the ledger cannot settle is held for the DAO ─────────────────────
    eprintln!("\n-- H: a held buy --");
    // The pool refuses without taking; the buy's approve lands; its revoke answers TooOld.
    w.call(w.pool, "inject", "(opt variant { paused })").await;
    // A buy may be mid-flight here, so its revoke can take the first entry: alternating lets the
    // next whole buy line up with (pass, tooOld) whichever call comes first.
    use ApproveFault::{Pass, TooOld};
    update_typed(&w.pic, w.icp, w.admin, "inject", Encode!(&"icrc2_approve", &vec![Pass, TooOld, Pass, TooOld, Pass, TooOld]).unwrap()).await;
    checks.eq("H0", "the fault queue holds what was injected (typed encoding)", to_u128(&query_or_panic(&w.pic, w.icp, "faultsLeft", "(\"icrc2_approve\")").await), 6);
    let ys_h0 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    let mut held = None;
    for _ in 0..12 {
        w.jump(3_600).await;
        w.run(20).await;
        let ys = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
                if let Some(h) = to_opt(field(&ys, "held")) {
            held = Some(to_text(h));
            break;
        }
    }
    w.call(w.icp, "inject", "(\"icrc2_approve\", vec {})").await;
    checks.check("H1", "a revoke whose outcome the ledger can no longer tell holds the buy", held.as_ref().is_some_and(|h| h.contains("deduplication")), format!("{held:?}"));
    let approvals = |v: &IDLValue| format!("{v}");
    let swaps_h = to_u128(&query_or_panic(&w.pic, w.pool, "swapCount", "()").await);
    let ys_h1 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    w.jump(3 * 3_600).await;
    w.run(30).await;
    let ys_h2 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    checks.check(
        "H2",
        "no new buy starts while one is held",
        to_u128(&query_or_panic(&w.pic, w.pool, "swapCount", "()").await) == swaps_h
            && field(&ys_h2, "buys") == field(&ys_h1, "buys")
            && field(&ys_h2, "refused") == field(&ys_h1, "refused"),
        approvals(&ys_h2),
    );
    w.check_books(&mut checks, "K7").await;
    let v = w.call(w.splitter, "validate_resolve_buy", "(record { spent = 1_000_000_000_000 : nat })").await;
    checks.check("H3", "the validator refuses a resolution spending more than the buy booked", variant(&v, "Err").is_some(), format!("{v}"));
    let r = try_update(&w.pic, w.splitter, w.admin, "dao_resolve_buy", &format!("(record {{ spent = {ICP_FEE} : nat }})")).await;
    checks.check("H4", "only governance may resolve a buy", r.is_err(), "");
    let r = try_update(&w.pic, w.sns, w.admin, "execResolveBuy", &format!("(principal \"{}\", record {{ spent = {ICP_FEE} : nat }})", w.splitter)).await;
    checks.check("H5", "while the pool's allowance is live the buy cannot be closed", r.as_ref().is_err_and(|e| e.contains("still live")), format!("{r:?}"));
    // A day later the approval has expired; the ledger shows the approve as the buy's only charge.
    w.jump(DAY + 3_600).await;
    w.run(30).await;
    let reserve_h = to_u128(field(&w.book(w.icp).await, "buybackReserve"));
    let fly_h = to_u128(field(&w.book(w.icp).await, "inFlight"));
    let spent_h = to_u128(field(&query_or_panic(&w.pic, w.splitter, "buyStats", "()").await, "icpSpent"));
    let v = w.call(w.splitter, "validate_resolve_buy", &format!("(record {{ spent = {ICP_FEE} : nat }})")).await;
    checks.check("H6", "the validator describes the resolution", variant(&v, "Ok").is_some(), format!("{v}"));
    w.call(w.sns, "execResolveBuy", &format!("(principal \"{}\", record {{ spent = {ICP_FEE} : nat }})", w.splitter)).await;
    let ys_h3 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    let reserve_h2 = to_u128(field(&w.book(w.icp).await, "buybackReserve"));
    let fly_h2 = to_u128(field(&w.book(w.icp).await, "inFlight"));
    checks.check(
        "H7",
        "resolved: the booking less the approve fee is back in the reserve, the fee is spent",
        to_opt(field(&ys_h3, "held")).is_none()
            && reserve_h2 + fly_h2 == reserve_h + fly_h - ICP_FEE
            && to_u128(field(&ys_h3, "icpSpent")) == spent_h + ICP_FEE,
        format!("reserve {reserve_h} -> {reserve_h2}, in flight {fly_h} -> {fly_h2}"),
    );
    w.check_books(&mut checks, "K8").await;
    w.call(w.pool, "inject", "(null)").await;
    for _ in 0..12 {
        w.jump(3_600).await;
        w.run(20).await;
    }
    let ys_h4 = query_or_panic(&w.pic, w.splitter, "buyStats", "()").await;
    checks.check("H8", "after the resolution the buy-back carries on", to_u128(field(&ys_h4, "buys")) > to_u128(field(&ys_h0, "buys")), format!("{ys_h4}"));
    w.check_books(&mut checks, "K9").await;

    // ── R: a proposal governance cannot answer for ────────────────────────────────
    // Governance rejecting get_proposal (as it does when the reply would be too large) must
    // close the proposal a day after its deadline, not keep it being read forever.
    eprintln!("\n-- R: an unreadable proposal --");
    let now = w.now_seconds().await;
    w.call(w.sns, "inject", "(\"get_proposal\", 100_000 : nat)").await;
    w.call(w.sns, "putProposal", &proposal_text(3, now, 3_600, &[(&n1, 1, vp1 as u64)])).await;
    w.run(45).await; // past the splitter's discovery interval, before the deadline
    let r3 = query_or_panic(&w.pic, w.splitter, "ballotRecord", "(3 : nat64)").await;
    let r3 = to_opt(&r3).cloned();
    checks.check("R1", "the proposal is on the splitter's record and still open", r3.as_ref().map(|r| !to_bool(field(r, "closed"))).unwrap_or(false), format!("{r3:?}"));
    w.jump(3_600 + DAY + 1_200).await;
    w.run(80).await;
    let r3 = to_opt(&query_or_panic(&w.pic, w.splitter, "ballotRecord", "(3 : nat64)").await).cloned();
    let closed = r3.as_ref().map(|r| to_bool(field(r, "closed")) && !to_bool(field(r, "finalRead")) && to_vec(field(r, "votes")).is_empty()).unwrap_or(false);
    checks.check("R2", "a day after its deadline it is closed, unread and with no votes", closed, format!("{r3:?}").chars().take(200).collect::<String>());
    let left = to_u128(&query_or_panic(&w.pic, w.sns, "faultsLeft", "(\"get_proposal\")").await);
    w.run(80).await;
    let left2 = to_u128(&query_or_panic(&w.pic, w.sns, "faultsLeft", "(\"get_proposal\")").await);
    checks.check("R3", "once closed it is not read again", left == left2 && left < 100_000, format!("faults left {left} then {left2}"));
    w.call(w.sns, "inject", "(\"get_proposal\", 0 : nat)").await;
    w.check_books(&mut checks, "K10").await;

    holder_ingress_topups_scale(&mut checks).await;

    // ── result ────────────────────────────────────────────────────────────────────
    let failed = checks.results.iter().filter(|r| !r.1).map(|r| r.0.clone()).collect::<Vec<String>>();
    eprintln!("\nchecks: {}   failures: {}", checks.results.len(), failed.len());
    checks.write_report();
    assert!(failed.is_empty(), "failed: {failed:?}");
}

impl World {
    /// Bound to the mock SNS and out of its swap: the first period is a day away.
    async fn bound_and_normal(&self) {
        self.call(self.sns, "setDapps", &format!("(vec {{ principal \"{}\" }})", self.splitter)).await;
        self.pic.set_controllers(self.splitter, Some(self.admin), vec![self.sns]).await.unwrap();
        self.run(2).await;
        self.call(self.sns, "setMode", "(1 : int32)").await;
        self.run(2).await;
        self.call(self.pool, "inject", "(opt variant { paused })").await; // no buys: the shares are checked exactly
    }

    async fn revenue(&self, icp: u128, btc: u128) {
        self.mint(self.icp, self.zk_icp, None, icp).await;
        self.call(self.zk_icp, "addRevenue", &format!("({icp} : nat)")).await;
        self.call(self.zk_icp, "refreshFee", "()").await;
        self.mint(self.btc, self.zk_btc, None, btc).await;
        self.call(self.zk_btc, "addRevenue", &format!("({btc} : nat)")).await;
        self.call(self.zk_btc, "refreshFee", "()").await;
        for zk in [self.zk_icp, self.zk_btc] {
            self.call(zk, "setRecipient", &format!("(opt {})", account_text(self.splitter, None))).await;
        }
    }

    async fn drop_world(self) {
        self.pic.drop().await;
    }
}

const ALL_PERMISSIONS: [i32; 10] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10];

/// The holder canister's neurons earn nothing until handed over (X), ingress (I),
/// a top-up the CMC has not answered is notified again next period (N), and the share-out
/// at 40,000 neurons (S).
async fn holder_ingress_topups_scale(checks: &mut Checks) {
    // ── X: neurons the holder canister still holds earn neither share ─────────────
    eprintln!("\n-- X: the holder canister's neurons --");
    let w = World::new().await;
    w.bound_and_normal().await;
    let (erin, frank) = (user(21), user(22));
    let (g0, c1, c2, n5) = ([0xB0u8; 32], [0xB1u8; 32], [0xB2u8; 32], [0xB5u8; 32]);
    let delay = format!("DissolveDelaySeconds = {MAX_DELAY} : nat64");
    // g0: a genesis neuron (only the holder canister); c1: granted to erin, the holder canister
    // not yet removed; c2: handed over (erin only); n5: an ordinary neuron.
    w.call(w.sns, "putNeuron", &neuron_text(&g0, 50_000_000_000, &delay, u64::MAX, &[(w.holder, &ALL_PERMISSIONS)])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&c1, 20_000_000_000, &delay, u64::MAX, &[(w.holder, &ALL_PERMISSIONS), (erin, &ALL_PERMISSIONS)])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&c2, 20_000_000_000, &delay, u64::MAX, &[(erin, &ALL_PERMISSIONS)])).await;
    w.call(w.sns, "putNeuron", &neuron_text(&n5, 10_000_000_000, &delay, u64::MAX, &[(frank, &[5])])).await;
    let vp = |s: u128| voting_power_oracle(s, MAX_DELAY, 0);
    let now = w.now_seconds().await;
    // Every one of them votes except n5; only c2's vote is a handed-over neuron's.
    w.call(w.sns, "putProposal", &proposal_text(1, now, DAY / 2, &[(&g0, 1, vp(50_000_000_000) as u64), (&c1, 1, vp(20_000_000_000) as u64), (&c2, 1, vp(20_000_000_000) as u64), (&n5, 0, vp(10_000_000_000) as u64)])).await;
    let icp_revenue: u128 = 1_000_000_000;
    w.revenue(icp_revenue, 100_000).await;
    w.jump(DAY).await;
    w.run(40).await;
    checks.eq("X0", "one period has run", w.period_count().await, 1);
    let p1 = w.periods().await[0].clone();
    checks.eq("X1", "eligible: c2 and n5; passed over as the holder canister's: g0 and c1", (to_u128(field(&p1, "neurons")), to_u128(field(&p1, "heldByHolder"))), (2, 2));
    let snap = to_opt(&query_or_panic(&w.pic, w.splitter, "snapshot", "()").await).cloned().unwrap();
    let mut held = to_vec(field(&snap, "heldByHolder")).iter().map(to_text).collect::<Vec<String>>();
    held.sort();
    let mut weights = to_vec(field(&snap, "weights")).iter().map(|x| match x { IDLValue::Record(f) => to_text(&f[0].val), _ => String::new() }).collect::<Vec<String>>();
    weights.sort();
    checks.check("X2", "the snapshot lists g0 and c1 as held and weighs only c2 and n5", held == vec![hex_of(&g0), hex_of(&c1)] && weights == vec![hex_of(&c2), hex_of(&n5)], format!("held {held:?} weights {weights:?}"));
    checks.eq("X3", "voters: c2 only (g0's and c1's votes earn nothing while the holder canister holds them)", to_u128(field(&p1, "voters")), 1);
    let s = icp_revenue - 2 * ICP_FEE;
    let voters = s * 500 / 10_000;
    let stakers = s - s * 2_000 / 10_000 - s * 1_000 / 10_000 - voters;
    let total = vp(20_000_000_000) + vp(10_000_000_000);
    let want_c2 = share_of(stakers, vp(20_000_000_000), total) + voters;
    let want_n5 = share_of(stakers, vp(10_000_000_000), total);
    checks.eq("X4", "c2 and n5 credited exactly as the oracle computes without the held neurons", (w.claimable(&c2, w.icp).await, w.claimable(&n5, w.icp).await), (want_c2, want_n5));
    checks.eq("X5", "g0 and c1 credited nothing", (w.neuron_account(&g0, w.icp).await.is_none(), w.neuron_account(&c1, w.icp).await.is_none()), (true, true));
    let icp1 = period_totals(&p1, w.icp);
    checks.eq("X6", "the whole stakers' and voters' shares went to c2 and n5 (less rounding)", to_u128(field(&icp1, "stakersRecorded")) + to_u128(field(&icp1, "votersRecorded")), want_c2 + want_n5);
    w.check_books(checks, "XK1").await;

    // ── I: ingress ────────────────────────────────────────────────────────────────
    eprintln!("\n-- I: ingress --");
    let r = try_update(&w.pic, w.splitter, Principal::anonymous(), "claim", &claim_text(&c2, w.icp, &account_text(erin, None))).await;
    checks.check("I1", "an anonymous claim is refused before it runs", r.is_err(), format!("{r:?}").chars().take(160).collect::<String>());
    let r = try_update(&w.pic, w.splitter, frank, "claim", &claim_text(&c2, w.icp, &account_text(frank, None))).await;
    checks.check("I2", "a signed claim runs (and is refused by the claim's own permission check)", r.as_ref().map(|v| !is_ok_result(v)).unwrap_or(false), format!("{r:?}").chars().take(160).collect::<String>());
    let mut refused = Vec::new();
    for m in ["tick", "bind", "reconcile"] {
        if try_update(&w.pic, w.splitter, frank, m, "()").await.is_err() {
            refused.push(m);
        }
    }
    checks.eq("I3", "tick, bind and reconcile refused as ingress, signed or not", refused, vec!["tick", "bind", "reconcile"]);
    let mut from_canister = Vec::new();
    for m in ["tick", "bind", "reconcile"] {
        if w.via_proxy(m, "()").await.is_ok() {
            from_canister.push(m);
        }
    }
    checks.eq("I4", "the same three answer a canister", from_canister, vec!["tick", "bind", "reconcile"]);
    let r = update_or_panic(&w.pic, w.splitter, erin, "claim", &claim_text(&c2, w.icp, &account_text(erin, None))).await;
    checks.check("I5", "c2's new controller claims c2's credit", is_ok_result(&r), result_text(&r));

    // ── N: a top-up the CMC has not answered is notified again next period ───────
    eprintln!("\n-- N: top-ups notified again --");
    // c1 is handed over before period 2: it earns from then on.
    w.call(w.sns, "putNeuron", &neuron_text(&c1, 20_000_000_000, &delay, u64::MAX, &[(erin, &ALL_PERMISSIONS)])).await;
    w.call(w.sns, "setCycles", &format!("(principal \"{}\", 1_000_000_000_000 : nat)", w.sns)).await;
    let processing = vec![CmcFault::Processing; 25];
    update_typed(&w.pic, w.cmc, w.admin, "inject", Encode!(&processing).unwrap()).await;
    w.revenue(500_000_000, 50_000).await;
    w.jump(DAY).await;
    w.run(60).await;
    checks.eq("N0", "two periods have run", w.period_count().await, 2);
    let p2 = w.periods().await[1].clone();
    checks.eq("X7", "period 2: c1, handed over, earns; only g0 is passed over", (to_u128(field(&p2, "neurons")), to_u128(field(&p2, "heldByHolder"))), (3, 1));
    let t2 = to_vec(field(&p2, "topUps"));
    let t2_text = format!("{}", field(&p2, "topUps"));
    let pending = t2.len() == 1 && !to_bool(field(&t2[0], "final")) && to_text(to_opt(field(&t2[0], "result")).unwrap_or(&IDLValue::Text(String::new()))).contains("notified again next period");
    checks.check("N1", "period 2: the CMC answered Processing 20 times; the top-up is not final and says it is notified again", pending, t2_text.chars().take(240).collect::<String>());
    let at_cmc = w.balance(w.icp, w.cmc, Some(&cmc_subaccount(w.sns))).await;
    w.revenue(500_000_000, 50_000).await;
    w.jump(DAY).await;
    w.run(60).await;
    checks.eq("N2", "three periods have run", w.period_count().await, 3);
    let p3 = w.periods().await[2].clone();
    let t3 = to_vec(field(&p3, "topUps"));
    let t3_text = format!("{}", field(&p3, "topUps"));
    let done = t3.len() == 1
        && to_bool(field(&t3[0], "final"))
        && to_u128(field(&t3[0], "period")) == 1
        && to_text(to_opt(field(&t3[0], "result")).unwrap_or(&IDLValue::Text(String::new()))).contains("topped up");
    checks.check("N3", "period 3: the same top-up (booked in period 2) is notified again and topped up; no second top-up for the same canister", done, t3_text.chars().take(240).collect::<String>());
    checks.eq("N4", "no second ICP transfer to the canister's CMC account", w.balance(w.icp, w.cmc, Some(&cmc_subaccount(w.sns))).await, at_cmc);
    let notified = to_vec(&query_or_panic(&w.pic, w.cmc, "notifications", "()").await);
    checks.eq("N5", "the CMC credited the block once, with every injected Processing used", (notified.len(), to_u128(&query_or_panic(&w.pic, w.cmc, "faultsLeft", "()").await)), (1, 0));
    w.check_books(checks, "XK2").await;
    w.drop_world().await;

    // ── S: the share-out at 40,000 neurons ───────────────────────────────────────
    // MPV_SKIP_SCALE=1 leaves this section out (planted faults aimed elsewhere); a full run
    // never sets it.
    if std::env::var("MPV_SKIP_SCALE").is_ok() {
        eprintln!("\n-- S: skipped (MPV_SKIP_SCALE) --");
        return;
    }
    eprintln!("\n-- S: 40,000 neurons --");
    let w = World::new().await;
    w.bound_and_normal().await;
    let n: u64 = 40_000;
    let voters_n: u64 = 10_000;
    let mut from = 0u64;
    while from < n {
        w.call(w.sns, "generateNeurons", &format!("({from} : nat, 5_000 : nat, 1_000_000_000 : nat64, {MAX_DELAY} : nat64, principal \"{}\")", user(30))).await;
        from += 5_000;
    }
    let now = w.now_seconds().await;
    w.call(w.sns, "generateProposal", &format!("(1 : nat64, {now} : nat64, {} : nat64, 0 : nat, {voters_n} : nat, {} : nat64)", DAY / 2, voting_power_oracle(1_000_000_000, MAX_DELAY, u64::MAX))).await;
    let icp_revenue: u128 = 1_000_000_000;
    w.revenue(icp_revenue, 100_000).await;
    w.jump(DAY).await;
    // Watch the Record step: while credits are still being written, the books must count
    // them as owed, not as unshared (a measurement in between would share them twice).
    let mut rounds = 0;
    let mut mid_record: Option<(u128, u128)> = None;
    while w.period_count().await < 1 && rounds < 400 {
        w.run(1).await;
        rounds += 1;
        let st = w.status().await;
        let writing = to_opt(field(&st, "recording")).map(|r| (to_u128(field(r, "written")), to_u128(field(r, "total"))));
        if mid_record.is_none() && matches!(writing, Some((done, total)) if done > 0 && done < total) {
            let rows = to_vec(&w.proxied("reconcile", "()").await);
            let icp_row = rows.iter().find(|r| matches!(field(r, "token"), IDLValue::Principal(p) if *p == w.icp)).cloned().unwrap();
            mid_record = Some((to_u128(field(&icp_row, "unshared")), to_u128(field(&icp_row, "owed"))));
        }
    }
    let p = w.periods().await.first().cloned();
    let (neurons, voters, instr) = p.as_ref().map(|p| (to_u128(field(p, "neurons")), to_u128(field(p, "voters")), to_u128(field(p, "recordInstructions")))).unwrap_or((0, 0, 0));
    checks.eq("S1", "the period ran over 40,000 neurons and 10,000 voters", (neurons, voters), (n as u128, voters_n as u128));
    // Bound: no share-out message may take more than a quarter of the 40 billion
    // instructions an update message may use.
    checks.check("S2", "the share-out at 40,000 neurons takes at most a quarter of the per-message instruction limit (10,000,000,000)", instr > 0 && instr <= 10_000_000_000, format!("{instr} instructions ({:.2}% of the limit)", instr as f64 * 100.0 / 40_000_000_000.0));
    let s_icp = icp_revenue - 2 * ICP_FEE;
    let voters_share = s_icp * 500 / 10_000;
    let stakers_share = s_icp - s_icp * 2_000 / 10_000 - s_icp * 1_000 / 10_000 - voters_share;
    let scale_id = |i: u32| { let mut id = [0u8; 32]; id[0] = 0xA5; id[1..5].copy_from_slice(&i.to_be_bytes()); id };
    let first = w.claimable(&scale_id(0), w.icp).await;
    let last = w.claimable(&scale_id(n as u32 - 1), w.icp).await;
    checks.eq("S3", "the first neuron (a voter) and the last (not a voter) are credited exactly", (first, last), (stakers_share / n as u128 + voters_share / voters_n as u128, stakers_share / n as u128));
    let p_icp = p.as_ref().map(|p| period_totals(p, w.icp));
    let recorded = p_icp.as_ref().map(|t| to_u128(field(t, "stakersRecorded")) + to_u128(field(t, "votersRecorded"))).unwrap_or(0);
    checks.check(
        "S4",
        "while the credits were being written, the books counted all of them as owed: what was unshared was only the rounding left over",
        matches!(mid_record, Some((unshared, owed)) if owed == recorded && unshared == s_icp - s_icp * 2_000 / 10_000 - s_icp * 1_000 / 10_000 - recorded),
        format!("mid-record (unshared, owed) {mid_record:?}; recorded {recorded}"),
    );
    w.check_books(checks, "XK3").await;
    w.drop_world().await;
}
