//
//  GameManager.swift
//  IDSN533 MyHealerSuck
//
//  Created by Kim Lam on 11/11/26.
//  sound by jingyi

import SwiftUI
import Combine
internal import GameplayKit

struct GhostTheft: Identifiable {
    let id: UUID // The teammate who lost their last HP.
    let card: HealerCard
}

@MainActor
class GameManager: ObservableObject {

    @Published var inspectedTeammate: Teammate? = nil

    @Published var teammates: [Teammate] = [
        Teammate(character: .vampireAssassin, hp: 3),
        Teammate(character: .knight, hp: 3),
        Teammate(character: .drBoomBoom, hp: 3)
    ]

    @Published var bonkHP: Int = 5

    @Published var availableCards: [HealerCard] = [
        .heal,
        .reverse,
        .doNothing
    ]

    @Published private(set) var snackBreaksTaken: [UUID: Int] = [:]
    let maxSnackBreaks: Int = 3

    func snackBreakCount(for teammate: Teammate) -> Int {
        snackBreaksTaken[teammate.id, default: 0]
    }

    @Published private(set) var pendingThefts: [GhostTheft] = []
    private(set) var stolenCards: [UUID: HealerCard] = [:]
    func finishGhostTheft(_ id: UUID) {
        guard pendingThefts.contains(where: { $0.id == id }) else { return }
        pendingThefts.removeAll { $0.id == id }
        AudioManager.shared.playEffect(named: "ghost_steal")
    }

    @Published var encounterNumber: Int = 1

    // MARK: - Win and Lose State

    @Published var isGameOver: Bool = false
    @Published var didPlayerWin: Bool = false

    // MARK: - Step-by-Step Resolution

    @Published var isResolving: Bool = false
    @Published var activeResolvingIndex: Int = 0
    @Published var cardsFlipped: Bool = false
    @Published var resolutionBannerText: String = ""
    @Published var coinFlipResultText: String? = nil

    // MARK: - Turn-Wide Modifiers & KO Tracking

    private var roundParticipants: [UUID] = []
    private var deathReasons: [UUID: String] = [:]
    private var deferGhostForActorID: UUID? = nil

    private var doubleDamageTeammateIDs: Set<UUID> = []
    private var doubleHealTeammateIDs: Set<UUID> = []
    private var bonkShielded: Bool = false
    private var bonkDoubleHeal: Bool = false
    private var tankTeammateID: UUID? = nil
    private var tankReversed: Bool = false
    private var saviorTeammateID: UUID? = nil
    private var saviorReversed: Bool = false

    // Per-step feedback accumulators
    private var stepDamageTaken: [UUID: Int] = [:]
    private var stepHealReceived: [UUID: Int] = [:]
    private var stepBannerNotes: [String] = []

    // MARK: - Bonk Effects

    @Published var bonkIsFlashingHit: Bool = false
    @Published var bonkDamagePopup: String? = nil

    // MARK: - Teammate State

    var ghostCount: Int {
        teammates.filter { $0.isGhost }.count
    }

    var livingTeammates: [Teammate] {
        teammates.filter { !$0.isGhost }
    }

    var allLivingAssigned: Bool {
        !livingTeammates.isEmpty
            && livingTeammates.allSatisfy {
                $0.assignedCard != nil
            }
    }

    var hasMoreLivingTeammatesToResolve: Bool {
        let nextIndex = activeResolvingIndex + 1

        guard nextIndex < teammates.count else {
            return false
        }

        return teammates[nextIndex..<teammates.count].contains {
            roundParticipants.contains($0.id)
        }
    }

    // MARK: - Drag and Drop Healer Actions

    func assignCard(
        card: HealerCard,
        to teammate: Teammate
    ) {
        guard !teammate.isGhost, !stolenCards.values.contains(card) else { return }

        if teammate.assignedCard == card {
            return
        }

        for existing in teammates
        where existing.assignedCard == card {
            existing.assignedCard = nil
        }

        if let handIndex = availableCards.firstIndex(of: card) {
            availableCards.remove(at: handIndex)
        }

        if let previousCard = teammate.assignedCard {
            availableCards.append(previousCard)
        }

        teammate.assignedCard = card
        HapticsManager.shared.cardPlaced()
        AudioManager.shared.playEffect(named: "card_place")
    }

