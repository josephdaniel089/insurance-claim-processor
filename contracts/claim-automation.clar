;; Insurance Claim Automation Contract
;; Automated insurance claim processing system with parametric triggers and instant payouts

;; Constants
(define-constant CONTRACT-OWNER tx-sender)
(define-constant ERR-NOT-AUTHORIZED (err u100))
(define-constant ERR-INVALID-CLAIM (err u101))
(define-constant ERR-INSUFFICIENT-FUNDS (err u102))
(define-constant ERR-CLAIM-ALREADY-PROCESSED (err u103))
(define-constant ERR-POLICY-NOT-FOUND (err u104))
(define-constant ERR-CLAIM-EXPIRED (err u105))
(define-constant ERR-INVALID-PARAMETERS (err u106))
(define-constant ERR-PAYOUT-FAILED (err u107))

;; Data Variables
(define-data-var contract-paused bool false)
(define-data-var next-claim-id uint u1)
(define-data-var next-policy-id uint u1)
(define-data-var total-claims-processed uint u0)
(define-data-var total-payouts uint u0)

;; Data Maps
(define-map policies
    { policy-id: uint }
    {
        holder: principal,
        premium: uint,
        coverage-amount: uint,
        policy-type: (string-ascii 20),
        start-block: uint,
        end-block: uint,
        active: bool,
        deductible: uint
    }
)

(define-map claims
    { claim-id: uint }
    {
        policy-id: uint,
        claimant: principal,
        amount: uint,
        claim-type: (string-ascii 20),
        status: (string-ascii 10),
        submitted-at: uint,
        processed-at: (optional uint),
        parameters: (string-ascii 500),
        verified: bool
    }
)

(define-map policy-funds
    { policy-id: uint }
    { balance: uint }
)

(define-map claim-verifiers
    { verifier: principal }
    { authorized: bool }
)

(define-map parametric-triggers
    { policy-id: uint }
    {
        trigger-type: (string-ascii 20),
        threshold-value: uint,
        payout-percentage: uint,
        oracle-source: (string-ascii 50)
    }
)

;; Public Functions

;; Create a new insurance policy
(define-public (create-policy 
    (holder principal)
    (premium uint)
    (coverage-amount uint)
    (policy-type (string-ascii 20))
    (duration uint)
    (deductible uint))
    (let (
        (policy-id (var-get next-policy-id))
        (end-block (+ block-height duration))
    )
        (asserts! (> premium u0) ERR-INVALID-PARAMETERS)
        (asserts! (> coverage-amount u0) ERR-INVALID-PARAMETERS)
        (asserts! (> duration u0) ERR-INVALID-PARAMETERS)
        
        (map-set policies
            { policy-id: policy-id }
            {
                holder: holder,
                premium: premium,
                coverage-amount: coverage-amount,
                policy-type: policy-type,
                start-block: block-height,
                end-block: end-block,
                active: true,
                deductible: deductible
            }
        )
        
        (map-set policy-funds
            { policy-id: policy-id }
            { balance: u0 }
        )
        
        (var-set next-policy-id (+ policy-id u1))
        (ok policy-id)
    )
)

;; Fund a policy
(define-public (fund-policy (policy-id uint) (amount uint))
    (let (
        (policy (unwrap! (map-get? policies { policy-id: policy-id }) ERR-POLICY-NOT-FOUND))
        (current-funds (default-to { balance: u0 } (map-get? policy-funds { policy-id: policy-id })))
    )
        (asserts! (get active policy) ERR-INVALID-CLAIM)
        (asserts! (> amount u0) ERR-INVALID-PARAMETERS)
        
        (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))
        
        (map-set policy-funds
            { policy-id: policy-id }
            { balance: (+ (get balance current-funds) amount) }
        )
        
        (ok true)
    )
)

