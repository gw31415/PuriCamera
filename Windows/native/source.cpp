#include "media.hpp"
#include <condition_variable>
#include <deque>

namespace {
constexpr GUID streamIID = {
    0xc5bc37d6, 0x75c7, 0x46a1, {0xa1, 0x32, 0x81, 0xb5, 0xf7, 0x23, 0xc2, 0x0f}};
constexpr GUID allocatorIID = {
    0xda62b958, 0x3a38, 0x4a97, {0xbd, 0x27, 0x14, 0x9c, 0x64, 0x0c, 0x07, 0x71}};
constexpr GUID streamID = {0x11bd5120, 0xd124, 0x446b, {0x88, 0xe6, 0x17, 6, 2, 0x57, 0xff, 0xf9}};
constexpr GUID category = {0x2939e7b8, 0xa62e, 0x4579, {0xb6, 0x74, 0xd4, 7, 0x3d, 0xfa, 0xbb, 0xba}};
constexpr GUID capture = {0xfb6c4281, 0x0353, 0x11d1, {0x90, 0x5f, 0, 0, 0xc0, 0xcc, 0x16, 0xba}};
constexpr GUID shared = {0x1cb378e9, 0xb279, 0x41d4, {0xaf, 0x97, 0x34, 0xa2, 0x43, 0xe6, 0x83, 0x20}};
constexpr GUID color = {0x17145fd1, 0x1b2b, 0x423c, {0x80, 1, 0x2b, 0x68, 0x33, 0xed, 0x35, 0x88}};
std::atomic<long> objects = 0;
struct Counted {
    std::atomic<ULONG> refs{1};
    Counted() {
        ++objects;
    }
    virtual ~Counted() {
        --objects;
    }
};
#define REFS                                                                                           \
    ULONG STDMETHODCALLTYPE AddRef() override {                                                        \
        return ++refs;                                                                                 \
    }                                                                                                  \
    ULONG STDMETHODCALLTYPE Release() override {                                                       \
        auto n = --refs;                                                                               \
        if (!n)                                                                                        \
            delete this;                                                                               \
        return n;                                                                                      \
    }
#define TRY_COM                                                                                        \
    catch (HRESULT hr) {                                                                               \
        return hr;                                                                                     \
    }                                                                                                  \
    catch (...) {                                                                                      \
        return E_OUTOFMEMORY;                                                                          \
    }
template <class Interface> struct Events : Interface, Counted {
    ComPtr<IMFMediaEventQueue> events;
    Events() {
        check(MFCreateEventQueue(&events));
    }
    STDMETHODIMP GetEvent(DWORD flags, IMFMediaEvent **e) override {
        return events->GetEvent(flags, e);
    }
    STDMETHODIMP BeginGetEvent(IMFAsyncCallback *cb, IUnknown *state) override {
        return events->BeginGetEvent(cb, state);
    }
    STDMETHODIMP EndGetEvent(IMFAsyncResult *r, IMFMediaEvent **e) override {
        return events->EndGetEvent(r, e);
    }
    STDMETHODIMP QueueEvent(MediaEventType t, REFGUID g, HRESULT r, const PROPVARIANT *v) override {
        return events->QueueEventParamVar(t, g, r, v);
    }
    HRESULT notify(MediaEventType t, const PROPVARIANT *v = nullptr) {
        return QueueEvent(t, GUID_NULL, S_OK, v);
    }
};
// Media Foundation ABI declarations for toolchains missing the Windows 11 interfaces.
struct Stream2 : IMFMediaStream {
    virtual HRESULT STDMETHODCALLTYPE SetStreamState(MF_STREAM_STATE) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetStreamState(MF_STREAM_STATE *) = 0;
};
struct AllocatorControl : IUnknown {
    virtual HRESULT STDMETHODCALLTYPE SetDefaultAllocator(DWORD, IUnknown *) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetAllocatorUsage(DWORD, DWORD *, DWORD *) = 0;
};

Frame acquire() {
    auto name = pipeName(WTSGetActiveConsoleSessionId());
    Handle pipe(CreateFileW(name.c_str(), GENERIC_READ | FILE_WRITE_DATA, 0, nullptr, OPEN_EXISTING,
                            FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION,
                            nullptr));
    if (pipe.value == INVALID_HANDLE_VALUE)
        return blank();
    Frame frame(frameBytes);
    Handle event(CreateEventW(nullptr, TRUE, FALSE, nullptr));
    OVERLAPPED ov{};
    ov.hEvent = event.value;
    if (!event.value ||
        !finishIO(pipe.value, ov, ReadFile(pipe.value, frame.data(), frameBytes, nullptr, &ov),
                  frameBytes, 60))
        return blank();
    ResetEvent(event.value);
    ov = {};
    ov.hEvent = event.value;
    BYTE received = 1;
    finishIO(pipe.value, ov, WriteFile(pipe.value, &received, 1, nullptr, &ov), 1, 30);
    return frame;
}
struct Stream final : Events<Stream2> {
    std::mutex lock;
    std::condition_variable cv;
    ComPtr<IMFMediaSource> parent;
    ComPtr<IMFStreamDescriptor> descriptor;
    ComPtr<IMFAttributes> attributes;
    std::deque<ComPtr<IUnknown>> requests;
    MF_STREAM_STATE state = MF_STREAM_STATE_STOPPED;
    bool closed = false;
    unsigned generation = 0;
    std::thread worker;
    REFS STDMETHODIMP QueryInterface(REFIID iid, void **p) override {
        if (!p)
            return E_POINTER;
        *p = nullptr;
        if (iid != IID_IUnknown && iid != __uuidof(IMFMediaEventGenerator) &&
            iid != __uuidof(IMFMediaStream) && iid != streamIID)
            return E_NOINTERFACE;
        *p = static_cast<Stream2 *>(this);
        AddRef();
        return S_OK;
    }
    Stream() {
        auto type = formatNV12();
        auto raw = type.Get();
        check(MFCreateStreamDescriptor(0, 1, &raw, &descriptor));
        ComPtr<IMFMediaTypeHandler> handler;
        check(descriptor->GetMediaTypeHandler(&handler));
        check(handler->SetCurrentMediaType(type.Get()));
        check(MFCreateAttributes(&attributes, 4));
        check(attributes->SetUINT32(streamID, 0));
        check(attributes->SetGUID(category, capture));
        check(attributes->SetUINT32(shared, TRUE));
        check(attributes->SetUINT32(color, 1));
        check(attributes->CopyAllItems(descriptor.Get()));
        worker = std::thread([this] { pump(); });
    }
    ~Stream() {
        shutdown();
    }
    void shutdown() {
        {
            std::lock_guard hold(lock);
            if (closed)
                return;
            closed = true;
            parent.Reset();
            requests.clear();
        }
        cv.notify_one();
        if (worker.joinable())
            worker.join();
        events->Shutdown();
    }
    STDMETHODIMP GetMediaSource(IMFMediaSource **p) override {
        std::lock_guard hold(lock);
        return closed ? MF_E_SHUTDOWN : parent.CopyTo(p);
    }
    STDMETHODIMP GetStreamDescriptor(IMFStreamDescriptor **p) override {
        return descriptor.CopyTo(p);
    }
    STDMETHODIMP SetStreamState(MF_STREAM_STATE s) override {
        std::lock_guard hold(lock);
        if (closed)
            return MF_E_SHUTDOWN;
        if (s != state) {
            state = s;
            ++generation;
            requests.clear();
            cv.notify_one();
        }
        return S_OK;
    }
    STDMETHODIMP GetStreamState(MF_STREAM_STATE *p) override {
        std::lock_guard hold(lock);
        if (!p)
            return E_POINTER;
        *p = state;
        return closed ? MF_E_SHUTDOWN : S_OK;
    }
    STDMETHODIMP RequestSample(IUnknown *token) override try {
        std::lock_guard hold(lock);
        if (closed)
            return MF_E_SHUTDOWN;
        if (state != MF_STREAM_STATE_RUNNING || requests.size() >= 32)
            return MF_E_INVALIDREQUEST;
        requests.emplace_back(token);
        cv.notify_one();
        return S_OK;
    }
    TRY_COM
    void pump() {
        auto hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        auto next = std::chrono::steady_clock::now();
        std::unique_lock hold(lock);
        while (!closed) {
            cv.wait(hold, [&] { return closed || !requests.empty(); });
            if (closed)
                break;
            if (cv.wait_until(hold, next, [&] { return closed || requests.empty(); }))
                continue;
            auto token = requests.front();
            requests.pop_front();
            auto epoch = generation;
            hold.unlock();
            try {
                next =
                    std::max(next, std::chrono::steady_clock::now()) + std::chrono::microseconds(33333);
                auto data = acquire();
                auto sample = sampleBuffer(frameBytes, 0, data.data());
                check(sample->SetSampleTime(MFGetSystemTime()));
                check(sample->SetSampleDuration(333333));
                if (token)
                    check(sample->SetUnknown(MFSampleExtension_Token, token.Get()));
                hold.lock();
                if (!closed && epoch == generation)
                    events->QueueEventParamUnk(MEMediaSample, GUID_NULL, S_OK, sample.Get());
            } catch (...) {
                if (!hold.owns_lock())
                    hold.lock();
                if (!closed)
                    QueueEvent(MEError, GUID_NULL, E_FAIL, nullptr);
            }
        }
        hold.unlock();
        if (SUCCEEDED(hr))
            CoUninitialize();
    }
};

struct Source final : Events<IMFMediaSourceEx>, AllocatorControl {
    ComPtr<Stream> stream;
    ComPtr<IMFPresentationDescriptor> presentation;
    ComPtr<IMFAttributes> attrs;
    std::mutex lock;
    bool closed = false, announced = false;
    REFS explicit Source(IMFAttributes *activation) {
        check(MFCreateAttributes(&attrs, 8));
        check(activation->CopyAllItems(attrs.Get()));
        check(attrs->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                             MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID));
        stream.Attach(new Stream);
        auto desc = stream->descriptor.Get();
        check(MFCreatePresentationDescriptor(1, &desc, &presentation));
        check(presentation->SelectStream(0));
    }
    STDMETHODIMP QueryInterface(REFIID iid, void **p) override {
        if (!p)
            return E_POINTER;
        if (iid == IID_IUnknown || iid == __uuidof(IMFMediaEventGenerator) ||
            iid == __uuidof(IMFMediaSource) || iid == __uuidof(IMFMediaSourceEx))
            *p = static_cast<IMFMediaSourceEx *>(this);
        else if (iid == allocatorIID)
            *p = static_cast<AllocatorControl *>(this);
        else {
            *p = nullptr;
            return E_NOINTERFACE;
        }
        AddRef();
        return S_OK;
    }
    STDMETHODIMP GetCharacteristics(DWORD *p) override {
        if (!p)
            return E_POINTER;
        *p = MFMEDIASOURCE_IS_LIVE;
        return S_OK;
    }
    STDMETHODIMP CreatePresentationDescriptor(IMFPresentationDescriptor **p) override {
        return presentation->Clone(p);
    }
    STDMETHODIMP Start(IMFPresentationDescriptor *pd, const GUID *fmt, const PROPVARIANT *pos) override
        try {
        std::lock_guard hold(lock);
        if (closed)
            return MF_E_SHUTDOWN;
        if (!pd || !pos)
            return E_POINTER;
        if (fmt && *fmt != GUID_NULL)
            return MF_E_UNSUPPORTED_TIME_FORMAT;
        BOOL selected = FALSE;
        ComPtr<IMFStreamDescriptor> desc;
        check(pd->GetStreamDescriptorByIndex(0, &selected, &desc));
        if (!selected)
            return MF_E_INVALIDREQUEST;
        {
            std::lock_guard streamLock(stream->lock);
            stream->parent = static_cast<IMFMediaSource *>(this);
        }
        check(stream->SetStreamState(MF_STREAM_STATE_RUNNING));
        check(events->QueueEventParamUnk(announced ? MEUpdatedStream : MENewStream, GUID_NULL, S_OK,
                                         static_cast<IMFMediaStream *>(stream.Get())));
        announced = true;
        PROPVARIANT start{};
        start.vt = VT_I8;
        start.hVal.QuadPart = MFGetSystemTime();
        check(stream->notify(MEStreamStarted, &start));
        return notify(MESourceStarted, &start);
    }
    TRY_COM
    STDMETHODIMP Stop() override {
        std::lock_guard hold(lock);
        if (closed)
            return MF_E_SHUTDOWN;
        stream->SetStreamState(MF_STREAM_STATE_STOPPED);
        stream->notify(MEStreamStopped);
        return notify(MESourceStopped);
    }
    STDMETHODIMP Pause() override {
        return MF_E_INVALID_STATE_TRANSITION;
    }
    STDMETHODIMP Shutdown() override {
        {
            std::lock_guard hold(lock);
            if (closed)
                return MF_E_SHUTDOWN;
            closed = true;
        }
        stream->shutdown();
        return events->Shutdown();
    }
    STDMETHODIMP GetSourceAttributes(IMFAttributes **p) override {
        return attrs.CopyTo(p);
    }
    STDMETHODIMP GetStreamAttributes(DWORD id, IMFAttributes **p) override {
        return id ? MF_E_INVALIDSTREAMNUMBER : stream->attributes.CopyTo(p);
    }
    STDMETHODIMP SetD3DManager(IUnknown *) override {
        return S_OK;
    }
    STDMETHODIMP SetDefaultAllocator(DWORD, IUnknown *) override {
        return E_NOTIMPL;
    }
    STDMETHODIMP GetAllocatorUsage(DWORD id, DWORD *in, DWORD *usage) override {
        if (!in || !usage)
            return E_POINTER;
        if (id)
            return MF_E_INVALIDSTREAMNUMBER;
        *in = 0;
        *usage = 1;
        return S_OK;
    }
};

