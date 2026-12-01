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
#include <fastdds/rtps/common/WriteParams.h>
#include <fastdds/rtps/common/Property.h>
#include <fastdds/rtps/attributes/BuiltinTransports.hpp>
#include <fastdds/rtps/attributes/ServerAttributes.h>
#include <fastrtps/utils/IPLocator.h>
#include <fastrtps/utils/md5.h>
#include <fastdds/dds/log/Log.hpp>
#include <fastdds/dds/domain/DomainParticipantListener.hpp>
#include <fastdds/rtps/participant/ParticipantDiscoveryInfo.h>
#include <fastdds/rtps/transport/shared_mem/SharedMemTransportDescriptor.h>
#include <fastdds/rtps/transport/TCPv4TransportDescriptor.h>
#include <fastdds/rtps/transport/UDPv4TransportDescriptor.h>
#include <fastdds/rtps/transport/UDPv6TransportDescriptor.h>
#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <chrono>
#include <thread>
#include <string>
#include <vector>
#include <algorithm>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps;
using namespace eprosima::fastrtps::rtps;

static bool g_xcdr2 = false;

struct Sample {
    uint32_t seq;
    uint32_t key;
    uint8_t baggage[8];
};

class SampleType : public TopicDataType {
public:
    SampleType() {
        setName("DdszSample");
        m_typeSize = 4 + 16;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        Sample* s = static_cast<Sample*>(data);
        if (payload->max_size < 20) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = g_xcdr2 ? 0x07 : 0x01; p[2] = 0x00; p[3] = 0x00;
        std::memcpy(p + 4, &s->seq, 4);
        std::memcpy(p + 8, &s->key, 4);
        std::memcpy(p + 12, s->baggage, 8);
        payload->length = 20;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 20) return false;
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && (p[1] == 0x01 || p[1] == 0x07))) return false;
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

struct KeyedSample {
    uint32_t id;
    uint32_t seq;
};

// DDS keyed type: the key is `id` (uint32). The KeyHash is the big-endian CDR
// serialization of the key field, zero-padded to 16 bytes (MD5 only when the
// serialized key exceeds 16 bytes or the writer forces it).
class KeyedSampleType : public TopicDataType {
public:
    KeyedSampleType() {
        setName("KeyedSample");
        m_typeSize = 4 + 8;
        m_isGetKeyDefined = true;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        KeyedSample* s = static_cast<KeyedSample*>(data);
        if (payload->max_size < 12) return false;
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00; // CDR_LE
        std::memcpy(p + 4, &s->id, 4);
        std::memcpy(p + 8, &s->seq, 4);
        payload->length = 12;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 12) return false;
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && (p[1] == 0x01 || p[1] == 0x07))) return false;
        KeyedSample* s = static_cast<KeyedSample*>(data);
        std::memcpy(&s->id, p + 4, 4);
        std::memcpy(&s->seq, p + 8, 4);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void* data) override {
        (void)data;
        return []() -> uint32_t { return 12; };
    }
    void* createData() override { return new KeyedSample(); }
    void deleteData(void* data) override { delete static_cast<KeyedSample*>(data); }
    bool getKey(void* data, InstanceHandle_t* handle, bool force_md5) override {
        if (!m_isGetKeyDefined) return false;
        KeyedSample* s = static_cast<KeyedSample*>(data);
        uint8_t key[4] = {
            (uint8_t)(s->id >> 24), (uint8_t)(s->id >> 16),
            (uint8_t)(s->id >> 8), (uint8_t)s->id };
        if (!force_md5 && sizeof(key) <= 16) {
            std::memset(handle->value, 0, 16);
            std::memcpy(handle->value, key, sizeof(key));
        } else {
            MD5 md5;
            md5.init();
            md5.update(key, sizeof(key));
            md5.finalize();
            std::memcpy(handle->value, md5.digest, 16);
        }
        return true;
    }
};

static constexpr size_t kLargeBytes = 100000;

struct LargeSample {
    uint32_t seq;
    uint8_t baggage[kLargeBytes];
};

