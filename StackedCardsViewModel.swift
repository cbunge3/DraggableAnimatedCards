import SwiftUI
import Observation

enum DragAxis {
    case none
    case horizontal
    case vertical
}

@Observable
final class StackedCardsViewModel {
    
    // MARK: - Data Source
    private var allCards: [GroupedPredictionCard] = []
    
    // MARK: - UI State
    var cards: [GroupedPredictionCard] = []
    
    // MARK: - Loading State
    var isLoading: Bool = true
    var preloadedColors: [String: (Color, Color)] = [:]
    
    var dragOffset: CGSize = .zero
    var topCardIndex: Int = 0
    var ghostProgress: CGFloat = 0.0
    var activePredictionIndex: Int = 0
    
    // MARK: - Physics State
    private var lockedAxis: DragAxis = .none
    
    // Animation & Feedback
    var isRecycling: Bool = false
    var wiggleTrigger: Int = 0
    
    // Overlays
    var showSuccessView: Bool = false
    var successTriggerValue: Int = 0
    var showNukeWarning: Bool = false
    var showShelterWarning: Bool = false
    var showUndoPopup: Bool = false
    var canUndo: Bool = false
    
    // Internal Logic
    private var isAnimatingDismiss = false
    private var lastHapticProgress: CGFloat = 0.0
    private var undoStack: [GroupedPredictionCard] = []
    var onReceiptCaptured: (() -> Void)?
    
    // MARK: - Tuning Parameters
    let maxVisibleCards = 3
    let cardOffsetStep: CGFloat = 25
    let cardScaleStep: CGFloat = 0.06
    let topCardDragScaleFactor: CGFloat = 0.1
    
    let verticalDragThreshold: CGFloat = 180
    let horizontalDragThreshold: CGFloat = 150
    let verticalResistanceThreshold: CGFloat = 0.6
    let resistanceFactor: CGFloat = 0.15
    
    var verticalResistancePoint: CGFloat { cardHeight * verticalResistanceThreshold }
    var cardWidth: CGFloat { UIScreen.width - 40 }
    var cardHeight: CGFloat { UIScreen.height * 0.75 }
    
    var isOverlayShowing: Bool { showSuccessView || showNukeWarning }
    
    // MARK: - Initialization
    
    init() {
        setupObservers() // ✅ Start listening
    }
    
    // MARK: - Data Loading
    func loadData() async {
        do {
            
            // 1. Fetch Raw Rows
            let rawPredictions = try await SupabaseService.shared.fetchPredictions()
            
            // 2. Grouping Logic
            let groupedDictionary = Dictionary(grouping: rawPredictions) { (prediction) -> String in
                "\(prediction.gameId)_\(prediction.playerId)"
            }
            
            // 3. Map to Grouped Objects AND SORT INTERNAL PREDICTIONS
            let groupedCards: [GroupedPredictionCard] = groupedDictionary.map { (key, predictions) in
                
                // --- THE FIX: SORT PREDICTIONS INTERNALLY HERE ---
                // We ensure the Nuke/Shelter is ALWAYS Index 0 in the data source.
                let sortedPredictions = predictions.sorted { p1, p2 in
                    // 1. Nuke Priority
                    if p1.isNuke && !p2.isNuke { return true }
                    if !p1.isNuke && p2.isNuke { return false }
                    
                    // 2. Shelter Priority
                    if p1.isShelter && !p2.isShelter { return true }
                    if !p1.isShelter && p2.isShelter { return false }
                    
                    // 3. Confidence/Random fallback (Keep existing order or use confidence)
                    return p1.confidence > p2.confidence
                }
                
                // Safe to use first now, knowing it's the highest priority item
                let first = sortedPredictions[0]
                
                return GroupedPredictionCard(
                    id: key,
                    player: first.player,
                    game: first.game,
                    playerName: first.playerName,
                    teamAbbrev: first.teamAbbrev,
                    predictions: sortedPredictions // <--- Pass the sorted list
                )
            }
            
            // 4. Sort the Deck itself (e.g. Nukes appear before normal cards)
            let sortedDeck = groupedCards.sorted { lhs, rhs in
                let lhsMax = lhs.predictions.map(\.confidence).max() ?? 0
                let rhsMax = rhs.predictions.map(\.confidence).max() ?? 0
                return lhsMax > rhsMax
            }
            
            // 5. Update UI
            await MainActor.run {
                self.allCards = sortedDeck
                self.topCardIndex = 0
                self.refreshVisibleCards()
                
                // PRE-LOAD COLORS (Keep your existing logic here)
                // ...
                self.isLoading = false
            }
            print("✅ ViewModel: Loaded & Sorted \(allCards.count) cards.")
            
        } catch {
            print("❌ ViewModel: Fetch failed: \(error)")
            await MainActor.run { self.isLoading = false }
        }
    }
    
