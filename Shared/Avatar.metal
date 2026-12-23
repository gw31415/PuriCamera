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
if(opt.y!=0){float m=mask.read(uint2(v.p.xy)).r;a*=opt.y>0?m:1-m;}
return float4(c.rgb*c.a,c.a)*a;
}

// Store only coverage. Source alpha still controls overlap blending.
fragment float4 maskFragment(V v [[stage_in]], texture2d<float> tex [[texture(0)]]) {
  constexpr sampler sm(filter::linear, address::clamp_to_edge);
  float alpha = tex.sample(sm, v.uv).a;
  return float4(alpha, 0, 0, alpha);
}

// Composite the background over the finished model, preserving all mask and
// additive/multiplicative layer relationships during a partial fade.
vertex float4 fadeVertex(uint i [[vertex_id]]) {
  return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0, 1);
}
fragment float4 fadeFragment(float4 p [[position]], texture2d<float, access::read> backdrop [[texture(0)]],
                             constant float2& options [[buffer(0)]]) {
  float3 color = options.y > 0 ? backdrop.read(uint2(p.xy)).rgb : float3(0.12, 0.18, 0.26);
  return float4(color, 1) * options.x;
}

// Only used for the reduced 960x540 surface. The virtual camera stays 720p.
fragment float4 resizeFragment(float4 p [[position]], texture2d<float> source [[texture(0)]]) {
  constexpr sampler linearFilter(filter::linear, address::clamp_to_edge);
  return source.sample(linearFilter, p.xy / float2(1280, 720));
}
