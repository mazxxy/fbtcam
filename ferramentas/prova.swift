// macOS: roda o MESMO Nucleo.swift do app numa imagem e escreve pontos e pacotes.
// swiftc App/Nucleo.swift ferramentas/prova.swift -o prova ; ./prova modelo.mlmodelc W H deitada.png cx cy w h saida
import AppKit
import CoreImage
import CoreML

@main struct Prova {
    static func main() throws {
        let a = CommandLine.arguments
        let n = { (i: Int) in Double(a[i])! }
        let r = try RedePose(url: URL(fileURLWithPath: a[1]), largura: Int(a[2])!, altura: Int(a[3])!, nome: "prova")
        let img = CIImage(contentsOf: URL(fileURLWithPath: a[4]), options: [.colorSpace: NSNull()])!
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(img.extent.width), Int(img.extent.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]] as CFDictionary, &pb)
        CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()]).render(img, to: pb!, bounds: img.extent, colorSpace: nil)
        let c = Caixa(cx: n(5), cy: n(6), w: n(7), h: n(8))
        var p = try r.roda(pb!, c)
        let t0 = Date(); for _ in 0..<50 { p = try r.roda(pb!, c) }
        print("ms por quadro no Mac:", Date().timeIntervalSince(t0) * 20)
        let d = Empacota.pose(seq: 7, t: 1.5, agora: 1.51, K: [1, 2, 3, 4], tam: [1440, 1920], pose: [Float](repeating: 0.5, count: 16), ms: 6, estado: 257, p: p)
        try d.write(to: URL(fileURLWithPath: a[9]))
        var z = [UInt16](); for i in 0..<(96 * 128) { z.append(UInt16((i * 37) % 4000)) }
        let zip = try (z.withUnsafeBufferPointer { Data(buffer: $0) } as NSData).compressed(using: .zlib) as Data
        var tudo = Data(); for q in Empacota.prof(seq: 7, t: 1.5, x0: 3, y0: 5, passo: 1, w: 96, h: 128, zip: zip) { tudo.append(contentsOf: withUnsafeBytes(of: UInt32(q.count)) { Array($0) }); tudo.append(q) }
        try tudo.write(to: URL(fileURLWithPath: a[9] + ".prof"))
    }
}
