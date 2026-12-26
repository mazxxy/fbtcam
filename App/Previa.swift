// A imagem do iPhone no app do Mac, para voce se enquadrar sem ver a tela do telefone.
// So sai se o Mac pedir, e vai cifrada com uma chave que existe apenas nos dois apps instalados
// (previa.chave, criada no Mac de quem instala). Sem a chave no app, a imagem nunca sai do telefone.
// iPhone e Mac usam este mesmo arquivo.
import CryptoKit
import Foundation

enum Previa {
    static let pede: UInt8 = 12, vem: UInt8 = 13, tam = 1200
    static let chave: SymmetricKey? = Bundle.main.url(forResource: "previa", withExtension: "chave")
        .flatMap { try? Data(contentsOf: $0) }.flatMap { $0.count == 32 ? SymmetricKey(data: $0) : nil }

    struct Quadro {
        var larg: Float, alt: Float, tem: Bool, pontos: [Float], frase: String, jpeg: Data
    }

    static func cab(_ tipo: UInt8, _ parte: Int, _ partes: Int, _ seq: UInt32) -> Data {
        var d = Data("FBT2".utf8); d.append(contentsOf: [tipo, UInt8(parte), UInt8(partes), 0])
        withUnsafeBytes(of: seq) { d.append(contentsOf: $0) }; d.append(Data(count: 8)); return d       // 20 bytes, como os outros
    }

    static func pedido() -> Data? {
        guard let k = chave, let c = try? AES.GCM.seal(Data("previa".utf8), using: k).combined else { return nil }
        return cab(pede, 0, 1, 0) + c
    }
    static func vale(_ d: Data) -> Bool {
        guard let k = chave, d.count > 20, let s = try? AES.GCM.SealedBox(combined: Data(d.dropFirst(20))), let a = try? AES.GCM.open(s, using: k) else { return false }
        return a == Data("previa".utf8)
    }

    static func fecha(_ q: Quadro, seq: UInt32) -> [Data] {
        guard let k = chave else { return [] }
        let f = Data(q.frase.utf8.prefix(250)); var d = Data()
        for v in [q.larg, q.alt, q.tem ? 1 : 0] + q.pontos { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        d.append(UInt8(f.count)); d.append(f); d.append(q.jpeg)
        guard let c = try? AES.GCM.seal(d, using: k).combined else { return [] }
        let n = (c.count + tam - 1) / tam
        if n > 250 { return [] }
        return (0..<n).map { cab(vem, $0, n, seq) + c[($0 * tam)..<min(c.count, ($0 + 1) * tam)] }
    }
    static func abre(_ c: Data) -> Quadro? {
        guard let k = chave, let s = try? AES.GCM.SealedBox(combined: c), let a = try? AES.GCM.open(s, using: k) else { return nil }
        let d = [UInt8](a); if d.count < 325 { return nil }
        let v = (0..<81).map { i in d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4 * i, as: Float.self) } }
        let n = Int(d[324]); if d.count < 325 + n || !v.allSatisfy({ $0.isFinite }) { return nil }
        return Quadro(larg: v[0], alt: v[1], tem: v[2] > 0, pontos: Array(v[3...]), frase: String(decoding: d[325..<(325 + n)], as: UTF8.self), jpeg: Data(d[(325 + n)...]))
    }

    /// junta os pedacos do quadro mais novo; faltou um, espera o proximo quadro
    struct Junta {
        private var seq: UInt32 = 0, tem: [Int: Data] = [:]
        mutating func poe(_ d: Data) -> Quadro? {
            let b = [UInt8](d.prefix(20)); if b.count < 20 || d.count < 21 || b[4] != vem || b[5] >= b[6] { return nil }
            let s = b.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) }
            if s != seq { seq = s; tem = [:] }
            tem[Int(b[5])] = Data(d.dropFirst(20))
            if tem.count < Int(b[6]) { return nil }
            let c = (0..<Int(b[6])).reduce(into: Data()) { $0.append(tem[$1] ?? Data()) }; tem = [:]
            return abre(c)
        }
    }
}
