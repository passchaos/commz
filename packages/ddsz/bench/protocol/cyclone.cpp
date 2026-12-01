#include "common.hpp"
#include "Frame.h"
#include <dds/dds.h>
#include <cstdio>
#include <algorithm>
#include <cstdlib>
class CycloneEngine : public Engine {
    dds_entity_t domain{}, participant{}, writer{}, reader{};
    void* loan{}; dds_sample_info_t info{};
public:
    explicit CycloneEngine(const Options& o) {
        int index=(o.role=="pub" || o.role=="ping")?0:1; if(const char* e=std::getenv("DDSZ_BENCH_PARTICIPANT_ID")) index=std::stoi(e);
        std::string tracing;
        if(const char* trace=std::getenv("DDSZ_BENCH_TRACE")) {
            const std::string path(trace);
            if(path.find_first_of("&<>\"'")!=std::string::npos)throw std::runtime_error("trace path contains XML characters");
            tracing="<Tracing><Verbosity>finest</Verbosity><OutputFile>"+path+"</OutputFile></Tracing>";
        }
        int rcvbuf_mb=4; if(const char* e=std::getenv("DDSZ_BENCH_RCVBUF")) rcvbuf_mb=std::max(1,int(std::stoul(e)/(1024*1024)));
        const std::string xml="<CycloneDDS><Domain><General><Interfaces><NetworkInterface name=\"lo\" multicast=\"true\"/></Interfaces><AllowMulticast>true</AllowMulticast><MaxMessageSize>32768 B</MaxMessageSize><FragmentSize>31000 B</FragmentSize></General><Discovery><ParticipantIndex>"+std::to_string(index)+"</ParticipantIndex></Discovery><Internal><SocketReceiveBufferSize min=\""+std::to_string(rcvbuf_mb)+" MB\"/></Internal><SharedMemory><Enable>false</Enable></SharedMemory>"+tracing+"</Domain></CycloneDDS>";
        domain=dds_create_domain(o.domain,xml.c_str()); if(domain<0)throw std::runtime_error("domain config");
        participant=dds_create_participant(o.domain,nullptr,nullptr); if(participant<0)throw std::runtime_error("participant");
        auto qos=dds_create_qos(); dds_qset_reliability(qos,o.reliable?DDS_RELIABILITY_RELIABLE:DDS_RELIABILITY_BEST_EFFORT,DDS_SECS(10));
        if(std::getenv("DDSZ_BENCH_KEEP_LAST")) dds_qset_history(qos,DDS_HISTORY_KEEP_LAST,1);
        else dds_qset_history(qos,DDS_HISTORY_KEEP_ALL,0);
        dds_qset_resource_limits(qos,32768,1,32768);
        const dds_data_representation_id_t repr=DDS_DATA_REPRESENTATION_XCDR2; dds_qset_data_representation(qos,1,&repr);
        dds_qset_writer_batching(qos,o.batched);
        const bool duplex=o.role=="ping" || o.role=="pong";
        const char* out=duplex?(o.role=="ping"?"protocol/ping":"protocol/pong"):"protocol/data";
        const char* in=duplex?(o.role=="ping"?"protocol/pong":"protocol/ping"):"protocol/data";
        if(duplex || o.role=="pub") writer=dds_create_writer(participant,dds_create_topic(participant,&protocol_Frame_desc,out,nullptr,nullptr),qos,nullptr);
        if(duplex || o.role=="sub") reader=dds_create_reader(participant,dds_create_topic(participant,&protocol_Frame_desc,in,nullptr,nullptr),qos,nullptr);
        dds_delete_qos(qos); if(writer<0 || reader<0)throw std::runtime_error("endpoints");
    }
    ~CycloneEngine() override { if(loan)dds_return_loan(reader,&loan,1);if(participant>0)dds_delete(participant);if(domain>0)dds_delete(domain); }
    bool matched() override {
        static const uint32_t expect=[](){ const char* e=std::getenv("DDSZ_BENCH_EXPECT_MATCHES"); return e?uint32_t(std::stoul(e)):1u; }();
        dds_publication_matched_status_t pub{};dds_subscription_matched_status_t sub{};
        if(writer){dds_get_publication_matched_status(writer,&pub);if(pub.current_count<expect)return false;}
        if(reader){dds_get_subscription_matched_status(reader,&sub);if(sub.current_count<expect)return false;}return true;
    }
    void write(FrameView f) override {
        protocol_Frame sample{}; sample.seq=f.seq; sample.sent_ns=f.sent_ns;
        sample.payload._length=sample.payload._maximum=uint32_t(f.size);sample.payload._buffer=const_cast<uint8_t*>(f.data);
        if(dds_write(writer,&sample)<0)throw std::runtime_error("write");
    }
    bool take(FrameView& frame) override {
        if(loan){dds_return_loan(reader,&loan,1);loan=nullptr;}
        const auto n=dds_take(reader,&loan,&info,1,1);if(n<0)throw std::runtime_error("take");
        if(n==0)return false;if(!info.valid_data){dds_return_loan(reader,&loan,1);loan=nullptr;return false;}
        const auto& sample=*static_cast<protocol_Frame*>(loan);frame={sample.seq,sample.sent_ns,sample.payload._buffer,sample.payload._length};return true;
    }
    void flush() override { if(writer)dds_write_flush(writer); }
    bool acknowledgments() override { return dds_wait_for_acks(writer,DDS_SECS(10))==DDS_RETCODE_OK; }
};
Engine* createEngine(const Options& o){return new CycloneEngine(o);}
const char* engineName(){return "cyclonedds-0.10.5";}
