;; title: CreditRep
;; version: 1.0.0
;; summary: Borrower creditworthiness oracle with repayment history tracking and on-chain score updates
;; description: Tracks borrower loan repayment history submitted by authorized lenders
;;              and computes credit scores on-chain. Scores range from 300 (poor) to 850 (excellent),
;;              starting at a neutral 500. On-time repayments boost the score, late repayments
;;              give a smaller boost, and defaults apply a significant penalty.

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-UNAUTHORIZED          (err u100))
(define-constant ERR-BORROWER-EXISTS       (err u101))
(define-constant ERR-BORROWER-NOT-FOUND    (err u102))
(define-constant ERR-LOAN-NOT-FOUND        (err u103))
(define-constant ERR-LENDER-NOT-AUTHORIZED (err u104))
(define-constant ERR-INVALID-STATUS        (err u105))
(define-constant ERR-LOAN-ALREADY-CLOSED   (err u106))
(define-constant ERR-INVALID-AMOUNT        (err u107))

;; Credit score bounds and starting value
(define-constant SCORE-MAX  u850)
(define-constant SCORE-MIN  u300)
(define-constant SCORE-BASE u500)

;; Score adjustments per loan outcome
(define-constant SCORE-BOOST-ON-TIME    u20)
(define-constant SCORE-BOOST-LATE       u5)
(define-constant SCORE-PENALTY-DEFAULT  u100)

;; Loan status identifiers
(define-constant STATUS-ACTIVE         u1)
(define-constant STATUS-REPAID-ON-TIME u2)
(define-constant STATUS-REPAID-LATE    u3)
(define-constant STATUS-DEFAULTED      u4)

;; ============================================================
;; Data Vars
;; ============================================================

;; Auto-incrementing ID for each new loan
(define-data-var next-loan-id uint u1)

;; ============================================================
;; Data Maps
;; ============================================================

;; Borrower credit profiles: principal -> credit profile
(define-map borrower-profile
  principal
  {
    score:          uint,  ;; current credit score (300-850)
    total-loans:    uint,  ;; total number of loans ever recorded
    repaid-on-time: uint,  ;; count of on-time repayments
    repaid-late:    uint,  ;; count of late repayments
    defaulted:      uint,  ;; count of defaults
    registered-at:  uint,  ;; block height of initial registration
    last-updated:   uint   ;; block height of last score change
  }
)

;; Loan records: loan-id -> loan details
(define-map loan-record
  uint
  {
    borrower:   principal,
    lender:     principal,
    amount:     uint,   ;; loan principal amount in microSTX
    due-block:  uint,   ;; block height at which repayment is due
    status:     uint,   ;; one of the STATUS-* constants
    created-at: uint,   ;; block height when the loan was submitted
    closed-at:  uint    ;; block height when closed; 0 if still active
  }
)

;; Principals permitted to submit and close loan records
(define-map authorized-lenders principal bool)

;; Per-borrower loan index: (borrower, index) -> loan-id
;; Enables off-chain traversal of a borrower's loan history
(define-map borrower-loans
  { borrower: principal, index: uint }
  uint
)

;; ============================================================
;; Private Helpers
;; ============================================================

