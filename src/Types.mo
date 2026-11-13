/// The data model of the fee splitter. Every stable type lives here, so the module hash does
/// not depend on where a package is installed (see build/BUILD.md).
module {

  public type Account = { owner : Principal; subaccount : ?Blob };

  /// Shares in basis points; they must add up to 10,000.
  public type Shares = {
    stakersBps : Nat;
    buybackBps : Nat;
    daoBps : Nat;
    votersBps : Nat;
  };

  /// A shielded ledger whose protocol fees the splitter collects.
  public type FeeLedger = {
    /// The shielded ledger canister (protocol_fee_sweep / protocol_treasury_withdraw).
    zkLedger : Principal;
    /// The token ledger it holds (the ICP ledger, the ckBTC ledger, ...).
    token : Principal;
  };

  public type Config = {
    shares : Shares;
    periodSeconds : Nat;
    /// Cycles: a DAO canister under `cycleFloor` is topped up to `cycleTarget`, spending at
    /// most `maxCyclesIcpPerPeriod` e8s of ICP in one period.
    cycleFloor : Nat;
    cycleTarget : Nat;
    maxCyclesIcpPerPeriod : Nat;
    /// Buy-back: one buy spends between these (e8s of ICP), at a delay between these
    /// (seconds), and never pays more than `maxIcpE8sPerMenes` for one whole MENES.
    buyMinE8s : Nat;
    buyMaxE8s : Nat;
    buyDelayMinSeconds : Nat;
    buyDelayMaxSeconds : Nat;
    maxIcpE8sPerMenes : Nat;
    /// How often open proposals' ballots are read (seconds).
    ballotReadSeconds : Nat;
  };

  /// The canisters the splitter is bound to after genesis. Written once.
  public type Binding = {
    root : Principal;
    governance : Principal;
    ledger : Principal;
    boundAt : Int;
  };

  /// The installation argument. Everything here is visible through getConfig() and fixed
  /// before the SNS exists; after binding only the DAO can change the config and the list.
  public type InitArgs = {
    icpLedger : Principal;
    cmc : Principal;
    /// The NNS SNS-W canister: the splitter binds only to an SNS it lists as deployed.
    snsWasm : Principal;
    menesLedger : Principal;
    menesPool : Principal;
    /// The canister that holds the existing MENES holders' baskets until it hands each one
    /// over. Neurons it still holds earn neither share: a basket earns from the moment it is
    /// handed over.
    holderCanister : Principal;
    ledgers : [FeeLedger];
    config : Config;
  };

  /// A period's steps, in order. Each period walks them once.
  public type Step = {
    #Collect : Nat; // index into the period's ledger list
    #Cycles;
    #Measure;
    #Snapshot;
    #Record;
    #Treasury;
    #Done;
  };

  /// Collection of one ledger: sweep its revenue into its treasury, then withdraw the treasury
  /// to the splitter. The amount and created_at_time are fixed before the first call.
  public type Collect = {
    stage : { #Sweep; #Withdraw };
    plan : ?{ amount : Nat64; createdAt : Nat64 };
    attempts : Nat;
  };

  /// Why value is leaving the splitter. Decides what a settled or failed transfer does.
  public type Purpose = {
    #Claim : { neuron : Text };
    #Treasury; // the DAO share in ICP, to the SNS treasury
    #Reserve : { kind : ReserveKind }; // a reserve moved by a DAO proposal
    #TopUp : { canister : Principal };
  };

  public type ReserveKind = { #Dao; #Buyback };

  /// An outgoing ledger transfer, written before the call so every retry repeats it exactly
  /// and a transfer that landed with its reply lost is answered Duplicate, not paid twice.
  /// `booked` (= amount + fee) is held in the token's in-flight total until it settles.
  public type Out = {
    purpose : Purpose;
    token : Principal;
    to : Account;
    amount : Nat;
    fee : Nat;
    booked : Nat;
    memo : Blob;
    createdAt : Nat64;
    attempts : Nat;
    lastError : ?Text;
    /// The ledger's dedup window closed before the outcome was known. Held in flight until
    /// a DAO proposal says whether it landed.
    ambiguous : Bool;
  };

  public type TopUp = {
    canister : Principal;
    e8s : Nat;
    outKey : Text;
    block : ?Nat; // set when the ICP transfer is known to have landed
    notifyAttempts : Nat; // in the current period
    result : ?Text; // set when this period's attempts are over, either way
    /// The CMC gave a final answer, or nothing can ever notify it (the transfer failed, or
    /// landed with no known block). A top-up that is not final is carried into the next
    /// period and notified again there, until it is.
    final : Bool;
    period : Nat; // the period whose ICP paid for it
  };

  /// One neuron's account in one token.
  public type NeuronAccount = {
    claimable : Nat;
    earned : Nat; // everything ever credited
    claimed : Nat; // everything that left by claims (ledger debits)
    lastPeriod : Nat;
    lastAmount : Nat; // credited in lastPeriod
  };

  public type PeriodTotals = {
    token : Principal;
    shareable : Nat;
    stakers : Nat;
    buyback : Nat;
    dao : Nat;
    voters : Nat;
    stakersRecorded : Nat;
    votersRecorded : Nat;
  };

  public type PeriodRecord = {
    index : Nat;
    startedAt : Int;
    endedAt : Int;
    neurons : Nat; // eligible for the stakers' share
    heldByHolder : Nat; // neurons passed over because the holder canister still held them
    recordInstructions : Nat; // the instructions the share-out message took
    voters : Nat; // neurons that voted
    proposals : Nat; // proposals whose votes this period shared
    proposalsReadBeforeDeadlineOnly : Nat;
    collected : [(Principal, Text)]; // per shielded ledger: what collection did
    topUps : [TopUp];
    totals : [PeriodTotals];
  };

  /// The splitter's own record of a proposal's ballots (governance clears them later).
  public type BallotRecord = {
    deadline : Nat64; // seconds
    lastReadAt : Nat64;
    /// A read was made at or after the deadline: voting is over and nothing more will be read.
    closed : Bool;
    /// The votes are from a read at or after the deadline, so they are final.
    finalRead : Bool;
    votes : [(Text, Nat)]; // neuron id (hex) -> voting power used, yes or no ballots only
    period : ?Nat; // the period that shared these votes
  };

  /// A buy-back in progress. `booked` is held in the ICP in-flight total.
  public type BuyStage = {
    #Approve;
    #Swap;
    #Check; // read the allowance
    #Revoke : { left : Nat; at : Nat64 }; // approve 0, expected_allowance = left; retried as the same transaction
    #Held : Text; // the ledger cannot prove the outcome; waits for dao_resolve_buy
  };

  public type Buy = {
    size : Nat;
    booked : Nat; // size + three ICP fees (the approve, the pool's transfer_from, the revoke)
    approveFee : Nat; // the fee the approve carried
    minOut : Nat;
    createdAt : Nat64;
    expiresAt : Nat64;
    stage : BuyStage;
    swapCalled : Bool; // buyMenes has been called; written before the call
    attempts : Nat;
    reply : ?Text;
  };

  /// A burn in progress: MENES held by the splitter to the MENES minting account.
  public type Burn = {
    amount : Nat;
    to : Account;
    createdAt : Nat64;
    attempts : Nat;
  };

  /// The weights the latest period shared the stakers' part by, as the splitter computed them,
  /// so anyone can recompute every neuron's share.
  public type Snapshot = {
    period : Nat;
    at : Nat64; // seconds: the time voting power was computed for
    minDelay : Nat;
    weights : [(Text, Nat)]; // neuron id (hex) -> voting power
    heldByHolder : [Text]; // neuron ids (hex) the holder canister still held: no share
  };

  public type Reconciliation = {
    token : Principal;
    balance : Nat;
    owed : Nat; // claimable by neurons, with the credits of a period being recorded not yet written
    reserves : Nat; // DAO reserve + buy-back reserve
    inFlight : Nat; // outgoing transfers written but not settled
    /// No transfer of the splitter's moved value while the balance was read, so both sides
    /// describe the same moment.
    consistent : Bool;
    /// The part of inFlight whose ledger outcome is not known yet: the buy in progress, and
    /// transfers already tried but not settled (a rejected call may have landed). That much
    /// may already have left the balance.
    uncertain : Nat;
    holds : Bool; // balance + uncertain >= owed + reserves + inFlight
    unshared : Nat; // balance - (owed + reserves + inFlight), when that is not negative
  };

  public type BuyStats = {
    buys : Nat;
    refused : Nat; // buys the pool refused (price limit, paused, ...): the ICP went back
    icpSpent : Nat; // e8s, fees included
    menesBought : Nat;
    menesBurnt : Nat;
    nextBuyAt : Int;
    lastReply : ?Text;
    held : ?Text; // a buy whose outcome waits for the DAO (dao_resolve_buy); no new buy starts meanwhile
  };
};
