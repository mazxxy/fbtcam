// Servidor TCP + serializacao dos quadros. Um cliente por vez.
//
// Backpressure de proposito: so serializa e envia o proximo quadro quando o
// anterior terminou de sair. Se a rede nao acompanha, quadros sao PULADOS -
// quadro velho e pior que quadro nenhum num rastreador.

import ARKit
import Network
import Compression
import CoreImage
import Foundation

final class Servidor {
    private var escuta: NWListener?
    private var conexao: NWConnection?
    private var ocupado = false
    private let fila = DispatchQueue(label: "fbtcam.rede")
    private let ctx = CIContext()   // caro: criar UMA vez
    var enviados = 0
    var estadoConexao = "esperando o PC conectar (porta 8123)"

    // JPEG retrato enviado: 540x720, o mesmo tamanho que o pipeline do PC
    // ja usa - zero surpresa do outro lado
    private let escala: CGFloat = 540.0 / 1440.0

    func iniciar() {
        let l = try? NWListener(using: .tcp, on: 8123)
        l?.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            self.conexao?.cancel()
            self.conexao = c
            self.ocupado = false
            self.estadoConexao = "PC conectado"
            c.stateUpdateHandler = { [weak self] st in
                if case .failed = st { self?.derrubar() }
                if case .cancelled = st { self?.derrubar() }
            }
            c.start(queue: self.fila)
        }
        l?.start(queue: fila)
        escuta = l
    }

    private func derrubar() {
        conexao = nil
        ocupado = false
        estadoConexao = "esperando o PC conectar (porta 8123)"
    }

    func enviar(frame: ARFrame) {
        guard conexao != nil, !ocupado, let sd = frame.sceneDepth else { return }
        ocupado = true

        // --- RGB: landscape do sensor -> retrato -> 540x720 -> JPEG -----
        // .right assume a orientacao padrao do sensor com o aparelho em pe.
        // Se a imagem chegar deitada/invertida no PC, trocar para .left e
        // ajustar as intrinsics abaixo - e o primeiro ponto a conferir.
        var img = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
        img = img.transformed(by: CGAffineTransform(scaleX: escala, y: escala))
        guard let jpeg = ctx.jpegRepresentation(
                of: img, colorSpace: CGColorSpaceCreateDeviceRGB(),
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
        else { ocupado = false; return }

        // --- intrinsics: do sensor landscape pro JPEG retrato ------------
        // rotacao 90 graus horaria troca os eixos: fx<->fy, cx' = H - cy,
        // cy' = cx (H = altura landscape, 1440); depois escala tudo
        let K = frame.camera.intrinsics
        let s = Float(escala)
        let fx = K.columns.1.y * s
        let fy = K.columns.0.x * s
        let cx = (1440.0 - K.columns.2.y) * s
        let cy = K.columns.2.x * s

        // --- depth e confianca: girar pra retrato e comprimir ------------
        guard let (depth, dw, dh) = Servidor.girarFloat32(sd.depthMap) else { ocupado = false; return }
        let conf = sd.confidenceMap.flatMap { Servidor.girarUInt8($0) }
        let depthZ = Servidor.deflate(depth)
        let confZ = conf.map { Servidor.deflate($0.0) } ?? Data()

        let cab: [String: Any] = [
            "t": frame.timestamp,
            "fx": fx, "fy": fy, "cx": cx, "cy": cy,
            "w": Int(1440 * escala), "h": Int(1920 * escala),
            "dw": dw, "dh": dh,
            "njpeg": jpeg.count, "ndepth": depthZ.count, "nconf": confZ.count,
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: cab) else { ocupado = false; return }

        var pacote = Data("FBT1".utf8)
        var n = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &n) { pacote.append(contentsOf: $0) }
        pacote.append(json)
        pacote.append(jpeg)
        pacote.append(depthZ)
        pacote.append(confZ)

        conexao?.send(content: pacote, completion: .contentProcessed { [weak self] erro in
            guard let self = self else { return }
            self.ocupado = false
            if erro == nil { self.enviados += 1 } else { self.derrubar() }
        })
    }

    // gira um CVPixelBuffer Float32 (landscape W x H) 90 graus horario e
    // devolve (dados retrato, largura nova, altura nova)
    static func girarFloat32(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let passo = CVPixelBufferGetBytesPerRow(pb) / MemoryLayout<Float32>.size
        let src = base.assumingMemoryBound(to: Float32.self)
        var out = [Float32](repeating: 0, count: w * h)
        // (x,y) landscape -> retrato CW: x' = h-1-y, y' = x; retrato tem
        // largura h e altura w
        for y in 0..<h {
            for x in 0..<w {
                out[x * h + (h - 1 - y)] = src[y * passo + x]
            }
        }
        return (out.withUnsafeBufferPointer { Data(buffer: $0) }, h, w)
    }

    static func girarUInt8(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let passo = CVPixelBufferGetBytesPerRow(pb)
        let src = base.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                out[x * h + (h - 1 - y)] = src[y * passo + x]
            }
        }
        return (Data(out), h, w)
    }

    // deflate CRU (sem header zlib): no PC, zlib.decompress(dados, -15)
    static func deflate(_ dados: Data) -> Data {
        let capacidade = dados.count + 512
        var dst = [UInt8](repeating: 0, count: capacidade)
        let n = dados.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
            compression_encode_buffer(
                &dst, capacidade,
                src.bindMemory(to: UInt8.self).baseAddress!, dados.count,
                nil, COMPRESSION_ZLIB)
        }
        // se nao coube comprimido (nao acontece com depth real), manda cru
        // com marcador impossivel? Nao: devolve o proprio deflate ou o dado
        // sem compressao nunca - o cabecalho ja diz o tamanho exato enviado.
        return n > 0 ? Data(dst[0..<n]) : dados
    }

    func enderecos() -> String {
        var lista: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let primeiro = ifaddr else { return "sem rede" }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: primeiro, next: { $0.pointee.ifa_next }) {
            let sa = ptr.pointee.ifa_addr.pointee
            guard sa.sa_family == UInt8(AF_INET) else { continue }
            let nome = String(cString: ptr.pointee.ifa_name)
            if nome == "lo0" { continue }
            var addr = ptr.pointee.ifa_addr.pointee
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(&addr, socklen_t(sa.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                lista.append("\(nome): \(String(cString: host))")
            }
        }
        return lista.isEmpty ? "sem rede (ligue o Acesso Pessoal)" : lista.joined(separator: "\n")
    }
}
