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
    /// The private holders' share: each token's part goes to the yield account of the shielded
    /// ledger that holds that token, once the DAO has set one (see `dao_set_yield_account`).
    /// Until then it is kept in the private holders' reserve.
    shieldedBps : Nat;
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
    #Yield; // the private holders' share, to the yield account the DAO set for the token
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
    shielded : Nat;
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

  // ── The deposit campaign ──────────────────────────────────────────────────────────
  //
  // A fixed number of seats. When a seat is taken, the splitter shields its deposit (at least
  // `minDeposit` of ICP) into the pool at once, as the joiner's own note. The pool holds it, and
  // the deposit earns with every other private balance from that moment. After
  // `qualifySeconds` the seat is paid a second note worth `bonus`, from the campaign budget,
  // if the pool never fell below the campaign's floor while the seat was qualifying:
  //
  //   floor = the pool's value when the campaign opened
  //         + floorBps / 10,000 of the deposits of the seats then qualifying
  //
  // The pool's value is measured on the ICP ledger, from the pool account's own history as
  // the NNS ICP index serves it: every transaction of the account from `countsFrom`, in
  // order, with its time. Nothing is sampled. The pool's moves of its own protocol fees to
  // its treasury subaccount are not withdrawals and are added back; every other movement
  // counts. The splitter catches up on that history once a day and again when a seat's
  // qualifying time is up, and judges the seat on every moment of it. A private note's
  // spending cannot be seen, so the bonus rewards what the pool as a whole kept, not one
  // holder.
  //
  // The campaign is judged as if it had opened at `countsFrom`, which may be before the
  // opening: the floor's base is the pool account's balance then, and every shield into the
  // pool of at least `minDeposit` made from then until the opening takes a seat by itself
  // (#Unclaimed), counting from its own ledger block. Its payer claims it, with a bonus note.
  //
  // The budget is sent to the campaign's own subaccount by a treasury proposal; whatever no
  // seat is paid goes back to the SNS treasury once the window has closed and every seat is
  // settled. None of it ever touches the splitter's main account, so the fee books never see it.

  public type CampaignParams = {
    pool : Principal; // the shielded ICP ledger the notes go into
    seats : Nat;
    minDeposit : Nat; // e8s
    bonus : Nat; // e8s, per seat
    qualifySeconds : Nat; // from the deposit landing in the pool to the bonus
    windowSeconds : Nat; // how long seats can be taken, from the opening
    floorBps : Nat; // the share of the qualifying deposits the pool must keep, 0 to 10,000
    /// Kept from a deposit whose note the pool refuses (its proof was checked and failed), and
    /// added to the budget: it covers the cycles the failed check cost the splitter.
    refusedNoteCharge : Nat; // e8s
    excluded : [Principal]; // principals that may not take a seat
    /// The NNS ICP index (qhbym-qaaaa-aaaaa-aaafq-cai), whose ledger must be the splitter's
    /// ICP ledger. The pool account's history is read from it.
    index : Principal;
    /// The pool account's subaccount on the ICP ledger (the account is {pool, this}); the live
    /// pool uses none. Checked at the opening against the pool's own custody figure.
    poolSubaccount : ?Blob;
    /// The moment (ns) the campaign is judged from: the floor's base is the pool account's
    /// balance then, and shields into the pool from then until the opening take a seat.
    /// At most `qualifySeconds` before the opening, and not after it.
    countsFrom : Int;
  };

  /// The pool's value at one moment of its history, against the floor then. `block` is the
  /// ICP ledger block whose transaction brought the value there, or null when the moment is
  /// a seat starting to count (the floor rose; the value did not move).
  public type FloorReading = { at : Int; value : Nat; floor : Nat; seats : Nat; block : ?Nat64 };

  /// A transaction's operation as the NNS ICP index serves it (accounts as hex account
  /// identifiers).
  public type E8s = { e8s : Nat64 };
  public type IndexOperation = {
    #Transfer : { to : Text; fee : E8s; from : Text; amount : E8s; spender : ?Text };
    #Mint : { to : Text; amount : E8s };
    #Burn : { from : Text; amount : E8s; spender : ?Text };
    #Approve : { fee : E8s; from : Text; allowance : E8s; expires_at : ?{ timestamp_nanos : Nat64 }; spender : Text; expected_allowance : ?E8s };
  };

  /// One transaction of the pool account, as the index serves it, reduced to what the floor
  /// needs: its block, its time, its effect on the account's balance (`raw`), and its effect
  /// on the value the floor is held to (`counted`: the same, except a fee sweep counts 0).
  public type HistoryTx = { block : Nat64; at : Int; raw : Int; counted : Int };

  /// When one seat's deposit is counted in the floor and its bonus is at stake: from
  /// `from` (inclusive) to `until` (exclusive), ns.
  public type SeatWindow = { index : Nat; from : Int; until : Int; deposit : Nat };

  /// The pool account's history as far as the splitter has gone through it.
  public type History = {
    account : Text; // the pool account's ICP account identifier, hex
    treasury : Text; // the pool's fee treasury account, hex: a transfer to it is a sweep
    /// The newest transaction gone through (null: none yet, the account had none at the
    /// opening).
    lastBlock : ?Nat64;
    /// The account's balance after lastBlock, as the transactions add up; checked against the
    /// index's own balance at every catch-up.
    raw : Nat;
    /// The value the floor is held to after lastBlock: raw with every sweep since the opening
    /// added back.
    value : Nat;
    /// Every moment up to here (ns) has been judged.
    through : Int;
    transactions : Nat; // gone through since the opening
    below : Nat; // moments found below the floor
    /// The moment closest to the floor (or furthest below it) while any seat counted.
    closest : ?FloorReading;
    syncedAt : Int;
    error : ?Text; // why the last catch-up stopped, if it did
  };

  /// A note the joiner's app built for the pool's `shield`: the deposit proof binds only the
  /// commitment and the value, so the splitter can submit it later on the joiner's behalf.
  public type Note = {
    commitment : Blob;
    ephemeral_key : Blob;
    note_ciphertext : Blob;
    proof_hex : Text;
  };

  /// One ledger transaction of a seat, fixed before its first call so every retry repeats it
  /// exactly and a landed transaction with a lost reply is answered Duplicate.
  public type Tx = { createdAt : Nat64; attempts : Nat };

  /// One `shield` call of a seat. The intent the pool records is keyed by the caller and these
  /// arguments, so the same arguments are repeated until the pool says the token leg had no
  /// effect.
  public type ShieldCall = { createdAt : Nat64; nonce : Blob; attempts : Nat; last : ?Text };

  public type SeatStage = {
    #Pulling; // the joiner's ICP is pulled into the seat's subaccount
    #Approving; // the pool is approved for the deposit note
    #ShieldDeposit;
    #Qualifying; // the deposit is in the pool; until qualifiesAt
    /// A shield into the pool from `countsFrom` until the opening: the deposit is in the pool
    /// and counts from its ledger block, until qualifiesAt; its payer has not claimed it yet.
    #Unclaimed;
    #Funding; // the bonus is moved from the budget into the seat's subaccount
    #ApprovingBonus; // the pool is approved for the bonus note
    #ShieldBonus;
    #Charging : Text; // the refused-note charge goes to the budget, then #Refunding
    #Refunding : Text; // what the seat's subaccount holds goes back to the joiner, in ICP
    #Done; // both notes are in the pool
    #Forfeited : Text; // the deposit is in the pool; the bonus was not paid
    #Refunded : Text;
  };

  public type Seat = {
    index : Nat;
    owner : Account; // pulled from, refunded to
    deposit : Nat64; // e8s, the deposit note's value
    depositNote : Note;
    bonusNote : Note;
    joinedAt : Int;
    qualifiesAt : Int; // 0 until the deposit is in the pool
    pull : Tx;
    approve : Tx;
    funding : Tx;
    approveBonus : Tx;
    shieldDeposit : ShieldCall;
    shieldBonus : ShieldCall;
    charge : ?{ tx : Tx; amount : Nat };
    refund : ?{ tx : Tx; amount : Nat };
    depositShielded : Bool;
    bonusShielded : Bool;
    /// The first moment below the floor while the seat counted.
    breach : ?FloorReading;
    stage : SeatStage;
    /// For a seat a shield made before the opening took: its ICP ledger block and the account
    /// that paid it (hex). Its owner is the seat's own account until the payer claims it.
    earlier : ?{ block : Nat64; from : Text };
  };

  public type Campaign = {
    params : CampaignParams;
    openedAt : Int;
    closesAt : Int;
    /// The pool account's balance on the ICP ledger when the campaign opened, as the index
    /// served it: the base of the floor.
    openValue : Nat;
    history : History;
    /// The final return of the unused budget to the SNS treasury: null until it is due.
    returned : ?{ tx : Tx; amount : Nat; landed : Bool };
  };

  /// A seat as `campaign_status` shows it (the notes themselves are left out).
  public type SeatView = {
    index : Nat;
    owner : Account;
    /// The seat's own account on the ICP ledger, through which its deposit and bonus pass on
    /// their way into the pool.
    account : Account;
    deposit : Nat64;
    joinedAt : Int;
    qualifiesAt : Int;
    stage : SeatStage;
    depositShielded : Bool;
    bonusShielded : Bool;
    breach : ?FloorReading;
    lastShieldOutcome : ?Text;
    earlier : ?{ block : Nat64; from : Text };
  };
};
