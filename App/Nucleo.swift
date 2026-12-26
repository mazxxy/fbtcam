// Nucleo sem ARKit nem tela: recorte da pessoa, rede de pose e pacotes.
// Compila tambem no macOS, e assim o GitHub testa isto com imagem de verdade
// antes de gerar o app (ferramentas/prova.swift).

import CoreImage
import CoreML
import CoreVideo
import Foundation

struct Caixa {            // centro e tamanho, em pixels da imagem em pe
    var cx, cy, w, h: CGFloat
}

struct Pontos {
    var xyc = [Float](repeating: 0, count: 26 * 3)   // x, y (pixels em pe), confianca
    func conf(_ j: Int) -> Float { xyc[3 * j + 2] }

    /// caixa para o proximo quadro, ou nil se a pessoa sumiu
    func proxima() -> Caixa? {
        var x0 = Float.infinity, y0 = Float.infinity, x1 = -Float.infinity, y1 = -Float.infinity
        var n = 0
        for j in 0..<26 where xyc[3 * j + 2] > 0.35 {
            n += 1
            x0 = min(x0, xyc[3 * j]); x1 = max(x1, xyc[3 * j])
            y0 = min(y0, xyc[3 * j + 1]); y1 = max(y1, xyc[3 * j + 1])
        }
        if n < 6 { return nil }
        // pes sumiram: abre a caixa para o lado das pernas, senao ela encolhe e eles nunca voltam
        if max(conf(15), conf(24)) < 0.35 || max(conf(16), conf(25)) < 0.35, max(conf(11), conf(12)) > 0.3, max(conf(5), conf(6)) > 0.3 {
            let hx = (xyc[33] + xyc[36]) / 2, hy = (xyc[34] + xyc[37]) / 2          // meio do quadril
            let dx = hx - (xyc[15] + xyc[18]) / 2, dy = hy - (xyc[16] + xyc[19]) / 2  // ombros -> quadril
            let px = hx + 1.9 * dx, py = hy + 1.9 * dy, folga = 0.3 * hypotf(dx, dy)
            x0 = min(x0, px - folga); x1 = max(x1, px + folga); y0 = min(y0, py); y1 = max(y1, py)
        }
        return Caixa(cx: CGFloat(x0 + x1) / 2, cy: CGFloat(y0 + y1) / 2,
                     w: max(CGFloat(x1 - x0), 160), h: max(CGFloat(y1 - y0), 260))
    }
}

final class RedePose {
    let largura: Int
    let altura: Int
    let nome: String
    private let modelo: MLModel
    private let ctx: CIContext
    private var pool: CVPixelBufferPool?

    init(url: URL, largura: Int, altura: Int, nome: String) throws {
        let c = MLModelConfiguration()
        c.computeUnits = .cpuAndNeuralEngine
        modelo = try MLModel(contentsOf: url, configuration: c)
        self.largura = largura; self.altura = altura; self.nome = nome
        // sem gerencia de cor: a rede quer o valor do pixel como ele e
        ctx = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
                                  .cacheIntermediates: false])
        let a: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: largura, kCVPixelBufferHeightKey: altura,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &pool)
    }

    /// quadro do sensor (deitado) -> pontos em pixels da imagem EM PE
    /// lado .right: sensor deitado do iPhone. .up: imagem que ja vem em pe (webcam do Mac)
    /// espelho: olha a imagem virada e desvira o resultado (os erros sao outros: a media com a olhada normal treme menos)
    func roda(_ sensor: CVPixelBuffer, _ c: Caixa, lado: CGImagePropertyOrientation = .right, espelho: Bool = false) throws -> Pontos {
        let alturaEmPe = CGFloat(lado == .right ? CVPixelBufferGetWidth(sensor) : CVPixelBufferGetHeight(sensor))
        let razao = CGFloat(largura) / CGFloat(altura)
        let w = max(c.w, c.h * razao) * 1.25
        let e = w / CGFloat(largura)            // pixels da imagem por pixel da rede
        let L = CGFloat(largura), A = CGFloat(altura)
        // Core Image tem y para cima
        let m = CGAffineTransform(translationX: -c.cx, y: -(alturaEmPe - c.cy))
            .concatenating(CGAffineTransform(scaleX: (espelho ? -1 : 1) / e, y: 1 / e))
            .concatenating(CGAffineTransform(translationX: L / 2, y: A / 2))
        let img = CIImage(cvPixelBuffer: sensor).oriented(lado)
            .transformed(by: m, highQualityDownsample: true)
        var pbo: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool!, &pbo)
        guard let pb = pbo else { throw Falha.memoria }
        let q = CGRect(x: 0, y: 0, width: L, height: A)
        ctx.render(img.composited(over: CIImage(color: .black).cropped(to: q)), to: pb, bounds: q, colorSpace: nil)

        let r = try modelo.prediction(from: MLDictionaryFeatureProvider(
            dictionary: ["imagem": MLFeatureValue(pixelBuffer: pb)]))
        guard let x = r.featureValue(for: "x")?.multiArrayValue,
              let y = r.featureValue(for: "y")?.multiArrayValue else { throw Falha.saida }
        var p = Pontos()
        for i in 0..<26 {
            let (px, vx) = RedePose.pico(x, i), (py, vy) = RedePose.pico(y, i), j = espelho ? RedePose.outro[i] : i, dx = (CGFloat(px) / 2 - L / 2) * e
            p.xyc[3 * j] = Float(espelho ? c.cx - dx - e : c.cx + dx)
            p.xyc[3 * j + 1] = Float((CGFloat(py) / 2 - A / 2) * e + c.cy)
            p.xyc[3 * j + 2] = min(vx, vy)
        }
        return p
    }

    /// cada junta e a do outro lado do corpo
    static let outro = [0, 2, 1, 4, 3, 6, 5, 8, 7, 10, 9, 12, 11, 14, 13, 16, 15, 17, 18, 19, 21, 20, 23, 22, 25, 24]

    /// maior valor da linha j, com casa decimal pela parabola dos vizinhos
    static func pico(_ m: MLMultiArray, _ j: Int) -> (Float, Float) {
        let n = m.shape[2].intValue, passo = m.strides[2].intValue
        let base = j * m.strides[1].intValue
        func varre(_ v: (Int) -> Float) -> (Float, Float) {
            var k = 0, mx = v(0)
            for i in 1..<n { let a = v(i); if a > mx { mx = a; k = i } }
            let i = min(max(k, 1), n - 2), l = v(i - 1), c = v(i), r = v(i + 1)
            let d = (l - r) / (2 * (l - 2 * c + r) + 1e-9)
            return (Float(i) + min(max(d, -0.5), 0.5), mx)
        }
        switch m.dataType {
        case .float32:
            let p = m.dataPointer.assumingMemoryBound(to: Float32.self)
            return varre { p[base + $0 * passo] }
        default:
            return varre { m[base + $0 * passo].floatValue }
        }
    }

    enum Falha: Error { case memoria, saida }
}

