#include "common.hpp"
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/rtps/transport/UDPv4TransportDescriptor.hpp>
#include <cstring>
using namespace eprosima::fastdds::dds;
using eprosima::fastdds::rtps::SerializedPayload_t;
using eprosima::fastdds::rtps::InstanceHandle_t;
struct Sample { FrameView view; std::vector<uint8_t> owned; };
class FrameType : public TopicDataType {
public:
    explicit FrameType(size_t size) { set_name("protocol::Frame"); max_serialized_type_size=uint32_t(24+size); }
    bool serialize(const void* const pointer, SerializedPayload_t& payload, DataRepresentationId_t) override {
        const auto& f=static_cast<const Sample*>(pointer)->view; if(payload.max_size<24+f.size)return false;
        const uint8_t header[4]={0,7,0,0}; std::memcpy(payload.data,header,4);
        std::memcpy(payload.data+4,&f.seq,8); std::memcpy(payload.data+12,&f.sent_ns,8);
        const uint32_t length=uint32_t(f.size); std::memcpy(payload.data+20,&length,4); std::memcpy(payload.data+24,f.data,f.size);
        payload.length=uint32_t(24+f.size); payload.encapsulation=7; return true;
    }
    bool deserialize(SerializedPayload_t& payload, void* pointer) override {
        if(payload.length<24 || payload.data[0]!=0 || payload.data[1]!=7)return false;
        auto& sample=*static_cast<Sample*>(pointer); uint32_t size; std::memcpy(&size,payload.data+20,4);
        if(size!=payload.length-24)return false;
        std::memcpy(&sample.view.seq,payload.data+4,8); std::memcpy(&sample.view.sent_ns,payload.data+12,8);
        sample.owned.resize(size); std::memcpy(sample.owned.data(),payload.data+24,size);
        sample.view.data=sample.owned.data(); sample.view.size=size; return true;
    }
    uint32_t calculate_serialized_size(const void* const data,DataRepresentationId_t) override { return uint32_t(24+static_cast<const Sample*>(data)->view.size); }
    void* create_data() override { return new Sample; }
    void delete_data(void* p) override { delete static_cast<Sample*>(p); }
    bool compute_key(SerializedPayload_t&,InstanceHandle_t&,bool) override { return false; }
    bool compute_key(const void* const,InstanceHandle_t&,bool) override { return false; }
};
class FastEngine : public Engine {
    DomainParticipant* participant{}; DataWriter* writer{}; DataReader* reader{}; Sample sample;
public:
    explicit FastEngine(const Options& o) {
        auto factory=DomainParticipantFactory::get_instance(); auto qos=PARTICIPANT_QOS_DEFAULT;
        qos.transport().use_builtin_transports=false;
        auto udp=std::make_shared<eprosima::fastdds::rtps::UDPv4TransportDescriptor>();
        uint32_t rcvbuf=4u*1024u*1024u; if(const char* e=std::getenv("DDSZ_BENCH_RCVBUF")) rcvbuf=uint32_t(std::stoul(e));
        udp->interfaceWhiteList={"127.0.0.1"}; udp->sendBufferSize=4*1024*1024; udp->receiveBufferSize=rcvbuf; udp->maxMessageSize=32768;
        qos.transport().user_transports.push_back(udp); { uint16_t pid=(o.role=="pub" || o.role=="ping")?0:1; if(const char* e=std::getenv("DDSZ_BENCH_PARTICIPANT_ID")) pid=uint16_t(std::stoul(e)); qos.wire_protocol().participant_id=pid; }
        participant=factory->create_participant(o.domain,qos); if(!participant)throw std::runtime_error("participant");
        TypeSupport support(new FrameType(o.bytes)); if(support.register_type(participant)!=RETCODE_OK)throw std::runtime_error("register type");
        auto wq=DATAWRITER_QOS_DEFAULT; auto rq=DATAREADER_QOS_DEFAULT;
        wq.reliability().kind=rq.reliability().kind=o.reliable?RELIABLE_RELIABILITY_QOS:BEST_EFFORT_RELIABILITY_QOS;
        wq.reliability().max_blocking_time={10,0}; rq.reliability().max_blocking_time={10,0};
        if(std::getenv("DDSZ_BENCH_KEEP_LAST")) { wq.history().kind=rq.history().kind=KEEP_LAST_HISTORY_QOS; wq.history().depth=rq.history().depth=1; }
        else wq.history().kind=rq.history().kind=KEEP_ALL_HISTORY_QOS;
        wq.resource_limits().max_samples=rq.resource_limits().max_samples=32768;
        wq.resource_limits().max_samples_per_instance=rq.resource_limits().max_samples_per_instance=32768;
        wq.resource_limits().allocated_samples=rq.resource_limits().allocated_samples=32768;
        wq.representation().m_value=rq.representation().m_value={XCDR2_DATA_REPRESENTATION}; wq.data_sharing().off(); rq.data_sharing().off();
        if(o.batched) wq.publish_mode().kind=ASYNCHRONOUS_PUBLISH_MODE;
        auto publisher=participant->create_publisher(PUBLISHER_QOS_DEFAULT); auto subscriber=participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        const bool duplex=o.role=="ping" || o.role=="pong";
        const std::string out=duplex?(o.role=="ping"?"protocol/ping":"protocol/pong"):"protocol/data";
        const std::string in=duplex?(o.role=="ping"?"protocol/pong":"protocol/ping"):"protocol/data";
        if(duplex || o.role=="pub") writer=publisher->create_datawriter(participant->create_topic(out,support.get_type_name(),TOPIC_QOS_DEFAULT),wq);
        if(duplex || o.role=="sub") reader=subscriber->create_datareader(participant->create_topic(in,support.get_type_name(),TOPIC_QOS_DEFAULT),rq);
        if((!writer && !reader) || (duplex && (!writer || !reader)))throw std::runtime_error("endpoints");
        sample.owned.reserve(o.bytes);
    }
    ~FastEngine() override { if(participant){participant->delete_contained_entities();DomainParticipantFactory::get_instance()->delete_participant(participant);} }
    bool matched() override { static const int expect=[](){ const char* e=std::getenv("DDSZ_BENCH_EXPECT_MATCHES"); return e?std::stoi(e):1; }(); PublicationMatchedStatus w; SubscriptionMatchedStatus r; if(writer){writer->get_publication_matched_status(w);if(w.current_count<expect)return false;}if(reader){reader->get_subscription_matched_status(r);if(r.current_count<expect)return false;}return true; }
    void write(FrameView frame) override { Sample value; value.view=frame; const auto code=writer->write(&value); if(code!=RETCODE_OK)throw std::runtime_error("write return code "+std::to_string(code)); }
    bool take(FrameView& frame) override { SampleInfo info; if(reader->take_next_sample(&sample,&info)==RETCODE_OK && info.valid_data){frame=sample.view;return true;}return false; }
    void flush() override {}
    bool acknowledgments() override { return writer->wait_for_acknowledgments({10,0})==RETCODE_OK; }
};
Engine* createEngine(const Options& o){return new FastEngine(o);}
const char* engineName(){return "fastdds-3.6.2";}
