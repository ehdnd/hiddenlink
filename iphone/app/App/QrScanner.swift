import AVFoundation
import SwiftUI

/// 탭에 나온 QR 코드를 앱 안에서 찍는 화면. 짝을 지을 수 있는 코드가 보이면 바로 닫힌다.
struct QrScanner: View {
    let onFind: (PairedTablet) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// 카메라를 써도 되는지 아직 답을 듣지 못했으면 nil.
    @State private var isAllowed: Bool?
    @State private var sawOtherCode = false
    @State private var hasFound = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if isAllowed == true {
                    CameraView(onRead: read)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    Text(sawOtherCode ? "짝을 짓는 QR 코드가 아닙니다. 탭 앱의 설정 > 연결 방식에서 ‘에어드롭 통로 (시험)’을 고르고 저장하면 나오는 QR 코드를 비춰 주세요."
                                      : "탭 앱에 나온 QR 코드를 비춰 주세요.")
                } else if isAllowed == false {
                    Text("카메라를 쓸 수 없습니다. 아래 ‘설정 열기’를 눌러 ‘카메라’를 켜 주세요. 켤 수 없으면 이 화면을 닫고 ‘사진에서 QR 코드 읽기’를 누르세요.")
                    Button("설정 열기") {
                        if let settings = URL(string: UIApplication.openSettingsURLString) { openURL(settings) }
                    }
                }
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxHeight: .infinity)
            .navigationTitle("QR 코드 찍기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") { dismiss() }
                }
            }
        }
        .task { isAllowed = await AVCaptureDevice.requestAccess(for: .video) && AVCaptureDevice.default(for: .video) != nil }
    }

    private func read(_ text: String) {
        guard !hasFound else { return }  // 화면이 닫히는 동안에도 계속 읽는다.
        guard let tablet = PairedTablet(text) else { return sawOtherCode = true }
        hasFound = true
        dismiss()
        onFind(tablet)
    }
}

private struct CameraView: UIViewRepresentable {
    let onRead: (String) -> Void

    func makeUIView(context: Context) -> CameraPreview { CameraPreview(onRead: onRead) }
    func updateUIView(_ view: CameraPreview, context: Context) {}
    static func dismantleUIView(_ view: CameraPreview, coordinator: ()) { view.stop() }
}

/// 카메라에 보이는 것을 그대로 보여 주면서 QR 코드의 글자를 읽는다.
private final class CameraPreview: UIView, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    /// 카메라를 켜고 끄는 데는 시간이 걸려서 화면이 멈추지 않게 나눈다.
    private let queue = DispatchQueue(label: "app.hiddenlink.camera")
    private let onRead: (String) -> Void

    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    init(onRead: @escaping (String) -> Void) {
        self.onRead = onRead
        super.init(frame: .zero)
        let output = AVCaptureMetadataOutput()
        guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input), session.canAddOutput(output) else { return }
        session.addInput(input)
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else { return }
        output.metadataObjectTypes = [.qr]
        output.setMetadataObjectsDelegate(self, queue: .main)
        if let preview = layer as? AVCaptureVideoPreviewLayer {
            preview.session = session
            preview.videoGravity = .resizeAspectFill
        }
        queue.async { [session] in session.startRunning() }
    }

    required init?(coder: NSCoder) { nil }

    func stop() {
        queue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for case let code as AVMetadataMachineReadableCodeObject in objects {
            if let text = code.stringValue { onRead(text) }
        }
    }
}