struct Activation final : IMFActivate, Counted {
    ComPtr<IMFAttributes> attrs;
    ComPtr<Source> active;
    std::mutex lock;
    Activation() {
        check(MFCreateAttributes(&attrs, 8));
    }
    REFS STDMETHODIMP QueryInterface(REFIID iid, void **p) override {
        if (!p)
            return E_POINTER;
        *p = nullptr;
        if (iid != IID_IUnknown && iid != __uuidof(IMFActivate) && iid != __uuidof(IMFAttributes))
            return E_NOINTERFACE;
        *p = static_cast<IMFActivate *>(this);
        AddRef();
        return S_OK;
    }
#include "attributes.inc"
    STDMETHODIMP ActivateObject(REFIID iid, void **p) override try {
        std::lock_guard hold(lock);
        if (!active)
            active.Attach(new Source(attrs.Get()));
        return active->QueryInterface(iid, p);
    }
    TRY_COM
    STDMETHODIMP ShutdownObject() override {
        std::lock_guard hold(lock);
        if (active)
            active->Shutdown();
        active.Reset();
        return S_OK;
    }
    STDMETHODIMP DetachObject() override {
        std::lock_guard hold(lock);
        active.Reset();
        return S_OK;
    }
};
struct Factory final : IClassFactory, Counted {
    REFS STDMETHODIMP QueryInterface(REFIID iid, void **p) override {
        if (!p)
            return E_POINTER;
        *p = nullptr;
        if (iid != IID_IUnknown && iid != IID_IClassFactory)
            return E_NOINTERFACE;
        *p = static_cast<IClassFactory *>(this);
        AddRef();
        return S_OK;
    }
    STDMETHODIMP CreateInstance(IUnknown *outer, REFIID iid, void **p) override try {
        if (outer)
            return CLASS_E_NOAGGREGATION;
        auto a = new Activation;
        auto hr = a->QueryInterface(iid, p);
        a->Release();
        return hr;
    }
    TRY_COM
    STDMETHODIMP LockServer(BOOL on) override {
        objects += on ? 1 : -1;
        return S_OK;
    }
};
} // namespace
STDAPI DllCanUnloadNow() {
    return objects ? S_FALSE : S_OK;
}
STDAPI DllGetClassObject(REFCLSID cls, REFIID iid, void **p) try {
    if (cls != cameraClass)
        return CLASS_E_CLASSNOTAVAILABLE;
    auto f = new Factory;
    auto hr = f->QueryInterface(iid, p);
    f->Release();
    return hr;
}
TRY_COM
