#pragma once
#include "wire.hpp"
#include <wincrypt.h>
#include <windns.h>
#include <iphlpapi.h>
#include <shlobj.h>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <map>
#include <pugixml.hpp>
namespace pc {
using Clock = chrono::steady_clock;
using namespace std::chrono_literals;

inline filesystem::path keyFile() {
    PWSTR path = nullptr;
    require(SUCCEEDED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &path)));
    filesystem::path folder = path;
    CoTaskMemFree(path);
    return folder / L"PuriCamera" / L"phone.dpapi";
}
inline Bytes protect(Bytes data, bool store) {
    DATA_BLOB in{DWORD(data.size()), data.data()}, out{};
    BOOL ok = store ? CryptProtectData(&in, L"PuriCamera", nullptr, nullptr, nullptr,
                                       CRYPTPROTECT_UI_FORBIDDEN, &out)
                    : CryptUnprotectData(&in, nullptr, nullptr, nullptr, nullptr,
                                         CRYPTPROTECT_UI_FORBIDDEN, &out);
    require(ok, "DPAPI");
    Bytes result(out.pbData, out.pbData + out.cbData);
    SecureZeroMemory(out.pbData, out.cbData);
    LocalFree(out.pbData);
    return result;
}
inline Bytes loadKey() {
    auto path = keyFile();
    if (!filesystem::exists(path))
        return {};
    require(filesystem::file_size(path) < 65536);
    ifstream file(path, ios::binary);
    Bytes blob(istreambuf_iterator<char>(file), {});
    auto key = protect(blob, false);
    require(key.size() == 16);
    return key;
}
inline void saveKey(const Bytes &key) {
    auto path = keyFile(), tmp = path;
    tmp += L".new";
    filesystem::create_directories(path.parent_path());
    auto blob = protect(key, true);
    ofstream file(tmp, ios::binary | ios::trunc);
    file.write((const char *)blob.data(), blob.size());
    file.close();
    require(file.good() && MoveFileExW(tmp.c_str(), path.c_str(),
                                       MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH),
            "DPAPI");
}
struct Endpoint {
    bool usb;
    DWORD address, local;
    int port;
    string identity;
    bool operator==(const Endpoint &) const = default;
};
inline unique_ptr<Connection> dial(DWORD address, DWORD local, int port, int timeout = 1200) {
    auto c = make_unique<Connection>(socket(AF_INET, SOCK_STREAM, IPPROTO_TCP));
    auto fd = c->fd;
    require(fd != INVALID_SOCKET);
    sockaddr_in sa{};
    sa.sin_family = AF_INET;
    if (local) {
        sa.sin_addr.s_addr = local;
        require(::bind(fd, (sockaddr *)&sa, sizeof(sa)) == 0);
    }
    sa.sin_addr.s_addr = address;
    sa.sin_port = htons(u_short(port));
    u_long block = 1;
    require(!ioctlsocket(fd, FIONBIO, &block));
    if (connect(fd, (sockaddr *)&sa, sizeof(sa))) {
        require(WSAGetLastError() == WSAEWOULDBLOCK, "connect");
        fd_set set;
        FD_ZERO(&set);
        FD_SET(fd, &set);
        auto err = set;
        timeval tv{timeout / 1000, (timeout % 1000) * 1000};
        require(select(0, nullptr, &set, &err, &tv) > 0 && FD_ISSET(fd, &set) && !FD_ISSET(fd, &err),
                "connect");
    }
    block = 0;
    require(!ioctlsocket(fd, FIONBIO, &block));
    DWORD ms = 3000;
    for (int opt : {SO_RCVTIMEO, SO_SNDTIMEO})
        require(!setsockopt(fd, SOL_SOCKET, opt, (char *)&ms, sizeof(ms)));
    BOOL enabled = TRUE;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, (char *)&enabled, sizeof(enabled));
    return c;
}
inline pugi::xml_node property(pugi::xml_node dict, const char *key) {
    for (auto k : dict.children("key"))
        if (!strcmp(k.child_value(), key))
            return k.next_sibling();
    return {};
}
// Apple Mobile Device Service uses a little-endian usbmux header and a plist payload.
inline unique_ptr<Connection> mux(pugi::xml_document &reply, const Endpoint *ep = nullptr) {
    auto c = dial(htonl(INADDR_LOOPBACK), 0, 27015);
    string fields = "<key>MessageType</key><string>ListDevices</string>";
    if (ep)
        fields = "<key>MessageType</key><string>Connect</string><key>DeviceID</key><integer>" +
                 to_string(ep->address) + "</integer><key>PortNumber</key><integer>" +
                 to_string(htons(u_short(ep->port))) + "</integer>";
    string xml = "<?xml version=\"1.0\"?><plist "
                 "version=\"1.0\"><dict><key>ProgName</key><string>PuriCamera</"
                 "string><key>kLibUSBMuxVersion</key><integer>3</integer>" +
                 fields + "</dict></plist>";
    uint32_t h[] = {uint32_t(xml.size() + 16), 1, 8, 1};
    c->transfer(true, h, 16);
    c->transfer(true, xml.data(), int(xml.size()));
    c->transfer(false, h, 16);
    require(h[0] > 16 && h[0] <= 1048576 && h[1] == 1 && h[2] == 8 && h[3] == 1);
    xml.resize(h[0] - 16);
    c->transfer(false, xml.data(), int(xml.size()));
    require(bool(reply.load_buffer(xml.data(), xml.size())));
    if (ep)
        require(property(reply.child("plist").child("dict"), "Number").text().as_int(-1) == 0, "USB");
    return c;
}
inline unique_ptr<Connection> openPath(const Endpoint &ep) {
    if (!ep.usb)
        return dial(ep.address, ep.local, ep.port);
    pugi::xml_document reply;
    return mux(reply, &ep);
}
inline vector<Endpoint> devices(int port) {
    pugi::xml_document doc;
    mux(doc);
    vector<Endpoint> found;
    for (auto d : property(doc.child("plist").child("dict"), "DeviceList").children("dict")) {
        auto info = property(d, "Properties");
        if (strcmp(property(info, "ConnectionType").child_value(), "USB"))
            continue;
        auto handle = property(d, "DeviceID").text().as_uint();
        string serial = property(info, "SerialNumber").child_value();
        if (handle && !serial.empty())
            found.push_back({true, handle, 0, port, serial});
    }
    return found;
}
inline DWORD onLink(DWORD addr, DWORD index) {
    ULONG size = 16384;
    vector<BYTE> buffer(size);
    for (int attempts = 0; attempts < 3; ++attempts) {
        auto first = (IP_ADAPTER_ADDRESSES *)buffer.data();
        auto r = GetAdaptersAddresses(AF_INET, 0, nullptr, first, &size);
        if (r == ERROR_BUFFER_OVERFLOW) {
            buffer.resize(size);
            continue;
        }
        if (r != NO_ERROR)
            return 0;
        for (auto a = first; a; a = a->Next) {
            if (a->OperStatus != IfOperStatusUp || (index && a->IfIndex != index) ||
                (a->IfType != IF_TYPE_ETHERNET_CSMACD && a->IfType != IF_TYPE_IEEE80211))
                continue;
            for (auto p = a->FirstUnicastAddress; p; p = p->Next) {
                int n = p->OnLinkPrefixLength;
                if (!n || n > 32)
                    continue;
                DWORD local = ((sockaddr_in *)p->Address.lpSockaddr)->sin_addr.s_addr;
                if (local != addr && ((ntohl(local) ^ ntohl(addr)) >> (32 - n)) == 0)
                    return local;
            }
        }
        break;
    }
    return 0;
}
struct Discovery {
    struct Record {
        Endpoint ep;
        string nonce, proof;
        Clock::time_point expiry;
    };
    struct Resolve {
        DNS_SERVICE_RESOLVE_REQUEST request{};
        DNS_SERVICE_CANCEL cancel{};
        wstring name;
        unsigned revision;
    };
    mutex lock;
    map<wstring, Record> records;
    map<wstring, unsigned> revisions;
    unsigned revision = 0;
    vector<Endpoint> usb;
    DNS_SERVICE_CANCEL cancel{};
    DNS_SERVICE_BROWSE_REQUEST request{};
    static Discovery &state() {
        static auto d = new Discovery;
        return *d;
    }

