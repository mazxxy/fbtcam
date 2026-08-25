// FBTCam - captura RGB + LiDAR cru do iPhone pro rastreador FBT do PC.
//
// Por que existe: o app que usavamos manda a profundidade como COR (matiz de
// 8 bits, degrau de 2,78 cm) por WiFi. Aqui a profundidade sai CRUA
// (float32 em metros, 192x256 nativo do LiDAR) com o mapa de confianca do
// proprio ARKit e o timestamp de captura real, por TCP - que atravessa o
// cabo USB quando o Acesso Pessoal esta ligado.
//
// O app e um SERVIDOR na porta 8123; o PC conecta (ponte_fbtcam.py).
// Protocolo por quadro:
//   "FBT1" | u32 LE tamanho do JSON | JSON | jpeg | depth zlib | conf zlib
//   JSON: {t, fx, fy, cx, cy, w, h, dw, dh, njpeg, ndepth, nconf}
//   - t: timestamp ARKit (segundos, monotonico) da CAPTURA - nao da rede
//   - depth: float32 LE, retrato dw x dh, comprimido em deflate CRU
//     (Compression/COMPRESSION_ZLIB nao poe header: no python,
//      zlib.decompress(dados, -15))
//   - conf: uint8 0..2 do ARKit (2 = alta), mesmo formato
//   - intrinsics ja no espaco do JPEG retrato enviado

import SwiftUI
import ARKit

@main
struct FBTCamApp: App {
    var body: some Scene { WindowGroup { TelaPrincipal() } }
}

struct TelaPrincipal: View {
    @StateObject var captura = Captura()
    var body: some View {
        VStack(spacing: 16) {
            Text("FBTCam").font(.largeTitle).bold()
            Text(captura.status)
                .font(.system(.body, design: .monospaced))
                .multilineTextAlignment(.center)
                .padding()
            Text("deixe o app aberto e a tela ligada;\no PC conecta sozinho")
                .font(.footnote).foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .onAppear { captura.iniciar() }
    }
}

final class Captura: NSObject, ObservableObject, ARSessionDelegate {
    @Published var status = "iniciando..."
    let sessao = ARSession()
    var servidor: Servidor!
    var quadros = 0
    var t0 = Date()

    func iniciar() {
        UIApplication.shared.isIdleTimerDisabled = true
        servidor = Servidor()
        servidor.iniciar()

        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "este aparelho nao tem LiDAR"
            return
        }
        // sceneDepth CRU de proposito: o smoothedSceneDepth mistura quadros
        // no tempo, e atraso e a ultima coisa que este projeto quer
        let cfg = ARWorldTrackingConfiguration()
        cfg.frameSemantics = .sceneDepth
        sessao.delegate = self
        sessao.run(cfg)
        status = "camera ligada\n" + servidor.enderecos()
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        servidor.enviar(frame: frame)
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