class LargeType : public TopicDataType {
public:
    LargeType() {
        setName("LargeSample");
        m_typeSize = 4 + 4 + (uint32_t)kLargeBytes;
        m_isGetKeyDefined = false;
    }
    bool serialize(void* data, SerializedPayload_t* payload) override {
        LargeSample* s = static_cast<LargeSample*>(data);
        if (payload->max_size < 4 + 4 + kLargeBytes) {
            fprintf(stderr, "LARGE_SER short max=%u\n", payload->max_size);
            return false;
        }
        uint8_t* p = payload->data;
        p[0] = 0x00; p[1] = 0x01; p[2] = 0x00; p[3] = 0x00;
        std::memcpy(p + 4, &s->seq, 4);
        std::memcpy(p + 8, s->baggage, kLargeBytes);
        payload->length = 4 + 4 + (uint32_t)kLargeBytes;
        return true;
    }
    bool deserialize(SerializedPayload_t* payload, void* data) override {
        if (payload->length < 4 + 4 + kLargeBytes) {
            fprintf(stderr, "LARGE_DESER short len=%u max=%u\n", payload->length, payload->max_size);
            return false;
        }
        uint8_t* p = payload->data;
        if (!(p[0] == 0x00 && p[1] == 0x01)) {
            fprintf(stderr, "LARGE_DESER encap=%02x%02x len=%u first=", p[0], p[1], payload->length);
            for (int i = 0; i < 16 && i < (int)payload->length; i++) fprintf(stderr, "%02x", p[i]);
            fprintf(stderr, "\n");
            return false;
        }
        LargeSample* s = static_cast<LargeSample*>(data);
        std::memcpy(&s->seq, p + 4, 4);
        std::memcpy(s->baggage, p + 8, kLargeBytes);
        return true;
    }
    std::function<uint32_t()> getSerializedSizeProvider(void*) override {
        return []() -> uint32_t { return 4 + 4 + (uint32_t)kLargeBytes; };
    }
    void* createData() override { return new LargeSample(); }
    void deleteData(void* data) override { delete static_cast<LargeSample*>(data); }
    bool getKey(void*, InstanceHandle_t*, bool) override { return false; }
};

class DiscoveryListener : public DomainParticipantListener {
public:
    void on_participant_discovery(
            DomainParticipant*,
            eprosima::fastrtps::rtps::ParticipantDiscoveryInfo&& info) override {
        const auto& g = info.info.m_guid.guidPrefix.value;
        printf("FASTDDS_DISC status=%d prefix=%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x%02x endpoints=%08x meta=%zu def=%zu\n",
            (int)info.status, g[0],g[1],g[2],g[3],g[4],g[5],g[6],g[7],g[8],g[9],g[10],g[11],
            info.info.m_availableBuiltinEndpoints,
            info.info.metatraffic_locators.unicast.size(),
            info.info.default_locators.unicast.size());
        for (auto& l : info.info.metatraffic_locators.unicast) {
            printf("  FASTDDS_DISC_META kind=%d port=%u addr=%u.%u.%u.%u\n", l.kind, l.port, l.address[12],l.address[13],l.address[14],l.address[15]);
        }
        fflush(stdout);
    }
};