    func unassignCard(from teammate: Teammate) {
        guard let card = teammate.assignedCard else {
            return
        }

        teammate.assignedCard = nil
        availableCards.append(card)

        HapticsManager.shared.cardPlaced()
        AudioManager.shared.playEffect(named: "card_return")
    }

    func returnToHand(card: HealerCard) {
        guard !stolenCards.values.contains(card) else { return }
        let wasAssigned = teammates.contains {
            $0.assignedCard == card
        }

        for teammate in teammates
        where teammate.assignedCard == card {
            teammate.assignedCard = nil
        }

        if !availableCards.contains(card) {
            availableCards.append(card)
        }

        if wasAssigned {
            HapticsManager.shared.cardPlaced()
            AudioManager.shared.playEffect(named: "card_return")
        }
    }

    // MARK: - Start Encounter

    func resolveEncounter() {
        guard !isResolving && !isGameOver else {
            return
        }

        clearTurnWideEffects()
        roundParticipants = livingTeammates.map { $0.id }

        // All living teammates select their move.
        for teammate in livingTeammates {
            _ = teammate.resolveSelectedMove(
                allTeammates: teammates,
                bonkHP: bonkHP
            )
        }

        // Activate turn-wide effects before anyone resolves.
        setupTurnWideEffects()

        guard let firstIndex = teammates.firstIndex(
            where: { roundParticipants.contains($0.id) }
        ) else {
            return
        }

        AudioManager.shared.playEffect(named: "round_start")

        withAnimation(
            .spring(response: 0.45, dampingFraction: 0.8)
        ) {
            isResolving = true
        }

        presentAndResolveTeammate(at: firstIndex)

        inspectedTeammate = nil
    }

    private func setupTurnWideEffects() {
        for teammate in livingTeammates {
            guard let move = teammate.chosenMove else { continue }
            let isReversed = (teammate.assignedCard ?? .doNothing) == .reverse

            switch move.effect {
            case .removeArmor:
                if isReversed {
                    doubleHealTeammateIDs.insert(teammate.id)
                } else {
                    doubleDamageTeammateIDs.insert(teammate.id)
                }
            case .holyShield:
                if isReversed {
                    bonkDoubleHeal = true
                } else {
                    bonkShielded = true
                }
            case .tank:
                if isReversed {
                    tankReversed = true
                } else {
                    tankTeammateID = teammate.id
                }
            case .accidentalSavior:
                if isReversed {
                    saviorReversed = true
                } else {
                    saviorTeammateID = teammate.id
                }
            default:
                break
            }
        }
    }

    private func clearTurnWideEffects() {
        roundParticipants.removeAll()
        deathReasons.removeAll()
        deferGhostForActorID = nil
        doubleDamageTeammateIDs.removeAll()
        doubleHealTeammateIDs.removeAll()
        bonkShielded = false
        bonkDoubleHeal = false
        tankTeammateID = nil
        tankReversed = false
        saviorTeammateID = nil
        saviorReversed = false
        stepDamageTaken.removeAll()
        stepHealReceived.removeAll()
        stepBannerNotes.removeAll()
    }

    func advanceResolutionStep() {
        if isGameOver {
            withAnimation {
                isResolving = false
            }
            return
        }

        let nextStartIndex = activeResolvingIndex + 1

        if nextStartIndex < teammates.count,
           let nextIndex = teammates[
               nextStartIndex..<teammates.count
           ].firstIndex(where: { roundParticipants.contains($0.id) }) {

            presentAndResolveTeammate(at: nextIndex)
        } else {
            finishEncounterRound()
        }
    }

