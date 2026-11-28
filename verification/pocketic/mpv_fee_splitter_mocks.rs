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
//!   PH the private holders' share: the yield destinations accepted and refused, the share
//!      paid to the ICP pool's yield account, kept in reserve for a token with none.
//!   CA the deposit campaign: opening, joining and its refusals, every ledger and pool fault
//!      on the way (lost replies, a pending shield, a rejected call, a finalized-then-lost
//!      shield, no-effect retries, a busy pool, refused notes), the lock, the refunds.
//!   CW the window expiring by itself, the unused budget returned to the treasury, pulls
//!      decided after the ledger's deduplication window.
//!   UF the upgrade from the first installed module (daccbe9b…) with state and a transfer in
//!      flight, through the migration (MPV_BASE_WASM).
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

/// A reply that is itself a candid message carried in a blob (the proxy's and the mock SNS's
/// raw calls), decoded.
fn blob_reply(bytes: &[u8]) -> IDLValue {
    match decode_or_panic(bytes) {
        IDLValue::Blob(inner) => decode_or_panic(&inner),
        IDLValue::Vec(v) => decode_or_panic(&v.iter().map(|x| match x { IDLValue::Nat8(b) => *b, _ => panic!("blob") }).collect::<Vec<u8>>()),
        other => panic!("unexpected raw reply {other}"),
    }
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
    /// When set, every round adds one block to the ICP ledger (a mint to an account nobody
    /// uses), as the real ledger always has new blocks: the index's newest block then always
    /// tells the splitter how far the history reaches.
    heartbeat: std::cell::Cell<bool>,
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
    config_text5((shares.0, shares.1, shares.2, shares.3, 0), period_seconds)
}

/// The config with all five shares (the fifth: the private holders'). The first module reads
/// the same text and ignores `shieldedBps` (a record may carry fields its reader lacks).
fn config_text5(shares: (u64, u64, u64, u64, u64), period_seconds: u64) -> String {
    format!(
        "record {{ shares = record {{ stakersBps = {} : nat; buybackBps = {} : nat; daoBps = {} : nat; votersBps = {} : nat; shieldedBps = {} : nat }}; \
         periodSeconds = {period_seconds} : nat; cycleFloor = 2_000_000_000_000 : nat; cycleTarget = 5_000_000_000_000 : nat; \
         maxCyclesIcpPerPeriod = 100_000_000 : nat; buyMinE8s = 1_000_000 : nat; buyMaxE8s = 5_000_000 : nat; \
         buyDelayMinSeconds = 600 : nat; buyDelayMaxSeconds = 1_800 : nat; maxIcpE8sPerMenes = 2_000_000 : nat; \
         ballotReadSeconds = 600 : nat }}",
        shares.0, shares.1, shares.2, shares.3, shares.4
    )
}

impl World {
    async fn new() -> World {
        World::new_with(read_or_panic(&PathBuf::from(std::env::var("MPV_SPLITTER_WASM").expect("MPV_SPLITTER_WASM")))).await
    }

