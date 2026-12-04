import CoreMotion
import Observation
import os
import SwiftUI

/// Lightweight shared CoreMotion tracker driving subtle 3D parallax head tilt on physical iPhones.
final class EmberGyroHeadTracker: @unchecked Sendable {
    static let shared = EmberGyroHeadTracker()

    private let motionManager = CMMotionManager()
    private let lock = OSAllocatedUnfairLock(initialState: (yaw: Double(0), pitch: Double(0)))
    @MainActor private var refCount = 0
    @MainActor private var baselinePitch: Double?
    @MainActor private var baselineRoll: Double?

    nonisolated func currentAttitude() -> (yaw: Double, pitch: Double) {
        lock.withLock { $0 }
    }

    @MainActor
    func retain() {
        refCount += 1
        guard refCount == 1 else { return }
        startIfAvailable()
    }

    @MainActor
    func release() {
        refCount = max(0, refCount - 1)
        if refCount == 0 {
            stop()
        }
    }

    @MainActor
    private func startIfAvailable() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else { return }
        baselinePitch = nil
        baselineRoll = nil
        motionManager.deviceMotionUpdateInterval = 1.0 / 30.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let gravity = motion?.gravity else { return }
            MainActor.assumeIsolated {
                // Use real-time gravity vector (x = left/right tilt, y+0.70 = forward/back tilt around natural holding angle)
                // Zero baseline drift and immediate, expressive response when tilting the iPhone.
                let targetYaw = max(-1.0, min(1.0, gravity.x * 3.2))
                let targetPitch = max(-1.0, min(1.0, (gravity.y + 0.68) * 2.8))
                let alpha = 0.26
                self.lock.withLock { state in
                    state.yaw += (targetYaw - state.yaw) * alpha
                    state.pitch += (targetPitch - state.pitch) * alpha
                }
            }
        }
    }

    @MainActor
    private func stop() {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        baselinePitch = nil
        baselineRoll = nil
        lock.withLock { state in
            state.yaw = 0
            state.pitch = 0
        }
    }
}

enum EmberCompanionColorTone: String, CaseIterable, Identifiable, Sendable {
    case original
    case dotBlue
    case warmYellow
    case blossomPink
    case limeGreen

    var id: String { rawValue }

    var ringColor: Color {
        switch self {
        case .original: Color(red: 0.84, green: 0.78, blue: 0.72)
        case .dotBlue: Color(red: 0.24, green: 0.65, blue: 0.96)
        case .warmYellow: Color(red: 0.96, green: 0.78, blue: 0.30)
        case .blossomPink: Color(red: 0.90, green: 0.44, blue: 0.65)
        case .limeGreen: Color(red: 0.66, green: 0.84, blue: 0.24)
        }
    }

    var auraColor: Color {
        switch self {
        case .original: Color(red: 0.98, green: 0.62, blue: 0.30)
        case .dotBlue: Color(red: 0.20, green: 0.62, blue: 1.0)
        case .warmYellow: Color(red: 0.98, green: 0.78, blue: 0.24)
        case .blossomPink: Color(red: 0.95, green: 0.45, blue: 0.70)
        case .limeGreen: Color(red: 0.60, green: 0.86, blue: 0.26)
        }
    }

    var hueRotationAngle: Angle {
        switch self {
        case .original: .degrees(0)
        case .dotBlue: .degrees(195)
        case .warmYellow: .degrees(18)
        case .blossomPink: .degrees(-36)
        case .limeGreen: .degrees(78)
        }
    }