    // ✅ NEW: Setup Notification Observer
    private func setupObservers() {
        NotificationCenter.default.addObserver(
            forName: .expireGame,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  let expiredGameId = notification.userInfo?["id"] as? Int64 else { return }
            
            self.removeExpiredCard(gameId: expiredGameId)
        }
    }
    
    private func removeExpiredCard(gameId: Int64) {
        // 1. Identify indices to remove
        let indicesToRemove = allCards.indices.filter { index in
            allCards[index].game?.gameId == gameId
        }
        
        guard !indicesToRemove.isEmpty else { return }
        
        // ✅ NEW: Debug Print for Prediction Removal
        print("\n🃏 --- UPDATING PREDICTION STACK ---")
        print("Game ID Finalized: \(gameId)")
        print("Predictions Removed: \(indicesToRemove.count)")
        print("Remaining Cards: \(allCards.count - indicesToRemove.count)")
        print("-----------------------------------\n")
        
        withAnimation(.spring()) {
            // 2. Remove from Source of Truth
            // We iterate in reverse to avoid index out of bounds
            for index in indicesToRemove.reversed() {
                allCards.remove(at: index)
            }
            
            // 3. Refresh UI
            if topCardIndex >= allCards.count {
                topCardIndex = max(0, allCards.count - 1)
            }
            refreshVisibleCards()
        }
    }
    
    // MARK: - Windowing Logic
    private func refreshVisibleCards() {
        // Safety check
        guard !allCards.isEmpty else { return }
        
        // Calculate the slice of cards to show
        // We ensure we don't go out of bounds
        let endIndex = min(topCardIndex + maxVisibleCards, allCards.count)
        
        if topCardIndex < endIndex {
            // Create a new array slice for the View to render
            let nextBatch = Array(allCards[topCardIndex..<endIndex])
            
            // Only update if different to avoid redraws
            if self.cards != nextBatch {
                self.cards = nextBatch
            }
        } else {
            self.cards = [] // Empty state (End of stack)
        }
    }
    
    // MARK: - Intent Functions
    func handleDragChanged(_ value: DragGesture.Value) {
            guard topCardIndex < allCards.count else { return }
            let currentCard = allCards[topCardIndex]
            
            // 1. AXIS LOCKING
            if lockedAxis == .none || (abs(value.translation.width) < 10 && abs(value.translation.height) < 10) {
                if abs(value.translation.width) > abs(value.translation.height) {
                    lockedAxis = .horizontal
                } else {
                    lockedAxis = .vertical
                }
            }
            
            // 2. Channeling
            var channeledTranslation = value.translation
            if lockedAxis == .vertical {
                channeledTranslation.width = value.translation.width * 0.25
            } else {
                channeledTranslation.height = value.translation.height * 0.15
            }
            
            // 3. Logic Gate (Restriction)
            let activePred = currentCard.predictions.indices.contains(activePredictionIndex)
                ? currentCard.predictions[activePredictionIndex]
                : currentCard.predictions.first
            
            let isSwipingDown = channeledTranslation.height > 0
            let isRestricted = isSwipingDown && (activePred?.allowsLess == false)
            
            if isRestricted {
                // Apply Heavy Resistance
                let resistedHeight = channeledTranslation.height / 10
                dragOffset = CGSize(width: channeledTranslation.width, height: resistedHeight)
            } else {
                dragOffset = applyResistance(to: channeledTranslation)
            }
            
            // 4. Visuals
            let horizontalP = abs(dragOffset.width) / horizontalDragThreshold
            let verticalP = abs(dragOffset.height) / verticalDragThreshold
            
            // FIX: Calculate RAW progress for Haptics/Warning triggers
            // We use value.translation (finger position) instead of dragOffset (card position)
            // This ensures haptics trigger even if the card is "stuck" due to resistance.
            let rawVerticalP = abs(value.translation.height) / verticalDragThreshold
            
            let breathingDampener: CGFloat = 2.5
            let rawProgress = max(horizontalP, verticalP)
            ghostProgress = min(rawProgress / breathingDampener, 1.0)
            
            // Trigger haptics based on RAW finger progress so user feels the "Bump" against the wall
            // But only trigger the "Success" bumps if NOT restricted.
            if !isRestricted {
                let hapticP = min(verticalP, 1.0)
                triggerProgressiveHaptics(currentProgress: hapticP)
            } else {
                // If restricted and dragging hard, maybe a heavy warning haptic?
                if rawVerticalP > 0.8 && lastHapticProgress <= 0.8 {
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                }
                lastHapticProgress = rawVerticalP
            }
        }
        
