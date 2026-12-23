# PuriCamera for Windows 11 x64

C++20 の Win32 受信アプリと Media Foundation の仮想カメラソース。iPhone は build 39 以降の Windows 映像専用プロトコル v1 を使用します。現時点ではソースのみで、Windows 実機での動作は未確認です。

## 利用手順

1. インストーラーでアプリとカメラソースを登録します。USB 接続には Apple デバイスアプリの Apple Mobile Device Service と、iPhone 側での PC の信頼が必要です。LAN は同じ IPv4 サブネットの Ethernet または Wi-Fi を使用します。
2. iPhone の設定で「配信と接続」→「配信先」→「Windows」を選び、「Windowsとのペアリング」を開始します。PC 側も「ペアリング」を選び、同じ6桁の番号を確認して双方で承認します。USB が複数台ある場合は対象の1台だけを接続します。
3. 「接続と設定」で自動（USB優先）、USBのみ、同一LANのみを選びます。通話アプリでは PuriCamera を選択します。プレビューを閉じるとトレイに常駐します。終了と登録解除はトレイの右クリックから操作します。

鍵の保存場所は既存の Windows 試用版と共通の %LOCALAPPDATA%\PuriCamera\phone.dpapi です。Mac の登録は保持されます。以前の受信アプリは先に終了してください。自動接続先は1台です。

## コンパイル前の検査

x64 Native Tools Command Prompt、Visual Studio 2022 以降の C++ ツール、Windows SDK 10.0.22621 以降を想定しています。OpenSSL 3 の PSK 対応ヘッダー、nlohmann-json と pugixml を用意し、Windows ディレクトリで次を実行します。既存ヘッダーを使う場合はその include フォルダを渡します。

```bat
check-msvc.cmd out\vcpkg_installed\x64-windows-static\include
```

MSVC /Zs は翻訳単位を検査し、オブジェクトを生成しません。Mac からはリポジトリ直下で Scripts/check-windows を使用します。WIN_DEPS は llvm/bin、nlohmann/json.hpp、pugixml.hpp と pugiconfig.hpp、mfvirtualcamera.h を含むフォルダです。コンパイラは CXX_WINDOWS、Windows 用の構成済み OpenSSL include は OPENSSL_WINDOWS で指定できます。

## 配布版を作成する場合

vcpkg の x64-windows-static、CMake 3.25 以上と Inno Setup 6.3 以上を使います。OBS、Python、.NET は実行時に不要です。アプリ本体を一般ユーザーとして起動できるよう、管理者権限を必要とする COM 登録はインストーラーで行います。

```bat
cmake -S . -B out -A x64 -DCMAKE_TOOLCHAIN_FILE="%VCPKG_ROOT%/scripts/buildsystems/vcpkg.cmake" -DVCPKG_TARGET_TRIPLET=x64-windows-static
cmake --build out --config Release
cmake --install out --config Release --prefix stage
iscc install.iss
```

Windows 実機では初回登録、既存鍵の読込、USB の抜き差し、非使用時の pause、通話開始時の resume、切断後の黒画面、カメラ設定での列挙、終了とアンインストールを確認します。プレビューは Direct3D 11、カメラ出力は NV12 1280×720 30fps です。現在のカメラソースはローカルコンソールセッションを対象にしています。
