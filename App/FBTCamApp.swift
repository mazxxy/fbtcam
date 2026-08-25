// FBTCam - captura RGB + LiDAR cru do iPhone pro rastreador FBT do PC.
//
// v2: cada recurso atras de um switch, e o protocolo ANUNCIA o que esta
// ligado ("caps" no header) - o PC se adapta sozinho, nada combinado por
// fora. O padrao (tudo desligado) e o v1 que ja se sabe minimo e correto;
// cada switch liga UMA incognita por vez, que e como se testa no escuro.
//
// Switches:
//   Corpo 2D    .bodyDetection do ARKit: 17 juntas 2D do Neural Engine,
//               de graca, junto com cada quadro (se o aparelho suportar a
//               combinacao com sceneDepth - o app mostra se nao der)
//   60 fps      formato de video de 60 fps se existir; o PC pega sempre o
//               quadro mais fresco, entao mais taxa = menos atraso efetivo
//   Suavizado   smoothedSceneDepth em vez de sceneDepth (mistura quadros:
//               menos ruido, mais atraso - existe pra MEDIR a troca)
//   RGB 720p    JPEG 720x960 em vez de 540x720
//   Motor AVF   troca ARKit por AVFoundation: depth 320x240 EDGE-AWARE
//               (a Apple refina a borda com o RGB no hardware - o vazamento
//               de borda no tornozelo morre na origem). Perde pose de
//               camera e corpo 2D; e um motor alternativo, nao um extra.

import SwiftUI
import ARKit

@main
struct FBTCamApp: App {
    var body: some Scene { WindowGroup { TelaPrincipal() } }
}

final class Ajustes: ObservableObject {
    @AppStorage("corpo2d") var corpo2d = false
    @AppStorage("fps60") var fps60 = false
    @AppStorage("suavizado") var suavizado = false
    @AppStorage("rgb720") var rgb720 = false
    @AppStorage("motorAVF") var motorAVF = false
}

struct TelaPrincipal: View {
    @StateObject var ajustes = Ajustes()
    @StateObject var captura = Captura()

    var body: some View {
        VStack(spacing: 10) {
            Text("FBTCam").font(.largeTitle).bold()
            Text(captura.status)
                .font(.system(.footnote, design: .monospaced))
                .multilineTextAlignment(.center)
                .frame(minHeight: 110)

            Form {
                Section("Recursos (o PC identifica sozinho)") {
                    Toggle("Corpo 2D (Neural Engine)", isOn: $ajustes.corpo2d)
                        .disabled(ajustes.motorAVF || !captura.suportaCorpo2d)
                    Toggle("60 fps", isOn: $ajustes.fps60)
                        .disabled(ajustes.motorAVF || !captura.suporta60)
                    Toggle("Profundidade suavizada", isOn: $ajustes.suavizado)
                        .disabled(ajustes.motorAVF)
                    Toggle("RGB 720x960", isOn: $ajustes.rgb720)
                    Toggle("Motor AVFoundation (borda refinada)", isOn: $ajustes.motorAVF)
                }
            }
        }
        .onAppear { captura.iniciar(ajustes) }
        .onChange(of: ajustes.corpo2d) { _ in captura.reconfigurar() }
        .onChange(of: ajustes.fps60) { _ in captura.reconfigurar() }
        .onChange(of: ajustes.suavizado) { _ in captura.reconfigurar() }
        .onChange(of: ajustes.rgb720) { _ in captura.reconfigurar() }
        .onChange(of: ajustes.motorAVF) { _ in captura.reconfigurar() }
    }
}

final class Captura: NSObject, ObservableObject, ARSessionDelegate {
    @Published var status = "iniciando..."
    @Published var suportaCorpo2d = false
    @Published var suporta60 = false

    let servidor = Servidor()
    private var sessao: ARSession?
    private var avf: CapturaAVF?
    private var ajustes: Ajustes!
    private var quadros = 0
    private var t0 = Date()

    func iniciar(_ a: Ajustes) {
        ajustes = a
        UIApplication.shared.isIdleTimerDisabled = true
        servidor.iniciar()
        suportaCorpo2d = ARWorldTrackingConfiguration
            .supportsFrameSemantics([.sceneDepth, .bodyDetection])
        suporta60 = ARWorldTrackingConfiguration.supportedVideoFormats
            .contains { $0.framesPerSecond == 60 }
        reconfigurar()
    }

    func reconfigurar() {
        quadros = 0
        t0 = Date()
        sessao?.pause()
        sessao = nil
        avf?.parar()
        avf = nil

        servidor.escalaRGB = ajustes.rgb720 ? (720.0 / 1440.0) : (540.0 / 1440.0)
        servidor.caps = [
            "motor": ajustes.motorAVF ? "avf" : "arkit",
            "body2d": ajustes.corpo2d && !ajustes.motorAVF && suportaCorpo2d,
            "fps60": ajustes.fps60 && !ajustes.motorAVF && suporta60,
            "smoothed": ajustes.suavizado && !ajustes.motorAVF,
            "rgb720": ajustes.rgb720,
        ]

        if ajustes.motorAVF {
            let a = CapturaAVF(servidor: servidor)
            avf = a
            a.iniciar { [weak self] erro in
                DispatchQueue.main.async { self?.status = erro }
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
            ajustes.suavizado ? .smoothedSceneDepth : .sceneDepth
        if ajustes.corpo2d && suportaCorpo2d { sem.insert(.bodyDetection) }
        cfg.frameSemantics = sem
        if ajustes.fps60, let f = ARWorldTrackingConfiguration.supportedVideoFormats
            .first(where: { $0.framesPerSecond == 60 }) {
            cfg.videoFormat = f
        }
        let s = ARSession()
        s.delegate = self
        s.run(cfg, options: [.resetTracking])
        sessao = s
        status = "camera ligada\n" + servidor.enderecos()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        servidor.enviar(frame: frame, suavizado: ajustes.suavizado)
        quadros += 1
        if quadros % 30 == 0 {
            let fps = Double(quadros) / max(Date().timeIntervalSince(t0), 0.001)
            let s = String(format: "%@\n%@\n%.0f fps capturados | %d enviados",
                           servidor.estadoConexao, servidor.enderecos(),
                           fps, servidor.enviados)
            DispatchQueue.main.async { self.status = s }
        }
    }
}
