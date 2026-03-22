;; Customs.clar
;; Import/export escrow with bill-of-lading verification,
;; duty payment holds, and port-release triggers for international cargo.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-FOUND             (err u101))
(define-constant ERR-ALREADY-EXISTS        (err u102))
(define-constant ERR-UNAUTHORIZED          (err u103))
(define-constant ERR-INVALID-STATE         (err u104))
(define-constant ERR-INSUFFICIENT-FUNDS    (err u105))
(define-constant ERR-ALREADY-VERIFIED      (err u106))
(define-constant ERR-NOT-VERIFIED          (err u107))
(define-constant ERR-DUTY-NOT-PAID         (err u108))
(define-constant ERR-EXPIRED               (err u109))
(define-constant ERR-INVALID-PARAM         (err u110))
(define-constant ERR-ALREADY-RELEASED      (err u111))
(define-constant ERR-DISPUTE-ACTIVE        (err u112))
(define-constant ERR-NO-DISPUTE            (err u113))
(define-constant ERR-NOT-INSPECTOR         (err u114))
(define-constant ERR-NOT-PORT-AUTHORITY    (err u115))
(define-constant ERR-BOL-MISMATCH          (err u116))

;; Shipment status codes
(define-constant STATUS-PENDING      u0)   ;; created, awaiting BOL verification
(define-constant STATUS-BOL-VERIFIED u1)   ;; bill of lading confirmed
(define-constant STATUS-DUTY-HELD    u2)   ;; escrow funded, duty hold active
(define-constant STATUS-DUTY-PAID    u3)   ;; duty payment confirmed
(define-constant STATUS-INSPECTED    u4)   ;; cargo inspected at port
(define-constant STATUS-RELEASED     u5)   ;; port release triggered, escrow settled
(define-constant STATUS-DISPUTED     u6)   ;; under dispute
(define-constant STATUS-CANCELLED    u7)   ;; cancelled / refunded
(define-constant STATUS-REJECTED     u8)   ;; rejected at port

;; Basis-point denominator (100.00 %)
(define-constant BPS-DENOM u10000)

;; ============================================================
;; DATA VARS
;; ============================================================

;; Sequential shipment ID counter
(define-data-var next-shipment-id uint u1)

;; Platform fee in basis points (e.g. 50 = 0.5 %)
(define-data-var platform-fee-bps uint u50)

;; Accumulated platform fees (STX micro-units)
(define-data-var platform-fee-balance uint u0)

;; ============================================================
;; MAPS
;; ============================================================

;; Approved port authorities
(define-map port-authorities
  principal
  { name: (string-ascii 64), active: bool })

;; Approved customs inspectors
(define-map inspectors
  principal
  { name: (string-ascii 64), port: (string-ascii 32), active: bool })

;; Core shipment record
(define-map shipments
  uint  ;; shipment-id
  {
    ;; Parties
    exporter:         principal,
    importer:         principal,
    port-authority:   (optional principal),
    inspector:        (optional principal),

    ;; Cargo identification
    bol-hash:         (buff 32),     ;; SHA-256 of the bill of lading document
    cargo-desc:       (string-ascii 128),
    origin-port:      (string-ascii 32),
    destination-port: (string-ascii 32),
    hs-code:          (string-ascii 16),  ;; Harmonized System commodity code

    ;; Financial
    cargo-value-ustx: uint,   ;; declared cargo value in micro-STX
    duty-amount-ustx: uint,   ;; calculated duty to be held in escrow
    escrow-balance:   uint,   ;; total STX currently held in escrow

    ;; Status and timing
    status:           uint,
    created-at:       uint,   ;; stacks-block-height at creation
    bol-verified-at:  (optional uint),
    duty-paid-at:     (optional uint),
    inspected-at:     (optional uint),
    released-at:      (optional uint),
    deadline:         uint    ;; overall shipment deadline block
  })

;; BOL verification record (inspector or port authority signs off)
(define-map bol-verifications
  uint  ;; shipment-id
  {
    verified-by:   principal,
    verified-at:   uint,
    bol-hash:      (buff 32),
    remarks:       (string-ascii 256)
  })

;; Duty payment record
(define-map duty-payments
  uint  ;; shipment-id
  {
    paid-by:     principal,
    amount-ustx: uint,
    paid-at:     uint,
    receipt-ref: (string-ascii 64)
  })

;; Inspection report
(define-map inspection-reports
  uint  ;; shipment-id
  {
    inspector:       principal,
    inspected-at:    uint,
    passed:          bool,
    findings:        (string-ascii 512),
    contraband-flag: bool
  })

