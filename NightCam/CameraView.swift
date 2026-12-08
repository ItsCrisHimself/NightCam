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
    @Published var crashReport: String?
    @Published private(set) var torsoTracking = TorsoTrackingStatus.off
    @Published private(set) var followedWaist: CGPoint?
    @Published var look = CameraLook() {
        didSet { engine.setLook(look) }
    }
    @Published var reshape = TorsoReshapeSettings() {
        didSet { engine.setReshape(reshape) }
    }
    @Published var retouch = RetouchSettings() {
        didSet { engine.setRetouch(retouch) }
    }
    @Published var exposure = LongExposureSettings() {
        didSet { engine.setExposureSettings(exposure) }
    }
    @Published var lidar = LidarSettings() {
        didSet { engine.setLidar(lidar) }
    }
    @Published var clone = CloneSettings() {
        didSet { engine.setClone(clone) }
    }
    /// 4K instead of 1080p in Video.
    @Published var fullResolution = false {
        didSet { engine.setFullResolution(fullResolution) }
    }
    @Published private(set) var cloneStatus = CloneStatus.none
    /// Filters saved with their sliders, kept between launches.
    @Published private(set) var savedLooks = SavedLooks.load() {
        didSet { SavedLooks.store(savedLooks) }
    }
    /// Which way the phone is standing. The whole app turns to match.
    @Published private(set) var turn = DeviceTurn.portrait
    private let tilt = TiltWatcher()

    init() {
        crashReport = Diagnostics.start()
        engine.onEvent = { [weak self] event in
            guard let self = self else { return }
            switch event {
            case let .activity(activity):
                if activity == .ready, self.activity == .unavailable || self.activity == .configuring,
                   self.notice?.isError == true { self.notice = nil }
                self.activity = activity
            case let .camera(info): self.info = info
            case let .frameSize(size): self.frameSize = size
            case let .depthReading(reading): self.depthReading = reading
            case let .torsoTracking(status): self.torsoTracking = status
            case let .followedWaist(center): self.followedWaist = center
            case let .clone(status): self.cloneStatus = status
            case let .notice(message, isError): self.notice = Notice(message: message, isError: isError)
            }
        }
        tilt.onChange = { [weak self] turn in
            self?.turn = turn
            self?.engine.setTurn(turn)
            InterfaceRotation.follow(turn)
        }
        tilt.start()
    }

    func selectMode(_ mode: CameraMode) {
        guard mode != self.mode, activity.canConfigure else { return }
        self.mode = mode
        if mode == .lidar { depthReading = .waiting }
        notice = nil
        engine.changeMode(mode)
    }

    /// Saves the current filter and its sliders. The same name replaces the saved filter with that name.
    func saveLook(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty ? suggestedLookName : String(trimmed.prefix(40))
        var saved = SavedLook(name: title, look: look)
        if let index = savedLooks.firstIndex(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) {
            saved.id = savedLooks[index].id
            savedLooks[index] = saved
        } else {
            savedLooks.append(saved)
        }
        notice = Notice(message: "Saved \u{201C}\(title)\u{201D}. Pick it at the top of the filter menu.", isError: false)
    }

    func deleteLook(_ saved: SavedLook) {
        savedLooks.removeAll { $0.id == saved.id }
    }

    /// Starts the search for your hips over.
    func findHipsAgain() {
        engine.restartHipSearch()
    }

    /// The filter's name, numbered if that name is taken.
    var suggestedLookName: String {
        let base = look.filter.rawValue
        let taken = Set(savedLooks.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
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
    private enum AdjustControl: Hashable {
        case saturation, contrast, warmth, exposure, intensity
        case effectAmount, effectPalette, effectDetail, vascular, metalFinish, tanTone
        case waist, followHips, targetWidth, targetHeight, bodyPosition
        case lidarView, lidarRange, relief, smoothing, detail, lidarSmooth, lineSpacing, lineThickness, sweepSpeed, sweepWidth, overlay
        case stacking, duration, farFocus
        case cloneLength, cloneDelay
        case clearSkin, bodyHair

        var isWaist: Bool {
            switch self {
            case .waist, .followHips, .targetWidth, .targetHeight, .bodyPosition: return true
            default: return false
            }
        }
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @StateObject private var camera = CameraModel()
    @GestureState private var pinchStart: CGFloat?
    /// The zoom slider's position while it's being dragged, so it doesn't jump back between camera updates.
    @State private var zoomDraft: Double?
    @State private var focusPoint: CGPoint?
    @State private var focusToken = UUID()
    @State private var framing = ViewfinderFraming.fill
    @State private var viewOnly = false
    @State private var showAdjustments = false
    @State private var selectedControl: AdjustControl?
    @State private var manualDragCenter: CGPoint?
    @State private var showsCloneOptions = false
    @State private var namingLook = false
    @State private var lookName = ""

    private let panel = Color(red: 0.098, green: 0.111, blue: 0.129)
    private let accent = Color(red: 1, green: 0.77, blue: 0.39)

    var body: some View {
        ZStack {
            viewfinder.ignoresSafeArea()
            if !viewOnly { controlsScrim }
            if sidewaysLayout {
                sidewaysScreen
            } else {
                VStack(spacing: 6) {
                    topStack
                    Spacer(minLength: 0)
                    if !viewOnly { controls }
                }
            }
            cloneOverlay
                .allowsHitTesting(false)
        }
        .background(.black)
        .persistentSystemOverlays(viewOnly ? .hidden : .automatic)
        .task(id: scenePhase) {
            switch scenePhase {
            case .active:
                Diagnostics.setOnScreen(true)
                camera.engine.setForeground(true)
                camera.engine.start()
            case .background:
                Diagnostics.setOnScreen(false)
                camera.engine.setForeground(false)
            default:
                break
            }
        }
    }

    /// Sideways the screen is short, so the controls move into a column on the side the phone's bottom is
    /// on, like the Camera app, and the preview keeps the middle.
    private var sidewaysLayout: Bool { verticalSizeClass == .compact }
    private var controlsOnLeft: Bool { camera.turn == .topRight }

    private var topStack: some View {
        VStack(spacing: 6) {
            header
            if let report = camera.crashReport { crashBanner(report) }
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
        }
    }

    private var sidewaysScreen: some View {
        HStack(spacing: 0) {
            if !viewOnly, controlsOnLeft { sideColumn }
            ZStack(alignment: controlsOnLeft ? .leading : .trailing) {
                VStack(spacing: 6) {
                    topStack
                    Spacer(minLength: 0)
                    if !viewOnly {
                        if showAdjustments {
                            if showsZoom { zoomSlider.frame(maxWidth: 460) }
                            adjustmentPanel.frame(maxWidth: 640)
                        } else {
                            if showsDepthReadout, !camera.lidar.display.isDepthOnly { depthLegend }
                            if showsZoom { zoomSlider.frame(maxWidth: 460) }
                        }
                    }
                }
                .padding(.bottom, 4)
            }
            if !viewOnly, !controlsOnLeft { sideColumn }
        }
    }

    private var sideColumn: some View {
        VStack(spacing: 8) {
            modeControls(vertical: true)
            Spacer(minLength: 4)
            shutter
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                if camera.mode == .lidar, camera.activity != .unavailable { lidarPhotoButton }
                switchCameraButton
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
    }

    // Reaches the screen edges, so no strip of preview shows past it.
    @ViewBuilder private var controlsScrim: some View {
        if sidewaysLayout {
            HStack(spacing: 0) {
                if !controlsOnLeft { Spacer(minLength: 0) }
                LinearGradient(colors: [.clear, .black.opacity(0.5), .black.opacity(0.82)],
                               startPoint: controlsOnLeft ? .trailing : .leading,
                               endPoint: controlsOnLeft ? .leading : .trailing)
                    .frame(width: 240)
                if controlsOnLeft { Spacer(minLength: 0) }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        } else {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(colors: [.clear, .black.opacity(0.55), .black.opacity(0.88)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: showAdjustments ? 320 : 260)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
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
                if camera.mode == .video { resolutionButton }
                if sidewaysLayout {
                    adjustButton
                    if camera.mode == .video { cloneButton }
                }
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

    private func crashBanner(_ report: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(accent)
            Text(report)
                .font(.caption.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { camera.crashReport = nil } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 12)
        .padding(.vertical, 6)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 14)
    }

    private var viewfinder: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                MetalPreview(device: camera.engine.metalDevice, frames: camera.engine.frames, framing: framing,
                             onCaptureButton: { camera.engine.shutter() })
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
                .updating($pinchStart) { value, start, _ in
                    // Starts from the current zoom every pinch, even if the last one was cut off.
                    if start == nil { start = camera.info.zoom }
                    camera.engine.zoom((start ?? 1) * value)
                })
        }
        .clipped()
    }

    // Sideways, the waist follows your hips with their size converted, so the portrait guides
    // wouldn't line up and are hidden.
    private var sidewaysBody: Bool { camera.mode.supportsReshape && camera.turn.isSideways }

    /// The camera reports a portrait frame; a sideways screen shows it turned.
    private func shownFrameSize(in viewSize: CGSize) -> CGSize {
        let size = camera.frameSize
        guard viewSize.width > viewSize.height, size.width < size.height else { return size }
        return CGSize(width: size.height, height: size.width)
    }

    private var showsManualGuide: Bool {
        !viewOnly && !sidewaysBody && canEditEffects && camera.mode.supportsReshape
            && (camera.reshape.strength > 0 || showAdjustments && activeControl?.isWaist == true)
            && (!camera.reshape.isFollowingHips || camera.followedWaist != nil)
    }

    private var alignmentHint: String? {
        if sidewaysBody, !viewOnly, showAdjustments, activeControl?.isWaist == true {
            return "Phone sideways: the waist follows your hips"
        }
        if !viewOnly, canEditEffects, camera.mode.supportsReshape, camera.reshape.isFollowingHips {
            return camera.torsoTracking == .searching ? "Keep your hips in view" : nil
        }
        if showsManualGuide {
            return camera.reshape.manual.profile == .auto
                ? "Line up both sides of your waist with the yellow marks"
                : "Center your waist and line up your belly edge with the yellow mark"
        }
        return nil
    }

    private func manualGuide(in viewSize: CGSize) -> some View {
        let frame = framing.imageFrame(imageSize: shownFrameSize(in: viewSize), viewSize: viewSize)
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

    /// Every camera but LiDAR zooms, front and back.
    private var showsZoom: Bool { camera.mode != .lidar }

    /// The camera's zoom range. Before the camera reports one, a typical range keeps the slider usable.
    private var zoomLow: Double {
        let low = Double(camera.info.minZoom)
        let high = Double(camera.info.maxZoom)
        if high > low * 1.01 { return low }
        return 1
    }

    private var zoomHigh: Double {
        let low = Double(camera.info.minZoom)
        let high = Double(camera.info.maxZoom)
        if high > low * 1.01 { return high }
        return 10
    }

    /// 0% is the widest the camera goes and 100% the closest. The steps are even to the eye, like a pinch.
    private func zoomFraction(_ zoom: Double) -> Double {
        let low = zoomLow
        let high = zoomHigh
        let fraction = Foundation.log(Swift.max(zoom, low) / low) / Foundation.log(high / low)
        return Swift.min(1, Swift.max(0, fraction))
    }

    private func zoomValue(_ fraction: Double) -> Double {
        let low = zoomLow
        let high = zoomHigh
        return low * Foundation.pow(high / low, fraction)
    }

    private var zoomSlider: some View {
        let shownZoom = Double(camera.info.zoom)
        var fraction = zoomFraction(shownZoom)
        var zoom = shownZoom
        if let draft = zoomDraft {
            fraction = draft
            zoom = zoomValue(draft)
        }
        let percent = Int((fraction * 100).rounded())
        let times = String(format: "%.1f×", zoom)
        return HStack(spacing: 10) {
            Image(systemName: "minus.magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityHidden(true)
            Slider(value: Binding(get: { fraction }, set: { value in
                zoomDraft = value
                camera.engine.zoom(CGFloat(zoomValue(value)))
            }), in: 0...1, onEditingChanged: { editing in
                if !editing { zoomDraft = nil }
            })
            .tint(accent)
            .accessibilityLabel("Zoom")
            .accessibilityValue("\(percent) percent, \(times)")
            Image(systemName: "plus.magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .accessibilityHidden(true)
            VStack(alignment: .trailing, spacing: 0) {
                Text("\(percent)%")
                    .font(.system(size: 14, weight: .bold).monospacedDigit())
                Text(times)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 44, alignment: .trailing)
            .accessibilityHidden(true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(.black.opacity(0.72), in: Capsule())
        .disabled(!(camera.activity == .ready || camera.activity == .recording))
    }

    private var controls: some View {
        VStack(spacing: 5) {
            if showAdjustments {
                if showsZoom { zoomSlider }
                adjustmentPanel
            } else {
                if showsDepthReadout, !camera.lidar.display.isDepthOnly { depthLegend }
                if showsZoom { zoomSlider }
                modeControls()
            }
            shutterRow
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 3)
    }

    // Shows one setting at a time so the preview stays visible while adjusting.
    private var adjustmentPanel: some View {
        VStack(spacing: 6) {
            if let control = activeControl {
                controlDetail(control)
                    .tint(accent)
                    .padding(.horizontal, 4)
                    .frame(minHeight: 44)
            }
            chipBar
        }
        .padding(8)
        .background(.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 16))
        .disabled(!canEditEffects)
    }

    private var showsFilterMenu: Bool {
        camera.mode != .lidar || camera.lidar.display.isBodyEffect
    }

    private var effectControls: [AdjustControl] {
        guard let style = camera.look.filter.studioStyle else { return [] }
        switch style {
        case .liquidChrome: return [.effectAmount, .effectDetail, .metalFinish]
        case .stageTan: return [.effectAmount, .effectDetail, .effectPalette, .vascular, .tanTone]
        default: return [.effectAmount, .effectPalette, .effectDetail]
        }
    }

    private var adjustControls: [AdjustControl] {
        var look = effectControls
        if camera.look.filter != .original { look.append(.intensity) }
        look += [AdjustControl.saturation, .contrast, .warmth, .exposure]
        switch camera.mode {
        case .lidar:
            if camera.lidar.display.isDepthOnly { return [.lidarView, .relief, .smoothing, .lidarRange, .lidarSmooth] }
            guard camera.lidar.display.isBodyEffect else { return [.lidarView, .relief, .smoothing, .detail, .lidarRange, .lidarSmooth] }
            var depth: [AdjustControl] = [.lidarView]
            depth += camera.lidar.display == .lines ? [.lineSpacing, .lineThickness] : [.sweepSpeed, .sweepWidth]
            depth.append(.overlay)
            return depth + look
        case .longExposure:
            let exposure: [AdjustControl] = [.stacking, .duration, .farFocus]
            return exposure + look
        case .photo, .video:
            let skin: [AdjustControl] = [.clearSkin, .bodyHair]
            let waist: [AdjustControl] = [.waist, .followHips, .targetWidth, .targetHeight, .bodyPosition]
            let clone: [AdjustControl] = camera.mode == .video ? [.cloneLength, .cloneDelay] : []
            return look + skin + waist + clone
        }
    }

    private var activeControl: AdjustControl? {
        let available = adjustControls
        if let selected = selectedControl, available.contains(selected) { return selected }
        return available.first
    }

    private var chipBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                if showsFilterMenu { filterPicker }
                ForEach(adjustControls, id: \.self) { control in
                    let selected = activeControl == control
                    Button { selectedControl = control } label: {
                        Text(controlTitle(control))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(selected ? Color.black : .white)
                            .padding(.horizontal, 11)
                            .frame(minHeight: 36)
                            .background(selected ? accent : panel, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 2)
        }
    }

    private func controlTitle(_ control: AdjustControl) -> String {
        let labels = camera.look.filter.studioStyle?.controls
        switch control {
        case .saturation: return "Saturation"
        case .contrast: return "Contrast"
        case .warmth: return "Warmth"
        case .exposure: return "Exposure"
        case .intensity: return "Filter strength"
        case .effectAmount: return labels?.amount ?? "Amount"
        case .effectPalette: return labels?.palette ?? "Palette"
        case .effectDetail: return labels?.detail ?? "Detail"
        case .vascular: return "Vascular Detail"
        case .metalFinish: return labels?.palette ?? "Metal"
        case .tanTone: return "Tan tone"
        case .waist: return "Waist & Belly"
        case .followHips: return "Follow hips"
        case .targetWidth: return "Target width"
        case .targetHeight: return "Target height"
        case .bodyPosition: return "Body position"
        case .lidarView: return "View"
        case .lidarRange: return "Color range"
        case .relief: return "Relief"
        case .smoothing: return "Smoothing"
        case .detail: return "Detail"
        case .lidarSmooth: return "Fill gaps"
        case .lineSpacing: return "Line spacing"
        case .lineThickness: return "Line thickness"
        case .sweepSpeed: return "Sweep speed"
        case .sweepWidth: return "Band width"
        case .overlay: return "Overlay strength"
        case .stacking: return "Stacking"
        case .duration: return "Duration"
        case .farFocus: return "Focus"
        case .cloneLength: return "Clone length"
        case .cloneDelay: return "Clone delay"
        case .clearSkin: return "Clear skin"
        case .bodyHair: return "Body hair"
        }
    }

    @ViewBuilder private func controlDetail(_ control: AdjustControl) -> some View {
        let defaults = camera.look.filter.studioStyle?.defaultTuning ?? StudioTuning()
        let lidarDefaults = LidarSettings()
        let exposureLocked = camera.activity != .ready
        switch control {
        case .saturation:
            adjustSlider(control, value: $camera.look.tuning.saturation) { camera.look.tuning.saturation = 0 }
        case .contrast:
            adjustSlider(control, value: $camera.look.tuning.contrast) { camera.look.tuning.contrast = 0 }
        case .warmth:
            adjustSlider(control, value: $camera.look.tuning.warmth) { camera.look.tuning.warmth = 0 }
        case .exposure:
            adjustSlider(control, value: $camera.look.tuning.exposure, range: -1.5...1.5, step: 0.1, stops: true) {
                camera.look.tuning.exposure = 0
            }
        case .intensity:
            adjustSlider(control, value: $camera.look.tuning.intensity, range: 0...1) { camera.look.tuning.intensity = 1 }
        case .effectAmount:
            adjustSlider(control, value: $camera.look.effectTuning.amount, range: 0...1) {
                camera.look.effectTuning.amount = defaults.amount
            }
        case .effectPalette:
            adjustSlider(control, value: $camera.look.effectTuning.palette, range: 0...1) {
                camera.look.effectTuning.palette = defaults.palette
            }
        case .effectDetail:
            adjustSlider(control, value: $camera.look.effectTuning.detail, range: 0...1) {
                camera.look.effectTuning.detail = defaults.detail
            }
        case .vascular:
            adjustSlider(control, value: $camera.look.effectTuning.vascularDetail, range: 0...1) {
                camera.look.effectTuning.vascularDetail = defaults.vascularDetail
            }
        case .metalFinish:
            Picker(controlTitle(control), selection: $camera.look.effectTuning.metalFinish) {
                ForEach(MetalFinish.allCases, id: \.self) { finish in Text(finish.rawValue).tag(finish) }
            }
            .pickerStyle(.segmented)
        case .tanTone:
            Picker(controlTitle(control), selection: $camera.look.effectTuning.tanTone) {
                ForEach(TanTone.allCases, id: \.self) { tone in Text(tone.rawValue).tag(tone) }
            }
            .pickerStyle(.segmented)
        case .waist:
            VStack(alignment: .leading, spacing: 0) {
                if camera.reshape.strength > 0 {
                    Text(torsoStatusLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                adjustSlider(control, value: $camera.reshape.strength, range: 0...1, zeroLabel: "Off") {
                    camera.reshape.strength = 0
                }
            }
        case .followHips:
            Toggle("Follow hips", isOn: $camera.reshape.manual.followHips)
                .font(.subheadline)
                .accessibilityHint("Moves the manual target with your hips")
        case .targetWidth:
            adjustSlider(control, value: $camera.reshape.manual.width, range: ManualTorsoTarget.widthRange, step: 0.01) {
                resetManualTarget()
            }
        case .targetHeight:
            adjustSlider(control, value: $camera.reshape.manual.height, range: ManualTorsoTarget.heightRange, step: 0.01) {
                resetManualTarget()
            }
        case .bodyPosition:
            profilePicker(selection: $camera.reshape.manual.profile)
        case .lidarView:
            Picker(controlTitle(control), selection: $camera.lidar.display) {
                ForEach(LidarDisplay.allCases) { display in Text(display.rawValue).tag(display) }
            }
            .pickerStyle(.segmented)
        case .lidarRange:
            Picker(controlTitle(control), selection: $camera.lidar.range) {
                ForEach(LidarSettings.ranges, id: \.self) { range in Text(range == 0 ? "Auto" : "\(range) m").tag(range) }
            }
            .pickerStyle(.segmented)
        case .relief:
            adjustSlider(control, value: $camera.lidar.relief, range: 0...1) {
                camera.lidar.relief = lidarDefaults.relief
            }
        case .smoothing:
            adjustSlider(control, value: $camera.lidar.smoothing, range: 0...1) {
                camera.lidar.smoothing = lidarDefaults.smoothing
            }
        case .detail:
            adjustSlider(control, value: $camera.lidar.detail, range: 0...1) {
                camera.lidar.detail = lidarDefaults.detail
            }
        case .lidarSmooth:
            Toggle("Fill depth gaps", isOn: $camera.lidar.smooth)
                .font(.subheadline)
                .disabled(camera.activity != .ready)
        case .lineSpacing:
            adjustSlider(control, value: $camera.lidar.lineSpacing, range: 0...1) {
                camera.lidar.lineSpacing = lidarDefaults.lineSpacing
            }
        case .lineThickness:
            adjustSlider(control, value: $camera.lidar.lineThickness, range: 0...1) {
                camera.lidar.lineThickness = lidarDefaults.lineThickness
            }
        case .sweepSpeed:
            adjustSlider(control, value: $camera.lidar.sweepSpeed, range: 0...1) {
                camera.lidar.sweepSpeed = lidarDefaults.sweepSpeed
            }
        case .sweepWidth:
            adjustSlider(control, value: $camera.lidar.sweepWidth, range: 0...1) {
                camera.lidar.sweepWidth = lidarDefaults.sweepWidth
            }
        case .overlay:
            adjustSlider(control, value: $camera.lidar.effectOpacity, range: 0...1) {
                camera.lidar.effectOpacity = lidarDefaults.effectOpacity
            }
        case .stacking:
            Picker(controlTitle(control), selection: $camera.exposure.style) {
                ForEach(ExposureStyle.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(exposureLocked)
        case .duration:
            Picker(controlTitle(control), selection: $camera.exposure.seconds) {
                ForEach(LongExposureSettings.durations, id: \.self) { seconds in Text("\(seconds) s").tag(seconds) }
            }
            .pickerStyle(.segmented)
            .disabled(exposureLocked)
        case .farFocus:
            Toggle(isOn: $camera.exposure.farFocus) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Lock focus at infinity").font(.subheadline)
                    Text("Use a tripod").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .disabled(exposureLocked || !camera.info.supportsFarFocus)
        case .cloneLength:
            Picker(controlTitle(control), selection: $camera.clone.length) {
                ForEach(CloneSettings.lengths, id: \.self) { seconds in Text("\(seconds) s").tag(seconds) }
            }
            .pickerStyle(.segmented)
            .disabled(camera.cloneStatus.isBusy)
        case .cloneDelay:
            Picker(controlTitle(control), selection: $camera.clone.delay) {
                ForEach(CloneSettings.delays, id: \.self) { seconds in Text("\(seconds) s wait").tag(seconds) }
            }
            .pickerStyle(.segmented)
            .disabled(camera.cloneStatus.isBusy)
        case .clearSkin:
            retouchSlider(control, value: $camera.retouch.clearSkin, note: "Evens out redness and clears small spots") {
                camera.retouch.clearSkin = 0
            }
        case .bodyHair:
            retouchSlider(control, value: $camera.retouch.bodyHair, note: "Fades body hair. 100% removes it") {
                camera.retouch.bodyHair = 0
            }
        }
    }

    private func retouchSlider(_ control: AdjustControl, value: Binding<Double>, note: String,
                               reset: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(note)
                .font(.caption2)
                .foregroundStyle(.secondary)
            adjustSlider(control, value: value, range: 0...1, zeroLabel: "Off", reset: reset)
        }
    }

    private func adjustSlider(_ control: AdjustControl, value: Binding<Double>, range: ClosedRange<Double> = -1...1,
                              step: Double = 0.05, stops: Bool = false, zeroLabel: String? = nil,
                              reset: @escaping () -> Void) -> some View {
        let title = controlTitle(control)
        let amount = value.wrappedValue
        let reading: String
        if let zeroLabel = zeroLabel, amount == 0 {
            reading = zeroLabel
        } else if stops {
            reading = "\(amount.formatted(.number.precision(.fractionLength(1)))) EV"
        } else {
            reading = "\(Int((amount * 100).rounded()))%"
        }
        return HStack(spacing: 8) {
            Slider(value: value, in: range, step: step) { Text(title) }
                .accessibilityValue(reading)
            Text(reading)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 46, alignment: .trailing)
                .accessibilityHidden(true)
            Button(action: reset) {
                Image(systemName: "arrow.counterclockwise")
                    .font(.caption.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset \(title)")
        }
    }

    private func resetManualTarget() {
        let defaults = ManualTorsoTarget()
        camera.reshape.manual.center = defaults.center
        camera.reshape.manual.width = defaults.width
        camera.reshape.manual.height = defaults.height
        camera.reshape.manual.followOffset = defaults.followOffset
        camera.findHipsAgain()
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
        case .waiting: return "Waiting for depth"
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
            Text(camera.lidar.range == 0 ? "Far" : "\(camera.lidar.range) m")
        }
        .font(.caption.monospacedDigit())
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.black.opacity(0.69), in: Capsule())
        .accessibilityLabel(camera.lidar.range == 0 ? "Depth colors, near to far" : "Depth colors, near to \(camera.lidar.range) meters")
    }

    private func modeControls(vertical: Bool = false) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
        return layout {
            ForEach(CameraMode.allCases) { mode in
                let selected = camera.mode == mode
                Button { camera.selectMode(mode) } label: {
                    Text(mode.rawValue)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(selected ? accent : .white)
                        .padding(.horizontal, 11)
                        .frame(maxWidth: vertical ? .infinity : nil, minHeight: vertical ? 34 : 36)
                        .background(selected ? panel : .clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!camera.activity.canConfigure)
            }
        }
        .padding(3)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 21, style: .continuous))
        .fixedSize()
    }

    // Like the Camera app's resolution switch. Changing it restarts the camera, so not while busy.
    private var resolutionButton: some View {
        let full = camera.fullResolution
        let enabled = camera.activity == .ready && !camera.cloneStatus.isBusy
        return Button { camera.fullResolution.toggle() } label: {
            Text(full ? "4K" : "HD")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(full ? accent : .white)
                .frame(minWidth: 50, minHeight: 44)
                .background(.black.opacity(0.62), in: Capsule())
                .overlay(Capsule().strokeBorder(accent.opacity(full ? 0.7 : 0), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(full ? "4K video" : "HD video")
        .accessibilityHint(full ? "Switches to 1080p" : "Switches to 4K")
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private var adjustButton: some View {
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
    }

    private var shutterRow: some View {
        ZStack {
            HStack {
                adjustButton
                if camera.mode == .video { cloneButton }
                Spacer()
                if camera.mode == .lidar, camera.activity != .unavailable { lidarPhotoButton }
                switchCameraButton
            }
            shutter
        }
        .padding(.horizontal, 8)
    }

    private var cloneButton: some View {
        let placed = camera.cloneStatus.placed
        let ready = placed > 0
        let enabled = camera.activity == .ready && !camera.cloneStatus.isBusy
        return Button {
            if ready { showsCloneOptions = true }
            else { camera.engine.startClone() }
        } label: {
            Image(systemName: "person.2.fill")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(ready ? accent : .white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.65), in: Circle())
                .overlay(Circle().strokeBorder(accent.opacity(ready ? 0.8 : 0), lineWidth: 1.5))
                .overlay(alignment: .topTrailing) {
                    if ready {
                        Text("\(placed)")
                            .font(.caption2.weight(.heavy))
                            .monospacedDigit()
                            .foregroundStyle(.black)
                            .frame(width: 17, height: 17)
                            .background(accent, in: Circle())
                            .offset(x: 3, y: -3)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ready ? "Clones, \(placed) placed" : "Record a clone")
        .accessibilityHint(ready ? "Add another clone or remove clones" : "Counts down, then records you as a clone")
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .confirmationDialog("Clones", isPresented: $showsCloneOptions, titleVisibility: .hidden) {
            if placed < CloneSettings.maxClones {
                Button("Add clone \(placed + 1)") { camera.engine.startClone() }
            }
            Button(placed > 1 ? "Remove clone \(placed)" : "Remove clone", role: .destructive) {
                camera.engine.removeLastClone()
            }
            if placed > 1 {
                Button("Remove all clones", role: .destructive) { camera.engine.removeAllClones() }
            }
        }
    }

    // Big enough to read from where you stand.
    @ViewBuilder private var cloneOverlay: some View {
        switch camera.cloneStatus {
        case let .countdown(seconds):
            cloneCount(seconds, caption: "Get into place for your clone", color: .white)
        case let .capturing(seconds):
            cloneCount(seconds, caption: "Recording your clone", color: Color(red: 1, green: 0.36, blue: 0.33))
        case let .recordCountdown(seconds):
            cloneCount(seconds, caption: "Recording starts", color: accent)
        case .saving:
            HStack(spacing: 8) {
                ProgressView().tint(accent)
                Text("Placing your clone").font(.headline)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.black.opacity(0.75), in: Capsule())
        case .none, .ready:
            EmptyView()
        }
    }

    private func cloneCount(_ seconds: Int, caption: String, color: Color) -> some View {
        VStack(spacing: 2) {
            Text("\(seconds)")
                .font(.system(size: 132, weight: .heavy, design: .rounded))
                .monospacedDigit()
            Text(caption)
                .font(.title3.weight(.semibold))
        }
        .foregroundStyle(color)
        .shadow(color: .black.opacity(0.85), radius: 8)
        .accessibilityElement(children: .combine)
    }

    private var lidarPhotoButton: some View {
        Button { camera.engine.captureStill() } label: {
            Image(systemName: "camera.fill")
                .font(.system(size: 17, weight: .medium))
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.65), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Take LiDAR photo")
        .disabled(!canEditEffects)
        .opacity(canEditEffects ? 1 : 0.45)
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

    private var canEditEffects: Bool { camera.activity == .ready || camera.activity == .recording }

    private var filterPicker: some View {
        let styled = !camera.look.isNeutral
        return Menu {
            if !camera.savedLooks.isEmpty {
                Section("Saved") {
                    ForEach(camera.savedLooks) { saved in
                        Button { applySaved(saved) } label: {
                            if saved.matches(camera.look) {
                                Label(saved.name, systemImage: "checkmark")
                            } else {
                                Text(saved.name)
                            }
                        }
                    }
                }
            }
            Section {
                Button {
                    lookName = camera.suggestedLookName
                    namingLook = true
                } label: {
                    Label("Save this filter\u{2026}", systemImage: "square.and.arrow.down")
                }
                if !camera.savedLooks.isEmpty {
                    Menu {
                        ForEach(camera.savedLooks) { saved in
                            Button(saved.name, role: .destructive) { camera.deleteLook(saved) }
                        }
                    } label: {
                        Label("Delete a saved filter", systemImage: "trash")
                    }
                }
            }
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
            HStack(spacing: 5) {
                Image(systemName: "camera.filters")
                Text(camera.look.filter.rawValue).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(styled ? accent : Color.white)
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background(panel, in: Capsule())
            .overlay(Capsule().strokeBorder(accent.opacity(styled ? 0.7 : 0), lineWidth: 1))
        }
        .accessibilityLabel("Filter")
        .accessibilityValue(camera.look.filter.rawValue)
        .alert("Save filter", isPresented: $namingLook) {
            TextField("Name", text: $lookName)
            Button("Save") { camera.saveLook(named: lookName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves \(camera.look.filter.rawValue) with all its sliders, so you can pick it again in one tap. Using a saved name replaces it.")
        }
    }

    private func applySaved(_ saved: SavedLook) {
        guard let look = saved.applied(to: camera.look) else { return }
        camera.look = look
        selectedControl = effectControls.first ?? (look.filter == .original ? AdjustControl.saturation : AdjustControl.intensity)
    }

    private var filterSelection: Binding<CameraFilter> {
        Binding(get: { camera.look.filter }, set: { filter in
            camera.look.filter = filter
            selectedControl = effectControls.first ?? (filter == .original ? AdjustControl.saturation : AdjustControl.intensity)
        })
    }

    private func profilePicker(selection: Binding<TorsoProfile>) -> some View {
        Picker("Body position", selection: selection) {
            ForEach(TorsoProfile.allCases) { profile in
                Text(profile == .auto ? "Front / back" : profile.rawValue).tag(profile)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityHint("Belly left and right refer to the side of the preview")
    }

    private var torsoStatusLabel: String {
        if camera.reshape.isFollowingHips, camera.torsoTracking != .unavailable {
            return camera.torsoTracking == .tracking ? "Following hips" : "Finding hips"
        }
        if camera.torsoTracking == .unavailable { return "Reshape unavailable" }
        let profile = camera.reshape.manual.profile
        return profile == .auto ? "Manual · Front / back" : "Manual · \(profile.rawValue)"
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
        // A clone countdown or capture can be cancelled with the shutter too.
        let stopping = camera.activity == .recording || camera.activity == .startingVideo
            || camera.cloneStatus.isBusy && camera.cloneStatus != .saving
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
        guard framing.imageFrame(imageSize: shownFrameSize(in: size), viewSize: size).contains(point) else { return }
        // The focus point is set in portrait camera coordinates.
        let screen = size.width > size.height ? camera.turn : .portrait
        camera.engine.focus(at: screen.portraitPoint(imagePoint(at: point, in: size)))
        focusPoint = point
        let token = UUID()
        focusToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if focusToken == token { focusPoint = nil }
        }
    }

    private func imagePoint(at point: CGPoint, in size: CGSize) -> CGPoint {
        let frame = framing.imageFrame(imageSize: shownFrameSize(in: size), viewSize: size)
        guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(1, max(0, (point.x - frame.minX) / frame.width)),
                       y: min(1, max(0, (point.y - frame.minY) / frame.height)))
    }
}
