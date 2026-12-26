// ARKit -> rede de pose no Neural Engine -> UDP. Nenhuma imagem sai do telefone.
import ARKit
import AVFoundation
import SwiftUI
import Vision

final class Rastreador: NSObject, ObservableObject, ARSessionDelegate {
    @Published var frase = "Abrindo a câmera"
    @Published var detalhe = ""
    @Published var previa: UIImage?
    @Published var pontos = Pontos()
    @Published var tamanho = CGSize(width: 1440, height: 1920)
    @Published var apagada = false

    let rede = Rede()
    private let sessao = ARSession()
    private let filaAR = DispatchQueue(label: "fbt.ar", qos: .userInteractive)
    private let filaPose = DispatchQueue(label: "fbt.pose", qos: .userInteractive)
    private let filaProf = DispatchQueue(label: "fbt.prof", qos: .userInitiated)
    private let voz = AVSpeechSynthesizer()
    private var redes: [RedePose] = []          // da maior para a menor
    private var qual = 0
    private let trava = NSLock()
    private var ocupado = false
    private var pendente: ARFrame?
    private var caixa: Caixa?
    private var seq: UInt32 = 0
    private var tempos: [Double] = []
    private var aquece = 0
    private var vez = UInt32.random(in: 0..<128)                 // muda quando a camera recomeca: o PC zera o que sabia
    private var semPes = 0
    private var pula = false
    private var contou = 0, desde = CACurrentMediaTime(), fps = 0.0
    private let ctxPrevia = CIContext(options: [.cacheIntermediates: false])
    private var ultimaPrevia = 0.0

    func inicia() {
        UIApplication.shared.isIdleTimerDisabled = true
        rede.aoFalar = { [weak self] t in self?.fala(t) }
        rede.inicia()
        filaPose.async { [self] in
            for (n, w, h) in [("pose384", 288, 384), ("pose256", 192, 256)] {
                if let u = Bundle.main.url(forResource: n, withExtension: "mlmodelc"),
                   let r = try? RedePose(url: u, largura: w, altura: h, nome: n) { redes.append(r) }
            }
            DispatchQueue.main.async { [self] in
                redes.isEmpty ? (frase = "O modelo não abriu. Reinstale o app") : liga()
            }
        }
    }

    func liga() {
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else { frase = "Este aparelho não tem LiDAR"; return }
        let c = ARWorldTrackingConfiguration()
        c.frameSemantics = .sceneDepth
        if let f = ARWorldTrackingConfiguration.supportedVideoFormats.first(where: { $0.framesPerSecond == 60 }) { c.videoFormat = f }
        sessao.delegate = self
        sessao.delegateQueue = filaAR
        filaPose.async { self.vez = (self.vez + 1) & 127; self.caixa = nil }
        sessao.run(c, options: [.resetTracking, .removeExistingAnchors])
        // menos borrao no chute: no maximo 1/120 s de exposicao, o resto no automatico
        if let d = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera, (try? d.lockForConfiguration()) != nil {
            d.activeMaxExposureDuration = CMTime(value: 1, timescale: 120); d.unlockForConfiguration()
        }
        frase = "Fique inteiro na imagem"
    }

    func desliga() { sessao.pause() }