;; Dispute record
(define-map disputes
  uint  ;; shipment-id
  {
    raised-by:   principal,
    raised-at:   uint,
    reason:      (string-ascii 256),
    resolved:    bool,
    resolved-at: (optional uint),
    resolution:  (optional (string-ascii 256)),
    ruling:      (optional (string-ascii 16))  ;; "release" | "refund" | "split"
  })

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER))

(define-private (is-port-authority (who principal))
  (match (map-get? port-authorities who)
    entry (get active entry)
    false))

(define-private (is-inspector (who principal))
  (match (map-get? inspectors who)
    entry (get active entry)
    false))

(define-private (calc-platform-fee (amount uint))
  (/ (* amount (var-get platform-fee-bps)) BPS-DENOM))

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; Register a port authority
(define-public (register-port-authority (who principal) (name (string-ascii 64)))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (> (len name) u0) ERR-INVALID-PARAM)
    (map-set port-authorities who { name: name, active: true })
    (ok true)))

;; Deactivate a port authority
(define-public (deactivate-port-authority (who principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (is-some (map-get? port-authorities who)) ERR-NOT-FOUND)
    (map-set port-authorities who
      (merge (unwrap-panic (map-get? port-authorities who)) { active: false }))
    (ok true)))

;; Register a customs inspector (associated with a port code)
(define-public (register-inspector
    (who principal)
    (name (string-ascii 64))
    (port (string-ascii 32)))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (> (len name) u0) ERR-INVALID-PARAM)
    (map-set inspectors who { name: name, port: port, active: true })
    (ok true)))

;; Deactivate an inspector
(define-public (deactivate-inspector (who principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (is-some (map-get? inspectors who)) ERR-NOT-FOUND)
    (map-set inspectors who
      (merge (unwrap-panic (map-get? inspectors who)) { active: false }))
    (ok true)))

;; Update platform fee (basis points, max 500 = 5 %)
(define-public (set-platform-fee (bps uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (<= bps u500) ERR-INVALID-PARAM)
    (var-set platform-fee-bps bps)
    (ok true)))

;; Withdraw accumulated platform fees to a recipient address
(define-public (withdraw-platform-fees (recipient principal))
  (let ((balance (var-get platform-fee-balance)))
    (asserts! (is-contract-owner) ERR-NOT-OWNER)
    (asserts! (> balance u0) ERR-INSUFFICIENT-FUNDS)
    (var-set platform-fee-balance u0)
    (as-contract (stx-transfer? balance tx-sender recipient))))

;; ============================================================
;; SHIPMENT LIFECYCLE
;; ============================================================

;; 1. CREATE SHIPMENT
;;    Exporter creates a shipment record and specifies expected duty amount.
;;    The importer will fund the escrow in a subsequent call.
(define-public (create-shipment
    (importer          principal)
    (bol-hash          (buff 32))
    (cargo-desc        (string-ascii 128))
    (origin-port       (string-ascii 32))
    (destination-port  (string-ascii 32))
    (hs-code           (string-ascii 16))
    (cargo-value-ustx  uint)
    (duty-amount-ustx  uint)
    (deadline-blocks   uint))
  (let (
    (id       (var-get next-shipment-id))
    (deadline (+ stacks-block-height deadline-blocks))
  )
    (asserts! (> cargo-value-ustx u0)       ERR-INVALID-PARAM)
    (asserts! (> duty-amount-ustx u0)       ERR-INVALID-PARAM)
    (asserts! (> deadline-blocks u0)        ERR-INVALID-PARAM)
    (asserts! (> (len cargo-desc) u0)       ERR-INVALID-PARAM)
    (asserts! (> (len origin-port) u0)      ERR-INVALID-PARAM)
    (asserts! (> (len destination-port) u0) ERR-INVALID-PARAM)
    (asserts! (not (is-eq tx-sender importer)) ERR-INVALID-PARAM)

    (map-set shipments id {
      exporter:         tx-sender,
      importer:         importer,
      port-authority:   none,
      inspector:        none,
      bol-hash:         bol-hash,
      cargo-desc:       cargo-desc,
      origin-port:      origin-port,
      destination-port: destination-port,
      hs-code:          hs-code,
      cargo-value-ustx: cargo-value-ustx,
      duty-amount-ustx: duty-amount-ustx,
      escrow-balance:   u0,
      status:           STATUS-PENDING,
      created-at:       stacks-block-height,
      bol-verified-at:  none,
      duty-paid-at:     none,
      inspected-at:     none,
      released-at:      none,
      deadline:         deadline
    })

    (var-set next-shipment-id (+ id u1))
    (ok id)))