    async fn new_with(splitter_wasm: Vec<u8>) -> World {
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
        World { pic, admin, icp, btc, menes, zk_icp, zk_btc, sns, mpv_ledger, cmc, pool, splitter, splitter_wasm, holder, proxy, heartbeat: std::cell::Cell::new(false) }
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

    /// A call governance makes (through the mock SNS's raw exec): the splitter sees governance
    /// as the caller, as it does for an executed proposal.
    async fn gov(&self, method: &str, args: &str) -> Result<IDLValue, String> {
        let arg = Encode!(&self.splitter, &method.to_string(), &encode_or_panic(args)).unwrap();
        match self.pic.update_call(self.sns, self.admin, "execRaw", arg).await {
            Ok(bytes) => Ok(blob_reply(&bytes)),
            Err(e) => Err(format!("{e:?}")),
        }
    }

    async fn proxied(&self, method: &str, args: &str) -> IDLValue {
        self.via_proxy(method, args).await.unwrap_or_else(|e| panic!("{method} via the proxy: {e}"))
    }

    /// Let the splitter's 15-second timer run `rounds` times.
    async fn run(&self, rounds: usize) {
        for _ in 0..rounds {
            if self.heartbeat.get() {
                self.mint(self.icp, user(250), None, 1).await;
            }
            self.pic.advance_time(Duration::from_secs(16)).await;
            self.pic.tick().await;
            self.pic.tick().await;
        }
    }

    async fn jump(&self, seconds: u64) {
        self.pic.advance_time(Duration::from_secs(seconds)).await;
        self.run(3).await;
    }

    /// The campaign texts built from here count from now.
    async fn count_from_now(&self) {
        let t = self.pic.get_time().await.as_nanos_since_unix_epoch() as u128;
        COUNTS_FROM.with(|c| c.set(t));
    }
    /// Open the campaign and catch its history up to the opening, as the first ticks do on the
    /// IC: a ledger block after the opening (the ICP ledger always has newer ones), then ticks
    /// until the history has gone through to the opening, so joins are taken.
    async fn open_campaign(&self, params: &str) {
        self.gov("dao_open_campaign", params).await.expect("open the campaign");
        for _ in 0..30 {
            self.pic.advance_time(Duration::from_secs(1)).await;
            self.mint(self.icp, user(250), None, 1).await;
            self.run(1).await;
            let c = self.campaign().await;
            if to_u128(field(field(&c, "history"), "through")) >= to_u128(field(&c, "openedAt")) {
                return;
            }
        }
        panic!("the campaign's history did not reach the opening: {}", field(&self.campaign().await, "history"));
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
    let wasm = w.splitter_wasm.clone();
    let init_again = "(record { icpLedger = principal \"aaaaa-aa\"; cmc = principal \"aaaaa-aa\"; snsWasm = principal \"aaaaa-aa\"; menesLedger = principal \"aaaaa-aa\"; menesPool = principal \"aaaaa-aa\"; holderCanister = principal \"aaaaa-aa\"; ledgers = vec {}; config = ".to_string()
        + &config_text((6_500, 2_000, 1_000, 500), DAY) + " })";
    // This module carries the one-time migration from the first installed module (daccbe9b…):
    // installed again over itself, its migration cannot read the state it wrote, so the
    // runtime refuses the upgrade and the IC rolls it back. The release after this one drops
    // the migration (MPV_NEXT_WASM: this source without it, see verification/next_module.sh).
    let again = w.pic.upgrade_eop_canister(w.splitter, wasm, encode_or_panic(&init_again), Some(w.sns)).await;
    let refused = matches!(&again, Err(e) if format!("{e:?}").contains("Memory-incompatible program upgrade"));
    w.run(2).await;
    checks.check(
        "U0",
        "installed again over itself the module is refused, and the splitter carries on unchanged",
        refused && format!("{}", query_or_panic(&w.pic, w.splitter, "books", "()").await) == books_before && w.period_count().await == 2,
        format!("{again:?}").chars().take(200).collect::<String>(),
    );
    // The upgrade to the next release (U1–U6) runs at the end of this world, so every check
    // before it exercises the module under test.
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

    // ── U1–U6: the next release (this source without the one-time migration) ────────
    eprintln!("\n-- U1: the next release --");
    w.run(10).await;
    let books_end = format!("{}", query_or_panic(&w.pic, w.splitter, "books", "()").await);
    let n3_end = format!("{:?}", w.neuron_account(&n3, w.icp).await);
    let cfg_end = format!("{}", query_or_panic(&w.pic, w.splitter, "getConfig", "()").await);
    let periods_end = w.period_count().await;
    let next = read_or_panic(&PathBuf::from(std::env::var("MPV_NEXT_WASM").expect("MPV_NEXT_WASM (verification/next_module.sh)")));
    let up = w.pic.upgrade_eop_canister(w.splitter, next, encode_or_panic(&init_again), Some(w.sns)).await;
    checks.check("U1", "the next module (no migration) upgrades over it with its memory kept", up.is_ok(), format!("{up:?}"));
    let cfg = query_or_panic(&w.pic, w.splitter, "getConfig", "()").await;
    checks.check(
        "U2",
        "the upgrade argument changes nothing: the config, ledgers and shares are exactly the DAO's",
        format!("{cfg}") == cfg_end && matches!(field(&cfg, "icpLedger"), IDLValue::Principal(p) if *p == w.icp) && matches!(field(&cfg, "holderCanister"), IDLValue::Principal(p) if *p == w.holder),
        "",
    );
    let b3 = query_or_panic(&w.pic, w.splitter, "getBinding", "()").await;
    checks.eq("U3", "the binding survives", format!("{}", field(&b3, "binding")), format!("{}", field(&b, "binding")));
    checks.eq("U4", "the books survive", format!("{}", query_or_panic(&w.pic, w.splitter, "books", "()").await), books_end);
    checks.eq("U5", "the neuron accounts survive", format!("{:?}", w.neuron_account(&n3, w.icp).await), n3_end);
    w.jump(DAY).await;
    w.run(60).await;
    checks.eq("U6", "the next release runs the next period", w.period_count().await, periods_end + 1);
    w.check_books(&mut checks, "K11").await;

    holder_ingress_topups_scale(&mut checks).await;
    private_holders_share(&mut checks).await;
    deposit_campaign(&mut checks).await;
    campaign_floor(&mut checks).await;
    campaign_history(&mut checks).await;
    campaign_earlier(&mut checks).await;
    campaign_window_and_return(&mut checks).await;
    upgrade_from_first_module(&mut checks).await;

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

// ── Y, C, R, V: the private holders' share, the deposit campaign, the upgrade ────────

/// Every fault the mock ledger takes, for a typed (mixed) fault queue.
#[derive(CandidType, Deserialize, Clone, Copy)]
enum IcrcFault {
    #[serde(rename = "reject")]
    Reject,
    #[serde(rename = "lostReply")]
    LostReply,
    #[serde(rename = "tempUnavailable")]
    TempUnavailable,
    #[serde(rename = "genericError")]
    GenericError,
    #[serde(rename = "tooOld")]
    TooOld,
    #[serde(rename = "pass")]
    Pass,
}

const ICP_E8S: u128 = 100_000_000;
const SEAT_MIN: u128 = 1_000 * ICP_E8S;
const BONUS: u128 = 50 * ICP_E8S;
const EPH_LEN: usize = 32;
const CT_LEN: usize = 120;
/// The pools' hardening release charges this much for one proof check (ProofGate.mo).
const PROOF_PRICE: u64 = 30_000_000_000;
/// What the pool holds when the campaign opens (3pwrb held about 880 ICP on 2026-11-27).
const OPEN_VALUE: u128 = 875 * ICP_E8S;
const FLOOR_BPS: u64 = 9_000;
const CHARGE: u128 = 10_000_000;

/// The splitter's tagged subaccounts, written out here from the specification (Logic.mo
/// taggedSubaccount): the domain's bytes zero-padded to 24, the index big-endian in the last 8.
fn tagged_subaccount(domain: &str, index: u64) -> [u8; 32] {
    let mut s = [0u8; 32];
    let d = domain.as_bytes();
    s[..d.len()].copy_from_slice(d);
    s[24..].copy_from_slice(&index.to_be_bytes());
    s
}
fn budget_sub() -> [u8; 32] {
    tagged_subaccount("mpv-campaign-budget", 0)
}
fn seat_sub(i: u64) -> [u8; 32] {
    tagged_subaccount("mpv-campaign-seat", i)
}
/// What the budget pays per paid seat: the bonus, the fees of the pool's approve and of the
/// bonus note's transfer_from, and the fee of the funding transfer.
fn seat_budget() -> u128 {
    BONUS + 3 * ICP_FEE
}
fn commitment(tag: u8, note: u8) -> [u8; 32] {
    let mut c = [tag; 32];
    c[31] = note;
    c
}
fn note_text(c: &[u8; 32], eph: usize, ct: usize) -> String {
    format!(
        "record {{ commitment = {}; ephemeral_key = {}; note_ciphertext = {}; proof_hex = \"ab\" }}",
        blob_text(c),
        blob_text(&vec![7u8; eph]),
        blob_text(&vec![9u8; ct])
    )
}
fn join_text(deposit: u128, dep: &[u8; 32], bon: &[u8; 32], eph: usize) -> String {
    format!(
        "(record {{ from_subaccount = null; deposit = {deposit} : nat64; deposit_note = {}; bonus_note = {} }})",
        note_text(dep, eph, CT_LEN),
        note_text(bon, EPH_LEN, CT_LEN)
    )
}
thread_local! {
    /// The moment (ns) the campaign texts count from: set from the PocketIC clock by each group
    /// before it builds its texts (`World::count_from_now`).
    static COUNTS_FROM: std::cell::Cell<u128> = const { std::cell::Cell::new(0) };
}
fn campaign_text(pool: Principal, index: Principal, seats: u64, qualify: u64, window: u64, floor_bps: u64, charge: u128, excluded: &[Principal]) -> String {
    campaign_text_sub(pool, index, None, seats, qualify, window, floor_bps, charge, excluded)
}
#[allow(clippy::too_many_arguments)]
fn campaign_text_sub(pool: Principal, index: Principal, pool_sub: Option<&[u8]>, seats: u64, qualify: u64, window: u64, floor_bps: u64, charge: u128, excluded: &[Principal]) -> String {
    let ex = excluded.iter().map(|p| format!("principal \"{p}\"")).collect::<Vec<_>>().join("; ");
    let sub = match pool_sub { Some(b) => format!("opt {}", blob_text(b)), None => "null".into() };
    format!(
        "(record {{ pool = principal \"{pool}\"; seats = {seats} : nat; minDeposit = {SEAT_MIN} : nat; bonus = {BONUS} : nat; \
         qualifySeconds = {qualify} : nat; windowSeconds = {window} : nat; floorBps = {floor_bps} : nat; refusedNoteCharge = {charge} : nat; \
         excluded = vec {{ {ex} }}; index = principal \"{index}\"; poolSubaccount = {sub}; countsFrom = {cf} : int }})",
        cf = COUNTS_FROM.with(|c| c.get())
    )
}
fn yield_text(token: Principal, to: Option<(Principal, Option<&[u8]>)>) -> String {
    match to {
        Some((o, s)) => format!("(record {{ token = principal \"{token}\"; to = opt {} }})", account_text(o, s)),
        None => format!("(record {{ token = principal \"{token}\"; to = null }})"),
    }
}
fn blob_of(v: &IDLValue) -> Vec<u8> {
    match v {
        IDLValue::Blob(b) => b.clone(),
        IDLValue::Vec(items) => items.iter().map(|x| match x { IDLValue::Nat8(b) => *b, other => panic!("not a byte: {other}") }).collect(),
        other => panic!("not a blob: {other}"),
    }
}
fn account_is(v: &IDLValue, owner: Principal, sub: Option<&[u8]>) -> bool {
    let o = matches!(field(v, "owner"), IDLValue::Principal(p) if *p == owner);
    let s = match (to_opt(field(v, "subaccount")), sub) {
        (Some(x), Some(want)) => blob_of(x) == want,
        (None, None) => true,
        _ => false,
    };
    o && s
}
const STAGES: [&str; 13] = ["Pulling", "Approving", "ShieldDeposit", "Qualifying", "Unclaimed", "Funding", "ApprovingBonus", "ShieldBonus", "Charging", "Refunding", "Done", "Forfeited", "Refunded"];
fn stage_of(seat: &IDLValue) -> &'static str {
    let st = field(seat, "stage");
    for n in STAGES {
        if variant(st, n).is_some() {
            return n;
        }
    }
    "?"
}
fn is_err_variant(v: &Result<IDLValue, String>) -> bool {
    match v {
        Ok(x) => variant(x, "err").is_some(),
        Err(_) => true,
    }
}

/// A join refused for exactly this reason (the refusal's own text), not for another one.
fn refused_for(v: &Result<IDLValue, String>, why: &str) -> bool {
    matches!(v, Ok(x) if variant(x, "err").map(to_text).as_deref() == Some(why))
}

impl World {
    async fn campaign_status(&self) -> IDLValue {
        query_or_panic(&self.pic, self.splitter, "campaign_status", "()").await
    }
    /// The owner's newest seat (a seat refunded before its deposit reached the pool stays in
    /// the record when its owner joins again).
    async fn seat_of(&self, owner: Principal) -> Option<IDLValue> {
        to_vec(field(&self.campaign_status().await, "seats")).into_iter().rev().find(|x| account_is(field(x, "owner"), owner, None))
    }
    async fn campaign(&self) -> IDLValue {
        to_opt(field(&self.campaign_status().await, "campaign")).cloned().expect("a campaign")
    }
    async fn seat_index(&self, owner: Principal) -> u64 {
        to_u128(field(&self.seat_of(owner).await.unwrap_or_else(|| panic!("no seat for {owner}")), "index")) as u64
    }
    async fn icp_of(&self, owner: Principal) -> u128 {
        self.balance(self.icp, owner, None).await
    }
    async fn seat_balance(&self, i: u64) -> u128 {
        self.balance(self.icp, self.splitter, Some(&seat_sub(i))).await
    }
    async fn budget_balance(&self) -> u128 {
        self.balance(self.icp, self.splitter, Some(&budget_sub())).await
    }
    /// A joiner as the app makes one: the deposit and four ledger fees (its own approve, and
    /// the pull's deposit + 2 fees + the pull's fee), and an approval of the splitter for the
    /// deposit plus three fees.
    async fn fund_joiner(&self, j: Principal, deposit: u128) {
        self.mint(self.icp, j, None, deposit + 4 * ICP_FEE).await;
        let a = format!(
            "(record {{ from_subaccount = null; spender = {}; amount = {} : nat; expected_allowance = null; expires_at = null; fee = null; memo = null; created_at_time = null }})",
            account_text(self.splitter, None),
            deposit + 3 * ICP_FEE
        );
        let r = update_or_panic(&self.pic, self.icp, j, "icrc2_approve", &a).await;
        assert!(variant(&r, "Ok").is_some(), "approve for {j}: {r}");
    }
    async fn join(&self, j: Principal, deposit: u128, dep: &[u8; 32], bon: &[u8; 32], eph: usize) -> Result<IDLValue, String> {
        try_update(&self.pic, self.splitter, j, "campaign_join", &join_text(deposit, dep, bon, eph)).await
    }
    async fn inject_icrc(&self, ledger: Principal, method: &str, faults: Vec<IcrcFault>) {
        update_typed(&self.pic, ledger, self.admin, "inject", Encode!(&method.to_string(), &faults).unwrap()).await;
    }
    async fn shield_state(&self) -> IDLValue {
        query_or_panic(&self.pic, self.zk_icp, "shieldState", "()").await
    }
}

async fn private_holders_share(checks: &mut Checks) {
    // ── Y: the private holders' share ─────────────────────────────────────────────
    eprintln!("\n-- PH: the private holders' share --");
    let w = World::new().await;
    w.bound_and_normal().await;
    let gov = w.sns;
    let ysub = [2u8; 32]; // MockZk's yield subaccount
    let ok = |v: &IDLValue| variant(v, "Ok").is_some();
    let err = |v: &IDLValue| variant(v, "Err").is_some();
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.icp, Some((w.zk_icp, Some(&ysub))))).await;
    checks.check("PH1", "the account the ICP pool names as its yield account is accepted", ok(&v), format!("{v}"));
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.icp, Some((user(30), None)))).await;
    checks.check("PH2", "an account that is neither the treasury nor a listed pool is refused", err(&v), format!("{v}"));
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.btc, Some((gov, None)))).await;
    checks.check("PH3", "ckBTC cannot be paid to the SNS treasury", err(&v), format!("{v}"));
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.icp, Some((w.zk_btc, Some(&ysub))))).await;
    checks.check("PH4", "a pool of another token is refused", err(&v), format!("{v}"));
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.icp, Some((w.zk_icp, Some(&[3u8; 32]))))).await;
    checks.check("PH5", "an account of the pool that the pool does not name is refused", err(&v), format!("{v}"));
    let v = w.call(w.splitter, "validate_set_yield_account", &yield_text(w.icp, Some((gov, None)))).await;
    checks.check("PH6", "ICP may go to the SNS treasury", ok(&v), format!("{v}"));
    let r = try_update(&w.pic, w.splitter, w.admin, "dao_set_yield_account", &yield_text(w.icp, Some((w.zk_icp, Some(&ysub))))).await;
    checks.check("PH7", "only governance can set it", r.is_err(), "");
    w.call(w.zk_icp, "setYieldAccount", &format!("(opt {})", account_text(w.zk_icp, Some(&[4u8; 32])))).await;
    let r = w.gov("dao_set_yield_account", &yield_text(w.icp, Some((w.zk_icp, Some(&ysub))))).await;
    checks.check("PH8", "execution reads the pool again: a pool that now names another account is refused", r.is_err(), format!("{r:?}").chars().take(160).collect::<String>());
    w.call(w.zk_icp, "setYieldAccount", "(null)").await;

    w.gov("dao_update_config", &format!("({})", config_text5((6_500, 2_000, 0, 500, 1_000), DAY))).await.expect("shares 65/20/0/5/10");
    w.gov("dao_set_yield_account", &yield_text(w.icp, Some((w.zk_icp, Some(&ysub))))).await.expect("ICP yield to the pool");
    let n = [0xC1u8; 32];
    w.call(w.sns, "putNeuron", &neuron_text(&n, 10_000_000_000, &format!("DissolveDelaySeconds = {MAX_DELAY} : nat64"), u64::MAX, &[(user(31), &[5])])).await;
    let gov_before = w.icp_of(gov).await;
    w.revenue(2_000_000_000, 1_000_000).await;
    w.jump(DAY).await;
    w.run(40).await;
    checks.eq("PH9", "one period has run", w.period_count().await, 1);
    let p = w.periods().await[0].clone();
    let (ti, tb) = (period_totals(&p, w.icp), period_totals(&p, w.btc));
    let (si, sb) = (to_u128(field(&ti, "shareable")), to_u128(field(&tb, "shareable")));
    let (yi, yb) = (to_u128(field(&ti, "shielded")), to_u128(field(&tb, "shielded")));
    checks.check("PH10", "the shareable amounts are not trivially small", si > 1_000_000 && sb > 10_000, format!("icp {si} btc {sb}"));
    checks.eq("PH11", "ICP and ckBTC: private holders 10% of the shareable (floored), the DAO 0", (yi, to_u128(field(&ti, "dao")), yb, to_u128(field(&tb, "dao"))), (si * 1_000 / 10_000, 0, sb * 1_000 / 10_000, 0));
    checks.eq("PH12", "the ICP pool's yield account holds the ICP share less one fee (read from the ledger)", w.balance(w.icp, w.zk_icp, Some(&ysub)).await, yi - ICP_FEE);
    let (bi, bb) = (w.book(w.icp).await, w.book(w.btc).await);
    checks.eq(
        "PH13",
        "books: the ICP reserve paid out in full; ckBTC (no yield account) kept in its reserve",
        (to_u128(field(&bi, "shieldedReserve")), to_u128(field(&bi, "paidYield")), to_u128(field(&bb, "shieldedReserve")), to_u128(field(&bb, "paidYield"))),
        (0, yi, yb, 0),
    );
    checks.eq("PH14", "a 0% DAO share sends nothing to the treasury", w.icp_of(gov).await - gov_before, 0);
    w.check_books(checks, "K-PH1").await;

    w.gov("dao_set_yield_account", &yield_text(w.icp, None)).await.expect("stop the ICP yield");
    let pool_before = w.balance(w.icp, w.zk_icp, Some(&ysub)).await;
    w.revenue(1_000_000_000, 0).await;
    w.jump(DAY).await;
    w.run(40).await;
    checks.eq("PH15", "a second period has run", w.period_count().await, 2);
    let p2 = w.periods().await[1].clone();
    let yi2 = to_u128(field(&period_totals(&p2, w.icp), "shielded"));
    let bi2 = w.book(w.icp).await;
    checks.check(
        "PH16",
        "with the destination removed the ICP share stays in the reserve and nothing reaches the pool",
        yi2 > 0 && to_u128(field(&bi2, "shieldedReserve")) == yi2 && w.balance(w.icp, w.zk_icp, Some(&ysub)).await == pool_before && to_opt(field(&bi2, "yieldAccount")).is_none(),
        format!("share {yi2} reserve {}", to_u128(field(&bi2, "shieldedReserve"))),
    );
    w.check_books(checks, "K-PH2").await;
    w.drop_world().await;
}

