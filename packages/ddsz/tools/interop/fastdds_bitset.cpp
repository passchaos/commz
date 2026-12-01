// FastDDS 2.6.11 peer for the XTypes bitset interop check.
//
// The topic type is a manual TopicDataType so FastDDS does not advertise
// TypeInformation; endpoint matching falls back to the type name. The wire
// layout is the one fastddsgen emits for:
//
//   bitset MyBitset { bitfield<3> a; bitfield<1> b; bitfield<4>;
//                     bitfield<10> c; bitfield<12, short> d, e, f; };
//   struct BitsetSample { unsigned long seq; MyBitset flags; };
//
// Each named bitfield is serialized as its holder type (char, bool, unsigned
// short, short) with normal CDR alignment; the unnamed bitfield is skipped.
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

struct BitsetSample {
    uint32_t seq;
    int8_t a;
    bool b;
    uint16_t c;
    int16_t d;
    int16_t e;
    int16_t f;
};

static void fillForSeq(BitsetSample& s, uint32_t seq) {
    s.seq = seq;
    s.a = (int8_t)(seq & 0x7);
    s.b = (seq & 0x8) != 0;
    s.c = (uint16_t)(seq & 0x3FF);
    s.d = (int16_t)(seq & 0xFFF);
    s.e = (int16_t)((seq * 3) & 0xFFF);
    s.f = (int16_t)((seq * 5) & 0xFFF);
}

class BitsetType : public TopicDataType {
public:
    BitsetType() {
        setName("BitsetSample");
        m_typeSize = 4 + 4 + 10;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        BitsetSample* s = static_cast<BitsetSample*>(data);
        if (payload->max_size < 18) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00;
        std::memcpy(p + 4, &s->seq, 4);
        p[8] = (uint8_t)s->a;
        p[9] = s->b ? 1 : 0;
        std::memcpy(p + 10, &s->c, 2);
        std::memcpy(p + 12, &s->d, 2);
        std::memcpy(p + 14, &s->e, 2);
        std::memcpy(p + 16, &s->f, 2);
        payload->length = 18;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 18) return false;
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && p[1] == 0x01)) return false;
        BitsetSample* s = static_cast<BitsetSample*>(data);
        std::memcpy(&s->seq, p + 4, 4);
        s->a = (int8_t)p[8];
        s->b = p[9] != 0;
        std::memcpy(&s->c, p + 10, 2);
        std::memcpy(&s->d, p + 12, 2);
        std::memcpy(&s->e, p + 14, 2);
        std::memcpy(&s->f, p + 16, 2);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return 18; };
    }
    void* createData() override { return new BitsetSample(); }
    void deleteData(void* data) override { delete static_cast<BitsetSample*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        (void)data; (void)handle; (void)force_md5;
        return false;
    }
};

int main(int argc, char** argv) {
    std::string mode = argc > 1 ? argv[1] : "sub";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    int domain = argc > 3 ? atoi(argv[3]) : 0;
    const bool reliable = getenv("FASTDDS_RELIABLE") != nullptr;

    DomainParticipant* participant = nullptr;
    if (const char* profile = getenv("FASTDDS_PROFILE")) {
        participant = DomainParticipantFactory::get_instance()->create_participant_with_profile(
            domain, profile);
    } else {
        participant = DomainParticipantFactory::get_instance()->create_participant(
            domain, PARTICIPANT_QOS_DEFAULT);
    }
    if (!participant) { fprintf(stderr, "create_participant failed\n"); return 1; }
    TypeSupport type(static_cast<TopicDataType*>(new BitsetType()));
    if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) {
        fprintf(stderr, "register_type failed\n");
        return 1;
    }
    Topic* topic = participant->create_topic("ddsz/bitset", "BitsetSample", TOPIC_QOS_DEFAULT);
    if (!topic) { fprintf(stderr, "create_topic failed\n"); return 1; }

    if (mode == "sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = reliable ? 1024 : 64;
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0, wrong = 0;
        uint32_t last = 0;
        while (std::chrono::steady_clock::now() < end) {
            BitsetSample sample; SampleInfo info;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (!info.valid_data) continue;
                BitsetSample expected{};
                fillForSeq(expected, sample.seq);
                count++;
                last = sample.seq;
                if (sample.a != expected.a || sample.b != expected.b ||
                    sample.c != expected.c || sample.d != expected.d ||
                    sample.e != expected.e || sample.f != expected.f) {
                    wrong++;
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        printf("FASTDDS_BITSET_SUB received=%llu wrong=%llu last_seq=%u\n",
            (unsigned long long)count, (unsigned long long)wrong, last);
        fflush(stdout);
    } else if (mode == "pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = reliable ? 1024 : 64;
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint32_t seq = 0;
        while (std::chrono::steady_clock::now() < end) {
            BitsetSample sample{};
            fillForSeq(sample, seq);
            writer->write(&sample);
            seq++;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        printf("FASTDDS_BITSET_PUB wrote=%u\n", seq);
        fflush(stdout);
    } else {
        fprintf(stderr, "mode must be sub or pub\n");
        return 1;
    }
    participant->delete_contained_entities();
    DomainParticipantFactory::get_instance()->delete_participant(participant);
    return 0;
}
