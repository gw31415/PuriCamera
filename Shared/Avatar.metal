#include <metal_stdlib>
using namespace metal;
struct V{float4 p [[position]];float2 uv;};
vertex V vert(uint i [[vertex_id]],device const float2* p [[buffer(0)]],device const float2* uv [[buffer(1)]],constant float4& s [[buffer(2)]]) {
return {float4(p[i]*s.xy+s.zw,0,1),uv[i]};
}
fragment float4 frag(V v [[stage_in]],texture2d<float> tex [[texture(0)]],texture2d<float> mask [[texture(1)]],constant float2& opt [[buffer(0)]]) {
constexpr sampler sm(filter::linear,address::clamp_to_edge);
float4 c=tex.sample(sm,v.uv);
float a=opt.x;
if(opt.y!=0){float m=mask.read(uint2(v.p.xy)).a;a*=opt.y>0?m:1-m;}
return float4(c.rgb*c.a,c.a)*a;
}
