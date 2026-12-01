// FastDDS benchmark peer for the ddsz-bench harness.
//
// Topics and type names match `bench/bench.zig` so either implementation can
// act as the ping/pong peer or the throughput publisher/subscriber:
//
//   latency-pong <seconds> <domain>          reader ddsz/bench/xping -> writer ddsz/bench/xpong
//   latency-ping <samples> <domain>          writer ddsz/bench/xping <- reader ddsz/bench/xpong
//   throughput-sub <seconds> <domain>        reader ddsz/bench/throughput
//   throughput-pub <seconds> <domain> <bytes> writer ddsz/bench/throughput
//
// User data is forced onto UDPv4: FastDDS otherwise uses shared memory, which
// ddsz does not implement and which would not be an RTPS-protocol comparison.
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
#include <fastdds/rtps/attributes/BuiltinTransports.hpp>
#include <fastdds/rtps/common/SerializedPayload.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <chrono>
#include <thread>
#include <vector>
#include <algorithm>
#include <atomic>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::rtps;

static size_t g_payload_bytes = 256;

static int64_t monotonicNs() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

struct BenchPing {
    uint8_t bytes[12];
};

class BenchPingType : public TopicDataType {
public:
    BenchPingType() {
        setName("BenchPing");
        m_typeSize = 12;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        if (payload->max_size < 12) return false;
        std::memcpy(payload->data, static_cast<BenchPing*>(data)->bytes, 12);
        payload->length = 12;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 12) return false;
        std::memcpy(static_cast<BenchPing*>(data)->bytes, payload->data, 12);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return 12; };
    }
    void* createData() override { return new BenchPing(); }
    void deleteData(void* data) override { delete static_cast<BenchPing*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        (void)data; (void)handle; (void)force_md5;
        return false;
    }
};

struct BenchSample {
    uint32_t seq;
};

class BenchSampleType : public TopicDataType {
public:
    BenchSampleType() {
        setName("BenchSample");
        m_typeSize = static_cast<uint32_t>(4 + g_payload_bytes);
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        if (payload->max_size < 4 + g_payload_bytes) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00; // CDR_LE
        uint32_t seq = static_cast<BenchSample*>(data)->seq;
        std::memcpy(p + 4, &seq, 4);
        if (g_payload_bytes > 8) std::memset(p + 8, 0xab, g_payload_bytes - 8);
        payload->length = static_cast<uint32_t>(4 + g_payload_bytes);
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 8) return false;
        std::memcpy(&static_cast<BenchSample*>(data)->seq, payload->data + 4, 4);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return static_cast<uint32_t>(4 + g_payload_bytes); };
    }
    void* createData() override { return new BenchSample(); }
    void deleteData(void* data) override { delete static_cast<BenchSample*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        (void)data; (void)handle; (void)force_md5;
        return false;
    }
};

static DataReaderQos readerQos(bool reliable) {
    DataReaderQos qos = DATAREADER_QOS_DEFAULT;
    qos.reliability().kind = reliable ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
                                      : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
    qos.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
    qos.history().depth = reliable ? 32768 : 1024;
    return qos;
}

static DataWriterQos writerQos(bool reliable) {
    DataWriterQos qos = DATAWRITER_QOS_DEFAULT;
    qos.reliability().kind = reliable ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
                                      : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
    qos.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
    qos.history().depth = reliable ? 32768 : 1;
    return qos;
}

