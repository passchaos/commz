// FastDDS participant-profile interop fixture.
//
// Loads the same XML document as tools/interop/profile_peer.zig and creates
// the participant from the named profile with
// `create_participant_with_profile`, then publishes or subscribes raw samples.
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/subscriber/SampleInfo.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/dds/core/status/PublicationMatchedStatus.hpp>
#include <fastdds/rtps/common/SerializedPayload.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <thread>
#include <string>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::rtps;
using RC = eprosima::fastrtps::types::ReturnCode_t;

struct Sample {
    uint32_t seq;
    uint32_t key;
    uint8_t baggage[8];
};

class SampleType : public TopicDataType {
public:
    SampleType() {
        setName("ProfileSample");
        m_typeSize = 4 + 16;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        Sample* s = static_cast<Sample*>(data);
        if (payload->max_size < 20) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00; // CDR_LE
        std::memcpy(p + 4, &s->seq, 4);
        std::memcpy(p + 8, &s->key, 4);
        std::memcpy(p + 12, s->baggage, 8);
        payload->length = 20;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 20) return false;
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && p[1] == 0x01)) return false;
        Sample* s = static_cast<Sample*>(data);
        std::memcpy(&s->seq, p + 4, 4);
        std::memcpy(&s->key, p + 8, 4);
        std::memcpy(s->baggage, p + 12, 8);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return 20; };
    }
    void* createData() override { return new Sample(); }
    void deleteData(void* data) override { delete static_cast<Sample*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        (void)data; (void)handle; (void)force_md5;
        return false;
    }
};

int main(int argc, char** argv) {
    if (argc < 6) {
        std::fprintf(stderr, "usage: fastdds_profile_peer <pub|sub> <domain> <seconds> <xml> <profile>\n");
        return 2;
    }
    const std::string mode = argv[1];
    const DomainId_t domain = static_cast<DomainId_t>(std::atoi(argv[2]));
    const int seconds = std::atoi(argv[3]);
    const char* xml = argv[4];
    const char* profile = argv[5];

    auto factory = DomainParticipantFactory::get_instance();
    if (factory->load_XML_profiles_file(xml) != RC::RETCODE_OK) {
        std::fprintf(stderr, "FastDDS failed to load the profile document\n");
        return 1;
    }
    DomainParticipant* participant = factory->create_participant_with_profile(domain, profile);
    if (participant == nullptr) {
        std::fprintf(stderr, "FastDDS create_participant_with_profile failed\n");
        return 1;
    }
    TypeSupport type(static_cast<TopicDataType*>(new SampleType()));
    if (type.register_type(participant) != RC::RETCODE_OK) {
        std::fprintf(stderr, "register_type failed\n");
        return 1;
    }
    Topic* topic = participant->create_topic("ddsz/profile/interop", "ProfileSample", TOPIC_QOS_DEFAULT);
    if (topic == nullptr) {
        std::fprintf(stderr, "create_topic failed\n");
        return 1;
    }

    if (mode == "pub") {
        Publisher* publisher = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        if (publisher == nullptr) return 1;
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = BEST_EFFORT_RELIABILITY_QOS;
        wq.history().kind = KEEP_LAST_HISTORY_QOS;
        wq.history().depth = 64;
        DataWriter* writer = publisher->create_datawriter(topic, wq);
        if (writer == nullptr) {
            std::fprintf(stderr, "create_datawriter failed\n");
            return 1;
        }
        PublicationMatchedStatus matched{};
        for (int i = 0; i < 5000; ++i) {
            writer->get_publication_matched_status(matched);
            if (matched.current_count > 0) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        uint32_t seq = 0;
        const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        while (std::chrono::steady_clock::now() < end) {
            Sample sample{};
            sample.seq = seq;
            sample.key = 0x1234;
            std::memset(sample.baggage, static_cast<uint8_t>(seq), sizeof(sample.baggage));
            if (!writer->write(&sample)) {
                std::fprintf(stderr, "write failed\n");
                break;
            }
            ++seq;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        writer->get_publication_matched_status(matched);
        std::printf("FASTDDS_PROFILE_PUB written=%u matched=%d\n", seq, matched.current_count);
    } else if (mode == "sub") {
        Subscriber* subscriber = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        if (subscriber == nullptr) return 1;
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = KEEP_LAST_HISTORY_QOS;
        rq.history().depth = 1024;
        DataReader* reader = subscriber->create_datareader(topic, rq);
        if (reader == nullptr) {
            std::fprintf(stderr, "create_datareader failed\n");
            return 1;
        }
        uint64_t received = 0;
        uint64_t wrong = 0;
        uint32_t expected = 0;
        uint32_t last = 0;
        bool first = true;
        const auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        while (std::chrono::steady_clock::now() < end) {
            Sample sample{};
            SampleInfo info;
            while (reader->take_next_sample(&sample, &info) == RC::RETCODE_OK) {
                if (!info.valid_data) continue;
                ++received;
                if (sample.key != 0x1234) ++wrong;
                if (first) {
                    expected = sample.seq;
                    first = false;
                }
                if (sample.seq != expected) ++wrong;
                expected = sample.seq + 1;
                last = sample.seq;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        std::printf("FASTDDS_PROFILE_SUB received=%llu wrong=%llu last_seq=%u\n",
                static_cast<unsigned long long>(received),
                static_cast<unsigned long long>(wrong),
                last);
    } else {
        std::fprintf(stderr, "unknown mode '%s'\n", mode.c_str());
        return 2;
    }

    factory->delete_participant(participant);
    return 0;
}
