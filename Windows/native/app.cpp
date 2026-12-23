#include "receiver.hpp"
#include <shellapi.h>
#include <mfvirtualcamera.h>

namespace pc {
Controller controller;
Preview preview;
NOTIFYICONDATAW icon{};
constexpr UINT trayEvent = WM_APP + 1, refresh = WM_APP + 2;
enum Item { Show = 10, Enroll, Auto, Usb, Lan, Toggle, Rescan, Remove, Quit, PhoneGuide, RenderAuto, RenderPhone, Normal, Fast, Detail, Save };
void toggle(HWND w, bool show) {
    controller.preview = show;
    ShowWindow(w, show ? SW_RESTORE : SW_HIDE);
    if (show)
        SetForegroundWindow(w);
}
void update(HWND w) {
    std::lock_guard guard(controller.statusLock);
    auto text = L"PuriCamera  |  " + controller.status;
    SetWindowTextW(w, text.c_str());
    wcsncpy_s(icon.szTip, text.c_str(), _TRUNCATE);
    Shell_NotifyIconW(NIM_MODIFY, &icon);
}
HMENU controls(bool tray) {
    auto m = CreatePopupMenu();
    if (tray)
        AppendMenuW(m, MF_STRING, Show,
                    controller.preview ? L"プレビューを閉じる" : L"プレビューを開く");
    AppendMenuW(m, MF_STRING, Enroll, L"iPhoneをペアリング…");
    AppendMenuW(m, MF_STRING, PhoneGuide, L"iPhone版の入れ方…");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING | MF_DISABLED, 0, controller.nativeActive ? L"描画する端末：Windows" : L"描画する端末：iPhone（自動）");
    AppendMenuW(m, MF_STRING, RenderAuto, L"自動（許可済みならPC優先）");
    AppendMenuW(m, MF_STRING, RenderPhone, L"iPhoneで描画");
    CheckMenuRadioItem(m,RenderAuto,RenderPhone,controller.phoneOnly?RenderPhone:RenderAuto,MF_BYCOMMAND);
    auto quality=CreatePopupMenu();
    AppendMenuW(quality,MF_STRING,Normal,L"自動");
    AppendMenuW(quality,MF_STRING,Fast,L"低遅延優先");
    AppendMenuW(quality,MF_STRING,Detail,L"画質優先");
    AppendMenuW(quality,MF_STRING,Save,L"省電力優先");
    CheckMenuRadioItem(quality,Normal,Save,Normal+controller.quality.load(),MF_BYCOMMAND);
    AppendMenuW(m,MF_POPUP,reinterpret_cast<UINT_PTR>(quality),L"動作品質");
    AppendMenuW(m, MF_STRING, Auto, L"接続方法：自動（USB優先）");
    AppendMenuW(m, MF_STRING, Usb, L"USBのみ");
    AppendMenuW(m, MF_STRING, Lan, L"同一LANのみ");
    CheckMenuRadioItem(m, Auto, Lan, Auto + controller.mode.load(), MF_BYCOMMAND);
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, Toggle, controller.enabled ? L"接続を停止" : L"接続を再開");
    AppendMenuW(m, MF_STRING, Rescan, L"再試行");
    AppendMenuW(m, MF_STRING, Remove, L"登録を解除…");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, Quit, L"終了");
    return m;
}
void refreshMenu(HWND w) {
    auto m = CreateMenu();
    AppendMenuW(m, MF_POPUP, reinterpret_cast<UINT_PTR>(controls(false)), L"接続と設定");
    AppendMenuW(m, MF_STRING, Enroll, L"ペアリング");
    auto old = GetMenu(w);
    SetMenu(w, m);
    if (old)
        DestroyMenu(old);
}
LRESULT CALLBACK windowProc(HWND w, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
    case WM_CLOSE:
        toggle(w, false);
        return 0;
    case WM_DESTROY:
        PostQuitMessage(0);
        return 0;
    case WM_SIZE:
        controller.preview = wp != SIZE_MINIMIZED && IsWindowVisible(w);
        return 0;
    case WM_TIMER:
        if (controller.preview && !IsIconic(w))
            preview.draw(controller.output.read());
        return 0;
    case refresh:
        update(w);
        return 0;
    case trayEvent:
        if (lp == WM_LBUTTONUP)
            toggle(w, !controller.preview);
        if (lp == WM_RBUTTONUP) {
            POINT p;
            GetCursorPos(&p);
            SetForegroundWindow(w);
            auto menu = controls(true);
            auto item = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, p.x, p.y, 0, w, nullptr);
            DestroyMenu(menu);
            if (item)
                PostMessageW(w, WM_COMMAND, item, 0);
        }
        return 0;
    case WM_COMMAND:
        switch (LOWORD(wp)) {
        case Show:
            toggle(w, !controller.preview);
            break;
        case PhoneGuide:
            ShellExecuteW(w, L"open", L"https://github.com/gw31415/PuriCamera/blob/main/docs/development.md",
                          nullptr, nullptr, SW_SHOWNORMAL);
            break;
        case Enroll:
            controller.enabled = true;
            controller.command = Pair;
            break;
        case RenderAuto:
        case RenderPhone:
            controller.phoneOnly=LOWORD(wp)==RenderPhone;
            controller.command=Retry;
            break;
        case Normal:
        case Fast:
        case Detail:
        case Save:
            controller.quality=LOWORD(wp)-Normal;
            controller.command=Retry;
            break;
        case Auto:
        case Usb:
        case Lan:
            controller.mode = LOWORD(wp) - Auto;
            break;
        case Toggle:
            controller.enabled = !controller.enabled;
            break;
        case Rescan:
            controller.enabled = true;
            controller.command = Retry;
            break;
        case Remove:
            if (MessageBoxW(w, L"このPCでiPhoneの登録を解除しますか？", L"PuriCamera",
                            MB_YESNO | MB_DEFBUTTON2) == IDYES)
                controller.command = Forget;
            break;
        case Quit:
            DestroyWindow(w);
            return 0;
        }
        refreshMenu(w);
        return 0;
    }
    return DefWindowProcW(w, msg, wp, lp);
}