    func handleDragEnded(_ value: DragGesture.Value, card: GroupedPredictionCard) {
            lastHapticProgress = 0.0
            
            // 1. PRIORITY CHECK: Invalid "Less" Attempt
            // We check the RAW finger movement first. If they pulled down meaningfully (>80pt)
            // on a restricted card, we reject it immediately.
            let isSwipingDownRaw = value.translation.height > 0
            let isVerticalRaw = abs(value.translation.height) > abs(value.translation.width)
            
            if isVerticalRaw && isSwipingDownRaw && abs(value.translation.height) > 80 {
                let activePred = card.predictions.indices.contains(self.activePredictionIndex)
                    ? card.predictions[self.activePredictionIndex]
                    : card.predictions.first
                
                if let pred = activePred, !pred.allowsLess {
                    // FAIL - Trigger Warnings
                    if pred.isNuke { triggerNukeWarning() }
                    else if pred.isShelter { triggerShelterWarning() }
                    else { UINotificationFeedbackGenerator().notificationOccurred(.error) }
                    
                    resetCardPosition()
                    
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        self?.wiggleTrigger += 1
                    }
                    return // Exit immediately
                }
            }
            
            // 2. Calculate Thresholds based on VISUAL DragOffset
            let horizontalP = abs(dragOffset.width) / horizontalDragThreshold
            let verticalP = abs(dragOffset.height) / verticalDragThreshold
            
            let flickThreshold: CGFloat = 800
            let velocity = value.velocity
            let isVerticalLock = lockedAxis == .vertical
            
            let isVerticalFlick = isVerticalLock && abs(velocity.height) > flickThreshold && (velocity.height < 0) == (dragOffset.height < 0)
            let isHorizontalFlick = !isVerticalLock && abs(velocity.width) > flickThreshold && (velocity.width < 0) == (dragOffset.width < 0)
            
            let validHorizontal = horizontalP >= 1.0 || isHorizontalFlick
            let validVertical = verticalP >= 1.0 || isVerticalFlick
            
            // 3. Determine Final Direction
            let isHorizontal: Bool
            if validHorizontal && validVertical { isHorizontal = !isVerticalLock }
            else if validHorizontal { isHorizontal = true }
            else if validVertical { isHorizontal = false }
            else {
                resetCardPosition()
                return
            }
            
