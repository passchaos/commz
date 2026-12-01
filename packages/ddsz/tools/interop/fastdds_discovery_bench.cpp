// FastDDS discovery convergence oracle.
//
// Creates two participants in one process, a writer and a reader, and
// measures the time until both report a matched endpoint. Mirrors
// `ddsz-bench discovery` so the numbers are directly comparable.
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/topic/TopicDataType.hpp>
#include <fastdds/rtps/attributes/BuiltinTransports.hpp>
#include <fastdds/dds/log/Log.hpp>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

using namespace eprosima::fastdds::dds;
using RC = eprosima::fastrtps::types::ReturnCode_t;

struct BenchSample {
    uint32_t seq;
};

class BenchSampleType : public TopicDataType {
public:
    BenchSampleType() {
        setName("BenchSample");
        m_typeSize = 4 + 4;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, eprosima::fastrtps::rtps::SerializedPayload_t* payload) override {
        auto* sample = static_cast<BenchSample*>(data);
        if (payload->max_size < 8) return false;
        payload->data[0] = 0x00;
        payload->data[1] = 0x01;
        payload->data[2] = 0x00;
        payload->data[3] = 0x00;
        std::memcpy(payload->data + 4, &sample->seq, 4);
        payload->length = 8;
        return true;
    }
    bool deserialize(eprosima::fastrtps::rtps::SerializedPayload_t* payload, void* data) override {
        if (payload->length < 8) return false;
        std::memcpy(&static_cast<BenchSample*>(data)->seq, payload->data + 4, 4);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void*) override {
        return []() -> uint32_t { return 8; };
    }
    void* createData() override { return new BenchSample(); }
    void deleteData(void* data) override { delete static_cast<BenchSample*>(data); }
    bool getKey(void*, eprosima::fastrtps::rtps::InstanceHandle_t*, bool) override { return false; }
};

static bool run_once(int domain, double* elapsed_ms) {
    auto* factory = DomainParticipantFactory::get_instance();
    auto start = std::chrono::steady_clock::now();

    DomainParticipantQos pqos = PARTICIPANT_QOS_DEFAULT;
    // The ddsz measurement uses UDP only and no shared memory.
    pqos.setup_transports(eprosima::fastdds::rtps::BuiltinTransports::UDPv4);
    DomainParticipant* p1 = factory->create_participant(domain, pqos);
    DomainParticipant* p2 = factory->create_participant(domain, pqos);
    if (!p1 || !p2) return false;

    TypeSupport type(new BenchSampleType());
    type.register_type(p1);
    type.register_type(p2);
    Topic* t1 = p1->create_topic("ddsz/bench/discovery", "BenchSample", TOPIC_QOS_DEFAULT);
    Topic* t2 = p2->create_topic("ddsz/bench/discovery", "BenchSample", TOPIC_QOS_DEFAULT);
    if (!t1 || !t2) return false;
    Publisher* publisher = p1->create_publisher(PUBLISHER_QOS_DEFAULT);
    Subscriber* subscriber = p2->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
    if (!publisher || !subscriber) return false;
    DataWriter* writer = publisher->create_datawriter(t1, DATAWRITER_QOS_DEFAULT);
    DataReader* reader = subscriber->create_datareader(t2, DATAREADER_QOS_DEFAULT);
    if (!writer || !reader) return false;

    bool ok = false;
    const auto deadline = start + std::chrono::seconds(10);
    while (std::chrono::steady_clock::now() < deadline) {
        PublicationMatchedStatus pub_status{};
        SubscriptionMatchedStatus sub_status{};
        writer->get_publication_matched_status(pub_status);
        reader->get_subscription_matched_status(sub_status);
        if (pub_status.current_count >= 1 && sub_status.current_count >= 1) {
            auto elapsed = std::chrono::steady_clock::now() - start;
            *elapsed_ms = std::chrono::duration<double, std::milli>(elapsed).count();
            ok = true;
            break;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }

    subscriber->delete_datareader(reader);
    publisher->delete_datawriter(writer);
    p1->delete_topic(t1);
    p2->delete_topic(t2);
    p1->delete_publisher(publisher);
    p2->delete_subscriber(subscriber);
    factory->delete_participant(p2);
    factory->delete_participant(p1);
    return ok;
}

int main(int argc, char** argv) {
    int domain = argc > 1 ? atoi(argv[1]) : 0;
    int runs = argc > 2 ? atoi(argv[2]) : 10;
    std::vector<double> samples;
    for (int i = 0; i < runs; i++) {
        double ms = 0;
        if (!run_once(domain, &ms)) {
            fprintf(stderr, "discovery timed out\n");
            return 1;
        }
        printf("RESULT discovery matched_ms=%.1f\n", ms);
        samples.push_back(ms);
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
    }
    std::sort(samples.begin(), samples.end());
    printf("RESULT discovery median_ms=%.1f min_ms=%.1f max_ms=%.1f\n",
        samples[samples.size() / 2], samples.front(), samples.back());
    return 0;
}
