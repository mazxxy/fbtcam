// UDP puro: o PC manda "FBT2" tipo 10 a cada meio segundo; o app responde o eco
// (que acerta os relogios) e passa a mandar os quadros para aquele endereco.
import Foundation
import QuartzCore

final class Rede {
    private var s: Int32 = -1
    private let fila = DispatchQueue(label: "fbt.rede", qos: .userInteractive)
    private let trava = NSLock()
    private var alvo: sockaddr_in?
    private var visto = 0.0
    private var falha = ""
    var erro: String { trava.lock(); defer { trava.unlock() }; return falha }
    private func anota(_ t: String) { trava.lock(); falha = t; trava.unlock() }
    var aoFalar: ((String) -> Void)?
    static let porta: UInt16 = 8124
    var marca: UInt8?                 // o Mac se apresenta com uma letra a mais no eco
    private var s2: Int32 = -1, mirante: sockaddr_in?, olhou = -9.0      // o Mac que pediu para ver a imagem
    /// tem um Mac com a chave certa olhando a imagem agora
    var olhando: Bool { trava.lock(); defer { trava.unlock() }; return mirante != nil && CACurrentMediaTime() - olhou < 3 }
    /// a imagem sai por outro socket, sem prioridade: na fila do Wi-Fi o rastreio passa na frente
    func mostra(_ ds: [Data]) {
        trava.lock(); let a = mirante; trava.unlock()
        guard var a = a else { return }
        if s2 < 0 { s2 = socket(AF_INET, SOCK_DGRAM, 0); var um: Int32 = 1; setsockopt(s2, SOL_SOCKET, SO_NOSIGPIPE, &um, 4) }
        for d in ds {
            _ = d.withUnsafeBytes { p in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(s2, p.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
        }
    }

    var ligado: Bool { trava.lock(); defer { trava.unlock() }; return alvo != nil && CACurrentMediaTime() - visto < 3 }
    var pc: String {
        trava.lock(); defer { trava.unlock() }
        guard var a = alvo?.sin_addr else { return "" }
        var b = [CChar](repeating: 0, count: 32); inet_ntop(AF_INET, &a, &b, 32); return String(cString: b)
    }

    func inicia() {
        s = socket(AF_INET, SOCK_DGRAM, 0)
        var um: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &um, 4)
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &um, 4)
        var tipo: Int32 = 0xB8          // prioridade de voz/video no WiFi (DSCP EF)
        setsockopt(s, IPPROTO_IP, IP_TOS, &tipo, 4)
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET); a.sin_port = Rede.porta.bigEndian; a.sin_addr.s_addr = INADDR_ANY
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if r != 0 { anota("A rede não abriu. Feche e abra o app") }
        Thread.detachNewThread { [weak self] in self?.escuta() }
    }

    private func escuta() {
        var b = [UInt8](repeating: 0, count: 2048)
        while true {
            var de = sockaddr_in(); var n = socklen_t(MemoryLayout<sockaddr_in>.size)
            let k = withUnsafeMutablePointer(to: &de) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(s, &b, 2048, 0, $0, &n) } }
            if k < 0 { usleep(20000); continue }
            guard k >= 20, b[0] == 70, b[1] == 66, b[2] == 84, b[3] == 50 else { continue }
            // o PC procura o iPhone (1) e o Mac (2) ao mesmo tempo: so responde a quem procura por este aparelho
            if b[4] == 10, b[7] != 0, (b[7] == 2) != (marca != nil) { continue }
            let agora = CACurrentMediaTime()
            if b[4] == Previa.pede || b[4] == Previa.vem {      // o Mac quer ver a imagem: nao mexe em quem recebe o rastreio
                if marca == nil, b[4] == Previa.pede, Previa.vale(Data(b[0..<k])) { trava.lock(); mirante = de; olhou = agora; trava.unlock() }
                continue
            }
            trava.lock(); alvo = de; visto = agora; trava.unlock()
            if b[4] == 10, k >= 28 {                       // ping: devolve o relogio do PC e o meu
                var tpc = 0.0
                withUnsafeMutableBytes(of: &tpc) { d in for i in 0..<8 { d[i] = b[20 + i] } }
                var q = Pacote(.eco, seq: 0, t: agora); q.poe(tpc); if let m = marca { q.poe(m) }; manda([q.d])
            } else if b[4] == 11, let t = String(bytes: b[20..<k], encoding: .utf8) {
                DispatchQueue.main.async { self.aoFalar?(t) }
            }
        }
    }

    func manda(_ ds: [Data]) {
        fila.async { [self] in
            trava.lock(); let a = alvo; trava.unlock()
            guard var a = a else { return }
            for d in ds {
                let r = d.withUnsafeBytes { p in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(s, p.baseAddress, d.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
                if r >= 0 { anota("") } else if errno == EPERM || errno == EHOSTUNREACH || errno == ENETDOWN {
                    anota("Ligue o FBTCam em Ajustes, Privacidade, Rede Local")
                }
            }
        }
    }
}