;; 2. FUND ESCROW (DUTY HOLD)
;;    Importer deposits the required duty amount (plus platform fee) into escrow.
;;    The contract holds these funds until port-release or cancellation.
(define-public (fund-escrow (shipment-id uint))
  (let (
    (ship  (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
    (duty  (get duty-amount-ustx ship))
    (fee   (calc-platform-fee duty))
    (total (+ duty fee))
  )
    (asserts! (is-eq tx-sender (get importer ship)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status ship) STATUS-PENDING) ERR-INVALID-STATE)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)

    ;; Transfer duty + platform fee from importer to contract
    (try! (stx-transfer? total tx-sender (as-contract tx-sender)))

    ;; Accumulate platform fee separately
    (var-set platform-fee-balance (+ (var-get platform-fee-balance) fee))

    ;; Update shipment: record escrow balance and advance status
    (map-set shipments shipment-id
      (merge ship {
        escrow-balance: (+ (get escrow-balance ship) duty),
        status:         STATUS-DUTY-HELD
      }))
    (ok total)))

;; 3. VERIFY BILL OF LADING
;;    A registered port authority or inspector confirms the BOL hash matches
;;    the submitted document hash, transitioning the shipment to BOL-VERIFIED.
(define-public (verify-bol
    (shipment-id        uint)
    (submitted-bol-hash (buff 32))
    (remarks            (string-ascii 256)))
  (let (
    (ship (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
  )
    ;; Only port authorities or inspectors may verify
    (asserts! (or (is-port-authority tx-sender) (is-inspector tx-sender))
              ERR-UNAUTHORIZED)
    ;; Must be in DUTY-HELD state (escrow funded first)
    (asserts! (is-eq (get status ship) STATUS-DUTY-HELD) ERR-INVALID-STATE)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)
    ;; Submitted hash must match the one committed by the exporter
    (asserts! (is-eq submitted-bol-hash (get bol-hash ship)) ERR-BOL-MISMATCH)

    ;; Record verification
    (map-set bol-verifications shipment-id {
      verified-by: tx-sender,
      verified-at: stacks-block-height,
      bol-hash:    submitted-bol-hash,
      remarks:     remarks
    })

    ;; Assign verifier role on shipment and advance status
    (map-set shipments shipment-id
      (merge ship {
        port-authority:  (if (is-port-authority tx-sender)
                            (some tx-sender)
                            (get port-authority ship)),
        inspector:       (if (is-inspector tx-sender)
                            (some tx-sender)
                            (get inspector ship)),
        status:          STATUS-BOL-VERIFIED,
        bol-verified-at: (some stacks-block-height)
      }))
    (ok true)))

;; 4. CONFIRM DUTY PAYMENT
;;    After BOL verification the importer (or their customs broker / port authority)
;;    records the duty payment receipt reference so the hold can be cleared on-chain.
(define-public (confirm-duty-payment
    (shipment-id uint)
    (receipt-ref (string-ascii 64)))
  (let (
    (ship (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
  )
    (asserts! (or (is-eq tx-sender (get importer ship))
                  (is-port-authority tx-sender))
              ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status ship) STATUS-BOL-VERIFIED) ERR-INVALID-STATE)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)

    (map-set duty-payments shipment-id {
      paid-by:     tx-sender,
      amount-ustx: (get duty-amount-ustx ship),
      paid-at:     stacks-block-height,
      receipt-ref: receipt-ref
    })

    (map-set shipments shipment-id
      (merge ship {
        status:       STATUS-DUTY-PAID,
        duty-paid-at: (some stacks-block-height)
      }))
    (ok true)))

