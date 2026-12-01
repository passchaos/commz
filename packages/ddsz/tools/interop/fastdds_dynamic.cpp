// FastDDS 2.6.11 dynamic-type pub/sub fixture for the TypeObject-encoding
// fallback check. DynamicPubSubType advertises TypeInformation using
// FastDDS's XTypes 1.2 TypeObject layout (no XCDR2 delimiter headers), which
// ddsz cannot parse with its strict XTypes 1.3 parsers. The endpoints still
// share the type name "DynSample", so ddsz falls back to name matching.
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/publisher/Publisher.hpp>
#include <fastdds/dds/publisher/DataWriter.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/subscriber/SampleInfo.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastrtps/types/DynamicTypeBuilderFactory.h>
#include <fastrtps/types/DynamicTypeBuilder.h>
#include <fastrtps/types/DynamicType.h>
#include <fastrtps/types/DynamicDataFactory.h>
#include <fastrtps/types/DynamicData.h>
#include <fastrtps/types/DynamicPubSubType.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <string>
#include <thread>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::types;

int main(int argc, char** argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 5;
    int domain = argc > 2 ? atoi(argv[2]) : 0;
    std::string mode = argc > 3 ? argv[3] : "pub";

    DomainParticipant* participant = DomainParticipantFactory::get_instance()->create_participant(
        domain, PARTICIPANT_QOS_DEFAULT);
    if (!participant) { fprintf(stderr, "create_participant failed\n"); return 1; }

    auto* factory = DynamicTypeBuilderFactory::get_instance();
    auto* builder = factory->create_struct_builder();
    builder->set_name("DynSample");
    auto u32 = factory->create_uint32_type();
    builder->add_member(0, "seq", u32);
    builder->add_member(1, "key", u32);
    auto type = builder->build();
    if (!type) { fprintf(stderr, "build type failed\n"); return 1; }

    TypeSupport type_support(new DynamicPubSubType(type));
    if (type_support.register_type(participant) != ReturnCode_t::RETCODE_OK) {
        fprintf(stderr, "register_type failed\n");
        return 1;
    }
    Topic* topic = participant->create_topic("ddsz/dyn", "DynSample", TOPIC_QOS_DEFAULT);
    if (!topic) { fprintf(stderr, "create_topic failed\n"); return 1; }

    DynamicData* data = DynamicDataFactory::get_instance()->create_data(type);
    if (!data) { fprintf(stderr, "create_data failed\n"); return 1; }

    if (mode == "pub") {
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
            data->set_uint32_value(seq, 0);
            data->set_uint32_value(0, 1);
            writer->write(data);
            seq++;
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
        }
        printf("FASTDDS_DYN_PUB wrote=%u\n", seq);
        fflush(stdout);
    } else if (mode == "sub") {
        Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
        DataReaderQos rq = DATAREADER_QOS_DEFAULT;
        rq.reliability().kind = eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
        rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
        rq.history().depth = 64;
        DataReader* reader = sub->create_datareader(topic, rq);
        if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }

        auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
        uint64_t count = 0;
        uint32_t last_seq = 0;
        while (std::chrono::steady_clock::now() < end) {
            SampleInfo info;
            if (reader->take_next_sample(data, &info) == ReturnCode_t::RETCODE_OK) {
                if (info.valid_data) {
                    count++;
                    data->get_uint32_value(last_seq, 0);
                }
            } else {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
        }
        printf("FASTDDS_DYN_SUB received=%llu last_seq=%u\n",
                (unsigned long long)count, last_seq);
        fflush(stdout);
    } else {
        fprintf(stderr, "mode must be pub or sub\n");
        return 1;
    }

    participant->delete_contained_entities();
    DomainParticipantFactory::get_instance()->delete_participant(participant);
    return 0;
}
