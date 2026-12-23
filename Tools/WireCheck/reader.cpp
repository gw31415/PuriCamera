#include "wire.hpp"
#include <fstream>
#include <iostream>
int main() {
    for (auto name : {"values","wide","video"}) {
        std::ifstream f(name,std::ios::binary);
        std::string b((std::istreambuf_iterator<char>(f)),{});
        auto p=pc::windowsFrame(b);
        pc::require(p.at("id")=="01234567-89AB-CDEF-0123-456789ABCDEF" && p.at("seq")==127);
        if(p.contains("binary")) {
            pc::Bytes expected{0,0,0,1,103,0,0,0,1,104,0,0,0,1,101,1};
            pc::require(static_cast<const pc::Bytes&>(p.at("binary").get_binary())==expected);
        } else {
            pc::require(p.at("values")[0]==(std::string(name)=="wide"?-60.0:-3.5));
            pc::require(p.at("visibility")==0.5 && p.at("hash")=="model");
        }
        for(size_t i=0;i<b.size();++i) {
            try { pc::windowsFrame(b.substr(0,i)); return 2; } catch(const std::exception&) {}
        }
    }
    std::cout<<"Swift to Windows binary compatibility passed\n";
}
