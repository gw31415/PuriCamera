#pragma once
#include "../../Core/PurismCore.h"
#include <bit>
#include <d3dcompiler.h>
#include <numeric>
#include <wincodec.h>

namespace pc {
struct NativeAvatar {
  using Texture = ComPtr<ID3D11ShaderResourceView>;
  using Allocation = unique_ptr<void, decltype(&_aligned_free)>;
  Allocation moc{nullptr, _aligned_free}, arena{nullptr, _aligned_free};
  csmModel *model{};
  ComPtr<ID3D11Device> device;
  ComPtr<ID3D11DeviceContext> context;
  ComPtr<ID3D11Texture2D> color, mask, staging, background;
  ComPtr<ID3D11RenderTargetView> target, coverage;
  ComPtr<ID3D11VertexShader> vertex;
  ComPtr<ID3D11PixelShader> pixel;
  ComPtr<ID3D11InputLayout> layout;
  ComPtr<ID3D11SamplerState> sampler;
  ComPtr<ID3D11RasterizerState> raster;
  ComPtr<ID3D11BlendState> blend[3];
  ComPtr<ID3D11Buffer> buffer;
  ComPtr<IWICImagingFactory> factory;
  Texture stencil;
  vector<Texture> textures;
  vector<int> order, previous;
  struct Point {
    float x, y, u, v, opacity, clip;
  };
  vector<Point> points;
  float sx{}, sy{}, dy{};
  UINT capacity{};
  size_t textureBytes{};
  static constexpr char shader[] = R"(
      struct V { float4 p:SV_POSITION; float2 uv:TEXCOORD0; float2 opt:TEXCOORD1; };
      V vs(float2 p:POSITION,float2 uv:TEXCOORD0,float2 opt:TEXCOORD1) {
        V v; v.p=float4(p,0,1); v.uv=uv; v.opt=opt; return v;
      }
      Texture2D image:register(t0); Texture2D maskTex:register(t1);
      SamplerState linearClamp:register(s0);
      float4 ps(V v):SV_TARGET {
        float4 c=image.Sample(linearClamp,v.uv);
        if(v.opt.y==2) return c.aaaa;
        float a=c.a*v.opt.x;
        if(v.opt.y!=0) {
          float m=maskTex.Load(int3(v.p.xy,0)).r;
          a*=v.opt.y>0?m:1-m;
        }
        return float4(c.rgb*a,a);
      })";
  ComPtr<ID3D11Texture2D> load(BYTE *data, UINT size, bool backdrop) {
    ComPtr<IWICStream> stream;
    check(factory->CreateStream(&stream));
    check(stream->InitializeFromMemory(data, size));
    ComPtr<IWICBitmapDecoder> decoder;
    check(factory->CreateDecoderFromStream(
        stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &decoder));
    ComPtr<IWICBitmapFrameDecode> source;
    check(decoder->GetFrame(0, &source));
    UINT w, h;
    check(source->GetSize(&w, &h));
    require(w && h && w <= 8192 && h <= 8192 &&
            (!backdrop || (w == width && h == height)));
    textureBytes += size_t(w) * h * 4;
    require(textureBytes <= 384ull << 20);
    ComPtr<IWICFormatConverter> convert;
    check(factory->CreateFormatConverter(&convert));
    check(convert->Initialize(source.Get(), GUID_WICPixelFormat32bppRGBA,
                              WICBitmapDitherTypeNone, nullptr, 0,
                              WICBitmapPaletteTypeCustom));
    Bytes pixels(w * h * 4);
    check(convert->CopyPixels(nullptr, w * 4, UINT(pixels.size()),
                              pixels.data()));
    D3D11_TEXTURE2D_DESC desc{w,
                              h,
                              1,
                              1,
                              DXGI_FORMAT_R8G8B8A8_UNORM,
                              {1, 0},
                              D3D11_USAGE_IMMUTABLE,
                              D3D11_BIND_SHADER_RESOURCE,
                              0,
                              0};
    D3D11_SUBRESOURCE_DATA init{pixels.data(), w * 4, 0};
    ComPtr<ID3D11Texture2D> result;
    check(device->CreateTexture2D(&desc, &init, &result));
    return result;
  }
  explicit NativeAvatar(Bytes data) {
    size_t pos = 0;
    auto length = [&]() {
      require(pos + 4 <= data.size());
      uint32_t n;
      memcpy(&n, data.data() + pos, 4);
      n = ntohl(n);
      pos += 4;
      require(n <= data.size() - pos);
      return n;
    };
    auto size = length();
    require(size >= 64);
    moc.reset(_aligned_malloc(size, 64));
    require(moc && (memcpy(moc.get(), data.data() + pos, size),
                    csmHasMocConsistency(moc.get(), size)));
    pos += size;
    auto m = csmReviveMocInPlace(moc.get(), size);
    require(m != nullptr);
    auto required = csmGetSizeofModel(m);
    require(required && required <= 256u << 20);
    arena.reset(_aligned_malloc(required, 64));
    require(arena && (model = csmInitializeModelInPlace(m, arena.get(),
                                                        required)) != nullptr);
    require(csmGetParameterCount(model) > 0 &&
            csmGetParameterCount(model) <= 4096);
    csmVector2 canvas{}, origin{};
    float unit;
    csmReadCanvasInfo(model, &canvas, &origin, &unit);
    require(canvas.Y > 0 && unit > 0);
    sy = 5.6f * unit / canvas.Y;
    sx = sy * 9 / 16;
    dy = 0.94f - origin.Y * sy / unit;
    auto count = csmGetDrawableCount(model);
    require(count > 0 && count <= 65536);
    order.resize(count);
    iota(order.begin(), order.end(), 0);
    check(D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, 0,
                            nullptr, 0, D3D11_SDK_VERSION, &device, nullptr,
                            &context));
    check(CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                           CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&factory)));
    auto bg = length();
    if (bg)
      background = load(data.data() + pos, bg, true);
    pos += bg;
    while (pos < data.size()) {
      auto n = length();
      require(n && textures.size() < 128);
      auto image = load(data.data() + pos, n, false);
      pos += n;
      Texture view;
      check(device->CreateShaderResourceView(image.Get(), nullptr, &view));
      textures.push_back(view);
    }
    require(!textures.empty());
    D3D11_TEXTURE2D_DESC desc{width,
                              height,
                              1,
                              1,
                              DXGI_FORMAT_R8G8B8A8_UNORM,
                              {1, 0},
                              D3D11_USAGE_DEFAULT,
                              D3D11_BIND_RENDER_TARGET |
                                  D3D11_BIND_SHADER_RESOURCE,
                              0,
                              0};
    check(device->CreateTexture2D(&desc, nullptr, &color));
    check(device->CreateRenderTargetView(color.Get(), nullptr, &target));
    desc.Format = DXGI_FORMAT_R8_UNORM;
    check(device->CreateTexture2D(&desc, nullptr, &mask));
    check(device->CreateRenderTargetView(mask.Get(), nullptr, &coverage));
    check(device->CreateShaderResourceView(mask.Get(), nullptr, &stencil));
    desc.Format = DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    desc.BindFlags = 0;
    check(device->CreateTexture2D(&desc, nullptr, &staging));
    ComPtr<ID3DBlob> vs, ps;
    check(D3DCompile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr,
                     "vs", "vs_4_0", 0, 0, &vs, nullptr));
    check(D3DCompile(shader, sizeof(shader) - 1, nullptr, nullptr, nullptr,
                     "ps", "ps_4_0", 0, 0, &ps, nullptr));
    check(device->CreateVertexShader(vs->GetBufferPointer(),
                                     vs->GetBufferSize(), nullptr, &vertex));
    check(device->CreatePixelShader(ps->GetBufferPointer(), ps->GetBufferSize(),
                                    nullptr, &pixel));
    D3D11_INPUT_ELEMENT_DESC input[] = {
        {"POSITION", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 0,
         D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 0, DXGI_FORMAT_R32G32_FLOAT, 0, 8,
         D3D11_INPUT_PER_VERTEX_DATA, 0},
        {"TEXCOORD", 1, DXGI_FORMAT_R32G32_FLOAT, 0, 16,
         D3D11_INPUT_PER_VERTEX_DATA, 0}};
    check(device->CreateInputLayout(input, 3, vs->GetBufferPointer(),
                                    vs->GetBufferSize(), &layout));
    context->IASetInputLayout(layout.Get());
    context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
    context->VSSetShader(vertex.Get(), nullptr, 0);
    context->PSSetShader(pixel.Get(), nullptr, 0);
    D3D11_SAMPLER_DESC sd{};
    sd.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    sd.AddressU = sd.AddressV = sd.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sd.ComparisonFunc = D3D11_COMPARISON_NEVER;
    sd.MaxAnisotropy = 1;
    check(device->CreateSamplerState(&sd, &sampler));
    context->PSSetSamplers(0, 1, sampler.GetAddressOf());
    D3D11_RASTERIZER_DESC rs{};
    rs.FillMode = D3D11_FILL_SOLID;
    rs.CullMode = D3D11_CULL_NONE;
    rs.DepthClipEnable = TRUE;
    check(device->CreateRasterizerState(&rs, &raster));
    context->RSSetState(raster.Get());
    D3D11_VIEWPORT viewport{0, 0, float(width), float(height), 0, 1};
    context->RSSetViewports(1, &viewport);
    for (int i = 0; i < 3; ++i) {
      D3D11_BLEND_DESC b{};
      auto &a = b.RenderTarget[0];
      a.BlendEnable = TRUE;
      a.RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
      a.SrcBlend = i == 2 ? D3D11_BLEND_DEST_COLOR : D3D11_BLEND_ONE;
      a.DestBlend = i == 1 ? D3D11_BLEND_ONE : D3D11_BLEND_INV_SRC_ALPHA;
      a.SrcBlendAlpha = D3D11_BLEND_ONE;
      a.DestBlendAlpha = D3D11_BLEND_INV_SRC_ALPHA;
      a.BlendOp = a.BlendOpAlpha = D3D11_BLEND_OP_ADD;
      check(device->CreateBlendState(&b, &blend[i]));
    }
  }
  void mesh(int i, float clip) {
    require(i >= 0 && size_t(i) < order.size());
    int ti = csmGetDrawableTextureIndices(model)[i],
        n = csmGetDrawableIndexCounts(model)[i];
    if (n <= 0 || ti < 0 || size_t(ti) >= textures.size())
      return;
    require(n <= 3000000);
    auto ix = csmGetDrawableIndices(model)[i];
    auto uv = csmGetDrawableVertexUvs(model)[i];
    auto pos = csmGetDrawableVertexPositions(model)[i];
    auto count = csmGetDrawableVertexCounts(model)[i];
    auto opacity = clip == 2 ? 1.f : csmGetDrawableOpacities(model)[i];
    points.resize(n);
    for (int j = 0; j < n; ++j) {
      const int k = ix[j];
      require(k < count);
      points[j] = {pos[k].X * sx, pos[k].Y * sy + dy,
                   uv[k].X,       1 - uv[k].Y,
                   opacity,       clip};
    }
    UINT bytes = UINT(n * sizeof(Point)), stride = sizeof(Point), offset = 0;
    if (bytes > capacity) {
      capacity = max(bytes, 65536u);
      D3D11_BUFFER_DESC desc{capacity,
                             D3D11_USAGE_DYNAMIC,
                             D3D11_BIND_VERTEX_BUFFER,
                             D3D11_CPU_ACCESS_WRITE,
                             0,
                             0};
      check(device->CreateBuffer(&desc, nullptr,
                                 buffer.ReleaseAndGetAddressOf()));
    }
    D3D11_MAPPED_SUBRESOURCE map{};
    check(context->Map(buffer.Get(), 0, D3D11_MAP_WRITE_DISCARD, 0, &map));
    memcpy(map.pData, points.data(), bytes);
    context->Unmap(buffer.Get(), 0);
    context->IASetVertexBuffers(0, 1, buffer.GetAddressOf(), &stride, &offset);
    ID3D11ShaderResourceView *views[] = {textures[ti].Get(),
                                         clip == 2 ? nullptr : stencil.Get()};
    context->PSSetShaderResources(0, 2, views);
    int mode = clip == 2 ? 0 : csmGetDrawableConstantFlags(model)[i] & 3;
    require(mode != 3);
    context->OMSetBlendState(blend[mode].Get(), nullptr, ~0u);
    context->Draw(n, 0);
  }
  Frame draw(const vector<float> &values, float visibility) {
    require(values.size() == size_t(csmGetParameterCount(model)) &&
            visibility >= 0 && visibility <= 1);
    copy(values.begin(), values.end(), csmGetParameterValues(model));
    csmResetDrawableDynamicFlags(model);
    csmUpdateModel(model);
    auto z = csmGetDrawableRenderOrders(model);
    sort(order.begin(), order.end(),
         [&](int a, int b) { return z[a] != z[b] ? z[a] < z[b] : a < b; });
    float clear[] = {0.12f, 0.18f, 0.26f, 1}, zero[4]{};
    if (background)
      context->CopyResource(color.Get(), background.Get());
    else
      context->ClearRenderTargetView(target.Get(), clear);
    previous.clear();
    context->OMSetRenderTargets(1, target.GetAddressOf(), nullptr);
    for (int i : order) {
      if (visibility == 0)
        break;
      if (!(csmGetDrawableDynamicFlags(model)[i] & 1))
        continue;
      auto n = csmGetDrawableMaskCounts(model)[i];
      auto src = csmGetDrawableMasks(model)[i];
      if (n > 0 && (previous.size() != size_t(n) ||
                    !equal(previous.begin(), previous.end(), src))) {
        ID3D11ShaderResourceView *none = nullptr;
        context->PSSetShaderResources(1, 1, &none);
        context->OMSetRenderTargets(1, coverage.GetAddressOf(), nullptr);
        context->ClearRenderTargetView(coverage.Get(), zero);
        previous.assign(src, src + n);
        for (int j : previous)
          mesh(j, 2);
        context->OMSetRenderTargets(1, target.GetAddressOf(), nullptr);
      }
      mesh(i,
           n == 0 ? 0 : (csmGetDrawableConstantFlags(model)[i] & 8 ? -1 : 1));
    }
    context->OMSetRenderTargets(0, nullptr, nullptr);
    context->CopyResource(staging.Get(), color.Get());
    Frame result(frameBytes);
    D3D11_MAPPED_SUBRESOURCE map{};
    check(context->Map(staging.Get(), 0, D3D11_MAP_READ, 0, &map));
    for (unsigned y = 0; y < height; ++y) {
      auto p = static_cast<BYTE *>(map.pData) + y * map.RowPitch;
      for (unsigned x = 0; x < width; ++x, p += 4) {
        int r = p[0], g = p[1], b = p[2];
        result[y * width + x] =
            BYTE(16 + ((66 * r + 129 * g + 25 * b + 128) >> 8));
        if (!((x | y) & 1)) {
          auto k = width * height + (y / 2) * width + x;
          result[k] = BYTE(128 + ((-38 * r - 74 * g + 112 * b + 128) >> 8));
          result[k + 1] = BYTE(128 + ((112 * r - 94 * g - 18 * b + 128) >> 8));
        }
      }
    }
    context->Unmap(staging.Get(), 0);
    if (standby.empty())
      standby = result;
    else if (visibility < 1) {
      int alpha = int(visibility * 256);
      for (size_t i = 0; i < result.size(); ++i)
        result[i] = BYTE((result[i] * alpha + standby[i] * (256 - alpha)) >> 8);
    }
    return result;
  }
  Frame standby;
};
} // namespace pc
