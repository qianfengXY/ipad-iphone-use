import CoreGraphics
import Foundation
import Vision

func recognizeScreen(_ image: CGImage, fast: Bool = false, origin: CGPoint = .zero) throws -> [[String: Any]] {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = fast ? .fast : .accurate
    request.recognitionLanguages = ["zh-Hans", "en-US"]
    request.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image, orientation: .up).perform([request])
    let width = CGFloat(image.width)
    let height = CGFloat(image.height)
    return (request.results ?? []).compactMap { observation in
        guard let candidate = observation.topCandidates(1).first else { return nil }
        let box = observation.boundingBox
        let pixels = CGRect(x: box.minX * width, y: (1 - box.maxY) * height,
                            width: box.width * width, height: box.height * height)
            .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !pixels.isEmpty else { return nil }
        return ["text": candidate.string, "confidence": candidate.confidence,
                "x": Int(pixels.minX + origin.x), "y": Int(pixels.minY + origin.y),
                "width": Int(pixels.width), "height": Int(pixels.height)]
    }
}