;; Submit a new claim
(define-public (submit-claim
    (policy-id uint)
    (amount uint)
    (claim-type (string-ascii 20))
    (parameters (string-ascii 500)))
    (let (
        (claim-id (var-get next-claim-id))
        (policy (unwrap! (map-get? policies { policy-id: policy-id }) ERR-POLICY-NOT-FOUND))
    )
        (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
        (asserts! (get active policy) ERR-INVALID-CLAIM)
        (asserts! (< block-height (get end-block policy)) ERR-CLAIM-EXPIRED)
        (asserts! (<= amount (get coverage-amount policy)) ERR-INVALID-CLAIM)
        (asserts! (>= amount (get deductible policy)) ERR-INVALID-CLAIM)
        (asserts! (or (is-eq tx-sender (get holder policy)) (is-eq tx-sender CONTRACT-OWNER)) ERR-NOT-AUTHORIZED)
        
        (map-set claims
            { claim-id: claim-id }
            {
                policy-id: policy-id,
                claimant: tx-sender,
                amount: amount,
                claim-type: claim-type,
                status: "pending",
                submitted-at: block-height,
                processed-at: none,
                parameters: parameters,
                verified: false
            }
        )
        
        (var-set next-claim-id (+ claim-id u1))
        (ok claim-id)
    )
)

;; Process a claim automatically
(define-public (process-claim (claim-id uint) (verification-data (string-ascii 500)))
    (let (
        (claim (unwrap! (map-get? claims { claim-id: claim-id }) ERR-INVALID-CLAIM))
        (policy (unwrap! (map-get? policies { policy-id: (get policy-id claim) }) ERR-POLICY-NOT-FOUND))
        (policy-funds-data (unwrap! (map-get? policy-funds { policy-id: (get policy-id claim) }) ERR-INSUFFICIENT-FUNDS))
    )
        (asserts! (not (var-get contract-paused)) ERR-NOT-AUTHORIZED)
        (asserts! (is-eq (get status claim) "pending") ERR-CLAIM-ALREADY-PROCESSED)
        (asserts! (>= (get balance policy-funds-data) (get amount claim)) ERR-INSUFFICIENT-FUNDS)
        
        ;; Verify claim based on parametric triggers
        (let (
            (verification-result (try! (verify-parametric-claim claim-id verification-data)))
        )
            (if verification-result
                (begin
                    ;; Execute payout
                    (try! (execute-payout claim-id))
                    
                    ;; Update claim status
                    (map-set claims
                        { claim-id: claim-id }
                        (merge claim {
                            status: "approved",
                            processed-at: (some block-height),
                            verified: true
                        })
                    )
                    
                    ;; Update statistics
                    (var-set total-claims-processed (+ (var-get total-claims-processed) u1))
                    (var-set total-payouts (+ (var-get total-payouts) (get amount claim)))
                    
                    (ok true)
                )
                (begin
                    ;; Reject claim
                    (map-set claims
                        { claim-id: claim-id }
                        (merge claim {
                            status: "rejected",
                            processed-at: (some block-height),
                            verified: false
                        })
                    )
                    
                    (ok false)
                )
            )
        )
    )
)

;; Set up parametric triggers for a policy
(define-public (set-parametric-trigger
    (policy-id uint)
    (trigger-type (string-ascii 20))
    (threshold-value uint)
    (payout-percentage uint)
    (oracle-source (string-ascii 50)))
    (let (
        (policy (unwrap! (map-get? policies { policy-id: policy-id }) ERR-POLICY-NOT-FOUND))
    )
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (asserts! (<= payout-percentage u100) ERR-INVALID-PARAMETERS)
        
        (map-set parametric-triggers
            { policy-id: policy-id }
            {
                trigger-type: trigger-type,
                threshold-value: threshold-value,
                payout-percentage: payout-percentage,
                oracle-source: oracle-source
            }
        )
        
        (ok true)
    )
)

;; Authorize claim verifier
(define-public (authorize-verifier (verifier principal))
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        
        (map-set claim-verifiers
            { verifier: verifier }
            { authorized: true }
        )
        
        (ok true)
    )
)

;; Emergency pause contract
(define-public (pause-contract)
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (var-set contract-paused true)
        (ok true)
    )
)

;; Resume contract
(define-public (resume-contract)
    (begin
        (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
        (var-set contract-paused false)
        (ok true)
    )
)

;; Private Functions

;; Verify parametric claim based on triggers
(define-private (verify-parametric-claim (claim-id uint) (verification-data (string-ascii 500)))
    (let (
        (claim (unwrap! (map-get? claims { claim-id: claim-id }) ERR-INVALID-CLAIM))
        (trigger (map-get? parametric-triggers { policy-id: (get policy-id claim) }))
    )
        (match trigger
            trigger-data
                ;; Simple verification logic based on trigger type
                (if (is-eq (get trigger-type trigger-data) "weather")
                    (ok true) ;; In real implementation, would verify weather data
                    (if (is-eq (get trigger-type trigger-data) "flight")
                        (ok true) ;; In real implementation, would verify flight data
                        (ok true) ;; Default approval for demo
                    )
                )
            (ok true) ;; No parametric trigger set, approve by default
        )
    )
)

;; Execute payout for approved claim
(define-private (execute-payout (claim-id uint))
    (let (
        (claim (unwrap! (map-get? claims { claim-id: claim-id }) ERR-INVALID-CLAIM))
        (policy-funds-data (unwrap! (map-get? policy-funds { policy-id: (get policy-id claim) }) ERR-INSUFFICIENT-FUNDS))
        (payout-amount (get amount claim))
    )
        ;; Transfer funds from contract to claimant
        (try! (as-contract (stx-transfer? payout-amount tx-sender (get claimant claim))))
        
        ;; Update policy funds
        (map-set policy-funds
            { policy-id: (get policy-id claim) }
            { balance: (- (get balance policy-funds-data) payout-amount) }
        )
        
        (ok true)
    )
)

;; Read-only Functions

;; Get policy details
(define-read-only (get-policy (policy-id uint))
    (map-get? policies { policy-id: policy-id })
)

;; Get claim details
(define-read-only (get-claim (claim-id uint))
    (map-get? claims { claim-id: claim-id })
)

;; Get policy funds
(define-read-only (get-policy-funds (policy-id uint))
    (map-get? policy-funds { policy-id: policy-id })
)

;; Get contract statistics
(define-read-only (get-contract-stats)
    {
        total-policies: (- (var-get next-policy-id) u1),
        total-claims: (- (var-get next-claim-id) u1),
        total-claims-processed: (var-get total-claims-processed),
        total-payouts: (var-get total-payouts),
        contract-paused: (var-get contract-paused)
    }
)

;; Check if verifier is authorized
(define-read-only (is-verifier-authorized (verifier principal))
    (default-to false (get authorized (map-get? claim-verifiers { verifier: verifier })))
)

;; Get parametric trigger for policy
(define-read-only (get-parametric-trigger (policy-id uint))
    (map-get? parametric-triggers { policy-id: policy-id })
)


;; title: claim-automation
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