async fn deposit_campaign(checks: &mut Checks) {
    // ── C: the deposit campaign ───────────────────────────────────────────────────
    eprintln!("\n-- CA: the deposit campaign --");
    let w = World::new().await;
    w.bound_and_normal().await;
    w.heartbeat.set(true);
    let gov = w.sns;
    w.call(w.zk_icp, "setShape", &format!("(opt record {{ ephemeral_key_len = {EPH_LEN} : nat; note_ciphertext_len = {CT_LEN} : nat }})")).await;
    // The pool checks proofs only when paid, as the hardening release does.
    w.call(w.zk_icp, "setPrice", &format!("(opt ({PROOF_PRICE} : nat64))")).await;
    // What the pool holds before the campaign: the floor's base.
    w.mint(w.icp, w.zk_icp, None, OPEN_VALUE).await;
    w.call(w.zk_icp, "addValue", &format!("({OPEN_VALUE} : nat)")).await;
    let fa = query_or_panic(&w.pic, w.splitter, "campaign_funding_account", "()").await;
    checks.check("CA0", "the funding account is the splitter's budget subaccount as specified", account_is(&fa, w.splitter, Some(&budget_sub())), format!("{fa}"));
    let excluded = user(39);
    const SEATS: u64 = 11;
    w.count_from_now().await;
    let params = campaign_text(w.zk_icp, w.icp, SEATS, 30 * DAY, 90 * DAY, FLOOR_BPS, CHARGE, &[excluded]);
    let need = SEATS as u128 * seat_budget() + ICP_FEE;
    w.mint(w.icp, w.splitter, Some(&budget_sub()), need - 1).await;
    let v = w.call(w.splitter, "validate_open_campaign", &params).await;
    checks.check("CA1", "refused while the budget is one e8s short", variant(&v, "Err").is_some(), format!("{v}"));
    w.mint(w.icp, w.splitter, Some(&budget_sub()), 1).await;
    let v = w.call(w.splitter, "validate_open_campaign", &params).await;
    checks.check("CA2", "accepted once the budget holds every seat's part and the return's fee", variant(&v, "Ok").is_some(), format!("{v}"));
    let v = w.call(w.splitter, "validate_open_campaign", &campaign_text(w.zk_btc, w.icp, SEATS, 30 * DAY, 90 * DAY, FLOOR_BPS, CHARGE, &[])).await;
    checks.check("CA3", "refused: a pool that is not a shielded ICP ledger", variant(&v, "Err").is_some(), format!("{v}"));
    let r = try_update(&w.pic, w.splitter, w.admin, "dao_open_campaign", &params).await;
    checks.check("CA4", "only governance can open it", r.is_err(), "");
    let held_at_open = w.balance(w.icp, w.zk_icp, None).await;
    w.open_campaign(&params).await;
    let v = w.call(w.splitter, "validate_open_campaign", &params).await;
    let camp = w.campaign().await;
    let h0 = field(&camp, "history").clone();
    checks.check(
        "CA5",
        "one campaign only; the floor's base is the pool account's balance on the ICP ledger at the opening (from the ledger), and the history starts there",
        variant(&v, "Err").is_some()
            && to_u128(field(&camp, "openValue")) == held_at_open
            && held_at_open >= OPEN_VALUE
            && to_u128(field(&h0, "raw")) == held_at_open
            && to_u128(field(&h0, "value")) == held_at_open
            && to_opt(field(&h0, "lastBlock")).is_some(),
        format!("openValue {} ledger {held_at_open} history {h0}", to_u128(field(&camp, "openValue"))),
    );

    // Refusals before any money moves.
    let j = |k: u8| user(40 + k);
    let dep = |k: u8| commitment(0x40 + k, 0);
    let bon = |k: u8| commitment(0x40 + k, 1);
    w.fund_joiner(j(0), SEAT_MIN).await;
    w.fund_joiner(excluded, SEAT_MIN).await;
    let j0_before = w.icp_of(j(0)).await;
    let (d0, b0) = (dep(0), bon(0));
    let refusals = [
        ("excluded", w.join(excluded, SEAT_MIN, &d0, &b0, EPH_LEN).await),
        ("below the minimum", w.join(j(0), SEAT_MIN - 1, &d0, &b0, EPH_LEN).await),
        ("an ephemeral key of another length than the pool's", w.join(j(0), SEAT_MIN, &d0, &b0, EPH_LEN - 1).await),
        ("one commitment for both notes", w.join(j(0), SEAT_MIN, &d0, &d0, EPH_LEN).await),
        ("the anonymous principal", try_update(&w.pic, w.splitter, Principal::anonymous(), "campaign_join", &join_text(SEAT_MIN, &d0, &b0, EPH_LEN)).await),
    ];
    let all_refused = refusals.iter().all(|(_, r)| is_err_variant(r));
    let st = w.campaign_status().await;
    checks.check(
        "CA6",
        "refused before any money moves: excluded, below the minimum, wrong note shape, one commitment twice, anonymous",
        all_refused && to_u128(field(&st, "seatsTaken")) == 0 && w.icp_of(j(0)).await == j0_before,
        refusals.iter().map(|(n, r)| format!("{n}: {}", if is_err_variant(r) { "refused" } else { "ACCEPTED" })).collect::<Vec<_>>().join("; "),
    );

    // A joiner with no approval: the pull fails and the seat is free again.
    let nobody = user(53);
    w.mint(w.icp, nobody, None, SEAT_MIN + 4 * ICP_FEE).await;
    let r = w.join(nobody, SEAT_MIN, &commitment(0x53, 0), &commitment(0x53, 1), EPH_LEN).await;
    checks.check(
        "CA7",
        "no approval: refused, the seat freed, nothing taken",
        is_err_variant(&r) && w.seat_of(nobody).await.is_none() && w.icp_of(nobody).await == SEAT_MIN + 4 * ICP_FEE,
        format!("{r:?}").chars().take(160).collect::<String>(),
    );

    // The pool's faults on the deposit notes come at the join; those on the bonus notes later.
    let shield_faults: [(u8, u8, &str); 8] = [
        (3, 0, "vec { variant { pendingOnce } }"),
        (4, 0, "vec { variant { trapOnce } }"),
        (5, 0, "vec { variant { lostAfterPull } }"),
        (6, 0, "vec { variant { noEffectOnce }; variant { noEffectOnce } }"),
        (7, 1, "vec { variant { refuse } }"),
        (8, 0, "vec { variant { refuse } }"),
        (9, 1, "vec { variant { busyOnce } }"),
        (3, 1, "vec { variant { busyOnce } }"),
    ];
    for (k, note, f) in shield_faults {
        let c = if note == 0 { dep(k) } else { bon(k) };
        w.call(w.zk_icp, "injectShield", &format!("({}, {f})", blob_text(&c))).await;
    }
    let pool_ledger_0 = w.balance(w.icp, w.zk_icp, None).await;
    // Eleven joiners; faults on the way.
    let deposits: Vec<u128> = (0..SEATS as u8).map(|k| if k == 10 { 2_500 * ICP_E8S } else { SEAT_MIN }).collect();
    for k in 0..SEATS as u8 {
        if k > 0 {
            w.fund_joiner(j(k), deposits[k as usize]).await;
        }
        if k == 1 {
            w.inject_icrc(w.icp, "icrc2_transfer_from", vec![IcrcFault::LostReply]).await;
        }
        let (d, b) = (dep(k), bon(k));
        let r = w.join(j(k), deposits[k as usize], &d, &b, EPH_LEN).await;
        if k != 8 {
            assert!(!is_err_variant(&r), "join {k}: {r:?}");
        }
        w.run(2).await;
    }
    w.run(10).await;
    let first8 = w.seat_index(j(8)).await;
    let mut idx = Vec::new();
    for k in 0..SEATS as u8 {
        idx.push(w.seat_index(j(k)).await);
    }
    let st = w.campaign_status().await;
    let seats = to_vec(field(&st, "seats"));
    let by = |seats: &Vec<IDLValue>, i: u64| seats.iter().find(|x| to_u128(field(x, "index")) as u64 == i).unwrap().clone();
    let ten: Vec<usize> = (0..SEATS as usize).filter(|&k| k != 8).collect();
    let all_q = ten.iter().all(|&k| stage_of(&by(&seats, idx[k])) == "Qualifying" && to_bool(field(&by(&seats, idx[k]), "depositShielded")));
    let accounts_ok = seats.iter().all(|x| account_is(field(x, "account"), w.splitter, Some(&seat_sub(to_u128(field(x, "index")) as u64))));
    let s8 = by(&seats, first8);
    checks.check(
        "CA8",
        "at the join, ten deposits are in the pool and qualifying, through every pool and ledger fault; the refused deposit note is refunded, its seat free",
        all_q && accounts_ok && stage_of(&s8) == "Refunded" && !to_bool(field(&s8, "depositShielded")) && to_u128(field(&st, "seatsTaken")) == 10,
        ten.iter().map(|&k| format!("{k}:{}", stage_of(&by(&seats, idx[k])))).collect::<Vec<_>>().join(",") + &format!(" 8:{} taken {}", stage_of(&s8), to_u128(field(&st, "seatsTaken"))),
    );
    let mut zero = true;
    let mut joiners_ok = true;
    let mut detail = String::new();
    for k in 0..SEATS as usize {
        let b = w.seat_balance(idx[k]).await;
        if b != 0 {
            zero = false;
            detail.push_str(&format!("seat {k}: {b}; "));
        }
        let jb = w.icp_of(j(k as u8)).await;
        let want = if k == 8 { SEAT_MIN - CHARGE - ICP_FEE } else { 0 };
        if jb != want {
            joiners_ok = false;
            detail.push_str(&format!("joiner {k}: {jb} (want {want}); "));
        }
    }
    checks.check("CA9", "every seat's subaccount is empty once its deposit went in (from the ledger), the lost pull reply included", zero, detail.clone());
    checks.check("CA10", "each joiner paid deposit + 4 fees exactly once; the refused one got its deposit back less the charge and one fee", joiners_ok, detail);
    checks.eq("CA11", "the budget is untouched while seats qualify, and holds the refused note's charge", w.budget_balance().await, need + CHARGE);
    let ss = w.shield_state().await;
    let in_pool: u128 = ten.iter().map(|&k| deposits[k]).sum();
    checks.eq(
        "CA12",
        "the pool's value rose by exactly the ten deposits at the join, and its ICP account by the same (from the ledger)",
        (to_u128(field(&ss, "poolValue")) - OPEN_VALUE, w.balance(w.icp, w.zk_icp, None).await - pool_ledger_0),
        (in_pool, in_pool),
    );
    checks.check(
        "CA13",
        "every proof check was paid at the pool's price, and none went unpaid",
        to_u128(field(&ss, "unpaidRefused")) == 0 && to_u128(field(&ss, "paidChecks")) >= 11 && to_u128(field(&ss, "cyclesTaken")) == to_u128(field(&ss, "paidChecks")) * PROOF_PRICE as u128,
        format!("paid {} cycles {} unpaid {}", to_u128(field(&ss, "paidChecks")), to_u128(field(&ss, "cyclesTaken")), to_u128(field(&ss, "unpaidRefused"))),
    );
    // One seat per principal, checked while a seat is still free (so no other refusal applies).
    w.fund_joiner(j(0), SEAT_MIN).await;
    let r = w.join(j(0), SEAT_MIN, &commitment(0x60, 0), &commitment(0x60, 1), EPH_LEN).await;
    checks.check(
        "CA16",
        "one seat per principal: refused for that reason while a seat is still free",
        refused_for(&r, "this principal already holds a seat") && to_u128(field(&w.campaign_status().await, "seatsTaken")) == 10,
        format!("{r:?}").chars().take(160).collect::<String>(),
    );
    // The refused joiner may join again with a good note, and takes the last seat.
    w.fund_joiner(j(8), SEAT_MIN).await;
    let r = w.join(j(8), SEAT_MIN, &commitment(0x48, 2), &commitment(0x48, 3), EPH_LEN).await;
    let second8 = w.seat_index(j(8)).await;
    checks.check(
        "CA14",
        "a principal refunded before its deposit reached the pool may join again",
        !is_err_variant(&r) && second8 != first8 && stage_of(&w.seat_of(j(8)).await.unwrap()) == "Qualifying",
        format!("{r:?}").chars().take(160).collect::<String>(),
    );
    w.fund_joiner(user(52), SEAT_MIN).await;
    let r = w.join(user(52), SEAT_MIN, &commitment(0x52, 0), &commitment(0x52, 1), EPH_LEN).await;
    checks.check("CA15", "every seat taken: the next join is refused for that reason", refused_for(&r, "every seat is taken"), format!("{r:?}").chars().take(160).collect::<String>());
    idx[8] = second8;

    // Qualifying: the floor is read, the pool keeps it.
    let calls_before = to_u128(field(&w.shield_state().await, "shieldCalls"));
    w.jump(29 * DAY).await;
    w.run(6).await;
    let seats = to_vec(field(&w.campaign_status().await, "seats"));
    let camp = w.campaign().await;
    let h = field(&camp, "history").clone();
    let now_ns = w.now_seconds().await as u128 * 1_000_000_000;
    checks.check(
        "CA17",
        "29 days in: every seat still qualifying, no bonus shielded; the pool account's history gone through to within a day, every transaction since the opening judged, none below the floor",
        (0..SEATS as usize).all(|k| stage_of(&by(&seats, idx[k])) == "Qualifying" && to_opt(field(&by(&seats, idx[k]), "breach")).is_none())
            && to_u128(field(&w.shield_state().await, "shieldCalls")) == calls_before
            && to_u128(field(&h, "below")) == 0
            && to_opt(field(&h, "error")).is_none()
            && to_u128(field(&h, "transactions")) >= SEATS as u128
            && to_u128(field(&h, "through")) + (DAY as u128 + 600) * 1_000_000_000 >= now_ns,
        format!("{h}").chars().take(300).collect::<String>(),
    );
    // A lost funding reply, and an approve too old to ask.
    w.inject_icrc(w.icp, "icrc1_transfer", vec![IcrcFault::LostReply]).await;
    update_typed(&w.pic, w.icp, w.admin, "inject", Encode!(&"icrc2_approve".to_string(), &vec![ApproveFault::TooOld]).unwrap()).await;
    let pool_before = w.balance(w.icp, w.zk_icp, None).await;
    let value_before = to_u128(field(&w.shield_state().await, "poolValue"));
    w.jump(DAY + 3_600).await;
    w.run(30).await;

    let seats = to_vec(field(&w.campaign_status().await, "seats"));
    let done: Vec<usize> = (0..SEATS as usize).filter(|&k| k != 7).collect();
    let done_ok = done.iter().all(|&k| stage_of(&by(&seats, idx[k])) == "Done" && to_bool(field(&by(&seats, idx[k]), "bonusShielded")));
    checks.check("CA18", "after qualifying: ten seats done, the bonus shielded, through the lost funding reply and every pool fault", done_ok, done.iter().map(|&k| format!("{k}:{}", stage_of(&by(&seats, idx[k])))).collect::<Vec<_>>().join(","));
    let s7 = by(&seats, idx[7]);
    checks.check(
        "CA19",
        "a refused bonus note: the deposit stays in the pool, the bonus refunded whole in ICP",
        stage_of(&s7) == "Refunded" && to_bool(field(&s7, "depositShielded")) && !to_bool(field(&s7, "bonusShielded")) && w.icp_of(j(7)).await == BONUS,
        format!("7: {} joiner 7 {}", stage_of(&s7), w.icp_of(j(7)).await),
    );
    let mut zero = true;
    for i in idx.iter().copied().chain(std::iter::once(first8)) {
        if w.seat_balance(i).await != 0 {
            zero = false;
        }
    }
    checks.check("CA20", "every seat's subaccount is empty (from the ledger)", zero, "");
    let ss = w.shield_state().await;
    let notes = to_vec(field(&ss, "notes"));
    let mut want: Vec<(u64, Vec<u8>, u128)> = Vec::new();
    for k in 0..SEATS as usize {
        let (d, b) = if k == 8 { (commitment(0x48, 2), commitment(0x48, 3)) } else { (dep(k as u8), bon(k as u8)) };
        want.push((idx[k], d.to_vec(), deposits[k]));
        if k != 7 {
            want.push((idx[k], b.to_vec(), BONUS));
        }
    }
    let mut got: Vec<(u64, Vec<u8>, u128)> = notes
        .iter()
        .map(|x| {
            let o = field(x, "owner");
            let sub = to_opt(field(o, "subaccount")).map(blob_of).unwrap_or_default();
            let seat = (0..SEATS as usize).map(|k| idx[k]).find(|&i| sub == seat_sub(i).to_vec() && matches!(field(o, "owner"), IDLValue::Principal(p) if *p == w.splitter)).unwrap_or(u64::MAX);
            (seat, blob_of(field(x, "commitment")), to_u128(field(x, "value")))
        })
        .collect();
    want.sort();
    got.sort();
    checks.check("CA21", "the pool holds exactly the joiners' notes, each once, each from its seat's subaccount, at its value", got == want && got.len() == 21, format!("{} notes", got.len()));
    let bonuses = 10 * BONUS;
    checks.eq("CA22", "the bonuses grew the pool's ICP account and its value by exactly ten bonuses (from the ledger)", (w.balance(w.icp, w.zk_icp, None).await - pool_before, to_u128(field(&ss, "poolValue")) - value_before), (bonuses, bonuses));
    checks.check("CA23", "the pending shield was finished with resume_shield", to_u128(field(&ss, "resumeCalls")) >= 1 && !to_bool(field(&ss, "pending")), format!("resumes {}", to_u128(field(&ss, "resumeCalls"))));
    let cb = w.proxied("campaign_books", "()").await;
    let cb = to_opt(&cb).cloned().unwrap();
    checks.check("CA24", "the campaign's books hold", to_bool(field(&cb, "holds")), format!("{cb}"));
    let camp = w.campaign().await;
    checks.check(
        "CA24a",
        "every seat paid, the window still open: nothing has gone back; the budget holds the charge and the return's fee",
        to_opt(field(&camp, "returned")).is_none() && w.budget_balance().await == CHARGE + ICP_FEE,
        format!("budget {}", w.budget_balance().await),
    );

    // Close the window: every seat was paid, so only the charge goes back.
    let gov_before = w.icp_of(gov).await;
    let v = w.call(w.splitter, "validate_close_campaign", "()").await;
    checks.check("CA25", "closing is accepted while the window is open", variant(&v, "Ok").is_some(), format!("{v}"));
    w.gov("dao_close_campaign", "()").await.expect("close");
    w.run(4).await;
    let ret = to_opt(field(&w.campaign().await, "returned")).cloned();
    checks.check(
        "CA26",
        "closed with every seat paid: the refused note's charge goes back to the treasury exactly (from the ledger), the budget empty",
        ret.as_ref().map(|r| to_bool(field(r, "landed")) && to_u128(field(r, "amount")) == CHARGE).unwrap_or(false) && w.icp_of(gov).await - gov_before == CHARGE && w.budget_balance().await == 0,
        format!("{ret:?}"),
    );
    let r = w.join(user(52), SEAT_MIN, &commitment(0x52, 0), &commitment(0x52, 1), EPH_LEN).await;
    checks.check("CA27", "no join after the close, refused for that reason", refused_for(&r, "the campaign window has closed"), format!("{r:?}").chars().take(160).collect::<String>());
    w.check_books(checks, "K-CA").await;
    w.drop_world().await;
}

