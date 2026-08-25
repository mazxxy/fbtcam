# FBTCam

Captura RGB + profundidade CRUA do LiDAR (float32 em metros, com mapa de
confianca e timestamp de captura do ARKit) e manda por TCP pro rastreador
FBT no PC. Substitui o caminho "profundidade como cor por WiFi" (degrau de
2,78 cm) por dado cru pelo cabo USB.

## Instalar (Windows, sem Mac)

1. Baixe o `FBTCam.ipa` da aba **Releases** (o GitHub Actions compila a cada push).
2. Instale o **Sideloadly** (sideloadly.io) e o **iTunes** no PC.
3. iPhone no cabo -> Sideloadly -> arraste o IPA -> entre com seu Apple ID.
   Conta gratuita: o app vale **7 dias**; reinstalar toda semana.
4. No iPhone: Ajustes > Geral > Gerenc. de VPN e Dispositivo > confiar.

## Usar

1. Ligue o **Acesso Pessoal** com o cabo ligado - e isso que cria a rede USB.
2. Abra o FBTCam: mostra os IPs e espera o PC na porta **8123**.
3. No PC: `rastrear.py --enviar --ver --fbtcam` (tenta 172.20.10.1, o IP
   padrao do iPhone no tether; `--ip X.X.X.X` para outro).

## Protocolo (por quadro)

`"FBT1" | u32 LE tam_json | json | jpeg | depth deflate | conf deflate`

- json: `{t, fx, fy, cx, cy, w, h, dw, dh, njpeg, ndepth, nconf}`
- depth: float32 LE retrato `dw x dh` (LiDAR nativo), deflate CRU:
  `zlib.decompress(dados, -15)` no python
- conf: uint8 0..2 (2 = alta)
- intrinsics ja no espaco do JPEG retrato (540x720)