    static void WINAPI resolved(DWORD status, void *opaque, DNS_SERVICE_INSTANCE *instance) {
        unique_ptr<Resolve> job((Resolve *)opaque);
        unique_ptr<DNS_SERVICE_INSTANCE, decltype(&DnsServiceFreeInstance)> release(
            instance, DnsServiceFreeInstance);
        if (status || !instance || !instance->ip4Address)
            return;
        try {
            auto &d = state();
            auto addr = *instance->ip4Address;
            DWORD local = onLink(addr, instance->dwInterfaceIndex);
            if (!local)
                return;
            wstring name = job->name.substr(0, job->name.find(L'.'));
            bool pair = name.starts_with(L"PuriPair-");
            if ((!pair && !name.starts_with(L"PuriPhone-")) ||
                (pair ? instance->wPort != 49724 : instance->wPort < 20000 || instance->wPort >= 48000))
                return;
            string proof;
            for (DWORD i = 0; i < instance->dwPropertyCount; i++) {
                if (instance->keys[i] && instance->values[i] &&
                    !_wcsicmp(instance->keys[i], L"proof")) {
                    wstring v = instance->values[i];
                    proof.assign(v.begin(), v.end());
                }
            }
            string nonce(name.begin() + (pair ? 9 : 10), name.end());
            lock_guard guard(d.lock);
            if (d.revisions.contains(job->name) && d.revisions.at(job->name) == job->revision)
                d.records[job->name] = {
                    {false, addr, local, instance->wPort, to_string(addr) + "/" + to_string(local)},
                    nonce,
                    proof,
                    Clock::now() + 120s};
        } catch (...) {
        }
    }
    void resolve(const wstring &name, bool refresh = false) {
        auto job = make_unique<Resolve>();
        job->name = name;
        {
            lock_guard guard(lock);
            if (refresh && !revisions.contains(name))
                return;
            if (!revisions.contains(name) && revisions.size() >= 128)
                return;
            revisions[name] = job->revision = ++revision;
        }
        job->request = {1, 0, job->name.data(), resolved, job.get()};
        auto raw = job.release();
        if (DnsServiceResolve(&raw->request, &raw->cancel) != DNS_REQUEST_PENDING)
            delete raw;
    }
    void renew() {
        vector<wstring> names;
        {
            lock_guard guard(lock);
            for (auto &item : revisions)
                names.push_back(item.first);
        }
        for (auto &name : names)
            resolve(name, true);
    }
    static void WINAPI browse(DWORD status, void *, PDNS_RECORD results) {
        auto &d = state();
        try {
            for (auto r = results; !status && r; r = r->pNext) {
                if (r->wType != DNS_TYPE_PTR || !r->Data.PTR.pNameHost)
                    continue;
                wstring name = r->Data.PTR.pNameHost;
                if (!name.starts_with(L"PuriPair-") && !name.starts_with(L"PuriPhone-"))
                    continue;
                if (!r->dwTtl) {
                    lock_guard guard(d.lock);
                    d.revisions.erase(name);
                    d.records.erase(name);
                } else
                    d.resolve(name);
            }
        } catch (...) {
        }
        if (results)
            DnsRecordListFree(results, DnsFreeRecordList);
    }
    void start() {
        request.Version = 1;
        request.QueryName = L"_puriwin._tcp.local";
        request.pBrowseCallback = browse;
        DnsServiceBrowse(&request, &cancel);
    }
    vector<Endpoint> choices(int mode, bool pairing, const Bytes &key) {
        lock_guard guard(lock);
        int destination = 49724;
        if (!pairing) {
            auto tag = mac(key, "PuriCamera.port.v1");
            destination = 20000 + ((int(tag[0]) << 8) | tag[1]) % 28000;
        }
        vector<Endpoint> out;
        if (mode != 2)
            for (auto e : usb) {
                e.port = destination;
                out.push_back(e);
            }
        if (mode != 1)
            for (auto &[_, r] : records) {
                if (r.ep.port != destination || r.expiry < Clock::now())
                    continue;
                if (!pairing && encode(mac(mac(key, "PuriCamera.discovery.v1"), r.nonce)) != r.proof)
                    continue;
                if (find(out.begin(), out.end(), r.ep) == out.end())
                    out.push_back(r.ep);
            }
        return out;
    }
};
} // namespace pc