int main(int argc, char** argv) {
    std::string mode = argc > 1 ? argv[1] : "sub";
    int seconds = argc > 2 ? atoi(argv[2]) : 5;
    int domain = argc > 3 ? atoi(argv[3]) : 0;
    g_xcdr2 = getenv("FASTDDS_XCDR2") != nullptr;
    const bool reliable = getenv("FASTDDS_RELIABLE") != nullptr;
    const bool large = mode.rfind("large", 0) == 0;
    const bool keyed = mode.rfind("keyed", 0) == 0;

    if (getenv("FASTDDS_LOG") != nullptr) {
        eprosima::fastdds::dds::Log::SetVerbosity(eprosima::fastdds::dds::Log::Kind::Info);
    }
    DomainParticipantQos pqos = PARTICIPANT_QOS_DEFAULT;
    if (const char* ds = getenv("FASTDDS_DISCOVERY_SERVER")) {
        // Accept FastDDS's ROS_DISCOVERY_SERVER syntax: a semicolon-separated
        // server list whose positions define each server's default GUID
        // prefix (44.53.<id>.5f.45.50.52.4f.53.49.4d.41).
        eprosima::fastdds::rtps::RemoteServerList_t servers;
        if (eprosima::fastdds::rtps::load_environment_server_info(std::string(ds), servers)) {
            pqos.wire_protocol().builtin.discovery_config.discoveryProtocol =
                eprosima::fastrtps::rtps::DiscoveryProtocol::CLIENT;
            for (const auto& server : servers) {
                pqos.wire_protocol().builtin.discovery_config.m_DiscoveryServers.push_back(server);
            }
        }
    }
    if (const char* ds6 = getenv("FASTDDS_DISCOVERY_SERVER_V6")) {
        // FastDDS 2.6's environment parser only accepts IPv4 server locators,
        // so build an IPv6 server entry directly.
        std::string text(ds6);
        std::string addr = text;
        uint16_t port = 0;
        auto colon = text.rfind(':');
        if (colon != std::string::npos) {
            addr = text.substr(0, colon);
            port = (uint16_t)atoi(text.substr(colon + 1).c_str());
        }
        if (addr.size() >= 2 && addr.front() == '[' && addr.back() == ']') {
            addr = addr.substr(1, addr.size() - 2);
        }
        eprosima::fastrtps::rtps::RemoteServerAttributes server;
        eprosima::fastrtps::rtps::GuidPrefix_t prefix;
        if (eprosima::fastrtps::rtps::get_server_client_default_guidPrefix(0, prefix)) {
            server.guidPrefix = prefix;
        }
        eprosima::fastrtps::rtps::Locator_t locator;
        eprosima::fastrtps::rtps::IPLocator::setIPv6(locator, addr);
        locator.port = port;
        server.metatrafficUnicastLocatorList.push_back(locator);
        pqos.wire_protocol().builtin.discovery_config.discoveryProtocol =
            eprosima::fastrtps::rtps::DiscoveryProtocol::CLIENT;
        pqos.wire_protocol().builtin.discovery_config.m_DiscoveryServers.push_back(server);
    }
    if (const char* property = getenv("FASTDDS_PARTICIPANT_PROPERTY")) {
        Property prop(getenv("FASTDDS_PROPERTY_NAME") ? getenv("FASTDDS_PROPERTY_NAME") : "dds.test.participant", property);
        prop.propagate(true);
        pqos.properties().properties().push_back(prop);
    }
    if (getenv("FASTDDS_TCP_DS") != nullptr) {
        // Discovery and user traffic over TCP. The discovery server locator
        // uses FastDDS's TCPv4:[address]:port syntax in
        // FASTDDS_DISCOVERY_SERVER.
        pqos.transport().use_builtin_transports = false;
        pqos.transport().user_transports.clear();
        auto tcp = std::make_shared<eprosima::fastdds::rtps::TCPv4TransportDescriptor>();
        if (const char* tcp_port = getenv("FASTDDS_TCP_PORT")) {
            tcp->add_listener_port((uint16_t)atoi(tcp_port));
        }
        pqos.transport().user_transports.push_back(tcp);
    }
    if (getenv("FASTDDS_IPV6") != nullptr) {
        // IPv6-only transport, used with FASTDDS_DISCOVERY_SERVER_V6.
        pqos.transport().use_builtin_transports = false;
        pqos.transport().user_transports.clear();
        pqos.transport().user_transports.push_back(
            std::make_shared<eprosima::fastdds::rtps::UDPv6TransportDescriptor>());
    }
    if (getenv("FASTDDS_UDP_ONLY") != nullptr) {
        pqos.setup_transports(eprosima::fastdds::rtps::BuiltinTransports::UDPv4);
    }
    if (getenv("FASTDDS_LARGE_DATA") != nullptr) {
        // TCP for user data and SEDP, UDP only to bootstrap discovery.
        pqos.setup_transports(eprosima::fastdds::rtps::BuiltinTransports::LARGE_DATA);
        if (const char* tcp_port = getenv("FASTDDS_TCP_PORT")) {
            for (auto& t : pqos.transport().user_transports) {
                if (auto* tcp = dynamic_cast<eprosima::fastdds::rtps::TCPv4TransportDescriptor*>(t.get())) {
                    tcp->listening_ports.clear();
                    tcp->add_listener_port((uint16_t)atoi(tcp_port));
                }
            }
        }
        if (getenv("FASTDDS_NO_SHM") != nullptr) {
            auto& transports = pqos.transport().user_transports;
            transports.erase(
                std::remove_if(transports.begin(), transports.end(),
                    [](const std::shared_ptr<eprosima::fastdds::rtps::TransportDescriptorInterface>& d) {
                        return dynamic_cast<eprosima::fastdds::rtps::SharedMemTransportDescriptor*>(d.get()) != nullptr;
                    }),
                transports.end());
        }
    }
    if (getenv("FASTDDS_TLS_CA") != nullptr) {
        // UDP only bootstraps SPDP; SEDP and user data run over TLS/TCP.
        pqos.transport().use_builtin_transports = false;
        pqos.transport().user_transports.clear();
        auto udp = std::make_shared<eprosima::fastdds::rtps::UDPv4TransportDescriptor>();
        pqos.transport().user_transports.push_back(udp);
        auto tcp = std::make_shared<eprosima::fastdds::rtps::TCPv4TransportDescriptor>();
        tcp->apply_security = true;
        tcp->tls_config.verify_file = getenv("FASTDDS_TLS_CA");
        tcp->tls_config.cert_chain_file = getenv("FASTDDS_TLS_CERT");
        tcp->tls_config.private_key_file = getenv("FASTDDS_TLS_KEY");
        tcp->tls_config.add_verify_mode(
            eprosima::fastdds::rtps::TCPTransportDescriptor::TLSConfig::VERIFY_PEER);
        tcp->tls_config.add_verify_mode(
            eprosima::fastdds::rtps::TCPTransportDescriptor::TLSConfig::VERIFY_FAIL_IF_NO_PEER_CERT);
        if (const char* tcp_port = getenv("FASTDDS_TCP_PORT")) {
            tcp->add_listener_port((uint16_t)atoi(tcp_port));
        }
        pqos.transport().user_transports.push_back(tcp);
    }
    static DiscoveryListener listener;
    DomainParticipant* participant = DomainParticipantFactory::get_instance()->create_participant(
        domain, pqos, &listener, StatusMask::all());
    if (!participant) { fprintf(stderr, "create_participant failed\n"); return 1; }
    TypeSupport type(keyed
        ? static_cast<TopicDataType*>(new KeyedSampleType())
        : large
            ? static_cast<TopicDataType*>(new LargeType())
            : static_cast<TopicDataType*>(new SampleType()));
    if (type.register_type(participant) != ReturnCode_t::RETCODE_OK) { fprintf(stderr, "register_type failed\n"); return 1; }
    Topic* topic = keyed
        ? participant->create_topic("ddsz/keyed", "KeyedSample", TOPIC_QOS_DEFAULT)
        : large
            ? participant->create_topic("ddsz/large", "LargeSample", TOPIC_QOS_DEFAULT)
            : participant->create_topic("ddsz/interop", "DdszSample", TOPIC_QOS_DEFAULT);
    if (!topic) { fprintf(stderr, "create_topic failed\n"); return 1; }

    if (mode == "keyed-sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = 1024;
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0, disposed = 0, unregistered = 0;
        while (std::chrono::steady_clock::now() < end) {
            KeyedSample sample{}; SampleInfo info;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (!info.valid_data) {
                    KeyedSample key{};
                    if (reader->get_key_value(&key, info.instance_handle) == ReturnCode_t::RETCODE_OK) {
                        sample.id = key.id;
                    }
                    sample.seq = 0;
                }
                count++;
                if (info.instance_state == eprosima::fastdds::dds::NOT_ALIVE_DISPOSED_INSTANCE_STATE) {
                    disposed++;
                } else if (info.instance_state == eprosima::fastdds::dds::NOT_ALIVE_NO_WRITERS_INSTANCE_STATE) {
                    unregistered++;
                }
                printf("FASTDDS_KEYED id=%u seq=%u state=%u handle=", sample.id, sample.seq,
                        (unsigned)info.instance_state);
                for (int i = 0; i < 16; i++) printf("%02x", info.instance_handle.value[i]);
                printf("\n");
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        printf("FASTDDS_KEYED_SUB received=%llu disposed=%llu unregistered=%llu\n",
                (unsigned long long)count, (unsigned long long)disposed, (unsigned long long)unregistered);
        fflush(stdout);
    } else if (mode == "keyed-pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = 1024;
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint32_t seq = 0;
        while (std::chrono::steady_clock::now() < end) {
            for (uint32_t id = 1; id <= 3; id++) {
                KeyedSample sample{}; sample.id = id; sample.seq = seq++;
                writer->write(&sample);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        // Let the reliable writer drain before sending the control samples;
        // exiting while they are still queued would hide the dispose from a
        // slow reader.
        writer->wait_for_acknowledgments(eprosima::fastrtps::Duration_t(2, 0));
        std::this_thread::sleep_for(std::chrono::milliseconds(100));
        KeyedSample dispose_one{}; dispose_one.id = 1;
        InstanceHandle_t handle_one = writer->register_instance(&dispose_one);
        ReturnCode_t dispose_rc = writer->dispose(&dispose_one, handle_one);
        KeyedSample unregister_two{}; unregister_two.id = 2;
        InstanceHandle_t handle_two = writer->register_instance(&unregister_two);
        ReturnCode_t unregister_rc = writer->unregister_instance(&unregister_two, handle_two);
        printf("FASTDDS_KEYED_RC dispose_ok=%d unregister_ok=%d\n",
                dispose_rc == ReturnCode_t::RETCODE_OK, unregister_rc == ReturnCode_t::RETCODE_OK);
        printf("FASTDDS_KEYED_HANDLE id=1 handle=");
        for (int i = 0; i < 16; i++) printf("%02x", handle_one.value[i]);
        printf("\n");
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        printf("FASTDDS_KEYED_PUB wrote=%u disposed=1 unregistered=2\n", seq);
        fflush(stdout);
    } else if (mode == "sub" || mode == "large-sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        if (getenv("FASTDDS_DISABLE_POSITIVE_ACKS") != nullptr) {
            rq.reliable_reader_qos().disable_positive_ACKs.enabled = true;
        }
        if (g_xcdr2) {
            rq.type_consistency().representation.m_value = { eprosima::fastdds::dds::XCDR2_DATA_REPRESENTATION };
        }
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = large ? 8 : (reliable ? 1024 : 64);
        if (const char* property = getenv("FASTDDS_ENDPOINT_PROPERTY")) {
            Property prop(getenv("FASTDDS_PROPERTY_NAME") ? getenv("FASTDDS_PROPERTY_NAME") : "dds.test", property);
            prop.propagate(true);
            rq.properties().properties().push_back(prop);
        }
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0; uint32_t last = 0;
        while (std::chrono::steady_clock::now() < end) {
            if (large) {
                LargeSample sample; SampleInfo info;
                while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                    if (info.valid_data) { count++; last = sample.seq; }
                }
            } else {
                Sample sample; SampleInfo info;
                while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                    if (info.valid_data) { count++; last = sample.seq; }
                }
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        printf("FASTDDS_SUB received=%llu last_seq=%u\n", (unsigned long long)count, last);
        fflush(stdout);
    } else if (mode == "pub" || mode == "large-pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        if (getenv("FASTDDS_DISABLE_POSITIVE_ACKS") != nullptr) {
            wq.reliable_writer_qos().disable_positive_acks.enabled = true;
        }
        if (g_xcdr2) {
            wq.representation().m_value = { eprosima::fastdds::dds::XCDR2_DATA_REPRESENTATION };
        }
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = large ? 8 : (reliable ? 1024 : 64);
        if (const char* property = getenv("FASTDDS_ENDPOINT_PROPERTY")) {
            Property prop(getenv("FASTDDS_PROPERTY_NAME") ? getenv("FASTDDS_PROPERTY_NAME") : "dds.test", property);
            prop.propagate(true);
            wq.properties().properties().push_back(prop);
        }
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint32_t seq = 0;
        while (std::chrono::steady_clock::now() < end) {
            if (large) {
                LargeSample sample{}; sample.seq = seq;
                for (size_t i = 0; i < kLargeBytes; i++) sample.baggage[i] = (uint8_t)(i & 0xff);
                writer->write(&sample);
            } else {
                Sample sample{}; sample.seq = seq; sample.key = 0;
                for (int i = 0; i < 8; i++) sample.baggage[i] = (uint8_t)(i + 1);
                writer->write(&sample);
            }
            seq++;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        printf("FASTDDS_PUB wrote=%u\n", seq);
        fflush(stdout);
    } else if (mode == "wait-ack-pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS;
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = 16;
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        PublicationMatchedStatus matched;
        auto match_end = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (std::chrono::steady_clock::now() < match_end) {
            if (writer->get_publication_matched_status(matched) == ReturnCode_t::RETCODE_OK &&
                matched.current_count > 0) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        if (matched.current_count == 0) { fprintf(stderr, "no matched reader\n"); return 1; }
        const int rounds = seconds > 0 ? seconds : 200;
        std::vector<uint64_t> rtts;
        rtts.reserve((size_t)rounds);
        Sample sample{};
        for (int i = 0; i < rounds; i++) {
            sample.seq = (uint32_t)i;
            const auto t0 = std::chrono::steady_clock::now();
            if (!writer->write(&sample)) {
                fprintf(stderr, "write failed at round %d (matched=%d)\n", i, (int)matched.current_count);
                return 1;
            }
            if (writer->wait_for_acknowledgments(Duration_t(2, 0)) != ReturnCode_t::RETCODE_OK) {
                fprintf(stderr, "wait_for_acknowledgments failed at round %d\n", i);
                return 1;
            }
            rtts.push_back((uint64_t)std::chrono::duration_cast<std::chrono::microseconds>(
                std::chrono::steady_clock::now() - t0).count());
        }
        std::sort(rtts.begin(), rtts.end());
        uint64_t sum = 0;
        for (uint64_t rtt : rtts) sum += rtt;
        printf("FASTDDS_WAIT_ACK rounds=%d min=%lluus mean=%lluus p50=%lluus p99=%lluus max=%lluus\n",
            rounds,
            (unsigned long long)rtts.front(),
            (unsigned long long)(sum / rtts.size()),
            (unsigned long long)rtts[rtts.size() / 2],
            (unsigned long long)rtts[(rtts.size() * 99) / 100],
            (unsigned long long)rtts.back());
        fflush(stdout);
    } else if (mode == "identity-sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = 64;
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }
        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0; uint64_t related_count = 0;
        int64_t last_related_sn = 0;
        while (std::chrono::steady_clock::now() < end) {
            Sample sample; SampleInfo info;
            while (reader->take_next_sample(&sample, &info) == ReturnCode_t::RETCODE_OK) {
                if (!info.valid_data) continue;
                count++;
                const auto& related = info.related_sample_identity;
                const bool known = related.writer_guid() != GUID_t::unknown();
                const int64_t related_sn = ((int64_t)related.sequence_number().high << 32) |
                    related.sequence_number().low;
                const int64_t sample_sn = ((int64_t)info.sample_identity.sequence_number().high << 32) |
                    info.sample_identity.sequence_number().low;
                if (known) { related_count++; last_related_sn = related_sn; }
                printf("FASTDDS_IDENTITY_SUB seq=%u sample_sn=%lld related_sn=%lld related_known=%d\n",
                    sample.seq, (long long)sample_sn, (long long)related_sn, known ? 1 : 0);
                fflush(stdout);
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
        printf("FASTDDS_IDENTITY_SUB_DONE received=%llu related=%llu last_related_sn=%lld\n",
            (unsigned long long)count, (unsigned long long)related_count, (long long)last_related_sn);
        fflush(stdout);
    } else if (mode == "identity-pub") {
        Publisher* pub = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
        DataWriterQos wq = DATAWRITER_QOS_DEFAULT;
        wq.reliability().kind = reliable
            ? eprosima::fastdds::dds::RELIABLE_RELIABILITY_QOS
            : eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        wq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        wq.history().depth = 64;
        DataWriter* writer = pub->create_datawriter(topic, wq);
        if (!writer) { fprintf(stderr, "create_datawriter failed\n"); return 1; }
        auto match_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
        while (std::chrono::steady_clock::now() < match_deadline) {
            PublicationMatchedStatus pms{};
            writer->get_publication_matched_status(pms);
            if (pms.current_count > 0) break;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        Sample sample{}; sample.seq = 1; sample.key = 0;
        for (int i = 0; i < 8; i++) sample.baggage[i] = (uint8_t)(i + 1);
        WriteParams params;
        SampleIdentity related;
        related.writer_guid(writer->guid());
        related.sequence_number(SequenceNumber_t(0, 77));
        params.related_sample_identity(related);
        const bool ok = writer->write(&sample, params);
        printf("FASTDDS_IDENTITY_PUB wrote=%d related_sn=77\n", ok ? 1 : 0);
        fflush(stdout);
        // Give the datagram time to reach the peer before shutting down.
        std::this_thread::sleep_for(std::chrono::seconds(1));
    } else {
        fprintf(stderr, "mode must be sub, pub, large-sub, large-pub, identity-sub or identity-pub\n");
        return 1;
    }
    participant->delete_contained_entities();
    DomainParticipantFactory::get_instance()->delete_participant(participant);
    return 0;
}