    // sempre o quadro mais novo: se a rede esta ocupada, guarda so um e joga fora o anterior
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        trava.lock()
        if ocupado { pendente = frame; trava.unlock(); return }
        ocupado = true; trava.unlock()
        filaPose.async { self.trata(frame) }
    }

    private func trata(_ f: ARFrame) {
        autoreleasepool { quadro(f) }
        trava.lock(); let p = pendente; pendente = nil
        if p == nil { ocupado = false }
        trava.unlock()
        if let p = p { filaPose.async { self.trata(p) } }
    }

    private func quadro(_ f: ARFrame) {
        // quente demais mesmo no modelo menor: um quadro sim, outro nao
        if ProcessInfo.processInfo.thermalState == .critical { pula.toggle(); if pula { return } }
        seq &+= 1
        let s = seq, t = f.timestamp, pb = f.capturedImage
        let W = CGFloat(CVPixelBufferGetWidth(pb)), H = CGFloat(CVPixelBufferGetHeight(pb))   // deitado
        // o LiDAR ja esta pronto: sai em paralelo, chega antes da pose
        if let sd = f.sceneDepth, rede.ligado {
            // so a pessoa, em resolucao cheia; uma vez por segundo a cena toda (o PC acha o chao nela)
            let e = CGFloat(CVPixelBufferGetHeight(sd.depthMap)) / H, cx = caixa, toda = s % 60 == 1 || cx == nil
            filaProf.async { [self] in
                if let c = cx, let d = Rastreador.corta(sd, seq: s, t: t, x: Int((c.cx - c.w * 0.75) * e), y: Int((c.cy - c.h * 0.62) * e),
                                                        w: Int(c.w * 1.5 * e), h: Int(c.h * 1.24 * e), passo: 1) { rede.manda(d) }
                if toda, let d = Rastreador.corta(sd, seq: s, t: t, x: 0, y: 0, w: 9999, h: 9999, passo: 2) { rede.manda(d) }
            }
        }
        if caixa == nil { caixa = procura(pb, H, W) }
        guard let c = caixa else { publica(f, nil, H, W); return }
        let ini = CACurrentMediaTime()
        guard let p = try? redes[qual].roda(pb, c) else { return }
        let ms = (CACurrentMediaTime() - ini) * 1000
        caixa = p.proxima()
        semPes = min(max(p.conf(15), p.conf(24)), max(p.conf(16), p.conf(25))) < 0.35 ? semPes + 1 : 0
        if semPes >= 90 { semPes = 0; if let n = procura(pb, H, W) { caixa = n } }        // de tempo em tempo procura a pessoa do zero
        escolhe(ms)
        let K = f.camera.intrinsics, m = f.camera.transform
        let calor = UInt32(ProcessInfo.processInfo.thermalState.rawValue)
        var normal: UInt32 = 0
        if case .normal = f.camera.trackingState { normal = 1 }
        rede.manda([Empacota.pose(
            seq: s, t: t, agora: CACurrentMediaTime(),
            K: [K.columns.1.y, K.columns.0.x, Float(H) - K.columns.2.y, K.columns.2.x], tam: [Float(H), Float(W)],
            pose: [m.columns.0, m.columns.1, m.columns.2, m.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] },
            ms: Float(ms), estado: calor | normal << 8 | vez << 9 | UInt32(redes[qual].altura) << 16, p: p)])
        publica(f, p, H, W)
    }

    /// modelo grande enquanto couber no tempo de um quadro; esquentou ou atrasou, desce
    private func escolhe(_ ms: Double) {
        aquece += 1
        if aquece < 120 { return }                 // os primeiros quadros sao lentos em qualquer modelo
        tempos.append(ms)
        if tempos.count < 90 { return }
        let med = tempos.sorted()[tempos.count * 9 / 10]; tempos.removeAll()
        if (med > 13 || ProcessInfo.processInfo.thermalState.rawValue >= 2), qual + 1 < redes.count { qual += 1 }
    }

    /// acha a pessoa no comeco ou quando some
    private func procura(_ pb: CVPixelBuffer, _ larg: CGFloat, _ alt: CGFloat) -> Caixa? {
        let r = VNDetectHumanRectanglesRequest(); r.upperBodyOnly = false
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .right).perform([r])
        guard let b = r.results?.max(by: { $0.boundingBox.height < $1.boundingBox.height })?.boundingBox else { return nil }
        return Caixa(cx: b.midX * larg, cy: (1 - b.midY) * alt, w: b.width * larg, h: b.height * alt)
    }

    /// 256x192 deitado, metros -> pedaco em pe, milimetros (de 4 em 4), sem os pixels de baixa confianca
    static func corta(_ sd: ARDepthData, seq: UInt32, t: Double, x: Int, y: Int, w: Int, h: Int, passo n: Int) -> [Data]? {
        let pb = sd.depthMap, W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let b = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let linha = CVPixelBufferGetBytesPerRow(pb) / 4, z = b.assumingMemoryBound(to: Float32.self)
        var cb: UnsafePointer<UInt8>?, cl = 0
        if let c = sd.confidenceMap {
            CVPixelBufferLockBaseAddress(c, .readOnly); cl = CVPixelBufferGetBytesPerRow(c)
            cb = CVPixelBufferGetBaseAddress(c).map { UnsafePointer($0.assumingMemoryBound(to: UInt8.self)) }
        }
        defer { if let c = sd.confidenceMap { CVPixelBufferUnlockBaseAddress(c, .readOnly) } }
        let x0 = min(max(x, 0), H - 8), y0 = min(max(y, 0), W - 8)
        let lw = (min(x + w, H) - x0) / n, lh = (min(y + h, W) - y0) / n
        if lw < 4 || lh < 4 { return nil }
        var o = [UInt16](repeating: 0, count: lw * lh)
        for r in 0..<lh { for c in 0..<lw {
            let sx = y0 + n * r, sy = H - 1 - (x0 + n * c), v = z[sy * linha + sx]
            if v > 0, v < 6, cb.map({ $0[sy * cl + sx] > 0 }) ?? true { o[r * lw + c] = UInt16(v * 250 + 0.5) * 4 }
        } }
        let bruto = o.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let zip = try? (bruto as NSData).compressed(using: .zlib) as Data else { return nil }
        return Empacota.prof(seq: seq, t: t, x0: x0, y0: y0, passo: n, w: lw, h: lh, zip: zip)
    }

    private func publica(_ f: ARFrame, _ p: Pontos?, _ larg: CGFloat, _ alt: CGFloat) {
        contou += 1
        let agora = CACurrentMediaTime()
        if agora - desde > 1 { fps = Double(contou) / (agora - desde); contou = 0; desde = agora }
        if agora - ultimaPrevia < 0.1 { return }
        ultimaPrevia = agora
        var ui: UIImage?
        if !apagada {
            let e = 360 / larg
            let i = CIImage(cvPixelBuffer: f.capturedImage).oriented(.right).transformed(by: .init(scaleX: e, y: e))
            if let c = ctxPrevia.createCGImage(i, from: i.extent) { ui = UIImage(cgImage: c) }
        }
        let pes = p.map { min(max($0.conf(15), $0.conf(24)), max($0.conf(16), $0.conf(25))) } ?? 0
        let t = p == nil ? "Entre na frente da câmera" : pes < 0.4 ? "Não vejo seus pés. Afaste um pouco" : !rede.erro.isEmpty ? rede.erro : rede.ligado ? "Rastreando" : "Abra o FBT no PC"
        let d = String(format: "%.0f por segundo, %@, %.0f ms\n%@", fps, redes[qual].nome, tempos.last ?? 0,
                       rede.ligado ? "PC " + rede.pc : "Endereço deste iPhone: " + Rastreador.ip())
        DispatchQueue.main.async { [self] in
            if let ui = ui { previa = ui }
            if let p = p { pontos = p }
            tamanho = CGSize(width: larg, height: alt); frase = t; detalhe = d
        }
    }

    func fala(_ t: String) {
        let u = AVSpeechUtterance(string: t); u.voice = AVSpeechSynthesisVoice(language: "pt-BR"); u.rate = 0.52
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        voz.stopSpeaking(at: .immediate); voz.speak(u)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.frase = "A câmera parou: \(error.localizedDescription)" }
    }
    func sessionInterruptionEnded(_ session: ARSession) { DispatchQueue.main.async { self.liga() } }

    static func ip() -> String {
        var l: UnsafeMutablePointer<ifaddrs>?, r = "sem Wi-Fi"
        guard getifaddrs(&l) == 0, let p0 = l else { return r }
        defer { freeifaddrs(l) }
        for p in sequence(first: p0, next: { $0.pointee.ifa_next }) {
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET), String(cString: p.pointee.ifa_name) == "en0" else { continue }
            var h = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(a, socklen_t(a.pointee.sa_len), &h, socklen_t(h.count), nil, 0, NI_NUMERICHOST) == 0 { r = String(cString: h) }
        }
        return r
    }
}