async fn campaign_floor(checks: &mut Checks) {
    // ── F: the floor, judged on the pool account's ledger history ─────────────────
    eprintln!("\n-- CF: the floor --");
    let w = World::new().await;
    w.bound_and_normal().await;
    w.heartbeat.set(true);
    let gov = w.sns;
    w.mint(w.icp, w.zk_icp, None, 100 * ICP_E8S).await;
    w.call(w.zk_icp, "addValue", &format!("({} : nat)", 100 * ICP_E8S)).await;
    const SEATS: u64 = 3;
    let q = 10 * DAY;
    w.count_from_now().await;
    let params = campaign_text(w.zk_icp, w.icp, SEATS, q, 30 * DAY, FLOOR_BPS, 0, &[]);
    w.mint(w.icp, w.splitter, Some(&budget_sub()), SEATS as u128 * seat_budget() + ICP_FEE).await;
    let held = w.balance(w.icp, w.zk_icp, None).await;
    w.open_campaign(&params).await;
    let base = to_u128(field(&w.campaign().await, "openValue"));
    let outsider = user(90);
    let wr = &w;
    let join = |k: u8| async move {
        let w = wr;
        let who = user(80 + k);
        w.fund_joiner(who, SEAT_MIN).await;
        let r = w.join(who, SEAT_MIN, &commitment(0x80 + k, 0), &commitment(0x80 + k, 1), EPH_LEN).await;
        assert!(!is_err_variant(&r), "join {k}: {r:?}");
        w.run(2).await;
        // The deposit counts in the floor 300 s after it landed.
        w.jump(600).await;
        w.seat_index(who).await
    };
    let breach = |s: &IDLValue| to_opt(field(s, "breach")).cloned();
    let seat = |i: u64| async move { to_vec(field(&wr.campaign_status().await, "seats")).into_iter().find(|x| to_u128(field(x, "index")) as u64 == i).unwrap() };
    let hist = || async move { field(&wr.campaign().await, "history").clone() };
    let blocks = || async move { to_u128(field(&query_or_panic(&wr.pic, wr.icp, "stats", "()").await, "blocks")) };
    let floor1 = base + SEAT_MIN * FLOOR_BPS as u128 / 10_000;

    // A joins: floor = base + 900 ICP. An outside holder takes 50 ICP out: inside the margin.
    let a = join(0).await;
    let b50 = blocks().await;
    w.call(w.zk_icp, "withdraw", &format!("({} : nat, {})", 50 * ICP_E8S, account_text(outsider, None))).await;
    w.jump(DAY).await;
    let h = hist().await;
    let c1 = to_opt(field(&h, "closest")).cloned();
    checks.check(
        "CF1",
        "the base is the pool account's balance at the opening (ledger); the daily catch-up judges the 50 ICP withdrawal at its own block: closest to the floor (base + 900 ICP), not below it",
        base == held
            && breach(&seat(a).await).is_none()
            && to_u128(field(&h, "below")) == 0
            && to_opt(field(&h, "error")).is_none()
            && c1.as_ref().map(|r| {
                to_opt(field(r, "block")).map(to_u128) == Some(b50)
                    && to_u128(field(r, "floor")) == floor1
                    && to_u128(field(r, "value")) == base + SEAT_MIN - 50 * ICP_E8S - ICP_FEE
                    && to_u128(field(r, "seats")) == 1
            }) == Some(true),
        format!("base {base} held {held} {h}").chars().take(400).collect::<String>(),
    );
    // B joins: floor = base + 1,800. 200 ICP leave and are put back in the same second; the
    // catch-up a day later still sees the moment between.
    let b = join(1).await;
    let b200 = blocks().await;
    w.call(w.zk_icp, "withdraw", &format!("({} : nat, {})", 200 * ICP_E8S, account_text(outsider, None))).await;
    w.mint(w.icp, w.zk_icp, None, 400 * ICP_E8S).await;
    w.call(w.zk_icp, "addValue", &format!("({} : nat)", 400 * ICP_E8S)).await;
    w.jump(DAY).await;
    let (sa, sb) = (seat(a).await, seat(b).await);
    let two_floor = base + 2 * SEAT_MIN * FLOOR_BPS as u128 / 10_000;
    let at_dip = |s: &IDLValue| {
        breach(s)
            .map(|x| {
                to_opt(field(&x, "block")).map(to_u128) == Some(b200)
                    && to_u128(field(&x, "floor")) == two_floor
                    && to_u128(field(&x, "value")) == base + 2 * SEAT_MIN - 250 * ICP_E8S - 2 * ICP_FEE
                    && to_u128(field(&x, "seats")) == 2
            })
            .unwrap_or(false)
    };
    checks.check(
        "CF2",
        "a withdrawal below the floor, put back in the same second, marks both counting seats at that withdrawal's block, with its value and floor",
        at_dip(&sa) && at_dip(&sb),
        format!("{:?} / {:?}", breach(&sa), breach(&sb)).chars().take(400).collect::<String>(),
    );
    // C joins after the dip.
    let c = join(2).await;
    w.jump(DAY).await;
    let below_after_dip = to_u128(field(&hist().await, "below"));
    checks.check("CF3", "a seat that joined after the dip carries no breach; the history counts the moment below", breach(&seat(c).await).is_none() && below_after_dip >= 1, format!("below {below_after_dip}"));
    // A's time comes: forfeited; B (later) still qualifying; nothing moves from the budget.
    let budget_mid = w.budget_balance().await;
    let a_end = to_u128(field(&seat(a).await, "qualifiesAt")) / 1_000_000_000;
    let now = w.now_seconds().await as u128;
    w.jump((a_end + 3_600 - now) as u64).await;
    w.run(6).await;
    let (sa, sb) = (seat(a).await, seat(b).await);
    checks.check(
        "CF4",
        "A forfeits at its time (its deposit stays in the pool as its note); B, which joined a day later, still qualifies; the budget unchanged",
        stage_of(&sa) == "Forfeited" && to_bool(field(&sa, "depositShielded")) && !to_bool(field(&sa, "bonusShielded")) && stage_of(&sb) == "Qualifying" && w.budget_balance().await == budget_mid,
        format!("A {} B {}", stage_of(&sa), stage_of(&sb)),
    );
    w.jump(DAY).await;
    w.run(6).await;
    // Only C counts now: floor = base + 900. A withdrawal far below the three-seat floor but
    // 100 ICP above C's.
    let raw = w.balance(w.icp, w.zk_icp, None).await;
    let take = raw - floor1 - 100 * ICP_E8S;
    w.call(w.zk_icp, "withdraw", &format!("({take} : nat, {})", account_text(outsider, None))).await;
    let c_end = to_u128(field(&seat(c).await, "qualifiesAt")) / 1_000_000_000;
    let now = w.now_seconds().await as u128;
    w.jump((c_end + 3_600 - now) as u64).await;
    w.run(20).await;
    let (sb, sc) = (seat(b).await, seat(c).await);
    let h = hist().await;
    checks.check(
        "CF5",
        "finished seats leave the floor: B forfeited, and a withdrawal far below the three-seat floor leaves C untouched (no new moment below)",
        stage_of(&sb) == "Forfeited" && breach(&sc).is_none() && to_u128(field(&h, "below")) == below_after_dip && raw - take - ICP_FEE < base + 3 * SEAT_MIN * FLOOR_BPS as u128 / 10_000,
        format!("B {} C {:?} below {}", stage_of(&sb), breach(&sc), to_u128(field(&h, "below"))),
    );
    checks.check("CF6", "C, which kept the floor, is paid: both notes in the pool", stage_of(&sc) == "Done" && to_bool(field(&sc, "bonusShielded")), stage_of(&sc).to_string());
    // The window closes: the two forfeited bonuses go back.
    let gov_before = w.icp_of(gov).await;
    w.jump(30 * DAY).await;
    w.run(6).await;
    checks.check(
        "CF7",
        "the window closed: the two forfeited seats' budget went back to the treasury exactly (from the ledger), the budget empty",
        w.icp_of(gov).await - gov_before == 2 * seat_budget() && w.budget_balance().await == 0,
        format!("treasury +{} budget {}", w.icp_of(gov).await - gov_before, w.budget_balance().await),
    );
    w.check_books(checks, "K-CF").await;
    w.drop_world().await;
}

