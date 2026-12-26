// Camera do LiDAR direto do AVFoundation -> rede de pose no Neural Engine -> UDP. A imagem so sai se o app do Mac pedir (Previa.swift).
// O ARKit entregava cada imagem 61 ms depois de vista; assim chega em 23 ms (medido neste aparelho, 1920x1440 a 60).
// Em troca nao ha posicao da camera: o telefone fica parado, e a inclinacao vem da gravidade.
import AVFoundation
import CoreMotion
import ImageIO
import SwiftUI
import Vision

/// inclinacao do telefone. so muda quando ele e mexido
final class Prumo {
    private let mm = CMMotionManager(), trava = NSLock()
    private var cima = SIMD3<Double>(0, 1, 0), giro = 0.0, calmo = 0, ref: Double?, mexendo = false, comecou = false, cimaRef = SIMD3<Double>(0, 1, 0)
    var aoMudar: (() -> Void)?          // foi tirado do lugar
    func liga() {
        mm.deviceMotionUpdateInterval = 0.01
        let f = OperationQueue(); f.maxConcurrentOperationCount = 1
        mm.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: f) { [weak self] m, _ in if let m = m { self?.passo(m) } }
    }
    private func passo(_ m: CMDeviceMotion) {
        let w = m.rotationRate, r = sqrt(w.x * w.x + w.y * w.y + w.z * w.z), c = simd_normalize(SIMD3(-m.gravity.x, -m.gravity.y, -m.gravity.z))
        trava.lock(); defer { trava.unlock() }
        if !comecou { cima = c; cimaRef = c; comecou = true }
        if r > 0.15 { mexendo = true; calmo = 0 } else { calmo += 1 }
        if mexendo, calmo > 60 {                                 // parou: quanto girou em volta da vertical desde a ultima calma
            mexendo = false
            if let ref = ref {
                let y = Prumo.rumo(m) - ref; giro += atan2(sin(y), cos(y))
                if acos(min(1, simd_dot(c, cimaRef))) > 0.14 || abs(atan2(sin(y), cos(y))) > 0.14 { DispatchQueue.main.async { self.aoMudar?() } }
            }
            cima = c; cimaRef = c
        }
        if !mexendo, calmo > 20 { cima = simd_normalize(cima + 0.004 * (c - cima)); if calmo % 100 == 0 { ref = Prumo.rumo(m) } }
    }
    /// para onde o lado direito do telefone aponta, visto de cima (o yaw do iOS nao serve com ele em pe)
    static func rumo(_ m: CMDeviceMotion) -> Double { let r = m.attitude.rotationMatrix; return atan2(r.m12, r.m11) }
    /// matriz 4x4 por colunas, no mesmo formato do ARKit: eixos da camera (sensor deitado) no mundo de Y para cima
    func pose() -> ([Float], Bool) {
        trava.lock(); let u = cima, g = giro, firme = comecou && !mexendo; trava.unlock()
        var x = SIMD3<Double>(1, 0, 0) - u * u.x; x = simd_normalize(x); let z = simd_cross(x, u)      // eixos do mundo vistos do telefone
        func m(_ v: SIMD3<Double>) -> [Float] {                  // telefone -> mundo, com o giro acumulado
            let a = simd_dot(x, v), b = simd_dot(u, v), c = simd_dot(z, v); return [Float(cos(g) * a + sin(g) * c), Float(b), Float(-sin(g) * a + cos(g) * c), 0]
        }
        return (m(SIMD3(0, -1, 0)) + m(SIMD3(1, 0, 0)) + m(SIMD3(0, 0, 1)) + [0, 0, 0, 1], firme)
    }
}

struct Foto { let pb: CVPixelBuffer; let t: Double; let K: matrix_float3x3; let seq: UInt32 }

final class Rastreador: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureDepthDataOutputDelegate {
    @Published var frase = "Abrindo a câmera"
    @Published var detalhe = ""
    @Published var previa: UIImage?
    @Published var pontos = Pontos()
    @Published var tamanho = CGSize(width: 1440, height: 1920)
    @Published var apagada = false

