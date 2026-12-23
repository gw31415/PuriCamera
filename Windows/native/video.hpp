#pragma once
#include "media.hpp"
#include <mftransform.h>
#include <d3d11.h>
#include <sddl.h>
#include <deque>

namespace pc {
struct Decoder {
    ComPtr<IMFTransform> decoder;
    DWORD stride = width;
    LONGLONG pts = 0;
    void outputType() {
        for (DWORD n = 0;; n++) {
            ComPtr<IMFMediaType> t;
            check(decoder->GetOutputAvailableType(0, n, &t));
            GUID subtype{};
            check(t->GetGUID(MF_MT_SUBTYPE, &subtype));
            if (subtype != MFVideoFormat_NV12)
                continue;
            UINT32 w = 0, h = 0;
            check(MFGetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, &w, &h));
            if (w != width || h != height)
                throw MF_E_INVALIDMEDIATYPE;
            check(decoder->SetOutputType(0, t.Get(), 0));
            stride = MFGetAttributeUINT32(t.Get(), MF_MT_DEFAULT_STRIDE, width);
            if (stride < width || stride > 8192)
                throw MF_E_INVALIDMEDIATYPE;
            return;
        }
    }
    Decoder() {
        constexpr GUID cls = {
            0x62ce7e72, 0x4c71, 0x4d20, {0xb1, 0x5d, 0x45, 0x28, 0x31, 0xa8, 0x7d, 0x9d}};
        check(CoCreateInstance(cls, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&decoder)));
        ComPtr<IMFAttributes> attributes;
        if (SUCCEEDED(decoder->GetAttributes(&attributes)))
            attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
        ComPtr<IMFMediaType> t;
        check(MFCreateMediaType(&t));
        check(t->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
        check(t->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264));
        check(MFSetAttributeSize(t.Get(), MF_MT_FRAME_SIZE, width, height));
        check(MFSetAttributeRatio(t.Get(), MF_MT_FRAME_RATE, 30, 1));
        check(t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
        check(decoder->SetInputType(0, t.Get(), 0));
        outputType();
        check(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
        check(decoder->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0));
    }
    Frame decodeFrame(const Frame &input) {
        auto sample = sampleBuffer(DWORD(input.size()), 0, input.data());
        sample->SetSampleTime(pts);
        pts += 333333;
        sample->SetSampleDuration(333333);
        sample->SetUINT32(MFSampleExtension_CleanPoint, TRUE);
        check(decoder->ProcessInput(0, sample.Get(), 0));
        Frame result;
        for (int n = 0; n < 8; n++) {
            MFT_OUTPUT_STREAM_INFO info{};
            check(decoder->GetOutputStreamInfo(0, &info));
            ComPtr<IMFSample> out;
            if (!(info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES))
                out = sampleBuffer(std::max<DWORD>(info.cbSize, stride * height * 3 / 2),
                                   info.cbAlignment);
            MFT_OUTPUT_DATA_BUFFER b{};
            b.pSample = out.Get();
            DWORD status = 0;
            auto hr = decoder->ProcessOutput(0, 1, &b, &status);
            if (b.pEvents)
                b.pEvents->Release();
            if (!out && b.pSample)
                out.Attach(b.pSample);
            if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
                return result;
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
                outputType();
                continue;
            }
            check(hr);
            if (!out)
                throw E_FAIL;
            ComPtr<IMFMediaBuffer> buffer;
            check(out->ConvertToContiguousBuffer(&buffer));
            result.resize(frameBytes);
            ComPtr<IMF2DBuffer> two;
            if (SUCCEEDED(buffer.As(&two))) {
                check(two->ContiguousCopyTo(result.data(), frameBytes));
            } else {
                BYTE *p = nullptr;
                DWORD len = 0;
                check(buffer->Lock(&p, nullptr, &len));
                bool valid = len >= stride * height * 3 / 2;
                if (valid)
                    for (unsigned y = 0; y < height * 3 / 2; y++)
                        memcpy(result.data() + width * y, p + stride * y, width);
                buffer->Unlock();
                if (!valid)
                    throw E_FAIL;
            }
        }
        return result;
    }
};