    private func presentAndResolveTeammate(at index: Int) {
        for mate in teammates {
            mate.floatingFeedback = nil
            mate.isFlashingHit = false
        }

        stepDamageTaken.removeAll()
        stepHealReceived.removeAll()
        stepBannerNotes.removeAll()

        bonkDamagePopup = nil
        bonkIsFlashingHit = false

        activeResolvingIndex = index
        cardsFlipped = false
        coinFlipResultText = nil

        let previousBonkHP = bonkHP
        let previousHP = teammates.map { $0.hp }

        withAnimation(
            .spring(response: 0.5, dampingFraction: 0.75)
        ) {
            cardsFlipped = true
            applyMoveEffect(for: teammates[index])
        }

        // One result cue per move, including group attacks.
        if checkGameOverConditions() {
            HapticsManager.shared.gameOver(
                won: didPlayerWin
            )
        } else if bonkHP < previousBonkHP
            || zip(teammates, previousHP).contains(
                where: { $0.0.hp < $0.1 }
            ) {

            HapticsManager.shared.damage()
        } else if bonkHP > previousBonkHP
            || zip(teammates, previousHP).contains(
                where: { $0.0.hp > $0.1 }
            ) {
            HapticsManager.shared.heal()
        } else {
            HapticsManager.shared.cardPlaced()
        }
    }

    private func finishEncounterRound() {
        AudioManager.shared.playEffect(named: "round_end")
        clearTurnWideEffects()

        withAnimation(
            .spring(response: 0.45, dampingFraction: 0.8)
        ) {
            isResolving = false
            cardsFlipped = false
            coinFlipResultText = nil
            encounterNumber += 1

            for teammate in teammates {
                teammate.prepareNextTurn()
            }

            // A new ghost already has its first theft queued. Two ghosts end the game.
            if pendingThefts.isEmpty, let ghostID = stolenCards.keys.first,
               let nextCard = HealerCard.allCases.filter({ !stolenCards.values.contains($0) }).randomElement() {
                stolenCards[ghostID] = nextCard
                pendingThefts.append(GhostTheft(id: ghostID, card: nextCard))
            }
            availableCards = HealerCard.allCases.filter { !stolenCards.values.contains($0) }
        }
    }

    private func addStepBannerNote(_ note: String) {
        if !stepBannerNotes.contains(note) {
            stepBannerNotes.append(note)
        }
    }

    // MARK: - Core Effects and Healer Steps

