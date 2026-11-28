/// The interfaces the fee splitter calls, transcribed from each canister's Candid. Records
/// carry only the fields the splitter reads; Candid lets a reply carry more.
import T "Types";

module {

  public type Account = T.Account;

  // ── ICRC-1 / ICRC-2 (the ICP ledger, the ckBTC ledger, the MENES ledger) ───────────
  public type TransferArg = {
    from_subaccount : ?Blob;
    to : Account;
    amount : Nat;
    fee : ?Nat;
    memo : ?Blob;
    created_at_time : ?Nat64;
  };
  public type TransferError = {
    #BadFee : { expected_fee : Nat };
    #BadBurn : { min_burn_amount : Nat };
    #InsufficientFunds : { balance : Nat };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };
  public type ApproveArg = {
    from_subaccount : ?Blob;
    spender : Account;
    amount : Nat;
    expected_allowance : ?Nat;
    expires_at : ?Nat64;
    fee : ?Nat;
    memo : ?Blob;
    created_at_time : ?Nat64;
  };
  public type ApproveError = {
    #BadFee : { expected_fee : Nat };
    #InsufficientFunds : { balance : Nat };
    #AllowanceChanged : { current_allowance : Nat };
    #Expired : { ledger_time : Nat64 };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };
  public type TransferFromArg = {
    spender_subaccount : ?Blob;
    from : Account;
    to : Account;
    amount : Nat;
    fee : ?Nat;
    memo : ?Blob;
    created_at_time : ?Nat64;
  };
  public type TransferFromError = {
    #BadFee : { expected_fee : Nat };
    #BadBurn : { min_burn_amount : Nat };
    #InsufficientFunds : { balance : Nat };
    #InsufficientAllowance : { allowance : Nat };
    #TooOld;
    #CreatedInFuture : { ledger_time : Nat64 };
    #Duplicate : { duplicate_of : Nat };
    #TemporarilyUnavailable;
    #GenericError : { error_code : Nat; message : Text };
  };
  public type Ledger = actor {
    icrc1_balance_of : shared query Account -> async Nat;
    icrc1_fee : shared query () -> async Nat;
    icrc1_transfer : shared TransferArg -> async { #Ok : Nat; #Err : TransferError };
    icrc1_minting_account : shared query () -> async ?Account;
    icrc2_approve : shared ApproveArg -> async { #Ok : Nat; #Err : ApproveError };
    icrc2_allowance : shared query { account : Account; spender : Account } -> async { allowance : Nat; expires_at : ?Nat64 };
    icrc2_transfer_from : shared TransferFromArg -> async { #Ok : Nat; #Err : TransferFromError };
  };

  // ── The shielded ledgers (zk_ledger: protocol fee rail) ───────────────────────────
  public type ProtocolFeeStatus = {
    send_fee : Nat;
    unshield_bps : Nat;
    recipient : ?Account;
    revenue : Nat;
    transparent_ledger_fee : Nat;
    treasury : Nat;
  };
  /// What the campaign reads of a pool's protocol fee status: what the pool account holds at
  /// rest (its value and its unswept revenue), and the treasury account its sweeps go to.
  public type PoolCustody = actor {
    protocol_fee_status : shared query () -> async { pool_custody_at_rest : Nat; treasury_account : Account };
  };

  /// The NNS ICP index (rs/ledger_suite/icp/index/index.did): an account's transactions,
  /// newest first, from `start` (exclusive) back; with the account's balance and its oldest
  /// transaction, all from the same state.
  public type IndexTx = { id : Nat64; transaction : { operation : T.IndexOperation; timestamp : ?{ timestamp_nanos : Nat64 } } };
  public type IcpIndex = actor {
    get_account_transactions : shared query { account : Account; start : ?Nat; max_results : Nat } -> async {
      #Ok : { balance : Nat64; transactions : [IndexTx]; oldest_tx_id : ?Nat64 };
      #Err : { message : Text };
    };
    status : shared query () -> async { num_blocks_synced : Nat64 };
    ledger_id : shared query () -> async Principal;
  };
  /// The ICP ledger's own blocks (ledger.did `query_blocks`): only the time of each is read.
  public type IcpBlocks = actor {
    query_blocks : shared query { start : Nat64; length : Nat64 } -> async {
      chain_length : Nat64;
      first_block_index : Nat64;
      blocks : [{ timestamp : { timestamp_nanos : Nat64 } }];
    };
  };

  public type ZkLedger = actor {
    protocol_fee_status : shared query () -> async ProtocolFeeStatus;
    protocol_fee_sweep : shared (Nat64, Nat64) -> async { #ok : Nat; #err : Text };
    protocol_treasury_withdraw : shared (Nat64, Nat64) -> async { #ok : Nat; #err : Text };
    resume_prepaid : shared () -> async { #ok : Nat; #err : Text };
    /// The token ledger this shielded ledger holds; the rest of the record is not read.
    atomicity_status : shared query () -> async { token_ledger : ?Principal };
  };

  /// The shielded ledger's deposit path (zk_ledger `shield` / `resume_shield`), used by the
  /// deposit campaign. The deposit proof's public inputs are the commitment and the value only.
  public type DepositArgs = {
    client_nonce : Blob;
    commitment : Blob;
    created_at_time : Nat64;
    ephemeral_key : Blob;
    from_subaccount : ?Blob;
    note_ciphertext : Blob;
    proof_hex : Text;
    value : Nat64;
    /// The free path's work (the pools' hardening release, ProofGate.mo). The splitter pays for
    /// its proof checks instead, so it always sends null; a pool without the field ignores it.
    work : ?Blob;
  };
  public type MutationResult = { outcome : Text; verifier_outcome : Text; pool_value : Nat };
  public type ShieldedPool = actor {
    shield : shared DepositArgs -> async MutationResult;
    resume_shield : shared () -> async MutationResult;
    get_note_shape : shared query () -> async ?{ ephemeral_key_len : Nat; note_ciphertext_len : Nat };
    /// The pool's own status; the splitter reads only the value it holds for its notes.
    status : shared query () -> async { pool_value : Nat };
    /// The price, in cycles, of one paid proof check (the hardening release). The release
    /// before it answers this method too, with no `settings` (its guard is a cool-down and
    /// does not charge): the field is optional here so that reply decodes, as null.
    forged_proof_guard_status : shared query () -> async { settings : ?{ verify_price : Nat64 } };
  };

  /// The account a shielded ledger folds into its holders' backing (the private holders' share
  /// is paid there). A ledger that does not answer it cannot be set as a yield destination.
  public type YieldPool = actor {
    yield_account : shared query () -> async Account;
  };

  // ── Management canister ───────────────────────────────────────────────────────────
  public type CanisterInfo = {
    total_num_changes : Nat64;
    module_hash : ?Blob;
    controllers : [Principal];
  };
  public type Management = actor {
    canister_info : shared { canister_id : Principal; num_requested_changes : ?Nat64 } -> async CanisterInfo;
    raw_rand : shared () -> async Blob;
  };

  // ── SNS root ──────────────────────────────────────────────────────────────────────
  public type ListSnsCanistersResponse = {
    root : ?Principal;
    swap : ?Principal;
    ledger : ?Principal;
    index : ?Principal;
    governance : ?Principal;
    dapps : [Principal];
    archives : [Principal];
  };
  public type CanisterSummary = {
    status : ?{ cycles : Nat };
    canister_id : ?Principal;
  };
  public type SnsCanistersSummary = {
    root : ?CanisterSummary;
    swap : ?CanisterSummary;
    ledger : ?CanisterSummary;
    index : ?CanisterSummary;
    governance : ?CanisterSummary;
    dapps : [CanisterSummary];
    archives : [CanisterSummary];
  };
  public type SnsRoot = actor {
    list_sns_canisters : shared query {} -> async ListSnsCanistersResponse;
    get_sns_canisters_summary : shared { update_canister_list : ?Bool } -> async SnsCanistersSummary;
  };

  // ── NNS SNS-W: the SNSes the NNS has deployed ─────────────────────────────────────
  public type DeployedSns = {
    root_canister_id : ?Principal;
    governance_canister_id : ?Principal;
    ledger_canister_id : ?Principal;
  };
  public type SnsWasm = actor {
    list_deployed_snses : shared query {} -> async { instances : [DeployedSns] };
  };

  // ── SNS governance ────────────────────────────────────────────────────────────────
  public type NeuronId = { id : Blob };
  public type NeuronPermission = { principal : ?Principal; permission_type : [Int32] };
  public type DissolveState = {
    #DissolveDelaySeconds : Nat64;
    #WhenDissolvedTimestampSeconds : Nat64;
  };
  public type Neuron = {
    id : ?NeuronId;
    staked_maturity_e8s_equivalent : ?Nat64;
    permissions : [NeuronPermission];
    cached_neuron_stake_e8s : Nat64;
    aging_since_timestamp_seconds : Nat64;
    dissolve_state : ?DissolveState;
    voting_power_percentage_multiplier : Nat64;
    neuron_fees_e8s : Nat64;
  };
  public type NervousSystemParameters = {
    neuron_minimum_dissolve_delay_to_vote_seconds : ?Nat64;
    max_dissolve_delay_seconds : ?Nat64;
    max_neuron_age_for_age_bonus : ?Nat64;
    max_dissolve_delay_bonus_percentage : ?Nat64;
    max_age_bonus_percentage : ?Nat64;
  };
  public type GovernanceError = { error_message : Text; error_type : Int32 };
  public type GetNeuronResponse = { result : ?{ #Error : GovernanceError; #Neuron : Neuron } };
  public type ProposalId = { id : Nat64 };
  public type Ballot = { vote : Int32; cast_timestamp_seconds : Nat64; voting_power : Nat64 };
  public type WaitForQuietState = { current_deadline_timestamp_seconds : Nat64 };
  public type ProposalData = {
    id : ?ProposalId;
    ballots : [(Text, Ballot)];
    proposal_creation_timestamp_seconds : Nat64;
    initial_voting_period_seconds : Nat64;
    wait_for_quiet_state : ?WaitForQuietState;
    decided_timestamp_seconds : Nat64;
  };
  public type ListProposals = {
    include_reward_status : [Int32];
    before_proposal : ?ProposalId;
    limit : Nat32;
    exclude_type : [Nat64];
    include_status : [Int32];
  };
  public type GetProposalResponse = { result : ?{ #Error : GovernanceError; #Proposal : ProposalData } };
  public type SnsGovernance = actor {
    list_neurons : shared query { of_principal : ?Principal; limit : Nat32; start_page_at : ?NeuronId } -> async { neurons : [Neuron] };
    get_neuron : shared query { neuron_id : ?NeuronId } -> async GetNeuronResponse;
    get_nervous_system_parameters : shared query Null -> async NervousSystemParameters;
    list_proposals : shared query ListProposals -> async { proposals : [ProposalData] };
    get_proposal : shared query { proposal_id : ?ProposalId } -> async GetProposalResponse;
    get_mode : shared query {} -> async { mode : ?Int32 };
  };

  // ── Cycles minting canister ───────────────────────────────────────────────────────
  public type NotifyError = {
    #Refunded : { reason : Text; block_index : ?Nat64 };
    #Processing;
    #TransactionTooOld : Nat64;
    #InvalidTransaction : Text;
    #Other : { error_code : Nat64; error_message : Text };
  };
  public type Cmc = actor {
    notify_top_up : shared { block_index : Nat64; canister_id : Principal } -> async { #Ok : Nat; #Err : NotifyError };
    get_icp_xdr_conversion_rate : shared query () -> async {
      data : { timestamp_seconds : Nat64; xdr_permyriad_per_icp : Nat64 };
    };
  };

  // ── The MENES/ICP pool ────────────────────────────────────────────────────────────
  public type SwapResult = {
    amountIn : Nat;
    amountOut : Nat;
    fee : Nat;
    direction : { #BuyMenes; #SellMenes };
    priceAfterMicroUsd : Nat;
  };
  public type MenesPool = actor {
    buyMenes : shared (Nat, Nat) -> async { #ok : SwapResult; #err : Text };
  };
};
