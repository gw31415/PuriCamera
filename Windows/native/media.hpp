#pragma once
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <wrl/client.h>
#include <atomic>
#include <mutex>
#include <vector>
#include <string>
#include <thread>
#include <chrono>
#include <algorithm>
#include <stdexcept>
using Microsoft::WRL::ComPtr;
using Frame = std::vector<BYTE>;
constexpr unsigned width = 1280, height = 720, frameBytes = width * height * 3 / 2;
constexpr wchar_t sourceID[] = L"{166F4346-473E-40A8-9B71-EA78D8DE14F3}";
constexpr GUID cameraClass = {
    0x166f4346, 0x473e, 0x40a8, {0x9b, 0x71, 0xea, 0x78, 0xd8, 0xde, 0x14, 0xf3}};
inline std::wstring pipeName(DWORD session) {
    return L"\\\\.\\pipe\\PuriCamera-1-" + std::to_wstring(session);
}
inline Frame blank() {
    Frame image(frameBytes, 128);
    std::fill_n(image.data(), width * height, 16);
    return image;
}
inline void check(HRESULT hr) {
    if (FAILED(hr))
        throw hr;
}
inline ComPtr<IMFMediaType> formatNV12() {
    ComPtr<IMFMediaType> type;
    check(MFCreateMediaType(&type));
    check(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
    check(type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12));
    check(MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, width, height));
    check(MFSetAttributeRatio(type.Get(), MF_MT_FRAME_RATE, 30, 1));
    check(MFSetAttributeRatio(type.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1));
    check(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
    check(type->SetUINT32(MF_MT_FIXED_SIZE_SAMPLES, TRUE));
    check(type->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE));
    check(type->SetUINT32(MF_MT_DEFAULT_STRIDE, width));
    check(type->SetUINT32(MF_MT_SAMPLE_SIZE, frameBytes));
    return type;
}
inline ComPtr<IMFSample> sampleBuffer(DWORD size, DWORD alignment = 0, const BYTE *data = nullptr) {
    ComPtr<IMFSample> sample;
    ComPtr<IMFMediaBuffer> buffer;
    check(MFCreateSample(&sample));
    check(MFCreateAlignedMemoryBuffer(size, alignment, &buffer));
    if (data) {
        BYTE *p = nullptr;
        check(buffer->Lock(&p, nullptr, nullptr));
        memcpy(p, data, size);
        check(buffer->Unlock());
        check(buffer->SetCurrentLength(size));
    }
    check(sample->AddBuffer(buffer.Get()));
    return sample;
}
struct Handle {
    HANDLE value;
    explicit Handle(HANDLE h) : value(h) {}
    Handle(const Handle &) = delete;
    ~Handle() {
        if (value && value != INVALID_HANDLE_VALUE)
            CloseHandle(value);
    }
};
// A stalled receiver must never block a Frame Server thread indefinitely.
inline bool finishIO(HANDLE h, OVERLAPPED &ov, BOOL started, DWORD expected, DWORD timeout) {
    if (!started && GetLastError() != ERROR_IO_PENDING)
        return false;
    DWORD done = 0;
    if (!started && WaitForSingleObject(ov.hEvent, timeout) != WAIT_OBJECT_0) {
        CancelIoEx(h, &ov);
        GetOverlappedResult(h, &ov, &done, TRUE);
        return false;
    }
    return GetOverlappedResult(h, &ov, &done, FALSE) && done == expected;
}
