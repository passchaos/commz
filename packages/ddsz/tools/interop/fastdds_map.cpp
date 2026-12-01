// FastDDS 2.6.11 peer for the XTypes map interop check.
//
// Manual TopicDataType so FastDDS does not advertise TypeInformation; the
// type name and the CDR map layout are what matter. The payload is:
//
//   unsigned long id;
//   map<string, unsigned long> attrs;   // entry count, then key/value pairs
//
// Keys are serialized as CDR strings (u32 length including the NUL, bytes,
// NUL) and values as u32, with normal 4-byte alignment.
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
#include <fastdds/rtps/common/SerializedPayload.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <thread>
#include <string>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::rtps;

struct MapSample {
    uint32_t id;
    uint32_t count;
    struct Entry {
        std::string key;
        uint32_t value;
    } entries[4];
};

static size_t body_align(size_t payload_off) {
    return 4 + ((payload_off - 4 + 3) & ~static_cast<size_t>(3));
}

class MapType : public TopicDataType {
public:
    MapType() {
        setName("MapSample");
        m_typeSize = 256;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        MapSample* s = static_cast<MapSample*>(data);
        if (payload->max_size < 16) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00;
        size_t off = 4;
        std::memcpy(p + off, &s->id, 4); off += 4;
        std::memcpy(p + off, &s->count, 4); off += 4;
        for (uint32_t i = 0; i < s->count && i < 4; i++) {
            uint32_t len = static_cast<uint32_t>(s->entries[i].key.size() + 1);
            off = body_align(off);
            if (off + 4 + len > payload->max_size) return false;
            std::memcpy(p + off, &len, 4); off += 4;
            std::memcpy(p + off, s->entries[i].key.data(), s->entries[i].key.size());
            off += s->entries[i].key.size();
            p[off++] = 0;
            off = body_align(off);
            if (off + 4 > payload->max_size) return false;
            std::memcpy(p + off, &s->entries[i].value, 4); off += 4;
        }
        payload->length = static_cast<uint32_t>(off);
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 16) return false;
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && p[1] == 0x01)) return false;
        MapSample* s = static_cast<MapSample*>(data);
        size_t off = 4;
        std::memcpy(&s->id, p + off, 4); off += 4;
        std::memcpy(&s->count, p + off, 4); off += 4;
        if (s->count > 4) return false;
        for (uint32_t i = 0; i < s->count; i++) {
            off = body_align(off);
            if (off + 4 > payload->length) return false;
            uint32_t len;
            std::memcpy(&len, p + off, 4); off += 4;
            if (len == 0 || off + len > payload->length) return false;
            s->entries[i].key.assign(reinterpret_cast<char*>(p + off), len - 1);
            off += len;
            off = body_align(off);
            if (off + 4 > payload->length) return false;
            std::memcpy(&s->entries[i].value, p + off, 4); off += 4;
        }
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return 256; };
    }
    void* createData() override { return new MapSample(); }
    void deleteData(void* data) override { delete static_cast<MapSample*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        (void)data; (void)handle; (void)force_md5;
        return false;
    }
};

static void fillSample(MapSample& s, uint32_t seq) {
    s.id = seq;
    s.count = 2;
    s.entries[0].key = "alpha";
    s.entries[0].value = 1;
    s.entries[1].key = "beta";
    s.entries[1].value = 2;
}

int main(int argc, char** argv) {
    std::string mode = argc > 1 ? argv[1] : "sub";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    int domain = argc > 3 ? atoi(argv[3]) : 0;

    DomainParticipant* participant = DomainParticipantFactory::get_instance()->create_participant(
        domain, PARTICIPANT_QOS_DEFAULT);
    if (!participant) { fprintf(stderr, "create_participant failed\n"); return 1; }
    TypeSupport type(static_cast<TopicDataType*>(new MapType()));
    if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) {
        fprintf(stderr, "register_type failed\n");
        return 1;
    }
    Topic* topic = participant->create_topic("ddsz/map", "MapSample", TOPIC_QOS_DEFAULT);
    if (!topic) { fprintf(stderr, "create_topic failed\n"); return 1; }

    if (mode == "sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = 64;
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0, wrong = 0;
        uint32_t last = 0;
        while (std::chrono::steady_clock::now() < end) {
            MapSample sample; SampleInfo info;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (!info.valid_data) continue;
                count++;
                last = sample.id;
                if (sample.count != 2 ||
                    sample.entries[0].key != "alpha" || sample.entries[0].value != 1 ||
                    sample.entries[1].key != "beta" || sample.entries[1].value != 2) {
                    wrong++;
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        printf("FASTDDS_MAP_SUB received=%llu wrong=%llu last=%u\n",
            (unsigned long long)count, (unsigned long long)wrong, last);
        fflush(stdout);
    } else if (mode == "pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = 64;
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint32_t seq = 0;
        while (std::chrono::steady_clock::now() < end) {
            MapSample sample{};
            fillSample(sample, seq);
            writer->write(&sample);
            seq++;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        printf("FASTDDS_MAP_PUB wrote=%u\n", seq);
        fflush(stdout);
    } else {
        fprintf(stderr, "mode must be sub or pub\n");
        return 1;
    }
    participant->delete_contained_entities();
    DomainParticipantFactory::get_instance()->delete_participant(participant);
    return 0;
}
