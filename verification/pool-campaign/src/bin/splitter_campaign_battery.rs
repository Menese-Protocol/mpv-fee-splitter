//! The deposit campaign against the live pool's module and the live ICP ledger's module, on
//! PocketIC.
//!
//! The pool is the module the ICP shielded pool (3pwrb) runs, byte for byte (sha256 df8453a9…),
//! configured as the live pool is: the in-canister tree frontier on, note shape (32, 584), the
//! forged-proof guard off, the protocol fee rail with the splitter as its recipient. The ICP
//! ledger is the module ryjl3 runs (sha256 51f4be01…, the gzip as installed), at its mainnet id;
//! beside it the NNS ICP index, the module qhbym runs (sha256 c5108432…, the gzip as installed),
//! syncing from it, from which the splitter reads the pool account's history.
//! The proofs come from the deterministic test setup of the pool's fixtures (the copy is
//! configured with its verifying keys); the circuit, the verifier and the custody code are the
//! live module's. The SNS, the CMC and the MENES side are the splitter's mocks.
//!
//! Checks, each a value read back from the ledger or the pool:
//!   P0  the modules installed are the live ones (hashes): the pool, the ICP ledger, the ICP index
//!   P1  control: two plain user shields by C are accepted by the copy (prover, keys and pool
//!       agree); C's notes are the outside holders' money the floor is measured against
//!   P2  the campaign opens on a budget funded by a plain transfer (as the treasury proposal
//!       does); the floor's base is the pool account's balance on the ledger at the opening
//!   J1  a join whose note does not fit the pool's note shape is refused, nothing moves
//!   J2  joiner A: charged deposit + 4 fees exactly; the deposit is in the pool at the join (pool
//!       value and the pool's ICP account, from the ledger), the seat's subaccount empty
//!   J3  joiner B, a deposit note built for another amount: refused by the live verifier at the
//!       join; B charged the refused-note charge + 5 fees, nothing else; the charge in the budget
//!   J4  B, freed, joins again with a good note: qualifying, the deposit in the pool
//!   F1  the daily catch-up on the pool account's history (from the index): every transaction
//!       since the opening gone through, none below the floor; its balance is the ledger's
//!   F2  C unshields for real (a two-note proof on the live verifier), taking the pool below the
//!       floor: both counting seats carry that moment, at the ledger block of the payout to C
//!       (read back from the index); C receives the amount (ledger)
//!   F3  D joins after the dip: no breach on D, judged from the moment it started to count
//!   S1  at 30 days: A and B forfeited, their deposits staying in the pool as their notes; D done,
//!       its bonus note accepted by the live verifier
//!   S2  pool_value rose by exactly the bonus; the pool's ICP account by the same (ledger)
//!   S3  note_count rose by 1
//!   S4  custody identity: custody at rest = pool value + revenue + treasury, and the ledger's
//!       surplus over it unchanged
//!   S5  the pool's background audit still passes, no guard
//!   S6  the scan keys: A finds 1,000 ICP, B 1,000 ICP (the refused note is nowhere), D 1,050 ICP
//!   S7  every account's ledger balance is exactly what the flow says
//!   S8  every seat's subaccount is empty; the campaign's books hold
//!   R1  closed: the two forfeited seats' budget and the charge go back to governance exactly;
//!       the budget empty
//!   H1  (POOL_KIND=hardening) the splitter's five proof checks paid at the pool's price
//!       exactly; the refused one counted; the free path's difficulty untouched
//!
//! POOL_KIND=hardening runs the same checks on the pools' hardening release (paid proof checks),
//! with its proof gate at its defaults.
//!
//! Usage (verification/pool-campaign; see its Cargo.toml for the pool repository snapshot):
//!   POCKET_IC_BIN=<pocket-ic-server 13.0.0> POOL_REPO=<the snapshot> POOL_WASM=<3pwrb module>
//!   ICP_LEDGER_WASM=<ledger.wasm.gz> ICP_INDEX_WASM=<the ICP index .wasm.gz> \
//!   MPV_SPLITTER_WASM=<splitter> MPV_MOCKS_DIR=<splitter build/test> \
//!   cargo run --release --bin splitter_campaign_battery

use ark_ff::UniformRand;
use candid::types::value::{IDLArgs, IDLValue};
use candid::{CandidType, Encode, Nat, Principal, idl_hash};
use soak::candid_types as ct;
use soak::{keys, pic_env, prover, replayer, scan};
use std::path::PathBuf;
use std::time::Duration;

type F = common::ScalarField;

const ICP: u64 = 100_000_000;
const FEE: u64 = 10_000;
const SEED: u64 = 20261127;
const DAY: u64 = 86_400;
/// The seats' qualifying time, in days: the proposal's 90 unless QUALIFY_DAYS says otherwise.
fn qualify_days() -> u64 {
    std::env::var("QUALIFY_DAYS").ok().and_then(|x| x.parse().ok()).unwrap_or(90)
}
const DEPOSIT: u64 = 1_000 * ICP;
const BONUS: u64 = 50 * ICP;
const CHARGE: u64 = 10_000_000;
const FLOOR_BPS: u64 = 9_000;
/// The protocol's unshield share, as the live pool is configured here (bps).
const UNSHIELD_BPS: u64 = 30;
const POOL_SHA: &str = "df8453a91cda7dc894024219ecfcabdbc1dc6660b37138d551eca4a24e52be6e";
/// The pools' hardening release (zk_ledger 1a5fa61, the ICP pool's module): paid proof checks.
const HARDENING_SHA: &str = "059ad44527a6748b917d97e36e5b8489664ad4ec0bd64e3fc2d567c636d47694";
/// That release's default price of one paid proof check (ProofGate.mo, `verify_price`).
const HARDENING_PRICE: u128 = 30_000_000_000;

/// Which pool module the battery runs on: `live` (default) or `hardening`.
fn hardening() -> bool {
    match std::env::var("POOL_KIND").as_deref() {
        Ok("hardening") => true,
        Ok("live") | Err(_) => false,
        Ok(other) => panic!("POOL_KIND={other}: live or hardening"),
    }
}
const ICP_LEDGER_SHA: &str = "51f4be010f23064137defacd627ffbec024c5133210c68ca3b80ab8f257101d6";
/// The NNS ICP index qhbym-qaaaa-aaaaa-aaafq-cai runs this module (ic rev 69b75506,
/// ic-icp-index-canister.wasm.gz).
const ICP_INDEX_SHA: &str = "c5108432520195d660d2998379392dd246279afe897bb30111505e3e0590875e";
const EPH_LEN: usize = 32;
const CT_LEN: usize = 584;

/// The pool repository snapshot the battery reads its fixtures and tree oracle from.
fn repo_root() -> PathBuf {
    PathBuf::from(std::env::var("POOL_REPO").expect("POOL_REPO=<the pool repository snapshot>"))
}

// ── candid values ─────────────────────────────────────────────────────────────────────

fn decode(bytes: &[u8]) -> IDLValue {
    IDLArgs::from_bytes(bytes).unwrap().args.into_iter().next().unwrap_or(IDLValue::Null)
}
fn field<'a>(v: &'a IDLValue, name: &str) -> &'a IDLValue {
    let IDLValue::Record(fs) = v else { panic!("not a record (looking for {name}): {v}") };
    let h = idl_hash(name);
    &fs.iter().find(|f| f.id.get_id() == h).unwrap_or_else(|| panic!("no field {name} in {v}")).val
}
fn variant<'a>(v: &'a IDLValue, name: &str) -> Option<&'a IDLValue> {
    let IDLValue::Variant(x) = v else { return None };
    if x.0.id.get_id() == idl_hash(name) { Some(&x.0.val) } else { None }
}
fn num(v: &IDLValue) -> u128 {
    match v {
        IDLValue::Nat(n) => n.0.to_string().parse().unwrap(),
        IDLValue::Int(i) => i.0.to_string().parse().unwrap(),
        IDLValue::Nat64(n) => *n as u128,
        other => panic!("not a number: {other}"),
    }
}
fn opt(v: &IDLValue) -> Option<&IDLValue> {
    match v {
        IDLValue::Opt(x) => Some(x),
        IDLValue::None | IDLValue::Null => None,
        other => Some(other),
    }
}
fn vec_of(v: &IDLValue) -> Vec<IDLValue> {
    match v {
        IDLValue::Vec(x) => x.clone(),
        other => panic!("not a vec: {other}"),
    }
}
fn boolean(v: &IDLValue) -> bool {
    matches!(v, IDLValue::Bool(true))
}
fn text(v: &IDLValue) -> String {
    match v {
        IDLValue::Text(t) => t.clone(),
        other => format!("{other}"),
    }
}
const STAGES: [&str; 13] = ["Pulling", "Approving", "ShieldDeposit", "Qualifying", "Unclaimed", "Funding", "ApprovingBonus", "ShieldBonus", "Charging", "Refunding", "Done", "Forfeited", "Refunded"];
fn stage(seat: &IDLValue) -> &'static str {
    STAGES.into_iter().find(|n| variant(field(seat, "stage"), n).is_some()).unwrap_or("?")
}