    private func applyMoveEffect(for actor: Teammate) {
        // If this teammate was KO'd earlier in the same encounter, explain how they died.
        if actor.isGhost {
            actor.feedbackIsHeal = false
            actor.floatingFeedback = "KO'd!"
            if let reason = deathReasons[actor.id] {
                resolutionBannerText = "\(actor.name) was KO'd earlier this round (\(reason))!"
            } else {
                resolutionBannerText = "\(actor.name) was already KO'd this round and became a Ghost!"
            }
            return
        }

        guard let move = actor.chosenMove else {
            return
        }

        let response = actor.assignedCard ?? .doNothing
        let isReversed = response == .reverse
        let hasHealCard = response == .heal
        var isSnackBreakInstantKO = false

        if isReversed {
            AudioManager.shared.playEffect(named: "reverse")
        }

        actor.stateMachine?.enter(
            TeammateActingState.self
        )

        // Defer ghosting if the Heal card will run after their move.
        deferGhostForActorID = hasHealCard ? actor.id : nil

        // Resolve the teammate's effect.
        switch move.effect {
        case .attack(let dmg):
            if isReversed {
                healBonk(amount: dmg)
                resolutionBannerText =
                    "Reverse turns \(actor.name)'s attack into +\(dmg) HP for Bonk!"
            } else {
                damageBonk(amount: dmg, source: "\(actor.name)'s Attack")
                resolutionBannerText =
                    "\(actor.name) hits Bonk for \(dmg)!"
            }

        case .mightySwing:
            if isReversed {
                healBonk(amount: 2)
                resolutionBannerText =
                    "Reverse turns Mighty Swing into +2 HP for Bonk!"
            } else {
                damageBonk(amount: 2, source: "Mighty Swing")
                resolutionBannerText =
                    "Knight lands Mighty Swing for 2 damage!"
            }

        case .rally:
            if isReversed {
                healBonk(amount: 3)
                resolutionBannerText =
                    "Reverse turns Rally into +3 HP for Bonk!"
            } else {
                damageBonk(amount: 3, source: "Rally")
                resolutionBannerText =
                    "Rally deals 3 massive damage to Bonk!"
            }

        case .bigBomb:
            if isReversed {
                for ally in livingTeammates {
                    healTeammate(ally, amount: 1)
                }

                resolutionBannerText =
                    "Reverse turns BIG Bomb into +1 HP for all living allies!"
            } else {
                for ally in livingTeammates {
                    damageTeammate(ally, amount: 1, source: "BIG Bomb")
                }

                resolutionBannerText =
                    "BIG Bomb hits all living allies for 1 damage!"
            }

        case .friendlyFizzle:
            if isReversed {
                for ally in livingTeammates {
                    damageTeammate(ally, amount: 1, source: "Reversed Friendly Fizzle")
                }

                resolutionBannerText =
                    "Reverse turns Friendly Fizzle into 1 damage to all allies!"
            } else {
                for ally in livingTeammates {
                    healTeammate(ally, amount: 1)
                }

                resolutionBannerText =
                    "Healing bombs! All living allies heal 1 HP!"
            }

        case .miscalculation:
            let isHeads = actor.deck.flipCoin()

            coinFlipResultText = isHeads
                ? "Coin: Heads!"
                : "Coin: Tails!"

            if isHeads {
                if isReversed {
                    for ally in livingTeammates {
                        healTeammate(ally, amount: 1)
                    }

                    resolutionBannerText =
                        "Heads + Reverse! Miscalculation heals all living allies for 1!"
                } else {
                    for ally in livingTeammates {
                        damageTeammate(ally, amount: 1, source: "Miscalculation")
                    }

                    resolutionBannerText =
                        "Heads! Miscalculation hits all living allies for 1!"
                }
            } else {
                resolutionBannerText =
                    "Tails! Nothing happens."
            }

        case .hotPotato:
            let isHeads = actor.deck.flipCoin()

            coinFlipResultText = isHeads
                ? "Coin: Heads!"
                : "Coin: Tails!"

            let targetAlly = livingTeammates.first(
                where: { $0.id != actor.id }
            ) ?? actor

            if isHeads {
                if isReversed {
                    healTeammate(targetAlly, amount: 1)
                    resolutionBannerText =
                        "Heads + Reverse! Hot Potato heals \(targetAlly.name) for 1!"
                } else {
                    damageTeammate(targetAlly, amount: 1, source: "Hot Potato")
                    resolutionBannerText =
                        "Heads! Hot Potato explodes on \(targetAlly.name)!"
                }
            } else {
                if isReversed {
                    healBonk(amount: 1)
                    resolutionBannerText =
                        "Tails + Reverse! Hot Potato heals Bonk for 1!"
                } else {
                    damageBonk(amount: 1, source: "Hot Potato")
                    resolutionBannerText =
                        "Tails! Hot Potato hits Bonk for 1!"
                }
            }

        case .noodleLegs:
            if isReversed {
                healTeammate(actor, amount: 2)
                resolutionBannerText =
                    "Reverse turns self-damage into +2 HP for \(actor.name)!"
            } else {
                damageTeammate(actor, amount: 2, allowRedirect: false, source: "Noodle Legs")
                resolutionBannerText =
                    "\(actor.name) takes 2 self-damage!"
            }

        case .explosiveApology:
            let lowestAlly = livingTeammates
                .filter { $0.id != actor.id }
                .min(by: { $0.hp < $1.hp }) ?? actor

            if isReversed {
                healTeammate(actor, amount: 2)
                damageTeammate(lowestAlly, amount: 1, source: "Reversed Explosive Apology")
                resolutionBannerText =
                    "Reverse! \(actor.name) heals 2 HP and \(lowestAlly.name) takes 1 damage!"
            } else {
                damageTeammate(actor, amount: 2, allowRedirect: false, source: "Explosive Apology")
                healTeammate(lowestAlly, amount: 1)
                resolutionBannerText =
                    "\(actor.name) takes 2 damage and heals \(lowestAlly.name) for +1 HP!"
            }

        case .oopsTheresARock:
            if isReversed {
                healTeammate(actor, amount: 1)
                resolutionBannerText =
                    "Reverse turns the rock trip into +1 HP for \(actor.name)!"
            } else {
                damageTeammate(actor, amount: 1, allowRedirect: false, source: "Tripping on a rock")
                resolutionBannerText =
                    "\(actor.name) trips on a rock and takes 1 damage!"
            }

        case .bodySlam:
            if isReversed {
                healBonk(amount: 1)
                healTeammate(actor, amount: 1)
                resolutionBannerText =
                    "Reverse turns Body Slam into +1 HP for both Bonk and Knight!"
            } else {
                damageBonk(amount: 1, source: "Body Slam")
                damageTeammate(actor, amount: 1, allowRedirect: false, source: "Body Slam")
                resolutionBannerText =
                    "Body Slam! 1 damage to Bonk and 1 to Knight!"
            }

        case .missedThrow:
            let targetAlly = livingTeammates.first(
                where: { $0.id != actor.id }
            ) ?? actor

            if isReversed {
                healTeammate(targetAlly, amount: 1)
                resolutionBannerText =
                    "Reverse turns Missed Throw into +1 HP for \(targetAlly.name)!"
            } else {
                damageTeammate(targetAlly, amount: 1, source: "Missed Throw")
                resolutionBannerText =
                    "Missed Throw hits \(targetAlly.name) for 1 damage!"
            }

        case .omnivamp:
            let targetAlly = livingTeammates.first(
                where: { $0.id != actor.id }
            ) ?? actor

            if isReversed {
                healTeammate(targetAlly, amount: 1)
                damageTeammate(actor, amount: 1, allowRedirect: false, source: "Reversed Omnivamp")
                resolutionBannerText =
                    "Reverse flips Omnivamp: \(targetAlly.name) heals 1 and Vampire takes 1!"
            } else {
                damageTeammate(targetAlly, amount: 1, source: "Omnivamp")
                healTeammate(actor, amount: 1)
                resolutionBannerText =
                    "Omnivamp bites \(targetAlly.name) for 1 and heals Vampire!"
            }

        case .healingPotion:
            if isReversed {
                damageTeammate(actor, amount: 1, allowRedirect: false, source: "Reversed Healing Potion")
                resolutionBannerText =
                    "Reverse turns Healing Potion into 1 damage!"
            } else {
                healTeammate(actor, amount: 1)
                resolutionBannerText =
                    "\(actor.name) drinks Healing Potion (+1 HP)!"
            }

        case .snackBreak:
            if isReversed {
                resolutionBannerText =
                    "Reverse cancels \(actor.name)'s Snack Break!"
            } else {
                let updatedCount = snackBreakCount(for: actor) + 1
                snackBreaksTaken[actor.id] = updatedCount

                actor.feedbackIsHeal = false
                actor.floatingFeedback = "🍪 \(updatedCount)/\(maxSnackBreaks)"

                if updatedCount >= maxSnackBreaks {
                    // Instant KO: cannot be saved by the Heal card.
                    isSnackBreakInstantKO = true
                    deferGhostForActorID = nil

                    let remainingHP = actor.hp
                    if remainingHP > 0 {
                        damageTeammate(actor, amount: remainingHP, allowRedirect: false, source: "3 Snack Breaks")
                    } else if !(actor.stateMachine?.currentState is TeammateGhostState) {
                        finalizeGhost(actor, reason: "3 Snack Breaks")
                    }
                    resolutionBannerText =
                        "\(actor.name) took \(maxSnackBreaks)/\(maxSnackBreaks) snack breaks — instant KO!"
                } else {
                    AudioManager.shared.playEffect(named: "damage")
                    let remaining = maxSnackBreaks - updatedCount
                    let warning = remaining == 1 ? " — 1 more = instant KO!" : ""
                    resolutionBannerText =
                        "\(actor.name) takes a snack break (\(updatedCount)/\(maxSnackBreaks)\(warning))!"
                }
            }

        case .removeArmor:
            resolutionBannerText = isReversed
                ? "Reverse! \(actor.name) receives double healing this turn!"
                : "\(actor.name) removes armor and takes double damage this turn!"

        case .holyShield:
            resolutionBannerText = isReversed
                ? "Reverse! Bonk receives double healing this turn!"
                : "Holy Shield protects Bonk from all damage this turn!"

        case .tank:
            resolutionBannerText = isReversed
                ? "Reverse! Damage intended for allies heals them this turn!"
                : "\(actor.name) tanks all damage intended for allies this turn!"

        case .accidentalSavior:
            resolutionBannerText = isReversed
                ? "Reverse! Damage intended for Bonk heals Bonk this turn!"
                : "\(actor.name) takes all damage intended for Bonk this turn!"
        }

        // Apply the Healer's Heal Card AFTER all damage in this step (unless KO'd by 3 snacks).
        deferGhostForActorID = nil

        if hasHealCard && !isSnackBreakInstantKO {
            healTeammate(actor, amount: 1, allowReviveFromZero: true)
            addStepBannerNote("+1 HP healed!")
        }

        if !stepBannerNotes.isEmpty {
            resolutionBannerText += " (" + stepBannerNotes.joined(separator: " · ") + ")"
        }

        // Finalize ghost and trigger card theft if the actor is still at 0 HP after healing.
        let isAlreadyInGhostState = actor.stateMachine?.currentState is TeammateGhostState
        if actor.hp <= 0 && !isAlreadyInGhostState {
            finalizeGhost(actor, reason: deathReasons[actor.id] ?? move.title)
        }
    }

