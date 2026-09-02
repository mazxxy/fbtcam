// Servidor TCP + serializacao dos quadros. Um cliente por vez.
//
// Backpressure de proposito: so serializa e envia o proximo quadro quando o
// anterior terminou de sair. Se a rede nao acompanha, quadros sao PULADOS -
// quadro velho e pior que quadro nenhum num rastreador.
//
// O header JSON leva "caps" (o que esta ligado) e "v": 2 - o PC le e se
// adapta sozinho. Campos opcionais por quadro: kp2d (17 juntas 2D no espaco
// do JPEG, se Corpo 2D ligado) e campose (matriz 4x4 do ARKit, coluna a
// coluna, sempre que o motor for ARKit).
//
// Correcoes da revisao v3:
//   - enderecos(): ifa_addr pode ser nil (interface sem IP, ex. pdp_ip) e
//     desembrulhar isso crashava o app na primeira tela. Agora pula.
//   - deflate: se a compressao nao coubesse, mandava o dado CRU sem avisar
//     e o PC quebraria no zlib. Agora pula o quadro; buffer com folga real.
//   - dimensoes do sensor lidas do buffer, nao fixas.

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
    var caps: [String: Any] = [:]
    // largura do JPEG retrato enviado (540 ou 720); a altura segue o aspecto
    var larguraAlvo: CGFloat = 540

    func iniciar() {
        let l = try? NWListener(using: .tcp, on: 8123)
        l?.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            self.conexao?.cancel()
            self.conexao = c
            self.ocupado = false
            self.estadoConexao = "PC conectado"
            // so a conexao ATUAL pode derrubar o estado: ao cancelar a
            // antiga, o handler dela disparava e zerava a nova - medido no
            // primeiro teste real como 4 reconexoes seguidas antes de
            // estabilizar (cada scan de porta do PC deixava uma conexao morta)
            c.stateUpdateHandler = { [weak self, weak c] st in
                guard let self = self, let c = c, c === self.conexao else { return }
                if case .failed = st { self.derrubar() }
                if case .cancelled = st { self.derrubar() }
            }
            c.start(queue: self.fila)
            self.receberAcks(c)
        }
        l?.start(queue: fila)
        escuta = l
    }

    private func derrubar() {
        conexao = nil
        ocupado = false
        estadoConexao = "esperando o PC conectar (porta 8123)"
    }

    // ---- caminho ARKit ---------------------------------------------------
    func enviar(frame: ARFrame, suavizado: Bool) {
        guard conexao != nil, !ocupado else { return }
        guard let sd = suavizado ? frame.smoothedSceneDepth : frame.sceneDepth
        else { return }
        ocupado = true

        // dimensoes REAIS do sensor neste formato (60 fps pode mudar)
        let W = CGFloat(CVPixelBufferGetWidth(frame.capturedImage))    // landscape
        let H = CGFloat(CVPixelBufferGetHeight(frame.capturedImage))
        let escala = larguraAlvo / H
        let wOut = Int((H * escala).rounded())
        let hOut = Int((W * escala).rounded())

        // sensor landscape -> retrato -> escala -> JPEG.
        // .right assume a orientacao padrao com o aparelho em pe; se chegar
        // deitada no PC, trocar por .left e ajustar as intrinsics abaixo.
        var img = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
        img = img.transformed(by: CGAffineTransform(scaleX: escala, y: escala))
        guard let jpeg = jpegDe(img) else { ocupado = false; return }

        // intrinsics: rotacao 90 CW troca eixos (fx<->fy, cx' = H - cy,
        // cy' = cx), depois escala
        let K = frame.camera.intrinsics
        let s = Float(escala)
        let fx = K.columns.1.y * s
        let fy = K.columns.0.x * s
        let cx = (Float(H) - K.columns.2.y) * s
        let cy = K.columns.2.x * s

        guard let (depth, dw, dh) = Servidor.girarFloat32(sd.depthMap)
        else { ocupado = false; return }
        let conf = sd.confidenceMap.flatMap { Servidor.girarUInt8($0) }

        var extras: [String: Any] = [:]
        let m = frame.camera.transform
        extras["campose"] = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
            .flatMap { [ $0.x, $0.y, $0.z, $0.w ] }

        // corpo 2D: jointLandmarks vem normalizado (0..1) no buffer
        // LANDSCAPE; girar junto com a imagem: x' = 1 - y, y' = x
        if let corpo = frame.detectedBody {
            var kp: [[Float]] = []
            for p in corpo.skeleton.jointLandmarks {
                if p.x.isNaN || p.y.isNaN {
                    kp.append([-1, -1, 0])
                } else {
                    kp.append([(1.0 - Float(p.y)) * Float(wOut),
                               Float(p.x) * Float(hOut), 1])
                }
            }
            extras["kp2d"] = kp
        }

        empacotar(jpeg: jpeg, depth: depth, conf: conf?.0,
                  t: frame.timestamp, fx: fx, fy: fy, cx: cx, cy: cy,
                  w: wOut, h: hOut, dw: dw, dh: dh, extras: extras)
    }

    // ---- caminho comum (usado tambem pelo motor AVFoundation) ------------
    func jpegDe(_ img: CIImage) -> Data? {
        return ctx.jpegRepresentation(
            of: img, colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.8])
    }

    func empacotar(jpeg: Data, depth: Data, conf: Data?,
                   t: Double, fx: Float, fy: Float, cx: Float, cy: Float,
                   w: Int, h: Int, dw: Int, dh: Int,
                   extras: [String: Any]) {
        guard let depthZ = Servidor.deflate(depth) else { ocupado = false; return }
        var confZ = Data()
        if let c = conf {
            guard let z = Servidor.deflate(c) else { ocupado = false; return }
            confZ = z
        }

        var cab: [String: Any] = [
            "v": 3, "caps": caps, "dtype": "f16", "ack": true,
            "t": t, "fx": fx, "fy": fy, "cx": cx, "cy": cy,
            "w": w, "h": h, "dw": dw, "dh": dh,
            "njpeg": jpeg.count, "ndepth": depthZ.count, "nconf": confZ.count,
        ]
        for (k, v) in extras { cab[k] = v }
        guard let json = try? JSONSerialization.data(withJSONObject: cab)
        else { ocupado = false; return }

        var pacote = Data("FBT1".utf8)
        var n = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &n) { pacote.append(contentsOf: $0) }
        pacote.append(json)
        pacote.append(jpeg)
        pacote.append(depthZ)
        pacote.append(confZ)

        seq += 1
        let minhaSeq = seq
        conexao?.send(content: pacote, completion: .contentProcessed { [weak self] erro in
            guard let self = self else { return }
            if erro != nil { self.derrubar(); return }
            self.enviados += 1
            // ACK: o proximo quadro so sai quando o PC disser que consumiu
            // este (1 byte). Um quadro em voo, fila zero dos dois lados - a
            // 60 fps sem isso eram ~100 Mbps no WiFi com o PC consumindo
            // metade, e a diferenca virava fila e atraso. Se o PC for antigo
            // e nao mandar ack, o fallback de 250 ms libera sozinho.
            self.fila.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
                guard let self = self, self.seq == minhaSeq, self.ocupado else { return }
                self.ocupado = false
            }
        })
    }

    private var seq = 0

    // laco de recepcao: cada byte que chega do PC e um ack
    private func receberAcks(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] dados, _, fim, erro in
            guard let self = self else { return }
            if dados != nil { self.ocupado = false }
            if erro == nil && !fim { self.receberAcks(c) }
        }
    }

    func tentarReservar() -> Bool {
        if conexao == nil || ocupado { return false }
        ocupado = true
        return true
    }
    func liberar() { ocupado = false }

    // gira um CVPixelBuffer Float32 (landscape W x H) 90 graus horario
    static func girarFloat32(_ pb: CVPixelBuffer) -> (Data, Int, Int)? {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let passo = CVPixelBufferGetBytesPerRow(pb) / MemoryLayout<Float32>.size
        let src = base.assumingMemoryBound(to: Float32.self)
        // float16: metade dos bytes no WiFi. Resolucao a 2 m e ~2 mm, a 1 m
        // ~1 mm - abaixo do ruido do LiDAR (5-10 mm). O PC le "dtype":"f16".
        var out = [Float16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                out[x * h + (h - 1 - y)] = Float16(src[y * passo + x])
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

    // deflate CRU (sem header zlib): no PC, zlib.decompress(dados, -15).
    // nil = nao coube (dado incompressivel); quem chama PULA o quadro em
    // vez de mandar cru - dado cru com cabecalho de comprimido derrubaria
    // o decoder do PC.
    static func deflate(_ dados: Data) -> Data? {
        let capacidade = dados.count + dados.count / 8 + 4096
        var dst = [UInt8](repeating: 0, count: capacidade)
        let n = dados.withUnsafeBytes { (src: UnsafeRawBufferPointer) -> Int in
            compression_encode_buffer(
                &dst, capacidade,
                src.bindMemory(to: UInt8.self).baseAddress!, dados.count,
                nil, COMPRESSION_ZLIB)
        }
        return n > 0 ? Data(dst[0..<n]) : nil
    }

    func enderecos() -> String {
        var lista: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let primeiro = ifaddr else { return "sem rede" }
        defer { freeifaddrs(ifaddr) }
        for ptr in sequence(first: primeiro, next: { $0.pointee.ifa_next }) {
            // interface sem endereco (ex. celular sem IP) tem ifa_addr nil
            guard let addrPtr = ptr.pointee.ifa_addr else { continue }
            let sa = addrPtr.pointee
            guard sa.sa_family == UInt8(AF_INET) else { continue }
            let nome = String(cString: ptr.pointee.ifa_name)
            if nome == "lo0" { continue }
            var addr = sa
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(&addr, socklen_t(sa.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                lista.append("\(nome): \(String(cString: host))")
            }
        }
        return lista.isEmpty ? "sem rede (ligue o Acesso Pessoal)" : lista.joined(separator: "\n")
    }
}