;; 5. SUBMIT INSPECTION REPORT
;;    A registered inspector submits their findings for the cargo at the port.
(define-public (submit-inspection-report
    (shipment-id     uint)
    (passed          bool)
    (findings        (string-ascii 512))
    (contraband-flag bool))
  (let (
    (ship (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
  )
    (asserts! (is-inspector tx-sender) ERR-NOT-INSPECTOR)
    (asserts! (is-eq (get status ship) STATUS-DUTY-PAID) ERR-INVALID-STATE)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)

    (map-set inspection-reports shipment-id {
      inspector:       tx-sender,
      inspected-at:    stacks-block-height,
      passed:          passed,
      findings:        findings,
      contraband-flag: contraband-flag
    })

    (map-set shipments shipment-id
      (merge ship {
        inspector:    (some tx-sender),
        status:       STATUS-INSPECTED,
        inspected-at: (some stacks-block-height)
      }))
    (ok true)))

;; 6. PORT RELEASE TRIGGER
;;    Port authority triggers the release of cargo and settles the escrow:
;;    - Passed inspection  -> escrow released to exporter.
;;    - Failed inspection (no contraband) -> escrow refunded to importer.
;;    - Contraband flagged -> escrow transferred to contract owner (seized).
(define-public (trigger-port-release (shipment-id uint))
  (let (
    (ship   (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
    (report (map-get? inspection-reports shipment-id))
  )
    (asserts! (is-port-authority tx-sender) ERR-NOT-PORT-AUTHORITY)
    (asserts! (is-eq (get status ship) STATUS-INSPECTED) ERR-INVALID-STATE)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)
    (asserts! (is-none (map-get? disputes shipment-id)) ERR-DISPUTE-ACTIVE)

    (let (
      (escrow   (get escrow-balance ship))
      (exporter (get exporter ship))
      (importer (get importer ship))
      (passed   (match report r (get passed r) false))
      (contra   (match report r (get contraband-flag r) false))
    )
      ;; Contraband: transfer escrow to contract owner as seizure.
      ;; Passed: release escrow to exporter.
      ;; Failed (no contraband): refund escrow to importer.
      (if contra
        (try! (as-contract (stx-transfer? escrow tx-sender CONTRACT-OWNER)))
        (if passed
          (try! (as-contract (stx-transfer? escrow tx-sender exporter)))
          (try! (as-contract (stx-transfer? escrow tx-sender importer)))))

      (map-set shipments shipment-id
        (merge ship {
          escrow-balance: u0,
          status:         (if (and (not contra) passed)
                              STATUS-RELEASED
                              STATUS-REJECTED),
          released-at:    (some stacks-block-height)
        }))
      (ok passed))))

;; ============================================================
;; DISPUTE MANAGEMENT
;; ============================================================

;; Either party raises a dispute (allowed before final settlement)
(define-public (raise-dispute (shipment-id uint) (reason (string-ascii 256)))
  (let (
    (ship   (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
    (status (get status ship))
  )
    (asserts! (or (is-eq tx-sender (get exporter ship))
                  (is-eq tx-sender (get importer ship)))
              ERR-UNAUTHORIZED)
    ;; Disputes allowed in any active (pre-settlement) state
    (asserts! (or (is-eq status STATUS-PENDING)
                  (is-eq status STATUS-DUTY-HELD)
                  (is-eq status STATUS-BOL-VERIFIED)
                  (is-eq status STATUS-DUTY-PAID)
                  (is-eq status STATUS-INSPECTED))
              ERR-INVALID-STATE)
    (asserts! (is-none (map-get? disputes shipment-id)) ERR-ALREADY-EXISTS)
    (asserts! (<= stacks-block-height (get deadline ship)) ERR-EXPIRED)

    (map-set disputes shipment-id {
      raised-by:   tx-sender,
      raised-at:   stacks-block-height,
      reason:      reason,
      resolved:    false,
      resolved-at: none,
      resolution:  none,
      ruling:      none
    })

    (map-set shipments shipment-id (merge ship { status: STATUS-DISPUTED }))
    (ok true)))

;; Port authority resolves the dispute.
;; Accepted ruling values: "release" (pay exporter), "refund" (pay importer),
;;                         "split" (50/50 split between parties).
(define-public (resolve-dispute
    (shipment-id uint)
    (resolution  (string-ascii 256))
    (ruling      (string-ascii 16)))
  (let (
    (ship    (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
    (dispute (unwrap! (map-get? disputes shipment-id) ERR-NO-DISPUTE))
    (escrow  (get escrow-balance ship))
  )
    (asserts! (is-port-authority tx-sender) ERR-NOT-PORT-AUTHORITY)
    (asserts! (is-eq (get status ship) STATUS-DISPUTED) ERR-INVALID-STATE)
    (asserts! (not (get resolved dispute)) ERR-INVALID-STATE)
    (asserts! (or (is-eq ruling "release")
                  (is-eq ruling "refund")
                  (is-eq ruling "split"))
              ERR-INVALID-PARAM)

    ;; Settle escrow according to ruling
    (if (is-eq ruling "release")
      (try! (as-contract (stx-transfer? escrow tx-sender (get exporter ship))))
      (if (is-eq ruling "refund")
        (try! (as-contract (stx-transfer? escrow tx-sender (get importer ship))))
        ;; split: half to each party; integer division, remainder stays in contract
        (begin
          (try! (as-contract (stx-transfer? (/ escrow u2) tx-sender (get exporter ship))))
          (try! (as-contract (stx-transfer? (/ escrow u2) tx-sender (get importer ship)))))))

    (map-set disputes shipment-id
      (merge dispute {
        resolved:    true,
        resolved-at: (some stacks-block-height),
        resolution:  (some resolution),
        ruling:      (some ruling)
      }))

    (map-set shipments shipment-id
      (merge ship {
        escrow-balance: u0,
        status:         STATUS-RELEASED,
        released-at:    (some stacks-block-height)
      }))
    (ok ruling)))

;; ============================================================
;; CANCELLATION AND TIMEOUT
;; ============================================================

;; Exporter cancels before escrow is funded (STATUS-PENDING only)
(define-public (cancel-shipment (shipment-id uint))
  (let (
    (ship (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
  )
    (asserts! (is-eq tx-sender (get exporter ship)) ERR-UNAUTHORIZED)
    (asserts! (is-eq (get status ship) STATUS-PENDING) ERR-INVALID-STATE)

    (map-set shipments shipment-id (merge ship { status: STATUS-CANCELLED }))
    (ok true)))

;; Importer claims a refund after the shipment deadline has expired.
;; Applies to any state where escrow is still held and the deadline passed.
(define-public (claim-expired-refund (shipment-id uint))
  (let (
    (ship   (unwrap! (map-get? shipments shipment-id) ERR-NOT-FOUND))
    (escrow (get escrow-balance ship))
    (status (get status ship))
  )
    (asserts! (is-eq tx-sender (get importer ship)) ERR-UNAUTHORIZED)
    ;; Deadline must have passed
    (asserts! (> stacks-block-height (get deadline ship)) ERR-INVALID-STATE)
    ;; Escrow must still be held in an active state
    (asserts! (or (is-eq status STATUS-DUTY-HELD)
                  (is-eq status STATUS-BOL-VERIFIED)
                  (is-eq status STATUS-DUTY-PAID)
                  (is-eq status STATUS-INSPECTED))
              ERR-INVALID-STATE)
    (asserts! (> escrow u0) ERR-INSUFFICIENT-FUNDS)

    ;; Refund escrowed duty to importer
    (try! (as-contract (stx-transfer? escrow tx-sender (get importer ship))))

    (map-set shipments shipment-id
      (merge ship {
        escrow-balance: u0,
        status:         STATUS-CANCELLED
      }))
    (ok escrow)))

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-shipment (shipment-id uint))
  (map-get? shipments shipment-id))

(define-read-only (get-bol-verification (shipment-id uint))
  (map-get? bol-verifications shipment-id))

(define-read-only (get-duty-payment (shipment-id uint))
  (map-get? duty-payments shipment-id))

(define-read-only (get-inspection-report (shipment-id uint))
  (map-get? inspection-reports shipment-id))

(define-read-only (get-dispute (shipment-id uint))
  (map-get? disputes shipment-id))

(define-read-only (get-port-authority-info (who principal))
  (map-get? port-authorities who))

(define-read-only (get-inspector-info (who principal))
  (map-get? inspectors who))

(define-read-only (get-platform-fee-bps)
  (var-get platform-fee-bps))

(define-read-only (get-platform-fee-balance)
  (var-get platform-fee-balance))

(define-read-only (get-next-shipment-id)
  (var-get next-shipment-id))

;; Compute the total escrow deposit required for a given duty amount
(define-read-only (quote-escrow-deposit (duty-amount-ustx uint))
  (let ((fee (calc-platform-fee duty-amount-ustx)))
    { duty: duty-amount-ustx, fee: fee, total: (+ duty-amount-ustx fee) }))

;; Check whether a shipment has passed its deadline block
(define-read-only (is-shipment-expired (shipment-id uint))
  (match (map-get? shipments shipment-id)
    ship (> stacks-block-height (get deadline ship))
    false))

;; Return a human-readable status label for a shipment
(define-read-only (get-status-label (shipment-id uint))
  (match (map-get? shipments shipment-id)
    ship (let ((s (get status ship)))
           (if (is-eq s STATUS-PENDING)      (ok "PENDING")
           (if (is-eq s STATUS-BOL-VERIFIED) (ok "BOL-VERIFIED")
           (if (is-eq s STATUS-DUTY-HELD)    (ok "DUTY-HELD")
           (if (is-eq s STATUS-DUTY-PAID)    (ok "DUTY-PAID")
           (if (is-eq s STATUS-INSPECTED)    (ok "INSPECTED")
           (if (is-eq s STATUS-RELEASED)     (ok "RELEASED")
           (if (is-eq s STATUS-DISPUTED)     (ok "DISPUTED")
           (if (is-eq s STATUS-CANCELLED)    (ok "CANCELLED")
           (if (is-eq s STATUS-REJECTED)     (ok "REJECTED")
           (ok "UNKNOWN")))))))))))
    ERR-NOT-FOUND))
