"""prepara a imagem de teste e confere o que o Swift escreveu. python confere.py prepara|confere <onnx> H W pasta"""
import sys, struct, zlib
import numpy as np, onnxruntime as ort
from PIL import Image
oq, onnx_, H, W, d = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
from skimage import data
a = np.asarray(Image.fromarray(data.astronaut()).resize((1440, 1440), Image.BICUBIC)); em_pe = np.zeros((1920, 1440, 3), np.uint8)+90; em_pe[300:1740] = a
CX = (700., 1000., 1000., 1300.)
if oq == 'prepara':
    Image.fromarray(em_pe).rotate(90, expand=True).save(d+'/deitada.png'); print(*CX)
else:
    cx, cy, w, h = CX; w = max(w, h*W/H)*1.25; e = w/W
    im = Image.fromarray(em_pe).resize((int(round(1440/e)), int(round(1920/e))), Image.LANCZOS); ex, ey = 1440/im.size[0], 1920/im.size[1]
    q = im.transform((W, H), Image.AFFINE, (1, 0, cx/ex-W/2, 0, 1, cy/ey-H/2), Image.BILINEAR)
    x = ((np.asarray(q, np.float32)-[123.675, 116.28, 103.53])/[58.395, 57.12, 57.375]).astype(np.float32).transpose(2, 0, 1)[None]
    s = ort.InferenceSession(onnx_, providers=['CPUExecutionProvider']); sx, sy = s.run(None, {s.get_inputs()[0].name: x}); cf = np.minimum(sx.max(2), sy.max(2))[0]
    P = np.c_[(sx[0].argmax(1)/2-W/2)*e+cx, (sy[0].argmax(1)/2-H/2)*e+cy]
    b = open(d+'/saida', 'rb').read(); assert b[:4] == b'FBT2' and b[4] == 1, b[:8]; seq, t = struct.unpack('<Id', b[8:20]); ag = struct.unpack('<d', b[20:28])[0]
    f = np.frombuffer(b[28:28+4*(4+2+16+1)], '<f4'); est = struct.unpack('<I', b[120:124])[0]; K = np.frombuffer(b[124:], '<f4').reshape(26, 3)
    assert (seq, t, ag, est) == (7, 1.5, 1.51, 257) and list(f[:7]) == [1, 2, 3, 4, 1440, 1920, .5] and f[22] == 6
    m = cf > .5; er = np.linalg.norm(K[:, :2]-P, axis=1); print('juntas boas', m.sum(), 'erro em pixels de 1440:', er[m].round(1), 'conf dif', np.abs(K[:, 2]-cf)[m].max())
    assert m.sum() >= 5 and np.median(er[m]) < 12 and er[m].max() < 40, 'Swift nao bate com o Python'
    b = open(d+'/saida.prof', 'rb').read(); i = 0; ped = []
    while i < len(b):
        n = struct.unpack('<I', b[i:i+4])[0]; q = b[i+4:i+4+n]; i += 4+n; assert q[4] == 2; x0, y0, ps, w_, h_, _, tot = struct.unpack('<6HI', q[20:36]); assert (x0, y0, ps, w_, h_) == (3, 5, 1, 96, 128); ped.append((q[5], q[6], q[36:]))
    n = ped[0][1]; assert [a for a, _, _ in ped] == list(range(n+1)); z = b''.join(x for _, _, x in ped[:n])
    soma = np.zeros(1300, np.uint8)                          # o ultimo pedaco e o xor dos outros
    for _, _, x in ped[:n]: soma[:len(x)] ^= np.frombuffer(x, np.uint8)
    assert soma.tobytes() == ped[n][2], 'pedaco de reserva errado'
    assert len(z) == tot; v = np.frombuffer(zlib.decompress(z, -15), '<u2'); assert (v == (np.arange(96*128)*37) % 4000).all(); print('profundidade: ok')
