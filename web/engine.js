// Nikhar web engine: Real-ESRGAN compact network and finishing shader on WebGPU.
const PAD = 16
export async function createEngine() {
  if (!navigator.gpu) throw new Error('nogpu')
  const ad = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' })
  if (!ad) throw new Error('nogpu')
  const f16 = ad.features.has('shader-f16'), L = ad.limits
  const dev = await ad.requestDevice({ requiredFeatures: f16 ? ['shader-f16'] : [], requiredLimits: { maxTextureDimension2D: Math.min(8192, L.maxTextureDimension2D), maxStorageBufferBindingSize: Math.min(268435456, L.maxStorageBufferBindingSize), maxBufferSize: Math.min(268435456, L.maxBufferSize) } })
  const raw = await fetch('model.bin').then(r => { if (!r.ok) throw new Error('The AI model could not be downloaded.'); return r.arrayBuffer() })
  return new Engine(dev, f16, raw)
}
function halfToFloat(h) { const s = h >> 15 ? -1 : 1, e = h >> 10 & 31, m = h & 1023; return e ? s * 2 ** (e - 15) * (1 + m / 1024) : s * 2 ** -14 * m / 1024 }
class Engine {
  constructor(dev, f16, raw) {
    this.dev = dev; this.f16 = f16; this.tex = {}; this.lost = false; dev.lost.then(i => { if (i.reason !== 'destroyed') this.lost = true })
    this.tile = f16 ? 576 : 400; const n = this.tile + 2, T = f16 ? 'f16' : 'f32', sz = f16 ? 2 : 4, N = f16 ? 'enable f16;\n' : ''
    const U = GPUBufferUsage; this.feat = [0, 1].map(() => dev.createBuffer({ size: n * n * 64 * sz, usage: U.STORAGE | U.COPY_DST }))
    let data = raw; if (!f16) { const u = new Uint16Array(raw), f = new Float32Array(u.length); for (let i = 0; i < u.length; i++) f[i] = halfToFloat(u[i]); data = f.buffer }
    const w = this.weights = dev.createBuffer({ size: data.byteLength, usage: U.STORAGE | U.COPY_DST }); dev.queue.writeBuffer(w, 0, data)
    this.u = dev.createBuffer({ size: 32, usage: U.UNIFORM | U.COPY_DST }); this.fu = dev.createBuffer({ size: 64, usage: U.UNIFORM | U.COPY_DST })
    this.samp = dev.createSampler({ magFilter: 'linear', minFilter: 'linear' })
    const pipe = code => dev.createComputePipeline({ layout: 'auto', compute: { module: dev.createShaderModule({ code }), entryPoint: 'main' } })
    const head = `${N}struct P{ox:i32,oy:i32,w:i32,h:i32,cx0:i32,cy0:i32,cx1:i32,cy1:i32};@group(0)@binding(0)var<uniform>p:P;\n`, Z = '@group(0)@binding(4)var<uniform>z:vec4u;'
    // first layer: reads the picture. Other layers: one invocation makes O groups of four channels at one pixel.
    const io = `@group(0)@binding(1)var<storage,read>W:array<mat4x4<${T}>>;@group(0)@binding(2)var<storage,read_write>B:array<V>;`, body = `let q=vec2i(g.xy);if(q.x>=p.w||q.y>=p.h){return;}let b=((q.y+1)*${n}+q.x+1)*16;`
    const act = (og, wn, z, v) => `let k=z.x+${wn}u+(${z})/4u;let c=(${z})%4u;let r=${v}+W[k][c];B[b+i32(${z})]=max(r,V())+W[k+${og / 4}u][c]*min(r,V());`
    const firstConv = head + Z + `alias V=vec4<${T}>;` + io + `@group(0)@binding(3)var I:texture_2d<f32>;
fn px(q:vec2i)->V{if(q.x<0||q.y<0||q.x>=p.w||q.y>=p.h){return V();}let s=vec2i(textureDimensions(I));return V(vec4f(clamp(textureLoad(I,clamp(q+vec2i(p.ox,p.oy),vec2i(0),s-1),0).rgb,vec3f(0),vec3f(1)),0));}
@compute @workgroup_size(8,8)fn main(@builtin(global_invocation_id)g:vec3u){${body}var v=V();for(var t=0;t<9;t++){v+=W[z.x+g.z*9u+u32(t)]*px(q+vec2i(t%3-1,t/3-1));}${act(16, 144, 'g.z', 'v')}}`
    const conv = (og, O) => head + Z + `alias V=vec4<${T}>;` + io + `@group(0)@binding(3)var<storage,read>A:array<V>;const D=array<i32,9>(${[...Array(9)].map((_, t) => (((t / 3 | 0) - 1) * n + t % 3 - 1) * 16)});
@compute @workgroup_size(8,8)fn main(@builtin(global_invocation_id)g:vec3u){${body}let y=g.z*${O}u;var w=z.x+y*144u;var v=array<V,${O}>();
for(var t=0;t<9;t++){let a=b+D[t];for(var i=0;i<16;i++){let x=A[a+i];${[...Array(O)].map((_, o) => `v[${o}]+=W[w+${o}u]*x;`).join('')}w+=${O}u;}}for(var o=0u;o<${O}u;o++){${act(og, og * 144, 'y+o', 'v[o]')}}}`
    const first = pipe(firstConv), mid = pipe(conv(16, 8)), last = pipe(conv(12, 4)); this.layers = []; let off = 0
    for (let i = 0; i < 34; i++) { const ig = i ? 16 : 1, og = i == 33 ? 12 : 16; const pl = i ? i == 33 ? last : mid : first, z = dev.createBuffer({ size: 16, usage: U.UNIFORM | U.COPY_DST }); dev.queue.writeBuffer(z, 0, new Uint32Array([off / 16, 0, 0, 0])); off += og * 9 * ig * 16 + og * 8; this.layers.push({ pl, z, groups: i ? i == 33 ? 3 : 2 : 16 }) }
    if (off * 2 != raw.byteLength) throw new Error('The AI model file is damaged.')
    this.shuffle = pipe(head + `@group(0)@binding(1)var<storage,read>A:array<vec4<${T}>>;@group(0)@binding(2)var I:texture_2d<f32>;@group(0)@binding(3)var O:texture_storage_2d<rgba16float,write>;
@compute @workgroup_size(8,8)fn main(@builtin(global_invocation_id)g:vec3u){let q=vec2i(g.xy)+vec2i(p.cx0,p.cy0);if(q.x>=p.cx1||q.y>=p.cy1){return;}let l=q-vec2i(p.ox,p.oy);let b=((l.y+1)*${n}+l.x+1)*16;let c=textureLoad(I,q,0).rgb;
for(var d=0;d<16;d++){let v=vec3f(f32(A[b+d/4][d%4]),f32(A[b+4+d/4][d%4]),f32(A[b+8+d/4][d%4]));textureStore(O,q*4+vec2i(d%4,d/4),vec4f(v+c,1));}}`)
    this.down = pipe(`@group(0)@binding(0)var I:texture_2d<f32>;@group(0)@binding(1)var O:texture_storage_2d<rgba16float,write>;
fn cub(y:f32)->f32{let x=abs(y);if(x<1){return(1.5*x-2.5)*x*x+1;}if(x<2){return((-0.5*x+2.5)*x-4)*x+2;}return 0;}
@compute @workgroup_size(8,8)fn main(@builtin(global_invocation_id)g:vec3u){let n=vec2f(textureDimensions(I));let m=vec2f(textureDimensions(O));if(f32(g.x)>=m.x||f32(g.y)>=m.y){return;}let r=max(n/m,vec2f(1));let c=(vec2f(g.xy)+0.5)*n/m-0.5;let a=vec2i(ceil(c-2*r));let b=vec2i(floor(c+2*r));var s=vec3f();var t=0.0;
for(var y=a.y;y<=b.y;y++){let wy=cub((f32(y)-c.y)/r.y);for(var x=a.x;x<=b.x;x++){let w=wy*cub((f32(x)-c.x)/r.x);s+=w*textureLoad(I,clamp(vec2i(x,y),vec2i(0),vec2i(n)-1),0).rgb;t+=w;}}textureStore(O,g.xy,vec4f(s/t,1));}`)
    this.fmt = navigator.gpu.getPreferredCanvasFormat()
    const fm = dev.createShaderModule({ code: `struct F{size:vec2f,strength:f32,recover:f32,sharpen:f32,clarity:f32,vibrance:f32,grain:f32,radius:f32,seed:f32,reduced:f32,lock:f32};
@group(0)@binding(0)var<uniform>p:F;@group(0)@binding(1)var s:sampler;@group(0)@binding(2)var ai:texture_2d<f32>;@group(0)@binding(3)var src:texture_2d<f32>;@group(0)@binding(4)var work:texture_2d<f32>;@group(0)@binding(5)var want:texture_2d<f32>;@group(0)@binding(6)var have:texture_2d<f32>;
@vertex fn vs(@builtin(vertex_index)i:u32)->@builtin(position)vec4f{return vec4f(f32(i&1)*4-1,f32(i>>1)*4-1,0,1);}
fn lu(c:vec3f)->f32{return dot(c,vec3f(.2126,.7152,.0722));}fn A(u:vec2f)->vec3f{return textureSampleLevel(ai,s,u,0).rgb;}
fn bic(t:texture_2d<f32>,uv:vec2f)->vec3f{let z=vec2f(textureDimensions(t));let q=uv*z;let c=floor(q-.5)+.5;let f=q-c;let w0=f*(-.5+f*(1-.5*f));let w1=1+f*f*(-2.5+1.5*f);let w2=f*(.5+f*(2-1.5*f));let w3=f*f*(-.5+.5*f);let w=w1+w2;let a=(c-1)/z;let b=(c+w2/w)/z;let d=(c+2)/z;
return (textureSampleLevel(t,s,a,0).rgb*w0.x+textureSampleLevel(t,s,vec2f(b.x,a.y),0).rgb*w.x+textureSampleLevel(t,s,vec2f(d.x,a.y),0).rgb*w3.x)*w0.y+(textureSampleLevel(t,s,vec2f(a.x,b.y),0).rgb*w0.x+textureSampleLevel(t,s,b,0).rgb*w.x+textureSampleLevel(t,s,vec2f(d.x,b.y),0).rgb*w3.x)*w.y+(textureSampleLevel(t,s,vec2f(a.x,d.y),0).rgb*w0.x+textureSampleLevel(t,s,vec2f(b.x,d.y),0).rgb*w.x+textureSampleLevel(t,s,d,0).rgb*w3.x)*w3.y;}
fn hash(q:vec2u,e:u32)->f32{var h=q.x*374761393u+q.y*668265263u+e*2246822519u;h=(h^(h>>13))*1274126177u;h^=h>>16;return f32(h&0xffffffu)/16777216;}
@fragment fn fs(@builtin(position)g:vec4f)->@location(0)vec4f{let uv=g.xy/p.size;let px=p.radius/p.size;let a=A(uv);let su=bic(src,uv);var c=mix(su,a,p.strength);if(p.reduced>.5){c+=p.recover*(su-bic(work,uv));}else{c=mix(c,su,p.recover*.6);}
if(p.lock>0){c+=p.lock*(bic(want,uv)-bic(have,uv));}
let l0=lu(a);var lo=l0;var hi=l0;var s1=0.0;var s2=0.0;for(var k=0;k<8;k++){let t=f32(k)*.785398;let d=vec2f(cos(t),sin(t));let v=lu(A(uv+d*px));s1+=v;lo=min(lo,v);hi=max(hi,v);s2+=lu(A(uv+d*px*2.6));}s1/=8;s2/=8;let r=hi-lo;let m=p.sharpen*(.35+.65*smoothstep(.008,.06,r));let o=.02*(.3+r);c+=clamp(l0+m*(1.5*(l0-s1)+.7*(s1-s2)),lo-o,hi+o)-l0;
if(p.clarity>0){var b=0.0;for(var k=0;k<12;k++){let t=f32(k)*.5236+.26;b+=lu(textureSampleLevel(work,s,uv+vec2f(cos(t),sin(t))*px*select(30.0,14.0,(k&1)==1),0).rgb);}let d=l0-b/12;c+=p.clarity*.45*d*exp(-d*d*18);}
if(p.vibrance>0){let x=max(c.r,max(c.g,c.b));let n=min(c.r,min(c.g,c.b));c=mix(vec3f(lu(c)),c,1+p.vibrance*.6*(1-clamp(x-n,0,1)));}
if(p.grain>0){let q=vec2u(g.xy/max(1.0,p.radius*.8));let l=lu(c);let e=u32(p.seed);c+=(hash(q,e)+hash(q,e+13)-1)*p.grain*.1*(1-abs(2*clamp(l,0,1)-1)*.6);}
return vec4f(clamp(c,vec3f(0),vec3f(1)),1);}` })
    this.fin = dev.createRenderPipeline({ layout: 'auto', vertex: { module: fm, entryPoint: 'vs' }, fragment: { module: fm, entryPoint: 'fs', targets: [{ format: this.fmt }] }, primitive: { topology: 'triangle-list' } })
    this.binds = new Map(); this.seed = 0
  }
  texture(name, w, h, format, usage) { const o = this.tex[name]; if (o && o.width == w && o.height == h) return o; o?.destroy(); this.binds.clear(); const U = GPUTextureUsage; return this.tex[name] = this.dev.createTexture({ size: [w, h], format, usage: U.TEXTURE_BINDING | usage }) }
  bind(key, pl, res) { let b = this.binds.get(key); if (!b) this.binds.set(key, b = this.dev.createBindGroup({ layout: pl.getBindGroupLayout(0), entries: res.map((r, i) => ({ binding: i, resource: r })) })); return b }
  /** Fewest tiles of at most `max` pixels that cover n with overlap. Returns [tile size, [origin, valid start, valid end][]]. */
  static plan(n, max) { if (n <= max) return [n, [[0, 0, n]]]; const c = Math.ceil((n - 2 * PAD) / (max - 2 * PAD)), t = Math.ceil((n - 2 * PAD) / c) + 2 * PAD, o = [...Array(c)].map((_, i) => Math.floor(i * (n - t) / (c - 1))); return [t, o.map((x, i) => [x, i ? (o[i - 1] + t + x) >> 1 : 0, i == c - 1 ? n : (x + t + o[i + 1]) >> 1])] }
  /** src: canvas holding the source frame. out: canvas that receives the result. */
  async run(src, out, s) {
    if (this.lost) throw new Error('The graphics driver stopped. Reload the page and try a smaller size.')
    const d = this.dev, T = GPUTextureUsage, w = src.width, h = src.height
    const S = this.texture('src', w, h, 'rgba8unorm', T.COPY_DST | T.RENDER_ATTACHMENT); d.queue.copyExternalImageToTexture({ source: src }, { texture: S }, [w, h])
    let work = S, ai = S; const turbo = s.engine == 'turbo'
    if (!turbo) {
      const k = Math.min(1, s.best ? 1080 / Math.min(w, h) : Math.max(out.width / w / 4, 540 / Math.min(w, h)), 2048 / Math.max(w, h)), ww = Math.round(w * k / 2) * 2, wh = Math.round(h * k / 2) * 2
      work = this.texture('work', ww, wh, 'rgba16float', T.STORAGE_BINDING); ai = this.texture('ai', ww * 4, wh * 4, 'rgba16float', T.STORAGE_BINDING)
      let e = d.createCommandEncoder(), q = e.beginComputePass(); q.setPipeline(this.down); q.setBindGroup(0, this.bind('down', this.down, [S.createView(), work.createView()])); q.dispatchWorkgroups(Math.ceil(ww / 8), Math.ceil(wh / 8)); q.end(); d.queue.submit([e.finish()])
      const [tw, xs] = Engine.plan(ww, this.tile), [th, ys] = Engine.plan(wh, this.tile)
      if (this.last != tw + 'x' + th) { this.last = tw + 'x' + th; const c = d.createCommandEncoder(); this.feat.forEach(f => c.clearBuffer(f)); d.queue.submit([c.finish()]) } // the border must be zero
      for (const [y, y0, y1] of ys) for (const [x, x0, x1] of xs) {
        d.queue.writeBuffer(this.u, 0, new Int32Array([x, y, tw, th, x0, y0, x1, y1])); const U = { buffer: this.u }, W = { buffer: this.weights }
        for (let i = 0; i < 34;) { e = d.createCommandEncoder(); q = e.beginComputePass()
          for (const end = Math.min(34, i + 6); i < end; i++) { const { pl, groups, z } = this.layers[i]; q.setPipeline(pl); q.setBindGroup(0, this.bind('l' + i, pl, [U, W, { buffer: this.feat[i & 1] }, i ? { buffer: this.feat[1 - (i & 1)] }   : work.createView(), { buffer: z }])); q.dispatchWorkgroups(Math.ceil(tw / 8), Math.ceil(th / 8), groups) }
          if (i == 34) { q.setPipeline(this.shuffle); q.setBindGroup(0, this.bind('sh', this.shuffle, [U, { buffer: this.feat[1] }, work.createView(), ai.createView()])); q.dispatchWorkgroups(Math.ceil((x1 - x0) / 8), Math.ceil((y1 - y0) / 8)) }
          q.end(); d.queue.submit([e.finish()]) }
        await d.queue.onSubmittedWorkDone() } }
    // colour lock: the wide-area difference between source and AI picture is added back
    let want = S, have = S; const lock = s.lock && !turbo ? s.strength * (work.width < w ? 1 : 1 - s.recover * .6) : 0
    if (lock) { const lw = Math.max(2, out.width >> 4), lh = Math.max(2, out.height >> 4), e = d.createCommandEncoder(), q = e.beginComputePass(); q.setPipeline(this.down); want = this.texture('want', lw, lh, 'rgba16float', T.STORAGE_BINDING); have = this.texture('have', lw, lh, 'rgba16float', T.STORAGE_BINDING)
      for (const [k, a, b] of [['lw', S, want], ['lh', ai, have]]) { q.setBindGroup(0, this.bind(k, this.down, [a.createView(), b.createView()])); q.dispatchWorkgroups(Math.ceil(lw / 8), Math.ceil(lh / 8)) } q.end(); d.queue.submit([e.finish()]) }
    if (out.ctxGPU?.device !== d) { const c = out.getContext('webgpu'); c.configure({ device: d, format: this.fmt, alphaMode: 'opaque' }); out.ctxGPU = { c, device: d } }
    const m = Math.max(1, Math.min(out.width, out.height) / 1080); d.queue.writeBuffer(this.fu, 0, new Float32Array([out.width, out.height, turbo ? 1 : s.strength, turbo ? 0 : s.recover, s.sharpen, s.clarity, s.vibrance, s.grain, m * (turbo ? 1 : .8), ++this.seed % 65536, work.width < w ? 1 : 0, lock]))
    const e = d.createCommandEncoder(), q = e.beginRenderPass({ colorAttachments: [{ view: out.ctxGPU.c.getCurrentTexture().createView(), loadOp: 'clear', storeOp: 'store' }] }); q.setPipeline(this.fin)
    q.setBindGroup(0, this.bind(turbo ? 'ft' : lock ? 'fl' : 'fa', this.fin, [{ buffer: this.fu }, this.samp, ai.createView(), S.createView(), work.createView(), want.createView(), have.createView()])); q.draw(3); q.end(); d.queue.submit([e.finish()])
  }
}