// ── the splitter's and the mocks' arguments ───────────────────────────────────────────

#[allow(non_snake_case)]
#[derive(CandidType, Clone)]
struct Shares {
    stakersBps: Nat,
    buybackBps: Nat,
    daoBps: Nat,
    votersBps: Nat,
    shieldedBps: Nat,
}
#[allow(non_snake_case)]
#[derive(CandidType, Clone)]
struct Config {
    shares: Shares,
    periodSeconds: Nat,
    cycleFloor: Nat,
    cycleTarget: Nat,
    maxCyclesIcpPerPeriod: Nat,
    buyMinE8s: Nat,
    buyMaxE8s: Nat,
    buyDelayMinSeconds: Nat,
    buyDelayMaxSeconds: Nat,
    maxIcpE8sPerMenes: Nat,
    ballotReadSeconds: Nat,
}
#[allow(non_snake_case)]
#[derive(CandidType, Clone)]
struct FeeLedger {
    zkLedger: Principal,
    token: Principal,
}
#[allow(non_snake_case)]
#[derive(CandidType, Clone)]
struct InitArgs {
    icpLedger: Principal,
    cmc: Principal,
    snsWasm: Principal,
    menesLedger: Principal,
    menesPool: Principal,
    holderCanister: Principal,
    ledgers: Vec<FeeLedger>,
    config: Config,
}
#[allow(non_snake_case)]
#[derive(CandidType)]
struct IcrcInit {
    fee: Nat,
    minting: Principal,
    minBurn: Nat,
}
#[allow(non_snake_case)]
#[derive(CandidType)]
struct CampaignParams {
    pool: Principal,
    seats: Nat,
    minDeposit: Nat,
    bonus: Nat,
    qualifySeconds: Nat,
    windowSeconds: Nat,
    floorBps: Nat,
    refusedNoteCharge: Nat,
    excluded: Vec<Principal>,
    index: Principal,
    poolSubaccount: Option<ct::Blob>,
    countsFrom: candid::Int,
}
#[derive(CandidType)]
struct ClaimArgs {
    block: u64,
    from_subaccount: Option<ct::Blob>,
    bonus_note: Note,
}
#[derive(CandidType, Clone)]
struct Note {
    commitment: ct::Blob,
    ephemeral_key: ct::Blob,
    note_ciphertext: ct::Blob,
    proof_hex: String,
}
#[derive(CandidType)]
struct JoinArgs {
    from_subaccount: Option<ct::Blob>,
    deposit: u64,
    deposit_note: Note,
    bonus_note: Note,
}
#[derive(CandidType)]
struct ApproveArgs {
    from_subaccount: Option<ct::Blob>,
    spender: ct::Account,
    amount: Nat,
    expected_allowance: Option<Nat>,
    expires_at: Option<u64>,
    fee: Option<Nat>,
    memo: Option<ct::Blob>,
    created_at_time: Option<u64>,
}
#[derive(CandidType)]
struct TransferArg {
    from_subaccount: Option<ct::Blob>,
    to: ct::Account,
    amount: Nat,
    fee: Option<Nat>,
    memo: Option<ct::Blob>,
    created_at_time: Option<u64>,
}

fn tagged_subaccount(domain: &str, index: u64) -> [u8; 32] {
    let mut s = [0u8; 32];
    s[..domain.len()].copy_from_slice(domain.as_bytes());
    s[24..].copy_from_slice(&index.to_be_bytes());
    s
}

// ── the world ─────────────────────────────────────────────────────────────────────────

struct World {
    env: pic_env::Env,
    keyset: keys::Keyset,
    cfg: common::PoseidonCfg<F>,
    cfg_tree: common::TreeCfg,
    accounts: Vec<soak::model::AccountKeys>,
    /// The pool's note tree, mirrored here leaf by leaf in the order the pool accepted them,
    /// and checked against the pool's own root.
    leaves: Vec<F>,
    /// C's own notes: (leaf index, value, rho, rcm, spent).
    c_notes: Vec<(usize, u64, F, F, bool)>,
    splitter: Principal,
    sns: Principal,
    proxy: Principal,
    op: u64,
    results: Vec<(String, bool, String)>,
}

impl World {
    fn pic(&self) -> &pocket_ic::PocketIc {
        self.env.pic()
    }
    fn raw_update(&self, canister: Principal, sender: Principal, method: &str, arg: Vec<u8>) -> Result<IDLValue, String> {
        self.pic().update_call(canister, sender, method, arg).map(|b| decode(&b)).map_err(|e| format!("{e:?}"))
    }
    fn raw_query(&self, canister: Principal, method: &str, arg: Vec<u8>) -> IDLValue {
        decode(&self.pic().query_call(canister, Principal::anonymous(), method, arg).unwrap_or_else(|e| panic!("{method}: {e:?}")))
    }
    fn gov(&self, method: &str, arg: Vec<u8>) -> Result<IDLValue, String> {
        let wrapped = Encode!(&self.splitter, &method.to_string(), &arg).unwrap();
        self.raw_update(self.sns, self.env.admin, "execRaw", wrapped)
    }
    fn check(&mut self, id: &str, name: &str, ok: bool, detail: impl Into<String>) {
        let d = detail.into();
        println!("  {}  {id:4} {name}  {}", if ok { "ok  " } else { "FAIL" }, d.chars().take(400).collect::<String>());
        self.results.push((id.to_string(), ok, d));
    }
    fn run(&self, rounds: usize) {
        for _ in 0..rounds {
            self.pic().advance_time(Duration::from_secs(16));
            self.pic().tick();
            self.pic().tick();
        }
    }
    fn icp_balance(&self, owner: Principal, sub: Option<[u8; 32]>) -> u64 {
        let n: Nat = self
            .env
            .query(self.env.token, "icrc1_balance_of", (ct::Account { owner, subaccount: sub.map(|s| ct::blob(s.to_vec())) },))
            .expect("balance");
        u64::try_from(n.0).unwrap()
    }
    fn pool_status(&self) -> ct::LedgerStatus {
        self.env.ledger_status()
    }
    fn fee_status(&self) -> ct::ProtocolFeeStatus {
        self.env.query(self.env.ledger, "protocol_fee_status", ()).expect("protocol_fee_status")
    }
    /// A note accepted by the pool becomes the next leaf.
    fn accepted_leaf(&mut self, n: &Note) {
        self.leaves.push(soak::crypto::f_from_bytes(&n.commitment).expect("a commitment is a field element"));
    }
    fn check_mirror(&self) -> bool {
        let root = soak::crypto::f_bytes(&common::DenseTree { leaves: self.leaves.clone() }.root(&self.cfg_tree)).to_vec();
        self.env.ledger_status().note_root.as_ref() == root.as_slice()
    }
    /// C unshields `v_pub` to its own ICP account, spending its two notes, under the live
    /// pool's fee rule: the token ledger's fee plus the protocol's share, rounded up.
    fn unshield_c(&mut self, v_pub: u64) -> (ct::MutationResult, u64) {
        let acct = 2;
        assert!(self.c_notes.len() == 2 && !self.c_notes[0].4 && !self.c_notes[1].4, "C's two notes");
        self.op += 1;
        let plan = |k: usize| {
            let (leaf, v, rho, rcm, _) = self.c_notes[k];
            prover::TransferPlanInput { note_index: k, leaf_index: leaf as u64, v, nk: self.accounts[acct].nk, rho, rcm }
        };
        let tree = common::DenseTree { leaves: self.leaves.clone() };
        let mut prng = prover::op_rng(SEED, self.op, "campaign-unshield");
        let crypto = prover::TransferCrypto {
            anchor: tree.root(&self.cfg_tree),
            path1: tree.path(&self.cfg_tree, self.c_notes[0].0),
            path2: tree.path(&self.cfg_tree, self.c_notes[1].0),
            out_rcm1: F::rand(&mut prng),
            out_rcm2: F::rand(&mut prng),
        };
        let fee = FEE + (v_pub * UNSHIELD_BPS).div_ceil(10_000);
        let total = self.c_notes[0].1 + self.c_notes[1].1;
        let owner = self.accounts[acct].principal;
        let binding = {
            use soak::icrc3_hash::{blob_v, hash_value, text};
            let value = ct::Value::Map(vec![
                ("domain".into(), text("picp-unshield-recipient/v1")),
                ("pool".into(), blob_v(self.env.ledger.as_slice().to_vec())),
                ("token".into(), blob_v(self.env.token.as_slice().to_vec())),
                ("owner".into(), blob_v(owner.as_slice().to_vec())),
            ]);
            let mut d = hash_value(&value);
            d[31] = 0;
            d
        };
        let (in1, in2) = (plan(0), plan(1));
        let mut prepared = prover::prepare_transfer(
            &self.cfg,
            &self.keyset.transfer_pk,
            self.keyset.legacy_statement,
            &crypto,
            (&in1, &in2),
            (&self.accounts[acct], &self.accounts[acct]),
            (0, total - fee - v_pub),
            fee,
            v_pub,
            binding,
            Some(ct::Account { owner, subaccount: None }),
            Some(acct),
            SEED,
            self.op,
        );
        prepared.args.created_at_time = Some(self.env.time_ns());
        let m: ct::MutationResult = self.env.update(self.env.ledger, owner, "confidential_transfer", (prepared.args.clone(),)).expect("unshield call");
        if m.outcome.starts_with("ACCEPT") {
            self.c_notes[0].4 = true;
            self.c_notes[1].4 = true;
            for (o, v, rho, rcm) in prepared.outs.iter() {
                self.leaves.push(common::note_commitment(&self.cfg, *v, self.accounts[*o].pk, *rho, *rcm));
            }
        }
        (m, fee)
    }
    fn note(&mut self, acct: usize, v: u64) -> Note {
        self.op += 1;
        let mut prng = prover::op_rng(SEED, self.op, "campaign-note");
        let rho = F::rand(&mut prng);
        let rcm = F::rand(&mut prng);
        let p = prover::prepare_shield(&self.cfg, &self.keyset.deposit_pk, &self.accounts[acct], v, rho, rcm, SEED, self.op);
        Note { commitment: p.args.commitment, ephemeral_key: p.args.ephemeral_key, note_ciphertext: p.args.note_ciphertext, proof_hex: p.args.proof_hex }
    }
    fn approve(&self, owner: Principal, spender: Principal, amount: u64) {
        let r = self
            .raw_update(
                self.env.token,
                owner,
                "icrc2_approve",
                candid::encode_one(ApproveArgs {
                    from_subaccount: None,
                    spender: ct::Account { owner: spender, subaccount: None },
                    amount: Nat::from(amount),
                    expected_allowance: None,
                    expires_at: None,
                    fee: None,
                    memo: None,
                    created_at_time: None,
                })
                .unwrap(),
            )
            .expect("icrc2_approve");
        assert!(variant(&r, "Ok").is_some(), "approve: {r}");
    }
    fn transfer(&self, from: Principal, to: ct::Account, amount: u64) {
        let r = self
            .raw_update(
                self.env.token,
                from,
                "icrc1_transfer",
                candid::encode_one(TransferArg { from_subaccount: None, to, amount: Nat::from(amount), fee: None, memo: None, created_at_time: None }).unwrap(),
            )
            .expect("icrc1_transfer");
        assert!(variant(&r, "Ok").is_some(), "transfer: {r}");
    }
    fn join(&self, who: Principal, deposit: u64, dep: &Note, bon: &Note) -> Result<IDLValue, String> {
        let arg = candid::encode_one(JoinArgs { from_subaccount: None, deposit, deposit_note: dep.clone(), bonus_note: bon.clone() }).unwrap();
        self.raw_update(self.splitter, who, "campaign_join", arg)
    }
    /// The owner's newest seat (a seat refunded before its deposit reached the pool stays in the
    /// record when its owner joins again).
    fn seat_of(&self, owner: Principal) -> Option<IDLValue> {
        let st = self.raw_query(self.splitter, "campaign_status", Encode!().unwrap());
        vec_of(field(&st, "seats")).into_iter().rev().find(|s| matches!(field(field(s, "owner"), "owner"), IDLValue::Principal(p) if *p == owner))
    }
}