    // MARK: - Damage and Healing

    private func damageTeammate(
        _ teammate: Teammate,
        amount: Int,
        allowRedirect: Bool = true,
        source: String = "damage"
    ) {
        guard !teammate.isGhost else { return }

        // Reverse + Tank: heal whoever was supposed to be harmed instead.
        if allowRedirect && tankReversed {
            addStepBannerNote("Reversed Tank heals \(teammate.name)!")
            healTeammate(teammate, amount: amount)
            return
        }

        // Tank: redirect ally damage to Knight.
        if allowRedirect,
           let tankID = tankTeammateID,
           tankID != teammate.id,
           let tank = teammates.first(where: { $0.id == tankID && !$0.isGhost }) {
            addStepBannerNote("\(tank.name) tanked damage for \(teammate.name)!")
            damageTeammate(
                tank,
                amount: amount,
                allowRedirect: false,
                source: "Tanking \(source) for \(teammate.name)"
            )
            return
        }

        // Remove Armor: double incoming damage.
        let hasDoubleDamage = doubleDamageTeammateIDs.contains(teammate.id)
        let finalAmount = hasDoubleDamage ? amount * 2 : amount

        if hasDoubleDamage {
            addStepBannerNote("\(teammate.name) took double damage (-\(finalAmount))!")
        }

        let previousHP = teammate.hp
        teammate.hp = max(0, teammate.hp - finalAmount)
        guard teammate.hp < previousHP else { return }

        AudioManager.shared.playEffect(named: "damage")
        let totalStepDamage = (stepDamageTaken[teammate.id] ?? 0) + finalAmount
        stepDamageTaken[teammate.id] = totalStepDamage
        teammate.feedbackIsHeal = false
        teammate.floatingFeedback = "-\(totalStepDamage)"

        withAnimation(
            .easeInOut(duration: 0.12)
                .repeatCount(4, autoreverses: true)
        ) {
            teammate.isFlashingHit = true
        }

        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.6
        ) {
            teammate.isFlashingHit = false
        }

