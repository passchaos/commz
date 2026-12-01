#include "common.hpp"
#include <algorithm>
#include <cstring>
#include <cstdio>
#include <cstdlib>
#include <memory>
#include <thread>
#include <limits>

static void validate(FrameView frame, const std::vector<uint8_t>& expected) {
    if (frame.size != expected.size() || std::memcmp(frame.data, expected.data(), frame.size) != 0) throw std::runtime_error("payload mismatch");
}
static uint64_t envU64(const char* name, uint64_t fallback) { const char* e=std::getenv(name); return e?std::strtoull(e,nullptr,10):fallback; }
int main(int argc, char** argv) try {
    if (argc!=8) throw std::runtime_error("role domain count payload_bytes reliable batched timeout_seconds");
    Options o{argv[1],uint32_t(std::stoul(argv[2])),std::stoull(argv[3]),size_t(std::stoull(argv[4])),std::stoi(argv[5])!=0,std::stoi(argv[6])!=0};
    const uint64_t timeout=uint64_t(std::stoul(argv[7]))*1000000000ULL;
    if (o.count==0 || o.bytes==0 || o.bytes>1024*1024) throw std::runtime_error("invalid workload");
    std::unique_ptr<Engine> engine(createEngine(o));
    auto bytes=pattern(o.bytes);
    std::printf("{\"ready\":true,\"engine\":\"%s\",\"role\":\"%s\"}\n",engineName(),o.role.c_str()); std::fflush(stdout);
    const uint64_t setup_deadline=nowNs()+timeout;
    while (!engine->matched()) { if(nowNs()>setup_deadline) throw std::runtime_error("match timeout"); std::this_thread::sleep_for(std::chrono::milliseconds(1)); }
    if (o.role=="ping") {
        std::vector<uint64_t> rtts; rtts.reserve(o.count);
        for(uint64_t i=0;i<o.count+500;++i) {
            const uint64_t start=nowNs(); engine->write({i,start,bytes.data(),bytes.size()}); engine->flush();
            FrameView reply; bool received=false; uint32_t spins=0;
            while(!received) {
                if(engine->take(reply)) { validate(reply,bytes); if(reply.seq!=i || reply.sent_ns!=start) throw std::runtime_error("stale reply"); received=true; }
                else if((++spins&255)==0 && nowNs()-start>timeout) throw std::runtime_error("reply timeout");
            }
            if(i>=500) rtts.push_back(nowNs()-start);
        }
        std::sort(rtts.begin(),rtts.end());
        std::printf("{\"engine\":\"%s\",\"role\":\"ping\",\"count\":%llu,\"bytes\":%zu,\"reliable\":%s,\"p50_ns\":%llu,\"p99_ns\":%llu,\"wrong\":0}\n",engineName(),(unsigned long long)o.count,o.bytes,o.reliable?"true":"false",(unsigned long long)rtts[rtts.size()/2],(unsigned long long)rtts[rtts.size()*99/100]);
    } else if(o.role=="pong") {
        uint64_t received=0; uint64_t deadline=nowNs()+timeout; uint32_t spins=0; FrameView frame;
        while(received<o.count+500) {
            if(engine->take(frame)) { validate(frame,bytes); if(frame.seq!=received) throw std::runtime_error("pong sequence mismatch"); engine->write(frame); engine->flush(); ++received; deadline=nowNs()+timeout; }
            else if((++spins&255)==0 && nowNs()>deadline) throw std::runtime_error("pong timeout");
        }
        std::printf("{\"engine\":\"%s\",\"role\":\"pong\",\"received\":%llu,\"wrong\":0}\n",engineName(),(unsigned long long)received);
        if(std::getenv("DDSZ_BENCH_HOLD_PONG")) {
            std::fflush(stdout);
            std::getchar();
            if(std::ferror(stdin)) throw std::runtime_error("pong release input");
        }
    } else if(o.role=="pub") {
        const uint64_t start=nowNs();
        const uint64_t seq_base=envU64("DDSZ_BENCH_SEQ_BASE",0), total=envU64("DDSZ_BENCH_TOTAL",o.count);
        if(const uint64_t at=envU64("DDSZ_BENCH_START_NS",0)) while(nowNs()<at) {}
        for(uint64_t i=0;i<o.count;++i) { engine->write({seq_base+i,start,bytes.data(),bytes.size()}); if(!o.batched || (i&31)==31) engine->flush(); }
        engine->flush(); const uint64_t write_end=nowNs();
        const bool acked=!o.reliable || engine->acknowledgments();
        if(!acked) throw std::runtime_error("acknowledgment timeout");
        for(int i=0;i<(o.reliable?1:10);++i) { engine->write({UINT64_MAX,total,bytes.data(),bytes.size()}); engine->flush(); std::this_thread::sleep_for(std::chrono::milliseconds(10)); }
        if(o.reliable && !engine->acknowledgments()) throw std::runtime_error("end marker acknowledgment timeout");
        std::printf("{\"engine\":\"%s\",\"role\":\"pub\",\"written\":%llu,\"bytes\":%zu,\"write_ns\":%llu,\"acked\":true,\"errors\":0}\n",engineName(),(unsigned long long)o.count,o.bytes,(unsigned long long)(write_end-start));
    } else if(o.role=="sub") {
        std::vector<uint64_t> seen((o.count+63)/64); uint64_t received=0,duplicates=0,late=0,last_seq=0,start=0,last=0,end_marker=0;
        const uint64_t deadline=nowNs()+timeout; FrameView frame; uint32_t spins=0;
        while(true) {
            if(engine->take(frame)) {
                if(frame.seq==UINT64_MAX) { if(frame.sent_ns!=envU64("DDSZ_BENCH_TOTAL",o.count)) throw std::runtime_error("end marker count"); if(!end_marker) end_marker=nowNs(); }
                else {
                    validate(frame,bytes); if(frame.seq>=o.count || frame.sent_ns==0) throw std::runtime_error("sample identity");
                    auto& word=seen[frame.seq/64]; const uint64_t mask=1ULL<<(frame.seq%64);
                    if(word&mask) ++duplicates;
                    else { word|=mask; ++received; if(received>1 && frame.seq<last_seq) ++late; last_seq=frame.seq; if(!start)start=std::getenv("DDSZ_BENCH_MULTI_WRITERS")?nowNs():frame.sent_ns; if(!std::getenv("DDSZ_BENCH_MULTI_WRITERS") && start!=frame.sent_ns)throw std::runtime_error("start timestamp mismatch"); last=nowNs(); }
                }
            } else if((++spins&255)==0) {
                const uint64_t now=nowNs(); if((end_marker && now-end_marker>500000000ULL) || now>deadline) break;
            }
            if(!o.reliable && received==o.count && end_marker)break;
        }
        if(!start || !end_marker || last<=start) throw std::runtime_error("incomplete measurement received="+std::to_string(received)+" end_marker="+std::to_string(bool(end_marker)));
        const uint64_t lost=o.count-received;
        std::printf("{\"engine\":\"%s\",\"role\":\"sub\",\"received\":%llu,\"lost\":%llu,\"duplicates\":%llu,\"late\":%llu,\"wrong\":0,\"elapsed_ns\":%llu,\"bytes\":%zu}\n",engineName(),(unsigned long long)received,(unsigned long long)lost,(unsigned long long)duplicates,(unsigned long long)late,(unsigned long long)(last-start),o.bytes);
        if(o.reliable && lost) throw std::runtime_error("reliable delivery incomplete");
    } else throw std::runtime_error("unknown role");
    return 0;
} catch(const std::exception& error) { std::fprintf(stderr,"ERROR %s\n",error.what()); return 1; }
