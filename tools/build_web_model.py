"""Packs the Real-ESRGAN weights for web/engine.js as flat float16.  usage: build_web_model.py g.npz w.npz out.bin"""
import sys,numpy as np
g,w=np.load(sys.argv[1]),np.load(sys.argv[2]); B=0.75; out=[]
for i in range(0,67,2):
    k=B*g[f'body.{i}.weight']+(1-B)*w[f'body.{i}.weight']; b=B*g[f'body.{i}.bias']+(1-B)*w[f'body.{i}.bias']; O,I=k.shape[:2]; I4=(I+3)//4*4
    G={0:1,66:4}.get(i,8)                                                         # output groups made together, as in engine.js
    k=np.pad(k,((0,0),(0,I4-I),(0,0),(0,0))).reshape(O//4//G,G,4,I4//4,4,9)     # block, og, o, ig, i, tap
    out.append(k.transpose(0,5,3,1,4,2).ravel())                                 # block, tap, ig, og, column(in), row(out)
    a=(B*g[f'body.{i+1}.weight']+(1-B)*w[f'body.{i+1}.weight']) if i<66 else np.ones(O)
    out+= [b.ravel(),a.ravel()]
np.concatenate(out).astype('<f2').tofile(sys.argv[3])
