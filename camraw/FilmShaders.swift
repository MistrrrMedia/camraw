// Metal source for the film pipeline, compiled at runtime so the project needs no Metal toolchain step.
// Every kernel takes its numbers as a flat float array in buffer 0 (see FilmEngine for the layout).
let filmShaderSource = """
#include <metal_stdlib>
using namespace metal;

inline uint pcg(uint v){ uint s=v*747796405u+2891336453u; uint w=((s>>((s>>28u)+4u))^s)*277803737u; return (w>>22u)^w; }
inline float u01(uint v){ return (float(pcg(v)>>8)+0.5)/16777216.0; }

// 0. ISO 21496-1 gain map: HDR = (SDR + baseOffset) * 2^lerp(min, max, v^(1/gamma)) - alternateOffset, at full weight.
kernel void applygain(texture2d<float,access::read> base[[texture(0)]], texture2d<float,access::read> gm[[texture(1)]],
                      texture2d<float,access::write> out[[texture(2)]], constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  if(g.x>=out.get_width()||g.y>=out.get_height())return;
  float3 b=base.read(g).rgb; float v=clamp(gm.read(g).r,0.0,1.0);
  float3 mn=float3(p[0],p[1],p[2]), mx=float3(p[3],p[4],p[5]), ga=float3(p[6],p[7],p[8]);
  float3 bo=float3(p[9],p[10],p[11]), ao=float3(p[12],p[13],p[14]);
  float3 lg=mix(mn,mx,pow(float3(v),1.0/ga));
  out.write(float4(max((b+bo)*exp2(lg)-ao,0.0),1.0),g);
}

// 1. Linear light -> three layer exposures: highlight rebuild (SDR only), lens falloff, spectral crosstalk.
kernel void expose(texture2d<float,access::read> src[[texture(0)]], texture2d<float,access::write> lay[[texture(1)]],
                   constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  uint W=lay.get_width(),H=lay.get_height(); if(g.x>=W||g.y>=H)return;
  float3 c=max(src.read(g).rgb,float3(0.0));
  float hl=p[2], m=max(c.r,max(c.g,c.b));
  if(hl>0.0 && m>0.85){ float t=min((m-0.85)/0.15,1.0); c*=1.0+hl*t*t*t; }
  float2 h=(float2(W,H)-1.0)*0.5, q=float2(g)-h; float r2=dot(q,q)/dot(h,h);
  float v=1.0-p[1]*r2; v=v*v*exp2(p[0]);
  float3 L=float3(dot(c,float3(.86,.12,.02)),dot(c,float3(.08,.84,.08)),dot(c,float3(.02,.10,.88)))*v;
  lay.write(float4(L,1.0),g);
}

// 2. Halation source, full resolution: the light that reaches the film base and reflects back (mostly red).
kernel void halsrc(texture2d<float,access::read> lay[[texture(0)]], texture2d<float,access::write> hs[[texture(1)]],
                   constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  if(g.x>=hs.get_width()||g.y>=hs.get_height())return;
  float3 c=lay.read(g).rgb;
  hs.write(float4(c.r+0.3*c.g),g);
}

// 3. Four independent unit Gaussians per pixel: one per layer plus one shared field.
kernel void noise(texture2d<float,access::write> n[[texture(0)]], constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  if(g.x>=n.get_width()||g.y>=n.get_height())return;
  uint s=pcg(g.x ^ pcg(g.y ^ pcg(as_type<uint>(p[0]))));
  float a=sqrt(-2.0*log(u01(s))), b=sqrt(-2.0*log(u01(s+2u)));
  float t1=6.2831853*u01(s+1u), t2=6.2831853*u01(s+3u);
  n.write(float4(a*cos(t1),a*sin(t1),b*cos(t2),b*sin(t2)),g);
}

// 4. Development: halation, two-hit Poisson grains in three crystal sizes, DIR couplers, dye absorption -> log transmittance.
kernel void develop(texture2d<float,access::read> lay[[texture(0)]], texture2d<float,access::read> hal[[texture(1)]],
                    texture2d<float,access::read> nz[[texture(2)]], texture2d<float,access::write> out[[texture(3)]],
                    constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  uint W=out.get_width(),H=out.get_height(); if(g.x>=W||g.y>=H)return;
  float Hh=hal.read(g).r;
  float3 E=lay.read(g).rgb; E.r+=p[3]*Hh; E.g+=0.25*p[3]*Hh;
  float4 z=nz.read(g)*p[13]; float3 zz=0.6*z.rgb+0.8*z.a;
  float s[3]={1.0,4.0,16.0}, w[3]={0.5,0.32,0.18}, N[3]={p[10],p[11],p[12]};
  float3 D;
  for(int c=0;c<3;c++){
    float m=0.0, v=0.0;
    for(int k=0;k<3;k++){ float l=E[c]*s[k]*p[9]; float q=1.0-exp(-l)*(1.0+l); m+=w[k]*q; v+=w[k]*w[k]*q*(1.0-q)/N[k]; }
    D[c]=max(2.0*(m+sqrt(v)*zz[c]*p[4])+0.12,0.0);
  }
  float Dm=(D.r+D.g+D.b)/3.0; float3 d=D+p[5]*(D-Dm);
  float3 lt=-float3(d.r+0.06*d.g+0.02*d.b, d.g+0.12*d.r+0.05*d.b, d.b+0.22*d.g+0.06*d.r);
  out.write(float4(lt,1.0),g);
}

// 5. Print: negative transmittance x printer lights exposes a paper curve; encode with the sRGB/P3 transfer curve.
kernel void printk(texture2d<float,access::read> lt[[texture(0)]], texture2d<float,access::write> out[[texture(1)]],
                   constant float* p[[buffer(0)]], uint2 g[[thread_position_in_grid]]){
  if(g.x>=out.get_width()||g.y>=out.get_height())return;
  float3 x=lt.read(g).rgb+float3(p[0],p[1],p[2])-p[4];
  float3 Dp=0.06+(2.2-0.06)/(1.0+exp10(-p[3]*x));
  float3 lin=exp10(-(Dp-0.06));
  float3 e=select(1.055*pow(lin,float3(1.0/2.4))-0.055, 12.92*lin, lin<=0.0031308);
  e+=(u01(g.x*7919u+g.y*104729u)-0.5)/255.0;
  out.write(float4(saturate(e),1.0),g);
}
"""