async fn campaign_history(checks: &mut Checks) {
    // ── H: the pool account's history, as the index serves it ─────────────────────
    eprintln!("\n-- CH: the history behind the floor --");
    let w = World::new().await;
    w.bound_and_normal().await;
    w.heartbeat.set(true);
    let gov = w.sns;
    // The pool holds 100 ICP of holders' value and 500 ICP of unswept fees before the opening.
    w.mint(w.icp, w.zk_icp, None, 600 * ICP_E8S).await;
    w.call(w.zk_icp, "addValue", &format!("({} : nat)", 100 * ICP_E8S)).await;
    w.call(w.zk_icp, "addRevenue", &format!("({} : nat)", 500 * ICP_E8S)).await;
    w.call(w.zk_icp, "refreshFee", "()").await;
    const SEATS: u64 = 2;
    let q = 2 * DAY;
    w.count_from_now().await;
    let params = campaign_text(w.zk_icp, w.icp, SEATS, q, 10 * DAY, FLOOR_BPS, 0, &[]);
    w.mint(w.icp, w.splitter, Some(&budget_sub()), SEATS as u128 * seat_budget() + ICP_FEE).await;
    let v1 = w.call(w.splitter, "validate_open_campaign", &campaign_text(w.zk_icp, w.btc, SEATS, q, 10 * DAY, FLOOR_BPS, 0, &[])).await;
    let v2 = w.call(w.splitter, "validate_open_campaign", &campaign_text_sub(w.zk_icp, w.icp, Some(&[7u8; 32]), SEATS, q, 10 * DAY, FLOOR_BPS, 0, &[])).await;
    let e = |v: &IDLValue| variant(v, "Err").map(to_text).unwrap_or_default();
    checks.check(
        "CH1",
        "refused: an index that serves another ledger, and an account that is not the pool's (it holds less than the pool's custody at rest)",
        e(&v1).contains("not the splitter's ICP ledger") && e(&v2).contains("not the pool's account"),
        format!("{} / {}", e(&v1), e(&v2)),
    );
    w.open_campaign(&params).await;
    let base = to_u128(field(&w.campaign().await, "openValue"));
    checks.eq("CH2", "the base counts the unswept fees the pool account holds at the opening (from the ledger)", base, 600 * ICP_E8S);
    let open_last = to_u128(to_opt(field(&field(&w.campaign().await, "history").clone(), "lastBlock")).expect("a last block at the opening"));
    let wr = &w;
    let hist = || async move { field(&wr.campaign().await, "history").clone() };
    let set_index = |frozen: Option<u128>, cap: u128, skew: i128, hidden: Option<u128>| async move {
        let f = match frozen { Some(n) => format!("opt ({n} : nat)"), None => "null".into() };
        let hd = match hidden { Some(n) => format!("opt ({n} : nat)"), None => "null".into() };
        wr.call(wr.icp, "setIndex", &format!("(record {{ frozen = {f}; pageCap = {cap} : nat; skew = {skew} : int; hidden = {hd} }})")).await;
    };
    let blocks = || async move { to_u128(field(&query_or_panic(&wr.pic, wr.icp, "stats", "()").await, "blocks")) };
    // A joins; then the pool sweeps 400 ICP of its fees to its treasury. The account falls to
    // 1,200 ICP, under the floor of 1,500, but a sweep is not a holder's withdrawal.
    let ja = user(70);
    w.fund_joiner(ja, SEAT_MIN).await;
    let r = w.join(ja, SEAT_MIN, &commitment(0x70, 0), &commitment(0x70, 1), EPH_LEN).await;
    assert!(!is_err_variant(&r), "join A: {r:?}");
    w.jump(600).await;
    let sweep_block = blocks().await;
    let now_ns = w.now_seconds().await * 1_000_000_000;
    let sw = w.call(w.zk_icp, "protocol_fee_sweep", &format!("({} : nat64, {now_ns} : nat64)", 400 * ICP_E8S)).await;
    let a = w.seat_index(ja).await;
    let raw_after_sweep = w.balance(w.icp, w.zk_icp, None).await;
    // The index stops here: A's 2 days pass with the history behind them.
    set_index(Some(blocks().await), 2_000, 0, None).await;
    let a_end = to_u128(field(&w.seat_of(ja).await.unwrap(), "qualifiesAt")) / 1_000_000_000;
    let now = w.now_seconds().await as u128;
    w.jump((a_end + 3_600 - now) as u64).await;
    w.run(8).await;
    let h = hist().await;
    let sa = w.seat_of(ja).await.unwrap();
    checks.check(
        "CH3",
        "the index stops: A's time is up but the history does not reach its end, so A waits, neither paid nor forfeited; the budget untouched",
        variant(&sw, "ok").is_some()
            && raw_after_sweep < base + SEAT_MIN * FLOOR_BPS as u128 / 10_000
            && stage_of(&sa) == "Qualifying"
            && to_u128(field(&h, "through")) < to_u128(field(&sa, "qualifiesAt"))
            && w.budget_balance().await == SEATS as u128 * seat_budget() + ICP_FEE,
        format!("sweep {sw} raw {raw_after_sweep} A {} {h}", stage_of(&sa)).chars().take(400).collect::<String>(),
    );
    // The index moves on but reports one e8s too many: the transactions do not add up to its
    // balance, so nothing is judged.
    set_index(None, 2_000, 1, None).await;
    w.run(8).await;
    let h = hist().await;
    let err = to_opt(field(&h, "error")).map(to_text).unwrap_or_default();
    checks.check(
        "CH4",
        "an index balance one e8s off: the catch-up stops on the mismatch, A still waits",
        err.contains("add up") && stage_of(&w.seat_of(ja).await.unwrap()) == "Qualifying",
        err.clone(),
    );
    // The index leaves the sweep's block out of the history (the balance still has it).
    set_index(None, 2_000, 0, Some(sweep_block)).await;
    w.run(8).await;
    let err = to_opt(field(&hist().await, "error")).map(to_text).unwrap_or_default();
    checks.check("CH5", "a block missing from the history: the catch-up stops on the mismatch, A still waits", err.contains("add up") && stage_of(&w.seat_of(ja).await.unwrap()) == "Qualifying", err.clone());
    // The index answers with an error.
    set_index(None, 2_000, 0, None).await;
    w.call(w.icp, "inject", "(\"get_account_transactions\", vec { variant { genericError } })").await;
    w.run(8).await;
    let err = to_opt(field(&hist().await, "error")).map(to_text).unwrap_or_default();
    checks.check("CH6", "the index answers an error: recorded, nothing judged", err.contains("TEST: injected") && stage_of(&w.seat_of(ja).await.unwrap()) == "Qualifying", err.clone());
    // All well again, with pages of two transactions: the history is gone through over several
    // pages and ticks. A kept the floor (the sweep counts 0) and is paid.
    w.call(w.icp, "inject", "(\"get_account_transactions\", vec {})").await;
    set_index(None, 2, 0, None).await;
    w.run(30).await;
    let h = hist().await;
    let sa = w.seat_of(ja).await.unwrap();
    // The pool account's transactions the history went through, counted from the index itself.
    set_index(None, 2_000, 0, None).await;
    let last = to_u128(to_opt(field(&h, "lastBlock")).expect("a last block"));
    let txs = query_or_panic(&w.pic, w.icp, "get_account_transactions", &format!("(record {{ account = {}; start = null; max_results = 2_000 : nat }})", account_text(w.zk_icp, None))).await;
    let counted = to_vec(field(variant(&txs, "Ok").expect("index Ok"), "transactions")).iter().filter(|x| {
        let id = to_u128(field(x, "id"));
        id > open_last && id <= last
    }).count() as u128;
    checks.check(
        "CH7",
        "recovered, two transactions a page: A judged and paid, no breach; the value the floor is held to is the account's balance with the 400 ICP sweep and its fee added back",
        stage_of(&sa) == "Done"
            && to_opt(field(&sa, "breach")).is_none()
            && to_opt(field(&h, "error")).is_none()
            && to_u128(field(&h, "value")) == to_u128(field(&h, "raw")) + 400 * ICP_E8S + ICP_FEE
            && to_u128(field(&h, "transactions")) == counted
            && counted >= 3,
        format!("A {} transactions {} (index {counted}) value {} raw {}", stage_of(&sa), to_u128(field(&h, "transactions")), to_u128(field(&h, "value")), to_u128(field(&h, "raw"))),
    );
    set_index(None, 2_000, 0, None).await;
    // B joins; 1,500 ICP leave and come straight back. Seen at its block.
    let jb = user(71);
    w.fund_joiner(jb, SEAT_MIN).await;
    let r = w.join(jb, SEAT_MIN, &commitment(0x71, 0), &commitment(0x71, 1), EPH_LEN).await;
    assert!(!is_err_variant(&r), "join B: {r:?}");
    w.jump(600).await;
    let dip = blocks().await;
    w.call(w.zk_icp, "withdraw", &format!("({} : nat, {})", 1_500 * ICP_E8S, account_text(user(91), None))).await;
    w.mint(w.icp, w.zk_icp, None, 1_500 * ICP_E8S).await;
    w.call(w.zk_icp, "addValue", &format!("({} : nat)", 1_500 * ICP_E8S)).await;
    let b_end = to_u128(field(&w.seat_of(jb).await.unwrap(), "qualifiesAt")) / 1_000_000_000;
    let now = w.now_seconds().await as u128;
    w.jump((b_end + 3_600 - now) as u64).await;
    w.run(8).await;
    let sb = w.seat_of(jb).await.unwrap();
    let bb = to_opt(field(&sb, "breach")).cloned();
    checks.check(
        "CH8",
        "a withdrawal under the floor put back at once: B forfeits, its breach at that withdrawal's ledger block",
        stage_of(&sb) == "Forfeited" && bb.as_ref().map(|x| to_opt(field(x, "block")).map(to_u128) == Some(dip) && to_u128(field(x, "value")) < to_u128(field(x, "floor"))).unwrap_or(false),
        format!("B {} {bb:?}", stage_of(&sb)).chars().take(300).collect::<String>(),
    );
    let _ = (a, gov);
    w.check_books(checks, "K-CH").await;
    w.drop_world().await;
}

