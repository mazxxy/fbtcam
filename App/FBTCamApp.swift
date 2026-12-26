// FBTCam - captura RGB + LiDAR cru do iPhone pro rastreador FBT do PC.
//
// v3 (revisao antes do primeiro teste real): cada recurso atras de um
// switch, e o protocolo ANUNCIA o que esta ligado ("caps" no header) - o PC
// se adapta sozinho. O padrao (tudo desligado) e o v1 minimo; cada switch
// liga UMA incognita por vez, que e como se testa no escuro.
//
// Switches:
//   Corpo 2D    .bodyDetection do ARKit: 17 juntas 2D do Neural Engine
//   60 fps      formato de video de 60 fps se existir
//   Suavizado   smoothedSceneDepth (menos ruido, mais atraso - pra MEDIR)
//   RGB 720p    JPEG 720x960 em vez de 540x720
//   Motor AVF   AVFoundation: depth 320x240 edge-aware da Apple; sem pose
//               de camera, sem corpo 2D, sem confianca
//
// Correcoes da revisao v3 (nenhuma testada em aparelho ainda):
//   - @AppStorage morava num ObservableObject, onde NAO notifica a view:
//     toggle podia nao refletir nem disparar onChange. Agora vive na View.
//   - o delegate do ARSession rodava na main queue: JPEG + rotacao +
//     deflate de cada quadro travariam a UI e derrubariam o fps. Fila propria.
//   - dimensoes do sensor eram fixas (1920x1440); com 60 fps o formato pode
//     ser outro e as intrinsics/JPEG sairiam errados. Agora vem do buffer.

import SwiftUI
import ARKit

@main
struct FBTCamApp: App {
    @AppStorage("modoAntigo") private var antigo = false     // Ajustes > FBTCam: volta ao envio de imagem
    var body: some Scene { WindowGroup { if antigo { TelaPrincipal() } else { TelaRastreio() } } }
}

struct Config: Equatable {
    var corpo2d = false
    var fps60 = false
    var suavizado = false
    var rgb720 = false
    var motorAVF = false
}

struct TelaPrincipal: View {
    @AppStorage("corpo2d") private var corpo2d = false
    @AppStorage("fps60") private var fps60 = false
    @AppStorage("suavizado") private var suavizado = false
    @AppStorage("rgb720") private var rgb720 = false
    @AppStorage("motorAVF") private var motorAVF = false
    @StateObject private var captura = Captura()

    private var config: Config {
        Config(corpo2d: corpo2d, fps60: fps60, suavizado: suavizado,
               rgb720: rgb720, motorAVF: motorAVF)
    }

    var body: some View {
        VStack(spacing: 10) {
            Text("FBTCam").font(.largeTitle).bold()
            Text(captura.status)
                .font(.system(.footnote, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(minHeight: 110)

            Form {
                Section("Recursos (o PC identifica sozinho)") {
                    Toggle("Corpo 2D (Neural Engine)", isOn: $corpo2d)
                        .disabled(motorAVF || !captura.suportaCorpo2d)
                    Toggle("60 fps", isOn: $fps60)
                        .disabled(motorAVF || !captura.suporta60)
                    Toggle("Profundidade suavizada", isOn: $suavizado)
                        .disabled(motorAVF)
                    Toggle("RGB 720x960", isOn: $rgb720)
                    Toggle("Motor AVFoundation (borda refinada)", isOn: $motorAVF)
                }
            }
        }
        .onAppear { captura.iniciar(config) }
        .onChange(of: config) { nova in captura.aplicar(nova) }
    }
}

final class Captura: NSObject, ObservableObject, ARSessionDelegate {
    @Published var status = "iniciando..."
    @Published var suportaCorpo2d = false
    @Published var suporta60 = false

    let servidor = Servidor()
    private var sessao: ARSession?
    private var avf: CapturaAVF?
    private var config = Config()
    private var quadros = 0
    private var t0 = Date()
    // fila propria: serializar quadro (JPEG, rotacao, deflate) na main
    // queue travaria a UI e derrubaria o fps de captura
    private let filaCaptura = DispatchQueue(label: "fbtcam.captura", qos: .userInteractive)

    func iniciar(_ c: Config) {
        UIApplication.shared.isIdleTimerDisabled = true
        servidor.iniciar()
        suportaCorpo2d = ARWorldTrackingConfiguration
            .supportsFrameSemantics([.sceneDepth, .bodyDetection])
        suporta60 = ARWorldTrackingConfiguration.supportedVideoFormats
            .contains { $0.framesPerSecond == 60 }
        aplicar(c)
    }

    func aplicar(_ c: Config) {
        config = c
        quadros = 0
        t0 = Date()
        sessao?.pause()
        sessao = nil
        avf?.parar()
        avf = nil

        servidor.larguraAlvo = c.rgb720 ? 720 : 540
        servidor.caps = [
            "motor": c.motorAVF ? "avf" : "arkit",
            "body2d": c.corpo2d && !c.motorAVF && suportaCorpo2d,
            "fps60": c.fps60 && !c.motorAVF && suporta60,
            "smoothed": c.suavizado && !c.motorAVF,
            "rgb720": c.rgb720,
        ]

        if c.motorAVF {
            let a = CapturaAVF(servidor: servidor)
            avf = a
            a.iniciar { [weak self] msg in
                DispatchQueue.main.async { self?.status = msg }
            }
            status = "motor AVFoundation\n" + servidor.enderecos()
            return
        }

        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "este aparelho nao tem LiDAR"
            return
        }
        let cfg = ARWorldTrackingConfiguration()
        var sem: ARConfiguration.FrameSemantics =
            c.suavizado ? .smoothedSceneDepth : .sceneDepth
        if c.corpo2d && suportaCorpo2d { sem.insert(.bodyDetection) }
        cfg.frameSemantics = sem
        if c.fps60, let f = ARWorldTrackingConfiguration.supportedVideoFormats
            .first(where: { $0.framesPerSecond == 60 }) {
            cfg.videoFormat = f
        }
        let s = ARSession()
        s.delegate = self
        s.delegateQueue = filaCaptura
        s.run(cfg, options: [.resetTracking])
        sessao = s
        status = "camera ligada\n" + servidor.enderecos()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        servidor.enviar(frame: frame, suavizado: config.suavizado)
        quadros += 1
        if quadros % 30 == 0 {
            let fps = Double(quadros) / max(Date().timeIntervalSince(t0), 0.001)
            let s = String(format: "%@\n%@\n%.0f fps capturados | %d enviados",
                           servidor.estadoConexao, servidor.enderecos(),
                           fps, servidor.enviados)
            DispatchQueue.main.async { self.status = s }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.status = "ARKit falhou: \(error.localizedDescription)" }
    }
}
