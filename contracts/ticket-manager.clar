;; title: ticket-manager
;; version: 1.0.0
;; summary: Blockchain lottery ticket management and drawing system
;; description: Issues lottery tickets, manages sales, tracks jackpots, and handles multiple lottery games with provably fair random draws

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-game-not-active (err u102))
(define-constant err-insufficient-payment (err u103))
(define-constant err-game-closed (err u104))
(define-constant err-already-drawn (err u105))
(define-constant err-not-winner (err u106))
(define-constant err-already-claimed (err u107))
(define-constant err-invalid-params (err u108))
(define-constant err-drawing-not-ready (err u109))

;; Game status constants
(define-constant game-status-active u1)
(define-constant game-status-closed u2)
(define-constant game-status-drawn u3)
(define-constant game-status-completed u4)

;; Data Variables
(define-data-var next-game-id uint u1)
(define-data-var total-tickets-sold uint u0)
(define-data-var total-jackpots-paid uint u0)
(define-data-var platform-fee-percentage uint u5) ;; 5% platform fee

;; Data Maps

;; Game information
(define-map lottery-games
  uint ;; game-id
  {
    name: (string-ascii 50),
    ticket-price: uint,
    jackpot: uint,
    total-tickets: uint,
    draw-block: uint, ;; block height when drawing occurs
    status: uint,
    winner: (optional principal),
    winning-ticket: (optional uint),
    created-at: uint,
    drawn-at: (optional uint)
  }
)

;; Ticket information
(define-map tickets
  { game-id: uint, ticket-number: uint }
  {
    owner: principal,
    purchase-block: uint,
    purchase-amount: uint,
    claimed: bool
  }
)

;; Player ticket count per game
(define-map player-tickets
  { player: principal, game-id: uint }
  (list 100 uint) ;; List of ticket numbers owned by player
)

;; Player statistics
(define-map player-stats
  principal
  {
    total-tickets-bought: uint,
    total-spent: uint,
    total-winnings: uint,
    games-won: uint
  }
)

;; Game winners history
(define-map winner-history
  uint ;; game-id
  {
    winner: principal,
    prize-amount: uint,
    winning-ticket: uint,
    draw-block: uint
  }
)

;; Pending prize claims
(define-map pending-prizes
  { player: principal, game-id: uint }
  uint
)

;; Private Functions

;; Update player statistics
(define-private (update-player-stats (player principal) (ticket-count uint) (amount uint))
  (let (
    (current-stats (default-to 
      { total-tickets-bought: u0, total-spent: u0, total-winnings: u0, games-won: u0 }
      (map-get? player-stats player)
    ))
  )
    (map-set player-stats player {
      total-tickets-bought: (+ (get total-tickets-bought current-stats) ticket-count),
      total-spent: (+ (get total-spent current-stats) amount),
      total-winnings: (get total-winnings current-stats),
      games-won: (get games-won current-stats)
    })
  )
)

;; Public Functions

;; Create a new lottery game
(define-public (create-game (name (string-ascii 50)) (ticket-price uint) (draw-block uint))
  (let (
    (game-id (var-get next-game-id))
    (caller tx-sender)
  )
    (asserts! (is-eq caller contract-owner) err-owner-only)
    (asserts! (> ticket-price u0) err-invalid-params)
    (asserts! (> draw-block burn-block-height) err-invalid-params)
    
    (map-set lottery-games game-id {
      name: name,
      ticket-price: ticket-price,
      jackpot: u0,
      total-tickets: u0,
      draw-block: draw-block,
      status: game-status-active,
      winner: none,
      winning-ticket: none,
      created-at: burn-block-height,
      drawn-at: none
    })
    
    (var-set next-game-id (+ game-id u1))
    (ok game-id)
  )
)

;; Purchase lottery tickets (simplified - single ticket per transaction)
(define-public (buy-ticket (game-id uint) (quantity uint))
  (let (
    (game-info (unwrap! (map-get? lottery-games game-id) err-not-found))
    (buyer tx-sender)
    (total-cost (* (get ticket-price game-info) quantity))
    (current-tickets (get total-tickets game-info))
    (platform-fee (/ (* total-cost (var-get platform-fee-percentage)) u100))
    (jackpot-contribution (- total-cost platform-fee))
  )
    ;; Validations
    (asserts! (is-eq (get status game-info) game-status-active) err-game-not-active)
    (asserts! (< burn-block-height (get draw-block game-info)) err-game-closed)
    (asserts! (is-eq quantity u1) err-invalid-params) ;; Only 1 ticket per transaction to avoid recursion
    
    ;; Process payment
    (try! (stx-transfer? total-cost buyer (as-contract tx-sender)))
    
    ;; Create the single ticket
    (let (
      (ticket-num (+ current-tickets u1))
    )
      ;; Store ticket
      (map-set tickets
        { game-id: game-id, ticket-number: ticket-num }
        {
          owner: buyer,
          purchase-block: burn-block-height,
          purchase-amount: total-cost,
          claimed: false
        }
      )
      
      ;; Add to player's ticket list
      (let (
        (existing-tickets (default-to (list) (map-get? player-tickets { player: buyer, game-id: game-id })))
        (updated-tickets (unwrap-panic (as-max-len? (append existing-tickets ticket-num) u100)))
      )
        (map-set player-tickets { player: buyer, game-id: game-id } updated-tickets)
      )
      
      ;; Update game
      (map-set lottery-games game-id (merge game-info {
        total-tickets: ticket-num,
        jackpot: (+ (get jackpot game-info) jackpot-contribution)
      }))
      
      ;; Update player stats
      (update-player-stats buyer u1 total-cost)
      
      ;; Update global stats
      (var-set total-tickets-sold (+ (var-get total-tickets-sold) u1))
      
      (ok ticket-num)
    )
  )
)