int run(HINSTANCE instance) {
    auto &discovery = Discovery::state();
    WNDCLASSW wc{};
    wc.hInstance = instance;
    wc.lpfnWndProc = windowProc;
    wc.lpszClassName = L"PuriCamera.Native";
    wc.hCursor = LoadCursor(nullptr, IDC_ARROW);
    wc.hIcon = LoadIcon(nullptr, IDI_APPLICATION);
    require(RegisterClassW(&wc) != 0);
    HWND w = CreateWindowW(wc.lpszClassName, L"PuriCamera", WS_OVERLAPPEDWINDOW, CW_USEDEFAULT,
                           CW_USEDEFAULT, 660, 428, nullptr, nullptr, instance, nullptr);
    require(w);
    controller.window = w;
    refreshMenu(w);
    preview.open(w);
    icon.cbSize = sizeof(icon);
    icon.hWnd = w;
    icon.uID = 1;
    icon.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    icon.hIcon = wc.hIcon;
    icon.uCallbackMessage = trayEvent;
    require(Shell_NotifyIconW(NIM_ADD, &icon));
    std::jthread pipe([](std::stop_token stop) { controller.output.serve(stop); });
    ComPtr<IMFVirtualCamera> camera;
    auto hr = MFCreateVirtualCamera(MFVirtualCameraType_SoftwareCameraSource,
                                    MFVirtualCameraLifetime_Session, MFVirtualCameraAccess_CurrentUser,
                                    L"PuriCamera", sourceID, nullptr, 0, &camera);
    if (SUCCEEDED(hr))
        hr = camera->Start(nullptr);
    if (FAILED(hr)) {
        wchar_t text[180];
        swprintf_s(text,
                   L"仮想カメラを開始できません（0x%"
                   L"08lX）。DLLの登録とカメラ権限を確認してください。プレビューは利用できます。",
                   ULONG(hr));
        MessageBoxW(w, text, L"PuriCamera", MB_ICONWARNING);
    }
    discovery.start();
    std::jthread usb([&](std::stop_token stop) {
        auto renewAt = Clock::now() + 60s;
        while (!stop.stop_requested()) {
            if (Clock::now() >= renewAt) {
                discovery.renew();
                renewAt = Clock::now() + 60s;
            }
            vector<Endpoint> results;
            try {
                results = devices(0);
            } catch (...) {
            }
            {
                lock_guard guard(discovery.lock);
                discovery.usb = std::move(results);
            }
            this_thread::sleep_for(600ms);
        }
    });
    std::jthread worker([](std::stop_token stop) { controller.run(stop); });
    toggle(w, true);
    SetTimer(w, 1, 33, nullptr);
    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    worker.request_stop();
    usb.request_stop();
    pipe.request_stop();
    DnsServiceBrowseCancel(&discovery.cancel);
    Shell_NotifyIconW(NIM_DELETE, &icon);
    if (camera) {
        camera->Stop();
        camera->Shutdown();
    }
    return 0;
}
} // namespace pc
int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int) {
    Handle singleton(CreateMutexW(nullptr, FALSE, L"Local\\PuriCamera.Receiver"));
    if (!singleton.value || GetLastError() == ERROR_ALREADY_EXISTS)
        return 0;
    SetProcessDPIAware();
    WSADATA wsa{};
    if (WSAStartup(MAKEWORD(2, 2), &wsa))
        return 1;
    if (FAILED(CoInitializeEx(nullptr, COINIT_MULTITHREADED)))
        return 1;
    if (FAILED(MFStartup(MF_VERSION)))
        return 1;
    int result = 1;
    try {
        result = pc::run(instance);
    } catch (...) {
        MessageBoxW(nullptr, L"初期化に失敗しました。Windows 11とMedia Foundationを確認してください。",
                    L"PuriCamera", MB_ICONERROR);
    }
    MFShutdown();
    CoUninitialize();
    WSACleanup();
    return result;
}