struct Output {
    std::mutex lock;
    Frame image, backdrop;
    const Frame *source = nullptr;
    void setBackground(const Frame *frame) {
        std::lock_guard guard(lock);
        if(!frame) { backdrop.clear(); source=nullptr; }
        else if(frame!=source) { backdrop=*frame; source=frame; }
    }
    ULONGLONG last = 0;
    std::atomic<ULONGLONG> demand{0};
    void clear() {
        std::lock_guard guard(lock);
        last = 0;
        image.clear();
    }
    void publish(const Frame &data) {
        std::lock_guard guard(lock);
        image = data;
        last = GetTickCount64();
    }
    Frame read() {
        std::lock_guard guard(lock);
        if (!last || GetTickCount64() - last >= 3000)
            return backdrop.empty()?blank():backdrop;
        return image;
    }
    void serve(std::stop_token stop) {
        DWORD session = 0;
        ProcessIdToSessionId(GetCurrentProcessId(), &session);
        auto name = pipeName(session);
        PSECURITY_DESCRIPTOR sd = nullptr;
        if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
                L"D:P(A;;GA;;;OW)(A;;0x0012008B;;;LS)(A;;0x0012008B;;;SY)", SDDL_REVISION_1, &sd,
                nullptr))
            return;
        SECURITY_ATTRIBUTES security{sizeof(SECURITY_ATTRIBUTES), sd, FALSE};
        Handle pipe(CreateNamedPipeW(
            name.c_str(), PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
            PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_REJECT_REMOTE_CLIENTS, 1, frameBytes, 0,
            50, &security));
        LocalFree(sd);
        if (pipe.value == INVALID_HANDLE_VALUE)
            return;
        Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
        while (!stop.stop_requested()) {
            OVERLAPPED ov{};
            ov.hEvent = event.value;
            ResetEvent(event.value);
            BOOL connected = ConnectNamedPipe(pipe.value, &ov);
            if (!connected && GetLastError() != ERROR_PIPE_CONNECTED &&
                !finishIO(pipe.value, ov, connected, 0, 250))
                continue;
            demand = GetTickCount64();
            auto data = read();
            ResetEvent(event.value);
            ov = {};
            ov.hEvent = event.value;
            if (finishIO(pipe.value, ov, WriteFile(pipe.value, data.data(), frameBytes, nullptr, &ov),
                         frameBytes, 120)) {
                // Bound the wait even when a camera consumer exits mid-frame.
                ResetEvent(event.value);
                ov = {};
                ov.hEvent = event.value;
                BYTE received = 0;
                finishIO(pipe.value, ov, ReadFile(pipe.value, &received, 1, nullptr, &ov), 1, 120);
            }
            DisconnectNamedPipe(pipe.value);
        }
    }
};

struct Preview {
    ComPtr<IDXGISwapChain> swap;
    ComPtr<ID3D11DeviceContext> context;
    ComPtr<ID3D11Texture2D> target;
    std::vector<UINT32> rgb;
    void open(HWND hwnd) {
        DXGI_SWAP_CHAIN_DESC desc{};
        desc.BufferCount = 2;
        desc.BufferDesc.Width = width;
        desc.BufferDesc.Height = height;
        desc.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        desc.SampleDesc.Count = 1;
        desc.OutputWindow = hwnd;
        desc.Windowed = TRUE;
        ComPtr<ID3D11Device> device;
        HRESULT hr = E_FAIL;
        for (auto driver : {D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP}) {
            hr = D3D11CreateDeviceAndSwapChain(nullptr, driver, nullptr, 0, nullptr, 0,
                                               D3D11_SDK_VERSION, &desc, &swap, &device, nullptr,
                                               &context);
            if (SUCCEEDED(hr))
                break;
        }
        check(hr);
        check(swap->GetBuffer(0, IID_PPV_ARGS(&target)));
        rgb.resize(width * height);
    }
    void draw(const Frame &image) {
        if (!target)
            return;
        auto limit = [](int v) { return std::clamp(v >> 8, 0, 255); };
        for (unsigned y = 0; y < height; y++)
            for (unsigned x = 0; x < width; x++) {
                auto i = y * width + x, k = width * height + (y / 2) * width + (x & ~1u);
                int l = 298 * (image[i] - 16) + 128, u = image[k] - 128, v = image[k + 1] - 128;
                rgb[i] = 0xff000000u | (limit(l + 409 * v) << 16) |
                         (limit(l - 100 * u - 208 * v) << 8) | limit(l + 516 * u);
            }
        context->UpdateSubresource(target.Get(), 0, nullptr, rgb.data(), width * 4, 0);
        swap->Present(0, 0);
    }
};
} // namespace pc