// ---------------------------------------------------------------- pacotes
// "FBT2" | tipo u8 | parte u8 | partes u8 | 0 | seq u32 | t f64 | corpo  (tudo little-endian)
enum Tipo: UInt8 { case pose = 1, prof = 2, eco = 3 }

struct Pacote {
    var d = Data()
    init(_ tipo: Tipo, seq: UInt32, t: Double, parte: Int = 0, partes: Int = 1) {
        d.append(contentsOf: Array("FBT2".utf8))
        d.append(contentsOf: [tipo.rawValue, UInt8(parte), UInt8(partes), 0])
        poe(seq); poe(t)
    }
    mutating func poe<T>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
    mutating func poe(_ v: [Float]) { v.withUnsafeBytes { d.append(contentsOf: $0) } }
}

enum Empacota {
    /// pontos + camera. K = fx fy cx cy na imagem em pe; pose = matriz 4x4 do ARKit por colunas
    static func pose(seq: UInt32, t: Double, agora: Double, K: [Float], tam: [Float], pose: [Float],
                     ms: Float, estado: UInt32, p: Pontos) -> Data {
        var q = Pacote(.pose, seq: seq, t: t)
        q.poe(agora); q.poe(K); q.poe(tam); q.poe(pose); q.poe(ms); q.poe(estado); q.poe(p.xyc)
        return q.d
    }

    /// pedaco do mapa (milimetros, u16, comprimido) cortado para caber em datagramas.
    /// x0, y0: canto no mapa inteiro em pe (192x256); passo: 1 = resolucao cheia, 2 = um pixel sim, outro nao
    /// total: largura do mapa inteiro em pe (0 = 192, o do ARKit)
    static func prof(seq: UInt32, t: Double, x0: Int, y0: Int, passo: Int, w: Int, h: Int, total: Int = 0, zip: Data) -> [Data] {
        let tam = 1300, n = (zip.count + tam - 1) / tam
        var soma = Data(count: tam)            // o xor de todos: se um pedaco se perder no wifi, o PC refaz
        zip.withUnsafeBytes { (z: UnsafeRawBufferPointer) in soma.withUnsafeMutableBytes { (s: UnsafeMutableRawBufferPointer) in
            for i in 0..<z.count { s[i % tam] ^= z[i] }
        } }
        return (0...n).map { i in
            var q = Pacote(.prof, seq: seq, t: t, parte: i, partes: n)
            for v in [x0, y0, passo, w, h, total] { q.poe(UInt16(v)) }
            q.poe(UInt32(zip.count))
            q.d.append(i == n ? soma : zip.subdata(in: i * tam ..< min((i + 1) * tam, zip.count)))
            return q.d
        }
    }
}
