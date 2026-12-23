#pragma once
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <unistd.h>
using SOCKET = int;
constexpr int INVALID_SOCKET = -1;
#define closesocket close
#endif
#include <openssl/ssl.h>
#include <openssl/kdf.h>
#include <openssl/rand.h>
#include <openssl/hmac.h>
#include <openssl/sha.h>
#include <nlohmann/json.hpp>
#include <memory>
#include <functional>
namespace pc {
using namespace std;
using Json = nlohmann::json;
using Bytes = vector<unsigned char>;
inline void require(bool ok, const char *error = "protocol") {
    if (!ok)
        throw runtime_error(error);
}
inline string uuid() {
    unsigned char b[16];
    require(RAND_bytes(b, 16) == 1);
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    string out;
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10)
            out += '-';
        for (int x : {b[i] >> 4, b[i] & 15})
            out += "0123456789ABCDEF"[x];
    }
    return out;
}
inline string encode(const Bytes &b) {
    string s(4 * ((b.size() + 2) / 3) + 1, 0);
    s.resize(EVP_EncodeBlock((unsigned char *)s.data(), b.data(), int(b.size())));
    return s;
}
inline Bytes decode(const string &s) {
    require(!s.empty() && s.size() % 4 == 0 && s.size() <= 4194304);
    Bytes b(s.size());
    int n = EVP_DecodeBlock(b.data(), (const unsigned char *)s.data(), int(s.size()));
    require(n >= 3);
    b.resize(n - (s.back() == '=') - (s[s.size() - 2] == '='));
    return b;
}
inline Bytes mac(const Bytes &key, const string &data) {
    Bytes result(32);
    require(HMAC(EVP_sha256(), key.data(), int(key.size()), (const unsigned char *)data.data(),
                 data.size(), result.data(), nullptr));
    return result;
}
inline Bytes digest(const Bytes &value) {
    Bytes result(32);
    require(SHA256(value.data(), value.size(), result.data()));
    return result;
}
struct Connection {
    SOCKET fd;
    Bytes secret;
    unique_ptr<SSL_CTX, decltype(&SSL_CTX_free)> ctx{nullptr, SSL_CTX_free};
    unique_ptr<SSL, decltype(&SSL_free)> ssl{nullptr, SSL_free};
    string id = uuid();
    explicit Connection(SOCKET s) : fd(s) {}
    ~Connection() {
        if (fd != INVALID_SOCKET)
            closesocket(fd);
        if (!secret.empty())
            OPENSSL_cleanse(secret.data(), secret.size());
    }
    void secure(const Bytes &key) {
        require(key.size() == 16);
        secret = key;
        ctx.reset(SSL_CTX_new(TLS_client_method()));
        require(ctx != nullptr);
        require(SSL_CTX_set_min_proto_version(ctx.get(), TLS1_2_VERSION) == 1 &&
                SSL_CTX_set_max_proto_version(ctx.get(), TLS1_2_VERSION) == 1 &&
                SSL_CTX_set_cipher_list(ctx.get(), "PSK-AES128-GCM-SHA256") == 1);
        SSL_CTX_set_psk_client_callback(ctx.get(),
                                        [](SSL *ssl, const char *, char *identity, unsigned int cap,
                                           unsigned char *out, unsigned int len) -> unsigned int {
                                            if (cap < 12 || len < 16)
                                                return 0;
                                            memcpy(identity, "PuriCamera1", 12);
                                            memcpy(out, SSL_get_app_data(ssl), 16);
                                            return 16;
                                        });
        ssl.reset(SSL_new(ctx.get()));
        require(ssl != nullptr);
        SSL_set_app_data(ssl.get(), secret.data());
        require(SSL_set_fd(ssl.get(), int(fd)) == 1 && SSL_connect(ssl.get()) == 1, "TLS");
    }
    void transfer(bool writing, void *buf, int size) {
        auto p = (char *)buf;
        while (size > 0) {
            int n = ssl ? (writing ? SSL_write(ssl.get(), p, size) : SSL_read(ssl.get(), p, size))
                        : (writing ? ::send(fd, p, size, 0) : ::recv(fd, p, size, 0));
            require(n > 0, "disconnect");
            p += n;
            size -= n;
        }
    }
    void sendPacket(string kind, Json fields = Json::object()) {
        Json p = {{"kind", kind}, {"id", id}, {"mode", {{"phone", true}, {"usb", false}}},
                  {"hash", ""},   {"seq", 0}, {"values", Json::array()},
                  {"heat", 0}};
        p.update(fields);
        auto s = p.dump();
        uint32_t n = htonl(uint32_t(s.size()));
        transfer(true, &n, 4);
        transfer(true, s.data(), int(s.size()));
    }
    Json receive() {
        uint32_t n;
        transfer(false, &n, 4);
        n = ntohl(n);
        require(n > 0 && n <= 4194304);
        string s(n, 0);
        transfer(false, s.data(), int(n));
        return Json::parse(s);
    }
    Bytes pair(function<bool(string)> confirm) {
        unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> local(
            EVP_PKEY_Q_keygen(nullptr, nullptr, "X25519"), EVP_PKEY_free);
        Bytes pub(32);
        size_t len = 32;
        require(local && EVP_PKEY_get_raw_public_key(local.get(), pub.data(), &len) == 1);
        auto expect = [&](string kind) {
            auto p = receive();
            require(p.at("kind") == kind && (kind != "commitKey" || p.value("videoVersion", 0) == 1));
            auto data = decode(p.at("image"));
            require(data.size() == 32);
            return data;
        };
        sendPacket("commitKey", {{"videoVersion", 1}, {"image", encode(digest(pub))}});
        auto commitment = expect("commitKey");
        sendPacket("reveal", {{"image", encode(pub)}});
        auto remote = expect("reveal");
        require(remote != pub && digest(remote) == commitment);
        unique_ptr<EVP_PKEY, decltype(&EVP_PKEY_free)> peer(
            EVP_PKEY_new_raw_public_key(EVP_PKEY_X25519, nullptr, remote.data(), 32), EVP_PKEY_free);
        using Context = unique_ptr<EVP_PKEY_CTX, decltype(&EVP_PKEY_CTX_free)>;
        Context derive(EVP_PKEY_CTX_new(local.get(), nullptr), EVP_PKEY_CTX_free);
        Bytes shared(32);
        require(peer && derive && EVP_PKEY_derive_init(derive.get()) == 1 &&
                EVP_PKEY_derive_set_peer(derive.get(), peer.get()) == 1 &&
                EVP_PKEY_derive(derive.get(), shared.data(), &len) == 1);
        remote.insert(remote.end(), pub.begin(), pub.end());
        auto hkdf = [&](string label, size_t count) {
            string info = "PuriCamera.v2.windows." + label;
            Context k(EVP_PKEY_CTX_new_id(EVP_PKEY_HKDF, nullptr), EVP_PKEY_CTX_free);
            Bytes result(count);
            require(k && EVP_PKEY_derive_init(k.get()) == 1 &&
                    EVP_PKEY_CTX_set_hkdf_md(k.get(), EVP_sha256()) == 1 &&
                    EVP_PKEY_CTX_set1_hkdf_salt(k.get(), remote.data(), 64) == 1 &&
                    EVP_PKEY_CTX_set1_hkdf_key(k.get(), shared.data(), 32) == 1 &&
                    EVP_PKEY_CTX_add1_hkdf_info(k.get(), (const unsigned char *)info.data(),
                                                int(info.size())) == 1 &&
                    EVP_PKEY_derive(k.get(), result.data(), &count) == 1);
            return result;
        };
        auto key = hkdf("transport", 16), code = hkdf("comparison", 4);
        OPENSSL_cleanse(shared.data(), shared.size());
        uint32_t number;
        memcpy(&number, code.data(), 4);
        require(confirm(to_string(1000000 + ntohl(number) % 1000000).substr(1)), "cancel");
        sendPacket("approve", {{"image", encode(mac(key, "Mac confirmed"))}});
        require(CRYPTO_memcmp(expect("approve").data(), mac(key, "iPhone confirmed").data(), 32) == 0);
        return key;
    }
};