    var gradientColors: [Color] {
        switch self {
        case .original:
            [
                Color.white,
                Color(red: 0.94, green: 0.95, blue: 0.99),
                Color(red: 0.82, green: 0.84, blue: 0.92),
            ]
        case .dotBlue:
            [
                Color(red: 0.36, green: 0.64, blue: 1.0),
                Color(red: 0.21, green: 0.48, blue: 0.95),
                Color(red: 0.14, green: 0.34, blue: 0.82),
            ]
        case .warmYellow:
            [
                Color(red: 1.0, green: 0.89, blue: 0.46),
                Color(red: 0.95, green: 0.76, blue: 0.26),
                Color(red: 0.84, green: 0.62, blue: 0.14),
            ]
        case .blossomPink:
            [
                Color(red: 0.98, green: 0.60, blue: 0.78),
                Color(red: 0.88, green: 0.40, blue: 0.64),
                Color(red: 0.72, green: 0.24, blue: 0.50),
            ]
        case .limeGreen:
            [
                Color(red: 0.80, green: 0.94, blue: 0.42),
                Color(red: 0.64, green: 0.82, blue: 0.24),
                Color(red: 0.48, green: 0.66, blue: 0.14),
            ]
        }
    }

    var accessibilityName: String {
        switch self {
        case .original: "Warm Original"
        case .dotBlue: "Dot Blue"
        case .warmYellow: "Warm Yellow"
        case .blossomPink: "Blossom Pink"
        case .limeGreen: "Lime Green"
        }
    }
}

enum EmberCompanionCharacter: String, CaseIterable, Identifiable, Sendable {
    // Ember 原创 3D 毛绒/玻璃主阵容
    case mochiPuff
    case sootBuddy
    case plushEmber
    case puffSpark
    case glassSpirit

    var id: String { rawValue }

    static let roleCharacters: [EmberCompanionCharacter] = [
        .mochiPuff,
        .sootBuddy,
        .plushEmber,
        .puffSpark,
        .glassSpirit,
    ]

    var imageAssetName: String {
        switch self {
        case .mochiPuff: "EmberMascotMochiPuff"
        case .sootBuddy: "EmberMascotSootBuddy"
        case .plushEmber: "EmberMascotPlushEmber"
        case .puffSpark: "EmberMascotPuffSpark"
        case .glassSpirit: "EmberMascotGlassSpirit"
        }
    }

    var defaultPreviewTone: EmberCompanionColorTone {
        .original
    }

    var accessibilityName: String {
        switch self {
        case .mochiPuff: "Toasted Mochi Puff"
        case .sootBuddy: "Cozy Soot Buddy"
        case .plushEmber: "Plush Ember"
        case .puffSpark: "Puff & Spark"
        case .glassSpirit: "Frosted Glass Spirit"
        }
    }

    struct EyeLayoutSpec {
        let leftX: CGFloat
        let leftY: CGFloat
        let rightX: CGFloat
        let rightY: CGFloat
        let width: CGFloat
        let height: CGFloat
        let maxGazeX: CGFloat
        let maxGazeY: CGFloat
        let amberRim: Bool
    }

    var eyeLayout: EyeLayoutSpec {
        switch self {
        case .mochiPuff:
            EyeLayoutSpec(leftX: 0.352, leftY: 0.492, rightX: 0.648, rightY: 0.492, width: 0.092, height: 0.120, maxGazeX: 0.095, maxGazeY: 0.085, amberRim: false)
        case .sootBuddy:
            EyeLayoutSpec(leftX: 0.378, leftY: 0.416, rightX: 0.622, rightY: 0.416, width: 0.105, height: 0.144, maxGazeX: 0.095, maxGazeY: 0.085, amberRim: true)
        case .plushEmber:
            EyeLayoutSpec(leftX: 0.387, leftY: 0.614, rightX: 0.613, rightY: 0.614, width: 0.094, height: 0.130, maxGazeX: 0.088, maxGazeY: 0.080, amberRim: false)
        case .puffSpark:
            EyeLayoutSpec(leftX: 0.295, leftY: 0.452, rightX: 0.536, rightY: 0.452, width: 0.088, height: 0.120, maxGazeX: 0.085, maxGazeY: 0.085, amberRim: false)
        case .glassSpirit:
            EyeLayoutSpec(leftX: 0.399, leftY: 0.674, rightX: 0.601, rightY: 0.674, width: 0.064, height: 0.102, maxGazeX: 0.072, maxGazeY: 0.068, amberRim: false)
        }
    }
}

