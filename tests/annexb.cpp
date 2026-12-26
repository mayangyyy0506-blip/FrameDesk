#include "../apps/windows-host/media/annexb.hpp"
#include <cassert>
int main() {
    using H = stream::H264;
    H h;
    const H::Bytes config{1,66,0,31,255,225,0,2,0x67,0x42,1,0,2,0x68,0x22};
    h.config(config.data(),config.size());
    const H::Bytes idr{0,0,0,2,0x65,0x55};
    const H::Bytes full{0,0,0,1,0x67,0x42,0,0,0,1,0x68,0x22,0,0,0,1,0x65,0x55};
    H::Bytes output(full.size());
    assert(h.copy(idr.data(),idr.size(),output.data(),output.size())==int(full.size()));
    assert(output==full);
    assert(h.copy(idr.data(),idr.size(),output.data(),output.size()-1)==-1);
    assert(h.copy(idr.data(),idr.size()-1,output.data(),output.size())==-1);
    H missing;
    assert(missing.copy(idr.data(),idr.size(),output.data(),output.size())==-1);
    assert(missing.copy(full.data(),full.size(),output.data(),output.size())==int(full.size()));
    assert(output==full);
    const H::Bytes p{0,0,1,0x09,0x10,0,0,1,0x41,0xe0};
    assert(missing.copy(p.data(),p.size(),output.data(),output.size())==6);
    assert(output[4]==0x41);
}
