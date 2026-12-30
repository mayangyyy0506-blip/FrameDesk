// Local Media Foundation smoke test. No pixels leave the process.
#include "../../apps/windows-host/media/video.cpp"
#include <cstdio>
int main() {
    using namespace std::chrono;
    try {
        stream::Video v;
        v.fps=30;
        v.kbps=2000;
        v.useSoftware(960,540);
        std::vector<unsigned char> packet(2*1024*1024);
        const auto start=steady_clock::now();
        int frames=0;
        bool idr=false;
        while (frames<12 && steady_clock::now()-start<seconds(5)) {
            int n=v.read(packet.data(),int(packet.size()),false,false);
            if (!n) continue;
            for(int i=0;i+4<n;++i) {
                if (!packet[i]&&!packet[i+1]&&packet[i+2]==1&&(packet[i+3]&31)==5) idr=true;
            }
            if (++frames==1)
                std::printf("First encoded frame %lld ms\n", (long long)duration_cast<milliseconds>(steady_clock::now()-start).count());
        }
        std::printf("%s, frames=%d, IDR=%d\n",v.info,frames,int(idr));
        return frames==12 && idr ? 0 : 1;
    } catch(const stream::Failure &e) {
        std::fprintf(stderr,"%s\n",e.message);
        return 1;
    }
}