/// The newest transaction id of an account, from the mock index.
async fn newest_tx_of(w: &World, owner: Principal) -> u128 {
    let r = query_or_panic(&w.pic, w.icp, "get_account_transactions", &format!("(record {{ account = {}; start = null; max_results = 1 : nat }})", account_text(owner, None))).await;
    to_u128(field(&to_vec(field(variant(&r, "Ok").expect("index Ok"), "transactions"))[0], "id"))
}
/// An outside holder shields `value` into the mock pool from its own account, as the app does:
/// an approve of the pool, then the pool's `shield`, which pulls it (spender: the pool).
async fn outside_shield(w: &World, who: Principal, value: u128, tag: u8) -> u128 {
    w.mint(w.icp, who, None, value + 2 * ICP_FEE).await;
    let a = format!(
        "(record {{ from_subaccount = null; spender = {}; amount = {} : nat; expected_allowance = null; expires_at = null; fee = null; memo = null; created_at_time = null }})",
        account_text(w.zk_icp, None),
        value + ICP_FEE
    );
    let r = update_or_panic(&w.pic, w.icp, who, "icrc2_approve", &a).await;
    assert!(variant(&r, "Ok").is_some(), "approve for {who}: {r}");
    let now = w.pic.get_time().await.as_nanos_since_unix_epoch();
    let c = commitment(tag, 9);
    let args = format!(
        "(record {{ client_nonce = {}; commitment = {}; created_at_time = {now} : nat64; ephemeral_key = {}; from_subaccount = null; note_ciphertext = {}; proof_hex = \"ab\"; value = {value} : nat64; work = null }})",
        blob_text(&[tag; 32]),
        blob_text(&c),
        blob_text(&vec![7u8; EPH_LEN]),
        blob_text(&vec![9u8; CT_LEN])
    );
    let r = update_or_panic(&w.pic, w.zk_icp, who, "shield", &args).await;
    assert_eq!(to_text(field(&r, "outcome")), "ACCEPT", "outside shield for {who}: {r}");
    newest_tx_of(w, w.zk_icp).await
}
fn seat_claim_text(block: u128, bon: &[u8; 32], eph: usize) -> String {
    format!("(record {{ block = {block} : nat64; from_subaccount = null; bonus_note = {} }})", note_text(bon, eph, CT_LEN))
}
async fn seat_by_block(w: &World, block: u128) -> Option<IDLValue> {
    to_vec(field(&w.campaign_status().await, "seats")).into_iter().find(|x| to_opt(field(x, "earlier")).map(|e| to_u128(field(e, "block")) == block).unwrap_or(false))
}

