#include <metal_stdlib>
using namespace metal;
constexpr sampler S(filter::linear, address::clamp_to_edge, coord::normalized);
constant float3 LW = float3(0.2126,0.7152,0.0722);

struct ColorP { float kr, kb; };
// 10-bit video-range biplanar 4:2:0 -> R'G'B'
kernel void yuv2rgb(texture2d<float> Y [[texture(0)]], texture2d<float> C [[texture(1)]], texture2d<float,access::write> o [[texture(2)]],
  constant ColorP& p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float y=(Y.read(g).r*1023.984375-64.0)/876.0;
  float2 cs=float2(C.get_width(),C.get_height());
  float2 c=(C.sample(S,(float2(g.x*0.5+0.5,(g.y+0.5)*0.5))/cs).rg*1023.984375-512.0)/896.0;
  float r=y+2.0*(1.0-p.kr)*c.g, b=y+2.0*(1.0-p.kb)*c.r;
  float gg=(y-p.kr*r-p.kb*b)/(1.0-p.kr-p.kb);
  o.write(float4(r,gg,b,1),g);
}
struct OutP { float kr, kb; uint bits; uint seed; };
static float hash(uint2 p, uint s){ uint h=p.x*374761393u+p.y*668265263u+s*2246822519u; h=(h^(h>>13))*1274126177u; h^=h>>16; return float(h&0xffffffu)/16777216.0; }
kernel void rgb2y(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant OutP& p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float3 c=clamp(i.read(g).rgb,0.0,1.0); float y=dot(c,float3(p.kr,1-p.kr-p.kb,p.kb));
  if(p.bits==8) o.write(float4((16.0+219.0*y+hash(g,p.seed)-0.5)/255.0),g);
  else o.write(float4(round(64.0+876.0*y)*64.0/65535.0),g);
}
kernel void rgb2c(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant OutP& p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float2 s=float2(i.get_width(),i.get_height()); float2 q=(float2(g)*2.0+float2(0.5,1.0));
  float3 c=clamp(0.5*i.sample(S,q/s).rgb+0.25*(i.sample(S,(q+float2(1,0))/s).rgb+i.sample(S,(q-float2(1,0))/s).rgb),0.0,1.0);
  float y=dot(c,float3(p.kr,1-p.kr-p.kb,p.kb)); float2 uv=float2((c.b-y)/(2*(1-p.kb)),(c.r-y)/(2*(1-p.kr)));
  if(p.bits==8) o.write(float4((128.0+224.0*uv+hash(g,p.seed+7)-0.5)/255.0,0,1),g);
  else o.write(float4(round(512.0+896.0*uv)*64.0/65535.0,0,1),g);
}
static float cub(float x){ x=abs(x); return x<1?(1.5*x-2.5)*x*x+1:(x<2?((-0.5*x+2.5)*x-4)*x+2:0); }
// one axis of an antialiased Catmull-Rom resize
kernel void resizeAxis(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant uint& vert [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  int n=vert?i.get_height():i.get_width(), m=vert?o.get_height():o.get_width(); float r=float(n)/float(m), w=max(r,1.0);
  float c=((vert?g.y:g.x)+0.5)*r-0.5; int a=int(ceil(c-2*w)), b=int(floor(c+2*w)); float4 s=0; float t=0;
  for(int k=a;k<=b;k++){ float q=cub((k-c)/w); int kk=clamp(k,0,n-1); s+=q*i.read(vert?uint2(g.x,kk):uint2(kk,g.y)); t+=q; }
  o.write(s/t,g);
}
kernel void transposeK(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], uint2 g [[thread_position_in_grid]]) { o.write(i.read(g.yx),g); }
struct TileP { int x,y,w,h, cx0,cy0,cx1,cy1; };
kernel void toTile(texture2d<float> i [[texture(0)]], device half* b [[buffer(0)]], constant TileP& t [[buffer(1)]], uint2 g [[thread_position_in_grid]]) {
  int2 q=clamp(int2(g)+int2(t.x,t.y),int2(0),int2(i.get_width()-1,i.get_height()-1)); half3 c=half3(clamp(i.read(uint2(q)).rgb,0.0,1.0));
  uint n=t.w*t.h, k=g.y*t.w+g.x; b[k]=c.r; b[k+n]=c.g; b[k+2*n]=c.b;
}
kernel void fromTile(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], device const half* b [[buffer(0)]], constant TileP& t [[buffer(1)]], uint2 g [[thread_position_in_grid]]) {
  int2 q=int2(g)+int2(t.cx0,t.cy0); int2 l=q-int2(t.x,t.y); uint n=t.w*t.h,k=l.y*t.w+l.x; float3 base=i.read(uint2(q)).rgb;
  for(uint d=0;d<16;d++){ float3 v=float3(b[k+d*n],b[k+(16+d)*n],b[k+(32+d)*n]); uint2 pos=uint2(q)*4+uint2(d&3,d>>2);
    o.write(float4(v+base,1),pos); }
}
// edge-preserving clean-up of blocking and mosquito noise
kernel void clean(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant float& s [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  int2 m=int2(i.get_width()-1,i.get_height()-1); float3 c=i.read(g).rgb; float3 a=0; float w=0; float sg=0.015+0.06*s;
  for(int y=-2;y<=2;y++)for(int x=-2;x<=2;x++){ float3 v=i.read(uint2(clamp(int2(g)+int2(x,y),int2(0),m))).rgb; float3 d=v-c; float q=exp(-dot(d,d)/(2*sg*sg)-(x*x+y*y)*0.16); a+=v*q; w+=q; }
  o.write(float4(mix(c,a/w,min(1.0,s*1.4)),1),g);
}
static float3 bic(texture2d<float> t, float2 uv){ // 5-tap-style Catmull-Rom using bilinear fetches
  float2 sz=float2(t.get_width(),t.get_height()), p=uv*sz, c=floor(p-0.5)+0.5, f=p-c;
  float2 w0=f*(-0.5+f*(1-0.5*f)), w1=1+f*f*(-2.5+1.5*f), w2=f*(0.5+f*(2-1.5*f)), w3=f*f*(-0.5+0.5*f), w12=w1+w2;
  float2 a=(c-1)/sz, b=(c+w2/w12)/sz, d=(c+2)/sz; float3 r=0;
  r+=t.sample(S,float2(a.x,a.y)).rgb*w0.x*w0.y+t.sample(S,float2(b.x,a.y)).rgb*w12.x*w0.y+t.sample(S,float2(d.x,a.y)).rgb*w3.x*w0.y;
  r+=t.sample(S,float2(a.x,b.y)).rgb*w0.x*w12.y+t.sample(S,b).rgb*w12.x*w12.y+t.sample(S,float2(d.x,b.y)).rgb*w3.x*w12.y;
  r+=t.sample(S,float2(a.x,d.y)).rgb*w0.x*w3.y+t.sample(S,float2(b.x,d.y)).rgb*w12.x*w3.y+t.sample(S,d).rgb*w3.x*w3.y; return r;
}
struct FinP { float strength, recover, sharpen, clarity, vibrance, contrast, dehalo, grain, stability, radius; uint seed, reduced; };
kernel void finish(texture2d<float> ai [[texture(0)]], texture2d<float> src [[texture(1)]], texture2d<float> work [[texture(2)]], texture2d<float> prevOut [[texture(3)]],
  texture2d<float> prevSrc [[texture(4)]], texture2d<float,access::write> o [[texture(5)]], constant FinP& p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float2 sz=float2(o.get_width(),o.get_height()), uv=(float2(g)+0.5)/sz, px=p.radius/sz;
  float3 a=ai.sample(S,uv).rgb, su=bic(src,uv);
  float3 c=mix(su,a,p.strength);
  if(p.reduced) c+=p.recover*(su-bic(work,uv)); else c=mix(c,su,p.recover*0.6);
  // two-radius sharpening on luma, limited to the local range so edges do not ring
  float l0=dot(a,LW), lo=l0, hi=l0, s1=0, s2=0;
  for(int k=0;k<8;k++){ float th=k*0.785398; float2 d=float2(cos(th),sin(th)); float v=dot(ai.sample(S,uv+d*px).rgb,LW); s1+=v; lo=min(lo,v); hi=max(hi,v); s2+=dot(ai.sample(S,uv+d*px*2.6).rgb,LW); }
  s1/=8; s2/=8; float rng=hi-lo; float amt=p.sharpen*(0.35+0.65*smoothstep(0.008,0.06,rng));
  float dl=amt*(1.5*(l0-s1)+0.7*(s1-s2)); float over=mix(0.10,0.0,p.dehalo); float nl=clamp(l0+dl,lo-over*(0.3+rng),hi+over*(0.3+rng)); c+=nl-l0;
  if(p.clarity>0){ float b=0; for(int k=0;k<12;k++){ float th=k*0.5236+0.26; float rr=(k&1)?14.0:30.0; b+=dot(work.sample(S,uv+float2(cos(th),sin(th))*px*rr).rgb,LW); } b/=12; float d=l0-b; c+=p.clarity*0.45*d*exp(-d*d*18.0); }
  float l=dot(c,LW);
  if(p.contrast>0) c+= p.contrast*0.35*(smoothstep(0.0,1.0,clamp(l,0.0,1.0))-clamp(l,0.0,1.0));
  if(p.vibrance>0){ float mx=max(c.r,max(c.g,c.b)), mn=min(c.r,min(c.g,c.b)); l=dot(c,LW); c=mix(float3(l),c,1+p.vibrance*0.6*(1-clamp(mx-mn,0.0,1.0))); }
  if(p.stability>0){ float d=0; for(int y=-1;y<=1;y++)for(int x=-1;x<=1;x++){ float2 q=uv+float2(x,y)*1.5/float2(src.get_width(),src.get_height()); d=max(d,abs(dot(src.sample(S,q).rgb-prevSrc.sample(S,q).rgb,LW))); }
    c=mix(c,prevOut.read(g).rgb,p.stability*0.75*(1-smoothstep(0.006,0.03,d))); }
  o.write(float4(c,1),g);
}
kernel void grainK(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant FinP& p [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float3 c=i.read(g).rgb; float l=dot(c,LW); uint2 q=uint2(float2(g)/max(1.0,p.radius)); float n=hash(q,p.seed)+hash(q,p.seed+13)-1.0; c+=n*p.grain*0.10*(1-abs(2*clamp(l,0.0,1.0)-1)*0.6); o.write(float4(c,1),g);
}
// mean and peak block difference, for duplicate-frame and cut detection
kernel void diffK(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]], device atomic_uint* r [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float s=0, t=0; for(int y=0;y<8;y++)for(int x=0;x<8;x++){ uint2 q=g*8+uint2(x,y); float d=abs(a.read(q).r-b.read(q).r); s+=d; t=max(t,d);} s/=64;
  atomic_fetch_add_explicit(&r[0],uint(s*65535/16),memory_order_relaxed); atomic_fetch_max_explicit(&r[1],uint(s*65535),memory_order_relaxed); atomic_fetch_max_explicit(&r[2],uint(t*65535),memory_order_relaxed);
}

// moves the wide-area colour and brightness of the result back to the source, leaving fine detail alone
kernel void lockK(texture2d<float> i [[texture(0)]], texture2d<float> want [[texture(1)]], texture2d<float> have [[texture(2)]], texture2d<float,access::write> o [[texture(3)]], constant uint& u [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  float2 uv=(float2(g)+0.5)/float2(o.get_width(),o.get_height()); o.write(float4(i.read(g).rgb+bic(want,uv)-bic(have,uv),1),g);
}
// 1: quarter turn clockwise, 2: half turn, 3: quarter turn anticlockwise
kernel void turnK(texture2d<float> i [[texture(0)]], texture2d<float,access::write> o [[texture(1)]], constant uint& t [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
  uint w=i.get_width(), h=i.get_height(); o.write(i.read(t==1?uint2(g.y,h-1-g.x):t==2?uint2(w-1-g.x,h-1-g.y):uint2(w-1-g.y,g.x)),g);
}
