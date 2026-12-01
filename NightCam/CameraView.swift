import SwiftUI

final class CameraModel: ObservableObject {
    struct Notice: Identifiable {
        let id = UUID()
        let message: String
        let isError: Bool
    }

    let engine = CameraEngine()
    @Published private(set) var mode = CameraMode.photo
    @Published private(set) var activity = CameraActivity.configuring
    @Published private(set) var info = CameraInfo()
    @Published private(set) var frameSize = CGSize(width: 3, height: 4)
    @Published private(set) var depthReading = LidarReading.waiting
    @Published private(set) var notice: Notice?
    @Published private(set) var torsoTracking = TorsoTrackingStatus.off
    @Published private(set) var followedWaist: CGPoint?
    @Published var look = CameraLook() {
        didSet { engine.setLook(look) }
    }
    @Published var reshape = TorsoReshapeSettings() {
        didSet { engine.setReshape(reshape) }
    }
    @Published var exposure = LongExposureSettings() {
        didSet { engine.setExposureSettings(exposure) }
    }
    @Published var lidar = LidarSettings() {
        didSet { engine.setLidar(lidar) }
    }

    init() {
        engine.onEvent = { [weak self] event in
            guard let self = self else { return }
            switch event {
            case let .activity(activity): self.activity = activity
            case let .camera(info): self.info = info
            case let .frameSize(size): self.frameSize = size
            case let .depthReading(reading): self.depthReading = reading
            case let .torsoTracking(status): self.torsoTracking = status
            case let .followedWaist(center): self.followedWaist = center
            case let .notice(message, isError): self.notice = Notice(message: message, isError: isError)
            }
        }
    }

    func selectMode(_ mode: CameraMode) {
        guard mode != self.mode, activity.canConfigure else { return }
        self.mode = mode
        if mode == .lidar { depthReading = .waiting }
        notice = nil
        engine.changeMode(mode)
    }

    func dismissNotice(_ id: UUID) {
        if notice?.id == id { notice = nil }
    }

    func retry() {
        notice = nil
        engine.retry()
    }
}

struct CameraView: View {
    private enum LookSection: String {
        case color = "Color"
        case effect = "Effect"
    }

    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraModel()
    @State private var pinchBase: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusToken = UUID()
    @State private var framing = ViewfinderFraming.fill
    @State private var viewOnly = false
    @State private var showAdjustments = false
    @State private var showLookOptions = false
    @State private var lookSection = LookSection.color
    @State private var showReshapeOptions = false
    @State private var manualDragCenter: CGPoint?

    private let panel = Color(red: 0.098, green: 0.111, blue: 0.129)
    private let accent = Color(red: 1, green: 0.77, blue: 0.39)