async fn campaign_earlier(checks: &mut Checks) {
    // ── E: shields made before the opening, from the moment the campaign counts from ──
    eprintln!("\n-- CE: shields made before the opening --");
    let w = World::new().await;
    w.bound_and_normal().await;
    w.heartbeat.set(true);
    let gov = w.sns;
    w.call(w.zk_icp, "refreshFee", "()").await;
    w.call(w.zk_icp, "setShape", &format!("(opt record {{ ephemeral_key_len = {EPH_LEN} : nat; note_ciphertext_len = {CT_LEN} : nat }})")).await;
    w.mint(w.icp, w.zk_icp, None, 100 * ICP_E8S).await;
    w.call(w.zk_icp, "addValue", &format!("({} : nat)", 100 * ICP_E8S)).await;
    // Before the moment the campaign counts from: a shield of the minimum, which takes no seat.
    let pre = user(70);
    let b_pre = outside_shield(&w, pre, SEAT_MIN, 0x60).await;
    w.run(2).await;
    w.count_from_now().await;
    let cf = COUNTS_FROM.with(|c| c.get());
    let base_at_cf = w.balance(w.icp, w.zk_icp, None).await;
    w.run(2).await;
    // From then on, before the opening:
    let (e1, e2, e3, e4, e5) = (user(71), user(72), user(73), user(74), user(75));
    let b1 = outside_shield(&w, e1, SEAT_MIN, 0x61).await; // takes a seat
    w.run(1).await;
    // A withdrawal of 150 ICP: the floor with e1 counting is base + 900; the value falls under it.
    w.call(w.zk_icp, "withdraw", &format!("({} : nat, {})", 150 * ICP_E8S, account_text(user(76), None))).await;
    let b_dip = newest_tx_of(&w, w.zk_icp).await;
    w.run(1).await;
    let b2 = outside_shield(&w, e2, SEAT_MIN - 1, 0x62).await; // one e8s short: no seat
    w.mint(w.icp, e3, None, SEAT_MIN + ICP_FEE).await;
    let plain = update_or_panic(&w.pic, w.icp, e3, "icrc1_transfer", &format!("(record {{ to = {}; amount = {SEAT_MIN} : nat; fee = null; memo = null; from_subaccount = null; created_at_time = null }})", account_text(w.zk_icp, None))).await;
    assert!(variant(&plain, "Ok").is_some(), "plain transfer: {plain}");
    let b3 = newest_tx_of(&w, w.zk_icp).await; // a plain transfer in: no note, no seat
    let b4 = outside_shield(&w, e4, 2 * SEAT_MIN, 0x64).await; // takes a seat, at its own amount
    let b1b = outside_shield(&w, e1, SEAT_MIN, 0x65).await; // e1 again: one seat per paying account
    let b5 = outside_shield(&w, e5, SEAT_MIN, 0x66).await; // takes a seat; never claimed
    w.run(2).await;
    const SEATS: u64 = 5;
    let q = 10 * DAY;
    let params = campaign_text(w.zk_icp, w.icp, SEATS, q, 30 * DAY, FLOOR_BPS, 0, &[]);
    w.mint(w.icp, w.splitter, Some(&budget_sub()), SEATS as u128 * seat_budget() + ICP_FEE).await;
    let v = w.call(w.splitter, "validate_open_campaign", &params).await;
    let vt = variant(&v, "Ok").map(to_text).unwrap_or_default();
    let names = |b: u128| vt.contains(&format!("block {b} ("));
    checks.check(
        "CE1",
        "the validator names the shields since the moment counted from that take a seat (the first of each payer of at least the minimum), and no other",
        names(b1) && names(b4) && names(b5) && !names(b_pre) && !names(b2) && !names(b3) && !names(b1b),
        vt.chars().take(500).collect::<String>(),
    );
    // Opened, a join before the history reaches the opening is refused: the earlier shields
    // take their seats first.
    w.gov("dao_open_campaign", &params).await.expect("open");
    let early = user(77);
    w.fund_joiner(early, SEAT_MIN).await;
    let r = w.join(early, SEAT_MIN, &commitment(0x67, 0), &commitment(0x67, 1), EPH_LEN).await;
    checks.check("CE2", "a join before the history has reached the opening is refused, nothing moved", is_err_variant(&r) && w.seat_of(early).await.is_none(), format!("{r:?}"));
    for _ in 0..30 {
        w.pic.advance_time(Duration::from_secs(1)).await;
        w.mint(w.icp, user(250), None, 1).await;
        w.run(1).await;
        let c = w.campaign().await;
        if to_u128(field(field(&c, "history"), "through")) >= to_u128(field(&c, "openedAt")) {
            break;
        }
    }
    let camp = w.campaign().await;
    checks.eq("CE3", "the floor's base is the pool account's balance at the moment counted from (ledger), not at the opening", to_u128(field(&camp, "openValue")), base_at_cf);
    let s1 = seat_by_block(&w, b1).await;
    let s4 = seat_by_block(&w, b4).await;
    let s5 = seat_by_block(&w, b5).await;
    let seats_now = to_vec(field(&w.campaign_status().await, "seats"));
    checks.check(
        "CE4",
        "three seats taken by themselves at the opening: e1's (the minimum), e4's (2,000 ICP), e5's; none for the shield before, the short one, the plain transfer or e1's second; each unclaimed, counting from its own block",
        s1.as_ref().map(|x| stage_of(x) == "Unclaimed" && to_u128(field(x, "deposit")) == SEAT_MIN).unwrap_or(false)
            && s4.as_ref().map(|x| stage_of(x) == "Unclaimed" && to_u128(field(x, "deposit")) == 2 * SEAT_MIN).unwrap_or(false)
            && s5.as_ref().map(|x| stage_of(x) == "Unclaimed").unwrap_or(false)
            && seats_now.len() == 3
            && seat_by_block(&w, b_pre).await.is_none()
            && seat_by_block(&w, b2).await.is_none()
            && seat_by_block(&w, b3).await.is_none()
            && seat_by_block(&w, b1b).await.is_none()
            && to_u128(field(&camp, "openedAt")) > cf,
        format!("{} seats: {:?}", seats_now.len(), seats_now.iter().map(|x| format!("{} {}", stage_of(x), field(x, "earlier"))).collect::<Vec<_>>()),
    );
    let breach_block = |x: &Option<IDLValue>| x.as_ref().and_then(|x| to_opt(field(x, "breach")).map(|b| to_opt(field(b, "block")).map(to_u128)));
    checks.check(
        "CE5",
        "the withdrawal after e1's deposit and before the opening is judged: e1's seat breached at that block; e4's and e5's, after it, not",
        breach_block(&s1) == Some(Some(b_dip)) && breach_block(&s4).is_none() && breach_block(&s5).is_none(),
        format!("e1 {:?} e4 {:?} e5 {:?}", breach_block(&s1), breach_block(&s4), breach_block(&s5)),
    );
    // Claims.
    let bon4 = commitment(0x64, 1);
    let r_other = try_update(&w.pic, w.splitter, e2, "campaign_claim_deposit", &seat_claim_text(b4, &bon4, EPH_LEN)).await;
    let r_none = try_update(&w.pic, w.splitter, e4, "campaign_claim_deposit", &seat_claim_text(b3, &bon4, EPH_LEN)).await;
    let r_shape = try_update(&w.pic, w.splitter, e4, "campaign_claim_deposit", &seat_claim_text(b4, &bon4, EPH_LEN - 1)).await;
    let r_anon = try_update(&w.pic, w.splitter, Principal::anonymous(), "campaign_claim_deposit", &seat_claim_text(b4, &bon4, EPH_LEN)).await;
    checks.check(
        "CE6",
        "claims refused: by an account that did not pay the shield, for a block that took no seat, with a note of another shape; the anonymous principal is refused at ingress; the seat still unclaimed",
        refused_for(&r_other, "that shield was not paid from the caller's account")
            && refused_for(&r_none, "no seat was taken by a shield at that ledger block")
            && refused_for(&r_shape, "a note's ephemeral key does not have the pool's length")
            && r_anon.is_err()
            && seat_by_block(&w, b4).await.map(|x| stage_of(&x) == "Unclaimed").unwrap_or(false),
        format!("{r_other:?} / {r_none:?} / {r_shape:?} / {r_anon:?}"),
    );
    let r4 = try_update(&w.pic, w.splitter, e4, "campaign_claim_deposit", &seat_claim_text(b4, &bon4, EPH_LEN)).await;
    let r4b = try_update(&w.pic, w.splitter, e4, "campaign_claim_deposit", &seat_claim_text(b4, &bon4, EPH_LEN)).await;
    let r1 = try_update(&w.pic, w.splitter, e1, "campaign_claim_deposit", &seat_claim_text(b1, &commitment(0x61, 1), EPH_LEN)).await;
    w.fund_joiner(e4, SEAT_MIN).await;
    let rj4 = w.join(e4, SEAT_MIN, &commitment(0x68, 0), &commitment(0x68, 1), EPH_LEN).await;
    let s4c = seat_by_block(&w, b4).await.unwrap();
    checks.check(
        "CE7",
        "e4 claims its seat: owned by e4 from then, qualifying to its block's time + the qualifying time; a second claim is refused; e4 cannot also join; e1 claims its (breached) seat",
        matches!(&r4, Ok(x) if variant(x, "ok").is_some())
            && account_is(field(&s4c, "owner"), e4, None)
            && stage_of(&s4c) == "Qualifying"
            && refused_for(&r4b, "that seat has been claimed already")
            && refused_for(&rj4, "this principal already holds a seat")
            && matches!(&r1, Ok(x) if variant(x, "ok").is_some()),
        format!("{r4:?} / {r4b:?} / {rj4:?} / {r1:?} / {s4c}"),
    );
    // A joiner after the opening takes the fourth seat. Its deposit, shielded by the splitter
    // after the opening and gone through by the history, takes no seat of its own.
    let j = user(78);
    w.fund_joiner(j, SEAT_MIN).await;
    let rj = w.join(j, SEAT_MIN, &commitment(0x69, 0), &commitment(0x69, 1), EPH_LEN).await;
    for _ in 0..40 {
        w.run(1).await;
        let sj = w.seat_of(j).await;
        let through = to_u128(field(field(&w.campaign().await, "history"), "through"));
        if sj.as_ref().map(|x| stage_of(x) == "Qualifying").unwrap_or(false) && through > to_u128(field(sj.as_ref().unwrap(), "joinedAt")) {
            w.run(6).await;
            break;
        }
    }
    let after_join = to_vec(field(&w.campaign_status().await, "seats"));
    checks.check(
        "CE11",
        "a join's own deposit, in the pool after the opening and gone through by the history, takes no seat of its own: four seats",
        after_join.len() == 4 && after_join.iter().filter(|x| to_opt(field(x, "earlier")).is_some()).count() == 3,
        format!("{} seats: {:?}", after_join.len(), after_join.iter().map(|x| format!("{} {}", stage_of(x), field(x, "earlier"))).collect::<Vec<_>>()),
    );
    // e5's seat was never claimed. The runs above went through its stage many times while
    // its qualifying time was still running: it must still be waiting, not forfeited early.
    let s5_mid = seat_by_block(&w, b5).await;
    checks.check(
        "CE12",
        "e5's seat, never claimed, still waits for its claim while its qualifying time runs: unclaimed, not forfeited early",
        s5_mid.as_ref().map(|x| stage_of(x) == "Unclaimed").unwrap_or(false),
        format!("{:?}", s5_mid.as_ref().map(|x| format!("{}", field(x, "stage")))),
    );
    // The fifth seat goes to the next joiner; the one after is refused.
    w.fund_joiner(early, SEAT_MIN).await;
    let rj2 = w.join(early, SEAT_MIN, &commitment(0x6a, 0), &commitment(0x6a, 1), EPH_LEN).await;
    let late = user(79);
    w.fund_joiner(late, SEAT_MIN).await;
    let rlate = w.join(late, SEAT_MIN, &commitment(0x6b, 0), &commitment(0x6b, 1), EPH_LEN).await;
    checks.check(
        "CE8",
        "the earlier shields hold three of the five seats: two joiners take the rest, the next is refused",
        matches!(&rj, Ok(x) if variant(x, "ok").is_some()) && matches!(&rj2, Ok(x) if variant(x, "ok").is_some()) && refused_for(&rlate, "every seat is taken"),
        format!("{rj:?} / {rj2:?} / {rlate:?}"),
    );
    // The qualifying times end: e1 (claimed, breached) forfeits; e4 (claimed) is paid; e5
    // (never claimed) forfeits; the joiner is paid.
    let budget_before = w.budget_balance().await;
    let gov_before = w.icp_of(gov).await;
    w.jump(q + 3_600).await;
    w.run(40).await;
    let st = |b: u128| {
        let wr = &w;
        async move { seat_by_block(wr, b).await.map(|x| (stage_of(&x).to_string(), format!("{}", field(&x, "stage")))).unwrap_or_default() }
    };
    let (st1, why1) = st(b1).await;
    let (st4, _) = st(b4).await;
    let (st5, why5) = st(b5).await;
    let sj = w.seat_of(j).await.map(|x| stage_of(&x).to_string()).unwrap_or_default();
    let sj2 = w.seat_of(early).await.map(|x| stage_of(&x).to_string()).unwrap_or_default();
    let notes = to_vec(field(&w.shield_state().await, "notes")).iter().map(|x| (blob_of(field(x, "commitment")), to_u128(field(x, "value")))).collect::<Vec<_>>();
    checks.check(
        "CE9",
        "at the end of each seat's qualifying time: e1 forfeited for its breach, e4 paid (its bonus note in the pool), e5 forfeited as never claimed, both joiners paid",
        st1 == "Forfeited" && why1.contains("below the campaign floor") && st4 == "Done" && notes.contains(&(bon4.to_vec(), BONUS))
            && st5 == "Forfeited" && why5.contains("no one claimed") && sj == "Done" && sj2 == "Done",
        format!("e1 {st1} {why1} | e4 {st4} | e5 {st5} {why5} | j {sj} | j2 {sj2}"),
    );
    w.jump(21 * DAY).await;
    w.run(20).await;
    let back = w.icp_of(gov).await - gov_before;
    checks.check(
        "CE10",
        "after the window: exactly the two forfeited seats' budget goes back to the treasury (ledger); the budget is empty",
        back == 2 * seat_budget() && w.budget_balance().await == 0 && budget_before == SEATS as u128 * seat_budget() + ICP_FEE,
        format!("back {back}, budget before {budget_before}, left {}", w.budget_balance().await),
    );
    w.check_books(checks, "K-CE").await;
}