@MainActor
@Observable
final class EmberCompanionStore {
    static let shared = EmberCompanionStore()

    private enum Keys {
        static let customName = "ember.companion.customName"
        static let colorTone = "ember.companion.colorTone"
        static let character = "ember.companion.character"
    }

    private let defaults: UserDefaults

    var customName: String
    var colorTone: EmberCompanionColorTone
    var character: EmberCompanionCharacter

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.customName = defaults.string(forKey: Keys.customName) ?? ""
        self.colorTone = defaults.string(forKey: Keys.colorTone)
            .flatMap(EmberCompanionColorTone.init(rawValue:)) ?? .original
        self.character = defaults.string(forKey: Keys.character)
            .flatMap(EmberCompanionCharacter.init(rawValue:)) ?? .mochiPuff
    }

    func displayName(fallback: String) -> String {
        let trimmed = customName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    func save(
        name: String,
        colorTone: EmberCompanionColorTone,
        character: EmberCompanionCharacter
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.customName = trimmed
        self.colorTone = colorTone
        self.character = character
        defaults.set(trimmed, forKey: Keys.customName)
        defaults.set(colorTone.rawValue, forKey: Keys.colorTone)
        defaults.set(character.rawValue, forKey: Keys.character)
    }
}

/// Renders Ember's living 3D plush/glass companion with organic idle breathing,
/// natural random blinking, typing gaze tracking, thinking bounce/glow, and squish physics.
struct EmberCompanionAvatarView: View {
    let character: EmberCompanionCharacter
    let colorTone: EmberCompanionColorTone
    var size: CGFloat = 48
    var isAnimated: Bool = true
    var isThinking: Bool = false
    var isUserTyping: Bool = false
    var typingProgress: Double = 0
    var interactiveRubbing: Bool = false
    var pokeCount: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSquished = false
    @State private var blinkAmount: CGFloat = 0
    @State private var rubOffset: CGSize = .zero
    @State private var isRubbing = false