        if teammate.hp == 0 {
            deathReasons[teammate.id] = source
            if deferGhostForActorID != teammate.id {
                finalizeGhost(teammate, reason: source)
            }
        }
    }

    private func finalizeGhost(_ teammate: Teammate, reason: String) {
        guard !(teammate.stateMachine?.currentState is TeammateGhostState) else { return }

        deathReasons[teammate.id] = reason
        if let card = teammate.assignedCard {
            stolenCards[teammate.id] = card
            pendingThefts.append(GhostTheft(id: teammate.id, card: card))
        }
        teammate.stateMachine?.enter(
            TeammateGhostState.self
        )
        AudioManager.shared.playEffect(named: "ghost_appear")
    }

    private func healTeammate(
        _ teammate: Teammate,
        amount: Int,
        allowReviveFromZero: Bool = false
    ) {
        if !allowReviveFromZero {
            guard !teammate.isGhost else { return }
        } else {
            guard !(teammate.stateMachine?.currentState is TeammateGhostState) else { return }
        }

        // Reverse + Remove Armor: double incoming healing.
        let hasDoubleHeal = doubleHealTeammateIDs.contains(teammate.id)
        let finalAmount = hasDoubleHeal ? amount * 2 : amount

        if hasDoubleHeal {
            addStepBannerNote("\(teammate.name) received double healing (+\(finalAmount))!")
        }

        let previousHP = teammate.hp

        teammate.hp = min(
            teammate.maxHp,
            teammate.hp + finalAmount
        )

        let totalStepHeal = (stepHealReceived[teammate.id] ?? 0) + finalAmount
        stepHealReceived[teammate.id] = totalStepHeal
        teammate.feedbackIsHeal = true
        teammate.floatingFeedback = "+\(totalStepHeal) ♥"

        // Only play the healing effect when HP actually increases.
        if teammate.hp > previousHP {
            AudioManager.shared.playEffect(named: "heal")
        }
    }

    private func damageBonk(amount: Int, source: String = "attack") {
        // Reverse + Accidental Savior: heal Bonk instead of harming.
        if saviorReversed {
            addStepBannerNote("Reversed Accidental Savior healed Bonk!")
            healBonk(amount: amount)
            return
        }

        // Holy Shield: Bonk takes no damage this turn.
        if bonkShielded {
            addStepBannerNote("Blocked by Holy Shield!")
            bonkDamagePopup = "BLOCKED"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                self.bonkDamagePopup = nil
            }
            return
        }

        // Accidental Savior: redirect Bonk's damage to Vampire.
        if let saviorID = saviorTeammateID,
           let savior = teammates.first(where: { $0.id == saviorID && !$0.isGhost }) {
            addStepBannerNote("\(savior.name) took the hit for Bonk!")
            damageTeammate(
                savior,
                amount: amount,
                allowRedirect: false,
                source: "Accidental Savior blocking \(source)"
            )
            return
        }

        let previousHP = bonkHP
        bonkHP = max(0, bonkHP - amount)
        guard bonkHP < previousHP else { return }

        AudioManager.shared.playEffect(named: "bonk_hit")
        bonkDamagePopup = "-\(amount)"

        withAnimation(
            .easeInOut(duration: 0.12)
                .repeatCount(4, autoreverses: true)
        ) {
            bonkIsFlashingHit = true
        }

        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.6
        ) {
            self.bonkIsFlashingHit = false
            self.bonkDamagePopup = nil
        }
    }

    private func healBonk(amount: Int) {
        // Reverse + Holy Shield: Bonk receives double healing.
        let finalAmount = bonkDoubleHeal ? amount * 2 : amount

        if bonkDoubleHeal {
            addStepBannerNote("Bonk received double healing (+\(finalAmount))!")
        }

        let previousHP = bonkHP
        bonkHP = min(5, bonkHP + finalAmount)
        guard bonkHP > previousHP else { return }

        AudioManager.shared.playEffect(named: "heal")
        bonkDamagePopup = "+\(finalAmount) ♥"

        DispatchQueue.main.asyncAfter(
            deadline: .now() + 0.6
        ) {
            self.bonkDamagePopup = nil
        }
    }

    // MARK: - Win and Loss Checks

    @discardableResult
    private func checkGameOverConditions() -> Bool {
        // Prevent duplicate battle records.
        if isGameOver { return true }

        if bonkHP <= 0 {
            didPlayerWin = true
            isGameOver = true
            resolutionBannerText = "BONK IS DEFEATED!"
            AudioManager.shared.playEffect(named: "victory")
            GameRecordStore.shared.record(
                didWin: true,
                rounds: encounterNumber,
                survivingIdiots: livingTeammates.count
            )
            return true
        }

        if ghostCount >= 2 {
            didPlayerWin = false
            isGameOver = true
            resolutionBannerText =
                "2 Idiots became Ghosts!"
            AudioManager.shared.playEffect(named: "defeat")
            GameRecordStore.shared.record(
                didWin: false,
                rounds: encounterNumber,
                survivingIdiots: livingTeammates.count
            )
            return true
        }

        return false
    }

    // MARK: - Reset

    func resetGame() {
        withAnimation {
            clearTurnWideEffects()
            snackBreaksTaken.removeAll()
            pendingThefts.removeAll()
            stolenCards.removeAll()
            bonkHP = 5
            encounterNumber = 1

            isGameOver = false
            didPlayerWin = false
            isResolving = false
            cardsFlipped = false
            coinFlipResultText = nil

            bonkIsFlashingHit = false
            bonkDamagePopup = nil

            for teammate in teammates {
                teammate.resetForNewGame()
            }

            availableCards = [
                .heal,
                .reverse,
                .doNothing
            ]
        }
        inspectedTeammate = nil
    }
}
