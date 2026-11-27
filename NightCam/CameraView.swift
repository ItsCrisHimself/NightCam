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
    @Published private(set) var notice: Notice?

    init() {
        engine.onEvent = { [weak self] event in
            guard let self = self else { return }
            switch event {
            case let .activity(activity): self.activity = activity
            case let .camera(info): self.info = info
            case let .frameSize(size): self.frameSize = size
            case let .notice(message, isError): self.notice = Notice(message: message, isError: isError)
            }
        }
    }

    func selectMode(_ mode: CameraMode) {
        guard mode != self.mode, activity.canConfigure else { return }
        self.mode = mode
        notice = nil
        engine.changeMode(mode)
    }

    func dismissNotice(_ id: UUID) {
        if notice?.id == id { notice = nil }
    }
}

struct CameraView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var camera = CameraModel()
    @State private var pinchBase: CGFloat?
    @State private var focusPoint: CGPoint?
    @State private var focusToken = UUID()

    private let background = Color(red: 0.046, green: 0.054, blue: 0.065)
    private let panel = Color(red: 0.098, green: 0.111, blue: 0.129)
    private let accent = Color(red: 1, green: 0.77, blue: 0.39)

    var body: some View {
        VStack(spacing: 0) {
            header
            viewfinder
                .padding(.horizontal, 12)
            controls
                .padding(.horizontal, 16)
        }
        .background(background.ignoresSafeArea())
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
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "camera.aperture")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
                Text("NightCam")
                    .font(.system(size: 20, weight: .semibold))
            }
            Spacer()
            Button { camera.engine.flip() } label: {
                Image(systemName: "camera.rotate")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(panel, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Switch camera")
            .disabled(camera.activity != .ready)
            .opacity(camera.activity == .ready ? 1 : 0.45)
        }
        .padding(.horizontal, 19)
        .padding(.vertical, 8)
    }

    private var viewfinder: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                MetalPreview(device: camera.engine.metalDevice, frames: camera.engine.frames)
                    .accessibilityHidden(true)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(SpatialTapGesture().onEnded { value in
                        placeFocus(at: value.location, in: geometry.size)
                    })
                if let point = focusPoint {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(accent, lineWidth: 1.5)
                        .frame(width: 56, height: 56)
                        .position(point)
                        .allowsHitTesting(false)
                }
                VStack {
                    viewfinderStatus
                    Spacer(minLength: 0)
                    if !camera.info.front, !camera.info.lenses.isEmpty { lensControls }
                }
                .padding(12)
            }
            .simultaneousGesture(MagnificationGesture()
                .onChanged { value in
                    if pinchBase == nil { pinchBase = camera.info.zoom }
                    if let base = pinchBase { camera.engine.zoom(base * value) }
                }
                .onEnded { _ in pinchBase = nil })
        }
        .frame(maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.12))
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var viewfinderStatus: some View {
        if let notice = camera.notice {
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
        VStack(spacing: 12) {
            HStack(spacing: 3) {
                ForEach(CameraMode.allCases) { mode in
                    let selected = camera.mode == mode
                    Button { camera.selectMode(mode) } label: {
                        Text(mode.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(selected ? accent : .secondary)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(selected ? panel : .clear, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .disabled(!camera.activity.canConfigure)
                }
            }
            shutter
        }
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    private var shutter: some View {
        let video = camera.mode == .video
        let stopping = camera.activity == .recording || camera.activity == .startingVideo
        return Button { camera.engine.shutter() } label: {
            ZStack {
                Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2)
                    .frame(width: 72, height: 72)
                RoundedRectangle(cornerRadius: stopping ? 6 : 32)
                    .fill(video ? Color(red: 0.97, green: 0.31, blue: 0.29) : .white)
                    .frame(width: stopping ? 27 : 58, height: stopping ? 27 : 58)
            }
            .frame(width: 78, height: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(camera.activity != .ready && !stopping)
        .opacity(camera.activity == .ready || stopping ? 1 : 0.5)
        .accessibilityLabel(stopping ? "Stop recording" : video ? "Record video" : "Take photo")
    }

    private func placeFocus(at point: CGPoint, in size: CGSize) {
        guard camera.activity == .ready || camera.activity == .recording else { return }
        let fill = CGRect.cameraFill(imageSize: camera.frameSize, viewSize: size)
        guard fill.width > 0, fill.height > 0 else { return }
        camera.engine.focus(at: CGPoint(x: (point.x - fill.minX) / fill.width,
                                       y: (point.y - fill.minY) / fill.height))
        focusPoint = point
        let token = UUID()
        focusToken = token
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            if focusToken == token { focusPoint = nil }
        }
    }
}