            // 4. Commit
            performDismissAnimation(isHorizontal: isHorizontal, translation: value.translation)
        }
    
    private func applyAxisLocking(to translation: CGSize) -> CGSize {
        // 1. Determine Dominant Axis
        let isVertical = abs(translation.height) > abs(translation.width)
        
        // 2. Define "Channel Width" (Damping Factors)
        // Lower number = Straighter line. Higher number = More loose/diagonal.
        
        if isVertical {
            // Vertical Dominant (Moving Up/Down)
            // We dampen X by 0.25.
            // This keeps the card mostly centered but allows *just enough* tilt
            // so the rotationEffect still looks cool.
            return CGSize(width: translation.width * 0.25, height: translation.height)
        } else {
            // Horizontal Dominant (Moving Left/Right)
            // We dampen Y by 0.15 (Very strict).
            // We don't want the user accidentally triggering "More" while trying to Skip.
            return CGSize(width: translation.width, height: translation.height * 0.15)
        }
    }
    
    func handleShake() {
        if canUndo && !isAnimatingDismiss && !showUndoPopup {
            withAnimation(.spring()) { showUndoPopup = true }
            UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
        }
    }
    
    func performUndo() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
            showUndoPopup = false
        }
        
        // Restore logic
        guard let lastCard = undoStack.popLast() else { return }
        
        withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) {
            // Decrement index (go back in the big array)
            topCardIndex = max(0, topCardIndex - 1)
            // Update the visible window
            refreshVisibleCards()
            
            dragOffset = .zero
            ghostProgress = 0.0
        }
        
        canUndo = !undoStack.isEmpty
    }
    
    // MARK: - Private Logic
    private func performDismissAnimation(isHorizontal: Bool, translation: CGSize) {
            isAnimatingDismiss = true
            
            let xDirection: CGFloat = dragOffset.width > 0 ? 1 : -1
            let yDirection: CGFloat = dragOffset.height > 0 ? 1 : -1
            
            // FIX: Fly Out Animation
            // We use the full screen dimensions for the MAJOR axis.
            // We preserve the current dragOffset for the MINOR axis so it doesn't snap to center.
            let exitOffset: CGSize
            
            if isHorizontal {
                // Throw Horizontal: X goes far, Y stays at current angle (or slight continuation)
                exitOffset = CGSize(
                    width: xDirection * UIScreen.main.bounds.width * 1.5,
                    height: dragOffset.height // Keep the tilt!
                )
            } else {
                // Throw Vertical: Y goes far, X stays at current angle
                exitOffset = CGSize(
                    width: dragOffset.width, // Keep the tilt!
                    height: yDirection * UIScreen.main.bounds.height * 1.5
                )
            }
            
            // 1. Fly Out
            withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                dragOffset = exitOffset
                ghostProgress = 1.0
            }
            
            // 2. The Reset Sequence
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self = self else { return }
                self.isRecycling = true
                
                // 3. Slide Back In (Behind Stack)
                withAnimation(.spring(response: 0.4, dampingFraction: 0.75)) {
                    self.dragOffset = .zero
                }
                
                // 4. Logic Update
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    if !isHorizontal {
                        self.triggerSuccessAnimation()
                        self.onReceiptCaptured?()
                    }
                    
                    // Data Reset
                    self.topCardIndex += 1
                    self.activePredictionIndex = 0
                    self.refreshVisibleCards()
                    
                    // State Reset
                    self.isRecycling = false
                    self.isAnimatingDismiss = false
                    self.ghostProgress = 0.0
                    self.lockedAxis = .none
                    
                    self.canUndo = true
                    if let dismissedCard = self.cards.first {
                        self.undoStack.append(dismissedCard)
                    }
                }
            }
        }
    
    private func resetCardPosition() {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                dragOffset = .zero
                ghostProgress = 0.0
            }
            // RESET LOCK when card returns to center
            lockedAxis = .none
        }
    
    private func triggerSuccessAnimation() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            showSuccessView = true
            successTriggerValue += 1
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            withAnimation(.easeOut(duration: 0.3)) {
                self?.showSuccessView = false
            }
        }
    }
    
    private func triggerNukeWarning() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            showNukeWarning = true
        }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            withAnimation(.easeOut(duration: 0.3)) {
                self?.showNukeWarning = false
            }
        }
    }
    
    private func triggerShelterWarning() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
            showShelterWarning = true
        }
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            withAnimation(.easeOut(duration: 0.3)) {
                self?.showShelterWarning = false
            }
        }
    }
    
    private func triggerProgressiveHaptics(currentProgress: CGFloat) {
        let thresholds: [CGFloat] = [0.5, 0.65, 0.75, 0.82, 0.88, 0.92, 0.95, 0.98, 1.0]
        for threshold in thresholds {
            if lastHapticProgress < threshold && currentProgress >= threshold {
                if threshold == 1.0 {
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                } else {
                    let generator = UIImpactFeedbackGenerator(style: .light)
                    generator.impactOccurred(intensity: threshold)
                }
            }
        }
        lastHapticProgress = currentProgress
    }
    
    // MARK: - Calculations
    
    private func applyResistance(to translation: CGSize) -> CGSize {
            let resistedHeight = applyVerticalResistance(to: translation.height)
            return CGSize(width: translation.width, height: resistedHeight)
        }
        
        private func applyVerticalResistance(to height: CGFloat) -> CGFloat {
            let absHeight = abs(height)
            let sign = height < 0 ? -1.0 : 1.0
            guard absHeight > verticalResistancePoint else { return height }
            let excess = absHeight - verticalResistancePoint
            let resistedExcess = log(1 + excess * resistanceFactor) / resistanceFactor
            return (verticalResistancePoint + resistedExcess) * sign
        }
    
    func calculateScale(visualIndex: Int, isTopCard: Bool) -> CGFloat {
        if isTopCard {
            if isRecycling { return calculateScale(visualIndex: maxVisibleCards, isTopCard: false) }
            return 1.0 - (ghostProgress * topCardDragScaleFactor)
        }
        let baseScale = 1.0 - (CGFloat(visualIndex) * cardScaleStep)
        let targetScale = 1.0 - (CGFloat(visualIndex - 1) * cardScaleStep)
        return baseScale + ((targetScale - baseScale) * ghostProgress)
    }
    
    func calculateStackOffset(visualIndex: Int) -> CGFloat {
        if visualIndex == 0 { return 0 }
        let clampedIndex = min(CGFloat(visualIndex), CGFloat(maxVisibleCards))
        let currentY = clampedIndex * cardOffsetStep
        let targetY = (clampedIndex - 1) * cardOffsetStep
        return currentY - ((currentY - targetY) * ghostProgress)
    }
    
    func calculateOpacity(visualIndex: Int, isTopCard: Bool) -> Double {
        if isTopCard { return 1.0 }
        if visualIndex < maxVisibleCards { return 1.0 }
        if visualIndex == maxVisibleCards { return ghostProgress }
        return 0
    }
}
