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

import AVFoundation
import CoreImage
import Foundation

final class CapturaAVF: NSObject, AVCaptureDataOutputSynchronizerDelegate {
    private let servidor: Servidor
    private let sessao = AVCaptureSession()
    private let fila = DispatchQueue(label: "fbtcam.avf")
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
            sessao.beginConfiguration()
            sessao.sessionPreset = .vga640x480      // 4:3, casa com o depth
            let entrada = try AVCaptureDeviceInput(device: dev)
            guard sessao.canAddInput(entrada) else { throw ErroAVF.entrada }
            sessao.addInput(entrada)

            videoOut.videoSettings =
                [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            guard sessao.canAddOutput(videoOut) else { throw ErroAVF.saida }
            sessao.addOutput(videoOut)

            guard sessao.canAddOutput(depthOut) else { throw ErroAVF.saida }
            sessao.addOutput(depthOut)
            depthOut.isFilteringEnabled = true      // o edge-aware da Apple

            // maior formato de depth float disponivel (tipicamente 320x240)
            if let f = dev.activeFormat.supportedDepthDataFormats
                .filter({ CMFormatDescriptionGetMediaSubType($0.formatDescription)
                          == kCVPixelFormatType_DepthFloat16 })
                .max(by: { a, b in
                    CMVideoFormatDescriptionGetDimensions(a.formatDescription).width
                    < CMVideoFormatDescriptionGetDimensions(b.formatDescription).width }) {
                try dev.lockForConfiguration()
                dev.activeDepthDataFormat = f
                dev.unlockForConfiguration()
            }
            sessao.commitConfiguration()

            let s = AVCaptureDataOutputSynchronizer(dataOutputs: [videoOut, depthOut])
            s.setDelegate(self, queue: fila)
            sincro = s
            sessao.startRunning()
        } catch {
            erro("AVFoundation falhou: \(error)")
        }
    }

    func parar() {
        sessao.stopRunning()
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
        let w = CVPixelBufferGetWidth(pb)       // landscape, ex. 640x480
        let h = CVPixelBufferGetHeight(pb)

        let depthData = dd.depthData.converting(
            toDepthDataType: kCVPixelFormatType_DepthFloat32)
        guard let (depth, dw, dh) = Servidor.girarFloat32(depthData.depthDataMap)
        else { servidor.liberar(); return }

        // intrinsics da calibracao, na referencia landscape dela; girar
        // (fx<->fy, cx' = refH - cy, cy' = cx) e escalar pro JPEG retrato
        var fx = Float(0); var fy = Float(0)
        var cx = Float(w) / 2; var cy = Float(h) / 2
        if let cal = depthData.cameraCalibrationData {
            let K = cal.intrinsicMatrix
            let ref = cal.intrinsicMatrixReferenceDimensions   // landscape
            let s = Float(h) / Float(ref.height)               // ref -> buffer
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

    enum ErroAVF: Error { case entrada, saida }
}
