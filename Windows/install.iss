#ifndef AppSemVer
  #define AppSemVer "0.2.0"
#endif
[Setup]
AppId=PuriCamera.Native
AppName=PuriCamera
AppVersion={#AppSemVer}
VersionInfoVersion={#AppSemVer}.0
OutputDir=Output
DefaultDirName={autopf}\PuriCamera
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=admin
MinVersion=10.0.22000
OutputBaseFilename=PuriCameraSetup
Compression=lzma2
UninstallDisplayIcon={app}\PuriCamera.exe
[Files]
Source: "stage\PuriCamera.exe"; DestDir: "{app}"
Source: "stage\PuriCameraSource.dll"; DestDir: "{app}"; Flags: restartreplace uninsrestartdelete
Source: "stage\licenses\*.txt"; DestDir: "{app}\licenses"
[Registry]
Root: HKLM64; Subkey: "SOFTWARE\Classes\CLSID\{{166F4346-473E-40A8-9B71-EA78D8DE14F3}"; ValueType: string; ValueData: "PuriCamera Source"; Flags: uninsdeletekey
Root: HKLM64; Subkey: "SOFTWARE\Classes\CLSID\{{166F4346-473E-40A8-9B71-EA78D8DE14F3}\InprocServer32"; ValueType: string; ValueData: "{app}\PuriCameraSource.dll"
Root: HKLM64; Subkey: "SOFTWARE\Classes\CLSID\{{166F4346-473E-40A8-9B71-EA78D8DE14F3}\InprocServer32"; ValueType: string; ValueName: "ThreadingModel"; ValueData: "Both"
[Icons]
Name: "{autoprograms}\PuriCamera"; Filename: "{app}\PuriCamera.exe"
