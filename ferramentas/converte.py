"""RTMPose Halpe26 (OpenMMLab, Apache-2.0) -> Core ML. python converte.py <end2end.onnx> <H> <W> <saida.mlpackage>
Entrada do modelo final: imagem RGB HxW. A normalizacao vai dentro."""
import sys
import numpy as np, onnx, torch
from onnx2torch import convert


class ComNorma(torch.nn.Module):
    def __init__(s, rede):
        super().__init__(); s.rede = rede
        s.register_buffer('m', torch.tensor([123.675, 116.28, 103.53]).view(1, 3, 1, 1)); s.register_buffer('d', torch.tensor([58.395, 57.12, 57.375]).view(1, 3, 1, 1))

    def forward(s, x): return s.rede((x-s.m)/s.d)


def carrega(onnx_, H, W):
    m = onnx.load(onnx_)
    for e in list(m.graph.input)+list(m.graph.output): e.type.tensor_type.shape.dim[0].dim_value = 1
    d = m.graph.input[0].type.tensor_type.shape.dim; d[2].dim_value, d[3].dim_value = H, W
    # grafo todo fixo: limite que faltava no Clip e forma do Reshape
    from onnx import numpy_helper as nh
    m.graph.initializer.append(nh.from_array(np.array(3e38, np.float32), 'sem_max'))
    for n in m.graph.node:
        if n.op_type == 'Clip' and len(n.input) == 3 and n.input[2] == '': n.input[2] = 'sem_max'
        if n.op_type == 'Reshape':
            m.graph.initializer.append(nh.from_array(np.array([1, 26, -1], np.int64), 'forma')); n.input[1] = 'forma'
    vivos = set(o.name for o in m.graph.output); guarda = []
    for n in reversed(m.graph.node):
        if any(o in vivos for o in n.output): guarda.append(n); vivos.update(n.input)
    del m.graph.node[:]; m.graph.node.extend(reversed(guarda))
    return ComNorma(convert(m)).eval()


if __name__ == '__main__':
    onnx_, H, W, saida = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
    rede = carrega(onnx_, H, W); x = torch.rand(1, 3, H, W)*255
    with torch.no_grad(): t = torch.jit.trace(rede, x)
    import onnxruntime as ort
    s = ort.InferenceSession(onnx_, providers=['CPUExecutionProvider']); n = (x.numpy()-rede.m.numpy())/rede.d.numpy(); o = s.run(None, {s.get_inputs()[0].name: n.astype(np.float32)})
    with torch.no_grad(): p = [a.numpy() for a in t(x)]
    print('torch x onnx', [float(np.abs(a-b).max()) for a, b in zip(o, p)], [a.shape for a in p])
    if saida != '-':
        import coremltools as ct
        c = ct.convert(t, inputs=[ct.ImageType(name='imagem', shape=(1, 3, H, W), color_layout=ct.colorlayout.RGB, scale=1., bias=[0, 0, 0])],
                       outputs=[ct.TensorType(name='x', dtype=np.float32), ct.TensorType(name='y', dtype=np.float32)], convert_to='mlprogram', minimum_deployment_target=ct.target.iOS16, compute_precision=ct.precision.FLOAT16)
        c.author = 'OpenMMLab RTMPose (Apache-2.0), convertido'; c.save(saida)
        # confere no proprio Mac, com uma pessoa de verdade (foto publica da NASA que vem no scikit-image)
        from PIL import Image
        from skimage import data
        lado = int(W*1.0); im = Image.new('RGB', (W, H), (90, 90, 90)); im.paste(Image.fromarray(data.astronaut()).resize((lado, lado), Image.BICUBIC), (0, (H-lado)//2)); a = np.asarray(im, np.float32).transpose(2, 0, 1)[None]
        o = s.run(None, {s.get_inputs()[0].name: ((a-rede.m.numpy())/rede.d.numpy()).astype(np.float32)}); q = c.predict({'imagem': im}); cf = np.minimum(o[0].max(2), o[1].max(2)); m = cf > .4
        dx = np.abs(o[0].argmax(2)-q['x'].argmax(2))[m]; dy = np.abs(o[1].argmax(2)-q['y'].argmax(2))[m]; dc = np.abs(cf-np.minimum(q['x'].max(2), q['y'].max(2)))[m]
        print('coreml x onnx: juntas', m.sum(), '| pico difere (meio pixel)', dx.max(), dy.max(), '| confianca difere', float(dc.max()), '| maior erro', float(np.abs(o[0]-q['x']).max()))
        assert m.sum() >= 5 and np.percentile(np.r_[dx, dy], 90) <= 2 and max(dx.max(), dy.max()) <= 8 and dc.max() < .06, 'Core ML nao bate com o original'
