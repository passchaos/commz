// FastDDS dynamic-type content-filtered reader used to verify that ddsz
// parses PID_CONTENT_FILTER_PROPERTY from a real FastDDS reader.
#include <fastdds/dds/domain/DomainParticipantFactory.hpp>
#include <fastdds/dds/domain/DomainParticipant.hpp>
#include <fastdds/dds/subscriber/Subscriber.hpp>
#include <fastdds/dds/subscriber/DataReader.hpp>
#include <fastdds/dds/subscriber/SampleInfo.hpp>
#include <fastdds/dds/topic/Topic.hpp>
#include <fastdds/dds/topic/TypeSupport.hpp>
#include <fastdds/dds/topic/ContentFilteredTopic.hpp>
#include <fastrtps/types/DynamicTypeBuilderFactory.h>
#include <fastrtps/types/DynamicTypeBuilder.h>
#include <fastrtps/types/DynamicType.h>
#include <fastrtps/types/DynamicDataFactory.h>
#include <fastrtps/types/DynamicData.h>
#include <fastrtps/types/DynamicPubSubType.h>
#include <cstdio>
#include <cstdlib>
#include <chrono>
#include <thread>

using namespace eprosima::fastdds::dds;
using namespace eprosima::fastrtps::types;

int main(int argc, char** argv) {
    int seconds = argc > 1 ? atoi(argv[1]) : 5;
    int domain = argc > 2 ? atoi(argv[2]) : 0;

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

    Subscriber* sub = participant->create_subscriber(SUBSCRIBER_QOS_DEFAULT);
    DataReaderQos rq = DATAREADER_QOS_DEFAULT;
    rq.reliability().kind = eprosima::fastdds::dds::BEST_EFFORT_RELIABILITY_QOS;
    rq.history().kind = eprosima::fastdds::dds::KEEP_LAST_HISTORY_QOS;
    rq.history().depth = 64;
    ContentFilteredTopic* filtered = participant->create_contentfilteredtopic(
        "ddsz/dyn_filtered", topic, "seq > 100", {});
    if (!filtered) { fprintf(stderr, "create_contentfilteredtopic failed\n"); return 1; }
    DataReader* reader = sub->create_datareader(filtered, rq);
    if (!reader) { fprintf(stderr, "create_datareader failed\n"); return 1; }

    DynamicData* data = DynamicDataFactory::get_instance()->create_data(type);
    if (!data) { fprintf(stderr, "create_data failed\n"); return 1; }

    auto end = std::chrono::steady_clock::now() + std::chrono::seconds(seconds);
    uint64_t count = 0;
    uint32_t last = 0;
    uint32_t min_seq = 0xffffffffu;
    while (std::chrono::steady_clock::now() < end) {
        SampleInfo info;
        while (reader->take_next_sample(data, &info) == ReturnCode_t::RETCODE_OK) {
            if (!info.valid_data) continue;
            const uint32_t seq = data->get_uint32_value(0);
            count++;
            last = seq;
            if (seq < min_seq) min_seq = seq;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }
    printf("FASTDDS_DYN_FILTER_SUB received=%llu last_seq=%u min_seq=%u\n",
        (unsigned long long)count, last, min_seq);
    fflush(stdout);
    return 0;
}