struct TelaRastreio: View {
    @StateObject private var r = Rastreador()
    static let ossos = [(5, 6), (5, 11), (6, 12), (11, 12), (11, 13), (13, 15), (15, 24), (15, 20), (12, 14), (14, 16), (16, 25), (16, 21), (5, 7), (7, 9), (6, 8), (8, 10)]

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if r.apagada {
                Color.black.ignoresSafeArea().contentShape(Rectangle()).onTapGesture { r.apagada = false }
                Text("Rastreando. Toque para acender").font(.footnote).foregroundColor(.gray).padding(40)
            } else {
                GeometryReader { g in
                    ZStack {
                        if let i = r.previa { Image(uiImage: i).resizable().scaledToFit() }
                        Canvas { c, s in
                            let e = min(s.width / r.tamanho.width, s.height / r.tamanho.height)
                            let ox = (s.width - r.tamanho.width * e) / 2, oy = (s.height - r.tamanho.height * e) / 2
                            func q(_ j: Int) -> CGPoint { CGPoint(x: ox + CGFloat(r.pontos.xyc[3 * j]) * e, y: oy + CGFloat(r.pontos.xyc[3 * j + 1]) * e) }
                            for (a, b) in TelaRastreio.ossos where r.pontos.conf(a) > 0.3 && r.pontos.conf(b) > 0.3 {
                                var p = Path(); p.move(to: q(a)); p.addLine(to: q(b))
                                c.stroke(p, with: .color(.white), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                            }
                        }
                    }.frame(width: g.size.width, height: g.size.height)
                }
                VStack(spacing: 8) {
                    Text(r.frase).font(.title2.bold()).multilineTextAlignment(.center)
                    Text(r.detalhe).font(.footnote).monospacedDigit().foregroundColor(.secondary).multilineTextAlignment(.center)
                    Button("Apagar a tela") { r.apagada = true }.buttonStyle(.bordered).controlSize(.large)
                }
                .padding(20).frame(maxWidth: .infinity).background(.ultraThinMaterial)
            }
        }
        .statusBarHidden(r.apagada)
        .onAppear { r.inicia() }
    }
}