    var body: some View {
        ZStack {
            viewfinder.ignoresSafeArea()
            VStack(spacing: 6) {
                header
                if !viewOnly || camera.notice?.isError == true { viewfinderStatus }
                if !viewOnly, showsDepthReadout { depthReadout }
                if let alignmentHint = alignmentHint {
                    Text(alignmentHint)
                        .font(.footnote.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(.horizontal, 16)
                }
                Spacer(minLength: 0)
                if !viewOnly { controls }
            }
        }
        .background(.black)
        .persistentSystemOverlays(viewOnly ? .hidden : .automatic)
        .task(id: scenePhase) {
            switch scenePhase {
            case .active:
                camera.engine.setForeground(true)
                camera.engine.start()
            case .background:
                camera.engine.setForeground(false)
            default:
                break
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if !viewOnly {
                Button {
                    framing = framing == .fill ? .fit : .fill
                    focusPoint = nil
                } label: {
                    Text(framing == .fill ? "Fit" : "Fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 54, minHeight: 44)
                        .background(.black.opacity(0.62), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(framing == .fill ? "Fit full camera frame" : "Fill the screen")
            }
            Spacer()
            Button {
                focusPoint = nil
                viewOnly.toggle()
            } label: {
                Label(viewOnly ? "Controls" : "View Only", systemImage: viewOnly ? "eye.slash" : "eye")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(.black.opacity(0.62), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint(viewOnly ? "Shows the camera controls" : "Hides the camera controls")
            .disabled(!viewOnly && camera.activity != .ready)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private var viewfinder: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                MetalPreview(device: camera.engine.metalDevice, frames: camera.engine.frames, framing: framing)
                    .accessibilityHidden(true)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { value in
                        placeFocus(at: value.location, in: geometry.size)
                    })
                if !viewOnly, let point = focusPoint {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(accent, lineWidth: 1.5)
                        .frame(width: 56, height: 56)
                        .position(point)
                        .allowsHitTesting(false)
                }
                if showsManualGuide {
                    manualGuide(in: geometry.size)
                }
                if !viewOnly, showsDepthReadout {
                    Image(systemName: "scope")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(.white)
                        .shadow(color: .black, radius: 3)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .coordinateSpace(name: "viewfinder")
            .simultaneousGesture(MagnificationGesture()
                .onChanged { value in
                    if pinchBase == nil { pinchBase = camera.info.zoom }
                    if let base = pinchBase { camera.engine.zoom(base * value) }
                }
                .onEnded { _ in pinchBase = nil })
        }
        .clipped()
    }

    private var showsManualGuide: Bool {
        !viewOnly && canEditEffects && camera.mode.supportsReshape && camera.reshape.mode == .manual
            && (camera.reshape.strength > 0 || showAdjustments && showReshapeOptions)
            && (!camera.reshape.isFollowingHips || camera.followedWaist != nil)
    }

    private var alignmentHint: String? {
        if !viewOnly, canEditEffects, camera.mode.supportsReshape, camera.reshape.isFollowingHips {
            return camera.torsoTracking == .searching ? "Keep your hips in view" : nil
        }
        if showsManualGuide {
            return camera.reshape.manual.profile == .auto
                ? "Line up both sides of your waist with the yellow marks"
                : "Center your waist and line up your belly edge with the yellow mark"
        }
        if !viewOnly, canEditEffects, camera.mode.supportsReshape, camera.reshape.isTracking,
           camera.torsoTracking == .searching {
            return "Keep your shoulders and hips in the preview"
        }
        return nil
    }

    private func manualGuide(in viewSize: CGSize) -> some View {
        let frame = framing.imageFrame(imageSize: camera.frameSize, viewSize: viewSize)
        let follows = camera.reshape.isFollowingHips
        let guide = camera.reshape.manual.guide(in: frame, following: follows ? camera.followedWaist : nil)
        let center = CGPoint(x: guide.midX, y: guide.midY)
        return ZStack {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(.black.opacity(0.48), lineWidth: 3)
                .overlay {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(accent.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                }
                .frame(width: guide.width, height: guide.height)
                .position(center)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            waistAlignment(in: guide)
            Image(systemName: "plus.viewfinder")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(accent)
                .padding(5)
                .background(.black.opacity(0.66), in: Circle())
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("viewfinder"))
                    .onChanged { value in
                        guard frame.width > 0, frame.height > 0 else { return }
                        let start = follows ? camera.reshape.manual.followOffset : imagePoint(at: center, in: viewSize)
                        let origin = manualDragCenter ?? start
                        manualDragCenter = origin
                        let x = origin.x + value.translation.width / frame.width
                        let y = origin.y + value.translation.height / frame.height
                        if follows {
                            camera.reshape.manual.followOffset = CGPoint(x: min(0.28, max(-0.28, x)),
                                                                         y: min(0.28, max(-0.28, y)))
                        } else {
                            camera.reshape.manual.center = CGPoint(x: min(1, max(0, x)), y: min(1, max(0, y)))
                        }
                    }
                    .onEnded { _ in manualDragCenter = nil })
                .accessibilityLabel("Manual waist target")
                .accessibilityHint(follows ? "Drag to adjust the target relative to your hips" : "Drag to place the target over your waist")
                .position(center)
        }
        .onChange(of: follows) { _ in manualDragCenter = nil }
        .onDisappear { manualDragCenter = nil }
    }

    private func waistAlignment(in guide: CGRect) -> some View {
        let radius = ManualTorsoTarget.waistRadius(in: guide)
        let left = guide.midX - radius
        let right = guide.midX + radius
        let waist = guide.midY
        let profile = camera.reshape.manual.profile
        return ZStack {
            Path { path in
                path.move(to: CGPoint(x: left, y: waist))
                path.addLine(to: CGPoint(x: right, y: waist))
            }
            .stroke(.white.opacity(0.68), style: StrokeStyle(lineWidth: 1, dash: [3, 5]))
            waistMark(active: profile != .bellyRight).position(x: left, y: waist)
            waistMark(active: profile != .bellyLeft).position(x: right, y: waist)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func waistMark(active: Bool) -> some View {
        Capsule()
            .fill(active ? accent : .white.opacity(0.48))
            .frame(width: 3, height: active ? 26 : 16)
            .background(.black.opacity(0.62), in: Capsule().inset(by: -2))
    }

    @ViewBuilder private var viewfinderStatus: some View {
        if case let .exposing(seconds) = camera.activity {
            Label("\(seconds) s", systemImage: "timer")
                .font(.system(.headline, design: .monospaced).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(accent)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.black.opacity(0.76), in: Capsule())
                .accessibilityLabel("\(seconds) seconds remaining")
        } else if camera.activity == .preparingExposure {
            HStack(spacing: 8) {
                ProgressView().tint(accent)
                Text("Preparing exposure").font(.footnote.weight(.semibold))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.76), in: Capsule())
        } else if let notice = camera.notice {
            Text(notice.message)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(notice.isError ? accent : .white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 12))
                .task(id: notice.id) {
                    guard !notice.isError || camera.activity != .unavailable else { return }
                    try? await Task.sleep(nanoseconds: notice.isError ? 5_000_000_000 : 2_000_000_000)
                    if !Task.isCancelled { camera.dismissNotice(notice.id) }
                }
        } else if camera.activity == .configuring || camera.activity == .startingVideo || camera.activity == .saving {
            ProgressView()
                .tint(accent)
                .padding(10)
                .background(.black.opacity(0.7), in: Circle())
        } else if camera.activity == .recording {
            Label("Recording", systemImage: "record.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.red.opacity(0.85), in: Capsule())
        }
    }

    private var lensControls: some View {
        HStack(spacing: 4) {
            ForEach(camera.info.lenses) { lens in
                let selected = abs(camera.info.zoom - lens.rawValue) < 0.08
                Button { camera.engine.selectLens(lens) } label: {
                    Text(lens.label)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(selected ? .black : .white)
                        .frame(width: 45, height: 40)
                        .background(selected ? accent : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(camera.activity != .ready)
            }
        }
        .padding(4)
        .background(.black.opacity(0.72), in: Capsule())
    }

    private var controls: some View {
        VStack(spacing: 5) {
            if showAdjustments { adjustmentPanel }
            if showsDepthReadout { depthLegend }
            if camera.mode != .lidar, !camera.info.front, !camera.info.lenses.isEmpty { lensControls }
            modeControls
            shutterRow
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 3)
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.55), .black.opacity(0.88)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: 160)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        }
    }

    private var adjustmentPanel: some View {
        VStack(spacing: 7) {
            if camera.mode == .lidar {
                lidarControls
            } else {
                effectsControls
                if showLookOptions { lookOptions }
                if camera.mode.supportsReshape, showReshapeOptions { reshapeOptions }
                if camera.mode == .longExposure { exposureControls }
            }
        }
        .padding(9)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
    }

    private var depthReadout: some View {
        Text(depthReadoutText)
            .font(.subheadline.weight(.semibold))
            .monospacedDigit()
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.black.opacity(0.72), in: Capsule())
            .accessibilityLabel("Center distance")
            .accessibilityValue(depthReadoutText)
    }

    private var showsDepthReadout: Bool {
        camera.mode == .lidar && canEditEffects && !camera.lidar.display.isBodyEffect
    }

    private var depthReadoutText: String {
        switch camera.depthReading {
        case .waiting: return "Waiting for LiDAR"
        case .noReturn: return "No depth at center"
        case let .distance(meters):
            return "≈ \(meters.formatted(.number.precision(.fractionLength(1)))) m"
        }
    }

    private var depthLegend: some View {
        HStack(spacing: 8) {
            Text("Near")
            LinearGradient(colors: [Color(red: 1, green: 0.62, blue: 0.18),
                                    Color(red: 0.15, green: 0.88, blue: 0.76),
                                    Color(red: 0.35, green: 0.46, blue: 1)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 92, height: 5)
                .clipShape(Capsule())
            Text("\(camera.lidar.range) m")
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.69), in: Capsule())
        .accessibilityLabel("Depth colors, near to \(camera.lidar.range) meters")
    }

    private var lidarControls: some View {
        VStack(spacing: 6) {
            Picker("LiDAR view", selection: $camera.lidar.display) {
                ForEach(LidarDisplay.allCases) { display in Text(display.rawValue).tag(display) }
            }
            .pickerStyle(.segmented)
            if camera.lidar.display.isBodyEffect {
                HStack(spacing: 8) {
                    filterPicker
                    tuneButton
                }
                .buttonStyle(.plain)
                if showLookOptions { lookOptions }
                else { lidarBodyControls }
            } else {
                HStack(spacing: 10) {
                    Text("Color range").font(.subheadline.weight(.medium))
                    Picker("Depth color range", selection: $camera.lidar.range) {
                        ForEach(LidarSettings.ranges, id: \.self) { range in Text("\(range) m").tag(range) }
                    }
                    .pickerStyle(.segmented)
                }
                Toggle("Smooth depth", isOn: $camera.lidar.smooth)
                    .font(.subheadline.weight(.medium))
                    .tint(accent)
                    .disabled(camera.activity != .ready)
            }
        }
        .disabled(!canEditEffects)
    }

    private var lidarBodyControls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                if camera.lidar.display == .lines {
                    lookSlider("Line spacing", value: $camera.lidar.lineSpacing, range: 0...1)
                    lookSlider("Line thickness", value: $camera.lidar.lineThickness, range: 0...1)
                } else {
                    lookSlider("Sweep speed", value: $camera.lidar.sweepSpeed, range: 0...1)
                    lookSlider("Band width", value: $camera.lidar.sweepWidth, range: 0...1)
                }
            }
            lookSlider("Overlay strength", value: $camera.lidar.effectOpacity, range: 0...1)
        }
        .tint(accent)
        .padding(.horizontal, 7)
    }

    private var modeControls: some View {
        HStack(spacing: 3) {
            ForEach(CameraMode.allCases) { mode in
                let selected = camera.mode == mode
                Button { camera.selectMode(mode) } label: {
                    Text(mode.rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? accent : .white)
                        .padding(.horizontal, 11)
                        .frame(minHeight: 36)
                        .background(selected ? panel : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!camera.activity.canConfigure)
            }
        }
        .padding(3)
        .background(.black.opacity(0.62), in: Capsule())
    }

    private var shutterRow: some View {
        ZStack {
            HStack {
                Button { showAdjustments.toggle() } label: {
                    Label("Adjust", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(showAdjustments ? accent : .white)
                        .padding(.horizontal, 11)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint(showAdjustments ? "Closes camera adjustments" : "Opens camera adjustments")
                .disabled(!canEditEffects)
                Spacer()
                if camera.mode != .lidar || camera.activity == .unavailable { switchCameraButton }
            }
            shutter
        }
        .padding(.horizontal, 8)
    }

    private var switchCameraButton: some View {
        let unavailable = camera.activity == .unavailable
        return Button {
            if unavailable { camera.retry() }
            else { camera.engine.flip() }
        } label: {
            Image(systemName: unavailable ? "arrow.clockwise" : "camera.rotate")
                .font(.system(size: 18, weight: .medium))
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.65), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(unavailable ? "Retry camera" : "Switch camera")
        .disabled(!camera.activity.canConfigure)
        .opacity(camera.activity.canConfigure ? 1 : 0.45)
    }

    private var exposureControls: some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Picker("Stacking mode", selection: $camera.exposure.style) {
                    ForEach(ExposureStyle.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                Menu {
                    Picker("Exposure duration", selection: $camera.exposure.seconds) {
                        ForEach(LongExposureSettings.durations, id: \.self) { seconds in
                            Text("\(seconds) seconds").tag(seconds)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text("\(camera.exposure.seconds) s").monospacedDigit()
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .background(panel, in: RoundedRectangle(cornerRadius: 9))
                }
                .accessibilityLabel("Exposure duration")
                .accessibilityValue("\(camera.exposure.seconds) seconds")
                Button { camera.exposure.farFocus.toggle() } label: {
                    Label("Focus", systemImage: "infinity")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(camera.exposure.farFocus ? Color.black : .white)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(camera.exposure.farFocus ? accent : panel,
                                    in: RoundedRectangle(cornerRadius: 9))
                }
                .accessibilityLabel("Lock focus at farthest distance")
                .accessibilityValue(camera.exposure.farFocus ? "On" : "Off")
                .disabled(!camera.info.supportsFarFocus)
                .opacity(camera.info.supportsFarFocus ? 1 : 0.45)
            }
            .buttonStyle(.plain)
            .disabled(camera.activity != .ready)
            Text("Use a tripod")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var canEditEffects: Bool { camera.activity == .ready || camera.activity == .recording }

    private var effectsControls: some View {
        HStack(spacing: 8) {
            VStack(spacing: 4) {
                filterPicker
                tuneButton
            }
            .frame(maxWidth: camera.mode.supportsReshape ? 158 : .infinity)
            if camera.mode.supportsReshape { reshapeControls }
        }
        .buttonStyle(.plain)
        .disabled(!canEditEffects)
    }

    private var filterPicker: some View {
        Menu {
            Picker("Filter", selection: filterSelection) {
                Text(CameraFilter.original.rawValue).tag(CameraFilter.original)
                Section("Studio") {
                    ForEach(CameraFilter.studio) { Text($0.rawValue).tag($0) }
                }
                Section("Creative") {
                    ForEach(CameraFilter.creative) { Text($0.rawValue).tag($0) }
                }
                Section("Classic") {
                    ForEach(CameraFilter.classic) { Text($0.rawValue).tag($0) }
                }
            }
        } label: {
            effectLabel(camera.look.filter.rawValue, selected: !camera.look.isNeutral)
        }
        .accessibilityLabel("Filter")
        .accessibilityValue(camera.look.filter.rawValue)
    }

    private var tuneButton: some View {
        Button {
            showLookOptions.toggle()
            if showLookOptions { showReshapeOptions = false }
        } label: {
            Label("Tune", systemImage: "dial.medium")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(showLookOptions ? accent : .white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(panel, in: RoundedRectangle(cornerRadius: 10))
        }
        .accessibilityHint(showLookOptions ? "Hides filter sliders" : "Shows filter sliders")
    }

    private var filterSelection: Binding<CameraFilter> {
        Binding(get: { camera.look.filter }, set: { filter in
            camera.look.filter = filter
            lookSection = filter.studioStyle == nil ? .color : .effect
        })
    }

    private var lookOptions: some View {
        VStack(spacing: 7) {
            if let style = camera.look.filter.studioStyle {
                Picker("Filter adjustments", selection: $lookSection) {
                    Text(LookSection.effect.rawValue).tag(LookSection.effect)
                    Text(LookSection.color.rawValue).tag(LookSection.color)
                }
                .pickerStyle(.segmented)
                if lookSection == .effect {
                    studioOptions(style)
                } else {
                    colorOptions
                }
            } else {
                colorOptions
            }
        }
        .tint(accent)
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
        .disabled(!canEditEffects)
    }

    private func studioOptions(_ style: StudioStyle) -> some View {
        let labels = style.controls
        return VStack(spacing: 4) {
            HStack(spacing: 12) {
                lookSlider(labels.amount, value: $camera.look.effectTuning.amount, range: 0...1)
                if style == .liquidChrome || style == .stageTan {
                    lookSlider(labels.detail, value: $camera.look.effectTuning.detail, range: 0...1)
                } else {
                    lookSlider(labels.palette, value: $camera.look.effectTuning.palette, range: 0...1)
                }
            }
            HStack(spacing: 12) {
                if style == .liquidChrome {
                    Picker(labels.palette, selection: $camera.look.effectTuning.metalFinish) {
                        ForEach(MetalFinish.allCases, id: \.self) { finish in
                            Text(finish.rawValue).tag(finish)
                        }
                    }
                    .pickerStyle(.segmented)
                } else if style == .stageTan {
                    lookSlider(labels.palette, value: $camera.look.effectTuning.palette, range: 0...1)
                    Menu {
                        Picker("Tan tone", selection: $camera.look.effectTuning.tanTone) {
                            ForEach(TanTone.allCases, id: \.self) { tone in
                                Text(tone.rawValue).tag(tone)
                            }
                        }
                    } label: {
                        Label(camera.look.effectTuning.tanTone.rawValue, systemImage: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .accessibilityLabel("Tan tone")
                    .accessibilityValue(camera.look.effectTuning.tanTone.rawValue)
                } else {
                    lookSlider(labels.detail, value: $camera.look.effectTuning.detail, range: 0...1)
                }
                resetLookButton("Reset effect") { camera.look.effectTuning = style.defaultTuning }
            }
            if style == .stageTan {
                lookSlider("Vascular Detail", value: $camera.look.effectTuning.vascularDetail, range: 0...1)
            }
        }
    }

    private var colorOptions: some View {
        VStack(spacing: 4) {
            HStack(spacing: 12) {
                lookSlider("Saturation", value: $camera.look.tuning.saturation)
                lookSlider("Contrast", value: $camera.look.tuning.contrast)
            }
            HStack(spacing: 12) {
                lookSlider("Warmth", value: $camera.look.tuning.warmth)
                lookSlider("Exposure", value: $camera.look.tuning.exposure, range: -1.5...1.5, step: 0.1, showsStops: true)
            }
            HStack(spacing: 12) {
                if camera.look.filter != .original {
                    lookSlider("Filter strength", value: $camera.look.tuning.intensity, range: 0...1)
                } else {
                    Spacer(minLength: 0)
                }
                resetLookButton("Reset color") { camera.look.tuning = LookTuning() }
            }
        }
    }

    private func resetLookButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
    }

    private func lookSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double> = -1...1,
                            step: Double = 0.05, showsStops: Bool = false) -> some View {
        let amount = value.wrappedValue
        let reading = showsStops ? "\(amount.formatted(.number.precision(.fractionLength(1)))) EV"
            : "\(Int((amount * 100).rounded()))%"
        return VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text(title)
                Spacer(minLength: 4)
                Text(reading).monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.caption)
            .accessibilityHidden(true)
            Slider(value: value, in: range, step: step) { Text(title) }
                .accessibilityValue(reading)
        }
    }

    private var reshapeControls: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("Waist & Belly")
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                Text(camera.reshape.strength == 0 ? "Off" : "\(Int((camera.reshape.strength * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(camera.reshape.strength > 0 ? accent : Color.secondary)
                    .accessibilityHidden(true)
                Button {
                    showReshapeOptions.toggle()
                    if showReshapeOptions { showLookOptions = false }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(showReshapeOptions ? accent : .white)
                        .frame(width: 32, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reshape settings")
            }
            Slider(value: $camera.reshape.strength, in: 0...1, step: 0.05) {
                Text("Waist and belly reshape strength")
            }
            .tint(accent)
            if camera.reshape.strength > 0 {
                Text(torsoStatusLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private var reshapeOptions: some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("Reshape mode", selection: $camera.reshape.mode) {
                ForEach(TorsoReshapeMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            if camera.reshape.mode == .manual {
                Toggle("Follow hips", isOn: $camera.reshape.manual.followHips)
                    .font(.subheadline)
                    .tint(accent)
                    .accessibilityHint("Moves the manual target with your hips")
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Width").font(.caption)
                        Slider(value: $camera.reshape.manual.width, in: ManualTorsoTarget.widthRange) { Text("Target width") }
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Height").font(.caption)
                        Slider(value: $camera.reshape.manual.height, in: ManualTorsoTarget.heightRange) { Text("Target height") }
                    }
                    Button {
                        let defaults = ManualTorsoTarget()
                        camera.reshape.manual.center = defaults.center
                        camera.reshape.manual.width = defaults.width
                        camera.reshape.manual.height = defaults.height
                        camera.reshape.manual.followOffset = defaults.followOffset
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset manual target")
                }
                .tint(accent)
                profilePicker(selection: $camera.reshape.manual.profile, manual: true)
            } else {
                HStack(spacing: 9) {
                    Text("Lower").font(.caption)
                    Slider(value: $camera.reshape.height, in: -1...1, step: 0.1) { Text("Reshape target height") }
                        .tint(accent)
                    Text("Higher").font(.caption)
                    Button { camera.reshape.height = 0 } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption.weight(.semibold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reset reshape height")
                }
                profilePicker(selection: $camera.reshape.profile, manual: false)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
        .disabled(!canEditEffects)
    }

    private func profilePicker(selection: Binding<TorsoProfile>, manual: Bool) -> some View {
        Picker("Body position", selection: selection) {
            ForEach(TorsoProfile.allCases) { profile in
                Text(manual && profile == .auto ? "Front / back" : profile.rawValue).tag(profile)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityHint("Belly left and right refer to the side of the preview")
    }

    private var torsoStatusLabel: String {
        if camera.reshape.isFollowingHips, camera.torsoTracking != .unavailable {
            return camera.torsoTracking == .tracking ? "Following hips" : "Finding hips"
        }
        if camera.reshape.mode == .manual, camera.torsoTracking != .unavailable {
            let profile = camera.reshape.manual.profile
            return profile == .auto ? "Manual · Front / back" : "Manual · \(profile.rawValue)"
        }
        switch camera.torsoTracking {
        case .off, .searching: return "Frame your shoulders and hips"
        case .tracking: return "Torso tracked"
        case .unavailable: return "Reshape unavailable"
        }
    }

    private func effectLabel(_ title: String, selected: Bool) -> some View {
        HStack(spacing: 7) {
            Text(title).lineLimit(1)
            Spacer(minLength: 2)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(selected ? accent : .white)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(panel, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var shutter: some View {
        if camera.activity.isExposing {
            Button { camera.engine.shutter() } label: {
                Label("Cancel", systemImage: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 20)
                    .frame(minHeight: 46)
                    .background(panel, in: Capsule())
            }
            .buttonStyle(.plain)
            .frame(height: 76)
        } else {
            captureButton
        }
    }

    private var captureButton: some View {
        let video = camera.mode.recordsVideo
        let long = camera.mode == .longExposure
        let stopping = camera.activity == .recording || camera.activity == .startingVideo
        return Button { camera.engine.shutter() } label: {
            ZStack {
                Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2)
                    .frame(width: 72, height: 72)
                RoundedRectangle(cornerRadius: stopping ? 6 : 32)
                    .fill(video ? Color(red: 0.97, green: 0.31, blue: 0.29) : long ? accent : .white)
                    .frame(width: stopping ? 27 : 58, height: stopping ? 27 : 58)
            }
            .frame(width: 78, height: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(camera.activity != .ready && !stopping)
        .opacity(camera.activity == .ready || stopping ? 1 : 0.5)
        .accessibilityLabel(stopping ? "Stop recording" : captureLabel)
    }

    private var captureLabel: String {
        switch camera.mode {
        case .photo: return "Take photo"
        case .video: return "Record video"
        case .lidar: return "Record LiDAR video"
        case .longExposure: return "Start long exposure"
        }
    }

    private func placeFocus(at point: CGPoint, in size: CGSize) {
        guard camera.activity == .ready || camera.activity == .recording else { return }
        if camera.mode == .longExposure, camera.exposure.farFocus, camera.info.supportsFarFocus { return }
        guard framing.imageFrame(imageSize: camera.frameSize, viewSize: size).contains(point) else { return }
        camera.engine.focus(at: imagePoint(at: point, in: size))
        focusPoint = point
        let token = UUID()
        focusToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if focusToken == token { focusPoint = nil }
        }
    }

    private func imagePoint(at point: CGPoint, in size: CGSize) -> CGPoint {
        let frame = framing.imageFrame(imageSize: camera.frameSize, viewSize: size)
        guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(1, max(0, (point.x - frame.minX) / frame.width)),
                       y: min(1, max(0, (point.y - frame.minY) / frame.height)))
    }
}