// The sender encodes exactly [SPS, PPS, AVCC access unit] as an Apple binary plist.
inline Bytes annex(const Bytes &b) {
    size_t size = b.size();
    require(size >= 40 && !memcmp(b.data(), "bplist00", 8));
    auto read = [&](size_t at, size_t n) {
        require(n && n <= 8 && at <= size - n);
        size_t v = 0;
        while (n--)
            v = (v << 8) | b[at++];
        return v;
    };
    size_t width = b[size - 26], ref = b[size - 25], count = read(size - 24, 8),
           table = read(size - 8, 8);
    require(count == 4 && width >= 1 && width <= 8 && ref >= 1 && ref <= 8 && table >= 8 &&
            table <= size - 32 && count * width <= size - 32 - table);
    auto offset = [&](size_t index) {
        require(index < count);
        auto pos = read(table + index * width, width);
        require(pos >= 8 && pos < table);
        return pos;
    };
    auto root = offset(read(size - 16, 8));
    require(b[root] == 0xa3 && root + 1 + 3 * ref <= table);
    Bytes out;
    auto append = [&](size_t start, size_t n) {
        out.insert(out.end(), {0, 0, 0, 1});
        out.insert(out.end(), b.begin() + start, b.begin() + start + n);
    };
    for (int i = 0; i < 3; i++) {
        size_t pos = offset(read(root + 1 + i * ref, ref));
        require((b[pos] & 240) == 0x40);
        size_t n = b[pos++] & 15;
        if (n == 15) {
            require(pos < table && (b[pos] & 252) == 16);
            size_t w = 1u << (b[pos++] & 3);
            n = read(pos, w);
            pos += w;
        }
        require(pos < table && n > 0 && n <= table - pos);
        if (i < 2) {
            require((b[pos] & 31) == 7 + i);
            append(pos, n);
            continue;
        }
        size_t end = pos + n;
        while (pos < end) {
            require(end - pos >= 4);
            auto len = read(pos, 4);
            pos += 4;
            require(len && len <= end - pos);
            append(pos, len);
            pos += len;
        }
    }
    return out;
}
} // namespace pc