    let rede = Rede()
    private let sessao = AVCaptureSession()
    private let prumo = Prumo()
    private let filaCam = DispatchQueue(label: "fbt.cam", qos: .userInteractive)
    private var numeros: [(Double, UInt32)] = []           // quando cada quadro foi visto: o LiDAR chega depois e procura o seu
    private var comProf: Set<UInt32> = []
    private var ultimaCena = -9.0
    private let filaPose = DispatchQueue(label: "fbt.pose", qos: .userInteractive)
    private let filaProf = DispatchQueue(label: "fbt.prof", qos: .userInitiated)
    private let voz = AVSpeechSynthesizer()
    private var redes: [RedePose] = []          // da maior para a menor
    private var qual = 0
    private let trava = NSLock()
    private var ocupado = false
    private var pendente: Foto?
    private var caixa: Caixa? { didSet { if let c = caixa { ultimaCaixa = c; vistaEm = CACurrentMediaTime() } } }
    private var ultimaCaixa: Caixa?, vistaEm = 0.0
    private var seq: UInt32 = 0
    private var tempos: [Double] = []
    private var aquece = 0, desceuEm = 0.0, castigo = 30.0       // desceu de modelo: tenta voltar, cada vez esperando mais
    private var vez = UInt32.random(in: 0..<128)                 // muda quando a camera recomeca: o PC zera o que sabia
    private var semPes = 0
    private var ultimaProf: UInt32 = 0
    private var contou = 0, desde = CACurrentMediaTime(), fps = 0.0
    private let ctxPrevia = CIContext(options: [.cacheIntermediates: false])
    private var ultimaPrevia = 0.0
    private let filaMostra = DispatchQueue(label: "fbt.mostra", qos: .utility)   // imagem para o Mac: nunca atrasa o rastreio
    private var mostrando = false, ultimaMostra = 0.0, seqMostra: UInt32 = 0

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
        AVCaptureDevice.requestAccess(for: .video) { ok in self.filaCam.async { ok ? self.abre() : self.diz("Libere a câmera em Ajustes, FBTCam") } }
    }
    private func diz(_ t: String) { DispatchQueue.main.async { self.frase = t } }

    private func abre() {
        guard let d = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else { return diz("Este aparelho não tem LiDAR") }
        func tam(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        // 4:3 a 60 por segundo com LiDAR; juntando pixels (binado) entra mais luz, e a rede nao usa mais que isso
        let bons = d.formats.filter { f in let t = tam(f)
            return t.width * 3 == t.height * 4 && t.width <= 1920 && !f.supportedDepthDataFormats.isEmpty && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 60 }
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
        guard let f = bons.max(by: { (tam($0).width, $0.isVideoBinned ? 1 : 0) < (tam($1).width, $1.isVideoBinned ? 1 : 0) }), let e = try? AVCaptureDeviceInput(device: d) else { return diz("A câmera não abriu") }
        sessao.beginConfiguration(); sessao.sessionPreset = .inputPriority
        sessao.addInput(e)
        let v = AVCaptureVideoDataOutput(), p = AVCaptureDepthDataOutput()
        v.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        v.alwaysDiscardsLateVideoFrames = true; v.setSampleBufferDelegate(self, queue: filaCam); sessao.addOutput(v)
        p.isFilteringEnabled = false                             // com filtro ele inventa profundidade nos buracos
        p.alwaysDiscardsLateDepthData = true; p.setDelegate(self, callbackQueue: filaProf); sessao.addOutput(p)
        if let c = v.connection(with: .video) {
            if c.isCameraIntrinsicMatrixDeliverySupported { c.isCameraIntrinsicMatrixDeliveryEnabled = true }
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = .off }
        }
        sessao.commitConfiguration()
        if (try? d.lockForConfiguration()) != nil {
            d.activeFormat = f
            let u = CMTime(value: 1, timescale: 60); d.activeVideoMinFrameDuration = u; d.activeVideoMaxFrameDuration = u
            if let q = f.supportedDepthDataFormats.max(by: { CMVideoFormatDescriptionGetDimensions($0.formatDescription).width < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width }) { d.activeDepthDataFormat = q }
            d.activeMaxExposureDuration = CMTime(value: 1, timescale: 120)      // menos borrao no chute
            if d.isAutoFocusRangeRestrictionSupported { d.autoFocusRangeRestriction = .far }
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
            d.unlockForConfiguration()
        }
        prumo.aoMudar = { [weak self] in self?.filaPose.async { self?.recomeca() } }
        prumo.liga(); filaPose.async { self.recomeca() }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionRuntimeError, object: sessao, queue: nil) { [weak self] _ in self?.filaCam.asyncAfter(deadline: .now() + 1) { self?.sessao.startRunning() } }
        sessao.startRunning(); diz("Fique inteiro na imagem")
    }
    private func recomeca() { vez = (vez + 1) & 127; caixa = nil }

    // sempre o quadro mais novo: se a rede esta ocupada, guarda so um e joga fora o anterior
    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        var K = matrix_float3x3(0)
        if let d = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data, d.count >= 48 { K = d.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) } }
        else { let W = Float(CVPixelBufferGetWidth(pb)), f = W / 2 / tanf(67.8 * .pi / 360); K = matrix_float3x3(columns: (SIMD3(f, 0, 0), SIMD3(0, f, 0), SIMD3(W / 2, Float(CVPixelBufferGetHeight(pb)) / 2, 1))) }
        let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
        trava.lock(); seq &+= 1; let f = Foto(pb: pb, t: t, K: K, seq: seq)
        numeros.append((t, seq)); if numeros.count > 12 { numeros.removeFirst() }
        if ocupado { pendente = f; trava.unlock(); return }
        ocupado = true; trava.unlock()
        filaPose.async { self.trata(f) }
    }

    // o LiDAR chega uns 8 ms depois da imagem e bem antes de a rede terminar: sai na frente da pose
    func depthDataOutput(_ o: AVCaptureDepthDataOutput, didOutput x: AVDepthData, timestamp ts: CMTime, connection: AVCaptureConnection) {
        let t = ts.seconds
        trava.lock(); let n = numeros.min { abs($0.0 - t) < abs($1.0 - t) }, cx = caixaVista; trava.unlock()
        guard rede.ligado, let n = n, abs(n.0 - t) < 0.004 else { return }
        trava.lock(); ultimaProf = n.1; trava.unlock()
        let m = x.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32).depthDataMap, toda = t - ultimaCena > 1 || cx == nil
        let e = CGFloat(CVPixelBufferGetHeight(m)) / 1440 * escalaSensor
        if let c = cx, let d = Rastreador.corta(m, seq: n.1, t: n.0, x: Int((c.cx - c.w * 0.75) * e), y: Int((c.cy - c.h * 0.62) * e), w: Int(c.w * 1.5 * e), h: Int(c.h * 1.24 * e), passo: 1) {
            trava.lock(); comProf.insert(n.1); if comProf.count > 24 { comProf = [n.1] }; trava.unlock(); rede.manda(d)
        }
        if toda, let d = Rastreador.corta(m, seq: n.1, t: n.0, x: 0, y: 0, w: 9999, h: 9999, passo: 2) { ultimaCena = t; rede.manda(d) }
    }
    private var caixaVista: Caixa?                               // copia da caixa para a fila do LiDAR
    private var escalaSensor: CGFloat = 1                         // 1440 / altura do sensor

    private func trata(_ f: Foto) {
        autoreleasepool { quadro(f) }
        trava.lock(); let p = pendente; pendente = nil
        if p == nil { ocupado = false }
        trava.unlock()
        if let p = p { filaPose.async { self.trata(p) } }
    }

    private func quadro(_ f: Foto) {
        // quente demais mesmo no modelo menor: um quadro sim, outro nao (ficam os que tem LiDAR)
        if ProcessInfo.processInfo.thermalState == .critical { trava.lock(); let u = ultimaProf; trava.unlock(); if (f.seq &- u) % 2 == 1 { return } }
        let s = f.seq, t = f.t, pb = f.pb
        let W = CGFloat(CVPixelBufferGetWidth(pb)), H = CGFloat(CVPixelBufferGetHeight(pb))   // deitado
        if caixa == nil { caixa = procura(pb, H, W) }
        trava.lock(); caixaVista = caixa; escalaSensor = 1440 / H; trava.unlock()
        guard let c = caixa else { publica(f, nil, H, W); return }
        let ini = CACurrentMediaTime()
        guard let p = try? redes[qual].roda(pb, c) else { return }
        let ms = (CACurrentMediaTime() - ini) * 1000
        caixa = p.proxima()
        semPes = min(max(p.conf(15), p.conf(24)), max(p.conf(16), p.conf(25))) < 0.35 ? semPes + 1 : 0
        if semPes >= 90 { semPes = 0; if let n = procura(pb, H, W) { caixa = n } }        // de tempo em tempo procura a pessoa do zero
        escolhe(ms)
        let K = f.K, (m, normal) = prumo.pose()
        // com gente na imagem os pontos ficam prontos antes de o mapa sair: o LiDAR ve um quadro sim, outro nao, entao da para avisar antes
        trava.lock(); let mapa = comProf.contains(s) || (s &- ultimaProf) % 2 == 0 && s &- ultimaProf <= 6; trava.unlock()
        let calor = UInt32(ProcessInfo.processInfo.thermalState.rawValue) | (mapa ? 0 : 16)       // 16: este quadro vai sem LiDAR, nao espere
        rede.manda([Empacota.pose(
            seq: s, t: t, agora: CACurrentMediaTime(),
            K: [K.columns.1.y, K.columns.0.x, Float(H) - K.columns.2.y, K.columns.2.x], tam: [Float(H), Float(W)], pose: m,
            ms: Float(ms), estado: calor | (normal ? 1 : 0) << 8 | vez << 9 | UInt32(redes[qual].altura) << 16, p: p)])
        publica(f, p, H, W)
    }

    /// modelo grande enquanto couber no tempo de um quadro; esquentou ou atrasou, desce. esfriou, tenta de novo
    private func escolhe(_ ms: Double) {
        aquece += 1
        if aquece < 120 { return }                 // os primeiros quadros sao lentos em qualquer modelo
        tempos.append(ms)
        if tempos.count < 90 { return }
        let v = tempos.sorted(), med = v[45], alto = v[80]; tempos.removeAll()
        let quente = ProcessInfo.processInfo.thermalState.rawValue >= 2, agora = CACurrentMediaTime()
        if qual + 1 < redes.count, quente || med > 15.5 || alto > 20 {
            castigo = agora - desceuEm < 2 * castigo ? min(castigo * 2, 600) : 30
            qual += 1; desceuEm = agora; aquece = 100
        } else if qual > 0, !quente, agora - desceuEm > castigo { qual -= 1; desceuEm = agora; aquece = 60 }
    }

    /// acha a pessoa no comeco ou quando some
    private func procura(_ pb: CVPixelBuffer, _ larg: CGFloat, _ alt: CGFloat) -> Caixa? {
        let r = VNDetectHumanRectanglesRequest(); r.upperBodyOnly = false
        try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .right).perform([r])
        // com mais gente na sala, segue quem estava sendo seguido: por 6 s so aceita alguem do mesmo tamanho e perto de onde
        // ele sumiu (quanto mais tempo, mais longe pode ter andado). depois disso escolhe a maior pessoa
        let dt = CACurrentMediaTime() - vistaEm
        func nota(_ b: CGRect) -> CGFloat? {
            guard let u = ultimaCaixa, dt < 6 else { return b.height }
            let d = hypot(b.midX * larg - u.cx, (1 - b.midY) * alt - u.cy) / u.h, e = b.height * alt / u.h
            return d < 0.4 + 0.35 * CGFloat(dt) && e > 0.45 && e < 2.2 ? -d : nil
        }
        guard let b = (r.results ?? []).compactMap({ x in nota(x.boundingBox).map { (x.boundingBox, $0) } }).max(by: { $0.1 < $1.1 })?.0 else { return nil }
        return Caixa(cx: b.midX * larg, cy: (1 - b.midY) * alt, w: b.width * larg, h: b.height * alt)
    }

    /// mapa deitado, metros -> pedaco em pe, milimetros (de 4 em 4). sem dado = 0
    static func corta(_ pb: CVPixelBuffer, seq: UInt32, t: Double, x: Int, y: Int, w: Int, h: Int, passo n: Int) -> [Data]? {
        let W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let b = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let linha = CVPixelBufferGetBytesPerRow(pb) / 4, z = b.assumingMemoryBound(to: Float32.self)
        let x0 = min(max(x, 0), H - 8), y0 = min(max(y, 0), W - 8)
        let lw = (min(x + w, H) - x0) / n, lh = (min(y + h, W) - y0) / n
        if lw < 4 || lh < 4 { return nil }
        var o = [UInt16](repeating: 0, count: lw * lh)
        for r in 0..<lh { for c in 0..<lw {
            let sx = y0 + n * r, sy = H - 1 - (x0 + n * c), v = z[sy * linha + sx]
            if v > 0.2, v < 6 { o[r * lw + c] = UInt16(v * 250 + 0.5) * 4 }
        } }
        let bruto = o.withUnsafeBufferPointer { Data(buffer: $0) }
        guard let zip = try? (bruto as NSData).compressed(using: .zlib) as Data else { return nil }
        return Empacota.prof(seq: seq, t: t, x0: x0, y0: y0, passo: n, w: lw, h: lh, total: H, zip: zip)
    }

    private func publica(_ f: Foto, _ p: Pontos?, _ larg: CGFloat, _ alt: CGFloat) {
        contou += 1
        let agora = CACurrentMediaTime()
        if agora - desde > 1 { fps = Double(contou) / (agora - desde); contou = 0; desde = agora }
        if agora - ultimaPrevia < 0.1 { return }
        ultimaPrevia = agora
        var ui: UIImage?
        if !apagada {
            let e = 360 / larg
            let i = CIImage(cvPixelBuffer: f.pb).oriented(.right).transformed(by: .init(scaleX: e, y: e))
            if let c = ctxPrevia.createCGImage(i, from: i.extent) { ui = UIImage(cgImage: c) }
        }
        let pes = p.map { min(max($0.conf(15), $0.conf(24)), max($0.conf(16), $0.conf(25))) } ?? 0
        let t = p == nil ? "Entre na frente da câmera" : pes < 0.4 ? "Não vejo seus pés. Afaste um pouco" : !rede.erro.isEmpty ? rede.erro : rede.ligado ? "Rastreando" : "Abra o FBT no PC"
        let d = String(format: "%.0f por segundo, %@, %.0f ms\n%@", fps, redes[qual].nome, tempos.last ?? 0,
                       (rede.ligado ? "PC " + rede.pc : "Endereço deste iPhone: " + Rastreador.ip()) + (rede.olhando ? ", imagem no Mac" : ""))
        if agora - ultimaMostra > (ProcessInfo.processInfo.thermalState.rawValue >= 2 ? 0.5 : 0.15), rede.olhando {
            trava.lock(); let livre = !mostrando; if livre { mostrando = true }; trava.unlock()
            if livre { ultimaMostra = agora; let pb = f.pb; filaMostra.async { self.mostra(pb, p, larg, alt, t) } }
        }
        DispatchQueue.main.async { [self] in
            if let ui = ui { previa = ui }
            if let p = p { pontos = p }
            tamanho = CGSize(width: larg, height: alt); frase = t; detalhe = d
        }
    }

    private func mostra(_ pb: CVPixelBuffer, _ p: Pontos?, _ larg: CGFloat, _ alt: CGFloat, _ t: String) {
        autoreleasepool {
            let e = 330 / larg, i = CIImage(cvPixelBuffer: pb).oriented(.right).transformed(by: .init(scaleX: e, y: e))
            if let j = ctxPrevia.jpegRepresentation(of: i, colorSpace: CGColorSpaceCreateDeviceRGB(), options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.4]) {
                seqMostra &+= 1
                rede.mostra(Previa.fecha(.init(larg: Float(larg), alt: Float(alt), tem: p != nil, pontos: p?.xyc ?? Pontos().xyc, frase: t, jpeg: j), seq: seqMostra))
            }
        }
        trava.lock(); mostrando = false; trava.unlock()
    }

    func fala(_ t: String) {
        let u = AVSpeechUtterance(string: t); u.voice = AVSpeechSynthesisVoice(language: "pt-BR"); u.rate = 0.52
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        voz.stopSpeaking(at: .immediate); voz.speak(u)
    }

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
