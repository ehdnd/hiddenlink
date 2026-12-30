import CoreImage

/// 사진에 찍힌 QR 코드를 읽는다.
enum QrPhoto {
    /// 짝을 지을 수 있는 코드가 없으면 nil.
    static func tablet(in photo: Data) async -> PairedTablet? {
        guard let image = CIImage(data: photo),
              let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return nil }
        let texts = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        return texts.lazy.compactMap { PairedTablet($0) }.first
    }
}
