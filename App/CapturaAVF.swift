// Motor AVFoundation: profundidade 320x240 EDGE-AWARE da propria Apple.
//
// O LiDAR nativo e ~192x256 esparso; via AVFoundation a Apple entrega um
// mapa MAIOR e refinado pelas bordas do RGB, no hardware (isFilteringEnabled)
// - exatamente o que o candidato de guided filter do PC tentou fazer e
// perdeu no A/B: aqui quem faz tem acesso ao sensor cru.
//
// Trocas em relacao ao motor ARKit, todas anunciadas em "caps":
//   - sem pose de camera (nao ha VIO)
//   - sem corpo 2D (o .bodyDetection e do ARKit)
//   - sem mapa de confianca (nconf = 0)
//   - timestamp = clock de midia do sampleBuffer
//
// Correcao da revisao v3: o sessionPreset .vga640x480 nao garante um
// formato COM depth - podia ligar a camera e nunca entregar profundidade.
// Agora o formato e escolhido entre os que suportam depth (menor 4:3 com
// pelo menos 480 de altura), e o depth format e o maior Float16 dele.

import AVFoundation
import CoreImage
import Foundation

final class CapturaAVF: NSObject, AVCaptureDataOutputSynchronizerDelegate {
    private let servidor: Servidor
    private let sessao = AVCaptureSession()
    private let fila = DispatchQueue(label: "fbtcam.avf", qos: .userInteractive)
    private var sincro: AVCaptureDataOutputSynchronizer?
    private var videoOut = AVCaptureVideoDataOutput()
    private var depthOut = AVCaptureDepthDataOutput()

    init(servidor: Servidor) {
        self.servidor = servidor
    }

    func iniciar(erro: @escaping (String) -> Void) {
        guard let dev = AVCaptureDevice.default(.builtInLiDARDepthCamera,
                                                for: .video, position: .back) else {
            erro("sem camera LiDAR pro AVFoundation")
            return
        }
        do {
            // formato de video que TEM depth: 4:3, o menor com >= 480 de
            // altura (menos pixel = menos JPEG = menos atraso)
            let candidatos = dev.formats.filter { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let quatroTres = abs(Double(d.width) / Double(d.height) - 4.0 / 3.0) < 0.02
                return quatroTres && d.height >= 480 && !f.supportedDepthDataFormats.isEmpty
            }
            guard let formato = candidatos.min(by: { a, b in
                CMVideoFormatDescriptionGetDimensions(a.formatDescription).height
                < CMVideoFormatDescriptionGetDimensions(b.formatDescription).height })
            else { throw ErroAVF.semFormato }

            try dev.lockForConfiguration()
            dev.activeFormat = formato
            if let df = formato.supportedDepthDataFormats
                .filter({ CMFormatDescriptionGetMediaSubType($0.formatDescription)
                          == kCVPixelFormatType_DepthFloat16 })
                .max(by: { a, b in
                    CMVideoFormatDescriptionGetDimensions(a.formatDescription).width
                    < CMVideoFormatDescriptionGetDimensions(b.formatDescription).width }) {
                dev.activeDepthDataFormat = df
            }
            dev.unlockForConfiguration()

            sessao.beginConfiguration()
            sessao.sessionPreset = .inputPriority    // respeita o activeFormat
            let entrada = try AVCaptureDeviceInput(device: dev)
            guard sessao.canAddInput(entrada) else { throw ErroAVF.entrada }
            sessao.addInput(entrada)

            videoOut.videoSettings =
                [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOut.alwaysDiscardsLateVideoFrames = true
            guard sessao.canAddOutput(videoOut) else { throw ErroAVF.saida }
            sessao.addOutput(videoOut)

            guard sessao.canAddOutput(depthOut) else { throw ErroAVF.saida }
            sessao.addOutput(depthOut)
            depthOut.isFilteringEnabled = true      // o edge-aware da Apple
            depthOut.alwaysDiscardsLateDepthData = true
            sessao.commitConfiguration()

            let s = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOut, depthOut])
            s.setDelegate(self, queue: fila)
            sincro = s
            // startRunning bloqueia; fora da main pra nao travar a UI
            fila.async { self.sessao.startRunning() }
        } catch {
            erro("AVFoundation falhou: \(error)")
        }
    }

    func parar() {
        if sessao.isRunning { sessao.stopRunning() }
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput coleta: AVCaptureSynchronizedDataCollection) {
        guard servidor.tentarReservar() else { return }
        guard
            let dv = coleta.synchronizedData(for: videoOut)
                as? AVCaptureSynchronizedSampleBufferData,
            !dv.sampleBufferWasDropped,
            let dd = coleta.synchronizedData(for: depthOut)
                as? AVCaptureSynchronizedDepthData,
            !dd.depthDataWasDropped,
            let pb = CMSampleBufferGetImageBuffer(dv.sampleBuffer)
        else { servidor.liberar(); return }

        // RGB landscape -> retrato (mesma convencao .right do motor ARKit)
        let img = CIImage(cvPixelBuffer: pb).oriented(.right)
        guard let jpeg = servidor.jpegDe(img) else { servidor.liberar(); return }
        let w = CVPixelBufferGetWidth(pb)       // landscape
        let h = CVPixelBufferGetHeight(pb)

        let depthData = dd.depthData.converting(
            toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let (depth, dw, dh) = Servidor.girarFloat32(depthData.depthDataMap)
        else { servidor.liberar(); return }

        // intrinsics da calibracao, na referencia landscape dela; girar
        // (fx<->fy, cx' = refH - cy, cy' = cx) e escalar pro buffer
        var fx = Float(0); var fy = Float(0)
        var cx = Float(h) / 2; var cy = Float(w) / 2
        if let cal = depthData.cameraCalibrationData {
            let K = cal.intrinsicMatrix
            let ref = cal.intrinsicMatrixReferenceDimensions   // landscape
            let s = Float(h) / Float(ref.height)
            fx = K.columns.1.y * s
            fy = K.columns.0.x * s
            cx = (Float(ref.height) - K.columns.2.y) * s
            cy = K.columns.2.x * s
        }

        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(dv.sampleBuffer))
        servidor.empacotar(jpeg: jpeg, depth: depth, conf: nil,
                           t: t, fx: fx, fy: fy, cx: cx, cy: cy,
                           w: h, h: w,        // retrato: troca eixos
                           dw: dw, dh: dh, extras: [:])
    }

    enum ErroAVF: Error { case entrada, saida, semFormato }
}
