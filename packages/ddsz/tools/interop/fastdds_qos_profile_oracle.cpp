// FastDDS QoS XML profile oracle.
//
// Loads a profile document with FastDDS and prints the normalized writer QoS
// values that ddsz also parses. The output is compared against
// `ddsz-tool qos-profile <file> <profile>` by
// run_fastdds_qos_profile_interop.sh.
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/publisher/qos/DataWriterQos.hpp>
#include <fastdds/rtps/attributes/BuiltinTransports.hpp>
#include <cstdio>
#include <iomanip>
#include <iostream>

using namespace eprosima::fastdds::dds;
using RC = eprosima::fastrtps::types::ReturnCode_t;

static const char* reliabilityName(ReliabilityQosPolicyKind kind) {
    switch (kind) {
        case BEST_EFFORT_RELIABILITY_QOS: return "BEST_EFFORT";
        case RELIABLE_RELIABILITY_QOS: return "RELIABLE";
        default: return "UNKNOWN";
    }
}

static const char* durabilityName(DurabilityQosPolicyKind kind) {
    switch (kind) {
        case VOLATILE_DURABILITY_QOS: return "VOLATILE";
        case TRANSIENT_LOCAL_DURABILITY_QOS: return "TRANSIENT_LOCAL";
        case TRANSIENT_DURABILITY_QOS: return "TRANSIENT";
        case PERSISTENT_DURABILITY_QOS: return "PERSISTENT";
        default: return "UNKNOWN";
    }
}

static const char* publishModeName(PublishModeQosPolicyKind kind) {
    switch (kind) {
        case SYNCHRONOUS_PUBLISH_MODE: return "SYNCHRONOUS";
        case ASYNCHRONOUS_PUBLISH_MODE: return "ASYNCHRONOUS";
        default: return "UNKNOWN";
    }
}

static const char* livelinessName(LivelinessQosPolicyKind kind) {
    switch (kind) {
        case AUTOMATIC_LIVELINESS_QOS: return "AUTOMATIC";
        case MANUAL_BY_PARTICIPANT_LIVELINESS_QOS: return "MANUAL_BY_PARTICIPANT";
        case MANUAL_BY_TOPIC_LIVELINESS_QOS: return "MANUAL_BY_TOPIC";
        default: return "UNKNOWN";
    }
}

static void printDuration(const Duration_t& duration) {
    std::cout << duration.seconds << "." << std::setw(9) << std::setfill('0') << duration.nanosec
              << std::setfill(' ');
}

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "usage: fastdds_qos_profile_oracle <xml> <profile>\n";
        return 2;
    }
    auto factory = DomainParticipantFactory::get_instance();
    if (factory->load_XML_profiles_file(argv[1]) != RC::RETCODE_OK) {
        std::cerr << "FastDDS failed to load the profile document\n";
        return 1;
    }
    DomainParticipantQos pqos = PARTICIPANT_QOS_DEFAULT;
    // The oracle only parses XML; UDPv4 avoids shared-memory resources that a
    // concurrently exiting FastDDS process may still hold.
    pqos.setup_transports(eprosima::fastdds::rtps::BuiltinTransports::UDPv4);
    DomainParticipant* participant = factory->create_participant(199, pqos);
    if (participant == nullptr) {
        std::cerr << "FastDDS participant creation failed\n";
        return 1;
    }
    Publisher* publisher = participant->create_publisher(PUBLISHER_QOS_DEFAULT);
    if (publisher == nullptr) return 1;
    DataWriterQos qos;
    if (publisher->get_datawriter_qos_from_profile(argv[2], qos) != RC::RETCODE_OK) {
        std::cerr << "FastDDS profile not found\n";
        return 1;
    }
    std::cout << "writer reliability=" << reliabilityName(qos.reliability().kind)
              << " max_block=";
    printDuration(qos.reliability().max_blocking_time);
    std::cout << " durability=" << durabilityName(qos.durability().kind)
              << " deadline=";
    printDuration(qos.deadline().period);
    std::cout << " latency=";
    printDuration(qos.latency_budget().duration);
    std::cout << " lifespan=";
    printDuration(qos.lifespan().duration);
    std::cout << " liveliness=" << livelinessName(qos.liveliness().kind)
              << " lease=";
    printDuration(qos.liveliness().lease_duration);
    std::cout << " user_data=";
    for (size_t i = 0; i < qos.user_data().size(); ++i) {
        if (i != 0) std::cout << ",";
        std::cout << (int)qos.user_data()[i];
    }
    std::cout << " dpa=" << (qos.reliable_writer_qos().disable_positive_acks.enabled ? "true" : "false")
              << " publish_mode=" << publishModeName(qos.publish_mode().kind)
              << "\n";
    factory->delete_participant(participant);
    return 0;
}