fn joined(r: &Result<IDLValue, String>) -> bool {
    matches!(r, Ok(v) if variant(v, "ok").is_some())
}

fn main() {
    let root = repo_root();
    let read = |var: &str| -> Vec<u8> { std::fs::read(std::env::var(var).unwrap_or_else(|_| panic!("{var}"))).unwrap_or_else(|e| panic!("{var}: {e}")) };
    let pool_wasm = read("POOL_WASM");
    let icp_wasm = read("ICP_LEDGER_WASM");
    let index_wasm = read("ICP_INDEX_WASM");
    let splitter_wasm = read("MPV_SPLITTER_WASM");
    let mocks = PathBuf::from(std::env::var("MPV_MOCKS_DIR").expect("MPV_MOCKS_DIR"));
    let mock = |n: &str| std::fs::read(mocks.join(format!("{n}.wasm"))).unwrap_or_else(|e| panic!("{n}: {e}"));
    let mut results: Vec<(String, bool, String)> = Vec::new();
    let (pool_sha, icp_sha) = (pic_env::sha_hex(&pool_wasm), pic_env::sha_hex(&icp_wasm));
    println!("pool {pool_sha}\nICP ledger {icp_sha}\nsplitter {}", pic_env::sha_hex(&splitter_wasm));
    let want_pool = if hardening() { HARDENING_SHA } else { POOL_SHA };
    let index_sha = pic_env::sha_hex(&index_wasm);
    results.push(("P0".into(), pool_sha == want_pool && icp_sha == ICP_LEDGER_SHA && index_sha == ICP_INDEX_SHA, format!("pool {pool_sha} ledger {icp_sha} index {index_sha}")));
    println!(
        "  {}  P0   the pool module is {}, the ICP ledger and ICP index modules the live ones",
        if results[0].1 { "ok  " } else { "FAIL" },
        if hardening() { "the hardening release (paid proof checks)" } else { "the live one" }
    );

    let manifest = std::fs::read_to_string(root.join("fixtures/pool-vectors-bls12-381-hardened/SETUP-MANIFEST.json")).unwrap();
    let keyset = keys::regenerate_and_verify(&manifest, false).expect("keyset");
    let tree_oracle = std::fs::read(root.join("vendor/tree_oracle_bls/tree_oracle_bls.wasm")).unwrap();
    let wasms = pic_env::BuiltWasms {
        ledger_sha256: pool_sha.clone(),
        ledger: pool_wasm,
        token: vec![],
        token_sha256: String::new(),
        tree_oracle_sha256: pic_env::sha_hex(&tree_oracle),
        tree_oracle,
        moc_version: "(prebuilt live module)".into(),
        moc_path: String::new(),
    };
    let cfg = common::poseidon_config();
    // A to D and T as below; E (the sixth) shields before the opening (SCENARIO=earlier).
    let accounts = soak::model::derive_accounts(SEED, 6, &cfg);
    let principals: Vec<Principal> = accounts.iter().map(|a| a.principal).collect();
    let dir = std::env::temp_dir().join(format!("splitter_campaign_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let env = pic_env::setup_icp(&wasms, &icp_wasm, &keyset.transfer_vk_hex, &keyset.deposit_vk_hex, &dir, &principals, 2_000 * ICP, 1_000_000);
    prover::set_note_shape(EPH_LEN, CT_LEN);

    // The live pool's settings.
    let admin = env.admin;
    let pool = env.ledger;
    let ok_result = |v: IDLValue, what: &str| assert!(variant(&v, "ok").is_some(), "{what}: {v}");
    let upd = |c: Principal, m: &str, a: Vec<u8>| decode(&env.pic().update_call(c, admin, m, a).unwrap_or_else(|e| panic!("{m}: {e:?}")));
    ok_result(upd(pool, "set_tree_frontier", candid::encode_one(true).unwrap()), "set_tree_frontier");
    // The hardening release takes the lengths as nat64. Sent as nat, its optional argument
    // decodes as null and CLEARS the shape with an ok reply, so the shape is read back.
    #[derive(CandidType)]
    struct NoteShapeFixed {
        ephemeral_key_len: u64,
        note_ciphertext_len: u64,
    }
    let shape_arg = if hardening() {
        candid::encode_one(Some(NoteShapeFixed { ephemeral_key_len: EPH_LEN as u64, note_ciphertext_len: CT_LEN as u64 })).unwrap()
    } else {
        candid::encode_one(Some(ct::NoteShape { ephemeral_key_len: Nat::from(EPH_LEN), note_ciphertext_len: Nat::from(CT_LEN) })).unwrap()
    };
    ok_result(upd(pool, "set_note_shape", shape_arg), "set_note_shape");
    let shape = decode(&env.pic().query_call(pool, Principal::anonymous(), "get_note_shape", Encode!().unwrap()).unwrap());
    let shape = opt(&shape).unwrap_or_else(|| panic!("the pool's note shape did not take: {shape}"));
    assert!(num(field(shape, "ephemeral_key_len")) == EPH_LEN as u128 && num(field(shape, "note_ciphertext_len")) == CT_LEN as u128, "note shape read back as {shape}");
    // The live pool's forged-proof guard is off; the hardening release keeps its proof gate at its
    // defaults (a paid check at 30 B cycles, free checks from work starting at difficulty 0).
    if !hardening() {
        ok_result(
            upd(pool, "set_forged_proof_guard", candid::encode_one(ct::ForgedProofGuardConfig { threshold: Nat::from(0u8), window_seconds: Nat::from(600u32), cooldown_seconds: Nat::from(1_800u32) }).unwrap()),
            "set_forged_proof_guard",
        );
    }

    // The splitter and its mocks.
    let create = |wasm: &[u8], arg: Vec<u8>| {
        let c = env.pic().create_canister_with_settings(Some(admin), None);
        env.pic().add_cycles(c, 100_000_000_000_000_000);
        env.pic().install_canister(c, wasm.to_vec(), arg, Some(admin));
        c
    };
    // The NNS ICP index over the ledger. This release (the one qhbym runs) takes
    // `record { ledger_id }` at install and syncs on its own timer.
    #[derive(CandidType)]
    struct IndexInit {
        ledger_id: Principal,
    }
    let icp_index = create(&index_wasm, candid::encode_one(IndexInit { ledger_id: env.token }).unwrap());
    let icrc = mock("MockIcrc");
    let menes = create(&icrc, candid::encode_one(IcrcInit { fee: Nat::from(FEE), minting: Principal::from_slice(&[9, 1]), minBurn: Nat::from(FEE) }).unwrap());
    let mpv = create(&icrc, candid::encode_one(IcrcInit { fee: Nat::from(FEE), minting: Principal::from_slice(&[9, 2]), minBurn: Nat::from(FEE) }).unwrap());
    #[derive(CandidType)]
    struct SnsInit {
        ledger: Principal,
    }
    #[derive(CandidType)]
    struct PoolInit {
        icp: Principal,
        menes: Principal,
    }
    let sns = create(&mock("MockSns"), candid::encode_one(SnsInit { ledger: mpv }).unwrap());
    let cmc = create(&mock("MockCmc"), Encode!().unwrap());
    let menes_pool = create(&mock("MockPool"), candid::encode_one(PoolInit { icp: env.token, menes }).unwrap());
    let n = |x: u64| Nat::from(x);
    let init = InitArgs {
        icpLedger: env.token,
        cmc,
        snsWasm: sns,
        menesLedger: menes,
        menesPool: menes_pool,
        holderCanister: Principal::from_slice(&[9, 3]),
        ledgers: vec![FeeLedger { zkLedger: pool, token: env.token }],
        config: Config {
            shares: Shares { stakersBps: n(6_500), buybackBps: n(2_000), daoBps: n(0), votersBps: n(500), shieldedBps: n(1_000) },
            periodSeconds: n(91 * DAY),
            cycleFloor: n(2_000_000_000_000),
            cycleTarget: n(5_000_000_000_000),
            maxCyclesIcpPerPeriod: n(100_000_000),
            buyMinE8s: n(1_000_000),
            buyMaxE8s: n(5_000_000),
            buyDelayMinSeconds: n(600),
            buyDelayMaxSeconds: n(1_800),
            maxIcpE8sPerMenes: n(2_000_000),
            ballotReadSeconds: n(600),
        },
    };
    let splitter = create(&splitter_wasm, candid::encode_one(init).unwrap());
    let proxy = create(&mock("Proxy"), Encode!().unwrap());
    let mut w = World { env, keyset, cfg, cfg_tree: common::poseidon_config_tree(), accounts, leaves: vec![], c_notes: vec![], splitter, sns, proxy, op: 0, results };
    ok_result(
        upd_fee(&w, pool, admin, ct::ProtocolFeeConfig { send_fee: 10_000_000, unshield_bps: Nat::from(30u8), recipient: Some(ct::Account { owner: splitter, subaccount: None }) }),
        "set_protocol_fee",
    );
    let fs = w.fee_status();
    assert!(
        fs.send_fee == Nat::from(10_000_000u64) && fs.unshield_bps == Nat::from(UNSHIELD_BPS) && fs.recipient.as_ref().map(|r| r.owner) == Some(splitter),
        "the protocol fee did not take: send {} bps {}",
        fs.send_fee,
        fs.unshield_bps
    );
    w.raw_update(sns, admin, "setDapps", candid::encode_one(vec![splitter]).unwrap()).unwrap();
    w.pic().set_controllers(splitter, Some(admin), vec![sns]).unwrap();
    w.run(3);
    w.raw_update(sns, admin, "setMode", candid::encode_one(1i32).unwrap()).unwrap();
    w.run(3);
    let b = w.raw_query(splitter, "getBinding", Encode!().unwrap());
    assert!(opt(field(&b, "binding")).is_some(), "the splitter did not bind: {b}");

    let (a, bb, c, t, d) = (w.accounts[0].principal, w.accounts[1].principal, w.accounts[2].principal, w.accounts[3].principal, w.accounts[4].principal);
    let to_u = |x: &Nat| -> u128 { x.0.to_string().parse().unwrap() };
    let seat_bal = |w: &World, i: u64| w.icp_balance(splitter, Some(tagged_subaccount("mpv-campaign-seat", i)));
    let budget_sub = tagged_subaccount("mpv-campaign-budget", 0);
    let campaign = |w: &World| opt(field(&w.raw_query(splitter, "campaign_status", Encode!().unwrap()), "campaign")).cloned().expect("a campaign");
    let index = |s: &IDLValue| num(field(s, "index")) as u64;
    let breach = |s: &IDLValue| opt(field(s, "breach")).cloned();
    if earlier() {
        earlier_scenario(&mut w, pool, icp_index);
        finish(w);
        return;
    }

    // P1 control: two plain shields by C, an outside holder.
    const HALF: u64 = 150 * ICP;
    let before = w.pool_status();
    let c_start = w.icp_balance(c, None);
    w.approve(c, pool, 2 * (HALF + FEE));
    let mut outcomes = Vec::new();
    for _ in 0..2 {
        w.op += 1;
        let mut prng = prover::op_rng(SEED, w.op, "control");
        let (rho, rcm) = (F::rand(&mut prng), F::rand(&mut prng));
        let mut p = prover::prepare_shield(&w.cfg, &w.keyset.deposit_pk, &w.accounts[2], HALF, rho, rcm, SEED, w.op);
        p.args.created_at_time = w.env.time_ns();
        let leaf = soak::crypto::f_from_bytes(&p.args.commitment).expect("commitment");
        let m: ct::MutationResult = w.env.update(pool, c, "shield", (p.args,)).expect("shield");
        if m.outcome == "ACCEPT" {
            w.leaves.push(leaf);
            let at = w.leaves.len() - 1;
            w.c_notes.push((at, HALF, rho, rcm, false));
        }
        outcomes.push(format!("{} / {}", m.outcome, m.verifier_outcome));
    }
    let after = w.pool_status();
    w.check(
        "P1",
        "control: C's two shields are accepted by the pool copy; the tree mirrored here matches the pool's root",
        w.c_notes.len() == 2 && to_u(&after.pool_value) - to_u(&before.pool_value) == 2 * HALF as u128 && w.check_mirror(),
        outcomes.join("; "),
    );

    // P2 the campaign opens on a budget funded by a plain transfer.
    let seat_budget = BONUS + 3 * FEE;
    let need = 3 * seat_budget + FEE;
    w.transfer(t, ct::Account { owner: splitter, subaccount: Some(ct::blob(budget_sub.to_vec())) }, need);
    let params = CampaignParams {
        pool,
        seats: n(3),
        minDeposit: n(DEPOSIT),
        bonus: n(BONUS),
        qualifySeconds: n(qualify_days() * DAY),
        windowSeconds: n(90 * DAY),
        floorBps: n(FLOOR_BPS),
        refusedNoteCharge: n(CHARGE),
        excluded: vec![],
        index: icp_index,
        poolSubaccount: None,
        // From just before the opening: C's two shields (each below the minimum) are before it.
        countsFrom: candid::Int::from(w.env.time_ns() as i64),
    };
    w.run(3); // the index has synced every block so far
    let held_at_open = w.icp_balance(pool, None) as u128;
    let opened = w.gov("dao_open_campaign", candid::encode_one(params).unwrap());
    let open_value = num(field(&campaign(&w), "openValue"));
    let camp = campaign(&w);
    w.check(
        "P2",
        "the campaign opens on the funded budget; the floor's base is the pool account's balance on the ledger at the opening (C's 300 ICP), served by the index",
        opened.is_ok() && open_value == held_at_open && open_value == 2 * HALF as u128 && num(field(field(&camp, "history"), "raw")) == open_value,
        format!("{opened:?} openValue {open_value} ledger {held_at_open}").chars().take(240).collect::<String>(),
    );
    // A ledger block after a time jump, as the real ledger always has new ones: the index's
    // newest block tells the splitter how far the history reaches.
    let beat = |w: &World| w.transfer(t, ct::Account { owner: Principal::from_slice(&[9, 9]), subaccount: None }, 1);
    let history = |w: &World| field(&campaign(w), "history").clone();
    // The first catch-up goes through the history from countsFrom to the opening before joins
    // are taken.
    for _ in 0..30 {
        if num(field(&history(&w), "through")) >= num(field(&campaign(&w), "openedAt")) {
            break;
        }
        w.pic().advance_time(Duration::from_secs(1));
        beat(&w);
        w.run(1);
    }
    assert!(num(field(&history(&w), "through")) >= num(field(&campaign(&w), "openedAt")), "the history did not reach the opening: {}", history(&w));
    // The newest transaction of an account, from the index.
    let newest_tx = |w: &World, owner: Principal| -> u128 {
        #[derive(CandidType)]
        struct GetTxs {
            account: ct::Account,
            start: Option<Nat>,
            max_results: Nat,
        }
        let r = w.raw_query(icp_index, "get_account_transactions", candid::encode_one(GetTxs { account: ct::Account { owner, subaccount: None }, start: None, max_results: Nat::from(1u8) }).unwrap());
        num(field(&vec_of(field(variant(&r, "Ok").expect("index Ok"), "transactions"))[0], "id"))
    };

    // J1 a note that does not fit the pool's note shape.
    let a_before = w.icp_balance(a, None);
    w.approve(a, splitter, DEPOSIT + 3 * FEE);
    let a_dep = w.note(0, DEPOSIT);
    let a_bon = w.note(0, BONUS);
    let mut short = a_bon.clone();
    short.note_ciphertext = ct::blob(short.note_ciphertext[..CT_LEN - 1].to_vec());
    let r = w.join(a, DEPOSIT, &a_dep, &short);
    w.check("J1", "a note that does not fit the live pool's note shape is refused, nothing moved", !joined(&r) && w.icp_balance(a, None) == a_before - FEE && w.seat_of(a).is_none(), format!("{r:?}").chars().take(200).collect::<String>());

    // J2 A joins: the deposit goes into the pool at the join.
    let p0 = w.pool_status();
    let pool_ledger_0 = w.icp_balance(pool, None);
    let r = w.join(a, DEPOSIT, &a_dep, &a_bon);
    w.run(2);
    let sa = w.seat_of(a).expect("A's seat");
    let ia = index(&sa);
    let ok_a = joined(&r) && stage(&sa) == "Qualifying" && boolean(field(&sa, "depositShielded"));
    if ok_a {
        w.accepted_leaf(&a_dep);
    }
    let p1 = w.pool_status();
    w.check(
        "J2",
        "joiner A: charged deposit + 4 fees exactly; the deposit in the pool at the join (pool value and the pool's ICP account), the seat's subaccount empty, qualifying",
        ok_a && w.icp_balance(a, None) == a_before - DEPOSIT - 4 * FEE
            && seat_bal(&w, ia) == 0
            && to_u(&p1.pool_value) - to_u(&p0.pool_value) == DEPOSIT as u128
            && w.icp_balance(pool, None) - pool_ledger_0 == DEPOSIT
            && w.check_mirror(),
        format!("{r:?}").chars().take(200).collect::<String>(),
    );

    // J3 B joins with a deposit note built for another amount: the live verifier refuses it.
    let b_before = w.icp_balance(bb, None);
    w.approve(bb, splitter, DEPOSIT + 3 * FEE);
    let b_dep = w.note(1, DEPOSIT - ICP); // built for 999 ICP, joined as 1,000
    let b_bon = w.note(1, BONUS);
    let rb = w.join(bb, DEPOSIT, &b_dep, &b_bon);
    w.run(8);
    let sb1 = w.seat_of(bb).expect("B's seat");
    let ib1 = index(&sb1);
    let last_b = opt(field(&sb1, "lastShieldOutcome")).map(text).unwrap_or_default();
    let why_b = variant(field(&sb1, "stage"), "Refunded").map(text).unwrap_or_default();
    let p2 = w.pool_status();
    w.check(
        "J3",
        "joiner B: the deposit note refused by the live verifier at the join (the reason is the verifier's outcome); B charged the refused-note charge + 5 fees and nothing else; the charge in the budget; the pool unchanged",
        stage(&sb1) == "Refunded" && !boolean(field(&sb1, "depositShielded")) && last_b.starts_with("REJECT") && why_b == format!("the pool refused the deposit note: {last_b}")
            && w.icp_balance(bb, None) == b_before - CHARGE - 5 * FEE
            && w.icp_balance(splitter, Some(budget_sub)) == need + CHARGE
            && seat_bal(&w, ib1) == 0
            && p2.pool_value == p1.pool_value && p2.note_count == p1.note_count,
        format!("{rb:?} / {}: {why_b}", stage(&sb1)).chars().take(300).collect::<String>(),
    );

    // J4 B, freed, joins again with a good note.
    let b_mid = w.icp_balance(bb, None);
    w.approve(bb, splitter, DEPOSIT + 3 * FEE);
    let b_dep = w.note(1, DEPOSIT);
    let b_bon = w.note(1, BONUS);
    let rb = w.join(bb, DEPOSIT, &b_dep, &b_bon);
    w.run(2);
    let sb = w.seat_of(bb).expect("B's second seat");
    let ib = index(&sb);
    let ok_b = joined(&rb) && ib != ib1 && stage(&sb) == "Qualifying" && boolean(field(&sb, "depositShielded"));
    if ok_b {
        w.accepted_leaf(&b_dep);
    }
    let st = w.raw_query(splitter, "campaign_status", Encode!().unwrap());
    w.check(
        "J4",
        "B, freed by the refund, joins again with a good note: qualifying, the deposit in the pool, two seats taken",
        ok_b && w.icp_balance(bb, None) == b_mid - DEPOSIT - 4 * FEE && seat_bal(&w, ib) == 0 && num(field(&st, "seatsTaken")) == 2 && w.check_mirror(),
        format!("{rb:?}").chars().take(200).collect::<String>(),
    );

    // F1 a day later the daily catch-up has gone through the pool account's history.
    w.pic().advance_time(Duration::from_secs(DAY));
    beat(&w);
    w.run(6);
    let two_floor = open_value + 2 * DEPOSIT as u128 * FLOOR_BPS as u128 / 10_000;
    let h1 = history(&w);
    let held_now = w.icp_balance(pool, None) as u128;
    let v_now = to_u(&w.pool_status().pool_value);
    let (sa, sb) = (w.seat_of(a).unwrap(), w.seat_of(bb).unwrap());
    w.check(
        "F1",
        "a day in, the daily catch-up went through every transaction of the pool account since the opening (from the index): none below the floor, its balance the ledger's (2,300 ICP), no breach on A or B",
        opt(field(&h1, "error")).is_none()
            && num(field(&h1, "below")) == 0
            && num(field(&h1, "raw")) == held_now
            && num(field(&h1, "value")) == held_now
            && held_now == open_value + 2 * DEPOSIT as u128
            && v_now == held_now
            && num(field(&h1, "transactions")) >= 2
            && breach(&sa).is_none() && breach(&sb).is_none(),
        format!("{h1}").chars().take(400).collect::<String>(),
    );

    // F2 C unshields 250 ICP for real: the pool falls below the floor.
    let c_before = w.icp_balance(c, None);
    let (m, unshield_fee) = w.unshield_c(250 * ICP);
    let mirror_after = w.check_mirror();
    w.run(3);
    let payout = newest_tx(&w, c);
    let held_low = w.icp_balance(pool, None) as u128;
    let v_low = to_u(&w.pool_status().pool_value);
    w.pic().advance_time(Duration::from_secs(DAY));
    beat(&w);
    w.run(6);
    let (sa, sb) = (w.seat_of(a).unwrap(), w.seat_of(bb).unwrap());
    let marked = |s: &IDLValue| {
        breach(s)
            .map(|x| opt(field(&x, "block")).map(num) == Some(payout) && num(field(&x, "floor")) == two_floor && num(field(&x, "value")) == held_low && num(field(&x, "seats")) == 2)
            .unwrap_or(false)
    };
    w.check(
        "F2",
        "C's unshield of 250 ICP is accepted by the live verifier and pays C (ledger); the pool account falls by 250 ICP and the ledger fee, below the floor; both counting seats carry that moment, at the ledger block of the payout (from the index)",
        m.outcome.starts_with("ACCEPT") && mirror_after
            && w.icp_balance(c, None) == c_before + 250 * ICP
            && held_low == held_now - 250 * ICP as u128 - FEE as u128
            && v_low == v_now - 250 * ICP as u128 - unshield_fee as u128
            && held_low < two_floor
            && marked(&sa) && marked(&sb) && num(field(&history(&w), "below")) >= 1,
        format!("{} / {}; held {held_low}; payout block {payout}; A {:?}", m.outcome, m.verifier_outcome, breach(&sa)).chars().take(400).collect::<String>(),
    );

    // F3 D joins after the dip: the floor now counts three deposits, and the pool is above it.
    let d_before = w.icp_balance(d, None);
    w.approve(d, splitter, DEPOSIT + 3 * FEE);
    let d_dep = w.note(4, DEPOSIT);
    let d_bon = w.note(4, BONUS);
    let rd = w.join(d, DEPOSIT, &d_dep, &d_bon);
    w.run(6);
    let sd = w.seat_of(d).expect("D's seat");
    let id = index(&sd);
    if stage(&sd) == "Qualifying" {
        w.accepted_leaf(&d_dep);
    }
    w.pic().advance_time(Duration::from_secs(DAY));
    beat(&w);
    w.run(6);
    let sd = w.seat_of(d).expect("D's seat");
    let h3 = history(&w);
    let d_from = num(field(&sd, "qualifiesAt")) - qualify_days() as u128 * DAY as u128 * 1_000_000_000 + 300 * 1_000_000_000;
    w.check(
        "F3",
        "D joins after the dip: qualifying, no breach, judged from the moment it started to count (the history has gone past it)",
        joined(&rd) && stage(&sd) == "Qualifying" && breach(&sd).is_none() && num(field(&h3, "through")) >= d_from && opt(field(&h3, "error")).is_none() && w.check_mirror(),
        format!("{rd:?} {h3}").chars().take(300).collect::<String>(),
    );

    // The qualifying time. Governance's balance is taken first: with a qualifying time as long
    // as the window, the window closes before the seats are decided and the budget comes back
    // by itself, without a close proposal.
    let gov_before = w.icp_balance(sns, None);
    let pool_tx_before = newest_tx(&w, pool);
    let pool_before = w.pool_status();
    let fees_before = w.fee_status();
    let pool_ledger_before = w.icp_balance(pool, None);
    w.pic().advance_time(Duration::from_secs(qualify_days() * DAY + 3_600));
    beat(&w);
    let rounds: usize = std::env::var("RELEASE_ROUNDS").ok().and_then(|x| x.parse().ok()).unwrap_or(40);
    w.run(rounds);
    let (sa, sb, sd) = (w.seat_of(a).unwrap(), w.seat_of(bb).unwrap(), w.seat_of(d).unwrap());
    let forfeited = |s: &IDLValue| stage(s) == "Forfeited" && boolean(field(s, "depositShielded")) && !boolean(field(s, "bonusShielded")) && variant(field(s, "stage"), "Forfeited").map(text).unwrap_or_default().starts_with("the pool's value was");
    w.check(
        "S1",
        "at the end of the qualifying time: A and B forfeited, their deposits staying in the pool as their notes; D done, its bonus note accepted by the live verifier",
        forfeited(&sa) && forfeited(&sb) && stage(&sd) == "Done" && boolean(field(&sd, "bonusShielded")),
        format!("A {} B {} D {} ({})", stage(&sa), stage(&sb), stage(&sd), opt(field(&sd, "lastShieldOutcome")).map(text).unwrap_or_default()),
    );
    if hardening() {
        // The splitter's five shields (A's deposit, B's refused note, B's deposit, D's two notes)
        // went through the paid path at the price; C's three ingress messages through the free one.
        let g: IDLValue = decode(&w.pic().query_call(pool, Principal::anonymous(), "forged_proof_guard_status", Encode!().unwrap()).unwrap());
        let price = num(field(field(&g, "settings"), "verify_price"));
        w.check(
            "H1",
            "the hardening release: the splitter's five proof checks were paid at the pool's price exactly; the refused one counted, and the free path's difficulty untouched by it",
            price == HARDENING_PRICE && num(field(&g, "paid_checks")) == 5 && num(field(&g, "cycles_accepted")) == 5 * HARDENING_PRICE && num(field(&g, "failures_total")) == 1 && num(field(&g, "difficulty")) == 0,
            format!("{g}").chars().take(400).collect::<String>(),
        );
    }
    let after = w.pool_status();
    let fees_after = w.fee_status();
    let pool_ledger_after = w.icp_balance(pool, None);
    let rise = to_u(&after.pool_value) - to_u(&pool_before.pool_value);
    let ledger_rise = pool_ledger_after as i128 - pool_ledger_before as i128;
    // The pool's own fee sweeps in the same time (a period of the splitter can end inside a
    // long qualifying time, and the splitter then collects the pool's fees): every transaction
    // of the pool account since the reading before, from the index, by the accounts the
    // campaign's history judges by.
    let hist = field(&campaign(&w), "history").clone();
    let (acct, treas) = (text(field(&hist, "account")), text(field(&hist, "treasury")));
    let (mut swept, mut other_out, mut seen) = (0i128, 0i128, 0usize);
    {
        #[derive(CandidType)]
        struct GetTxs {
            account: ct::Account,
            start: Option<Nat>,
            max_results: Nat,
        }
        let r = w.raw_query(icp_index, "get_account_transactions", candid::encode_one(GetTxs { account: ct::Account { owner: pool, subaccount: None }, start: None, max_results: Nat::from(500u32) }).unwrap());
        for tx in vec_of(field(variant(&r, "Ok").expect("index Ok"), "transactions")) {
            if num(field(&tx, "id")) <= pool_tx_before { continue; }
            seen += 1;
            if let Some(t) = variant(field(field(&tx, "transaction"), "operation"), "Transfer") {
                let (from, to) = (text(field(t, "from")), text(field(t, "to")));
                let out = (num(field(field(t, "amount"), "e8s")) + num(field(field(t, "fee"), "e8s"))) as i128;
                if from == acct && to == treas { swept += out } else if from == acct { other_out += out }
            }
        }
    }
    w.check(
        "S2",
        "pool_value rose by exactly the one bonus; the pool's ICP account rose by the same, less only the pool's own fee sweeps to its treasury account (from the index; no other outflow)",
        rise == BONUS as u128 && ledger_rise + swept == BONUS as i128 && other_out == 0,
        format!("pool_value +{rise}, ledger {ledger_rise:+}, swept {swept}, other outflows {other_out}, transactions {seen}"),
    );
    w.check("S3", "the pool's note count rose by 1", to_u(&after.note_count) == to_u(&pool_before.note_count) + 1, format!("{} -> {}", to_u(&pool_before.note_count), to_u(&after.note_count)));
    let identity = |f: &ct::ProtocolFeeStatus, s: &ct::LedgerStatus| to_u(&f.pool_custody_at_rest) == to_u(&s.pool_value) + to_u(&f.revenue) + to_u(&f.treasury);
    let surplus_before = pool_ledger_before as u128 - to_u(&fees_before.pool_custody_at_rest);
    let surplus_after = pool_ledger_after as u128 - to_u(&fees_after.pool_custody_at_rest);
    w.check(
        "S4",
        "custody identity: at rest = pool value + revenue + treasury, before and after; the ledger's surplus over it unchanged",
        identity(&fees_before, &pool_before) && identity(&fees_after, &after) && surplus_before == surplus_after,
        format!("at rest {} -> {}; surplus {surplus_before} -> {surplus_after}", to_u(&fees_before.pool_custody_at_rest), to_u(&fees_after.pool_custody_at_rest)),
    );
    let audit: IDLValue = decode(&w.pic().query_call(pool, Principal::anonymous(), "audit_status", Encode!().unwrap()).unwrap());
    w.check("S5", "the pool's background audit still passes, no guard", variant(field(&audit, "state"), "pass").is_some() && opt(field(&audit, "guard")).is_none(), format!("{audit}").chars().take(300).collect::<String>());
    let blocks = replayer::fetch_all_blocks(&w.env);
    let bal = scan::wallet_scan_balances(&w.cfg, &w.accounts, &blocks);
    let c_change = (2 * HALF - 250 * ICP - unshield_fee) as u128;
    w.check(
        "S6",
        "the scan keys over the pool's public log: A finds 1,000 ICP, B 1,000 ICP (the refused note is nowhere), D 1,050 ICP, C its change",
        bal[0] == DEPOSIT as u128 && bal[1] == DEPOSIT as u128 && bal[4] == (DEPOSIT + BONUS) as u128 && bal[2] == c_change,
        format!("A {} B {} C {} D {}", bal[0], bal[1], bal[2], bal[4]),
    );
    let (fa, fb, fc, fd) = (w.icp_balance(a, None), w.icp_balance(bb, None), w.icp_balance(c, None), w.icp_balance(d, None));
    w.check(
        "S7",
        "every account's ledger balance is exactly what the flow says: A and D deposit + 4 fees; B also the refused-note charge + 5 fees; C its two shields, an approve, and the 250 ICP back",
        fa == a_before - DEPOSIT - 4 * FEE && fb == b_before - CHARGE - 5 * FEE - DEPOSIT - 4 * FEE && fd == d_before - DEPOSIT - 4 * FEE && fc == c_start - 2 * (HALF + FEE) - FEE + 250 * ICP,
        format!("A {fa} B {fb} C {fc} D {fd}"),
    );
    // campaign_books answers canister callers only: through the splitter tests' Proxy.
    let books = w
        .raw_update(w.proxy, admin, "call", Encode!(&splitter, &"campaign_books".to_string(), &Encode!().unwrap()).unwrap())
        .map(|v| match v {
            IDLValue::Blob(b) => decode(&b),
            IDLValue::Vec(x) => decode(&x.iter().map(|y| match y { IDLValue::Nat8(b) => *b, _ => 0 }).collect::<Vec<u8>>()),
            other => other,
        });
    let books_hold = match &books {
        Ok(v) => opt(v).map(|x| boolean(field(x, "holds"))).unwrap_or(false),
        Err(_) => false,
    };
    let seats_empty = [ia, ib1, ib, id].iter().all(|&i| seat_bal(&w, i) == 0);
    w.check("S8", "every seat's subaccount is empty; the campaign's books hold", seats_empty && books_hold, format!("{books:?}").chars().take(300).collect::<String>());

    // R1 close: the forfeited seats' budget and the charge go back.
    let now_ns = w.pic().get_time().as_nanos_since_unix_epoch() as u128;
    let window_open = now_ns < num(field(&campaign(&w), "closesAt"));
    let closed = if window_open { w.gov("dao_close_campaign", Encode!().unwrap()).map(|_| ()) } else { Ok(()) };
    w.run(6);
    let back = w.icp_balance(sns, None) - gov_before;
    let budget_left = w.icp_balance(splitter, Some(budget_sub));
    w.check(
        "R1",
        "closed (by proposal if the window was still open, else by its own end): the two forfeited seats' budget and the refused-note charge went back to governance exactly (ledger); the budget empty",
        closed.is_ok() && back == 2 * seat_budget + CHARGE && budget_left == 0,
        format!("window open at the end {window_open}; back {back}, left {budget_left}"),
    );

    finish(w);
}

fn finish(w: World) {
    let failed: Vec<String> = w.results.iter().filter(|r| !r.1).map(|r| r.0.clone()).collect();
    println!("\nchecks: {}   failures: {}", w.results.len(), failed.len());
    if let Ok(path) = std::env::var("REPORT_JSON") {
        let rows: Vec<serde_json::Value> = w.results.iter().map(|(id, ok, d)| serde_json::json!({"id": id, "ok": ok, "detail": d})).collect();
        std::fs::write(path, serde_json::to_string_pretty(&rows).unwrap()).unwrap();
    }
    // Drop the PocketIC instance before exiting, so the server is not left running.
    drop(w);
    if !failed.is_empty() {
        eprintln!("FAILED: {failed:?}");
        std::process::exit(1);
    }
    println!("ALL CAMPAIGN CHECKS PASSED ({}{})", if hardening() { "the hardening pool module, the live ICP ledger" } else { "the live pool and ICP ledger modules" }, if earlier() { "; shields before the opening" } else { "" });
}

fn earlier() -> bool {
    std::env::var("SCENARIO").as_deref() == Ok("earlier")
}

/// SCENARIO=earlier: shields made before the opening, from the moment the campaign counts
/// from, on the live pool's module, the live ICP ledger and index.
///   EP1 before the cut, C shields 150 ICP; from it, E shields 1,000 ICP, C 150 ICP more, and T
///       sends 1,000 ICP to the pool account as a plain transfer: all on the ledger, in order
///   EP2 the validator names E's block as taking a seat, and neither C's nor T's
///   EP3 opened two days later and caught up: the base is the pool account's balance at the
///       cut (ledger); one seat, unclaimed, taken by E's block, at E's amount
///   EP4 C's claim of E's seat is refused; E claims it with a real bonus note: qualifying, E's
///   EP5 at E's block time + the qualifying time: E done, its bonus note accepted by the live
///       verifier; the pool's value and note count rose by exactly that note
///   EP6 the scan keys: E finds 1,050 ICP, C 300 ICP; E's ledger balance is its 1,000 ICP
///       shield and two fees less, nothing more
///   EH1 (hardening) the splitter's one proof check (E's bonus) paid at the price
///   EP7 closed: the two unused seats' budget back to governance exactly; the budget empty
fn earlier_scenario(w: &mut World, pool: Principal, icp_index: Principal) {
    let (splitter, sns, admin) = (w.splitter, w.sns, w.env.admin);
    let (c, t, e) = (w.accounts[2].principal, w.accounts[3].principal, w.accounts[5].principal);
    let campaign = |w: &World| opt(field(&w.raw_query(splitter, "campaign_status", Encode!().unwrap()), "campaign")).cloned().expect("a campaign");
    let seats = |w: &World| vec_of(field(&w.raw_query(splitter, "campaign_status", Encode!().unwrap()), "seats"));
    let newest_tx = |w: &World| -> u128 {
        #[derive(CandidType)]
        struct GetTxs {
            account: ct::Account,
            start: Option<Nat>,
            max_results: Nat,
        }
        let r = w.raw_query(icp_index, "get_account_transactions", candid::encode_one(GetTxs { account: ct::Account { owner: pool, subaccount: None }, start: None, max_results: Nat::from(1u8) }).unwrap());
        num(field(&vec_of(field(variant(&r, "Ok").expect("index Ok"), "transactions"))[0], "id"))
    };
    let beat = |w: &World| w.transfer(t, ct::Account { owner: Principal::from_slice(&[9, 9]), subaccount: None }, 1);
    let budget_sub = tagged_subaccount("mpv-campaign-budget", 0);
    // An outside holder's own shield, as the app makes it: an approve of the pool, the pool pulls.
    let shield = |w: &mut World, k: usize, v: u64| -> (String, u128) {
        let who = w.accounts[k].principal;
        w.approve(who, pool, v + FEE);
        w.op += 1;
        let mut prng = prover::op_rng(SEED, w.op, "earlier");
        let (rho, rcm) = (F::rand(&mut prng), F::rand(&mut prng));
        let mut p = prover::prepare_shield(&w.cfg, &w.keyset.deposit_pk, &w.accounts[k], v, rho, rcm, SEED, w.op);
        p.args.created_at_time = w.env.time_ns();
        let leaf = soak::crypto::f_from_bytes(&p.args.commitment).expect("commitment");
        let m: ct::MutationResult = w.env.update(pool, who, "shield", (p.args,)).expect("shield");
        if m.outcome == "ACCEPT" {
            w.leaves.push(leaf);
        }
        w.run(3);
        (format!("{} / {}", m.outcome, m.verifier_outcome), newest_tx(w))
    };

    // EP1
    let e_start = w.icp_balance(e, None);
    let (o_c0, b_c0) = shield(w, 2, 150 * ICP);
    let base_at_cut = w.icp_balance(pool, None) as u128;
    let counts_from = w.env.time_ns();
    w.pic().advance_time(Duration::from_secs(1));
    let (o_e, b_e) = shield(w, 5, DEPOSIT);
    let (o_c, b_c) = shield(w, 2, 150 * ICP);
    w.transfer(t, ct::Account { owner: pool, subaccount: None }, DEPOSIT);
    w.run(3);
    let b_t = newest_tx(w);
    w.check(
        "EP1",
        "before the cut C shields 150 ICP; from it E shields 1,000 ICP, C 150 ICP, and T sends 1,000 ICP as a plain transfer: all accepted, in this block order (index), the tree mirrored",
        o_c0.starts_with("ACCEPT") && o_e.starts_with("ACCEPT") && o_c.starts_with("ACCEPT") && b_c0 < b_e && b_e < b_c && b_c < b_t && w.check_mirror(),
        format!("C {o_c0} @{b_c0}; E {o_e} @{b_e}; C {o_c} @{b_c}; T @{b_t}"),
    );

    // EP2 the vote takes two days; the validator runs on the history as it is then.
    w.pic().advance_time(Duration::from_secs(2 * DAY));
    beat(w);
    w.run(3);
    let seat_budget = BONUS + 3 * FEE;
    let need = 3 * seat_budget + FEE;
    w.transfer(t, ct::Account { owner: splitter, subaccount: Some(ct::blob(budget_sub.to_vec())) }, need);
    let params = || {
        candid::encode_one(CampaignParams {
            pool,
            seats: Nat::from(3u8),
            minDeposit: Nat::from(DEPOSIT),
            bonus: Nat::from(BONUS),
            qualifySeconds: Nat::from(qualify_days() * DAY),
            windowSeconds: Nat::from(90 * DAY),
            floorBps: Nat::from(FLOOR_BPS),
            refusedNoteCharge: Nat::from(CHARGE),
            excluded: vec![],
            index: icp_index,
            poolSubaccount: None,
            countsFrom: candid::Int::from(counts_from as i64),
        })
        .unwrap()
    };
    let v = w.raw_update(splitter, admin, "validate_open_campaign", params());
    let vt = v.as_ref().ok().and_then(|x| variant(x, "Ok").map(text)).unwrap_or_default();
    let names = |b: u128| vt.contains(&format!("block {b} ("));
    w.check(
        "EP2",
        "the validator names E's shield as taking a seat, and not C's (below the minimum, before and after the cut) nor T's plain transfer",
        names(b_e) && !names(b_c0) && !names(b_c) && !names(b_t),
        vt.chars().take(400).collect::<String>(),
    );

    // EP3 opened and caught up.
    let opened = w.gov("dao_open_campaign", params());
    for _ in 0..30 {
        let c0 = campaign(w);
        if num(field(field(&c0, "history"), "through")) >= num(field(&c0, "openedAt")) {
            break;
        }
        w.pic().advance_time(Duration::from_secs(1));
        beat(w);
        w.run(1);
    }
    let camp = campaign(w);
    let all = seats(w);
    let s_e = all.first().cloned();
    let taken_by = |s: &IDLValue| opt(field(s, "earlier")).map(|x| num(field(x, "block")));
    w.check(
        "EP3",
        "opened and caught up: the floor's base is the pool account's balance at the cut (ledger); exactly one seat, unclaimed, taken by E's block at E's amount",
        opened.is_ok()
            && num(field(&camp, "openValue")) == base_at_cut
            && opt(field(field(&camp, "history"), "error")).is_none()
            && all.len() == 1
            && s_e.as_ref().map(|s| stage(s) == "Unclaimed" && taken_by(s) == Some(b_e) && num(field(s, "deposit")) == DEPOSIT as u128).unwrap_or(false),
        format!("{opened:?} openValue {} want {base_at_cut}; seats {:?}", num(field(&camp, "openValue")), all.iter().map(|s| format!("{} {:?}", stage(s), taken_by(s))).collect::<Vec<_>>()).chars().take(400).collect::<String>(),
    );

    // EP4 claims.
    let claim = |w: &World, who: Principal, n: &Note| w.raw_update(splitter, who, "campaign_claim_deposit", candid::encode_one(ClaimArgs { block: b_e as u64, from_subaccount: None, bonus_note: n.clone() }).unwrap());
    let c_bon = w.note(2, BONUS);
    let r_c = claim(w, c, &c_bon);
    let e_bon = w.note(5, BONUS);
    let r_e = claim(w, e, &e_bon);
    let s_e = seats(w)[0].clone();
    let refused_c = matches!(&r_c, Ok(x) if variant(x, "err").map(text).as_deref() == Some("that shield was not paid from the caller's account"));
    w.check(
        "EP4",
        "C's claim of E's seat is refused; E claims it with a real bonus note: E's seat, qualifying",
        refused_c && matches!(&r_e, Ok(x) if variant(x, "ok").is_some()) && stage(&s_e) == "Qualifying" && matches!(field(field(&s_e, "owner"), "owner"), IDLValue::Principal(p) if *p == e),
        format!("{r_c:?} / {r_e:?}").chars().take(400).collect::<String>(),
    );

    // EP5 at E's block time + the qualifying time.
    let gov_before = w.icp_balance(sns, None);
    let pool_before = w.pool_status();
    let now = w.pic().get_time().as_nanos_since_unix_epoch() as u128;
    let qualifies = num(field(&s_e, "qualifiesAt"));
    w.pic().advance_time(Duration::from_nanos((qualifies - now) as u64 + 3_600_000_000_000));
    beat(w);
    let rounds: usize = std::env::var("RELEASE_ROUNDS").ok().and_then(|x| x.parse().ok()).unwrap_or(40);
    w.run(rounds);
    let s_e = seats(w)[0].clone();
    let done = stage(&s_e) == "Done" && boolean(field(&s_e, "bonusShielded"));
    if done {
        w.accepted_leaf(&e_bon);
    }
    let after = w.pool_status();
    let to_u = |x: &Nat| -> u128 { x.0.to_string().parse().unwrap() };
    w.check(
        "EP5",
        "at E's block time + the qualifying time: E done, its bonus note accepted by the live verifier; the pool's value and note count rose by exactly that note; the tree mirrored",
        done && opt(field(&s_e, "lastShieldOutcome")).map(text).unwrap_or_default().starts_with("ACCEPT")
            && to_u(&after.pool_value) - to_u(&pool_before.pool_value) == BONUS as u128
            && to_u(&after.note_count) == to_u(&pool_before.note_count) + 1
            && w.check_mirror(),
        format!("E {} ({}); pool value +{}", stage(&s_e), opt(field(&s_e, "lastShieldOutcome")).map(text).unwrap_or_default(), to_u(&after.pool_value) as i128 - to_u(&pool_before.pool_value) as i128),
    );

    // EP6 the scan keys and the ledger.
    let blocks = replayer::fetch_all_blocks(&w.env);
    let bal = scan::wallet_scan_balances(&w.cfg, &w.accounts, &blocks);
    let e_now = w.icp_balance(e, None);
    w.check(
        "EP6",
        "the scan keys over the pool's public log: E finds 1,050 ICP, C 300 ICP; E's ledger balance is its start less its 1,000 ICP shield and two fees (approve, pull), nothing more",
        bal[5] == (DEPOSIT + BONUS) as u128 && bal[2] == 300 * ICP as u128 && e_now == e_start - DEPOSIT - 2 * FEE,
        format!("E {} C {}; E ledger {e_now} want {}", bal[5], bal[2], e_start - DEPOSIT - 2 * FEE),
    );
    if hardening() {
        let g: IDLValue = decode(&w.pic().query_call(pool, Principal::anonymous(), "forged_proof_guard_status", Encode!().unwrap()).unwrap());
        let price = num(field(field(&g, "settings"), "verify_price"));
        w.check(
            "EH1",
            "the hardening release: the splitter's one proof check (E's bonus note) paid at the pool's price exactly",
            price == HARDENING_PRICE && num(field(&g, "paid_checks")) == 1 && num(field(&g, "cycles_accepted")) == HARDENING_PRICE,
            format!("{g}").chars().take(400).collect::<String>(),
        );
    }

    // EP7 closed.
    let now_ns = w.pic().get_time().as_nanos_since_unix_epoch() as u128;
    let window_open = now_ns < num(field(&campaign(w), "closesAt"));
    let closed = if window_open { w.gov("dao_close_campaign", Encode!().unwrap()).map(|_| ()) } else { Ok(()) };
    w.run(6);
    let back = w.icp_balance(sns, None) - gov_before;
    let left = w.icp_balance(splitter, Some(budget_sub));
    w.check(
        "EP7",
        "closed (by proposal if the window was still open): the two unused seats' budget back to governance exactly (ledger); the budget empty",
        closed.is_ok() && back == 2 * seat_budget && left == 0,
        format!("window open {window_open}; back {back}, left {left}"),
    );
}

/// The hardening release takes `unshield_bps` as nat64 (its fixed-width arguments); the live
/// module takes nat. The schedule set is the same.
#[derive(CandidType)]
struct ProtocolFeeConfigFixed {
    send_fee: u64,
    unshield_bps: u64,
    recipient: Option<ct::Account>,
}
fn upd_fee(w: &World, pool: Principal, admin: Principal, cfg: ct::ProtocolFeeConfig) -> IDLValue {
    let arg = if hardening() {
        let bps = u64::try_from(cfg.unshield_bps.0.clone()).expect("bps");
        candid::encode_one(ProtocolFeeConfigFixed { send_fee: cfg.send_fee, unshield_bps: bps, recipient: cfg.recipient }).unwrap()
    } else {
        candid::encode_one(cfg).unwrap()
    };
    decode(&w.pic().update_call(pool, admin, "set_protocol_fee", arg).unwrap_or_else(|e| panic!("set_protocol_fee: {e:?}")))
}