    private var shouldAnimate: Bool {
        isAnimated && !reduceMotion
    }

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    animatedCharacter(time: t)
                }
            } else {
                animatedCharacter(time: 0)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
        .highPriorityGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard interactiveRubbing else { return }
                    let maxTravel = size * 0.52
                    let dx = max(-maxTravel, min(maxTravel, value.translation.width * 0.85))
                    let dy = max(-maxTravel, min(maxTravel, value.translation.height * 0.85))
                    withAnimation(.interactiveSpring(response: 0.13, dampingFraction: 0.62)) {
                        isRubbing = true
                        rubOffset = CGSize(width: dx, height: dy)
                    }
                }
                .onEnded { _ in
                    guard interactiveRubbing else { return }
                    withAnimation(.spring(response: 0.48, dampingFraction: 0.28)) {
                        isRubbing = false
                        rubOffset = .zero
                    }
                },
            including: interactiveRubbing ? .all : .subviews
        )
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.55), trigger: isRubbing)
        .onAppear {
            if shouldAnimate {
                EmberGyroHeadTracker.shared.retain()
            }
        }
        .onDisappear {
            if shouldAnimate {
                EmberGyroHeadTracker.shared.release()
            }
        }
        .task(id: shouldAnimate) {
            guard shouldAnimate else {
                blinkAmount = 0
                return
            }
            while !Task.isCancelled {
                let waitMs = Int.random(in: 2600...5200)
                try? await Task.sleep(for: .milliseconds(waitMs))
                guard !Task.isCancelled else { break }

                await performSingleBlink()

                // Occasional natural double-blink (~22% chance)
                if Int.random(in: 0..<9) < 2 {
                    try? await Task.sleep(for: .milliseconds(130))
                    guard !Task.isCancelled else { break }
                    await performSingleBlink()
                }
            }
        }
        .onChange(of: pokeCount) { _, _ in
            guard !reduceMotion else { return }
            withAnimation(.spring(response: 0.16, dampingFraction: 0.45)) {
                isSquished = true
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                withAnimation(.spring(response: 0.36, dampingFraction: 0.52)) {
                    isSquished = false
                }
            }
        }
        .accessibilityHidden(true)
    }

    @MainActor
    private func performSingleBlink() async {
        withAnimation(.easeIn(duration: 0.065)) {
            blinkAmount = 1.0
        }
        try? await Task.sleep(for: .milliseconds(75))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.095)) {
            blinkAmount = 0.0
        }
    }

    private func animatedCharacter(time t: TimeInterval) -> some View {
        let breathWave = shouldAnimate ? sin(t * (isThinking ? 5.6 : 2.3)) : 0
        let swayWave = shouldAnimate ? sin(t * (isThinking ? 4.0 : 1.45)) : 0
        let hopOffset: CGFloat = shouldAnimate
            ? (isThinking ? -abs(sin(t * 4.6)) * size * 0.16 : sin(t * 2.3 - 0.6) * size * 0.062)
            : 0

        let gyro = shouldAnimate ? EmberGyroHeadTracker.shared.currentAttitude() : (yaw: 0.0, pitch: 0.0)
        let normRubX = size > 0 ? Double(rubOffset.width / (size * 0.52)) : 0
        let normRubY = size > 0 ? Double(rubOffset.height / (size * 0.52)) : 0
        let rubMag = min(1.0, hypot(normRubX, normRubY))

        let squishX: CGFloat = isSquished
            ? 1.24
            : (1.0 + CGFloat(breathWave) * (isThinking ? 0.105 : 0.065) + CGFloat(abs(normRubX) * 0.34 - normRubY * 0.20))
        let squishY: CGFloat = isSquished
            ? 0.76
            : (1.0 - CGFloat(breathWave) * (isThinking ? 0.105 : 0.065) + CGFloat(normRubY * 0.24 - abs(normRubX) * 0.20))
        let typingTilt: Double = isUserTyping ? (typingProgress - 0.5) * 14.0 : 0
        let typingPitch: Double = isUserTyping ? -22.0 : 0
        let tiltDegrees: Double = swayWave * (isThinking ? 13.0 : 7.5) + typingTilt + normRubX * 26.0 + gyro.yaw * 14.0
        let yawDegrees: Double = gyro.yaw * 38.0 + normRubX * 38.0
        let pitchDegrees: Double = gyro.pitch * 30.0 + typingPitch - normRubY * 32.0
        let auraOpacity: Double = isThinking
            ? (0.38 + 0.22 * (breathWave * 0.5 + 0.5))
            : (colorTone == .original ? (rubMag * 0.28) : (0.18 + rubMag * 0.24))

        return ZStack {
            if auraOpacity > 0.01 {
                Circle()
                    .fill(colorTone.auraColor.opacity(auraOpacity))
                    .frame(width: size * 0.86, height: size * 0.86)
                    .blur(radius: size * 0.18)
            }

            characterContent(time: t, gyro: gyro, normRubX: normRubX, normRubY: normRubY)
                .scaleEffect(x: squishX, y: squishY, anchor: .bottom)
                .rotationEffect(.degrees(tiltDegrees))
                .rotation3DEffect(.degrees(yawDegrees), axis: (x: 0, y: 1, z: 0), perspective: 0.62)
                .rotation3DEffect(.degrees(pitchDegrees), axis: (x: 1, y: 0, z: 0), perspective: 0.62)
                .offset(x: rubOffset.width * 0.72, y: hopOffset + rubOffset.height * 0.72)
        }
    }

    @ViewBuilder
    private func characterContent(
        time t: TimeInterval,
        gyro: (yaw: Double, pitch: Double),
        normRubX: Double,
        normRubY: Double
    ) -> some View {
        let bodySize = character == .puffSpark ? size * 0.78 : size * 0.96
        let bodyYOffset = character == .puffSpark ? size * 0.12 : 0

        ZStack {
            ZStack {
                Image(character.imageAssetName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: bodySize, height: bodySize)
                    .hueRotation(character == .puffSpark ? .degrees(0) : colorTone.hueRotationAngle)
                    .shadow(color: Color.black.opacity(0.16), radius: size * 0.08, x: 0, y: size * 0.04)

                livingEyesOverlay(bodySize: bodySize, time: t, gyro: gyro, normRubX: normRubX, normRubY: normRubY)
            }
            .frame(width: bodySize, height: bodySize)
            .offset(y: bodyYOffset)

            // Independent living floating flame spark on top of Puff & Spark
            if character == .puffSpark {
                let sparkFloat = shouldAnimate ? sin(t * (isThinking ? 6.0 : 3.0)) * size * 0.032 : 0
                let sparkScale = shouldAnimate ? (1.0 + sin(t * (isThinking ? 7.2 : 3.6)) * 0.08) : 1.0
                let sparkColor = colorTone == .original ? Color(red: 1.0, green: 0.60, blue: 0.16) : colorTone.auraColor

                ZStack {
                    Circle()
                        .fill(sparkColor.opacity(0.38))
                        .frame(width: size * 0.28, height: size * 0.28)
                        .blur(radius: size * 0.06)

                    Image(systemName: "flame.fill")
                        .resizable()
                        .scaledToFit()
                        .frame(width: size * 0.22, height: size * 0.26)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [
                                    Color(red: 1.0, green: 0.92, blue: 0.56),
                                    sparkColor,
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                }
                .scaleEffect(sparkScale)
                .offset(y: -size * 0.36 + sparkFloat)
            }
        }
    }

    private func livingEyesOverlay(
        bodySize: CGFloat,
        time t: TimeInterval,
        gyro: (yaw: Double, pitch: Double),
        normRubX: Double,
        normRubY: Double
    ) -> some View {
        let layout = character.eyeLayout
        let eyeW = layout.width * bodySize
        let eyeH = layout.height * bodySize

        // Expressive parallax depth shift from gyroscope + finger rubbing
        let parallaxX = CGFloat(gyro.yaw * 0.095 + normRubX * 0.095) * bodySize
        let parallaxY = CGFloat(-gyro.pitch * 0.078 + normRubY * 0.080) * bodySize

        // Gaze vector:
        // - User typing: clearly peeks down toward composer and tracks across as text grows
        // - Thinking: glances upward and drifts left/right
        // - Idle: expressive living eye drift
        let rawGazeX: CGFloat
        let rawGazeY: CGFloat
        if isUserTyping {
            rawGazeX = CGFloat((typingProgress - 0.5) * 0.11) * bodySize + parallaxX
            rawGazeY = 0.082 * bodySize + parallaxY
        } else if isThinking && shouldAnimate {
            rawGazeX = CGFloat(sin(t * 2.1) * 0.075) * bodySize + parallaxX
            rawGazeY = -0.068 * bodySize + parallaxY
        } else if shouldAnimate {
            rawGazeX = CGFloat(sin(t * 0.72) * 0.030) * bodySize + parallaxX
            rawGazeY = CGFloat(cos(t * 0.58) * 0.018) * bodySize + parallaxY
        } else {
            rawGazeX = 0
            rawGazeY = 0
        }

        // Smooth tanh soft-clamp so extreme combined tilt + rub + typing never pushes eyes off the face
        let gazeX = softClamp(rawGazeX, limit: layout.maxGazeX * bodySize)
        let gazeY = softClamp(rawGazeY, limit: layout.maxGazeY * bodySize)

        let effectiveScaleY: CGFloat = (isSquished || isRubbing)
            ? 0.22
            : max(0.08, 1.0 - blinkAmount * 0.92)

        return ZStack {
            glossyEye(width: eyeW, height: eyeH, amberRim: layout.amberRim, scaleY: effectiveScaleY)
                .position(
                    x: layout.leftX * bodySize + gazeX,
                    y: layout.leftY * bodySize + gazeY
                )

            glossyEye(width: eyeW, height: eyeH, amberRim: layout.amberRim, scaleY: effectiveScaleY)
                .position(
                    x: layout.rightX * bodySize + gazeX,
                    y: layout.rightY * bodySize + gazeY
                )
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isUserTyping)
        .animation(.spring(response: 0.24, dampingFraction: 0.85), value: typingProgress)
        .frame(width: bodySize, height: bodySize)
    }

    private func softClamp(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        guard limit > 0 else { return 0 }
        return limit * CGFloat(tanh(Double(value / limit)))
    }

    private func glossyEye(
        width: CGFloat,
        height: CGFloat,
        amberRim: Bool,
        scaleY: CGFloat
    ) -> some View {
        ZStack {
            Capsule()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.20, green: 0.18, blue: 0.17),
                            Color(red: 0.05, green: 0.04, blue: 0.04),
                            Color.black,
                        ],
                        center: UnitPoint(x: 0.35, y: 0.28),
                        startRadius: 0,
                        endRadius: max(width, height) * 0.72
                    )
                )
                .overlay {
                    if amberRim {
                        Capsule()
                            .strokeBorder(
                                Color(red: 0.78, green: 0.40, blue: 0.12).opacity(0.88),
                                lineWidth: max(1.0, width * 0.14)
                            )
                    }
                }
                .shadow(color: Color.black.opacity(0.28), radius: max(1, width * 0.12), x: 0, y: max(0.5, width * 0.08))

            // Specular catchlight (fades out cleanly while blinking)
            if scaleY > 0.35 {
                Circle()
                    .fill(Color.white.opacity(0.88))
                    .frame(width: max(1.6, width * 0.30), height: max(1.6, width * 0.30))
                    .offset(x: -width * 0.16, y: -height * 0.18)

                Circle()
                    .fill(Color.white.opacity(0.35))
                    .frame(width: max(1.0, width * 0.15), height: max(1.0, width * 0.15))
                    .offset(x: width * 0.16, y: height * 0.20)
            }
        }
        .frame(width: width, height: height)
        .scaleEffect(x: isSquished ? 1.15 : 1.0, y: scaleY)
    }
}

