# CreditRep

**Version:** 1.0.0  
**Language:** Clarity (Stacks blockchain)

An on-chain borrower creditworthiness oracle that tracks loan repayment history submitted by authorised lenders and computes credit scores transparently on-chain. Scores range from 300 (poor) to 850 (excellent), starting at a neutral 500. On-time repayments boost the score, late repayments give a smaller boost, and defaults apply a significant penalty.

---

## Table of Contents

- [Overview](#overview)
- [How It Works](#how-it-works)
- [Credit Score Model](#credit-score-model)
- [Loan Lifecycle](#loan-lifecycle)
- [Roles](#roles)
- [Public Functions](#public-functions)
- [Read-Only Functions](#read-only-functions)
- [Error Codes](#error-codes)
- [Constants Reference](#constants-reference)

---

## Overview

CreditRep is built around three core ideas:

1. **Permissioned data submission.** Only authorised lenders may submit and close loan records, keeping the score inputs trustworthy without requiring on-chain fund custody.
2. **Automatic score adjustment.** Every time a loan is closed, the borrower's credit score is recalculated immediately and stored on-chain — no separate step needed.
3. **Full loan history.** Every loan record is indexed per borrower, enabling off-chain consumers to paginate through a borrower's complete history using `get-borrower-loan-id`.

---

## How It Works

```
Owner authorizes lender principals
         ↓
Anyone registers a borrower (score starts at 500)
         ↓
Authorized lender calls submit-loan(borrower, amount, due-block)
  └─ loan created with STATUS-ACTIVE, indexed to borrower
         ↓
Authorized lender calls close-loan(loan-id, status)
  └─ STATUS-REPAID-ON-TIME → score +20
  └─ STATUS-REPAID-LATE    → score +5
  └─ STATUS-DEFAULTED      → score -100
  └─ score clamped to [300, 850] and persisted immediately
         ↓
Anyone queries get-credit-score(borrower) or get-borrower-profile(borrower)
```

---

## Credit Score Model

Every borrower starts at a neutral score of **500**. Scores are clamped to the range `[300, 850]` and can never exceed those bounds regardless of how many loans are closed.

| Loan Outcome | Status Constant | Score Change |
|--------------|-----------------|-------------|
| Repaid on time | `STATUS-REPAID-ON-TIME` (`u2`) | **+20** |
| Repaid late | `STATUS-REPAID-LATE` (`u3`) | **+5** |
| Defaulted | `STATUS-DEFAULTED` (`u4`) | **−100** |

Score changes are applied using signed integer arithmetic and then clamped back into the valid range before being stored, so a borrower at 310 who defaults will land at 300, not 210.

**Interpretation guide:**

| Score Range | Creditworthiness |
|-------------|-----------------|
| 750–850 | Excellent |
| 670–749 | Good |
| 580–669 | Fair |
| 500–579 | Neutral / New |
| 300–499 | Poor |

---

## Loan Lifecycle

| Status | Constant | Value | Meaning |
|--------|----------|-------|---------|
| Active | `STATUS-ACTIVE` | `u1` | Loan is open; no score change yet |
| Repaid on time | `STATUS-REPAID-ON-TIME` | `u2` | Closed with on-time repayment |
| Repaid late | `STATUS-REPAID-LATE` | `u3` | Closed with late repayment |
| Defaulted | `STATUS-DEFAULTED` | `u4` | Closed as a default |

A loan moves from `STATUS-ACTIVE` to one of the three closed states via `close-loan`. Closed loans cannot be reopened or updated.

---

## Roles

**Contract Owner** — The deploying principal. Manages the authorised lender registry. No other special privileges.

**Authorised Lenders** — Principals approved by the owner. They are the only parties who may submit new loan records (`submit-loan`) and close them (`close-loan`). Any number of lenders may be authorised simultaneously.

**Borrowers** — Any principal registered via `register-borrower`. Registration is permissionless — anyone may register any unregistered principal.

---

## Public Functions

### Administration *(owner only)*

#### `authorize-lender (lender principal)`
Grants a principal the right to submit and close loan records. Returns `true` on success.

#### `revoke-lender (lender principal)`
Removes a lender's authorisation. Existing loan records submitted by that lender are not affected. Returns `true` on success.

---

### Borrower Registration *(open to all)*

#### `register-borrower (borrower principal)`
Registers a new borrower and initialises their credit profile with a score of `SCORE-BASE` (500) and zeroed counters. Fails if the borrower is already registered. Permissionless — any principal may call this for any unregistered address.

---

### Loan Lifecycle *(authorised lenders only)*

#### `submit-loan (borrower principal) (amount uint) (due-block uint)`
Creates a new active loan record for a registered borrower. The loan is indexed to the borrower for ordered retrieval. Returns the assigned `loan-id` on success.

- `borrower` — Must already be registered via `register-borrower`.
- `amount` — Loan principal in microSTX; must be greater than zero.
- `due-block` — The block height at which repayment is expected (informational; not enforced on-chain).

#### `close-loan (loan-id uint) (status uint)`
Closes an active loan with the supplied outcome and immediately updates the borrower's credit score. Only authorised lenders may call this. The loan must currently be `STATUS-ACTIVE`. Returns `true` on success.

Accepted `status` values: `u2` (on-time), `u3` (late), `u4` (defaulted). Any other value returns `ERR-INVALID-STATUS`.

---

## Read-Only Functions

| Function | Returns | Description |
|----------|---------|-------------|
| `get-borrower-profile (borrower principal)` | `(optional profile)` | Full credit profile including score, loan counts, and timestamps |
| `get-credit-score (borrower principal)` | `(response uint err)` | Just the numeric credit score; returns `ERR-BORROWER-NOT-FOUND` if not registered |
| `get-loan (loan-id uint)` | `(optional loan)` | Full loan record including borrower, lender, amount, due date, status, and timestamps |
| `get-borrower-loan-id (borrower principal) (index uint)` | `(optional uint)` | The loan ID at position `index` in the borrower's history (0-indexed); use with `total-loans` to paginate |
| `get-next-loan-id` | `uint` | The next loan ID to be assigned — useful for off-chain indexers |
| `is-lender-authorized (lender principal)` | `bool` | Whether a principal is currently an authorised lender |

**Paginating a borrower's loan history:**

```
1. Call get-borrower-profile(borrower) → read total-loans field (e.g. 5)
2. For index in 0..4:
     loan-id = get-borrower-loan-id(borrower, index)
     loan    = get-loan(loan-id)
```

---

## Error Codes

| Code | Constant | When it's thrown |
|------|----------|-----------------|
| `u100` | `ERR-UNAUTHORIZED` | Caller is not the contract owner |
| `u101` | `ERR-BORROWER-EXISTS` | Trying to register a principal that is already a borrower |
| `u102` | `ERR-BORROWER-NOT-FOUND` | Referenced borrower has not been registered |
| `u103` | `ERR-LOAN-NOT-FOUND` | Loan ID does not exist |
| `u104` | `ERR-LENDER-NOT-AUTHORIZED` | Caller is not an authorised lender |
| `u105` | `ERR-INVALID-STATUS` | Supplied close status is not one of the three valid values |
| `u106` | `ERR-LOAN-ALREADY-CLOSED` | Trying to close a loan that is not `STATUS-ACTIVE` |
| `u107` | `ERR-INVALID-AMOUNT` | Loan amount is zero |

---

## Constants Reference

```clarity
;; Credit Score Bounds
SCORE-MAX   u850   ;; Excellent
SCORE-MIN   u300   ;; Poor
SCORE-BASE  u500   ;; Starting score for new borrowers

;; Score Adjustments
SCORE-BOOST-ON-TIME   u20    ;; Added on STATUS-REPAID-ON-TIME
SCORE-BOOST-LATE      u5     ;; Added on STATUS-REPAID-LATE
SCORE-PENALTY-DEFAULT u100   ;; Subtracted on STATUS-DEFAULTED

;; Loan Status Identifiers
STATUS-ACTIVE          u1
STATUS-REPAID-ON-TIME  u2
STATUS-REPAID-LATE     u3
STATUS-DEFAULTED       u4
```