;; Real-time Settlement Contract with Bitcoin Security
;; Uses burn-block-height for timing

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-authorized (err u101))
(define-constant err-invalid-amount (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-settlement-not-found (err u104))
(define-constant err-already-settled (err u105))
(define-constant err-settlement-expired (err u106))
(define-constant err-invalid-signature (err u107))
(define-constant err-paused (err u108))

;; Settlement timeout in blocks (approximately 24 hours at ~10 min/block = 144 blocks)
(define-constant settlement-timeout u144)

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var settlement-nonce uint u0)
(define-data-var total-volume uint u0)
(define-data-var fee-percentage uint u100) ;; 1% = 100 basis points

;; Data Maps
(define-map settlements
  { settlement-id: uint }
  {
    sender: principal,
    receiver: principal,
    amount: uint,
    block-height: uint,
    settled: bool,
    settlement-hash: (buff 32),
    btc-txid: (optional (buff 32))
  }
)

(define-map user-balances
  { user: principal }
  { balance: uint }
)

(define-map user-settlements
  { user: principal }
  { settlement-ids: (list 100 uint) }
)

(define-map authorized-validators
  { validator: principal }
  { authorized: bool }
)

;; Private Functions
(define-private (is-contract-owner)
  (is-eq tx-sender contract-owner)
)

(define-private (calculate-fee (amount uint))
  (/ (* amount (var-get fee-percentage)) u10000)
)

;; Read-only Functions
(define-read-only (get-settlement (settlement-id uint))
  (map-get? settlements { settlement-id: settlement-id })
)

(define-read-only (get-user-balance (user principal))
  (default-to { balance: u0 }
    (map-get? user-balances { user: user }))
)

(define-read-only (get-contract-status)
  {
    paused: (var-get contract-paused),
    total-volume: (var-get total-volume),
    current-nonce: (var-get settlement-nonce),
    fee-percentage: (var-get fee-percentage)
  }
)

(define-read-only (is-validator (validator principal))
  (default-to false
    (get authorized (map-get? authorized-validators { validator: validator })))
)

(define-read-only (get-user-settlements (user principal))
  (default-to { settlement-ids: (list) }
    (map-get? user-settlements { user: user }))
)

;; Public Functions

;; Deposit funds into the contract
(define-public (deposit (amount uint))
  (let
    (
      (current-balance (get balance (get-user-balance tx-sender)))
      (new-balance (+ current-balance amount))
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (not (var-get contract-paused)) err-paused)
    
    ;; Transfer STX to contract
    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
    
    ;; Update user balance
    (map-set user-balances
      { user: tx-sender }
      { balance: new-balance })
    
    (ok new-balance)
  )
)

