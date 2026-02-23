# DESIGN.md — Token.sol Complete Design Reference

> **Contract**: `Token` · **Solidity**: `0.7.0` · **Network**: Hardhat local (chainId `5777`)
> **Symbol**: `TEST` · **Name**: `Test token` · **Decimals**: `18`

---

## Table of Contents

1. [Business Purpose](#1-business-purpose)
2. [What is ERC-20?](#2-what-is-erc-20)
3. [Contract Architecture](#3-contract-architecture)
4. [State Variables & Data Structures](#4-state-variables--data-structures)
5. [Operations Reference](#5-operations-reference)
6. [The Dividend Concept — Deep Dive](#6-the-dividend-concept--deep-dive)
7. [Holder Tracking — Swap-and-Pop Pattern](#7-holder-tracking--swap-and-pop-pattern)
8. [End-to-End Flow Diagrams](#8-end-to-end-flow-diagrams)
9. [Sample Values Walkthrough](#9-sample-values-walkthrough)
10. [Security Best Practices Applied](#10-security-best-practices-applied)
11. [Gas Optimisation Best Practices Applied](#11-gas-optimisation-best-practices-applied)
12. [Testing Locally — Manual Guide](#12-testing-locally--manual-guide)
13. [Method Quick Reference](#13-method-quick-reference)

---

## 1. Business Purpose

`Token.sol` is a **Wrapped-ETH ERC-20 token** with a built-in **proportional dividend distribution system**.

### Real-world analogy

Think of it like a **dividend-paying share certificate backed by real ETH**:

| Analogy (Traditional Finance) | In This Contract |
|---|---|
| You buy shares in a company | You send ETH → you receive TEST tokens at 1:1 (1 wei ETH = 1 wei of TEST) |
| The company pays a cash dividend to all shareholders | Anyone calls `recordDividend()` with ETH → split across all TEST holders proportionally |
| You redeem your shares for cash | You call `burn()` → your TEST tokens are destroyed and ETH returned |
| You collect your dividend cheque | You call `withdrawDividend()` → your accrued ETH dividend arrives at your wallet |

### Core Business Rules

1. **1:1 ETH Peg** — Every TEST token is backed by exactly 1 wei of ETH held inside the contract.
2. **Proportional Distribution** — Each holder receives `(their balance / total supply) × dividend amount`.
3. **Snapshot-at-distribution** — Only current holders at the exact moment `recordDividend()` is called receive a share.
4. **Entitlement survives burns** — Unclaimed dividends remain accessible even after you burn your tokens.
5. **Zero-balance exclusion** — Addresses holding 0 tokens are never tracked, keeping the holder list lean.

---

## 2. What is ERC-20?

ERC-20 is the standard interface for **fungible tokens** on Ethereum. Any wallet, DEX, or explorer can interact with any ERC-20 token using the same interface.

### Core ERC-20 concepts

| Name | Description |
|---|---|
| `balanceOf` | Mapping — how many tokens each address holds |
| `totalSupply` | The total number of tokens in existence |
| `transfer` | Directly move tokens from sender to recipient |
| `approve` | Authorise a third-party `spender` to move tokens on your behalf |
| `transferFrom` | The spender moves tokens up to the approved `allowance` |
| `allowance` | Read the remaining spend limit for a given owner/spender pair |
| `Transfer` event | Emitted on every balance change (required by EIP-20) |
| `Approval` event | Emitted every time an allowance is set (required by EIP-20) |

---

## 3. Contract Architecture

### Inheritance & Interface layout

```
┌────────────────────────────────────────────────────────────┐
│                       Token.sol                            │
│                                                            │
│  implements ──► IERC20           (standard ERC-20 ops)     │
│  implements ──► IMintableToken   (ETH ↔ Token bridge)      │
│  implements ──► IDividends       (dividend system)         │
│  uses       ──► SafeMath         (overflow-safe uint256)   │
└────────────────────────────────────────────────────────────┘
```

### Interface responsibilities

| Interface | File | What it defines |
|---|---|---|
| `IERC20` | `IERC20.sol` | `transfer`, `approve`, `transferFrom`, `allowance` |
| `IMintableToken` | `IMintableToken.sol` | `mint()`, `burn()` |
| `IDividends` | `IDividends.sol` | `recordDividend`, `withdrawDividend`, `getWithdrawableDividend`, holder queries |
| `SafeMath` | `SafeMath.sol` | Solidity 0.7 has no native overflow protection — `add`, `sub`, `mul`, `div` wrappers |

### File structure

```
contracts/
  ├── Token.sol          ← Main implementation (this contract)
  ├── IERC20.sol         ← ERC-20 standard interface
  ├── IMintableToken.sol ← Mint/burn interface
  ├── IDividends.sol     ← Dividend distribution interface
  └── SafeMath.sol       ← Safe arithmetic library
test/
  └── token.test.js      ← 11 automated test cases
hardhat.config.cjs       ← Network & Solidity configuration
```

---

## 4. State Variables & Data Structures

```solidity
// ── ERC-20 Standard (locked — DO NOT EDIT) ────────────────
uint256 public totalSupply;               // Total TEST tokens in circulation
uint256 public decimals = 18;             // 18 decimal places (ERC-20 standard)
string  public name     = "Test token";
string  public symbol   = "TEST";
mapping(address => uint256) public balanceOf;  // tokens per address

// ── ERC-20 Allowances ──────────────────────────────────────
mapping(address => mapping(address => uint256)) private _allowances;
// owner → spender → approved spend limit

// ── Holder Tracking (Swap-and-Pop) ────────────────────────
address[] private _holders;                    // live list of non-zero balance addresses
mapping(address => uint256) private _holderIndex; // address → 1-based position in _holders

// ── Dividend Ledger ────────────────────────────────────────
mapping(address => uint256) private _dividends;   // unclaimed ETH (wei) per address
```

### Memory layout visualised

```
_holders (0-indexed array, but contract uses 1-based logic):
  [0] = Alice   →  _holderIndex[Alice] = 1
  [1] = Bob     →  _holderIndex[Bob]   = 2
  [2] = Carol   →  _holderIndex[Carol] = 3

balanceOf:
  Alice  → 500 wei
  Bob    → 300 wei
  Carol  → 200 wei
  totalSupply = 1000 wei

_dividends (unclaimed):
  Alice  → 0
  Bob    → 150   ← accrued from a past recordDividend() event
  Carol  → 0
```

> **Why 1-based indexing?** The default value of an unset mapping entry in Solidity is `0`.
> By starting indexes at `1`, we use `_holderIndex[addr] == 0` as a reliable sentinel meaning "not in the list".

---

## 5. Operations Reference

### 5.1 `mint()` — payable

| | |
|---|---|
| **Who calls it** | Any user |
| **Input** | `msg.value` — ETH to deposit (must be > 0) |
| **Effect** | Mints exactly `msg.value` TEST tokens to the caller |
| **Reverts if** | `msg.value == 0` |
| **Events emitted** | `Transfer(address(0), msg.sender, msg.value)` |

```
User ──[sends N wei ETH]──► mint()
                               balanceOf[sender] += N
                               totalSupply += N
                               _addHolder(sender, newBalance)   ← only if new holder
                               emit Transfer(address(0), sender, N)
```

---

### 5.2 `burn(address payable dest)` — non-payable

| | |
|---|---|
| **Who calls it** | Any token holder |
| **Input** | `dest` — ETH destination address (can be caller's own) |
| **Effect** | Destroys ALL of caller's tokens and sends equivalent ETH to `dest` |
| **Reverts if** | caller has 0 tokens · `dest == address(0)` · ETH transfer fails |
| **Events emitted** | `Transfer(msg.sender, address(0), amount)` |

> ⚠️ Dividend balances are **never cleared on burn** — you can still `withdrawDividend` after burning all tokens.

---

### 5.3 `transfer(address to, uint256 value)` — ERC-20

| | |
|---|---|
| **Who calls it** | Token holder |
| **Effect** | Moves `value` tokens from `msg.sender` to `to` |
| **Reverts if** | `balanceOf[sender] < value` (via SafeMath `.sub()`) · `to == address(0)` |
| **Events emitted** | `Transfer(msg.sender, to, value)` |

Holder list is updated automatically: if sender balance hits 0 → removed; if `to` is new → added.

---

### 5.4 `approve(address spender, uint256 value)` — ERC-20

| | |
|---|---|
| **Who calls it** | Token owner |
| **Effect** | Sets `_allowances[msg.sender][spender] = value` (replaces, not cumulative) |
| **Events emitted** | `Approval(msg.sender, spender, value)` |

> Setting `value = type(uint256).max` grants infinite approval — allowance is never decremented on spend.

---

### 5.5 `transferFrom(address from, address to, uint256 value)` — ERC-20

| | |
|---|---|
| **Who calls it** | An approved spender |
| **Effect** | Moves tokens on behalf of `from`, deducting from `_allowances[from][msg.sender]` |
| **Reverts if** | `balanceOf[from] < value` · allowance insufficient · `to == address(0)` |
| **Events emitted** | `Transfer(from, to, value)` · `Approval(from, spender, newAllowance)` (if not infinite) |

---

### 5.6 `recordDividend()` — payable

| | |
|---|---|
| **Who calls it** | Anyone (a company, DAO, protocol, or any external account) |
| **Input** | `msg.value` — total ETH to distribute |
| **Effect** | Iterates all current holders, credits proportional share to `_dividends[holder]` |
| **Reverts if** | `msg.value == 0` · `_holders` is empty |
| **Gas note** | **O(n)** — gas grows linearly with holder count |

```solidity
// Core formula per holder H:
share_H = msg.value × balanceOf[H] / totalSupply
_dividends[H] += share_H
```

---

### 5.7 `withdrawDividend(address payable dest)` — non-payable

| | |
|---|---|
| **Who calls it** | Any address with `_dividends[caller] > 0` |
| **Effect** | Clears caller's dividend balance and sends the ETH to `dest` |
| **Reverts if** | `_dividends[msg.sender] == 0` · ETH transfer fails |

---

### 5.8 Query functions (view — free gas)

| Function | Returns |
|---|---|
| `getWithdrawableDividend(payee)` | Unclaimed dividend balance for `payee` in wei |
| `getNumTokenHolders()` | Count of addresses holding > 0 tokens |
| `getTokenHolder(index)` | Holder address at **1-based** `index`; returns `address(0)` if out of bounds |
| `allowance(owner, spender)` | Remaining approved spend limit |

---

## 6. The Dividend Concept — Deep Dive

### What is a dividend?

In traditional finance, a dividend is a portion of profits paid out to all shareholders proportionally. Here, **any ETH sent to `recordDividend()`** is the "profit", and TEST token holders are the "shareholders".

### The mathematics

| Variable | Meaning |
|---|---|
| `D` | Total dividend in wei (`msg.value`) |
| `B_H` | `balanceOf[H]` — holder's token balance |
| `S` | `totalSupply` |

```
share_H = (D × B_H) / S
```

**Worked example** — D = 1000 wei, total supply = 100 tokens:

| Holder | Balance | Formula | Share |
|---|---|---|---|
| Alice | 50 | (1000 × 50) / 100 | **500 wei** |
| Bob | 30 | (1000 × 30) / 100 | **300 wei** |
| Carol | 20 | (1000 × 20) / 100 | **200 wei** |
| **Total** | **100** | | **1000 wei** ✓ |

### Accumulation across multiple dividend events

Dividends are **additive** — each new `recordDividend()` adds to whatever is already in `_dividends[holder]`.

```
Event 1 → Alice gets 500  →  _dividends[Alice] = 500
Event 2 → Alice gets 250  →  _dividends[Alice] = 750   (accumulated)

Alice can withdraw all 750 in one call, or withdraw after each event.
```

### Key invariants

| Rule | Why it matters |
|---|---|
| `_dividends` is independent of `balanceOf` | Burning tokens never wipes out earned dividends |
| Only holders at snapshot time earn | Buying tokens *after* `recordDividend()` gives no retroactive share |
| Withdraw zeroes the balance | Prevents double-claiming |
| Division is integer floor | Dust (rounding losses) stays in the contract; no ETH leaks out |

---

## 7. Holder Tracking — Swap-and-Pop Pattern

### The problem

`recordDividend()` must iterate every holder. We cannot loop over all Ethereum addresses, so we keep an explicit list. But removing from a plain array requires shifting all elements — **O(n) gas**, which becomes prohibitively expensive.

### The solution: Swap-and-Pop O(1) removal

We maintain two parallel structures:
- `_holders[]` — the compact array of holder addresses
- `_holderIndex` — a mapping from address → 1-based position in the array

```mermaid
graph TD
    A[Remove Holder X] --> B{Is X the last element?}
    B -- Yes --> E[Pop the last element]
    B -- No --> C[Swap X with the Last Element]
    C --> D[Update last element's index to X's old slot]
    D --> E
    E --> F[Delete X's index mapping entry]
```

**Step-by-step example** — Remove Carol from `[Alice, Bob, Carol, Dave]`:

```
State:  _holders = [Alice, Bob, Carol, Dave]
        _holderIndex: Alice=1, Bob=2, Carol=3, Dave=4

Step 1: Carol is at index 3. Last element is Dave at index 4.
Step 2: Copy Dave into Carol's slot:
          _holders[2] = Dave
          _holderIndex[Dave] = 3
Step 3: Pop last:
          _holders.pop()  →  [Alice, Bob, Dave]
Step 4: Delete Carol's mapping:
          delete _holderIndex[Carol]

Result: [Alice, Bob, Dave]  with  Alice=1, Bob=2, Dave=3
        Zero shifting. Constant gas.
```

### When holders are added / removed

| Operation | `_addHolder` triggered | `_removeHolder` triggered |
|---|---|---|
| `mint()` | ✅ sender gains tokens | — |
| `burn()` | — | ✅ sender's balance reaches 0 |
| `transfer()` | ✅ on `to` (if new) | ✅ on `from` (only if balance hits 0) |
| `transferFrom()` | ✅ on `to` (if new) | ✅ on `from` (only if balance hits 0) |

**Guard conditions (prevents double-add / double-remove):**
- `_addHolder`: only executes if `newBalance > 0` AND `_holderIndex[account] == 0`
- `_removeHolder`: only executes if `_holderIndex[account] != 0`

---

## 8. End-to-End Flow Diagrams

### 8.1 Mint & Burn (Wrapped ETH lifecycle)

```mermaid
sequenceDiagram
    participant User
    participant Contract
    participant ETH_Vault

    Note over User, ETH_Vault: Minting — ETH in, tokens out
    User->>Contract: mint() + N wei ETH
    Contract->>Contract: balanceOf[User] += N
    Contract->>Contract: totalSupply += N
    Contract->>Contract: _addHolder(User, newBalance)
    Contract->>Contract: emit Transfer(address(0), User, N)

    Note over User, ETH_Vault: Burning — tokens in, ETH out
    User->>Contract: burn(dest)
    Contract->>Contract: amount = balanceOf[User]
    Contract->>Contract: balanceOf[User] = 0
    Contract->>Contract: totalSupply -= amount
    Contract->>Contract: _removeHolder(User)
    Contract->>Contract: emit Transfer(User, address(0), amount)
    Contract->>User: dest.call{value: amount}  →  ETH arrives at dest
```

### 8.2 Dividend Lifecycle

```
┌──────────────┐    recordDividend({ value: 1000 })    ┌────────────────────┐
│  Distributor │ ─────────────────────────────────────► │   Token Contract   │
└──────────────┘                                        │                    │
                                                        │  Cache supply in   │
                                                        │  memory (gas save) │
                                                        │                    │
                                                        │  for each holder:  │
                                                        │    share = 1000 ×  │
                                                        │    balance/supply  │
                                                        │  _dividends[H]+=sh │
                                                        └─────────┬──────────┘
                                                                  │ (dividends accumulate)
                          ┌───────────────────────────┐           │
                          │  withdrawDividend(dest)   │ ◄─────────┘
                          └───────────────────────────┘
                                        │
                          _dividends[caller] = 0   ← zeroed FIRST (re-entrancy guard)
                                        │
                          dest.call{value: amount}  →  ETH arrives at dest
```

### 8.3 Transfer + Holder List Update

```
Alice (50 tokens)  ──[transfer(Dave, 50)]──►  Token Contract
                                                    │
                                    senderBalance = balanceOf[Alice]  (cached)
                                    balanceOf[Alice] = senderBalance.sub(50)  → 0
                                    balanceOf[Dave]  += 50
                                    balanceOf[Alice] == 0 → _removeHolder(Alice)
                                                           → _addHolder(Dave, 50)
                                    emit Transfer(Alice, Dave, 50)
```

---

## 9. Sample Values Walkthrough

> All values in **wei** for simplicity. In production, users deal with 18-decimal ETH amounts.

### Full scenario: 3 holders, 2 dividend events, 1 withdrawal, 1 burn

```
── Initial State ─────────────────────────────────────────────────
totalSupply = 0,  _holders = []

── Step 1: Alice mints 50 ────────────────────────────────────────
  mint({ value: 50 })  from Alice
  balanceOf[Alice] = 50   totalSupply = 50   _holders = [Alice]

── Step 2: Bob mints 50 ──────────────────────────────────────────
  mint({ value: 50 })  from Bob
  balanceOf[Bob] = 50   totalSupply = 100   _holders = [Alice, Bob]

── Step 3: Alice transfers 25 to Carol ───────────────────────────
  transfer(Carol, 25)  from Alice
  balanceOf[Alice] = 25   balanceOf[Carol] = 25   totalSupply = 100
  _holders = [Alice, Bob, Carol]   (Carol added; Alice stays — balance still > 0)

── Step 4: Dividend Event #1 — 1000 wei distributed ─────────────
  recordDividend({ value: 1000 })
    Alice share = 1000 × 25/100 = 250  →  _dividends[Alice] = 250
    Bob   share = 1000 × 50/100 = 500  →  _dividends[Bob]   = 500
    Carol share = 1000 × 25/100 = 250  →  _dividends[Carol] = 250

── Step 5: Bob withdraws his dividend ────────────────────────────
  withdrawDividend(Bob)  from Bob
  _dividends[Bob] = 0
  Bob receives: 500 wei ETH

── Step 6: Alice burns all her tokens ────────────────────────────
  burn(Alice)  from Alice
  amount = 25   balanceOf[Alice] = 0   totalSupply = 75
  _holders: Alice swapped with last (Carol), then popped → [Carol, Bob]
  Alice receives: 25 wei ETH (her 1:1 peg back)
  _dividends[Alice] = 250  ← UNTOUCHED. Burn never clears dividends.

── Step 7: Dividend Event #2 — 90 wei distributed ───────────────
  (holders: Bob=50, Carol=25 — totalSupply=75)
  Bob   share = 90 × 50/75 = 60  →  _dividends[Bob]   = 0 + 60 = 60
  Carol share = 90 × 25/75 = 30  →  _dividends[Carol] = 250 + 30 = 280
  Alice is NOT a holder → _dividends[Alice] stays at 250

── Final Withdrawable Dividends ──────────────────────────────────
  Alice  →  250  (Event #1 only; still claimable even after burning)
  Bob    →  60   (withdrew 500 in Step 5; earned 60 in Event #2)
  Carol  →  280  (250 from Event #1 + 30 from Event #2)
```

---

## 10. Security Best Practices Applied

### ✅ S-1 — Re-entrancy Prevention (`withdrawDividend`, `burn`)

**Pattern**: State is zeroed **before** the external ETH call.

```solidity
// withdrawDividend()
_dividends[msg.sender] = 0;          // ← zero FIRST
(bool success, ) = dest.call{value: amount}("");  // ← then send
require(success, "ETH transfer failed");
```

If a malicious contract's `receive()` tries to re-enter `withdrawDividend`, the balance is already 0 — the re-entrant call reverts harmlessly.

---

### ✅ S-2 — `.call{value}()` instead of `.transfer()` (`burn`, `withdrawDividend`)

**Problem**: `.transfer()` hard-codes a 2300 gas stipend. Any contract wallet (Gnosis Safe, EIP-4337 Account Abstraction) with logic in its `receive()` function will **permanently revert**.

```solidity
// ❌ Old — breaks contract wallets
dest.transfer(amount);

// ✅ New — forwards all available gas, handles any recipient
(bool success, ) = dest.call{value: amount}("");
require(success, "ETH transfer failed");
```

---

### ✅ S-3 — Zero-address guards on all ETH-moving functions

```solidity
require(to   != address(0), "Transfer to zero address");   // transfer / transferFrom
require(dest != address(0), "Burn to zero address");       // burn
```

Without this: tokens are permanently destroyed, and `address(0)` silently accumulates dividends — locking ETH forever.

---

### ✅ S-4 — ETH locked prevention in `recordDividend`

```solidity
require(_holders.length > 0, "No token holders");
```

Without this: if called when no one holds tokens, the ETH is trapped in the contract with no mechanism to recover it.

---

### ✅ S-5 — SafeMath for all arithmetic (Solidity 0.7.0)

Solidity 0.7 does **not** have built-in overflow/underflow protection. Every arithmetic operation uses SafeMath with a custom error message:

```solidity
balanceOf[msg.sender] = senderBalance.sub(value, "Insufficient balance");
_allowances[from][msg.sender] = currentAllow.sub(value, "Insufficient allowance");
balanceOf[from] = fromBalance.sub(value, "Insufficient balance");
```

The `.sub(value, reason)` overload preserves the descriptive error message while guaranteeing safe arithmetic.

---

### ✅ S-6 — ERC-20 Events (`Transfer`, `Approval`)

All balance changes and allowance changes emit the required events:

| Event | Emitted in |
|---|---|
| `Transfer(address(0), to, amount)` | `mint()` — minting convention |
| `Transfer(from, address(0), amount)` | `burn()` — burning convention |
| `Transfer(from, to, value)` | `transfer()`, `transferFrom()` |
| `Approval(owner, spender, value)` | `approve()`, `transferFrom()` |

Without events, MetaMask, Etherscan, and DEXes are completely blind to token movements.

---

### ✅ S-7 — Infinite Approval Pattern (`transferFrom`)

```solidity
if (currentAllow != type(uint256).max) {
    uint256 newAllow = currentAllow.sub(value, "Insufficient allowance");
    _allowances[from][msg.sender] = newAllow;
    emit Approval(from, msg.sender, newAllow);
}
```

`uint256.max` approval means "unlimited" — the allowance is never deducted. This is the pattern used by USDC, WETH, and Uniswap's Permit2 system.

---

### ✅ S-8 — Dividend entitlement independent of token balance

`_dividends` is a separate mapping from `balanceOf`. `burn()` never clears `_dividends[msg.sender]`. This ensures:
- A holder who earned a dividend and then burned their tokens can still withdraw.
- Future dividend events correctly exclude them (they're off the `_holders` list).

---

## 11. Gas Optimisation Best Practices Applied

### ⚡ G-1 — Cache storage reads in memory before use

Every SLOAD (reading a `storage` variable) costs **2100 gas**. In hot paths we cache once and reuse:

```solidity
// transfer() — 1 SLOAD instead of 2
uint256 senderBalance = balanceOf[msg.sender];
balanceOf[msg.sender] = senderBalance.sub(value, "Insufficient balance");

// transferFrom() — saves 2 SLOADs (balance + allowance)
uint256 fromBalance  = balanceOf[from];
uint256 currentAllow = _allowances[from][msg.sender];

// recordDividend() — saves 2 SLOADs per loop iteration
uint256 len    = _holders.length;
uint256 supply = totalSupply;
```

**Savings**: ~2100–4200 gas per call on the hottest paths.

---

### ⚡ G-2 — Skip SSTORE in `recordDividend` when share is zero

An SSTORE (writing to `storage`) costs **20,000 gas** for a non-zero write. If a holder's share rounds down to 0 (dust), we skip the write entirely:

```solidity
if (share > 0) {
    _dividends[holder] = _dividends[holder].add(share);
}
```

**Saves**: 20,000 gas per dust-holding address in the distribution loop.

---

### ⚡ G-3 — Conditional `_removeHolder` call (no wasted call)

The original code always called `_removeHolder`, which then re-read `balanceOf` from storage. Now callers only invoke it when the balance is already confirmed to be 0:

```solidity
// Only call _removeHolder when we know balance is zero
if (balanceOf[msg.sender] == 0) {
    _removeHolder(msg.sender);
}
```

**Savings**: Eliminates an unnecessary function call + SLOAD when the sender still has a balance.

---

### ⚡ G-4 — Pass new balance to `_addHolder` (avoids re-read)

`_addHolder` originally re-read `balanceOf[account]` from storage. Now the caller computes it once and passes it in:

```solidity
// mint()
uint256 newBalance    = balanceOf[msg.sender].add(msg.value);
balanceOf[msg.sender] = newBalance;
_addHolder(msg.sender, newBalance);   // ← no re-read needed inside _addHolder
```

**Savings**: 1 SLOAD (~2100 gas) saved on every `mint`, `transfer`, and `transferFrom`.

---

### ⚡ G-5 — Compute `newAllow` once, reuse for write and event (`transferFrom`)

```solidity
// ❌ Old — computes currentAllow - value twice
_allowances[from][msg.sender] = currentAllow - value;
emit Approval(from, msg.sender, currentAllow - value);   // computed again

// ✅ New — computed once, stored in memory, reused
uint256 newAllow = currentAllow.sub(value, "Insufficient allowance");
_allowances[from][msg.sender] = newAllow;
emit Approval(from, msg.sender, newAllow);
```

---

### ⚡ G-6 — Swap-and-Pop: O(1) holder removal

see [Section 7](#7-holder-tracking--swap-and-pop-pattern). This avoids O(n) array shifting on every transfer that zeroes out a sender's balance.

---

### ⚡ G-7 — Compact holder list (no zero-balance entries)

`_holders` only contains addresses with `balanceOf > 0`. This directly minimises the gas cost of `recordDividend()`'s loop — the fewer entries, the cheaper each dividend distribution.

---

## 12. Testing Locally — Manual Guide

### Prerequisites

```bash
# Terminal 1 — start the local blockchain (keep running)
npx hardhat node
# Starts at http://127.0.0.1:8545 with 20 pre-funded accounts (10,000 ETH each)

# Terminal 2 — run all 11 automated tests
npx hardhat test --network hardhat

# Terminal 2 — open interactive REPL against the running node
npx hardhat console --network test
```

### Step-by-step console session

```javascript
// ── IMPORTANT: always do this first in the console ──────────
const accounts = await web3.eth.getAccounts()
// accounts[0] = Alice, [1] = Bob, [2] = Carol, [9] = recipient wallet

// ── Deploy ───────────────────────────────────────────────────
const Token = artifacts.require("Token")
const token = await Token.new()
console.log("Token at:", token.address)

// ── Mint ─────────────────────────────────────────────────────
await token.mint({ from: accounts[0], value: "50" })   // Alice: 50 tokens
await token.mint({ from: accounts[1], value: "50" })   // Bob:   50 tokens

await token.totalSupply().then(s =>  console.log("Supply:", s.toString()))  // 100
await token.getNumTokenHolders().then(n => console.log("Holders:", n.toString()))  // 2

// ── Transfer ─────────────────────────────────────────────────
await token.transfer(accounts[2], 25, { from: accounts[0] })  // Alice → Carol: 25
await token.getNumTokenHolders().then(n => console.log("Holders:", n.toString()))  // 3

// ── Record Dividend ──────────────────────────────────────────
await token.recordDividend({ from: accounts[5], value: "1000" })
await token.getWithdrawableDividend(accounts[0]).then(d => console.log("Alice div:", d.toString()))  // 250
await token.getWithdrawableDividend(accounts[1]).then(d => console.log("Bob div:",   d.toString()))  // 500
await token.getWithdrawableDividend(accounts[2]).then(d => console.log("Carol div:", d.toString()))  // 250

// ── Withdraw Dividend ────────────────────────────────────────
const before = await web3.eth.getBalance(accounts[9])
await token.withdrawDividend(accounts[9], { from: accounts[1] })  // Bob withdraws to [9]
const after  = await web3.eth.getBalance(accounts[9])
console.log("Bob received:", (BigInt(after) - BigInt(before)).toString())  // 500

// ── Burn ─────────────────────────────────────────────────────
await token.burn(accounts[9], { from: accounts[0] })   // Alice burns, ETH → accounts[9]
await token.getWithdrawableDividend(accounts[0]).then(d => console.log("Alice div:", d.toString()))
// → 250  (still claimable even after burning all tokens!)

// ── Approve + transferFrom ───────────────────────────────────
await token.mint({ from: accounts[0], value: "100" })       // Alice re-mints
await token.approve(accounts[1], type(uint256).max.toString(), { from: accounts[0] })  // infinite
await token.transferFrom(accounts[0], accounts[2], 50, { from: accounts[1] })
await token.allowance(accounts[0], accounts[1]).then(a => console.log("Allowance:", a.toString()))
// → still max (infinite approval — never decremented)
```

### Quick revert testing

```javascript
// mint with no ETH → revert
token.mint({ value: "0" }).catch(e => console.log(e.message))

// recordDividend with no ETH → revert
token.recordDividend({ value: "0" }).catch(e => console.log(e.message))

// burn with 0 balance → revert
token.burn(accounts[9], { from: accounts[7] }).catch(e => console.log(e.message))

// transfer more than balance → revert (SafeMath: Insufficient balance)
token.transfer(accounts[2], 99999, { from: accounts[0] }).catch(e => console.log(e.message))

// getTokenHolder out of bounds → returns address(0), no revert
token.getTokenHolder(9999).then(h => console.log(h))  // 0x0000000000000000000000000000000000000000
```

---

## 13. Method Quick Reference

| Method | Type | Caller | Gas Profile |
|---|---|---|---|
| `mint()` | `payable` | Any user | Low — O(1) |
| `burn(dest)` | non-payable | Token holder | Low — O(1) |
| `transfer(to, v)` | non-payable | Token holder | Low — O(1) |
| `approve(s, v)` | non-payable | Token owner | Very low |
| `transferFrom(f, t, v)` | non-payable | Approved spender | Low — O(1) |
| `recordDividend()` | `payable` | Anyone | **High — O(n) holders** |
| `withdrawDividend(dest)` | non-payable | Dividend earner | Low — O(1) |
| `getWithdrawableDividend(p)` | `view` | Anyone | Free (read-only) |
| `getNumTokenHolders()` | `view` | Anyone | Free (read-only) |
| `getTokenHolder(i)` | `view` | Anyone | Free (read-only) |
| `allowance(o, s)` | `view` | Anyone | Free (read-only) |

---

## Summary: What We Achieved

| Goal | How |
|---|---|
| **Financial fairness** | Dividends are precisely proportional to holdings via integer math |
| **Entitlement preservation** | `_dividends` is independent of `balanceOf` — burn doesn't erase earned dividends |
| **Security** | Re-entrancy guards, `.call{value}()`, zero-address checks, SafeMath on all arithmetic |
| **ERC-20 compliance** | Full `Transfer` and `Approval` event coverage; infinite approval support |
| **Gas efficiency** | SLOAD caching, SSTORE skipping on dust, O(1) holder add/remove, compact holder list |
