import Foundation
import Vision
import AppKit
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
try VNImageRequestHandler(url: url).perform([request])
let codes = (request.results ?? []).compactMap { $0.payloadStringValue }
print(codes.joined(separator: "\n"))
if !codes.contains("https://testflight.apple.com/join/RrfrXxvD") { exit(1) }