async fn campaign_window_and_return(checks: &mut Checks) {
    // ── R: the window expires; the unused budget goes back; late pulls decided ────
    eprintln!("\n-- CW: the window, the return, late pulls, the price cap --");
    let w = World::new().await;
    w.bound_and_normal().await;
    w.heartbeat.set(true);
    // The pool account holds something at the opening (unswept fees, here), as a live pool does.
    w.mint(w.icp, w.zk_icp, None, 10 * ICP_E8S).await;
    let gov = w.sns;
    const SEATS: u64 = 4;
    w.count_from_now().await;
    let params = campaign_text(w.zk_icp, w.icp, SEATS, 3_600, 7_200, FLOOR_BPS, CHARGE, &[]);
    let need = SEATS as u128 * seat_budget() + ICP_FEE;
    w.mint(w.icp, w.splitter, Some(&budget_sub()), need).await;
    w.open_campaign(&params).await;
    // A pool asking more than the splitter's cap for a proof check is not called.
    let r2 = user(63);
    w.call(w.zk_icp, "setPrice", "(opt (200_000_000_000 : nat64))").await;
    w.fund_joiner(r2, SEAT_MIN).await;
    let a = w.join(r2, SEAT_MIN, &commitment(0x73, 0), &commitment(0x73, 1), EPH_LEN).await;
    w.run(6).await;
    let ss = w.shield_state().await;
    let s2 = w.seat_of(r2).await.unwrap();
    let last = to_opt(field(&s2, "lastShieldOutcome")).map(to_text).unwrap_or_default();
    checks.check(
        "CW1",
        "a pool whose proof price is above the splitter's cap: the shield is not sent, the seat waits with the reason",
        !is_err_variant(&a) && stage_of(&s2) == "ShieldDeposit" && to_u128(field(&ss, "shieldCalls")) == 0 && last.contains("above the splitter's cap"),
        format!("{} / {last}", stage_of(&s2)),
    );
    w.call(w.zk_icp, "setPrice", &format!("(opt ({PROOF_PRICE} : nat64))")).await;
    w.run(6).await;
    let ss = w.shield_state().await;
    checks.check(
        "CW2",
        "the price back under the cap: the deposit goes in, paid once at the pool's price",
        stage_of(&w.seat_of(r2).await.unwrap()) == "Qualifying" && to_u128(field(&ss, "cyclesTaken")) == PROOF_PRICE as u128 && to_u128(field(&ss, "paidChecks")) == 1,
        format!("cycles {}", to_u128(field(&ss, "cyclesTaken"))),
    );
    // From here the pool has no price (the release before the hardening): nothing is charged.
    w.call(w.zk_icp, "setPrice", "(null)").await;
    w.call(w.icp, "setWindowNs", "(60_000_000_000 : nat)").await;
    let (r0, r1) = (user(60), user(61));
    // r0: the pull lands, its reply is lost, and the ledger cannot answer until the window has
    // passed: the seat's balance says it landed.
    w.fund_joiner(r0, SEAT_MIN).await;
    let mut q = vec![IcrcFault::LostReply];
    q.extend(std::iter::repeat_n(IcrcFault::TempUnavailable, 6));
    w.inject_icrc(w.icp, "icrc2_transfer_from", q).await;
    let a = w.join(r0, SEAT_MIN, &commitment(0x70, 0), &commitment(0x70, 1), EPH_LEN).await;
    w.run(10).await;
    // A missing seat is a failure of this check, not a stop of the suite.
    let s_r0 = w.seat_of(r0).await;
    let mut i0_ok = false;
    if let Some(x) = &s_r0 {
        let k = to_u128(field(x, "index")) as u64;
        i0_ok = w.seat_balance(k).await == 0 && stage_of(x) == "Qualifying";
    }
    checks.check(
        "CW3",
        "a pull that landed, decided after the deduplication window from the seat's balance: charged once, the deposit in the pool (a pool with no price)",
        !is_err_variant(&a) && w.icp_of(r0).await == 0 && i0_ok,
        format!("{a:?} seat {}", s_r0.as_ref().map(|x| stage_of(x).to_string()).unwrap_or_else(|| "none".into())).chars().take(200).collect::<String>(),
    );
    // r1: the pull never lands; after the window it is sent again, fresh, and lands once.
    w.fund_joiner(r1, SEAT_MIN).await;
    let mut q = vec![IcrcFault::Reject];
    q.extend(std::iter::repeat_n(IcrcFault::TempUnavailable, 6));
    w.inject_icrc(w.icp, "icrc2_transfer_from", q).await;
    let a = w.join(r1, SEAT_MIN, &commitment(0x71, 0), &commitment(0x71, 1), EPH_LEN).await;
    w.run(12).await;
    // A missing seat is a failure of this check, not a stop of the suite.
    let s_r1 = w.seat_of(r1).await;
    let mut i1_ok = false;
    if let Some(x) = &s_r1 {
        let k = to_u128(field(x, "index")) as u64;
        i1_ok = w.seat_balance(k).await == 0 && stage_of(x) == "Qualifying";
    }
    checks.check(
        "CW4",
        "a pull that never landed, sent again after the window: charged once, the deposit in the pool",
        !is_err_variant(&a) && w.icp_of(r1).await == 0 && i1_ok,
        format!("{a:?} seat {}", s_r1.as_ref().map(|x| stage_of(x).to_string()).unwrap_or_else(|| "none".into())).chars().take(200).collect::<String>(),
    );
    w.call(w.icp, "setWindowNs", "(86_400_000_000_000 : nat)").await;
    let gov_before = w.icp_of(gov).await;
    w.jump(7_200).await;
    w.run(20).await;
    let seats = to_vec(field(&w.campaign_status().await, "seats"));
    checks.check("CW5", "the three seats done after qualifying", seats.len() == 3 && seats.iter().all(|x| stage_of(x) == "Done"), seats.iter().map(|x| stage_of(x)).collect::<Vec<_>>().join(","));
    let ret = to_opt(field(&w.campaign().await, "returned")).cloned();
    checks.check(
        "CW6",
        "the window expired by itself: the unused seat's budget went back to the treasury exactly (from the ledger), the budget empty",
        w.icp_of(gov).await - gov_before == seat_budget() && w.budget_balance().await == 0 && ret.as_ref().map(|r| to_bool(field(r, "landed")) && to_u128(field(r, "amount")) == seat_budget()).unwrap_or(false),
        format!("treasury +{} budget {} {ret:?}", w.icp_of(gov).await - gov_before, w.budget_balance().await),
    );
    w.fund_joiner(user(62), SEAT_MIN).await;
    let r = w.join(user(62), SEAT_MIN, &commitment(0x72, 0), &commitment(0x72, 1), EPH_LEN).await;
    checks.check("CW7", "no join after the window, refused for that reason", refused_for(&r, "the campaign window has closed"), format!("{r:?}").chars().take(160).collect::<String>());
    let ss = w.shield_state().await;
    checks.eq("CW8", "the pool holds six notes worth the three deposits and the three bonuses", (to_vec(field(&ss, "notes")).len() as u128, to_u128(field(&ss, "poolValue"))), (6, 3 * (SEAT_MIN + BONUS)));
    w.check_books(checks, "K-CW").await;
    w.drop_world().await;
}

async fn upgrade_from_first_module(checks: &mut Checks) {
    // ── V: the upgrade from the first installed module, through the migration ──────
    eprintln!("\n-- UF: upgrade from the first module --");
    let Ok(base_path) = std::env::var("MPV_BASE_WASM") else {
        checks.check("UF0", "MPV_BASE_WASM is set (the first installed module, daccbe9b…)", false, "unset");
        return;
    };
    let base = read_or_panic(&PathBuf::from(base_path));
    let new_wasm = read_or_panic(&PathBuf::from(std::env::var("MPV_SPLITTER_WASM").unwrap()));
    let w = World::new_with(base).await;
    w.bound_and_normal().await;
    let gov = w.sns;
    let n = [0xD1u8; 32];
    w.call(w.sns, "putNeuron", &neuron_text(&n, 10_000_000_000, &format!("DissolveDelaySeconds = {MAX_DELAY} : nat64"), u64::MAX, &[(user(70), &[5])])).await;
    w.revenue(2_000_000_000, 1_000_000).await;
    w.jump(DAY).await;
    w.run(40).await;
    // Period 2: once its fees are collected, the ICP ledger takes no transfers, so its
    // treasury transfer is still in flight at the upgrade.
    w.revenue(1_000_000_000, 500_000).await;
    w.pic.advance_time(Duration::from_secs(DAY)).await;
    // The fault goes in once the period is past collection (its Measure or Snapshot step):
    // the shielded ledgers' own transfers are done, the treasury transfer is still to come.
    let mut injected = false;
    let mut seen = Vec::new();
    for _ in 0..200 {
        w.run(1).await;
        let st = w.status().await;
        let step = field(&st, "step");
        let name = ["Collect", "Cycles", "Measure", "Snapshot", "Record", "Treasury", "Done"].into_iter().find(|n| variant(step, n).is_some()).unwrap_or("?");
        seen.push(format!("{}:{name}:{}", to_u128(field(&st, "period")), to_bool(field(&st, "active"))));
        // `period` counts the periods completed: 1 while the second one runs.
        if to_u128(field(&st, "period")) == 1 && to_bool(field(&st, "active")) && matches!(name, "Measure" | "Snapshot" | "Record") {
            w.inject_icrc(w.icp, "icrc1_transfer", vec![IcrcFault::TempUnavailable; 400]).await;
            injected = true;
            break;
        }
    }
    assert!(injected, "period 2 was never seen past collection: {seen:?}");
    w.run(20).await;
    checks.eq("UF1", "two periods ran on the first module", w.period_count().await, 2);
    let before_periods = w.periods().await;
    let before_books = to_vec(&query_or_panic(&w.pic, w.splitter, "books", "()").await);
    let before_cfg = query_or_panic(&w.pic, w.splitter, "getConfig", "()").await;
    let before_outs = format!("{}", query_or_panic(&w.pic, w.splitter, "transfers", "()").await);
    let gov_before = w.icp_of(gov).await;
    let in_flight_icp = to_u128(field(&w.book(w.icp).await, "inFlight"));
    checks.check("UF2", "a transfer is in flight at the upgrade", in_flight_icp > 0, format!("{in_flight_icp}"));

    let init = format!(
        "(record {{ icpLedger = principal \"{}\"; cmc = principal \"{}\"; snsWasm = principal \"{}\"; \
         menesLedger = principal \"{}\"; menesPool = principal \"{}\"; holderCanister = principal \"{}\"; \
         ledgers = vec {{ record {{ zkLedger = principal \"{}\"; token = principal \"{}\" }}; record {{ zkLedger = principal \"{}\"; token = principal \"{}\" }} }}; \
         config = {} }})",
        w.icp, w.cmc, w.sns, w.menes, w.pool, w.holder, w.zk_icp, w.icp, w.zk_btc, w.btc,
        config_text5((6_500, 2_000, 1_000, 500, 0), DAY)
    );
    let up = w.pic.upgrade_eop_canister(w.splitter, new_wasm, encode_or_panic(&init), Some(w.sns)).await;
    checks.check("UF3", "the new module installs over the first one, memory kept", up.is_ok(), format!("{up:?}"));
    let after_periods = w.periods().await;
    let mut periods_same = after_periods.len() == before_periods.len();
    for (a, b) in after_periods.iter().zip(before_periods.iter()) {
        for f in ["index", "startedAt", "endedAt", "neurons", "heldByHolder", "voters", "proposals"] {
            periods_same &= to_u128(field(a, f)) == to_u128(field(b, f));
        }
        let (ta, tb) = (to_vec(field(a, "totals")), to_vec(field(b, "totals")));
        periods_same &= ta.len() == tb.len();
        for (x, y) in ta.iter().zip(tb.iter()) {
            for f in ["shareable", "stakers", "buyback", "dao", "voters", "stakersRecorded", "votersRecorded"] {
                periods_same &= to_u128(field(x, f)) == to_u128(field(y, f));
            }
            periods_same &= to_u128(field(x, "shielded")) == 0;
        }
    }
    checks.check("UF4", "every recorded period kept exactly; their private holders' share reads 0", periods_same, "");
    let after_books = to_vec(&query_or_panic(&w.pic, w.splitter, "books", "()").await);
    let mut books_same = after_books.len() == before_books.len();
    for (a, b) in after_books.iter().zip(before_books.iter()) {
        for f in ["owed", "daoReserve", "buybackReserve", "inFlight", "paidClaims", "paidTreasury", "paidReserves"] {
            books_same &= to_u128(field(a, f)) == to_u128(field(b, f));
        }
        books_same &= to_u128(field(a, "shieldedReserve")) == 0 && to_u128(field(a, "paidYield")) == 0;
    }
    checks.check("UF5", "the books kept exactly; the new reserve and paid line start at 0", books_same, "");
    let (ca, cb) = (field(field(&w.pic_config().await, "config"), "shares").clone(), field(field(&before_cfg, "config"), "shares").clone());
    let shares_same = ["stakersBps", "buybackBps", "daoBps", "votersBps"].iter().all(|f| to_u128(field(&ca, f)) == to_u128(field(&cb, f))) && to_u128(field(&ca, "shieldedBps")) == 0;
    checks.check("UF6", "the shares kept, the private holders' share 0", shares_same, format!("{ca}"));
    let after_outs = format!("{}", query_or_panic(&w.pic, w.splitter, "transfers", "()").await);
    checks.check("UF7", "every written transfer kept byte for byte (purpose, amount, memo, created_at_time)", after_outs == before_outs, "");
    w.inject_icrc(w.icp, "icrc1_transfer", vec![]).await;
    w.run(10).await;
    let landed = w.icp_of(gov).await - gov_before;
    let p2 = &after_periods[1];
    let dao2 = to_u128(field(&period_totals(p2, w.icp), "dao"));
    checks.eq("UF8", "after the upgrade the in-flight treasury transfer lands once: the treasury gets period 2's DAO share less one fee", landed, dao2 - ICP_FEE);
    w.check_books(checks, "K-UF1").await;
    let gov_before = w.icp_of(gov).await;
    w.revenue(1_000_000_000, 0).await;
    w.jump(DAY).await;
    w.run(40).await;
    let p3 = w.periods().await[2].clone();
    let t3 = period_totals(&p3, w.icp);
    let s3 = to_u128(field(&t3, "shareable"));
    checks.eq("UF9", "the next period splits as before: the DAO's 10% to the treasury, nothing to private holders", (to_u128(field(&t3, "dao")), to_u128(field(&t3, "shielded")), w.icp_of(gov).await - gov_before), (s3 * 1_000 / 10_000, 0, s3 * 1_000 / 10_000 - ICP_FEE));
    w.check_books(checks, "K-UF2").await;
    w.drop_world().await;
}

impl World {
    async fn pic_config(&self) -> IDLValue {
        query_or_panic(&self.pic, self.splitter, "getConfig", "()").await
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
