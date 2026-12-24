"""Converts Real-ESRGAN realesr-general-x4v3 (BSD-3) to fixed-shape Core ML models.
usage: build_models.py g.npz w.npz outdir   (npz = state dict of the general / general-wdn checkpoints)"""
import sys,os,numpy as np,coremltools as ct
from coremltools.converters.mil import Builder as mb
from coremltools.converters.mil.mil import types
g,w,out=np.load(sys.argv[1]),np.load(sys.argv[2]),sys.argv[3]
BLEND=0.75   # 1 = strongest clean-up, 0 = keeps source noise
P={k:(BLEND*g[k]+(1-BLEND)*w[k]).astype(np.float16) for k in g.files}
for H,W in((576,992),(992,576),(384,672),(672,384)):
    @mb.program(input_specs=[mb.TensorSpec((1,3,H,W),dtype=types.fp16)],opset_version=ct.target.macOS14)
    def prog(x):
        for i in range(0,67,2):
            x=mb.conv(x=x,weight=P[f'body.{i}.weight'],bias=P[f'body.{i}.bias'],pad_type='custom',pad=[1,1,1,1],strides=[1,1])
            if i<66:x=mb.prelu(x=x,alpha=P[f'body.{i+1}.weight'])
        return mb.identity(x=x,name='res')
    m=ct.convert(prog,minimum_deployment_target=ct.target.macOS14,compute_precision=ct.precision.FLOAT16,skip_model_load=True)
    m.author='Real-ESRGAN (Xintao Wang et al.), converted'; m.license='BSD-3-Clause'
    m.save(os.path.join(out,f'detail_{H}x{W}.mlpackage'))