/// 1:1 replica of Dot's companion customization modal featuring Ember's original living 3D plush characters.
struct EmberCompanionSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: EmberCompanionStore
    let fallbackName: String

    @State private var draftName: String
    @State private var selectedColor: EmberCompanionColorTone
    @State private var selectedCharacter: EmberCompanionCharacter
    @State private var draftFishAudioAPIKey: String
    @State private var draftFishAudioReferenceID: String
    @State private var draftAutoReadMode: EmberVoiceAutoReadMode
    @State private var isAPIKeyVisible = false
    @State private var pokeCount = 0
    @FocusState private var isNameFocused: Bool

    init(
        store: EmberCompanionStore,
        fallbackName: String,
        audioSettings: FishAudioSettingsStore = .shared
    ) {
        self.store = store
        self.fallbackName = fallbackName
        _draftName = State(initialValue: store.customName)
        _selectedColor = State(initialValue: store.colorTone)
        _selectedCharacter = State(initialValue: store.character)
        _draftFishAudioAPIKey = State(initialValue: audioSettings.apiKey)
        _draftFishAudioReferenceID = State(initialValue: audioSettings.referenceID)
        _draftAutoReadMode = State(initialValue: audioSettings.autoReadMode)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            ScrollView {
                VStack(spacing: 28) {
                    // Large live animated 3D preview (drag to rub / tap to squish!) + centered editable name
                    VStack(spacing: 12) {
                        EmberCompanionAvatarView(
                            character: selectedCharacter,
                            colorTone: selectedColor,
                            size: 176,
                            isAnimated: true,
                            isThinking: false,
                            isUserTyping: isNameFocused,
                            typingProgress: min(1.0, Double(draftName.count) / 14.0),
                            interactiveRubbing: true,
                            pokeCount: pokeCount
                        )
                        .animation(.spring(response: 0.34, dampingFraction: 0.72), value: selectedCharacter)
                        .animation(.spring(response: 0.34, dampingFraction: 0.78), value: selectedColor)
                        .padding(.top, 4)

                        TextField(
                            "你的 \(fallbackName)",
                            text: $draftName
                        )
                        .font(.system(size: 34, weight: .bold))
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.plain)
                        .submitLabel(.done)
                        .focused($isNameFocused)
                        .onSubmit {
                            isNameFocused = false
                        }
                        .padding(.horizontal, 24)
                        .accessibilityIdentifier("companion-name-field")
                    }

                    // 颜色 (Donut swatches)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("颜色")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)

                        HStack(spacing: 0) {
                            ForEach(EmberCompanionColorTone.allCases) { tone in
                                let isSelected = selectedColor == tone
                                Button {
                                    withAnimation(.spring(response: 0.28, dampingFraction: 0.78)) {
                                        selectedColor = tone
                                        pokeCount += 1
                                    }
                                } label: {
                                    ZStack {
                                        Circle()
                                            .strokeBorder(tone.ringColor, lineWidth: 16)
                                            .frame(width: 56, height: 56)

                                        if isSelected {
                                            Circle()
                                                .strokeBorder(Color.primary, lineWidth: 2.2)
                                                .frame(width: 64, height: 64)
                                        }
                                    }
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 66)
                                    .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text(verbatim: tone.accessibilityName))
                                .accessibilityIdentifier("companion-color-\(tone.rawValue)")
                            }
                        }
                        .padding(.horizontal, 14)
                    }

                    // 角色 (Ember 原创 3D 毛绒 & 玻璃伙伴)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("角色")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 20)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(EmberCompanionCharacter.roleCharacters) { character in
                                    let isSelected = selectedCharacter == character
                                    let previewTone = isSelected ? selectedColor : character.defaultPreviewTone
                                    Button {
                                        withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
                                            selectedCharacter = character
                                            selectedColor = character.defaultPreviewTone
                                            pokeCount += 1
                                        }
                                    } label: {
                                        EmberCompanionAvatarView(
                                            character: character,
                                            colorTone: previewTone,
                                            size: 52,
                                            isAnimated: false
                                        )
                                        .frame(width: 68, height: 68)
                                        .background(
                                            EmberDesignTokens.surfaceSubtle.opacity(isSelected ? 0.55 : 0.35),
                                            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        )
                                        .overlay {
                                            if isSelected {
                                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                                    .strokeBorder(Color.primary, lineWidth: 2)
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(Text(verbatim: character.accessibilityName))
                                    .accessibilityIdentifier("companion-role-\(character.rawValue)")
                                }
                            }
                            .padding(.horizontal, 20)
                        }
                    }

                    // 语音 · Fish Audio
                    fishAudioSettingsSection
                }
                .padding(.bottom, 36)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(EmberDesignTokens.surfaceCanvas.ignoresSafeArea())
        .accessibilityIdentifier("companion-settings-sheet")
    }

    private var hasDraftAPIKey: Bool {
        !draftFishAudioAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var fishAudioSettingsSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("声音")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(hasDraftAPIKey ? Color(uiColor: .systemGreen) : Color.secondary.opacity(0.45))
                        .frame(width: 6, height: 6)

                    Text(hasDraftAPIKey ? "Fish Audio 已就绪" : "Fish Audio")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(hasDraftAPIKey ? Color.primary : Color.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    EmberDesignTokens.surfaceSubtle.opacity(0.65),
                    in: Capsule()
                )
                .accessibilityIdentifier("companion-fish-audio-status")
            }
            .padding(.horizontal, 20)

            VStack(alignment: .leading, spacing: 18) {
                // Auto-read mode: tactile pill segmented control
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("自动朗读回复")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)

                        Spacer()

                        Text("长按回复可随时朗读")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 4) {
                        ForEach(EmberVoiceAutoReadMode.allCases) { mode in
                            let isSelected = draftAutoReadMode == mode
                            Button {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                                    draftAutoReadMode = mode
                                }
                            } label: {
                                Text(mode.title)
                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background {
                                        if isSelected {
                                            Capsule(style: .continuous)
                                                .fill(EmberDesignTokens.chatPaper)
                                                .shadow(color: Color.black.opacity(0.08), radius: 4, x: 0, y: 1.5)
                                        }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("companion-fish-audio-mode-\(mode.rawValue)")
                        }
                    }
                    .padding(4)
                    .background(
                        EmberDesignTokens.surfaceSubtle.opacity(0.75),
                        in: Capsule(style: .continuous)
                    )
                    .accessibilityIdentifier("companion-fish-audio-auto-read-mode")
                }

                // API Key pill input
                VStack(alignment: .leading, spacing: 7) {
                    Text("API Key")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    HStack(spacing: 10) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)

                        Group {
                            if isAPIKeyVisible {
                                TextField("输入 Fish Audio API Key", text: $draftFishAudioAPIKey)
                            } else {
                                SecureField("输入 Fish Audio API Key", text: $draftFishAudioAPIKey)
                            }
                        }
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.password)
                        .accessibilityIdentifier("companion-fish-audio-api-key")

                        if !draftFishAudioAPIKey.isEmpty {
                            Button {
                                draftFishAudioAPIKey = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("清除 API Key")
                        }

                        Button {
                            isAPIKeyVisible.toggle()
                        } label: {
                            Image(systemName: isAPIKeyVisible ? "eye.slash" : "eye")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 28)
                                .background(EmberDesignTokens.chatPaper.opacity(0.85), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isAPIKeyVisible ? "隐藏 API Key" : "显示 API Key")
                        .accessibilityIdentifier("companion-fish-audio-toggle-visibility")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        EmberDesignTokens.surfaceSubtle.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }

                // Voice Reference ID pill input
                VStack(alignment: .leading, spacing: 7) {
                    Text("专属音色 ID（可选）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)

                    HStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 18)

                        TextField("留空使用默认音色", text: $draftFishAudioReferenceID)
                            .font(.subheadline)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("companion-fish-audio-reference-id")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        EmberDesignTokens.surfaceSubtle.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                }
            }
            .padding(18)
            .background(
                EmberDesignTokens.chatPaper,
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .shadow(color: Color.black.opacity(0.05), radius: 14, x: 0, y: 4)
            .padding(.horizontal, 20)

            Text("API Key 仅加密保存在本机钥匙串中，用于语音识别与播报。")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 28)
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .emberDotGlassCircle(interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Close"))
            .accessibilityIdentifier("companion-settings-close")

            Spacer()

            Button {
                store.save(
                    name: draftName,
                    colorTone: selectedColor,
                    character: selectedCharacter
                )
                FishAudioSettingsStore.shared.save(
                    apiKey: draftFishAudioAPIKey,
                    referenceID: draftFishAudioReferenceID,
                    autoReadMode: draftAutoReadMode
                )
                dismiss()
            } label: {
                Image(systemName: "checkmark")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(EmberDesignTokens.chatUserBubble, in: Circle())
                    .shadow(color: EmberDesignTokens.chatUserBubble.opacity(0.28), radius: 8, x: 0, y: 3)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Save"))
            .accessibilityIdentifier("companion-settings-save")
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }
}