;; True only for the contract deployer
(define-private (is-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

;; True if the given principal has been authorized as a lender
(define-private (is-authorized-lender (lender principal))
  (default-to false (map-get? authorized-lenders lender))
)

;; Clamp a signed integer score within [SCORE-MIN, SCORE-MAX]
(define-private (clamp-score (raw int))
  (let (
    (floored (if (< raw (to-int SCORE-MIN)) (to-int SCORE-MIN) raw))
  )
    (if (> floored (to-int SCORE-MAX))
        SCORE-MAX
        (to-uint floored))
  )
)

;; Recalculate and persist a borrower's credit score after a loan closes
(define-private (apply-loan-outcome (borrower principal) (status uint))
  (match (map-get? borrower-profile borrower)
    profile
    (let (
      (current    (to-int (get score profile)))
      (new-score
        (if (is-eq status STATUS-REPAID-ON-TIME)
            (clamp-score (+ current (to-int SCORE-BOOST-ON-TIME)))
            (if (is-eq status STATUS-REPAID-LATE)
                (clamp-score (+ current (to-int SCORE-BOOST-LATE)))
                (clamp-score (- current (to-int SCORE-PENALTY-DEFAULT))))))
      (new-on-time
        (if (is-eq status STATUS-REPAID-ON-TIME)
            (+ (get repaid-on-time profile) u1)
            (get repaid-on-time profile)))
      (new-late
        (if (is-eq status STATUS-REPAID-LATE)
            (+ (get repaid-late profile) u1)
            (get repaid-late profile)))
      (new-defaulted
        (if (is-eq status STATUS-DEFAULTED)
            (+ (get defaulted profile) u1)
            (get defaulted profile)))
    )
      (map-set borrower-profile borrower
        (merge profile {
          score:          new-score,
          repaid-on-time: new-on-time,
          repaid-late:    new-late,
          defaulted:      new-defaulted,
          last-updated:   stacks-block-height
        })
      )
      true
    )
    false
  )
)

;; ============================================================
;; Public Functions - Administration
;; ============================================================

;; Grant a lender the right to submit and close loan records.
;; Only callable by the contract owner.
(define-public (authorize-lender (lender principal))
  (begin
    (asserts! (is-owner) ERR-UNAUTHORIZED)
    (map-set authorized-lenders lender true)
    (ok true)
  )
)

;; Remove a lender's authorization.
;; Only callable by the contract owner.
(define-public (revoke-lender (lender principal))
  (begin
    (asserts! (is-owner) ERR-UNAUTHORIZED)
    (map-delete authorized-lenders lender)
    (ok true)
  )
)

;; ============================================================
;; Public Functions - Borrower Registration
;; ============================================================

;; Register a new borrower and initialise their credit profile.
;; Anyone may register any unregistered principal (including themselves).
(define-public (register-borrower (borrower principal))
  (begin
    (asserts! (is-none (map-get? borrower-profile borrower)) ERR-BORROWER-EXISTS)
    (map-set borrower-profile borrower {
      score:          SCORE-BASE,
      total-loans:    u0,
      repaid-on-time: u0,
      repaid-late:    u0,
      defaulted:      u0,
      registered-at:  stacks-block-height,
      last-updated:   stacks-block-height
    })
    (ok true)
  )
)

;; ============================================================
;; Public Functions - Loan Lifecycle
;; ============================================================

;; Submit a new active loan record for a registered borrower.
;; Only authorized lenders may call this function.
;; Returns the new loan ID on success.
(define-public (submit-loan
    (borrower  principal)
    (amount    uint)
    (due-block uint))
  (let (
    (loan-id  (var-get next-loan-id))
    (profile  (unwrap! (map-get? borrower-profile borrower) ERR-BORROWER-NOT-FOUND))
    (loan-idx (get total-loans profile))
  )
    (asserts! (is-authorized-lender tx-sender) ERR-LENDER-NOT-AUTHORIZED)
    (asserts! (> amount u0) ERR-INVALID-AMOUNT)
    ;; Persist the loan record
    (map-set loan-record loan-id {
      borrower:   borrower,
      lender:     tx-sender,
      amount:     amount,
      due-block:  due-block,
      status:     STATUS-ACTIVE,
      created-at: stacks-block-height,
      closed-at:  u0
    })
    ;; Index this loan under the borrower for ordered retrieval
    (map-set borrower-loans { borrower: borrower, index: loan-idx } loan-id)
    ;; Increment the borrower's total-loans counter
    (map-set borrower-profile borrower
      (merge profile { total-loans: (+ loan-idx u1) })
    )
    ;; Advance the global loan ID counter
    (var-set next-loan-id (+ loan-id u1))
    (ok loan-id)
  )
)

;; Close an active loan with the supplied outcome status and update the
;; borrower's credit score accordingly.
;;
;; Accepted status values:
;;   STATUS-REPAID-ON-TIME (u2) - score +20
;;   STATUS-REPAID-LATE    (u3) - score +5
;;   STATUS-DEFAULTED      (u4) - score -100
;;
;; Only authorized lenders may call this function.
(define-public (close-loan (loan-id uint) (status uint))
  (let (
    (loan (unwrap! (map-get? loan-record loan-id) ERR-LOAN-NOT-FOUND))
  )
    (asserts! (is-authorized-lender tx-sender)   ERR-LENDER-NOT-AUTHORIZED)
    (asserts! (is-eq (get status loan) STATUS-ACTIVE) ERR-LOAN-ALREADY-CLOSED)
    (asserts!
      (or (is-eq status STATUS-REPAID-ON-TIME)
          (or (is-eq status STATUS-REPAID-LATE)
              (is-eq status STATUS-DEFAULTED)))
      ERR-INVALID-STATUS)
    ;; Seal the loan record
    (map-set loan-record loan-id
      (merge loan { status: status, closed-at: stacks-block-height })
    )
    ;; Recalculate and store the borrower's updated credit score
    (apply-loan-outcome (get borrower loan) status)
    (ok true)
  )
)

;; ============================================================
;; Read-Only Functions
;; ============================================================

;; Return the full credit profile for a borrower, or none if not registered.
(define-read-only (get-borrower-profile (borrower principal))
  (map-get? borrower-profile borrower)
)

;; Return just the numeric credit score for a borrower.
(define-read-only (get-credit-score (borrower principal))
  (match (map-get? borrower-profile borrower)
    profile (ok (get score profile))
    ERR-BORROWER-NOT-FOUND
  )
)

;; Return a full loan record by its ID, or none if it does not exist.
(define-read-only (get-loan (loan-id uint))
  (map-get? loan-record loan-id)
)

;; Return the loan ID stored at position `index` in a borrower's history.
;; Use together with `get-borrower-profile` (total-loans field) to paginate.
(define-read-only (get-borrower-loan-id (borrower principal) (index uint))
  (map-get? borrower-loans { borrower: borrower, index: index })
)

;; Return the next loan ID that will be assigned (useful for off-chain indexers).
(define-read-only (get-next-loan-id)
  (var-get next-loan-id)
)

;; Return true if the given principal is currently an authorized lender.
(define-read-only (is-lender-authorized (lender principal))
  (is-authorized-lender lender)
)
