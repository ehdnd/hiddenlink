// QR 코드가 가운데 있는 그림을 만든다. 사용법: swift make-qr.swift <글자> <PNG 파일>
import CoreImage
import Foundation

let generator = CIFilter(name: "CIQRCodeGenerator")!
generator.setValue(Data(CommandLine.arguments[1].utf8), forKey: "inputMessage")
let code = generator.outputImage!.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
let picture = code.composited(over: CIImage(color: .white).cropped(to: code.extent.insetBy(dx: -400, dy: -200)))
try CIContext().writePNGRepresentation(of: picture, to: URL(fileURLWithPath: CommandLine.arguments[2]),
                                       format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
