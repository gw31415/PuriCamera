#pragma once
#include <stop_token>
#include "discovery.hpp"
#include "video.hpp"
#include "avatar.hpp"
#include <future>

namespace pc {
struct Route {
    Endpoint endpoint;
    unique_ptr<Connection> c;
    string session, usage;
    int quality=0;
    bool phoneOnly=false;
    bool selected = false, standby = false, camera = false;
    Clock::time_point nextOffer{};
    bool prepared = false, ready = false, wants = false;
    uint64_t operation = 0, ack = 0, sequence = 0;
    Clock::time_point opened = Clock::now(), ping{}, pong = opened, last = opened;
    unique_ptr<Decoder> decoder;
    Frame latest;
    explicit Route(Endpoint ep, const Bytes &key) : endpoint(ep), c(openPath(ep)) {
        c->secure(key);
    }
    mutex inboxLock;
    deque<Json> inbox;
    jthread bulkReader;
    void startBulk() {
        bulkReader=jthread([this, ep=endpoint, key=c->secret, id=c->id](stop_token stop) {
            try {
                auto path=openPath(ep);
                stop_callback abort(stop,[fd=path->fd]{::shutdown(fd,SD_BOTH);});
                path->secure(key);
                path->id=id;
                path->sendPacket("bulk");
                auto reply=path->receive();
                require(reply.at("kind")=="bulkReady" && reply.at("id")==id);
                while(!stop.stop_requested()) {
                    fd_set reads;
                    FD_ZERO(&reads);
                    FD_SET(path->fd,&reads);
                    timeval delay{0,100000};
                    if(!SSL_pending(path->ssl.get())) {
                        int n=select(0,&reads,nullptr,nullptr,&delay);
                        require(n>=0);
                        if(!n) continue;
                    }
                    auto p=path->receive();
                    require(p.at("id")==id && p.at("kind")=="asset");
                    lock_guard guard(inboxLock);
                    require(inbox.size()<4);
                    inbox.push_back(std::move(p));
                }
            } catch(...) { /* The sender retries stalled transfers over the primary TLS link. */ }
        });
    }
    void readBulk() {
        deque<Json> items;
        { lock_guard guard(inboxLock); items.swap(inbox); }
        for(auto &p:items) if(p.at("videoSession")==session) asset(p);
    }
    void hello(const string &token) {
        session = token;
        Json fields = {{"videoVersion", 1}};
        if (!token.empty())
            fields["videoSession"] = token;
        c->sendPacket("videoHello", fields);
        opened = Clock::now();
    }
    void send(string kind, Json fields = Json::object()) {
        fields["videoSession"] = session;
        c->sendPacket(kind, fields);
    }
    string revision;
    Bytes assets;
    bool queued=false, nativeActive=false;
    double drawCost=0;
    bool backgroundEnabled=false;
    unique_ptr<NativeAvatar> renderer;
    future<unique_ptr<NativeAvatar>> loading;
    string loadingRevision;
    Clock::time_point cooldown{}, slow{};
    void notify(const string &kind) {
        send(kind,{{"hash",revision},{"usage",usage},{"seq",assets.size()}});
    }
    void asset(const Json &p) {
        if(!wants || p.at("usage")!=usage) return;
        size_t offset=p.at("seq"), total=p.at("operation");
        if(!offset) {
            assets.clear(); queued=false; backgroundEnabled=p.value("heat",0)==1;
            revision=p.at("hash");
            renderer.reset();
            slow={}; cooldown={};
        }
        if(p.at("hash")!=revision || offset<assets.size()) return;
        require(offset==assets.size() && total<=128u<<20);
        auto chunk=decode(p.at("image"));
        require(offset+chunk.size()<=total);
        assets.insert(assets.end(),chunk.begin(),chunk.end());
        if(assets.size()<total) { notify("assetNext"); return; }
        queued=true;
        beginLoad();
    }
    void beginLoad() {
        if(!queued || loading.valid()) return;
        queued=false;
        loadingRevision=revision;
        loading=async(launch::async,[data=std::move(assets)]() mutable {
            auto hr=CoInitializeEx(nullptr,COINIT_MULTITHREADED);
            unique_ptr<NativeAvatar> result;
            if(SUCCEEDED(hr)) {
                try {
                    result=make_unique<NativeAvatar>(std::move(data));
                    result->factory.Reset();
                    result->draw(vector<float>(csmGetParameterCount(result->model)),0);
                } catch(...) { result.reset(); }
                CoUninitialize();
            }
            return result;
        });
    }
    void refreshNative() {
        if(loading.valid() && loading.wait_for(0ms)==future_status::ready) {
            auto next=loading.get();
            if(wants && revision==loadingRevision) {
                renderer=std::move(next);
                notify(renderer?"assetReady":"assetFailed");
            }
        }
        beginLoad();
        if(renderer && cooldown!=Clock::time_point{} && Clock::now()>=cooldown) {
            cooldown={};
            notify("assetReady");
        }
    }
    Frame nativeFrame(const Json &p) {
        if(!renderer || p.at("hash")!=revision || cooldown!=Clock::time_point{}) return {};
        try {
            auto start=Clock::now();
            auto result=renderer->draw(p.at("values").get<vector<float>>(),p.at("visibility"));
            auto end=Clock::now();
            drawCost=drawCost*0.8+chrono::duration<double,milli>(end-start).count()*0.2;
            if(drawCost<27) slow={};
            else if(slow==Clock::time_point{}) slow=start;
            else if(end-slow>2s) {
                cooldown=end+30s; slow={};
                notify("assetBusy");
            }
            return result;
        } catch(...) {
            renderer.reset();
            notify("assetFailed");
            return {};
        }
    }
    void change(bool demand) {
        revision.clear(); renderer.reset(); assets.clear(); queued=false; nativeActive=false;
        wants = demand;
        usage = uuid();
        last = Clock::now();
        latest.clear();
        ready = false;
        decoder.reset();
        if (!prepared)
            return;
        if (demand)
            send("resume", {{"usage", usage}});
        else
            send("pause");
    }
    void commit(uint64_t op) {
        operation = op;
        send("commit", {{"operation", op}});
    }
    void service(bool demand, bool inCall) {
        auto now = Clock::now();
        readBulk();
        refreshNative();
        if (camera != inCall || (!selected && now >= nextOffer)) {
            camera = inCall;
            c->sendPacket("offer", {{"mode", {{"phone", true}, {"usb", endpoint.usb}}},
                                    {"seq", camera ? 0 : 1}});
            nextOffer = now + 2s;
        }
        if (!selected)
            require(now - pong < 7s, "selection");
        else if (!prepared)
            require(now - opened < 3s, "hello");
        else {
            if (wants != demand)
                change(demand);
            if (now - ping >= 1s) {
                send("ping");
                ping = now;
            }
            require(now - pong < 3s && (!wants || now - last < 3s), "timeout");
        }
        Json newest;
        for (int i = 0; i < 5; i++) {
            fd_set reads;
            FD_ZERO(&reads);
            FD_SET(c->fd, &reads);
            timeval zero{};
            if (!SSL_pending(c->ssl.get()) && !select(0, &reads, nullptr, nullptr, &zero))
                break;
            auto p = c->receive();
            require(p.at("id") == c->id);
            auto kind = p.at("kind").get<string>();
            if (!selected) {
                pong = Clock::now();
                if (kind == "standby") {
                    standby = true;
                    continue;
                }
                require(kind == "selected");
                selected = true;
                if(p.value("videoVersion",0)==2 && !phoneOnly) startBulk();
                standby = false;
                hello(session);
                break;
            }
            if (!prepared) {
                require(kind == "videoWelcome" && p.at("videoVersion") == 1);
                auto token = p.at("videoSession").get<string>();
                require(token.size() == 36 && (session.empty() || token == session));
                session = token;
                change(demand);
                send("prepare", {{"usage", usage}, {"videoVersion",2}, {"hash",phoneOnly?"video":"auto"},
                                 {"videoOptions",{{"quality",quality},{"intra",true},{"hevc",false}}},
                                 {"automaticRender", false},
                                 {"seq", demand ? 0 : 1},
                                 {"mode", {{"phone", true}, {"usb", endpoint.usb}}}});
                prepared = true;
                pong = Clock::now();
                break;
            }
            require(p.at("videoSession") == session);
            if (kind == "asset") asset(p);
            else if (kind == "pong")
                pong = Clock::now();
            else if (kind == "ready")
                ready = true;
            else if (kind == "ack" && p.at("operation") == operation)
                ack = operation;
            else if (kind == "frame" && wants && p.at("usage") == usage) {
                uint64_t n = p.at("seq");
                if (n <= sequence)
                    continue;
                if(newest.is_null() || n>newest.at("seq").get<uint64_t>()) newest=std::move(p);
            } else if (kind == "error")
                throw runtime_error("render");
        }
        if(!newest.is_null()) {
                const auto &p=newest;
                uint64_t n=p.at("seq");
                Frame result;
                if(p.contains("visibility")) result=nativeFrame(p);
                else {
                    if(!decoder) decoder=make_unique<Decoder>();
                    result=p.contains("binary")?decoder->decodeFrame(p.at("binary").get_binary()):
                        decoder->decodeFrame(annex(decode(p.at("image"))));
                }
                if (!result.empty()) {
                    latest = std::move(result);
                    last = Clock::now();
                    sequence = n;
                    ready = true;
                }
                if(sequence==n) nativeActive=p.contains("visibility");
        }
    }
};

enum Command { Nothing, Pair, Forget, Retry };
struct Controller {
    HWND window = nullptr;
    Output output;
    atomic<bool> nativeActive{false};
    atomic<bool> preview{false}, enabled{true};
    atomic<int> quality{0};
    atomic<bool> phoneOnly{false};
    atomic<int> mode{0}, command{Nothing};
    mutex statusLock;
    wstring status = L"起動中";
    Bytes key;
    unique_ptr<Route> current, candidate;
    future<unique_ptr<Route>> pending;
    Endpoint trying{};
    map<string, pair<int, Clock::time_point>> failures;
    deque<Clock::time_point> lanFailures;
    uint64_t counter = 0, published = 0;
    Clock::time_point scanAt{}, cutoff{}, rollback{}, switchDeadline{};
    bool frozen = false, lastDemand = false, discard = false, reserve = false;
    void say(wstring text) {
        lock_guard guard(statusLock);
        if (status != text) {
            status = std::move(text);
            PostMessageW(window, WM_APP + 2, 0, 0);
        }
    }
    void reset() {
        discard = pending.valid();
        current.reset();
        candidate.reset();
        published = 0;
        frozen = false;
        rollback = {};
        output.clear();
        output.setBackground(nullptr);
        nativeActive=false;
    }
    void failed(const Endpoint &ep, bool auth = false) {
        auto &[n, when] = failures[ep.identity];
        when =
            auth ? Clock::now() + 30s : Clock::now() + chrono::seconds(min(10, 1 << min(4, n++)));
        if (!ep.usb)
            lanFailures.push_back(Clock::now());
        if (!current)
            say(auth ? L"認証失敗。配信先を確認して再試行してください" : L"再接続中");
    }
    void registerPhone(stop_token stop) {
        say(L"iPhoneの設定で「PCを追加」を押してください");
        auto until = Clock::now() + 90s;
        while (!stop.stop_requested() && enabled && command == Nothing && Clock::now() < until) {
            this_thread::sleep_for(200ms);
            auto choices = Discovery::state().choices(mode, true, {});
            if (choices.empty())
                continue;
            auto ep = choices.front();
            if (choices.size() > 1 && choices[1].usb == ep.usb) {
                say(L"登録するiPhoneだけを接続してください");
                return;
            }
            unique_ptr<Connection> link;
            try {
                link = openPath(ep);
            } catch (...) {
                this_thread::sleep_for(400ms);
                continue;
            }
            stop_callback abortPair(stop, [fd = link->fd] { ::shutdown(fd, SD_BOTH); });
            DWORD ms = 90000;
            setsockopt(link->fd, SOL_SOCKET, SO_RCVTIMEO, (char *)&ms, sizeof(ms));
            auto fresh = link->pair([&](string digits) {
                wstring prompt = L"iPhoneに同じ番号が表示されていますか？\n\n" +
                                 wstring(digits.begin(), digits.end()) +
                                 L"\n\n一致したら両端末で承認してください。";
                return MessageBoxW(window, prompt.c_str(), L"PuriCamera",
                                   MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION) == IDYES;
            }, key);
            saveKey(fresh);
            key = std::move(fresh);
            say(L"ペアリング完了");
            return;
        }
        say(L"ペアリングを終了しました");
    }
    void schedule() {
        if (candidate || pending.valid() || rollback != Clock::time_point{} ||
            (current && current->endpoint.usb))
            return;
        auto now = Clock::now();
        if (now < scanAt)
            return;
        scanAt = now + 200ms;
        while (!lanFailures.empty() && now - lanFailures.front() > 60s)
            lanFailures.pop_front();
        for (auto &ep : Discovery::state().choices(mode, false, key)) {
            if (current && !ep.usb)
                continue;
            if (reserve && failures.contains(ep.identity) && failures[ep.identity].second > now)
                continue;
            auto delay = failures[ep.identity].second;
            if (delay == Clock::time_point::max() ||
                (!reserve && (delay > now || (!ep.usb && lanFailures.size() >= 12))))
                continue;
            trying = ep;
            discard = false;
            reserve = false;
            pending = async(launch::async, [ep, k = key] { return make_unique<Route>(ep, k); });
            break;
        }
    }
    void reject() {
        bool sent = candidate && candidate->operation;
        candidate.reset();
        frozen = false;
        failed(trying);
        if (sent && current) {
            current->commit(++counter);
            rollback = Clock::now() + 1500ms;
        }
    }
    void tick() {
        nativeActive=current && current->nativeActive;
        auto requested = output.demand.load();
        bool inCall = requested && GetTickCount64() - requested < 500;
        bool demand = preview || inCall;
        if (demand != lastDemand) {
            if (candidate && candidate->selected)
                reject();
            output.clear();
            lastDemand = demand;
        }
        if (current) {
            try {
                current->service(demand, inCall);
                if (rollback != Clock::time_point{}) {
                    if (current->ack == current->operation)
                        rollback = {};
                    else
                        require(Clock::now() < rollback);
                }
                if (!frozen && demand && !current->latest.empty() && current->sequence > published) {
                    output.setBackground(current->renderer && current->backgroundEnabled ? &current->renderer->standby : nullptr);
                    output.publish(current->latest);
                    published = current->sequence;
                }
            } catch (...) {
                auto ep = current->endpoint;
                current.reset();
                failed(ep);
                rollback = {};
                reserve = true;
                if (!candidate)
                    published = 0;
            }
        }
        if (pending.valid() && pending.wait_for(0ms) == future_status::ready) {
            try {
                auto route = pending.get();
                if (!discard) {
                    route->quality=quality; route->phoneOnly=phoneOnly;
                    route->session = current ? current->session : "";
                    candidate = std::move(route);
                    switchDeadline = Clock::now() + 6s;
                }
            } catch (const exception &e) {
                if (!discard)
                    failed(trying, string(e.what()) == "TLS");
            }
        }
        if (candidate) {
            try {
                auto &path = *candidate;
                bool wasSelected = path.selected;
                path.service(demand, inCall);
                if (path.standby) {
                    if (!current)
                        say(L"iPhoneで接続先の選択を待っています");
                    if (mode == 0 && !path.endpoint.usb && Clock::now() >= scanAt) {
                        scanAt = Clock::now() + 500ms;
                        for (auto &ep : Discovery::state().choices(mode, false, key)) {
                            if (ep.usb && failures[ep.identity].second <= Clock::now()) {
                                candidate.reset();
                                scanAt = {};
                                break;
                            }
                        }
                    }
                    return;
                }
                if (!wasSelected && path.selected)
                    switchDeadline = Clock::now() + 6s;
                require(Clock::now() < switchDeadline);
                if (path.ready && !path.operation) {
                    path.commit(++counter);
                    switchDeadline = Clock::now() + 3s;
                }
                if (path.operation && path.ack == path.operation) {
                    if (!frozen) {
                        frozen = true;
                        cutoff = Clock::now() + 1s;
                        switchDeadline = Clock::now() + 3s;
                    }
                    if (!demand || path.sequence > published) {
                        if (demand) {
                            output.publish(path.latest);
                            published = path.sequence;
                        }
                        current = std::move(candidate);
                        frozen = false;
                        failures.erase(trying.identity);
                    } else
                        require(!current || Clock::now() < cutoff);
                }
            } catch (...) {
                reject();
                if (!current)
                    published = 0;
            }
        }
        if (current)
            say(wstring(current->endpoint.usb ? L"USB" : L"LAN") +
                (demand ? L"  配信中" : L"  接続済み・待機中"));
        schedule();
    }
    void run(stop_token stop) {
        auto hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        try {
            key = loadKey();
        } catch (...) {
            say(L"登録鍵を読み込めません");
        }
        int route = mode;
        say(key.empty() ? L"USBまたは同一LANでiPhoneと接続し、iPhoneで「PCを追加」を押してください" : L"iPhoneを探索中");
        while (!stop.stop_requested()) {
            this_thread::sleep_for(5ms);
            try {
                int cmd = command.exchange(Nothing);
                if (cmd != Nothing || route != mode || !enabled) {
                    reset();
                    failures.clear();
                    lanFailures.clear();
                    route = mode;
                    if (cmd == Forget) {
                        filesystem::remove(keyFile());
                        key.clear();
                    }
                    if (cmd == Pair) {
                        try {
                            registerPhone(stop);
                        } catch (...) {
                            say(L"ペアリング未完了。双方の登録状態を確認してください");
                        }
                        continue;
                    }
                    say(!enabled      ? L"停止中"
                        : key.empty() ? L"USBまたは同一LANでiPhoneと接続し、iPhoneで「PCを追加」を押してください"
                                      : L"iPhoneを探索中");
                }
                if (!enabled || key.empty()) {
                    this_thread::sleep_for(100ms);
                    continue;
                }
                tick();
            } catch (...) {
                reset();
                say(L"接続できません。配信先と登録状態を確認してください");
                this_thread::sleep_for(500ms);
            }
        }
        reset();
        if (SUCCEEDED(hr))
            CoUninitialize();
    }
};
} // namespace pc