;; Withdraw funds from the contract
(define-public (withdraw (amount uint))
  (let
    (
      (current-balance (get balance (get-user-balance tx-sender)))
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (>= current-balance amount) err-insufficient-balance)
    (asserts! (not (var-get contract-paused)) err-paused)
    
    ;; Update user balance
    (map-set user-balances
      { user: tx-sender }
      { balance: (- current-balance amount) })
    
    ;; Transfer STX from contract
    (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
    
    (ok (- current-balance amount))
  )
)

;; Initiate a settlement
(define-public (initiate-settlement 
  (receiver principal) 
  (amount uint)
  (settlement-hash (buff 32)))
  (let
    (
      (current-balance (get balance (get-user-balance tx-sender)))
      (fee (calculate-fee amount))
      (total-amount (+ amount fee))
      (current-nonce (var-get settlement-nonce))
      (current-block burn-block-height)
      (user-settlement-list (get settlement-ids (get-user-settlements tx-sender)))
    )
    (asserts! (> amount u0) err-invalid-amount)
    (asserts! (>= current-balance total-amount) err-insufficient-balance)
    (asserts! (not (var-get contract-paused)) err-paused)
    
    ;; Deduct from sender balance
    (map-set user-balances
      { user: tx-sender }
      { balance: (- current-balance total-amount) })
    
    ;; Create settlement record
    (map-set settlements
      { settlement-id: current-nonce }
      {
        sender: tx-sender,
        receiver: receiver,
        amount: amount,
        block-height: current-block,
        settled: false,
        settlement-hash: settlement-hash,
        btc-txid: none
      })
    
    ;; Add to user settlements
    (map-set user-settlements
      { user: tx-sender }
      { settlement-ids: (unwrap-panic (as-max-len? (append user-settlement-list current-nonce) u100)) })
    
    ;; Increment nonce and total volume
    (var-set settlement-nonce (+ current-nonce u1))
    (var-set total-volume (+ (var-get total-volume) amount))
    
    (ok current-nonce)
  )
)

;; Complete settlement with Bitcoin proof
(define-public (complete-settlement 
  (settlement-id uint)
  (btc-txid (buff 32)))
  (let
    (
      (settlement (unwrap! (get-settlement settlement-id) err-settlement-not-found))
      (receiver-balance (get balance (get-user-balance (get receiver settlement))))
      (current-block burn-block-height)
      (settlement-block (get block-height settlement))
    )
    (asserts! (not (var-get contract-paused)) err-paused)
    (asserts! (not (get settled settlement)) err-already-settled)
    (asserts! (is-validator tx-sender) err-not-authorized)
    (asserts! (< (- current-block settlement-block) settlement-timeout) err-settlement-expired)
    
    ;; Update settlement as complete
    (map-set settlements
      { settlement-id: settlement-id }
      (merge settlement { 
        settled: true,
        btc-txid: (some btc-txid)
      }))
    
    ;; Credit receiver
    (map-set user-balances
      { user: (get receiver settlement) }
      { balance: (+ receiver-balance (get amount settlement)) })
    
    (ok true)
  )
)

;; Refund expired settlement
(define-public (refund-settlement (settlement-id uint))
  (let
    (
      (settlement (unwrap! (get-settlement settlement-id) err-settlement-not-found))
      (sender-balance (get balance (get-user-balance (get sender settlement))))
      (current-block burn-block-height)
      (settlement-block (get block-height settlement))
      (fee (calculate-fee (get amount settlement)))
      (refund-amount (+ (get amount settlement) fee))
    )
    (asserts! (not (get settled settlement)) err-already-settled)
    (asserts! (or (is-eq tx-sender (get sender settlement)) (is-validator tx-sender)) err-not-authorized)
    (asserts! (>= (- current-block settlement-block) settlement-timeout) err-settlement-expired)
    
    ;; Mark as settled to prevent double refund
    (map-set settlements
      { settlement-id: settlement-id }
      (merge settlement { settled: true }))
    
    ;; Refund sender
    (map-set user-balances
      { user: (get sender settlement) }
      { balance: (+ sender-balance refund-amount) })
    
    (ok refund-amount)
  )
)

;; Admin Functions

(define-public (add-validator (validator principal))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (map-set authorized-validators
      { validator: validator }
      { authorized: true })
    (ok true)
  )
)

(define-public (remove-validator (validator principal))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (map-set authorized-validators
      { validator: validator }
      { authorized: false })
    (ok true)
  )
)

(define-public (set-fee-percentage (new-fee uint))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (asserts! (<= new-fee u1000) err-invalid-amount) ;; Max 10%
    (var-set fee-percentage new-fee)
    (ok true)
  )
)

(define-public (toggle-pause)
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (var-set contract-paused (not (var-get contract-paused)))
    (ok (var-get contract-paused))
  )
)

;; Emergency withdrawal (owner only)
(define-public (emergency-withdraw (amount uint))
  (begin
    (asserts! (is-contract-owner) err-owner-only)
    (asserts! (var-get contract-paused) err-not-authorized)
    (as-contract (stx-transfer? amount tx-sender contract-owner))
  )
)