static bool matched(DataWriter* writer, DataReader* reader) {
    PublicationMatchedStatus pub;
    SubscriptionMatchedStatus sub;
    writer->get_publication_matched_status(pub);
    reader->get_subscription_matched_status(sub);
    return pub.current_count > 0 && sub.current_count > 0;
}

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: fastdds_bench <latency-pong|latency-ping|throughput-sub|throughput-pub> <arg> <domain> [bytes]\n");
        return 2;
    }
    std::string mode = argv[1];
    const char* arg2 = argv[2];
    const uint32_t domain = argc > 3 ? (uint32_t)strtoul(argv[3], nullptr, 10) : 0;
    if (argc > 4) g_payload_bytes = (size_t)strtoull(argv[4], nullptr, 10);
    const bool reliable = getenv("FASTDDS_RELIABLE") != nullptr;

    DomainParticipantQos pqos = PARTICIPANT_QOS_DEFAULT;
    pqos.setup_transports(eprosima::fastdds::rtps::BuiltinTransports::UDPv4);
    DomainParticipant* participant =
            DomainParticipantFactory::get_instance()->create_participant(domain, pqos);
    if (!participant) { fprintf(stderr, "create_participant failed\n"); return 1; }

    if (mode == "latency-pong") {
        const uint64_t seconds = strtoull(arg2, nullptr, 10);
        TypeSupport type(new BenchPingType());
        if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) return 1;
        Topic* in_topic = participant->create_topic("ddsz/bench/xping", "BenchPing", TOPIC_QOS_DEFAULT);
        Topic* out_topic = participant->create_topic("ddsz/bench/xpong", "BenchPing", TOPIC_QOS_DEFAULT);
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataReader* reader = sub->create_datareader(in_topic, readerQos(reliable));
        DataWriter* writer = pub->create_datawriter(out_topic, writerQos(reliable));
        if (!reader || !writer) { fprintf(stderr, "create endpoints failed\n"); return 1; }
        const int64_t deadline = monotonicNs() + (int64_t)seconds * 1000000000LL;
        BenchPing sample; SampleInfo info;
        // Busy-poll like ddsz's pong-sync: sleeping between polls would add
        // scheduler wakeup latency to the measurement.
        uint32_t spins = 0;
        while (true) {
            bool got = false;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (info.valid_data) { writer->write(&sample); got = true; }
            }
            if (!got) {
                spins++;
                if ((spins & 0x3FF) == 0 && monotonicNs() >= deadline) break;
                std::atomic_signal_fence(std::memory_order_seq_cst);
            }
        }
        printf("FASTDDS_BENCH pong done\n");
        fflush(stdout);
        return 0;
    }

    if (mode == "latency-ping") {
        const uint64_t samples = strtoull(arg2, nullptr, 10);
        TypeSupport type(new BenchPingType());
        if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) return 1;
        Topic* out_topic = participant->create_topic("ddsz/bench/xping", "BenchPing", TOPIC_QOS_DEFAULT);
        Topic* in_topic = participant->create_topic("ddsz/bench/xpong", "BenchPing", TOPIC_QOS_DEFAULT);
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataWriter* writer = pub->create_datawriter(out_topic, writerQos(reliable));
        DataReader* reader = sub->create_datareader(in_topic, readerQos(reliable));
        if (!reader || !writer) { fprintf(stderr, "create endpoints failed\n"); return 1; }
        const int64_t match_deadline = monotonicNs() + 5000000000LL;
        while (!matched(writer, reader) && monotonicNs() < match_deadline) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        if (!matched(writer, reader)) { fprintf(stderr, "match timeout\n"); return 1; }

        std::vector<int64_t> rtts(samples);
        BenchPing ping; ping.bytes[0] = 0; ping.bytes[1] = 1; ping.bytes[2] = 0; ping.bytes[3] = 0;
        BenchPing reply; SampleInfo info;
        for (uint64_t n = 0; n < samples; n++) {
            const int64_t t0 = monotonicNs();
            std::memcpy(ping.bytes + 4, &t0, 8);
            writer->write(&ping);
            bool got = false;
            const int64_t deadline = t0 + 2000000000LL;
            while (!got) {
                while (reader->take_next_sample(&reply, &info) == ReturnCode_t::RETCODE_OK) {
                    if (info.valid_data) { got = true; break; }
                }
                if (!got && monotonicNs() > deadline) { fprintf(stderr, "timeout at sample %llu\n", (unsigned long long)n); return 1; }
            }
            rtts[n] = monotonicNs() - t0;
        }
        std::sort(rtts.begin(), rtts.end());
        int64_t sum = 0;
        for (int64_t v : rtts) sum += v;
        const double p50 = rtts[rtts.size() / 2] / 1000.0;
        const double p99 = rtts[(rtts.size() * 99) / 100] / 1000.0;
        printf("FASTDDS_BENCH latency samples=%llu min=%.2fus mean=%.2fus p50=%.2fus p99=%.2fus max=%.2fus\n",
                (unsigned long long)samples, rtts.front() / 1000.0,
                (double)sum / (double)samples / 1000.0, p50, p99, rtts.back() / 1000.0);
        fflush(stdout);
        return 0;
    }

    if (mode == "throughput-sub") {
        const uint64_t seconds = strtoull(arg2, nullptr, 10);
        TypeSupport type(new BenchSampleType());
        if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) return 1;
        Topic* topic = participant->create_topic("ddsz/bench/throughput", "BenchSample", TOPIC_QOS_DEFAULT);
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReader* reader = sub->create_datareader(topic, readerQos(reliable));
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        const int64_t deadline = monotonicNs() + (int64_t)seconds * 1000000000LL;
        BenchSample sample; SampleInfo info;
        uint64_t count = 0;
        uint32_t spins = 0;
        while (true) {
            bool got = false;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (info.valid_data) { count++; got = true; }
            }
            if (!got) {
                spins++;
                if ((spins & 0x3FF) == 0 && monotonicNs() >= deadline) break;
                std::atomic_signal_fence(std::memory_order_seq_cst);
            }
        }
        printf("FASTDDS_BENCH throughput-sub received=%llu payload=%zu\n",
                (unsigned long long)count, g_payload_bytes);
        fflush(stdout);
        return 0;
    }

    if (mode == "throughput-pub") {
        const uint64_t seconds = strtoull(arg2, nullptr, 10);
        TypeSupport type(new BenchSampleType());
        if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) return 1;
        Topic* topic = participant->create_topic("ddsz/bench/throughput", "BenchSample", TOPIC_QOS_DEFAULT);
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriter* writer = pub->create_datawriter(topic, writerQos(reliable));
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        const int64_t match_deadline = monotonicNs() + 5000000000LL;
        while (monotonicNs() < match_deadline) {
            PublicationMatchedStatus status;
            writer->get_publication_matched_status(status);
            if (status.current_count > 0) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        const int64_t start = monotonicNs();
        const int64_t deadline = start + (int64_t)seconds * 1000000000LL;
        BenchSample sample{}; sample.seq = 0;
        uint64_t written = 0;
        uint64_t failed = 0;
        while (monotonicNs() < deadline) {
            for (int i = 0; i < 64; i++) {
                sample.seq++;
                // FastDDS 2.6's DataWriter::write(void*) returns bool.
                if (!writer->write(&sample)) { failed++; break; }
                written++;
            }
        }
        if (failed) fprintf(stderr, "write failures=%llu\n", (unsigned long long)failed);
        const double elapsed = (double)(monotonicNs() - start) / 1e9;
        printf("FASTDDS_BENCH throughput-pub written=%llu payload=%zu elapsed=%.3fs rate=%.0f samples/s bandwidth=%.1f MiB/s\n",
                (unsigned long long)written, g_payload_bytes, elapsed, written / elapsed,
                (double)written * (double)(4 + g_payload_bytes) / elapsed / (1024.0 * 1024.0));
        fflush(stdout);
        return 0;
    }

    fprintf(stderr, "unknown mode: %s\n", mode.c_str());
    return 2;
}