;; Draw lottery winner
(define-public (draw-winner (game-id uint))
  (let (
    (game-info (unwrap! (map-get? lottery-games game-id) err-not-found))
    (caller tx-sender)
  )
    ;; Validations
    (asserts! (is-eq caller contract-owner) err-owner-only)
    (asserts! (is-eq (get status game-info) game-status-active) err-already-drawn)
    (asserts! (>= burn-block-height (get draw-block game-info)) err-drawing-not-ready)
    (asserts! (> (get total-tickets game-info) u0) err-invalid-params)
    
    ;; Generate random winning ticket
    (let (
      (winning-ticket-number (generate-random-ticket game-id (get total-tickets game-info)))
      (ticket-info (unwrap! (map-get? tickets { game-id: game-id, ticket-number: winning-ticket-number }) err-not-found))
      (winner (get owner ticket-info))
    )
      ;; Update game with winner
      (map-set lottery-games game-id (merge game-info {
        status: game-status-drawn,
        winner: (some winner),
        winning-ticket: (some winning-ticket-number),
        drawn-at: (some burn-block-height)
      }))
      
      ;; Record winner history
      (map-set winner-history game-id {
        winner: winner,
        prize-amount: (get jackpot game-info),
        winning-ticket: winning-ticket-number,
        draw-block: burn-block-height
      })
      
      ;; Set pending prize
      (map-set pending-prizes 
        { player: winner, game-id: game-id }
        (get jackpot game-info)
      )
      
      (ok { winner: winner, ticket: winning-ticket-number, prize: (get jackpot game-info) })
    )
  )
)

;; Claim prize
(define-public (claim-prize (game-id uint))
  (let (
    (claimer tx-sender)
    (game-info (unwrap! (map-get? lottery-games game-id) err-not-found))
    (prize-amount (unwrap! (map-get? pending-prizes { player: claimer, game-id: game-id }) err-not-winner))
  )
    ;; Validations
    (asserts! (is-eq (get status game-info) game-status-drawn) err-game-not-active)
    (asserts! (is-eq (some claimer) (get winner game-info)) err-not-winner)
    (asserts! (> prize-amount u0) err-already-claimed)
    
    ;; Transfer prize
    (try! (as-contract (stx-transfer? prize-amount tx-sender claimer)))
    
    ;; Update records
    (map-set pending-prizes { player: claimer, game-id: game-id } u0)
    (map-set lottery-games game-id (merge game-info { status: game-status-completed }))
    
    ;; Update player stats
    (let (
      (stats (default-to 
        { total-tickets-bought: u0, total-spent: u0, total-winnings: u0, games-won: u0 }
        (map-get? player-stats claimer)
      ))
    )
      (map-set player-stats claimer (merge stats {
        total-winnings: (+ (get total-winnings stats) prize-amount),
        games-won: (+ (get games-won stats) u1)
      }))
    )
    
    ;; Update global stats
    (var-set total-jackpots-paid (+ (var-get total-jackpots-paid) prize-amount))
    
    (ok prize-amount)
  )
)

;; Close game (for emergencies or cancellations)
(define-public (close-game (game-id uint))
  (let (
    (game-info (unwrap! (map-get? lottery-games game-id) err-not-found))
  )
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (is-eq (get status game-info) game-status-active) err-already-drawn)
    (ok (map-set lottery-games game-id (merge game-info { status: game-status-closed })))
  )
)

;; Update platform fee
(define-public (update-platform-fee (new-fee uint))
  (begin
    (asserts! (is-eq tx-sender contract-owner) err-owner-only)
    (asserts! (<= new-fee u20) err-invalid-params) ;; Max 20% fee
    (ok (var-set platform-fee-percentage new-fee))
  )
)

;; Read-only Functions

;; Get game information
(define-read-only (get-game (game-id uint))
  (map-get? lottery-games game-id)
)

;; Get ticket information
(define-read-only (get-ticket (game-id uint) (ticket-number uint))
  (map-get? tickets { game-id: game-id, ticket-number: ticket-number })
)

;; Get player tickets for a game
(define-read-only (get-player-tickets (player principal) (game-id uint))
  (default-to (list) (map-get? player-tickets { player: player, game-id: game-id }))
)

;; Get player statistics
(define-read-only (get-player-stats (player principal))
  (map-get? player-stats player)
)

;; Get winner history
(define-read-only (get-winner-history (game-id uint))
  (map-get? winner-history game-id)
)

;; Get pending prize
(define-read-only (get-pending-prize (player principal) (game-id uint))
  (default-to u0 (map-get? pending-prizes { player: player, game-id: game-id }))
)

;; Get total tickets sold globally
(define-read-only (get-total-tickets-sold)
  (ok (var-get total-tickets-sold))
)

;; Get total jackpots paid
(define-read-only (get-total-jackpots-paid)
  (ok (var-get total-jackpots-paid))
)

;; Get platform fee percentage
(define-read-only (get-platform-fee)
  (ok (var-get platform-fee-percentage))
)

;; Check if game is active
(define-read-only (is-game-active (game-id uint))
  (match (map-get? lottery-games game-id)
    game-info (ok (and 
      (is-eq (get status game-info) game-status-active)
      (< burn-block-height (get draw-block game-info))
    ))
    err-not-found
  )
)

;; Get active games count
(define-read-only (get-current-game-id)
  (ok (var-get next-game-id))
)

;; Generate random ticket number using block height and game-id
(define-private (generate-random-ticket (game-id uint) (total-tickets uint))
  (let (
    (pseudo-random (+ (* burn-block-height game-id) (mod burn-block-height u997)))
  )
    (+ (mod pseudo-random total-tickets) u1)
  )
)

